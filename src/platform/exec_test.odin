package platform

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:sync"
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
	peek := Child_Exit_Peek.Running
	for _ in 0 ..< 2000 {
		peek = peek_child_exit(pid)
		if peek != .Running do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, peek == .Exited_Ok, "peek must report clean exit")
	// Still reapable afterwards: the peek left the zombie (and its
	// process-group ID) reserved.
	done, reap_ok := try_reap_pid(pid)
	testing.expect(t, done && reap_ok, "child must still reap after peek")
	// A PID we do not own (ECHILD, as under SIGCHLD=SIG_IGN
	// auto-reap) is Lost, not a confirmed failed exit: callers must
	// retire it without signalling a possibly reused PID/group.
	testing.expect(t, peek_child_exit(posix.getpid()) == .Lost, "non-child pid must peek as Lost")
	// The status variant reports the exit code without reaping.
	pid2, fork_ok2 := exec_cmd_async("sh", []string{"sh", "-c", "exit 7"})
	testing.expect(t, fork_ok2, "fork of sh must succeed")
	if fork_ok2 {
		peek2 := Child_Exit_Peek.Running
		code2 := -1
		for _ in 0 ..< 2000 {
			peek2, code2 = peek_child_exit_status(pid2)
			if peek2 != .Running do break
			time.sleep(1 * time.Millisecond)
		}
		testing.expect(t, peek2 == .Exited_Failed, "peek status must report failed exit")
		testing.expect_value(t, code2, 7)
		done2, _ := try_reap_pid(pid2)
		testing.expect(t, done2, "child must still reap after status peek")
	}
}

@(test)
test_path_search_dirs_absent_vs_empty :: proc(t: ^testing.T) {
	// Absent PATH keeps execvp's default search path; explicitly
	// empty PATH is a single empty element (current directory).
	absent := path_search_dirs("", false)
	testing.expect(t, len(absent) >= 2, "absent PATH must use the default search path")
	found_bin := false
	for dir in absent {
		if dir == "/bin" || dir == "/usr/bin" {
			found_bin = true
		}
	}
	testing.expect(t, found_bin, "default search path must include /bin or /usr/bin")
	empty := path_search_dirs("", true)
	testing.expect_value(t, len(empty), 1)
	testing.expect_value(t, empty[0], "")
	set := path_search_dirs("/opt/bin::/usr/bin", true)
	testing.expect_value(t, len(set), 3)
	testing.expect_value(t, set[1], "")
}

