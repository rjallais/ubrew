// TINA-supervised batch installs — Phase 3b of the TINA migration.
//
// The parent batch process spawns one `__install-one --no-history` child
// per formula and supervises them from a single InstallSupervisor isolate:
// non-blocking fork-per-ready-job plus timer-driven WNOHANG reap (same
// pattern as tap_pull.odin). DAG scheduling reuses the exact transition the
// thread pool and the Phase-1 simulator execute (dag_dep_completed on the
// same Formula_DAG_Node layout), so scheduling semantics cannot diverge.
//
// Split of responsibilities (deliberate):
//   - Supervisor (isolate): spawn, reap, skip-propagate, notify. Performs NO
//     file I/O and NO heap allocation in handlers (argv rides the scratch
//     arena); every handler returns in microseconds, so the watchdog
//     heartbeat never stalls — the property blocking install kernels cannot
//     satisfy (see Phase-3 findings).
//   - Parent (after tina_start returns): applies history in INDEX order via
//     its History_Writer (deterministic — unlike today's completion-order
//     interleaving) and folds outcomes into the error flag. Children never
//     touch history.json, so Phase 2's single-writer invariant spans
//     processes with no file locking.
//
// Outcome encoding mirrors the child exit contract (install_one.odin):
// exit 0 = Installed, 2 = NoOp, anything else = Failed. Jobs never
// attempted (dependency failed, or dependency cycle) are Skipped — the pool
// path returns silently-uninstalled on cycles, and the supervisor mirrors
// that instead of hanging (see install_mark_stuck).

package main

import "core:fmt"
import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import tina "vendor/tina"
import "formula"
import "installer"
import "platform"

INSTALL_SUPERVISOR_TYPE: tina.Isolate_Type_Id : 0

TAG_INSTALL_TICK: tina.Message_Tag : tina.USER_MESSAGE_TAG_BASE + 1

// Max concurrent installer children. Children are separate processes (not
// threads), so this oversubscribes cores freely; 16 matches the git-pull
// window precedent and the legacy pool's network-bound saturation.
INSTALL_MAX_CONCURRENCY :: 16
// Reap poll interval. Installs take seconds; 50ms adds no measurable latency.
INSTALL_TICK_NS :: u64(50 * 1_000_000)
// Grace between all-settled and self-SIGTERM. A SIGTERM raised while
// bootstrap still polls Shard_Init is a fatal force-exit(130) by design —
// see the Phase-0 spike. Installs take seconds, so this rarely binds.
INSTALL_FINISH_GRACE :: 800 * time.Millisecond
// Global budget for the whole batch. Source builds are unbounded, so this
// is generous; on expiry outstanding children are SIGKILLed (no orphans
// holding keg state half-written — a fresh force reinstall recovers) and
// marked Failed. Partial results, never a hang.
INSTALL_DEADLINE :: 60 * time.Minute

Install_Outcome :: enum u8 {
	Pending,   // must stay zero value: outcomes arrays are zero-initialized
	Running,   // spawned, awaiting reap
	Installed, // child exit 0
	NoOp,      // child exit 2 (already installed)
	Failed,    // child exit otherwise, reap error, or deadline kill
	Skipped,   // dependency failed/cycle: never attempted
}

// Install_Job is caller-owned and read-only after handoff (names/versions
// borrowed from the parent's formulas slice, alive for the whole run).
Install_Job :: struct {
	name:        string,
	version:     string, // for the parent-side history record
	force:       bool,
	on_request:  bool,
	old_version: string, // parent snapshot before boot ("")
}

Install_Slot :: struct {
	pid:    posix.pid_t,
	job:    int, // -1 = free
	active: bool,
}

// Install_Batch is caller-owned and shared with the supervisor by address
// (one process, one address space — same embedding pattern as tap_pull).
// The supervisor reads jobs and writes each outcome slot exactly once;
// tina_start joins shard threads before returning, so all writes are then
// visible to the parent.
Install_Batch :: struct {
	jobs:              []Install_Job,
	outcomes:          []Install_Outcome,
	nodes:             []Formula_DAG_Node,
	dependents:        []int,
	exe:               string, // absolute ubrew path for children
	build_from_source: bool,
	max_concurrency:   int,
}

