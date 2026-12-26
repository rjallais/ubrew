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
	// A hanging command is killed at the bound instead of blocking.
	start := time.tick_now()
	_, _, completed = exec_cmd_capture_bounded(
		"sleep",
		[]string{"sleep", "30"},
		buf[:],
		200 * time.Millisecond,
	)
	testing.expect(t, !completed, "hanging command does not complete")
	testing.expect(t, time.tick_since(start) < 5 * time.Second, "timeout returns promptly")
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
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.signal(.SIGINT, auto_cast posix.SIG_DFL)
		posix.signal(.SIGTERM, auto_cast posix.SIG_DFL)
		guard := install_cancellation_handler()
		signaler := posix.fork()
		if signaler == 0 {
			// Async-signal-safe calls only post-fork.
			ts := posix.timespec{tv_sec = 0, tv_nsec = 200_000_000}
			_ = posix.nanosleep(&ts, nil)
			posix.kill(posix.getppid(), .SIGTERM)
			posix._exit(0)
		}
		if signaler < 0 {
			posix._exit(2)
		}
		buf: [256]u8
		start := time.tick_now()
		_, _, completed := exec_cmd_capture_bounded("sleep", []string{"sleep", "30"}, buf[:], 30 * time.Second)
		elapsed := time.tick_since(start)
		status: c.int
		_ = posix.waitpid(signaler, &status, nil)
		if completed {
			posix._exit(3)
		}
		if elapsed >= 10 * time.Second {
			posix._exit(4) // blocked past the cancellation
		}
		if _, cancelled := cancellation_requested(); !cancelled {
			posix._exit(5)
		}
		_, _ = restore_cancellation_handler(guard)
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "bounded capture aborted on cancellation (status %d)", status)
}

@(test)
test_exec_cmd_capture_bounded_sigchld_ignored :: proc(t: ^testing.T) {
	// With SIGCHLD inherited as SIG_IGN the capture leader
	// auto-reaps: ownership is lost before the deadline, so the
	// timeout path must retire it without signalling its retired
	// PID/group (which may have been reused), while a leader still
	// running at the deadline is killed as usual. Forked because
	// the disposition is process-wide and tests run in parallel.
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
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
		// the capture returns promptly instead of waiting out sleep.
		start = time.tick_now()
		_, _, completed = exec_cmd_capture_bounded("sleep", []string{"sleep", "30"}, buf[:], 200 * time.Millisecond)
		if completed {
			posix._exit(5)
		}
		if time.tick_since(start) >= 5 * time.Second {
			posix._exit(6)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "SIG_IGN bounded capture retired lost leader and killed running leader (status %d)", status)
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
			return false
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
	helper_pid := 0
	if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil {
		if parsed, ok := strconv.parse_int(strings.trim_space(string(data))); ok {
			helper_pid = int(parsed)
		}
		delete(data, context.allocator)
	}
	testing.expectf(t, helper_pid > 0, "helper pid recorded, got %d", helper_pid)
	if helper_pid <= 0 do return
	terminated := false
	for _ in 0 ..< 2000 {
		if !capture_test_pid_running(helper_pid) {
			terminated = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if !terminated {
		_ = posix.kill(posix.pid_t(helper_pid), .SIGKILL)
	}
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
	helper_pid := 0
	if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil {
		if parsed, ok := strconv.parse_int(strings.trim_space(string(data))); ok {
			helper_pid = int(parsed)
		}
		delete(data, context.allocator)
	}
	testing.expectf(t, helper_pid > 0, "helper pid recorded, got %d", helper_pid)
	if helper_pid <= 0 do return
	terminated := false
	for _ in 0 ..< 2000 {
		if !capture_test_pid_running(helper_pid) {
			terminated = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if !terminated {
		_ = posix.kill(posix.pid_t(helper_pid), .SIGKILL)
	}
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