@(test)
test_path_candidate_fits_and_overlong_entry_skipped :: proc(t: ^testing.T) {
	// Boundary: candidate length (dir + "/" + bin) must stay
	// under PATH_MAX, which counts the terminating NUL. An empty
	// dir element spells "." in the candidate.
	testing.expect(t, path_candidate_fits("/usr/bin", "git"), "ordinary candidate fits")
	testing.expect(t, path_candidate_fits("", "git"), "empty dir candidate fits")
	at_limit := strings.repeat("a", posix.PATH_MAX - len("/git"), context.temp_allocator)
	testing.expect(t, !path_candidate_fits(at_limit, "git"), "candidate at PATH_MAX does not fit")
	under_limit := strings.repeat("a", posix.PATH_MAX - len("/git") - 1, context.temp_allocator)
	testing.expect(t, path_candidate_fits(under_limit, "git"), "candidate under PATH_MAX fits")

	// Integration: an overlong PATH entry before the real
	// directory is skipped as execvp skips it, instead of
	// stopping the manual search on ENAMETOOLONG.
	dir, derr := os.make_directory_temp("", "ubrew-exec-path-overlong-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	real := fmt.tprintf("%s/tool", dir)
	script := "#!/bin/sh\n[ \"$UBREW_TEST_ENV\" = \"child-only\" ]\n"
	testing.expect(t, os.write_entire_file_from_string(real, script) == nil, "write real tool")
	_ = posix.chmod(strings.clone_to_cstring(real, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	overlong := strings.repeat("a", posix.PATH_MAX + 64, context.temp_allocator)
	search_path := fmt.tprintf("%s:%s", overlong, dir)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork must succeed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		_ = os.set_env("PATH", search_path)
		child_pid, fork_ok := exec_cmd_async_env("tool", []string{"tool"}, []string{"UBREW_TEST_ENV=child-only"})
		if !fork_ok || !wait_pid_ok(child_pid) {
			posix._exit(1) // overlong entry stopped the search
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "overlong PATH entry skipped (status %d)", status)
}

@(test)
test_exec_cmd_async_env_child_path_search_skips_unusable :: proc(t: ^testing.T) {
	// PATH lookup for env-override spawns happens in the child (the
	// parent must not stat/access PATH entries: a stalled mount
	// would block the supervisor before fork). The child execve's
	// candidates in order: a directory named like the program and
	// a non-executable file must not shadow the real executable
	// later in PATH, and the env override still reaches it.
	dir, derr := os.make_directory_temp("", "ubrew-exec-path-search-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	dir1 := fmt.tprintf("%s/one", dir)
	dir2 := fmt.tprintf("%s/two", dir)
	dir3 := fmt.tprintf("%s/three", dir)
	path_dirs := []string{dir1, dir2, dir3}
	for d in path_dirs {
		testing.expect(t, os.make_directory(d) == nil, "make PATH dir")
	}
	// Directory candidate first, non-executable file second.
	testing.expect(t, os.make_directory(fmt.tprintf("%s/tool", dir1)) == nil, "make directory candidate")
	testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/tool", dir2), "exit 9\n") == nil, "write non-executable candidate")
	real := fmt.tprintf("%s/tool", dir3)
	script := "#!/bin/sh\n[ \"$UBREW_TEST_ENV\" = \"child-only\" ]\n"
	testing.expect(t, os.write_entire_file_from_string(real, script) == nil, "write real tool")
	_ = posix.chmod(strings.clone_to_cstring(real, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})

	// Mutating PATH in this process would race the parallel
	// platform tests that spawn sh/sleep/printf by bare name, so
	// the PATH-dependent spawns run in a forked child that sets
	// PATH for itself only.
	search_path := fmt.tprintf("%s:%s:%s", dir1, dir2, dir3)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork must succeed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		_ = os.set_env("PATH", search_path)
		child_pid, fork_ok := exec_cmd_async_env("tool", []string{"tool"}, []string{"UBREW_TEST_ENV=child-only"})
		if !fork_ok || !wait_pid_ok(child_pid) {
			posix._exit(1) // search did not reach the real executable
		}
		// No usable candidate anywhere: the spawn child exits
		// nonzero rather than the parent refusing synchronously.
		missing_pid, missing_fork_ok := exec_cmd_async_env("ubrew-nonexistent-tool-xyz", []string{"ubrew-nonexistent-tool-xyz"}, []string{"UBREW_TEST_ENV=child-only"})
		if !missing_fork_ok || wait_pid_ok(missing_pid) {
			posix._exit(2)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "child PATH search skips unusable candidates (status %d)", status)
}

@(test)
test_exec_cmd_async_env_enoexec_shell_fallback :: proc(t: ^testing.T) {
	// An executable text wrapper without a shebang execve-fails with
	// ENOEXEC; execvp retries it through /bin/sh. The env-override
	// path must retain that fallback, with the rebuilt child
	// environment and the original arguments ($1, $0 = wrapper).
	dir, derr := os.make_directory_temp("", "ubrew-exec-enoexec-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	wrapper := fmt.tprintf("%s/wrapper", dir)
	// BASH_ENV must not run: the fallback invokes /bin/sh as argv[0],
	// so a Bash-as-sh stays in POSIX mode (a wrapper-path argv[0]
	// would source BASH_ENV and exit 23 before the wrapper).
	bash_env := fmt.tprintf("%s/bash-env", dir)
	testing.expect(t, os.write_entire_file_from_string(bash_env, "exit 23\n") == nil, "write BASH_ENV trap")
	script := fmt.tprintf(`[ "$UBREW_TEST_ENV" = "child-only" ] && [ "$1" = "hello" ] && [ "$0" = "%s" ]`, wrapper)
	testing.expect(t, os.write_entire_file_from_string(wrapper, script) == nil, "write wrapper")
	_ = posix.chmod(strings.clone_to_cstring(wrapper, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR})
	pid, fork_ok := exec_cmd_async_env(wrapper, []string{wrapper, "hello"}, []string{"UBREW_TEST_ENV=child-only", fmt.tprintf("BASH_ENV=%s", bash_env)})
	testing.expect(t, fork_ok, "fork of wrapper must succeed")
	if fork_ok {
		testing.expect(t, wait_pid_ok(pid), "no-shebang wrapper must run via shell fallback with child env")
	}
}

@(test)
test_exec_error_continues_search :: proc(t: ^testing.T) {
	// Candidate-local lookup failures: execvp tries the next PATH entry.
	continuing := []posix.Errno{.ENOENT, .ENOTDIR, .EACCES, .EISDIR, .ESTALE}
	for err in continuing {
		testing.expect(t, exec_error_continues_search(err), "candidate-local error continues search")
	}
	// Fatal errors stop the search instead of running a lower-priority
	// program: ETXTBSY (selected candidate open for writing) above all.
	fatal := []posix.Errno{.ETXTBSY, .ENOMEM, .EFAULT, .EIO, .ENOEXEC, .ELOOP, .EINVAL, .ENAMETOOLONG, .EPERM}
	for err in fatal {
		testing.expect(t, !exec_error_continues_search(err), "fatal error stops search")
	}
}

@(test)
test_exec_cmd_capture_bounded_times_out_and_completes :: proc(t: ^testing.T) {
	buf: [256]u8
	out, _, completed := exec_cmd_capture_bounded(
		"printf",
		[]string{"printf", "hello"},
		buf[:],
		5 * time.Second,
	)
	testing.expect(t, completed, "fast command completes")
	testing.expect_value(t, out, "hello")
	// Missing key style: nonzero exit still completes with empty output.
	out, _, completed = exec_cmd_capture_bounded("false", []string{"false"}, buf[:], 5 * time.Second)
	testing.expect(t, completed, "nonzero exit completes")
	testing.expect_value(t, out, "")
	// Exec failure is distinct: it must not read as absent
	// configuration (empty completed output), while the nonzero
	// exit above still completes.
	_, _, completed3, exec_failed := exec_cmd_capture_bounded_exec(
		"ubrew-nonexistent-binary-xyz", []string{"ubrew-nonexistent-binary-xyz"}, buf[:], 5 * time.Second)
	testing.expect(t, exec_failed, "nonexistent binary reports exec failure")
	testing.expect(t, !completed3, "exec failure does not complete")
	_, _, completed3, exec_failed = exec_cmd_capture_bounded_exec("false", []string{"false"}, buf[:], 5 * time.Second)
	testing.expect(t, completed3 && !exec_failed, "executed nonzero exit is not exec failure")
	// Exit status is exposed separately from completion, so git
	// config readers can tell an absent key (1) from a fatal
	// configuration error (128) instead of treating both as empty.
	_, _, completed4, exec_failed4, exit_code := exec_cmd_capture_bounded_status("sh", []string{"sh", "-c", "exit 128"}, buf[:], 5 * time.Second)
	testing.expect(t, completed4 && !exec_failed4, "fatal exit still completes")
	testing.expect_value(t, exit_code, 128)
	_, _, _, _, exit_code = exec_cmd_capture_bounded_status("sh", []string{"sh", "-c", "exit 1"}, buf[:], 5 * time.Second)
	testing.expect_value(t, exit_code, 1)
	out5, _, _, _, exit_code5 := exec_cmd_capture_bounded_status("printf", []string{"printf", "value"}, buf[:], 5 * time.Second)
	testing.expect_value(t, out5, "value")
	testing.expect_value(t, exit_code5, 0)
	_, _, _, exec_failed6, exit_code6 := exec_cmd_capture_bounded_status("ubrew-nonexistent-binary-xyz", []string{"ubrew-nonexistent-binary-xyz"}, buf[:], 5 * time.Second)
	testing.expect(t, exec_failed6, "exec failure reported with status variant")
	testing.expect_value(t, exit_code6, -1)
	// A hanging command is killed at the bound instead of
	// blocking: the live leader and its descendant must both
	// terminate, not merely return incomplete after the reap
	// grace (which a missing group kill would also satisfy).
	// The bound is generous so the leader records both PIDs
	// even under parallel-test load.
	dir, derr := os.make_directory_temp("", "ubrew-capture-timeout-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr == nil {
		pid_file := fmt.tprintf("%s/pids", dir)
		start := time.tick_now()
		_, _, completed = exec_cmd_capture_bounded(
			"sh",
			[]string{"sh", "-c", `sleep 30 & printf '%s %s' "$$" "$!" > "$1"; wait`, "sh", pid_file},
			buf[:],
			1 * time.Second,
		)
		testing.expect(t, !completed, "hanging command does not complete")
		testing.expect(t, time.tick_since(start) < 5 * time.Second, "timeout returns promptly")
		leader_pid, descendant_pid := capture_test_read_pids(pid_file)
		testing.expectf(t, leader_pid > 0 && descendant_pid > 0 && leader_pid != descendant_pid, "leader/descendant pids recorded, got %d/%d", leader_pid, descendant_pid)
		leader_terminated, descendant_terminated, leader_pid_identity, descendant_pid_identity := capture_test_wait_terminated(leader_pid, descendant_pid)
		capture_test_cleanup_pids(leader_pid, descendant_pid, reap_leader = true, leader_terminated = leader_terminated, descendant_terminated = descendant_terminated, leader_identity = leader_pid_identity, descendant_identity = descendant_pid_identity)
		testing.expect(t, leader_terminated, "timeout must kill the live leader")
		testing.expect(t, descendant_terminated, "timeout must kill the leader's descendant")
		_ = os.remove_all(dir)
		delete(dir)
	}
	// Leader exits while a background helper still owns stdout:
	// the leader stays unreaped (reserving its group ID) until
	// the deadline cleanup kills the helper's group, then is
	// reaped. The helper must terminate, not outlive the bound.
	dir2, derr2 := os.make_directory_temp("", "ubrew-capture-orphan-*", context.allocator)
	testing.expect(t, derr2 == nil, "make_directory_temp orphan")
	if derr2 == nil {
		pid_file2 := fmt.tprintf("%s/pids", dir2)
		start2 := time.tick_now()
		_, _, completed_orphan := exec_cmd_capture_bounded(
			"sh",
			[]string{"sh", "-c", `sleep 30 & printf '%s %s' "$$" "$!" > "$1"; exit 7`, "sh", pid_file2},
			buf[:],
			1 * time.Second,
		)
		testing.expect(t, !completed_orphan, "stdout-holding helper does not complete")
		testing.expect(t, time.tick_since(start2) < 5 * time.Second, "orphan timeout returns promptly")
		leader2, helper2 := capture_test_read_pids(pid_file2)
		testing.expectf(t, leader2 > 0 && helper2 > 0 && leader2 != helper2, "leader/helper pids recorded, got %d/%d", leader2, helper2)
		leader_term2, helper_term2, leader2_identity, helper2_identity := capture_test_wait_terminated(leader2, helper2)
		capture_test_cleanup_pids(leader2, helper2, reap_leader = true, leader_terminated = leader_term2, descendant_terminated = helper_term2, leader_identity = leader2_identity, descendant_identity = helper2_identity)
		testing.expect(t, leader_term2, "exited leader is reaped after cleanup")
		testing.expect(t, helper_term2, "deadline must kill stdout-holding helper")
		_ = os.remove_all(dir2)
		delete(dir2)
	}
	// Raw capture preserves significant whitespace, as git config
	// values require.
	out, _, completed = exec_cmd_capture_bounded("printf", []string{"printf", "value \n"}, buf[:], 5 * time.Second, true, false)
	testing.expect(t, completed, "raw printf completes")
	testing.expect_value(t, out, "value \n")
	// Output past the buffer reports truncation and still completes
	// (the child is drained, not SIGPIPEd).
	small: [8]u8
	_, truncated, completed2 := exec_cmd_capture_bounded("printf", []string{"printf", "0123456789abcdef"}, small[:], 5 * time.Second)
	testing.expect(t, completed2 && truncated, "oversized output truncates and completes")
}

@(test)
test_exec_cmd_capture_closed_stdio :: proc(t: ^testing.T) {
	// With stdin and stdout closed, the capture pipe occupies
	// descriptors 0 and 1: dup2(1, 1) is a no-op and a following
	// close(1) would close the capture writer, reporting completed
	// empty output. Setup descriptors must move above stdio first.
	// Forked because closing stdio is process-wide.
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.close(posix.FD(0))
		posix.close(posix.FD(1))
		buf: [256]u8
		output, _, completed := exec_cmd_capture_bounded("printf", []string{"printf", "captured"}, buf[:], 5 * time.Second)
		if !completed || output != "captured" {
			posix._exit(3)
		}
		// The unbounded capture has the same descriptor hazard.
		output2, _ := exec_cmd_capture("printf", []string{"printf", "again"}, buf[:])
		if output2 != "again" {
			posix._exit(4)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "capture works with closed stdio (status %d)", status)
}

@(test)
test_exec_cmd_capture_bounded_cancellation :: proc(t: ^testing.T) {
	// Fork: the child arms the cancellation guard (as the pull
	// supervisors do), a signaler delivers SIGTERM while a hanging
	// capture is in flight, and the capture must abort promptly
	// instead of blocking until its timeout. Running this in the
	// test process would install a process-wide handler.
	register_active_child_pid(posix.getpid())
	unregister_active_child_pid(posix.getpid())
	dir, derr := os.make_directory_temp("", "ubrew-capture-cancel-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	pid_file := fmt.tprintf("%s/pids", dir)
	pid_file_cstr := strings.clone_to_cstring(pid_file, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		_ = os.remove_all(dir)
		delete(dir)
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.signal(.SIGINT, auto_cast posix.SIG_DFL)
		posix.signal(.SIGTERM, auto_cast posix.SIG_DFL)
		guard := install_cancellation_handler()
		signaler := posix.fork()
		if signaler == 0 {
			// Async-signal-safe calls only post-fork. Wait
			// until the leader has recorded its PIDs so the
			// cancellation cannot land before the descendant
			// exists, however loaded the parallel tests are.
			ts := posix.timespec{tv_sec = 0, tv_nsec = 1_000_000}
			for _ in 0 ..< 5000 {
				if posix.access(pid_file_cstr) == .OK {
					break
				}
				_ = posix.nanosleep(&ts, nil)
			}
			ts = posix.timespec{tv_sec = 0, tv_nsec = 100_000_000}
			_ = posix.nanosleep(&ts, nil)
			posix.kill(posix.getppid(), .SIGTERM)
			posix._exit(0)
		}
		if signaler < 0 {
			posix._exit(2)
		}
		buf: [256]u8
		start := time.tick_now()
		_, _, completed := exec_cmd_capture_bounded(
			"sh",
			[]string{"sh", "-c", `sleep 30 & printf '%s %s' "$$" "$!" > "$1"; wait`, "sh", pid_file},
			buf[:],
			30 * time.Second,
		)
		elapsed := time.tick_since(start)
		status: c.int
		_ = posix.waitpid(signaler, &status, nil)
		failure := 0
		if completed {
			failure = 3
		} else if elapsed >= 10 * time.Second {
			failure = 4 // blocked past the cancellation
		} else if _, cancelled := cancellation_requested(); !cancelled {
			failure = 5
		}
		// Cancellation must kill the live leader's whole
		// group, not just return incomplete; clean up either
		// way so a failure cannot leak the sleepers.
		leader_pid, descendant_pid := capture_test_read_pids(pid_file)
		if failure == 0 && (leader_pid <= 0 || descendant_pid <= 0 || leader_pid == descendant_pid) {
			failure = 6
		}
		leader_terminated, descendant_terminated, leader_pid_identity, descendant_pid_identity := capture_test_wait_terminated(leader_pid, descendant_pid)
		capture_test_cleanup_pids(leader_pid, descendant_pid, reap_leader = true, leader_terminated = leader_terminated, descendant_terminated = descendant_terminated, leader_identity = leader_pid_identity, descendant_identity = descendant_pid_identity)
		if failure == 0 && !leader_terminated {
			failure = 7
		}
		if failure == 0 && !descendant_terminated {
			failure = 8
		}
		_, _ = restore_cancellation_handler(guard)
		posix._exit(i32(failure))
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	leader_pid, descendant_pid := capture_test_read_pids(pid_file)
	parent_leader_term, parent_desc_term, parent_leader_id, parent_desc_id := capture_test_wait_terminated(leader_pid, descendant_pid)
	capture_test_cleanup_pids(leader_pid, descendant_pid, leader_terminated = parent_leader_term, descendant_terminated = parent_desc_term, leader_identity = parent_leader_id, descendant_identity = parent_desc_id)
	_ = os.remove_all(dir)
	delete(dir)
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "bounded capture aborted on cancellation and killed leader group (status %d)", status)
}

@(test)
test_exec_cmd_capture_bounded_sigchld_ignored :: proc(t: ^testing.T) {
	// With SIGCHLD inherited as SIG_IGN the capture leader
	// auto-reaps: ownership is lost before the deadline, so the
	// timeout path must retire it without signalling its retired
	// PID/group (which may have been reused), while a leader still
	// running at the deadline is killed as usual. Forked because
	// the disposition is process-wide and tests run in parallel.
	dir, derr := os.make_directory_temp("", "ubrew-capture-sigchld-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	pid_file := fmt.tprintf("%s/pids", dir)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		_ = os.remove_all(dir)
		delete(dir)
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN)
		buf: [256]u8
		// Leader exits at once (auto-reaped, .Lost); a helper keeps
		// stdout open past the deadline. Must report not-completed
		// promptly, signalling neither PID nor group.
		start := time.tick_now()
		_, _, completed := exec_cmd_capture_bounded(
			"sh",
			[]string{"sh", "-c", `(sleep 1; printf late) & printf early`},
			buf[:],
			300 * time.Millisecond,
		)
		if completed {
			posix._exit(3)
		}
		if time.tick_since(start) >= 5 * time.Second {
			posix._exit(4)
		}
		// Leader still running at the deadline: ownership is
		// established by the peek, so the group kill proceeds and
		// the capture returns promptly instead of waiting out
		// sleep. Verify the leader and its descendant actually
		// terminated, not just the incomplete return; the bound
		// is generous so both PIDs are recorded under load.
		start = time.tick_now()
		_, _, completed = exec_cmd_capture_bounded(
			"sh",
			[]string{"sh", "-c", `sleep 30 & printf '%s %s' "$$" "$!" > "$1"; wait`, "sh", pid_file},
			buf[:],
			1 * time.Second,
		)
		failure := 0
		if completed {
			failure = 5
		} else if time.tick_since(start) >= 5 * time.Second {
			failure = 6
		}
		leader_pid, descendant_pid := capture_test_read_pids(pid_file)
		if failure == 0 && (leader_pid <= 0 || descendant_pid <= 0 || leader_pid == descendant_pid) {
			failure = 7
		}
		leader_terminated, descendant_terminated, leader_pid_identity, descendant_pid_identity := capture_test_wait_terminated(leader_pid, descendant_pid)
		capture_test_cleanup_pids(leader_pid, descendant_pid, reap_leader = true, leader_terminated = leader_terminated, descendant_terminated = descendant_terminated, leader_identity = leader_pid_identity, descendant_identity = descendant_pid_identity)
		if failure == 0 && !leader_terminated {
			failure = 8
		}
		if failure == 0 && !descendant_terminated {
			failure = 9
		}
		posix._exit(i32(failure))
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	leader_pid, descendant_pid := capture_test_read_pids(pid_file)
	parent_leader_term, parent_desc_term, parent_leader_id, parent_desc_id := capture_test_wait_terminated(leader_pid, descendant_pid)
	capture_test_cleanup_pids(leader_pid, descendant_pid, leader_terminated = parent_leader_term, descendant_terminated = parent_desc_term, leader_identity = parent_leader_id, descendant_identity = parent_desc_id)
	_ = os.remove_all(dir)
	delete(dir)
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "SIG_IGN bounded capture retired lost leader and killed running leader group (status %d)", status)
}

@(private)
capture_test_pid_running :: proc(pid: int) -> bool {
	if pid <= 0 {
		return false
	}
	if posix.kill(posix.pid_t(pid), .NONE) != .OK {
		return false
	}
	when ODIN_OS == .Linux {
		stat_path := fmt.tprintf("/proc/%d/stat", pid)
		data, err := os.read_entire_file(stat_path, context.allocator)
		if err != nil {
			// kill(pid, 0) just succeeded, so the process
			// exists; a stat read error (race, permissions)
			// proves nothing about termination. Report
			// running/unknown for polling and let the next
			// poll's kill(pid, 0) confirm disappearance. This
			// unknown must never become a SIGKILL decision:
			// capture_test_cleanup_pids signals only on
			// capture_test_pid_confirmed_running.
			return true
		}
		defer delete(data, context.allocator)
		text := string(data)
		if idx := strings.last_index(text, ")"); idx >= 0 && idx + 2 < len(text) {
			if text[idx + 2] == 'Z' {
				return false // zombie: terminated, awaiting reap
			}
		}
	}
	return true
}

// capture_test_pid_confirmed_running is the kill-decision form of
// capture_test_pid_running: it returns true only when the recorded
// PID is confirmed to be a live (non-zombie) process, never on an
// unknown state. On Linux a /proc stat read or parse failure is
// unknown — the PID may already have been reaped and reused — so
// it reports false and cleanup does not signal it. Off Linux there
// is no /proc state to consult, so a successful kill(pid, 0) is
// the confirmation (a zombie still answers it, and a zombie's PID
// cannot have been reused).
@(private)
capture_test_pid_confirmed_running :: proc(pid: int) -> bool {
	if pid <= 0 {
		return false
	}
	if posix.kill(posix.pid_t(pid), .NONE) != .OK {
		return false
	}
	when ODIN_OS == .Linux {
		data, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.allocator)
		if err != nil {
			return false // unknown: never signal on a read failure
		}
		defer delete(data, context.allocator)
		text := string(data)
		idx := strings.last_index(text, ")")
		if idx < 0 || idx + 2 >= len(text) {
			return false // unparseable state: unknown
		}
		return text[idx + 2] != 'Z'
	}
	return true
}

// capture_test_read_pids reads one or two space-separated PIDs
// recorded by a capture leader (`printf '%s %s' "$$" "$!"`);
// missing/unparseable entries come back 0.
@(private)
capture_test_read_pids :: proc(path: string) -> (int, int) {
	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return 0, 0
	}
	defer delete(data, context.allocator)
	pids: [2]int
	parts := strings.split(strings.trim_space(string(data)), " ", context.temp_allocator)
	for part, i in parts {
		if i >= len(pids) {
			break
		}
		if parsed, ok := strconv.parse_int(part); ok {
			pids[i] = int(parsed)
		}
	}
	return pids[0], pids[1]
}

// capture_test_pid_identity returns a start-time identity for
// pid (Linux /proc stat field 22), or "" where unavailable. A
// PID confirmed terminated must never be signalled again: it
// may already have been reused. A PID not confirmed terminated
// is signalled only when its identity still matches the one
// captured while the fixture was known to own it, so a death
// plus reuse between the wait and cleanup cannot turn cleanup
// into SIGKILL against an unrelated process.
@(private)
capture_test_pid_identity :: proc(pid: int) -> string {
	if pid <= 0 {
		return ""
	}
	when ODIN_OS == .Linux {
		data, err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.allocator)
		if err != nil {
			return ""
		}
		defer delete(data, context.allocator)
		text := string(data)
		idx := strings.last_index(text, ")")
		if idx < 0 || idx + 2 >= len(text) {
			return ""
		}
		// Tokens after ") " start at field 3 (state);
		// starttime is field 22, token index 19.
		fields := strings.split(text[idx + 2:], " ", context.temp_allocator)
		if len(fields) <= 19 {
			return ""
		}
		return strings.clone(fields[19], context.temp_allocator)
	}
	return ""
}

// capture_test_wait_terminated polls until both PIDs have
// terminated (a 0 PID counts as terminated), up to ~2s so an
// orphaned descendant's reparenting reap can land. Each result
// is reported separately so a live leader and a surviving
// descendant fail distinctly. The identities captured before
// polling accompany the results for capture_test_cleanup_pids.
@(private)
capture_test_wait_terminated :: proc(leader_pid, descendant_pid: int) -> (bool, bool, string, string) {
	leader_identity := capture_test_pid_identity(leader_pid)
	descendant_identity := capture_test_pid_identity(descendant_pid)
	for _ in 0 ..< 2000 {
		leader_done := !capture_test_pid_running(leader_pid)
		descendant_done := !capture_test_pid_running(descendant_pid)
		if leader_done && descendant_done {
			return true, true, leader_identity, descendant_identity
		}
		time.sleep(1 * time.Millisecond)
	}
	return !capture_test_pid_running(leader_pid), !capture_test_pid_running(descendant_pid),
		leader_identity, descendant_identity
}

// capture_test_cleanup_pids kills any of the recorded PIDs
// still running, so a failed termination assertion cannot leak
// sleepers into the parallel tests. PIDs the wait confirmed
// terminated are never signalled (the PID may have been
// reused); the rest are signalled only on a confirmed-live
// process whose identity still matches. With reap_leader the
// leader is this process's child and is reaped here (on macOS
// a zombie still answers kill(pid, 0), so reaping is also what
// lets the termination poll observe it gone); without it the
// leader is a grandchild and only direct kills are safe.
@(private)
capture_test_cleanup_pids :: proc(
	leader_pid, descendant_pid: int,
	reap_leader := false,
	leader_terminated := false,
	descendant_terminated := false,
	leader_identity := "",
	descendant_identity := "",
) {
	signal_if_ours :: proc(pid: int, terminated: bool, identity: string) {
		if terminated {
			return
		}
		if identity != "" && capture_test_pid_identity(pid) != identity {
			return // died and the PID was reused: not ours
		}
		if capture_test_pid_confirmed_running(pid) {
			_ = posix.kill(posix.pid_t(pid), .SIGKILL)
		}
	}
	signal_if_ours(descendant_pid, descendant_terminated, descendant_identity)
	signal_if_ours(leader_pid, leader_terminated, leader_identity)
	done :: proc(pid: int, terminated: bool, identity: string) -> bool {
		if terminated {
			return true
		}
		if identity != "" && capture_test_pid_identity(pid) != identity {
			return true // reused PID is not the fixture
		}
		return !capture_test_pid_running(pid)
	}
	for _ in 0 ..< 2000 {
		if reap_leader && leader_pid > 0 && !leader_terminated {
			status: c.int
			_ = posix.waitpid(posix.pid_t(leader_pid), &status, {.NOHANG})
		}
		if done(leader_pid, leader_terminated, leader_identity) &&
		   done(descendant_pid, descendant_terminated, descendant_identity) {
			return
		}
		time.sleep(1 * time.Millisecond)
	}
}

@(test)
test_exec_cmd_capture_bounded_waits_for_background_helper_output :: proc(t: ^testing.T) {
	// The leader exits immediately while a background helper still
	// owns stdout and writes later. EAGAIN after the leader is
	// reaped is not EOF: the capture must keep polling within the
	// bound and return the helper's output, not completed=true
	// with only the leader's prefix.
	buf: [256]u8
	out, _, completed := exec_cmd_capture_bounded(
		"sh",
		[]string{"sh", "-c", `(sleep 0.3; printf late) & printf early`},
		buf[:],
		5 * time.Second,
	)
	testing.expect(t, completed, "capture completes once helper closes stdout")
	testing.expect_value(t, out, "earlylate")
}

@(test)
test_exec_cmd_capture_bounded_deadline_kills_orphaned_helper :: proc(t: ^testing.T) {
	// Leader exits at once; the background helper keeps stdout open
	// past the deadline. The capture must report not-completed and
	// kill the orphaned process group instead of leaving the
	// helper running.
	dir, derr := os.make_directory_temp("", "ubrew-capture-helper-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	pid_file := fmt.tprintf("%s/helper.pid", dir)
	buf: [256]u8
	start := time.tick_now()
	_, _, completed := exec_cmd_capture_bounded(
		"sh",
		[]string{"sh", "-c", `sleep 30 & printf %s $! > "$1"; printf early`, "sh", pid_file},
		buf[:],
		300 * time.Millisecond,
	)
	testing.expect(t, !completed, "helper past deadline does not complete")
	testing.expect(t, time.tick_since(start) < 5 * time.Second, "deadline returns promptly")
	helper_pid, _ := capture_test_read_pids(pid_file)
	testing.expectf(t, helper_pid > 0, "helper pid recorded, got %d", helper_pid)
	if helper_pid <= 0 do return
	terminated, _, helper_pid_identity, _ := capture_test_wait_terminated(helper_pid, 0)
	capture_test_cleanup_pids(helper_pid, 0, leader_terminated = terminated, leader_identity = helper_pid_identity)
	testing.expect(t, terminated, "orphaned helper must be killed at the deadline")
}

@(test)
test_exec_cmd_capture_bounded_deadline_bounds_continuous_helper :: proc(t: ^testing.T) {
	// Leader exits at once; a background helper writes continuously,
	// so the post-exit drain never sees EAGAIN/EOF. The deadline must
	// still bound the capture and kill the helper's group — verified
	// by the helper's recorded PID, not just the prompt return.
	dir, derr := os.make_directory_temp("", "ubrew-capture-continuous-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	pid_file := fmt.tprintf("%s/helper.pid", dir)
	buf: [256]u8
	start := time.tick_now()
	_, _, completed := exec_cmd_capture_bounded(
		"sh",
		[]string{"sh", "-c", `(while :; do printf x; done) & printf %s $! > "$1"; printf early`, "sh", pid_file},
		buf[:],
		300 * time.Millisecond,
	)
	testing.expect(t, !completed, "continuous helper past deadline does not complete")
	testing.expect(t, time.tick_since(start) < 5 * time.Second, "deadline bounds the post-exit drain")
	helper_pid, _ := capture_test_read_pids(pid_file)
	testing.expectf(t, helper_pid > 0, "helper pid recorded, got %d", helper_pid)
	if helper_pid <= 0 do return
	terminated, _, helper_pid_identity, _ := capture_test_wait_terminated(helper_pid, 0)
	capture_test_cleanup_pids(helper_pid, 0, leader_terminated = terminated, leader_identity = helper_pid_identity)
	testing.expect(t, terminated, "continuous helper must be killed at the deadline")
}

@(test)
test_exec_cmd_async_detached_has_no_controlling_terminal :: proc(t: ^testing.T) {
	// A detached child (tap pulls) runs in its own session with no
	// controlling terminal, so a descendant prompt on /dev/tty —
	// e.g. an SSH jump-host process BatchMode does not reach —
	// fails fast instead of SIGTTIN-stopping the background group.
	dir, derr := os.make_directory_temp("", "ubrew-detached-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	result_file := fmt.tprintf("%s/result", dir)
	script := `if (: < /dev/tty) 2>/dev/null; then printf tty > "$1"; else printf notty > "$1"; fi; sleep 30`
	pid, fork_ok := exec_cmd_async_env("sh", []string{"sh", "-c", script, "sh", result_file}, nil, detach_from_terminal = true)
	testing.expect(t, fork_ok, "detached fork must succeed")
	if !fork_ok do return
	defer {
		_ = kill_live_process_group(pid, .SIGKILL)
		_ = wait_pid_ok(pid)
	}
	result := ""
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(result_file, context.allocator); rerr == nil && len(data) > 0 {
			result = strings.clone(string(data), context.temp_allocator)
			delete(data, context.allocator)
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect_value(t, result, "notty")
	testing.expect_value(t, posix.getsid(pid), pid)
	testing.expect_value(t, posix.getpgid(pid), pid)
}

@(test)
test_exec_cmd_async_ignores_sigttou :: proc(t: ^testing.T) {
	// A supervised child in its own background process group
	// inherits the controlling terminal; with TOSTOP set its
	// writes would SIGTTOU-stop it. The child must ignore
	// SIGTTOU (disposition survives exec) so output keeps
	// flowing: it signals itself and must still run to write
	// the result. Poll with a deadline so a regression stops
	// the test instead of hanging it.
	dir, derr := os.make_directory_temp("", "ubrew-sigttou-*", context.allocator)
	testing.expect(t, derr == nil, "make_directory_temp")
	if derr != nil do return
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	result_file := fmt.tprintf("%s/result", dir)
	script := `kill -TTOU $$; printf alive > "$1"`
	pid, fork_ok := exec_cmd_async("sh", []string{"sh", "-c", script, "sh", result_file})
	testing.expect(t, fork_ok, "fork must succeed")
	if !fork_ok do return
	result := ""
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(result_file, context.allocator); rerr == nil && len(data) > 0 {
			result = strings.clone(string(data), context.temp_allocator)
			delete(data, context.allocator)
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if result == "" {
		_ = kill_live_process_group(pid, .SIGKILL)
	}
	testing.expect(t, wait_pid_ok(pid), "child completes")
	testing.expect_value(t, result, "alive")
}

@(test)
test_reset_after_fork_clears_deferred_capture_reaps :: proc(t: ^testing.T) {
	// Simulate a concurrent thread holding the deferred-reap mutex
	// at fork time: the child inherits it locked (the holder does
	// not exist there), so without the reset its first bounded
	// capture would deadlock draining deferred reaps. The reset
	// must also drop the inherited registrations, which name the
	// parent's children.
	defer_capture_reap_pid(posix.getpid()) // inherited-entry stand-in; drained below
	sync.mutex_lock(&deferred_capture_reap_mu)
	pid := posix.fork()
	if pid == 0 {
		reset_active_child_registry_after_fork()
		if len(deferred_capture_reap_pids) != 0 {
			posix._exit(2)
		}
		buf: [64]u8
		out, _, completed := exec_cmd_capture_bounded("printf", []string{"printf", "ok"}, buf[:], 5 * time.Second)
		if !completed || out != "ok" {
			posix._exit(3)
		}
		posix._exit(0)
	}
	sync.mutex_unlock(&deferred_capture_reap_mu)
	testing.expect(t, pid > 0, "fork must succeed")
	if pid > 0 {
		status: c.int
		testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
		testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "fork child reset deferred reaps and captured (status %d)", status)
	}
	// Remove the stand-in entry (not our child: drains as ECHILD).
	drain_deferred_capture_reaps()
}

@(test)
test_pipe_cloexec_sets_close_on_exec :: proc(t: ^testing.T) {
	fds: [2]posix.FD
	testing.expect(t, pipe_cloexec(&fds), "pipe_cloexec succeeds")
	defer {
		posix.close(fds[0])
		posix.close(fds[1])
	}
	for fd in fds {
		flags := posix.fcntl(fd, .GETFD)
		testing.expect(t, flags >= 0 && flags & posix.FD_CLOEXEC != 0, "both ends carry FD_CLOEXEC from creation")
	}
}
