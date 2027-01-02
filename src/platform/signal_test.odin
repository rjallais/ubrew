package platform

import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
test_ignore_sigxfsz_write_returns_error :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-sigxfsz-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	path := strings.clone(os.name(tmp), context.allocator)
	defer delete(path, context.allocator)
	defer os.remove(path)
	_ = os.close(tmp)

	// Fork: the child caps file size, ignores SIGXFSZ, and writes past the
	// cap. With the ignore it sees a short/error write and exits 0; without
	// it, SIGXFSZ kills the child. Async-signal-safe calls only post-fork.
	path_cstr := strings.clone_to_cstring(path, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		ignore_sigxfsz()
		limit := posix.rlimit{rlim_cur = 1024, rlim_max = 1024}
		if posix.setrlimit(.FSIZE, &limit) != .OK {
			posix._exit(2)
		}
		fd := posix.open(path_cstr, {.WRONLY, .TRUNC})
		if fd < 0 {
			posix._exit(3)
		}
		buf: [4096]u8
		n := posix.write(fd, &buf[0], len(buf))
		if n != 1024 {
			posix._exit(4) // partial write up to the cap
		}
		// At the limit, the next write must fail EFBIG (the error path the
		// download callback relies on), not kill the process.
		n2 := posix.write(fd, &buf[0], 1)
		if n2 != -1 || posix.errno() != .EFBIG {
			posix._exit(5)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "child survived SIGXFSZ")
}