InstallSupervisor :: struct {
	batch:      ^Install_Batch,
	slots:      [INSTALL_MAX_CONCURRENCY]Install_Slot,
	done_count: int,
	start_tick: time.Tick,
}

// ── Pure helpers (no TINA context; unit-tested) ──────────────────────────

// install_child_argv builds the __install-one argv for a job. Pure (no
// fork) so tests pin it exactly. argv[0] is the binary (ps convention).
install_child_argv :: proc(
	exe: string,
	job: ^Install_Job,
	build_from_source: bool,
	allocator := context.allocator,
) -> []string {
	argv := make([dynamic]string, 0, 8, allocator)
	append(&argv, exe)
	append(&argv, "__install-one")
	if job.force do append(&argv, "--force")
	if build_from_source do append(&argv, "--build-from-source")
	append(&argv, "--no-history")
	if !job.on_request do append(&argv, "--as-dependency")
	append(&argv, job.name)
	return argv[:]
}

// Install_History_Ops is the parent-side history plan for one settled job.
Install_History_Ops :: struct {
	uninstall: bool,           // record Uninstall (forced attempt was made)
	record:    bool,           // record Install/Upgrade below
	upgrade:   bool,           // record Upgrade (else Install)
}

// install_history_ops maps a settled outcome to history writes, mirroring
// the in-process task exactly: forced attempts always leave an Uninstall
// record (even when the install then fails); NoOp records nothing; Skipped
// (never attempted) records nothing.
install_history_ops :: proc(outcome: Install_Outcome, force: bool, is_upgrade: bool) -> Install_History_Ops {
	ops: Install_History_Ops
	switch outcome {
	case .Installed:
		ops.uninstall = force
		ops.record = true
		ops.upgrade = is_upgrade
	case .Failed:
		ops.uninstall = force
	case .NoOp, .Skipped, .Pending, .Running:
		// No history for attempts that never installed anything.
	}
	return ops
}

// install_outcome_of_status maps a raw wait status to an outcome per the
// __install-one contract (0 installed, 2 noop, anything else failed,
// including signal death and reap errors). Pure so tests pin it exactly.
install_outcome_of_status :: proc(status: c.int) -> Install_Outcome {
	if posix.WIFEXITED(status) {
		switch posix.WEXITSTATUS(status) {
		case 0:
			return .Installed
		case 2:
			return .NoOp
		}
	}
	return .Failed
}

// install_note_completion records a reaped child and notifies dependents
// through the shared transition. parent_failed marks Failed outcomes (and
// is true when marking skips) so skip flags propagate transitively. The
// caller owns done_count bookkeeping (see reap/deadline/stuck paths).
install_note_completion :: proc(
	batch: ^Install_Batch,
	job_idx: int,
	outcome: Install_Outcome,
	parent_failed: bool,
) {
	batch.outcomes[job_idx] = outcome
	node := &batch.nodes[job_idx]
	for i in 0 ..< node.dependents_count {
		dep_idx := batch.dependents[node.dependents_start + i]
		_ = dag_dep_completed(batch.nodes, dep_idx, parent_failed)
	}
}

// ── Isolate ──────────────────────────────────────────────────────────────

install_supervisor_init :: proc(self_raw: rawptr, args: []u8) -> tina.Isolate_Transition {
	self := tina.self_as(InstallSupervisor, self_raw)
	if len(args) < size_of(rawptr) {
		return tina.transition_to_crash(.Init_Failed)
	}
	batch_ptr := tina.payload_as(^Install_Batch, args)
	if batch_ptr == nil {
		return tina.transition_to_crash(.Init_Failed)
	}
	self.batch = batch_ptr^
	for &slot in self.slots {
		slot.job = -1
	}
	// Reconcile done_count with the shared outcomes plane: a supervision
	// restart re-runs init with completed outcomes intact (caller heap) but
	// fresh isolate state. Without this, pre-crash settlements would never
	// be recounted and the batch could not reach all-settled.
	self.done_count = 0
	for outcome in self.batch.outcomes {
		if outcome != .Pending do self.done_count += 1
	}
	self.start_tick = time.tick_now()

	install_spawn_wave(self)
	tina.ctx_register_timer(INSTALL_TICK_NS, TAG_INSTALL_TICK)
	return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
}

