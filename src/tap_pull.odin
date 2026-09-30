// Tap git-pull supervisor — Phase 4 of the TINA migration.
//
// Runs `git pull --ff-only` for a batch of taps under ONE TINA isolate using
// only non-blocking primitives: fork-per-pull (microseconds, safe in a
// handler) plus timer-driven WNOHANG reap. No handler ever blocks, so the
// watchdog heartbeat keeps ticking and graceful shutdown stays responsive —
// the structural property Phase 3 proved blocking install kernels cannot
// satisfy.
//
// Embedding pattern for short-lived CLIs (see also bench/tina_spike):
// control plane lives in TINA, result plane lives on caller-owned heap.
// Pull_Job / result arrays are allocated by the caller; the supervisor only
// reads jobs and writes each result slot exactly once. tina_start joins all
// shard threads before returning, so every write is visible afterwards.
// Init args carry raw slice headers (ptr+len, 40B of the 64B budget) —
// valid because both sides share one address space.
//
// Failure semantics mirror the legacy windowed fan-out it replaces:
// fork failure, nonzero exit, reap error, and global-budget expiry all mark
// the job failed (false). git pull is idempotent; a failure is retried on
// the next update.

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import tina "vendor/tina"
import "platform"

PULL_SUPERVISOR_TYPE: tina.Isolate_Type_Id : 0

TAG_PULL_TICK: tina.Message_Tag : tina.USER_MESSAGE_TAG_BASE + 1

// Max concurrent git children. Matches the legacy window (16): GitHub
// throttles concurrent fetches to a handful anyway.
PULL_MAX_CONCURRENCY :: 16
// Reap poll interval. Pulls take seconds; 50ms adds no measurable latency.
PULL_TICK_NS :: u64(50 * 1_000_000)
// Grace between all-done and self-SIGTERM. A SIGTERM raised while bootstrap
// still polls Shard_Init is a fatal force-exit(130) by design — see the
// Phase-0 spike. git pulls take ≥tens of ms so this rarely binds, but the
// guard is cheap insurance on loaded CI.
PULL_FINISH_GRACE :: 800 * time.Millisecond
// Global budget for the whole batch. On expiry outstanding pulls are
// SIGKILLed (no lock-holding orphans) and marked failed — partial results,
// never a hang.
PULL_DEADLINE :: 10 * time.Minute

// Pull_Job is caller-owned and read-only after handoff to the supervisor.
Pull_Job :: struct {
	name: string, // borrowed; for logging only
	dest: string, // borrowed; passed as git -C <dest>
}

// Packed supervisor init args. Must stay ≤64 bytes (MAX_INIT_ARGS_SIZE).
Pull_Supervisor_Args :: struct {
	jobs_ptr:        rawptr, // ^Pull_Job backing array
	jobs_len:        int,
	results_ptr:     rawptr, // ^bool backing array
	results_len:     int,
	max_concurrency: int,
}

Pull_Slot :: struct {
	pid:    posix.pid_t,
	job:    int, // index into jobs; -1 = free
	active: bool,
}

PullSupervisor :: struct {
	jobs:            []Pull_Job,
	results:         []bool,
	slots:           [PULL_MAX_CONCURRENCY]Pull_Slot,
	next_job:        int,
	done_count:      int,
	max_concurrency: int,
	start_tick:      time.Tick,
}

// ── Isolate ──────────────────────────────────────────────────────────────

pull_supervisor_init :: proc(self_raw: rawptr, args: []u8) -> tina.Isolate_Transition {
	self := tina.self_as(PullSupervisor, self_raw)
	if len(args) < size_of(Pull_Supervisor_Args) {
		return tina.transition_to_crash(.Init_Failed)
	}
	pargs := tina.payload_as(Pull_Supervisor_Args, args)
	if pargs.jobs_len < 0 || pargs.results_len < pargs.jobs_len {
		return tina.transition_to_crash(.Init_Failed)
	}

	self.jobs = ([^]Pull_Job)(pargs.jobs_ptr)[:pargs.jobs_len]
	self.results = ([^]bool)(pargs.results_ptr)[:pargs.results_len]
	self.max_concurrency = clamp(pargs.max_concurrency, 1, PULL_MAX_CONCURRENCY)
	for &slot in self.slots {
		slot.job = -1
	}
	self.next_job = 0
	self.done_count = 0
	self.start_tick = time.tick_now()

	pull_spawn_wave(self)
	tina.ctx_register_timer(PULL_TICK_NS, TAG_PULL_TICK)
	return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
}