@(test)
test_ignore_sigpipe_write_returns_epipe :: proc(t: ^testing.T) {
	// Fork: the child ignores SIGPIPE and writes to a pipe with no
	// reader. With the ignore it sees EPIPE and exits 0; without it,
	// SIGPIPE kills the child mid-write (the libcurl NOSIGNAL case).
	// The pipe is created inside the child: tests run concurrently, so
	// a pipe created before the fork could be inherited (read end
	// included) by another test's fork landing between pipe and close,
	// and that inherited reader would let the write succeed.
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {
			posix._exit(3)
		}
		posix.close(fds[0])
		ignore_sigpipe()
		buf: [16]u8
		n := posix.write(fds[1], &buf[0], len(buf))
		if n != -1 || posix.errno() != .EPIPE {
			posix._exit(4)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expect(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "child survived SIGPIPE")
}

@(test)
test_restore_sigpipe_default_kills_on_closed_pipe :: proc(t: ^testing.T) {
	// Fork: the child ignores SIGPIPE (as ubrew does at startup),
	// restores the default (as exec-replacement paths must), and
	// writes to a pipe with no reader. With the default restored,
	// SIGPIPE kills the child; if the ignore survived, the write
	// returns EPIPE and the child exits 4 instead. The pipe is
	// created inside the child so a concurrent test's fork cannot
	// inherit the read end and keep a reader open (see above).
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		fds: [2]posix.FD
		if posix.pipe(&fds) != .OK {
			posix._exit(3)
		}
		posix.close(fds[0])
		ignore_sigpipe()
		restore_sigpipe_default()
		buf: [16]u8
		n := posix.write(fds[1], &buf[0], len(buf))
		if n != -1 || posix.errno() != .EPIPE {
			posix._exit(5)
		}
		posix._exit(4)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expect(t, posix.WIFSIGNALED(status) && posix.WTERMSIG(status) == .SIGPIPE, "child died by SIGPIPE after restore")
}

@(test)
test_cancellation_handler_captures_and_forwards :: proc(t: ^testing.T) {
	// Fork: the child arms the cancellation guard, spawns a sleeper in
	// its own process group (as exec_cmd_async does), raises SIGINT at
	// itself, and verifies the handler captured it instead of killing
	// the child, forwarding terminates the sleeper's group, and restore
	// reports the captured signal. Running this in the test process
	// would install a process-wide handler and forward to other tests'
	// registered children.
	// Pre-warm the registry so the child's register appends within
	// existing capacity instead of allocating after fork.
	register_active_child_pid(posix.getpid())
	unregister_active_child_pid(posix.getpid())
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		// Fresh child-local registry: the inherited mutex may have
		// been held by a concurrent test at fork (deadlock on
		// register), and inherited registrations name sibling
		// tests' children, which forwarding must not signal.
		reset_active_child_registry_after_fork()
		// Simulate an interactive terminal: the test runner (or the
		// shell that launched it) may ignore SIGINT, and the guard
		// correctly preserves an inherited SIG_IGN instead of arming.
		posix.signal(.SIGINT, auto_cast posix.SIG_DFL)
		posix.signal(.SIGTERM, auto_cast posix.SIG_DFL)
		guard := install_cancellation_handler()
		// Spawn through the real supervised path: its fork-time signal
		// blocking is what keeps a forwarded SIGINT from being
		// consumed by the sleeper's pre-exec inherited handler.
		child, fork_ok := exec_cmd_async("sleep", []string{"sleep", "30"})
		if !fork_ok {
			posix._exit(2)
		}
		posix.raise(.SIGINT)
		sig, cancelled := cancellation_requested()
		if !cancelled || sig != .SIGINT {
			_ = posix.killpg(child, .SIGKILL)
			posix._exit(4)
		}
		forward_cancellation_to_children(sig)
		status: c.int
		if posix.waitpid(child, &status, nil) != child {
			posix._exit(5)
		}
		unregister_active_child_pid(child)
		if !posix.WIFSIGNALED(status) || posix.WTERMSIG(status) != .SIGINT {
			posix._exit(6)
		}
		restored_sig, restored := restore_cancellation_handler(guard)
		if !restored || restored_sig != .SIGINT {
			posix._exit(7)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0, "cancellation captured, forwarded, restored (status %d)", status)
}

@(test)
test_forward_cancellation_prunes_auto_reaped_child :: proc(t: ^testing.T) {
	// Under an inherited SIGCHLD=SIG_IGN a finished child
	// auto-reaps but stays registered until a reap pass: forwarding
	// must prune it without signalling its (possibly reused)
	// process group, while a still-running child still receives
	// the forwarded signal. Forked because the disposition and
	// registry are process-wide and tests run in parallel.
	register_active_child_pid(posix.getpid())
	unregister_active_child_pid(posix.getpid())
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN)
		// An inherited SIGTERM=SIG_IGN is preserved into the
		// sleeper by exec_cmd_async, so the forwarded SIGTERM
		// would never terminate it.
		posix.signal(.SIGTERM, auto_cast posix.SIG_DFL)
		short, fork_ok := exec_cmd_async("sleep", []string{"sleep", "0"})
		if !fork_ok {
			posix._exit(2)
		}
		// Wait until the leader is auto-reaped (ownership lost)
		// while still registered: no reap pass runs here.
		lost := false
		for _ in 0 ..< 500 {
			if peek_child_exit(short) == .Lost {
				lost = true
				break
			}
			ts := posix.timespec{tv_sec = 0, tv_nsec = 10_000_000}
			_ = posix.nanosleep(&ts, nil)
		}
		if !lost || len(active_child_pids) != 1 {
			posix._exit(3)
		}
		forward_cancellation_to_children(.SIGTERM)
		if len(active_child_pids) != 0 {
			posix._exit(4) // auto-reaped registration not pruned
		}
		// A running leader is still forwarded to.
		long, long_ok := exec_cmd_async("sleep", []string{"sleep", "30"})
		if !long_ok {
			posix._exit(5)
		}
		forward_cancellation_to_children(.SIGTERM)
		// Termination is proven either by lost ownership (the
		// restored SIG_IGN auto-reaped the child) or by a waitable
		// zombie: a child exiting during forward's reservation
		// (SIGCHLD temporarily SIG_DFL) stays waitable after
		// SIG_IGN is restored, peeking .Exited_Failed, not .Lost.
		terminated := false
		for _ in 0 ..< 500 {
			switch peek_child_exit(long) {
			case .Lost:
				terminated = true
			case .Exited_Failed:
				reaped, child_status := try_reap_pid_status(long)
				if reaped {
					if !posix.WIFSIGNALED(child_status) ||
					   posix.WTERMSIG(child_status) != .SIGTERM {
						posix._exit(7) // terminated, but not by the forwarded SIGTERM
					}
					terminated = true
				}
			case .Exited_Ok:
				posix._exit(8) // sleep exited cleanly: SIGTERM never landed
			case .Running:
			}
			if terminated {
				break
			}
			ts := posix.timespec{tv_sec = 0, tv_nsec = 10_000_000}
			_ = posix.nanosleep(&ts, nil)
		}
		if !terminated {
			_ = posix.killpg(long, .SIGKILL)
			posix._exit(6) // running child never received SIGTERM
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0,
		"forwarding prunes auto-reaped child, still signals running child (status %d)", status)
}