install_supervisor_handler :: proc(self_raw: rawptr, message: ^tina.Message) -> tina.Isolate_Transition {
	self := tina.self_as(InstallSupervisor, self_raw)
	switch message.tag {
	case tina.TAG_SHUTDOWN:
		return tina.ISOLATE_TRANSITION_DONE
	case TAG_INSTALL_TICK:
		install_reap_ready(self)
		install_mark_skipped(self)
		install_spawn_wave(self)

		// Cycle/dead-end: no child running and nothing spawnable, yet work
		// remains. Settle the leftovers first so the check below sees the
		// true terminal state (the pool path returns with these silently
		// uninstalled — never submitted — and this mirrors that explicitly).
		if install_stuck(self) {
			install_mark_stuck(self)
		}

		if self.done_count >= len(self.batch.jobs) {
			// All jobs settled. Honor the finish grace (bootstrap
			// init race), then ask the watchdog for graceful shutdown.
			if time.tick_since(self.start_tick) >= INSTALL_FINISH_GRACE {
				_ = posix.kill(posix.getpid(), .SIGTERM)
			}
		} else if time.tick_since(self.start_tick) >= INSTALL_DEADLINE {
			// Global budget exceeded: stop the stragglers, fail them,
			// shut down with partial results.
			for &slot in self.slots {
				if !slot.active do continue
				_ = posix.kill(slot.pid, .SIGKILL)
				install_note_completion(self.batch, slot.job, .Failed, true)
				self.done_count += 1
				slot.active = false
				slot.job = -1
			}
			_ = posix.kill(posix.getpid(), .SIGTERM)
		}
		tina.ctx_register_timer(INSTALL_TICK_NS, TAG_INSTALL_TICK)
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	case:
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	}
}

// install_active_count counts in-flight children.
@(private)
install_active_count :: proc(self: ^InstallSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if slot.active do count += 1
	}
	return count
}

// install_stuck reports the cycle/dead-end state: work remains but no
// child is running and no spawn happened (spawn wave fills every free slot
// whenever anything is spawnable, so zero active + incomplete = stuck).
@(private)
install_stuck :: proc(self: ^InstallSupervisor) -> bool {
	return install_active_count(self) == 0 && self.done_count < len(self.batch.jobs)
}

// install_mark_stuck marks every unsettled job Skipped (see install_stuck).
@(private)
install_mark_stuck :: proc(self: ^InstallSupervisor) {
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] == .Pending {
			install_note_completion(self.batch, i, .Skipped, true)
			self.done_count += 1
		}
	}
}

// install_reap_ready WNOHANG-reaps settled children. Never blocks — the
// property the watchdog depends on. Exit-code mapping mirrors the
// __install-one contract: 0 installed, 2 noop, anything else (including
// signal death and reap errors) failed.
@(private)
install_reap_ready :: proc(self: ^InstallSupervisor) {
	for &slot in self.slots {
		if !slot.active do continue
		reaped, status := platform.try_reap_pid_status(slot.pid)
		if !reaped do continue
		outcome := install_outcome_of_status(status)
		install_note_completion(self.batch, slot.job, outcome, outcome == .Failed)
		self.done_count += 1
		slot.active = false
		slot.job = -1
	}
}

// install_mark_skipped settles dependents whose skip flag was set by a
// failed/skipped parent. Mirrors the task early-return path (never attempt,
// still notify so counters drain). Runs every tick; idempotent via the
// Pending check.
@(private)
install_mark_skipped :: proc(self: ^InstallSupervisor) {
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] != .Pending do continue
		if self.batch.nodes[i].skipped == 0 do continue
		install_note_completion(self.batch, i, .Skipped, true)
		self.done_count += 1
	}
}

