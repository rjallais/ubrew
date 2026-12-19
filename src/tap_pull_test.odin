// Tap-pull supervisor tests (core:nbio backend).
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:testing"
import "core:time"
import "platform"

@(test)
test_pull_supervisor_slot_limits :: proc(t: ^testing.T) {
	sup := PullSupervisor{max_concurrency = 2}
	for &slot in sup.slots {
		slot.job = -1
	}

	testing.expect_value(t, pull_free_slot(&sup), 0)
	sup.slots[0].active = true
	testing.expect_value(t, pull_free_slot(&sup), 1)
	sup.slots[1].active = true
	testing.expect_value(t, pull_free_slot(&sup), -1)

	sup.slots[0].active = false
	testing.expect_value(t, pull_free_slot(&sup), 0)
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
	jobs := make([]Pull_Job, 0, context.allocator)
	defer delete(jobs)
	results := run_tap_pulls_tina(jobs, 16, context.allocator)
	defer delete(results)
	testing.expect_value(t, len(results), 0)
}