@(test)
test_child_reservation_preserves_unreaped_leader_under_sigchld_ign :: proc(t: ^testing.T) {
	// Under an inherited SIGCHLD=SIG_IGN a leader exiting between
	// peek and killpg auto-reaps, freeing its group ID for reuse.
	// A child reservation must keep it an unreaped zombie through
	// signalling, kill_live_process_group must refuse a leader
	// already lost to auto-reaping, and the inherited disposition
	// must be restored afterwards. Forked because the disposition
	// and registry are process-wide and tests run in parallel.
	register_active_child_pid(posix.getpid())
	unregister_active_child_pid(posix.getpid())
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		reset_active_child_registry_after_fork()
		posix.signal(.SIGCHLD, auto_cast posix.SIG_IGN)
		wait_peek :: proc(child: posix.pid_t, want_lost: bool) -> Child_Exit_Peek {
			peek := Child_Exit_Peek.Running
			for _ in 0 ..< 500 {
				peek = peek_child_exit(child)
				if want_lost && peek == .Lost {
					break
				}
				if !want_lost && peek != .Running {
					break
				}
				ts := posix.timespec{tv_sec = 0, tv_nsec = 10_000_000}
				_ = posix.nanosleep(&ts, nil)
			}
			return peek
		}
		// Inside a reservation the exiting leader stays a zombie:
		// peek reports the exit, never .Lost, so its ID cannot be
		// reused while signalling.
		reservation := begin_child_reservation()
		if !reservation.established || !reservation.changed {
			posix._exit(2)
		}
		short, fork_ok := exec_cmd_async("sleep", []string{"sleep", "0"})
		if !fork_ok {
			posix._exit(3)
		}
		if peek := wait_peek(short, false); peek != .Exited_Ok {
			// .Lost means auto-reaped despite the reservation:
			// ownership of the PID is gone and it may already
			// have been reused, so it must never be signalled.
			// .Running means the exit was never observed, so
			// the reservation was never actually exercised.
			// Kill (only while ownership is confirmed) and
			// reap with a bounded wait before failing so the
			// child cannot outlive the test process; a single
			// nonblocking reap right after SIGKILL races the
			// child's death and can leave it running.
			if peek == .Running {
				if posix.killpg(short, .SIGKILL) != .OK {
					_ = posix.kill(short, .SIGKILL)
				}
			}
			if peek != .Lost {
				for _ in 0 ..< 500 {
					if reaped, _ := try_reap_pid(short); reaped {
						break
					}
					ts := posix.timespec{tv_sec = 0, tv_nsec = 10_000_000}
					_ = posix.nanosleep(&ts, nil)
				}
			}
			end_child_reservation(reservation)
			posix._exit(4)
		}
		end_child_reservation(reservation)
		// Inherited SIG_IGN restored exactly.
		act: posix.sigaction_t
		if posix.sigaction(.SIGCHLD, nil, &act) != .OK ||
		   transmute(rawptr)act.sa_handler != transmute(rawptr)(auto_cast posix.SIG_IGN) {
			posix._exit(5)
		}
		_, _ = try_reap_pid(short)
		// A leader already lost to auto-reaping is never signalled.
		lost_child, lost_ok := exec_cmd_async("sleep", []string{"sleep", "0"})
		if !lost_ok {
			posix._exit(6)
		}
		if wait_peek(lost_child, true) != .Lost {
			posix._exit(7)
		}
		if kill_live_process_group(lost_child, .SIGKILL) {
			posix._exit(8) // signalled a retired ID
		}
		unregister_active_child_pid(lost_child)
		// A running leader is still killed through the reservation.
		long, long_ok := exec_cmd_async("sleep", []string{"sleep", "30"})
		if !long_ok {
			posix._exit(9)
		}
		if !kill_live_process_group(long, .SIGKILL) {
			posix._exit(10)
		}
		if wait_peek(long, false) == .Running {
			_ = posix.killpg(long, .SIGKILL)
			posix._exit(11) // running leader never received SIGKILL
		}
		_, _ = try_reap_pid(long)
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0,
		"reservation preserves leader, lost leader unsignalled, disposition restored (status %d)", status)
}