// install_free_slot returns a free slot index, or -1 at max_concurrency.
@(private)
install_free_slot :: proc(self: ^InstallSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if count >= self.batch.max_concurrency do return -1
		if !slot.active do return count
		count += 1
	}
	return -1
}

// install_spawn_wave forks __install-one children for spawnable jobs while
// slots are free. A job is spawnable when settled-neither-skipped-nor-run:
// outcome Pending, skip flag clear, all in-batch deps notified (counter 0).
// Fork failures settle the job Failed immediately (legacy parity: the
// window loop marked fork failures false without retry).
@(private)
install_spawn_wave :: proc(self: ^InstallSupervisor) {
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] != .Pending do continue
		if self.batch.nodes[i].skipped != 0 do continue
		if self.batch.nodes[i].dep_remaining != 0 do continue
		slot_idx := install_free_slot(self)
		if slot_idx < 0 do return
		job := &self.batch.jobs[i]
		// argv rides the scratch arena: only needed until fork returns
		// synchronously below (same pattern as tap_pull.odin).
		argv := install_child_argv(self.batch.exe, job, self.batch.build_from_source, tina.ctx_scratch_arena())
		pid, fork_ok := platform.exec_cmd_async(self.batch.exe, argv)
		if !fork_ok {
			install_note_completion(self.batch, i, .Failed, true)
			self.done_count += 1
		} else {
			self.slots[slot_idx] = Install_Slot{pid = pid, job = i, active = true}
			self.batch.outcomes[i] = .Running
		}
	}
}

// ── Entry point ──────────────────────────────────────────────────────────

// tina_installs_enabled reports whether the TINA-supervised child-process
// batch path is active. UBREW_TINA_INSTALLS=0/false/no selects the legacy
// in-process thread pool in run_parallel_formula_install. Defaults on.
tina_installs_enabled :: proc() -> bool {
	v := os.get_env("UBREW_TINA_INSTALLS", context.temp_allocator)
	if v == "" do return true
	lower := strings.to_lower(v, context.temp_allocator)
	return !(v == "0" || lower == "false" || lower == "no" || lower == "off")
}

// snapshot_old_version records the installed keg version before a batch
// runs, so the parent can distinguish install from upgrade afterwards.
// Mirrors the task setup (dag_formula_task) and install_formula_by_name.
snapshot_old_version :: proc(name: string, allocator := context.allocator) -> string {
	if os.is_dir(fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)) {
		if keg_path, ok := exec_formula_latest_keg(name); ok {
			if idx := strings.last_index(keg_path, "/"); idx >= 0 {
				return strings.clone(keg_path[idx+1:], allocator)
			}
		}
	}
	return ""
}

