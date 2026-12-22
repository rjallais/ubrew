// Tap git-pull supervisor backed by core:nbio (io_uring on Linux, kqueue on
// BSD/macOS, IOCP on Windows).
//
// Runs `git pull --ff-only` for a batch of taps using non-blocking fork-per-pull
// plus nbio.timeout-driven WNOHANG reaping. No TINA shard threads, no 800 ms
// finish grace, no self-SIGTERM, and no process-wide signal mask takeover.
//
// Failure semantics: fork failure, nonzero exit, reap error, and global-budget
// expiry all mark the job failed (false). git pull is idempotent; a failure is
// retried on the next update.

package main

import "core:nbio"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "platform"

// Max concurrent git children. Matches the legacy window (16): GitHub
// throttles concurrent fetches to a handful anyway.
PULL_MAX_CONCURRENCY :: 16
// Reap poll interval using core:nbio io_uring timeout.
PULL_TICK_DURATION :: 20 * time.Millisecond
// Global budget for the whole batch. On expiry outstanding pulls are
// SIGKILLed (no lock-holding orphans) and marked failed — partial results,
// never a hang.
PULL_DEADLINE :: 10 * time.Minute

// Global list of git child PIDs that remained unreaped past the 2-second
// cleanup grace window (e.g. stuck in uninterruptible I/O). Drained
// non-blockingly on subsequent pull batches so they don't stay zombies.
@(private)
deferred_pull_reap_mu: sync.Mutex
@(private)
deferred_pull_reap_pids: [dynamic]posix.pid_t

@(private)
defer_pull_reap_pid :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.mutex_lock(&deferred_pull_reap_mu)
	defer sync.mutex_unlock(&deferred_pull_reap_mu)
	append(&deferred_pull_reap_pids, pid)
}

@(private)
drain_deferred_pull_reaps :: proc() {
	sync.mutex_lock(&deferred_pull_reap_mu)
	defer sync.mutex_unlock(&deferred_pull_reap_mu)
	i := 0
	for i < len(deferred_pull_reap_pids) {
		reaped, _ := platform.try_reap_pid(deferred_pull_reap_pids[i])
		if reaped {
			unordered_remove(&deferred_pull_reap_pids, i)
		} else {
			i += 1
		}
	}
}

// Pull_Job is caller-owned and read-only during the batch.
Pull_Job :: struct {
	name: string, // borrowed; for logging only
	dest: string, // borrowed; passed as git -C <dest>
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
	done:            bool,
}

@(private)
pull_schedule_tick :: proc(self: ^PullSupervisor) {
	op := nbio.timeout(PULL_TICK_DURATION, pull_nbio_tick_cb)
	if op != nil {
		op.user_data[0] = self
	}
}

