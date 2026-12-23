package platform

import "core:testing"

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
