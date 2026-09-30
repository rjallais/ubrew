// Tap-pull supervisor tests — Phase 4 of the TINA migration.
//
// Covers everything testable without booting the runtime: init-args packing
// (the 64B budget and same-address-space slice-header contract), the
// non-blocking reap primitive, and the no-boot-on-empty contract. The full
// isolate path (spawn → timer reap → self-SIGTERM → results) is verified
// live via `./ubrew update`, not here: tina_start installs process-wide
// signal masks and joins threads, which must not run inside the test
// runner's own thread pool.
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:testing"
import "core:time"
import tina "vendor/tina"
import "platform"

@(test)
test_pull_supervisor_args_fit_init_budget :: proc(t: ^testing.T) {
	// Hard TINA limit: Spawn_Spec.args_payload is 64 bytes. init_args_of
	// enforces this at compile time; pin the margin explicitly so a field
	// added to Pull_Supervisor_Args trips here with a clear message first.
	testing.expectf(
		t,
		size_of(Pull_Supervisor_Args) <= tina.MAX_INIT_ARGS_SIZE,
		"Pull_Supervisor_Args is %d bytes, budget is %d",
		size_of(Pull_Supervisor_Args),
		tina.MAX_INIT_ARGS_SIZE,
	)
}

@(test)
test_pull_supervisor_args_roundtrip :: proc(t: ^testing.T) {
	jobs := make([]Pull_Job, 3, context.allocator)
	defer delete(jobs)
	jobs[0] = Pull_Job{name = "tap-a", dest = "/tmp/a"}
	jobs[1] = Pull_Job{name = "tap-b", dest = "/tmp/b"}
	jobs[2] = Pull_Job{name = "tap-c", dest = "/tmp/c"}
	results := make([]bool, 3, context.allocator)
	defer delete(results)

	pargs := Pull_Supervisor_Args{
		jobs_ptr        = raw_data(jobs),
		jobs_len        = len(jobs),
		results_ptr     = raw_data(results),
		results_len     = len(results),
		max_concurrency = 16,
	}
	payload, size := tina.init_args_of(&pargs)
	testing.expect_value(t, int(size), size_of(Pull_Supervisor_Args))

	// Same parse the isolate's init handler performs.
	back := tina.payload_as(Pull_Supervisor_Args, payload[:size])
	testing.expect_value(t, back.jobs_len, 3)
	testing.expect_value(t, back.results_len, 3)
	testing.expect_value(t, back.max_concurrency, 16)

	// Slice headers survive the rawptr round-trip in one address space.
	jobs_back := ([^]Pull_Job)(back.jobs_ptr)[:back.jobs_len]
	testing.expect_value(t, jobs_back[1].name, "tap-b")
	testing.expect_value(t, jobs_back[2].dest, "/tmp/c")
	results_back := ([^]bool)(back.results_ptr)[:back.results_len]
	results_back[0] = true
	testing.expect(t, results[0], "write through reconstructed header must alias caller array")
}

@(test)
test_try_reap_pid_success :: proc(t: ^testing.T) {
	pid, fork_ok := platform.exec_cmd_async("true", []string{"true"})
	testing.expect(t, fork_ok, "fork of `true` must succeed")
	if !fork_ok do return

	done := false
	ok := false
	for _ in 0 ..< 1000 {
		done, ok = platform.try_reap_pid(pid)
		if done do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, done, "`true` must be reaped")
	testing.expect(t, ok, "`true` must report ok")
}

@(test)
test_try_reap_pid_failure :: proc(t: ^testing.T) {
	pid, fork_ok := platform.exec_cmd_async("false", []string{"false"})
	testing.expect(t, fork_ok, "fork of `false` must succeed")
	if !fork_ok do return

	done := false
	ok := true
	for _ in 0 ..< 1000 {
		done, ok = platform.try_reap_pid(pid)
		if done do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, done, "`false` must be reaped")
	testing.expect(t, !ok, "`false` must report !ok")
}

@(test)
test_run_tap_pulls_empty_no_boot :: proc(t: ^testing.T) {
	// Empty batch must return without booting TINA (no shards, no signals,
	// safe inside the test runner). If this ever boots the runtime the test
	// environment breaks loudly — that is the point of the test.
	jobs := make([]Pull_Job, 0, context.allocator)
	defer delete(jobs)
	results := run_tap_pulls_tina(jobs, 16, context.allocator)
	defer delete(results)
	testing.expect_value(t, len(results), 0)
}