@(private)
pull_nbio_tick_cb :: proc(op: ^nbio.Operation) {
	self := (^PullSupervisor)(op.user_data[0])
	if self == nil do return

	pull_reap_ready(self)

	if self.done_count >= len(self.jobs) {
		self.done = true
		return
	}
	if time.tick_since(self.start_tick) >= PULL_DEADLINE {
		// Deadline expired: no new pulls; cleanup will SIGKILL active ones.
		self.done = true
		return
	}
	pull_spawn_wave(self)

	pull_schedule_tick(self)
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

// tap_pull_argv builds the non-interactive git pull argv shared by the
// TINA supervisor, the legacy fan-out, and git_pull_ff_only. Supervised
// children run in their own process group: an ssh passphrase/host-key
// prompt on /dev/tty would SIGTTIN-stop the child with no way to answer
// (core.askPass only covers git's HTTPS credential prompts), hanging the
// legacy path forever. BatchMode makes ssh fail fast instead. A
// configured core.sshCommand (identity file, wrapper) is preserved with
// BatchMode appended; GIT_SSH_COMMAND still takes precedence over it.
// tap_ssh_config_argv reads core.sshCommand in the target tap's own
// repository context, so tap-local config and includeIf.gitdir-selected
// settings are honoured instead of ubrew's current directory. Pure, so
// tests can pin the dest scoping.
@(private)
tap_ssh_config_argv :: proc(dest: string) -> [6]string {
	return {"git", "-C", dest, "config", "--get", "core.sshCommand"}
}

@(private)
tap_ssh_command :: proc(dest: string) -> string {
	argv := tap_ssh_config_argv(dest)
	// A configured command longer than the capture buffer would be
	// truncated into a broken override (e.g. an unmatched quote), so
	// retry with larger buffers until the complete value fits. If it
	// still does not fit, fall back to the default rather than pass
	// an incomplete command.
	sizes := [3]int{1024, 16384, 65536}
	for size, i in sizes {
		buf := make([]u8, size, context.temp_allocator)
		out, truncated := platform.exec_cmd_capture("git", argv[:], buf)
		if !truncated {
			return tap_ssh_command_from(strings.trim_space(out))
		}
		if i == len(sizes) - 1 {
			return tap_ssh_command_from("")
		}
	}
	return tap_ssh_command_from("")
}

// tap_ssh_command_from builds the -c core.sshCommand value from a
// configured command ("" when unset). Pure, so tests do not depend on
// the developer's ambient Git configuration.
@(private)
tap_ssh_command_from :: proc(configured: string) -> string {
	if len(configured) == 0 {
		return "core.sshCommand=ssh -o BatchMode=yes"
	}
	if strings.contains(configured, "BatchMode") {
		return strings.concatenate({"core.sshCommand=", configured}, context.temp_allocator)
	}
	return strings.concatenate({"core.sshCommand=", configured, " -o BatchMode=yes"}, context.temp_allocator)
}

tap_pull_argv :: proc(dest: string) -> [16]string {
	return {
		"git",
		"-c", "http.connectTimeout=10",
		"-c", "http.lowSpeedLimit=1000",
		"-c", "http.lowSpeedTime=30",
		"-c", "core.askPass=true",
		"-c", tap_ssh_command(dest),
		"-C", dest,
		"pull",
		"--ff-only",
		"--quiet",
	}
}

// pull_spawn_wave forks pulls for queued jobs while slots are free.
// Fork failures mark the job failed immediately.
@(private)
pull_spawn_wave :: proc(self: ^PullSupervisor) {
	for self.next_job < len(self.jobs) {
		slot_idx := pull_free_slot(self)
		if slot_idx < 0 do return
		job := &self.jobs[self.next_job]

		argv := tap_pull_argv(job.dest)

		pid, fork_ok := platform.exec_cmd_async("git", argv[:])
		if !fork_ok {
			self.results[self.next_job] = false
			self.done_count += 1
		} else {
			self.slots[slot_idx] = Pull_Slot{pid = pid, job = self.next_job, active = true}
		}
		self.next_job += 1
	}
}

// pull_reap_ready WNOHANG-reaps settled children into the results slice.
@(private)
pull_reap_ready :: proc(self: ^PullSupervisor) {
	for &slot in self.slots {
		if !slot.active do continue
		done, ok := platform.try_reap_pid(slot.pid)
		if !done do continue
		if !ok {
			platform.kill_orphaned_process_group(slot.pid, .SIGKILL)
		}
		self.results[slot.job] = ok
		self.done_count += 1
		slot.active = false
		slot.job = -1
	}
}

// ── Entry point ──────────────────────────────────────────────────────────

// tina_pulls_enabled reports whether the core:nbio-supervised pull path is
// active. UBREW_TINA_PULLS=0/false/no selects the legacy windowed fork/wait
// fan-out in run_update. Also returns false if core:nbio cannot acquire an
// event loop on this host (e.g. io_uring blocked by seccomp). Defaults on.
tina_pulls_enabled :: proc() -> bool {
	v := os.get_env("UBREW_TINA_PULLS", context.temp_allocator)
	if v != "" {
		lower := strings.to_lower(v, context.temp_allocator)
		if v == "0" || lower == "false" || lower == "no" || lower == "off" {
			return false
		}
	}
	return tina_backend_available()
}

// run_tap_pulls_tina pulls all jobs with at most max_concurrency git children
// in flight, supervised by a core:nbio event loop (io_uring on Linux).
// Returns per-job success flags in job order; the caller owns the slice.
// Empty jobs return immediately without acquiring an event loop.
run_tap_pulls_tina :: proc(jobs: []Pull_Job, max_concurrency: int, allocator := context.allocator) -> (results: []bool, tina_active: bool) {
	results = make([]bool, len(jobs), allocator)
	drain_deferred_pull_reaps()
	if len(jobs) == 0 do return results, false

	if nbio.acquire_thread_event_loop() != nil {
		// Acquisition failed: caller should use the legacy fork/wait path instead.
		return results, false
	}
	defer nbio.release_thread_event_loop()

	sup := PullSupervisor{
		jobs            = jobs,
		results         = results,
		max_concurrency = clamp(max_concurrency, 1, PULL_MAX_CONCURRENCY),
		start_tick      = time.tick_now(),
	}
	for &slot in sup.slots {
		slot.job = -1
	}

	pull_spawn_wave(&sup)
	if sup.done_count >= len(sup.jobs) {
		return results, true
	}

	pull_schedule_tick(&sup)
	_ = nbio.run_until(&sup.done)
	// Shared cleanup for both deadline expiry and early backend tick error:
	// signal all active children first, then reap within a bounded grace
	// window so a child stuck in uninterruptible I/O cannot hang return.
	// Normally completed batches have zero active slots, so this is a no-op.
	any_active := false
	for &slot in sup.slots {
		if !slot.active do continue
		platform.kill_live_process_group(slot.pid, .SIGTERM)
		any_active = true
	}
	if any_active {
		term_start := time.tick_now()
		for time.tick_since(term_start) < 200 * time.Millisecond {
			still := false
			for &slot in sup.slots {
				if !slot.active do continue
				reaped, _ := platform.try_reap_pid(slot.pid)
				if reaped {
					results[slot.job] = false
					sup.done_count += 1
					slot.active = false
					slot.job = -1
				} else {
					still = true
				}
			}
			if !still do break
			time.sleep(10 * time.Millisecond)
		}
		for &slot in sup.slots {
			if slot.active {
				platform.kill_live_process_group(slot.pid, .SIGKILL)
			}
		}
		reap_start := time.tick_now()
		for {
			remaining := false
			for &slot in sup.slots {
				if !slot.active do continue
				reaped, _ := platform.try_reap_pid(slot.pid)
				if reaped {
					results[slot.job] = false
					sup.done_count += 1
					slot.active = false
					slot.job = -1
				} else {
					remaining = true
				}
			}
			if !remaining || time.tick_since(reap_start) >= 2 * time.Second {
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		for &slot in sup.slots {
			if !slot.active do continue
			defer_pull_reap_pid(slot.pid)
			results[slot.job] = false
			sup.done_count += 1
			slot.active = false
			slot.job = -1
		}
	}
	for i in sup.next_job ..< len(sup.jobs) {
		results[i] = false
	}
	return results, true
}

