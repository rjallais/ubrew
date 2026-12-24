package platform

import "core:testing"
import "core:time"

@(test)
test_exec_cmd_capture_status_distinguishes_failure_from_empty_success :: proc(t: ^testing.T) {
	buf: [256]u8
	// A tool that cannot run (missing/dangling PATH entry) is not an
	// empty-output success.
	out, _, ok := exec_cmd_capture_status(
		"ubrew-nonexistent-tool-xyz",
		[]string{"ubrew-nonexistent-tool-xyz"},
		buf[:],
	)
	testing.expect(t, !ok, "missing tool must report ok=false")
	testing.expect_value(t, out, "")
	// Nonzero exit is failure even with no output.
	_, _, ok = exec_cmd_capture_status("false", []string{"false"}, buf[:])
	testing.expect(t, !ok, "nonzero exit must report ok=false")
	// Empty output with exit 0 is success.
	out, _, ok = exec_cmd_capture_status("true", []string{"true"}, buf[:])
	testing.expect(t, ok, "exit 0 must report ok=true")
	testing.expect_value(t, out, "")
}

@(test)
test_exec_cmd_capture_raw_preserves_whitespace :: proc(t: ^testing.T) {
	buf: [256]u8
	// Trailing space before the newline is significant to some callers
	// (git config values); raw capture must keep both bytes.
	out, _, ok := exec_cmd_capture_status(
		"printf",
		[]string{"printf", "value \n"},
		buf[:],
		true,
		false,
	)
	testing.expect(t, ok, "printf must succeed")
	testing.expect_value(t, out, "value \n")
}

@(test)
test_exec_cmd_async_env_overrides_child_only :: proc(t: ^testing.T) {
	// The override reaches the child (exit 0 only when it matches) via
	// a PATH-resolved bare name, without mutating this process.
	pid, fork_ok := exec_cmd_async_env(
		"sh",
		[]string{"sh", "-c", `[ "$UBREW_TEST_ENV" = "child-only" ]`},
		[]string{"UBREW_TEST_ENV=child-only"},
	)
	testing.expect(t, fork_ok, "fork of sh must succeed")
	if fork_ok {
		testing.expect(t, wait_pid_ok(pid), "child must see the override")
	}
	// Unset form removes the variable for the child.
	pid2, fork_ok2 := exec_cmd_async_env(
		"sh",
		[]string{"sh", "-c", `[ -z "${HOME+x}" ]`},
		[]string{"HOME"},
	)
	testing.expect(t, fork_ok2, "fork of sh must succeed (unset)")
	if fork_ok2 {
		testing.expect(t, wait_pid_ok(pid2), "child must not see HOME")
	}
}

@(test)
test_peek_child_exit_does_not_reap :: proc(t: ^testing.T) {
	pid, fork_ok := exec_cmd_async("true", []string{"true"})
	testing.expect(t, fork_ok, "fork of `true` must succeed")
	if !fork_ok do return
	exited := false
	ok := false
	for _ in 0 ..< 2000 {
		exited, ok = peek_child_exit(pid)
		if exited do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, exited, "peek must report exit")
	testing.expect(t, ok, "peek must report clean exit")
	// Still reapable afterwards: the peek left the zombie (and its
	// process-group ID) reserved.
	done, reap_ok := try_reap_pid(pid)
	testing.expect(t, done && reap_ok, "child must still reap after peek")
}