@(test)
test_cancellation_guard_preserves_mask_and_flags :: proc(t: ^testing.T) {
	// Fork: the child installs a custom SIGINT handler with a
	// non-empty mask and SA_RESETHAND|SA_RESTART, and SIGTERM
	// as SIG_IGN with its own mask/flags, then arms and
	// restores the cancellation guard. Restore must put back
	// handler, mask, and flags exactly (storing only the
	// handler pointer and restoring via signal() dropped the
	// mask and flags), and the ignored SIGTERM must be left
	// untouched throughout. Forked because dispositions are
	// process-wide and tests run in parallel.
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		dummy :: proc "c" (sig: posix.Signal) {}
		int_act: posix.sigaction_t
		int_act.sa_handler = dummy
		posix.sigemptyset(&int_act.sa_mask)
		posix.sigaddset(&int_act.sa_mask, .SIGTERM)
		posix.sigaddset(&int_act.sa_mask, .SIGUSR1)
		int_act.sa_flags = {.RESETHAND, .RESTART}
		if posix.sigaction(.SIGINT, &int_act, nil) != .OK {
			posix._exit(2)
		}
		term_act: posix.sigaction_t
		term_act.sa_handler = auto_cast posix.SIG_IGN
		posix.sigemptyset(&term_act.sa_mask)
		posix.sigaddset(&term_act.sa_mask, .SIGUSR2)
		term_act.sa_flags = {.RESTART}
		if posix.sigaction(.SIGTERM, &term_act, nil) != .OK {
			posix._exit(3)
		}

		guard := install_cancellation_handler()
		if !guard.int_armed || guard.term_armed {
			posix._exit(4) // SIGINT armed, ignored SIGTERM left alone
		}
		// While armed, SIGINT is the capture handler without
		// the inherited SA_RESETHAND, and SIGTERM is still
		// the untouched SIG_IGN.
		act: posix.sigaction_t
		if posix.sigaction(.SIGINT, nil, &act) != .OK ||
		   transmute(rawptr)act.sa_handler != transmute(rawptr)cancellation_handler ||
		   .RESETHAND in act.sa_flags {
			posix._exit(5)
		}
		if posix.sigaction(.SIGTERM, nil, &act) != .OK ||
		   transmute(rawptr)act.sa_handler != transmute(rawptr)(auto_cast posix.SIG_IGN) ||
		   posix.sigismember(&act.sa_mask, .SIGUSR2) != 1 ||
		   !(.RESTART in act.sa_flags) {
			posix._exit(6)
		}

		_, _ = restore_cancellation_handler(guard)
		// Exact restore: handler, mask members, and flags.
		// (Flag membership, not equality: the kernel may
		// report extra bits such as SA_RESTORER on Linux.)
		if posix.sigaction(.SIGINT, nil, &act) != .OK {
			posix._exit(7)
		}
		// Darwin's sigaction query omits SA_RESETHAND from
		// oact.sa_flags even when installed, so check RESETHAND
		// only on platforms that report it.
		resethand_ok := true
		when ODIN_OS != .Darwin {
			resethand_ok = .RESETHAND in act.sa_flags
		}
		if transmute(rawptr)act.sa_handler != transmute(rawptr)dummy ||
		   posix.sigismember(&act.sa_mask, .SIGTERM) != 1 ||
		   posix.sigismember(&act.sa_mask, .SIGUSR1) != 1 ||
		   posix.sigismember(&act.sa_mask, .SIGUSR2) != 0 ||
		   !resethand_ok ||
		   !(.RESTART in act.sa_flags) {
			posix._exit(7)
		}
		if posix.sigaction(.SIGTERM, nil, &act) != .OK ||
		   transmute(rawptr)act.sa_handler != transmute(rawptr)(auto_cast posix.SIG_IGN) ||
		   posix.sigismember(&act.sa_mask, .SIGUSR2) != 1 ||
		   !(.RESTART in act.sa_flags) {
			posix._exit(8)
		}
		posix._exit(0)
	}
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expectf(t, posix.WIFEXITED(status) && posix.WEXITSTATUS(status) == 0,
		"cancellation guard preserves mask and flags (status %d)", status)
}