pull_supervisor_handler :: proc(self_raw: rawptr, message: ^tina.Message) -> tina.Isolate_Transition {
	self := tina.self_as(PullSupervisor, self_raw)
	switch message.tag {
	case tina.TAG_SHUTDOWN:
		return tina.ISOLATE_TRANSITION_DONE
	case TAG_PULL_TICK:
		pull_reap_ready(self)
		pull_spawn_wave(self)

		if self.done_count >= len(self.jobs) {
			// All pulls settled. Honor the finish grace (bootstrap
			// init race), then ask the watchdog for graceful shutdown.
			if time.tick_since(self.start_tick) >= PULL_FINISH_GRACE {
				_ = posix.kill(posix.getpid(), .SIGTERM)
			}
		} else if time.tick_since(self.start_tick) >= PULL_DEADLINE {
			// Global budget exceeded: stop the stragglers, fail them,
			// shut down with partial results. SIGKILL (not TERM — a
			// wedged git may ignore TERM) so no orphans hold repo locks.
			for &slot in self.slots {
				if !slot.active do continue
				_ = posix.kill(slot.pid, .SIGKILL)
				self.results[slot.job] = false
				self.done_count += 1
				slot.active = false
				slot.job = -1
			}
			_ = posix.kill(posix.getpid(), .SIGTERM)
		}
		tina.ctx_register_timer(PULL_TICK_NS, TAG_PULL_TICK)
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	case:
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	}
}

// pull_free_slot returns a free slot index, or -1 when at capacity.
@(private)
pull_free_slot :: proc(self: ^PullSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if count >= self.max_concurrency do return -1
		if !slot.active do return count
		count += 1
	}
	return -1
}

// pull_spawn_wave forks pulls for queued jobs while slots are free.
// Fork failures mark the job failed immediately (legacy parity).
@(private)
pull_spawn_wave :: proc(self: ^PullSupervisor) {
	for self.next_job < len(self.jobs) {
		slot_idx := pull_free_slot(self)
		if slot_idx < 0 do return
		job := &self.jobs[self.next_job]

		// argv lives on the scratch arena: only needed until fork
		// returns synchronously below. Same flags as the legacy fan-out.
		argv := make([]string, 14, tina.ctx_scratch_arena())
		argv[0] = "git"
		argv[1] = "-c"
		argv[2] = "http.connectTimeout=10"
		argv[3] = "-c"
		argv[4] = "http.lowSpeedLimit=1000"
		argv[5] = "-c"
		argv[6] = "http.lowSpeedTime=30"
		argv[7] = "-c"
		argv[8] = "core.askPass=true"
		argv[9] = "-C"
		argv[10] = job.dest
		argv[11] = "pull"
		argv[12] = "--ff-only"
		argv[13] = "--quiet"

		pid, fork_ok := platform.exec_cmd_async("git", argv)
		if !fork_ok {
			self.results[self.next_job] = false
			self.done_count += 1
		} else {
			self.slots[slot_idx] = Pull_Slot{pid = pid, job = self.next_job, active = true}
		}
		self.next_job += 1
	}
}

// pull_reap_ready WNOHANG-reaps settled children into the results plane.
// Never blocks — the property the watchdog depends on.
@(private)
pull_reap_ready :: proc(self: ^PullSupervisor) {
	for &slot in self.slots {
		if !slot.active do continue
		done, ok := platform.try_reap_pid(slot.pid)
		if !done do continue
		self.results[slot.job] = ok
		self.done_count += 1
		slot.active = false
		slot.job = -1
	}
}

// ── Entry point ──────────────────────────────────────────────────────────

// tina_pulls_enabled reports whether the TINA-supervised pull path is
// active. UBREW_TINA_PULLS=0/false/no selects the legacy windowed
// fork/wait fan-out in run_update. Defaults on.
tina_pulls_enabled :: proc() -> bool {
	v := os.get_env("UBREW_TINA_PULLS", context.temp_allocator)
	if v == "" do return true
	lower := strings.to_lower(v, context.temp_allocator)
	return !(v == "0" || lower == "false" || lower == "no" || lower == "off")
}

// run_tap_pulls_tina pulls all jobs with at most max_concurrency git
// children in flight, supervised by a TINA isolate. Returns per-job success
// flags in job order; the caller owns the slice and must delete it.
// Empty jobs return empty WITHOUT booting TINA.
run_tap_pulls_tina :: proc(jobs: []Pull_Job, max_concurrency: int, allocator := context.allocator) -> []bool {
	results := make([]bool, len(jobs), allocator)
	if len(jobs) == 0 do return results

	pargs := Pull_Supervisor_Args{
		jobs_ptr          = raw_data(jobs),
		jobs_len          = len(jobs),
		results_ptr       = raw_data(results),
		results_len       = len(results),
		max_concurrency   = max_concurrency,
	}
	args_payload, args_size := tina.init_args_of(&pargs)

	types := [1]tina.IsolateTypeDescriptor{
		{
			id = PULL_SUPERVISOR_TYPE,
			slot_count = 1,
			stride = size_of(PullSupervisor),
			soa_metadata_size = size_of(tina.Isolate_Metadata),
			init_handler = pull_supervisor_init,
			handler_fn = pull_supervisor_handler,
			mailbox_capacity = 16,
			budget_weight = 1,
		},
	}

	children := [1]tina.Child_Spec{
		tina.Static_Child_Spec{
			type_id = PULL_SUPERVISOR_TYPE,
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

	fmt.println("[tina-pull] supervising git pulls for tap batch...")
	tina.tina_start(&spec)
	// Graceful shutdown returns here; shard threads are joined, so every
	// result write is visible to the caller.
	return results
}