// run_parallel_install_tina installs a batch (n >= 2; singles stay
// in-process via the fast path) as supervised __install-one children under
// one TINA isolate, then applies history in index order through a local
// History_Writer. Returns false iff any job Failed or never settled
// (Pending/Running after return = boot/init failure backstop).
run_parallel_install_tina :: proc(
	formulas: []formula.Formula,
	force_flags: []bool,
	on_request_flags: []bool,
	dep_indices: [][]int,
	build_from_source: bool,
) -> bool {
	n := len(formulas)
	if n == 0 do return true

	graph := dag_graph_build(dep_indices, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)

	jobs := make([]Install_Job, n, context.allocator)
	defer delete(jobs)
	outcomes := make([]Install_Outcome, n, context.allocator)
	defer delete(outcomes)
	// Old-version snapshots must outlive history application below. NOTE:
	// Odin runs loop-body defers PER ITERATION (proven by probe), so the
	// deletes cannot sit in the loop — they are function-scoped here and
	// run at return, after the last submit.
	old_versions := make([]string, n, context.allocator)
	defer delete(old_versions)
	defer {
		for v in old_versions do delete(v, context.allocator)
	}
	for i in 0 ..< n {
		old_versions[i] = snapshot_old_version(formulas[i].name, context.allocator)
		jobs[i] = Install_Job{
			name        = formulas[i].name,
			version     = formulas[i].version,
			force       = force_flags[i],
			on_request  = on_request_flags[i],
			old_version = old_versions[i],
		}
	}

	exe_path := os.args[0]
	exe_owned := false
	if resolved, err := os.get_executable_path(context.allocator); err == nil && len(resolved) > 0 {
		exe_path = resolved
		exe_owned = true
	}
	defer if exe_owned do delete(exe_path, context.allocator)

	batch := Install_Batch{
		jobs              = jobs,
		outcomes          = outcomes,
		nodes             = graph.nodes,
		dependents        = graph.dependents_flat,
		exe               = exe_path,
		build_from_source = build_from_source,
		max_concurrency   = INSTALL_MAX_CONCURRENCY,
	}
	batch_ptr := &batch
	args_payload, args_size := tina.init_args_of(&batch_ptr)

	types := [1]tina.IsolateTypeDescriptor{
		{
			id = INSTALL_SUPERVISOR_TYPE,
			slot_count = 1,
			stride = size_of(InstallSupervisor),
			soa_metadata_size = size_of(tina.Isolate_Metadata),
			init_handler = install_supervisor_init,
			handler_fn = install_supervisor_handler,
			mailbox_capacity = 16,
			budget_weight = 1,
		},
	}

	children := [1]tina.Child_Spec{
		tina.Static_Child_Spec{
			type_id = INSTALL_SUPERVISOR_TYPE,
			restart_type = .permanent,
			args_payload = args_payload,
			args_size = args_size,
		},
	}

	shard_specs := [1]tina.ShardSpec{
		{
			shard_id = 0,
			target_core = -1, // no pinning: container/CI safe
			root_group = tina.Group_Spec{
				strategy = .One_For_One,
				restart_count_max = 3,
				window_duration_ticks = 1000,
				children = children[:],
			},
		},
	}

	spec := tina.SystemSpec{
		memory_init_mode = .Development, // lazy commit, no HugePages/pinning
		shard_count = 1,
		types = types[:],
		shard_specs = shard_specs[:],
		timer_resolution_ns = 1_000_000,
		pool_slot_count = 1024,
		timer_entry_count = 64,
		log_ring_size = 4096,
		default_ring_size = 16,
		scratch_memory_size = 65536,
		fd_table_slot_count = 16,
		fd_entry_size = size_of(tina.FD_Entry),
		supervision_groups_max = 4,
		reactor_buffer_slot_count = 16,
		reactor_buffer_slot_size = 4096,
		staging_slot_count = 16,
		staging_slot_size = 1024,
		transfer_slot_count = 16,
		transfer_slot_size = 4096,
		shutdown_timeout_ms = 5_000,
		watchdog = tina.Watchdog_Config{
			check_interval_ms = 200,
			shard_restart_window_ms = 30_000,
			shard_restart_max = 3,
			phase_2_threshold = 2,
		},
	}

	fmt.println("[tina-install] supervising formula batch as child processes...")
	tina.tina_start(&spec)
	// Graceful shutdown returns here; shard threads are joined, so every
	// outcome write is visible to the parent.

	// Apply history in INDEX order (deterministic — unlike the pool's
	// completion-order interleaving) through the single writer.
	writer: History_Writer
	failed := false
	for i in 0 ..< n {
		is_upgrade := len(jobs[i].old_version) > 0 && jobs[i].old_version != jobs[i].version
		ops := install_history_ops(outcomes[i], jobs[i].force, is_upgrade)
		if ops.uninstall {
			history_writer_submit(&writer, History_Op{kind = .Uninstall, name = jobs[i].name, version = jobs[i].version})
		}
		if ops.record {
			if ops.upgrade {
				history_writer_submit(&writer, History_Op{kind = .Upgrade, name = jobs[i].name, version = jobs[i].version, old_version = jobs[i].old_version})
			} else {
				history_writer_submit(&writer, History_Op{kind = .Install, name = jobs[i].name, version = jobs[i].version})
			}
		}
		if outcomes[i] == .Failed || outcomes[i] == .Pending || outcomes[i] == .Running {
			failed = true
		}
	}
	return !failed
}
