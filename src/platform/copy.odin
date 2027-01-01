package platform

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:sync"
import "core:time"

when ODIN_OS == .Darwin {
	foreign import libsystem "system:System"

	foreign libsystem {
		@(link_name="clonefile")
		clonefile :: proc "c" (src: cstring, dst: cstring, flags: c.uint) -> c.int ---
	}

	CLONE_NOFOLLOW :: c.uint(0x0001)
	CLONE_NOOWNERCOPY :: c.uint(0x0002)
}

when ODIN_OS == .Linux {
	foreign import libc_ioctl "system:c"

	foreign libc_ioctl {
		@(link_name="ioctl")
		ioctl :: proc "c" (fd: c.int, request: c.int, arg: c.int) -> c.int ---
		@(link_name="sendfile")
		sendfile :: proc "c" (out_fd: c.int, in_fd: c.int, offset: rawptr, count: c.size_t) -> c.ssize_t ---
		@(link_name="pipe2")
		pipe2 :: proc "c" (fds: ^c.int, flags: c.int) -> c.int ---
	}

	FICLONE :: c.int(0x40049409)
}

// Capture-pipe creation and forking are synchronized so a sibling
// fork can never inherit a capture pipe without FD_CLOEXEC: setting
// the flag after pipe() does not change a descriptor a concurrent
// fork already inherited, and that child would hold the write end
// open past the capture child's exit, delaying EOF. On Linux,
// pipe2(O_CLOEXEC) sets the flag atomically at creation. Elsewhere
// (no pipe2, e.g. macOS) pipe()+fcntl runs under capture_fork_mu,
// and every production fork goes through fork_guarded, which takes
// the same mutex around fork() — so no fork can slip between pipe
// creation and flag assignment. The child copy of the mutex stays
// locked; production children only dup/exec/_exit, never re-enter.
@(private)
capture_fork_mu: sync.Mutex

pipe_cloexec :: proc(fds: ^[2]posix.FD) -> bool {
	when ODIN_OS == .Linux {
		raw: [2]c.int
		if pipe2(&raw[0], c.int(posix.O_CLOEXEC)) != 0 {
			return false
		}
		fds[0] = posix.FD(raw[0])
		fds[1] = posix.FD(raw[1])
		return true
	} else {
		sync.mutex_lock(&capture_fork_mu)
		defer sync.mutex_unlock(&capture_fork_mu)
		if posix.pipe(fds) != .OK {
			return false
		}
		for fd in fds {
			fd_flags := posix.fcntl(fd, .GETFD)
			if fd_flags < 0 || posix.fcntl(fd, .SETFD, fd_flags | posix.FD_CLOEXEC) < 0 {
				// A non-CLOEXEC capture end could escape into a
				// sibling fork/exec and hold EOF open; fail the
				// pipe setup instead of reporting success.
				posix.close(fds[0])
				posix.close(fds[1])
				return false
			}
		}
		return true
	}
}

fork_guarded :: proc() -> posix.pid_t {
	when ODIN_OS == .Linux {
		// pipe2(O_CLOEXEC) is atomic; no fork synchronization needed.
		return posix.fork()
	} else {
		sync.mutex_lock(&capture_fork_mu)
		pid := posix.fork()
		if pid != 0 {
			sync.mutex_unlock(&capture_fork_mu)
		}
		return pid
	}
}

clone_tree :: proc(src: string, dst: string) -> bool {
	when ODIN_OS == .Darwin {
		src_cstr := strings.clone_to_cstring(src, context.temp_allocator)
		dst_cstr := strings.clone_to_cstring(dst, context.temp_allocator)
		return clonefile(src_cstr, dst_cstr, CLONE_NOFOLLOW | CLONE_NOOWNERCOPY) == 0
	} else when ODIN_OS == .Linux {
		fi, err := os.lstat(src, context.temp_allocator)
		if err != nil do return false
		if fi.type == .Directory {
			return clone_dir_reflink(src, dst)
		} else if fi.type == .Regular {
			return clone_tree_ioctl(src, dst)
		}
		return false
	} else {
		return false
	}
}

when ODIN_OS == .Linux {
	clone_tree_ioctl :: proc(src: string, dst: string) -> bool {
		fi, fi_err := os.stat(src, context.temp_allocator)
		if fi_err != nil || fi.type != .Regular {
			return false
		}

		src_f, src_err := os.open(src, os.O_RDONLY)
		if src_err != nil {
			return false
		}
		defer os.close(src_f)

		dst_f, dst_err := os.open(dst, os.O_WRONLY | os.O_CREATE | os.O_TRUNC, os.Permissions_Default_File)
		if dst_err != nil {
			return false
		}
		defer os.close(dst_f)

		src_fd := c.int(os.fd(src_f))
		dst_fd := c.int(os.fd(dst_f))
		result := ioctl(dst_fd, FICLONE, src_fd)
		if result == 0 {
			posix.fchmod(posix.FD(dst_fd), transmute(posix.mode_t)transmute(u32)fi.mode)
			return true
		}

		// Fallback to in-process sendfile if FICLONE fails
		if fi.size > 0 {
			posix.lseek(posix.FD(src_fd), 0, .SET)
			posix.lseek(posix.FD(dst_fd), 0, .SET)
			remaining := fi.size
			for remaining > 0 {
				chunk := c.size_t(min(remaining, i64(0x7ffff000)))
				copied := sendfile(dst_fd, src_fd, nil, chunk)
				if copied <= 0 {
					os.remove(dst)
					return false
				}
				remaining -= i64(copied)
			}
			posix.fchmod(posix.FD(dst_fd), transmute(posix.mode_t)transmute(u32)fi.mode)
			return true
		} else {
			posix.fchmod(posix.FD(dst_fd), transmute(posix.mode_t)transmute(u32)fi.mode)
			return true
		}

		os.remove(dst)
		return false
	}

	clone_dir_reflink :: proc(src: string, dst: string) -> bool {
		src_stat, stat_err := os.stat(src, context.temp_allocator)
		if stat_err != nil do return false

		if err := os.make_directory(dst, transmute(os.Permissions)transmute(u32)src_stat.mode); err != nil {
			if !os.is_dir(dst) do return false
		}

		csrc := strings.clone_to_cstring(src, context.temp_allocator)
		dirp := posix.opendir(csrc)
		if dirp == nil do return false
		defer posix.closedir(dirp)

		for {
			ent := posix.readdir(dirp)
			if ent == nil do break
			cname := cstring(&ent.d_name[0])
			name := string(cname)
			if name == "." || name == ".." do continue

			sub_src := fmt.tprintf("%s/%s", src, name)
			sub_dst := fmt.tprintf("%s/%s", dst, name)

			d_type := ent.d_type
			if d_type == .UNKNOWN {
				if fi, err := os.lstat(sub_src, context.temp_allocator); err == nil {
					#partial switch fi.type {
					case .Directory: d_type = .DIR
					case .Regular:   d_type = .REG
					case .Symlink:   d_type = .LNK
					}
				}
			}

			if d_type == .DIR {
				if !clone_dir_reflink(sub_src, sub_dst) {
					return false
				}
			} else if d_type == .LNK {
				csub_src := strings.clone_to_cstring(sub_src, context.temp_allocator)
				buf: [posix.PATH_MAX]byte
				len_read := posix.readlink(csub_src, ([^]byte)(&buf[0]), posix.PATH_MAX - 1)
				if len_read > 0 {
					buf[len_read] = 0
					csub_dst := strings.clone_to_cstring(sub_dst, context.temp_allocator)
					ctarget := cstring(&buf[0])
					if posix.symlink(ctarget, csub_dst) != .OK {
						return false
					}
				} else {
					return false
				}
			} else if d_type == .REG {
				if !clone_tree_ioctl(sub_src, sub_dst) {
					return false
				}
			} else {
				if !clone_tree_ioctl(sub_src, sub_dst) {
					return false
				}
			}
		}
		return true
	}
}

GLOBAL_DEBUG: bool = false

// Global list of active child PIDs for SIGINT forwarding.
// When the parent receives SIGINT (Ctrl-C), it forwards to all active child
// process groups so they don't outlive the parent.
@(private)
active_child_pids_mu: sync.Mutex
@(private)
active_child_pids: [dynamic]posix.pid_t

@(private)
register_active_child_pid :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.mutex_lock(&active_child_pids_mu)
	defer sync.mutex_unlock(&active_child_pids_mu)
	if active_child_pids.allocator.procedure == nil {
		// Process-lifetime registry: never capture a caller's (test)
		// allocator, whose storage may be freed while capacity remains.
		active_child_pids = make([dynamic]posix.pid_t, 0, 8, runtime.heap_allocator())
	}
	append(&active_child_pids, pid)
}

@(private)
unregister_active_child_pid_locked :: proc(pid: posix.pid_t) {
	i := 0
	for i < len(active_child_pids) {
		if active_child_pids[i] == pid {
			unordered_remove(&active_child_pids, i)
			return
		}
		i += 1
	}
}

@(private)
unregister_active_child_pid :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.mutex_lock(&active_child_pids_mu)
	defer sync.mutex_unlock(&active_child_pids_mu)
	unregister_active_child_pid_locked(pid)
}

// reset_active_child_registry_after_fork reinitializes the registry
// in a forked child that will itself spawn supervised children (the
// cancellation test). The inherited mutex may have been locked by a
// concurrent thread at fork time — that thread does not exist in the
// child, so registering would deadlock — and the inherited
// registrations name the parent's children (a sibling test's shell
// process group), which forwarding must never signal from here.
// capture_fork_mu has it too on non-Linux platforms: a sibling
// thread holding it across pipe creation or fork_guarded leaves the
// child's copy locked forever (the parent's unlock cannot reach it),
// and the child's first bounded capture would deadlock before its
// deadline starts. Reset it as well; parent-side fork
// synchronization is unaffected.
// The deferred capture-reap registry has the same hazard:
// exec_cmd_capture_bounded drains it (locking its mutex) before
// spawning, so an inherited locked mutex would deadlock the child
// the same way, and its inherited PIDs are the parent's children,
// not this process's to reap. Reset both.
// Call only in the child, before any other thread exists there: the
// mutexes are replaced without locking and registrations are
// dropped, keeping the pre-warmed capacity so registering does not
// allocate.
@(private)
reset_active_child_registry_after_fork :: proc() {
	capture_fork_mu = {}
	active_child_pids_mu = {}
	sigchld_reservation_mu = {}
	if active_child_pids.allocator.procedure != nil {
		clear(&active_child_pids)
	}
	deferred_capture_reap_mu = {}
	if deferred_capture_reap_pids.allocator.procedure != nil {
		clear(&deferred_capture_reap_pids)
	}
}

// Child_Reservation holds SIGCHLD in a non-auto-reaping
// disposition across a peek-and-signal sequence. Under an
// inherited SIGCHLD=SIG_IGN (or a handler with SA_NOCLDWAIT) a
// leader that exits between peek_child_exit returning .Running
// and the killpg is auto-reaped, freeing its PID/process-group
// ID for reuse; signalling then could hit an unrelated group
// (or, via kill_live_process_group's fallback, an unrelated
// process). begin_child_reservation temporarily installs
// SIG_DFL without SA_NOCLDWAIT when the current disposition
// auto-reaps, so a leader exiting inside the window stays a
// zombie reserving its ID until signalling finishes;
// end_child_reservation restores the exact previous disposition
// (handler, mask, and flags via sigaction). A leader already
// auto-reaped before the window still peeks .Lost and is never
// signalled. The mutex serializes reservation windows so two
// signallers cannot interleave save/restore; it is held from
// begin to end. Lock order: active_child_pids_mu before
// sigchld_reservation_mu (forward_cancellation_to_children);
// no path takes them in the reverse order. Children of other
// threads exiting inside the brief window become zombies instead
// of auto-reaping; restoring SIG_IGN/SA_NOCLDWAIT lets the
// kernel discard them, and a reap that lands inside the window
// simply succeeds instead of reporting ECHILD, which every
// caller already handles.
@(private)
sigchld_reservation_mu: sync.Mutex

@(private)
Child_Reservation :: struct {
	old:         posix.sigaction_t,
	changed:     bool, // disposition was replaced; restore on end
	established: bool, // auto-reaping is off for the window
}

@(private)
begin_child_reservation :: proc() -> Child_Reservation {
	sync.mutex_lock(&sigchld_reservation_mu)
	reservation: Child_Reservation
	if posix.sigaction(.SIGCHLD, nil, &reservation.old) != .OK {
		return reservation
	}
	auto_reaps := transmute(rawptr)reservation.old.sa_handler ==
		transmute(rawptr)(auto_cast posix.SIG_IGN) ||
		.NOCLDWAIT in reservation.old.sa_flags
	if !auto_reaps {
		reservation.established = true
		return reservation
	}
	temp := reservation.old
	temp.sa_handler = auto_cast posix.SIG_DFL
	temp.sa_flags -= {.NOCLDWAIT}
	if posix.sigaction(.SIGCHLD, &temp, nil) != .OK {
		return reservation
	}
	reservation.changed = true
	reservation.established = true
	return reservation
}

@(private)
end_child_reservation :: proc(reservation: Child_Reservation) {
	if reservation.changed {
		old := reservation.old
		_ = posix.sigaction(.SIGCHLD, &old, nil)
	}
	sync.mutex_unlock(&sigchld_reservation_mu)
}

// Forward a cancellation signal to all active child process groups.
// Called from normal (non-handler) context by a supervisor that noticed
// cancellation_requested: the registry mutex is not async-signal-safe,
// so the handler itself only records the signal (below).
//
// Ownership is revalidated per PID before signalling: a child
// auto-reaped under an inherited SIGCHLD=SIG_IGN stays registered
// until a reap pass unregisters it (ECHILD), and forwarding can
// run before that pass (a spawn wave that notices cancellation,
// the legacy loop head). Its process-group ID may already have
// been reused by an unrelated group, so a .Lost peek prunes the
// registration without signalling. The peek-and-signal sequence
// runs inside a child reservation (above), so a leader exiting
// between its peek and killpg cannot auto-reap and free its
// group ID for reuse mid-forward. A running leader owns its
// group and an exited-but-unreaped leader's zombie reserves the
// group ID, so both are safe to signal group-only; the numeric
// PID itself is never signalled here.
forward_cancellation_to_children :: proc(sig: posix.Signal) {
	sync.mutex_lock(&active_child_pids_mu)
	defer sync.mutex_unlock(&active_child_pids_mu)
	reservation := begin_child_reservation()
	defer end_child_reservation(reservation)
	i := 0
	for i < len(active_child_pids) {
		pid := active_child_pids[i]
		if pid <= 0 || peek_child_exit(pid) == .Lost {
			unordered_remove(&active_child_pids, i)
			continue
		}
		_ = posix.killpg(pid, sig)
		i += 1
	}
}

// Cancellation capture for supervised batches. Children spawned by
// exec_cmd_async run in their own process groups, so a terminal Ctrl-C
// reaches only the parent; without a handler the parent dies and the
// children keep mutating the Cellar unsupervised. While a guard is
// installed, SIGINT/SIGTERM instead record the signal in an atomic the
// supervisor polls each tick: it stops scheduling, forwards the signal
// to the child groups, reaps within a bounded grace, and runs its
// normal recovery/history processing before restore + re-raise.
//
// The handler does nothing but one lock-free atomic exchange (plus, on a
// second signal while cancellation is already pending, restore the
// default disposition and re-raise so an impatient second Ctrl-C still
// force-quits; signal/raise are async-signal-safe). It never takes the
// registry mutex or allocates.
@(private)
cancellation_signal: i32

@(private)
cancellation_handler :: proc "c" (sig: posix.Signal) {
	if intrinsics.atomic_exchange(&cancellation_signal, i32(sig)) != 0 {
		posix.signal(sig, auto_cast posix.SIG_DFL)
		posix.raise(sig)
	}
}

// Cancellation_Guard holds the full dispositions
// install_cancellation_handler replaced, so
// restore_cancellation_handler can put them back exactly:
// handler, signal mask, and flags (SA_RESETHAND, SA_SIGINFO,
// SA_ONSTACK, ...) alike. Storing only the handler pointer and
// restoring through signal() silently dropped the mask and
// flags of a custom handler inherited from the launcher.
// sigaction_t's field names (sa_handler/sa_mask/sa_flags) are
// the same on Linux and Darwin in core:sys/posix -- Darwin
// merely lacks Linux's sa_restorer -- and only those three
// fields are touched here, as in the SIGCHLD reservation
// above, so the same code compiles on both.
Cancellation_Guard :: struct {
	prev_int:   posix.sigaction_t,
	prev_term:  posix.sigaction_t,
	int_armed:  bool,
	term_armed: bool,
}

// install_cancellation_for arms capture for one signal,
// recording the replaced disposition in prev. A signal the
// process was ignoring stays ignored, untouched: overriding
// SIG_IGN would turn a deliberately detached batch into a
// cancellable one. The installed action mirrors what signal()
// set before (empty mask, SA_RESTART) rather than inheriting
// the replaced flags: an inherited SA_RESETHAND would reset
// the disposition to SIG_DFL on the first delivery, so the
// second signal would kill the process instead of reaching
// cancellation_handler's force-quit path, and SA_SIGINFO
// would call the one-argument handler with three.
@(private)
install_cancellation_for :: proc(sig: posix.Signal, prev: ^posix.sigaction_t) -> bool {
	if posix.sigaction(sig, nil, prev) != .OK {
		return false
	}
	if transmute(rawptr)prev.sa_handler ==
	   transmute(rawptr)(auto_cast posix.SIG_IGN) {
		return false
	}
	act: posix.sigaction_t
	act.sa_handler = cancellation_handler
	posix.sigemptyset(&act.sa_mask)
	act.sa_flags = {.RESTART}
	return posix.sigaction(sig, &act, nil) == .OK
}

// install_cancellation_handler arms SIGINT/SIGTERM capture.
install_cancellation_handler :: proc() -> Cancellation_Guard {
	intrinsics.atomic_store(&cancellation_signal, i32(0))
	guard: Cancellation_Guard
	guard.int_armed = install_cancellation_for(.SIGINT, &guard.prev_int)
	guard.term_armed = install_cancellation_for(.SIGTERM, &guard.prev_term)
	return guard
}

// cancellation_requested reports the captured signal, if any. Poll it
// from the supervision loop; it never blocks.
cancellation_requested :: proc() -> (posix.Signal, bool) {
	v := intrinsics.atomic_load(&cancellation_signal)
	return posix.Signal(v), v != 0
}

// restore_cancellation_handler puts back the replaced dispositions and
// returns any cancellation captured up to that point. Reading the flag
// after restoring closes the race where a signal lands during cleanup:
// one arriving after restore goes to the previous disposition directly,
// one captured before is returned for the caller to re-raise.
restore_cancellation_handler :: proc(guard: Cancellation_Guard) -> (posix.Signal, bool) {
	if guard.int_armed {
		prev := guard.prev_int
		_ = posix.sigaction(.SIGINT, &prev, nil)
	}
	if guard.term_armed {
		prev := guard.prev_term
		_ = posix.sigaction(.SIGTERM, &prev, nil)
	}
	return cancellation_requested()
}

// reset_child_signals restores default signal state in a forked child before
// exec. exec resets signal *handlers* but NOT the signal *mask*: a child
// forked from a thread with blocked signals (e.g. a TINA shard, which blocks
// SIGTERM/SIGINT/SIGUSR1/SIGUSR2/SIGHUP process-wide, or any thread that
// masks) would otherwise spawn curl/git/tar children that ignore Ctrl-C.
// Likewise SIGPIPE may be SIG_IGN (TINA sets that process-wide); exec would
// preserve the ignore disposition, turning deaths-by-broken-pipe into
// surprising EPIPE errors. SIGXFSZ is ignored by ubrew itself (see main) so
// in-process writes return EFBIG; children keep the default limit behavior.
// Called only in the pid == 0 branch.
// ignore_sigxfsz makes writes past RLIMIT_FSIZE return EFBIG instead of
// terminating the process, so in-process writers can clean up and report
// the error. Called once at startup; forked children reset the disposition
// in reset_child_signals.
ignore_sigxfsz :: proc() {
	posix.signal(.SIGXFSZ, auto_cast posix.SIG_IGN)
}

// restore_sigxfsz_default undoes ignore_sigxfsz before an exec that
// replaces this process (brew delegation, shellenv, editor): ignored
// dispositions survive exec, so the replacement would inherit EFBIG
// semantics it never asked for.
restore_sigxfsz_default :: proc() {
	posix.signal(.SIGXFSZ, auto_cast posix.SIG_DFL)
}

// ignore_sigpipe makes writes to a closed pipe/socket return EPIPE
// instead of terminating the process. libcurl transfers set
// CURLOPT_NOSIGNAL, which leaves SIGPIPE handling to the application:
// without this, a closed-peer write in a TLS backend that does not
// suppress SIGPIPE itself would kill ubrew mid-transfer instead of
// returning a transfer failure that cleans up its stage file. Called
// once at startup; forked children reset the disposition in
// reset_child_signals.
ignore_sigpipe :: proc() {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN)
}

// restore_sigpipe_default undoes ignore_sigpipe before an exec that
// replaces this process, for the same reason as
// restore_sigxfsz_default: ignored dispositions survive exec.
restore_sigpipe_default :: proc() {
	posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
}

@(private)
reset_child_signals :: proc() {
	// Dispositions before unblocking: exec_cmd_async blocks
	// SIGINT/SIGTERM around fork, so a cancellation forwarded into
	// the fork/exec window is pending in the child; it must be
	// delivered to SIG_DFL (killing the pre-exec child), not to the
	// inherited cancellation handler, which would consume it and
	// let the child start anyway.
	posix.signal(.SIGPIPE, auto_cast posix.SIG_DFL)
	posix.signal(.SIGXFSZ, auto_cast posix.SIG_DFL)
	// A supervised batch's cancellation handler must not survive into
	// the child even before exec: a forwarded SIGINT/SIGTERM landing
	// in the fork/exec window would only set the child's copy of the
	// flag and the child would start anyway. An inherited SIG_IGN is
	// preserved (exec would preserve it too; a detached parent's
	// children stay detached), and any other handler would be reset
	// to SIG_DFL by exec regardless.
	cancel_sigs := []posix.Signal{.SIGINT, .SIGTERM}
	for sig in cancel_sigs {
		prev := posix.signal(sig, auto_cast posix.SIG_DFL)
		if transmute(rawptr)prev == transmute(rawptr)(auto_cast posix.SIG_IGN) {
			posix.signal(sig, prev)
		}
	}
	empty: posix.sigset_t
	posix.sigemptyset(&empty)
	posix.pthread_sigmask(.SETMASK, &empty, nil)
}

exec_cmd :: proc(bin: string, args: []string) -> bool {
	if GLOBAL_DEBUG {
		fmt.print("+ ")
		for arg, idx in args {
			if idx > 0 do fmt.print(" ")
			fmt.print(arg)
		}
		fmt.println()
	}
	// Convention: `args[0]` is the program name (so it shows up in
	// `ps`/error messages as the user expects). We pass `args` directly
	// to execvp. The trailing nil terminates the argv vector.
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for i in 0..<len(args) {
		argv[i] = strings.clone_to_cstring(args[i], context.temp_allocator)
	}
	argv[len(args)] = nil

	bin_cstr := strings.clone_to_cstring(bin, context.temp_allocator)

	pid := fork_guarded()
	if pid == 0 {
		reset_child_signals()
		posix.execvp(bin_cstr, &argv[0])
		posix._exit(1)
	} else if pid > 0 {
		status: c.int
		posix.waitpid(pid, &status, nil)
		return status == 0
	}
	return false
}

// exec_cmd_async forks + execs without waiting, so callers can run several
// independent subprocesses concurrently and reap them later with
// wait_pid_ok. Identical to exec_cmd except for the non-blocking wait.
// Returns (-1, false) when fork failed.
exec_cmd_async :: proc(bin: string, args: []string) -> (posix.pid_t, bool) {
	return exec_cmd_async_env(bin, args, nil)
}

// path_search_dirs splits a PATH value the way execvp does. An
// absent PATH (present=false) uses the platform default search path
// execvp itself would use; an explicitly empty PATH is one empty
// element, meaning the current directory — the two must not be
// folded together, or a caller that unset PATH loses /bin:/usr/bin
// while a caller that emptied it gains them.
@(private)
path_search_dirs :: proc(path_value: string, present: bool) -> []string {
	value := path_value
	if !present {
		when ODIN_OS == .Darwin {
			value = "/usr/bin:/bin:/usr/sbin:/sbin"
		} else {
			value = "/bin:/usr/bin"
		}
	}
	return strings.split(value, ":", context.temp_allocator)
}

// path_candidate_fits reports whether dir + "/" + bin can be handed
// to execve at all: a candidate at or over PATH_MAX (which counts
// the terminating NUL) can only fail ENAMETOOLONG. glibc execvp
// skips such PATH entries and searches later directories, so the
// manual search must skip them too instead of constructing the
// candidate and stopping on its fatal ENAMETOOLONG. An empty dir
// element means the current directory, spelled "." in the
// candidate. This is pure length arithmetic on strings the parent
// already holds; it stats nothing.
@(private)
path_candidate_fits :: proc(dir, bin: string) -> bool {
	dir_len := len(dir) if len(dir) > 0 else 1
	return dir_len + 1 + len(bin) < posix.PATH_MAX
}

// exec_error_continues_search reports whether execvp would try the
// next PATH candidate after this execve error. glibc/POSIX execvp
// continues only for candidate-local lookup failures: the file
// vanished or its interpreter is missing (ENOENT), a path component
// is not a directory (ENOTDIR), the candidate is not executable
// (EACCES, remembered and reported if no candidate works), a stale
// NFS handle (ESTALE), or a directory candidate (EISDIR on systems
// that report it instead of EACCES). ENOEXEC is handled by the
// shell fallback before this check. Anything else — ETXTBSY
// (candidate open for writing), ELOOP, EINVAL, ENOMEM, EIO — is
// fatal: execvp reports it instead of silently running a
// lower-priority program the caller did not select.
@(private)
exec_error_continues_search :: proc(err: posix.Errno) -> bool {
	#partial switch err {
	case .ENOENT, .ENOTDIR, .EACCES, .EISDIR, .ESTALE:
		return true
	case:
		return false
	}
}

// exec_cmd_async_env is exec_cmd_async with per-child environment
// overrides: each entry is "NAME=value" (set/replace) or "NAME"
// (unset). The parent's environment is never mutated, so concurrent
// children can carry different values. With no overrides the child
// simply inherits the parent environment via execvp.
//
// detach_from_terminal instead starts the child in a new session
// (setsid: its own process group, no controlling terminal) with
// stdin from /dev/null. A descendant that tries to prompt on
// /dev/tty then fails fast instead of SIGTTIN-stopping its
// background process group with nobody able to answer — this covers
// prompt paths no command-line option reaches, such as an SSH
// jump-host/proxy process (BatchMode on the destination ssh does not
// propagate to the ProxyJump child, and a ProxyJump/ProxyCommand in
// ~/.ssh/config is invisible to the command transformation).
// The session leader's PID is still its process-group ID, so
// group cleanup reaches the whole tree once setsid has run;
// before that, cleanup falls back to the direct child PID (which
// has not exec'd yet, so it has no descendants to orphan).
exec_cmd_async_env :: proc(bin: string, args: []string, env_overrides: []string, detach_from_terminal := false) -> (posix.pid_t, bool) {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for i in 0..<len(args) {
		argv[i] = strings.clone_to_cstring(args[i], context.temp_allocator)
	}
	argv[len(args)] = nil

	bin_cstr := strings.clone_to_cstring(bin, context.temp_allocator)
	// envp stays nil (execvp, inherit) unless overrides force execve
	// with a rebuilt environment; execve does not search PATH, so a
	// bare bin name is expanded to one candidate per PATH directory.
	// The parent only builds candidate strings — it must not stat or
	// access them: a PATH entry on a stalled mount would block the
	// supervisor before fork, where it cannot check its deadline or
	// forward a captured Ctrl-C. The child execve's each candidate
	// in order, as execvp does; candidate-local errors (missing
	// file/interpreter, non-executable, directory candidate) fall
	// through to the next via exec_error_continues_search, and
	// ENOEXEC keeps the shell fallback. If no candidate execs, the
	// child exits 1 and the caller sees a failed child, exactly as
	// a failed execvp spawn reports.
	// shell_argv is the prebuilt ENOEXEC fallback (see child below);
	// its first two slots are filled with the candidate in the child.
	envp: [^]cstring
	candidates: []cstring
	shell_argv: []cstring
	if len(env_overrides) > 0 {
		entries := make([dynamic]string, context.temp_allocator)
		for i := 0; posix.environ[i] != nil; i += 1 {
			entry := string(posix.environ[i])
			name := entry
			if eq := strings.index_byte(entry, '='); eq >= 0 {
				name = entry[:eq]
			}
			overridden := false
			for override in env_overrides {
				oname := override
				if eq := strings.index_byte(override, '='); eq >= 0 {
					oname = override[:eq]
				}
				if oname == name {
					overridden = true
					break
				}
			}
			if !overridden {
				append(&entries, entry)
			}
		}
		for override in env_overrides {
			if strings.index_byte(override, '=') >= 0 {
				append(&entries, override)
			}
		}
		c_entries := make([]cstring, len(entries) + 1, context.temp_allocator)
		for entry, i in entries {
			c_entries[i] = strings.clone_to_cstring(entry, context.temp_allocator)
		}
		c_entries[len(entries)] = nil
		envp = &c_entries[0]
		found := make([dynamic]cstring, context.temp_allocator)
		if strings.contains(bin, "/") {
			append(&found, bin_cstr)
		} else {
			// Resolve like execvp: against the caller's PATH, not the
			// child's (an override may unset PATH for the child while
			// the bare name must still be found). Absent PATH keeps
			// execvp's default search path; explicitly empty PATH
			// searches only the current directory.
			path_value, path_present := os.lookup_env_alloc("PATH", context.temp_allocator)
			for dir in path_search_dirs(path_value, path_present) {
				// Skip overlong entries as execvp does (see
				// path_candidate_fits): constructing the
				// candidate would stop the search on
				// ENAMETOOLONG before later directories.
				if !path_candidate_fits(dir, bin) {
					continue
				}
				candidate := fmt.tprintf("%s/%s", dir if len(dir) > 0 else ".", bin)
				append(&found, strings.clone_to_cstring(candidate, context.temp_allocator))
			}
		}
		candidates = found[:]
		// ENOEXEC fallback argv: [/bin/sh, candidate, args[1:]...]
		// so the shell runs the candidate as its script with $0 set
		// to the candidate path, exactly as execvp's fallback does.
		// argv[0] must be the shell's own path: when /bin/sh is Bash,
		// a wrapper-path argv[0] disables POSIX mode and lets it
		// read BASH_ENV before running the wrapper.
		shell_argv = make([]cstring, len(args) + 2, context.temp_allocator)
		for i in 1 ..< len(args) {
			shell_argv[i + 1] = argv[i]
		}
		shell_argv[len(args) + 1] = nil
	}

	// Block cancellation signals around fork: the child inherits the
	// mask, so a signal forwarded before it execs stays pending until
	// reset_child_signals has restored SIG_DFL and unblocks, instead
	// of being consumed by the inherited cancellation handler. The
	// parent restores its mask immediately; a signal that arrived
	// meanwhile is then delivered to the handler as usual.
	block_mask, old_mask: posix.sigset_t
	posix.sigemptyset(&block_mask)
	posix.sigaddset(&block_mask, .SIGINT)
	posix.sigaddset(&block_mask, .SIGTERM)
	posix.pthread_sigmask(.BLOCK, &block_mask, &old_mask)
	pid := fork_guarded()
	if pid == 0 {
		// Give every supervised child its own process group so cleanup can
		// terminate the whole job tree (git helpers, tar/make descendants).
		// A detached child gets a whole new session instead (see
		// detach_from_terminal above); setsid also makes it a group
		// leader, so no setpgid follows it.
		if detach_from_terminal {
			if posix.setsid() < 0 {
				_ = posix.setpgid(0, 0)
			}
			if null_handle, open_err := os.open("/dev/null", os.O_RDONLY); open_err == nil {
				null_fd := move_fd_above_stdio(posix.FD(os.fd(null_handle)))
				_ = posix.dup2(null_fd, posix.FD(0))
				posix.close(null_fd)
			}
		} else {
			_ = posix.setpgid(0, 0)
		}
		reset_child_signals()
		if !detach_from_terminal {
			// The child runs in its own (background) process
			// group but inherits the controlling terminal:
			// with TOSTOP set, its first write would stop it
			// with SIGTTOU and the supervisor would wait on a
			// stopped worker. Ignoring SIGTTOU (preserved
			// across exec) keeps output working while keeping
			// process-group isolation.
			posix.signal(.SIGTTOU, auto_cast posix.SIG_IGN)
		}
		if envp != nil {
			for candidate in candidates {
				posix.execve(candidate, &argv[0], envp)
				exec_err := posix.errno()
				if exec_err == .ENOEXEC {
					// Executable text wrapper without a shebang:
					// execvp retries it through /bin/sh; retain
					// that fallback with the rebuilt child
					// environment instead of failing the spawn.
					shell_argv[0] = "/bin/sh"
					shell_argv[1] = candidate
					posix.execve("/bin/sh", &shell_argv[0], envp)
					exec_err = posix.errno()
				}
				// Candidate-local errors (missing interpreter,
				// permission, format) fall through to the next
				// PATH candidate, as execvp does. Fatal errors
				// (ETXTBSY: the selected candidate is open for
				// writing) stop the search: running a
				// lower-priority program instead would silently
				// substitute a different transport/tool.
				if !exec_error_continues_search(exec_err) {
					break
				}
			}
		} else {
			posix.execvp(bin_cstr, &argv[0])
		}
		posix._exit(1)
	}
	posix.pthread_sigmask(.SETMASK, &old_mask, nil)
	if pid > 0 {
		// Also set it from the parent to close the race where cleanup fires
		// before the child reaches setpgid. If both calls fail, the live-child
		// cleanup path falls back to signaling the direct child PID.
		// A detached child must NOT be made a group leader from here:
		// that would make its setsid fail and keep the controlling
		// terminal. Its own setsid establishes the group; cleanup
		// before it runs falls back to the direct PID as above.
		if !detach_from_terminal {
			pgid_ok := posix.setpgid(pid, pid) == .OK
			_ = pgid_ok // Recorded for potential future diagnostics
		}
		register_active_child_pid(pid)
		return pid, true
	}
	return -1, false
}

// kill_live_process_group signals the isolated process group created by
// exec_cmd_async while the leader is still unreaped. Ownership is
// revalidated inside a child reservation (see begin_child_reservation):
// a leader already auto-reaped under an inherited SIGCHLD=SIG_IGN
// peeks .Lost and is not signalled at all, and a leader exiting
// during the window stays an unreaped zombie reserving its ID, so
// neither the group signal nor the direct-PID fallback (both
// setpgid calls in exec_cmd_async failed and no group was formed)
// can land on a reused ID. The numeric-PID fallback runs only
// when the reservation was established. Callers must not use this
// after reaping the leader; kill_orphaned_process_group covers
// descendants of a reaped leader.
kill_live_process_group :: proc(pid: posix.pid_t, sig: posix.Signal = .SIGKILL) -> bool {
	if pid <= 0 {
		return false
	}
	reservation := begin_child_reservation()
	defer end_child_reservation(reservation)
	if peek_child_exit(pid) == .Lost {
		return false
	}
	if posix.killpg(pid, sig) == .OK {
		return true
	}
	if !reservation.established {
		return false
	}
	return posix.kill(pid, sig) == .OK
}

// kill_orphaned_process_group cleans up descendants after the group leader
// has exited. It signals the group only and never the numeric PID.
// Callers must keep the leader unreaped until this returns (or have
// otherwise reserved the group ID), so the ID cannot have been
// reused by an unrelated group. Returns false when no group
// members remain.
kill_orphaned_process_group :: proc(pid: posix.pid_t, sig: posix.Signal = .SIGKILL) -> bool {
	if pid <= 0 {
		return false
	}
	return posix.killpg(pid, sig) == .OK
}

// wait_pid_ok reaps a pid spawned by exec_cmd_async and reports whether it
// exited cleanly (status 0). Blocking, like exec_cmd's internal wait.
wait_pid_ok :: proc(pid: posix.pid_t) -> bool {
	status: c.int
	posix.waitpid(pid, &status, nil)
	unregister_active_child_pid(pid)
	return status == 0
}

// try_reap_pid polls a child spawned by exec_cmd_async WITHOUT blocking,
// for timer-driven supervision loops (TINA isolates must never block in a
// handler). Returns (done, ok): done=false means still running (ok is
// meaningless); done=true means reaped, with ok = exited status 0.
// A waitpid error (e.g. ECHILD) counts as reaped-with-failure: the caller
// treats it as a failed pull, same as a nonzero exit.
try_reap_pid :: proc(pid: posix.pid_t) -> (done: bool, ok: bool) {
	reaped, status := try_reap_pid_status(pid)
	if !reaped do return false, false
	return true, status == 0
}

// try_reap_pid_status is try_reap_pid with the raw wait status preserved,
// for callers that distinguish exit codes (__install-one: 0/2/other).
// Returns (reaped, status): reaped=false means still running (status is
// meaningless). A waitpid error yields a nonzero status so the caller maps
// it to failure, matching try_reap_pid. Decode with posix.WIFEXITED /
// posix.WEXITSTATUS / posix.WIFSIGNALED.
try_reap_pid_status :: proc(pid: posix.pid_t) -> (reaped: bool, status: c.int) {
	status = 0
	// Serialize waitpid(WNOHANG)+unregister with
	// forward_cancellation_to_children so cancellation forwarding
	// cannot peek a child alive, pause, and signal its group after
	// this thread reaps and releases the PID for reuse.
	sync.mutex_lock(&active_child_pids_mu)
	defer sync.mutex_unlock(&active_child_pids_mu)
	res := posix.waitpid(pid, &status, {.NOHANG})
	if res == 0 {
		return false, 0
	}
	if res != pid {
		// Interrupted by a caught signal (EINTR), not a state change: the
		// child is still running, so report not-reaped and let the next
		// supervision tick retry. Matters on shard threads, where trap and
		// watchdog signals are caught. Every other error (e.g. ECHILD)
		// still fails fast. errno is read immediately — no calls in between.
		if posix.errno() == .EINTR {
			return false, 0
		}
		unregister_active_child_pid_locked(pid)
		return true, -1
	}
	unregister_active_child_pid_locked(pid)
	return true, status
}

// Child_Exit_Peek classifies a peek_child_exit observation. Lost is
// distinct from a confirmed failed exit: ownership of the PID is
// gone (ECHILD — e.g. SIGCHLD inherited as SIG_IGN auto-reaped the
// child), so the numeric PID/group may already belong to an unrelated
// process and must never be signalled.
Child_Exit_Peek :: enum {
	Running,
	Exited_Ok,
	Exited_Failed,
	Lost,
}

// peek_child_exit reports whether pid has exited WITHOUT reaping it
// (waitid with WNOWAIT), and whether it exited cleanly. The zombie
// leader keeps its PID — and therefore its process-group ID — reserved,
// so group cleanup signalled after a confirmed-exit peek can never hit
// a reused ID; reap with try_reap_pid only after that cleanup.
// .Running means still running (or the peek was interrupted; poll
// again). A waitid error other than EINTR (e.g. ECHILD, already
// reaped elsewhere / auto-reaped under SIG_IGN) reports .Lost:
// callers retire the slot/registration without signalling the PID or
// its group, since either may have been reused.
peek_child_exit :: proc(pid: posix.pid_t) -> Child_Exit_Peek {
	peek, _ := peek_child_exit_status(pid)
	return peek
}

// peek_child_exit_status is peek_child_exit plus the exit code
// (-1 unless the child exited normally), read without reaping so
// the leader's PID/process-group ID stays reserved until the
// caller finishes any group cleanup and reaps it.
peek_child_exit_status :: proc(pid: posix.pid_t) -> (Child_Exit_Peek, int) {
	if pid <= 0 {
		return .Lost, -1
	}
	info: posix.siginfo_t
	// si_pid is zeroed when WNOHANG finds no state change.
	info.si_pid = 0
	if posix.waitid(.P_PID, posix.id_t(pid), &info, {.EXITED, .NOHANG, .NOWAIT}) != 0 {
		if posix.errno() == .EINTR {
			return .Running, -1
		}
		return .Lost, -1
	}
	if info.si_pid != pid {
		return .Running, -1
	}
	if info.si_code.chld == .EXITED {
		if info.si_status == 0 {
			return .Exited_Ok, 0
		}
		return .Exited_Failed, int(info.si_status)
	}
	return .Exited_Failed, -1
}

// move_fd_above_stdio relocates a setup descriptor (capture pipe
// write end, /dev/null) above the standard descriptors in a forked
// child, closing the original. When stdin/stdout/stderr were closed
// in the parent, the pipe or /dev/null can occupy descriptor 0, 1,
// or 2 itself: dup2(1, 1) is then a no-op and the following close(1)
// would close the very redirection target just installed (captured
// output silently empty), and closing a /dev/null that landed on 0
// after dup2-ing it to 2 would close the child's stdin. Moving
// setup descriptors above 2 first makes every dup2+close pair safe.
// Falls back to the original descriptor if the dup fails.
@(private)
move_fd_above_stdio :: proc(fd: posix.FD) -> posix.FD {
	if fd > 2 {
		return fd
	}
	moved := posix.fcntl(fd, .DUPFD_CLOEXEC, c.int(3))
	if moved < 0 {
		return fd
	}
	posix.close(fd)
	return posix.FD(moved)
}

// exec_cmd_capture_status is exec_cmd_capture plus ok: false when the
// command could not run (fork/pipe failure, exec failure such as a
// dangling PATH symlink) or exited nonzero. Callers for whom empty
// output is a meaningful success (e.g. patchelf --print-rpath on a
// file with no RPATH) must use this form, or a missing tool reads as
// "nothing to do".
// trim_output=false returns the captured bytes exactly as written:
// callers reading values where leading/trailing whitespace is
// significant (e.g. a git config value) strip only their own record
// delimiter instead of inheriting a blanket trim.
exec_cmd_capture_status :: proc(bin: string, args: []string, buf: []u8, suppress_stderr := true, trim_output := true) -> (output: string, truncated: bool, ok: bool) {
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for i in 0..<len(args) {
		argv[i] = strings.clone_to_cstring(args[i], context.temp_allocator)
	}
	argv[len(args)] = nil

	bin_cstr := strings.clone_to_cstring(bin, context.temp_allocator)

	pipe_fds: [2]posix.FD
	if !pipe_cloexec(&pipe_fds) {
		return "", false, false
	}

	pid := fork_guarded()
	if pid == 0 {
		// Child: redirect stdout to pipe write end. Move the
		// write end above stdio first: it may itself be
		// descriptor 1 when stdout was closed (see
		// move_fd_above_stdio).
		pipe_write := move_fd_above_stdio(pipe_fds[1])
		posix.close(pipe_fds[0])
		posix.dup2(pipe_write, posix.FD(1))
		posix.close(pipe_write)

		// Redirect stderr to /dev/null to suppress noisy warnings/errors from captured commands
		if suppress_stderr {
			null_handle, open_err := os.open("/dev/null", os.O_WRONLY)
			if open_err == nil {
				null_fd := move_fd_above_stdio(posix.FD(os.fd(null_handle)))
				posix.dup2(null_fd, posix.FD(2))
				posix.close(null_fd)
			}
		}

		reset_child_signals()
		posix.execvp(bin_cstr, &argv[0])
		posix._exit(1)
	} else if pid > 0 {
		posix.close(pipe_fds[1])

		total := 0
		for total < len(buf) - 1 {
			n := posix.read(pipe_fds[0], &buf[total], uint(int(len(buf)) - total))
			if n <= 0 {
				break
			}
			total += int(n)
		}
		// If we filled the buffer, the child may have written more that
		// couldn't fit. Drain the rest instead of closing the pipe:
		// closing early SIGPIPEs a still-writing child, whose nonzero
		// status then masqueraded as "no output" and hid truncation.
		truncated = false
		if total >= len(buf) - 1 {
			extra: [4096]u8
			for {
				n := posix.read(pipe_fds[0], &extra[0], uint(len(extra)))
				if n <= 0 {
					break
				}
				truncated = true
			}
		}
		posix.close(pipe_fds[0])

		// Reap the child, retrying on EINTR (a caught signal does not
		// change the child's state). The wait result must be checked:
		// on failure (e.g. SIGCHLD inherited as SIG_IGN, so the child
		// was auto-reaped) status is unset, and reading it could
		// report a failed command as an empty-output success.
		status: c.int
		for {
			res := posix.waitpid(pid, &status, {})
			if res == pid {
				break
			}
			if res < 0 && posix.errno() == .EINTR {
				continue
			}
			return "", truncated, false
		}
		if !posix.WIFEXITED(status) || posix.WEXITSTATUS(status) != 0 {
			return "", truncated, false
		}

		if trim_output {
			return strings.trim_space(string(buf[:total])), truncated, true
		}
		return string(buf[:total]), truncated, true
	}
	posix.close(pipe_fds[0])
	posix.close(pipe_fds[1])
	return "", false, false
}

exec_cmd_capture :: proc(bin: string, args: []string, buf: []u8, suppress_stderr := true, trim_output := true) -> (output: string, truncated: bool) {
	output, truncated, _ = exec_cmd_capture_status(bin, args, buf, suppress_stderr, trim_output)
	return output, truncated
}

// Capture children killed at the bound that outlive the reap grace
// (uninterruptible I/O) stay registered here and are drained
// non-blockingly by later bounded captures, so they do not stay
// zombies for the process lifetime.
@(private)
deferred_capture_reap_mu: sync.Mutex
@(private)
deferred_capture_reap_pids: [dynamic]posix.pid_t

@(private)
defer_capture_reap_pid :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.mutex_lock(&deferred_capture_reap_mu)
	defer sync.mutex_unlock(&deferred_capture_reap_mu)
	if deferred_capture_reap_pids.allocator.procedure == nil {
		deferred_capture_reap_pids = make([dynamic]posix.pid_t, 0, 4, runtime.heap_allocator())
	}
	append(&deferred_capture_reap_pids, pid)
}

@(private)
drain_deferred_capture_reaps :: proc() {
	sync.mutex_lock(&deferred_capture_reap_mu)
	defer sync.mutex_unlock(&deferred_capture_reap_mu)
	i := 0
	for i < len(deferred_capture_reap_pids) {
		reaped, _ := try_reap_pid(deferred_capture_reap_pids[i])
		if reaped {
			unordered_remove(&deferred_capture_reap_pids, i)
		} else {
			i += 1
		}
	}
}

// exec_cmd_capture_bounded_status is exec_cmd_capture_bounded plus
// exec_failed (true when the child could not exec at all, reported
// over a cloexec error pipe) and exit_code (the child's exit status,
// or -1 when it was signalled, lost to auto-reaping, killed at the
// bound, or never exec'd). Configuration callers must reject exec
// failure and fatal exit codes (e.g. git config exiting 128 on a
// malformed included file) instead of reading empty output as an
// absent key, while a missing-key exit (git config: 1) still
// completes. completed remains a process-completion result,
// independent of exit status.
//
// exec_cmd_capture_bounded is exec_cmd_capture with a hard bound:
// the read polls instead of blocking, so a command that hangs (e.g.
// `git config` following an include.path to a FIFO or to
// /proc/self/fd/0) cannot prevent the caller from honouring its
// deadline or a captured cancellation signal. The child runs in
// its own process group with stdin from /dev/null (a captured
// config read must never consume or block on the terminal), and is
// registered for cancellation forwarding. On timeout or
// cancellation the child's process group is killed and reaped
// (deferred if it outlives the grace), and completed=false: the
// caller must not read that as empty output. Completion means EOF
// on stdout, not just the leader exiting: a background helper that
// still owns stdout is waited on (within the bound) for its output,
// and killed with its process group if the bound expires first. A
// command that runs to completion reports completed=true whatever
// its exit status, with its output (possibly empty) — matching
// exec_cmd_capture,
// whose callers read a missing git config key as empty output.
// timeout <= 0 or an already-captured cancellation completes
// nothing and spawns nothing.
exec_cmd_capture_bounded_status :: proc(bin: string, args: []string, buf: []u8, timeout: time.Duration, suppress_stderr := true, trim_output := true) -> (output: string, truncated: bool, completed: bool, exec_failed: bool, exit_code: int) {
	drain_deferred_capture_reaps()
	if timeout <= 0 {
		return "", false, false, false, -1
	}
	if _, cancelled := cancellation_requested(); cancelled {
		return "", false, false, false, -1
	}
	argv := make([]cstring, len(args) + 1, context.temp_allocator)
	for i in 0 ..< len(args) {
		argv[i] = strings.clone_to_cstring(args[i], context.temp_allocator)
	}
	argv[len(args)] = nil
	bin_cstr := strings.clone_to_cstring(bin, context.temp_allocator)

	pipe_fds: [2]posix.FD
	// Cloexec on both ends, atomically where supported (see
	// pipe_cloexec): a concurrent sibling spawn must not inherit
	// the write end and hold this capture's pipe open past the
	// child's exit. dup2 clears it on the child's stdout.
	if !pipe_cloexec(&pipe_fds) {
		return "", false, false, false, -1
	}
	// Exec-error pipe: cloexec write end closes on successful
	// exec (parent sees EOF); on exec failure the child writes a
	// byte first. Background helpers cannot inherit it.
	err_fds: [2]posix.FD
	if !pipe_cloexec(&err_fds) {
		posix.close(pipe_fds[0])
		posix.close(pipe_fds[1])
		return "", false, false, false, -1
	}
	// Block cancellation signals around fork, as exec_cmd_async
	// does: a signal forwarded into the fork/exec window stays
	// pending until reset_child_signals restores SIG_DFL, instead
	// of being consumed by the inherited cancellation handler.
	block_mask, old_mask: posix.sigset_t
	posix.sigemptyset(&block_mask)
	posix.sigaddset(&block_mask, .SIGINT)
	posix.sigaddset(&block_mask, .SIGTERM)
	posix.pthread_sigmask(.BLOCK, &block_mask, &old_mask)
	pid := fork_guarded()
	if pid == 0 {
		_ = posix.setpgid(0, 0)
		// Move setup descriptors above stdio first: with
		// stdin/stdout closed the pipe can occupy 0 and 1, and
		// dup2(1, 1) followed by close(1) would close the
		// capture writer, yielding completed empty output;
		// /dev/null can likewise land on 0 (see
		// move_fd_above_stdio).
		pipe_write := move_fd_above_stdio(pipe_fds[1])
		err_write := move_fd_above_stdio(err_fds[1])
		posix.close(pipe_fds[0])
		posix.close(err_fds[0])
		posix.dup2(pipe_write, posix.FD(1))
		posix.close(pipe_write)
		if null_handle, open_err := os.open("/dev/null", os.O_RDWR); open_err == nil {
			null_fd := move_fd_above_stdio(posix.FD(os.fd(null_handle)))
			posix.dup2(null_fd, posix.FD(0))
			if suppress_stderr {
				posix.dup2(null_fd, posix.FD(2))
			}
			posix.close(null_fd)
		}
		reset_child_signals()
		posix.execvp(bin_cstr, &argv[0])
		failed: u8 = 1
		_ = posix.write(err_write, &failed, 1)
		posix._exit(1)
	}
	posix.pthread_sigmask(.SETMASK, &old_mask, nil)
	if pid < 0 {
		posix.close(pipe_fds[0])
		posix.close(pipe_fds[1])
		posix.close(err_fds[0])
		posix.close(err_fds[1])
		return "", false, false, true, -1
	}
	posix.close(pipe_fds[1])
	posix.close(err_fds[1])
	_ = posix.setpgid(pid, pid)
	register_active_child_pid(pid)
	flags := posix.fcntl(pipe_fds[0], .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(pipe_fds[0], .SETFL, flags | posix.O_NONBLOCK)
	}
	err_flags := posix.fcntl(err_fds[0], .GETFL)
	if err_flags >= 0 {
		_ = posix.fcntl(err_fds[0], .SETFL, err_flags | posix.O_NONBLOCK)
	}

	start := time.tick_now()
	total := 0
	eof := false
	// exited: leader confirmed exited via WNOWAIT peek but NOT yet
	// reaped — its zombie keeps the process-group ID reserved, so
	// deadline cleanup of a stdout-holding descendant can never
	// signal a reused group ID. Reaped only after cleanup/EOF.
	exited := false
	reaped := false
	// lost: ownership of the leader is gone (ECHILD — an inherited
	// SIGCHLD=SIG_IGN auto-reaped it), so its numeric PID/group may
	// already belong to an unrelated process and must never be
	// signalled, however the deadline expires.
	lost := false
	exit_code = -1
	exec_failed = false
	for {
		if !exec_failed {
			err_byte: u8
			if posix.read(err_fds[0], &err_byte, 1) > 0 {
				exec_failed = true
			}
		}
		if _, cancelled := cancellation_requested(); cancelled || time.tick_since(start) >= timeout {
			// Kill the whole group (git may have spawned helpers
			// holding the pipe), then reap within a short grace so
			// no zombie or lock-holding orphan survives. Establish
			// ownership first: a leader that auto-reaped under
			// SIGCHLD=SIG_IGN while a successful read continued
			// before reap polling is .Lost, and signalling its
			// retired PID (kill_live_process_group's direct-PID
			// fallback included) could kill an unrelated process
			// that reused it. Retire a lost leader unsignalled.
			// kill_live_process_group revalidates under a child
			// reservation, closing the window where the leader
			// exits and auto-reaps between this peek and the
			// signal.
			if !exited && peek_child_exit(pid) == .Lost {
				lost = true
				exited = true
				reaped = true
				_, _ = try_reap_pid(pid) // unregister; ECHILD expected
			}
			if lost {
				// Signal neither PID nor group (see above).
			} else if !exited {
				kill_live_process_group(pid, .SIGKILL)
			} else if !eof {
				// Leader exited but is still unreaped (see exited
				// above), so its group ID cannot have been reused:
				// kill the stdout-holding helper's group (group
				// only, never the numeric PID) before reaping.
				kill_orphaned_process_group(pid, .SIGKILL)
			}
			reap_start := time.tick_now()
			for !reaped && time.tick_since(reap_start) < 2 * time.Second {
				done, _ := try_reap_pid(pid)
				if done {
					reaped = true
					break
				}
				time.sleep(5 * time.Millisecond)
			}
			if !reaped {
				// Still unreaped past the grace (uninterruptible
				// I/O): keep it registered and drain it on a later
				// bounded capture instead of leaking the zombie.
				defer_capture_reap_pid(pid)
			}
			posix.close(pipe_fds[0])
			posix.close(err_fds[0])
			return "", truncated, false, exec_failed, -1
		}
		if !eof {
			if total < len(buf) - 1 {
				n := posix.read(pipe_fds[0], &buf[total], uint(int(len(buf)) - total))
				if n > 0 {
					total += int(n)
					continue
				} else if n == 0 {
					eof = true
				} else if posix.errno() != .EAGAIN && posix.errno() != .EINTR {
					eof = true
				}
			} else {
				extra: [4096]u8
				n := posix.read(pipe_fds[0], &extra[0], uint(len(extra)))
				if n > 0 {
					truncated = true
					continue
				} else if n == 0 {
					eof = true
				} else if posix.errno() != .EAGAIN && posix.errno() != .EINTR {
					eof = true
				}
			}
		}
		if !exited {
			peek, peek_code := peek_child_exit_status(pid)
			if peek != .Running {
				exited = true
				exit_code = peek_code
				if peek == .Lost {
					// ECHILD, not an exit we own: ownership was
					// lost (auto-reaped under SIGCHLD=SIG_IGN), so
					// the deadline path must not signal the group
					// even though a helper may still own stdout.
					// Unregister now; nothing remains to reap.
					lost = true
					reaped = true
					_, _ = try_reap_pid(pid)
				}
				// Drain whatever the child wrote before exiting;
				// the pipe is nonblocking, so this terminates.
				// EAGAIN/EINTR is not EOF: a background helper may
				// still own stdout and write later, so stop
				// draining and let the outer loop keep polling
				// (within the deadline) until a 0-byte read.
				for !eof {
					// A background helper writing continuously
					// never yields EAGAIN/EOF, so this drain
					// must honour the deadline/cancellation
					// itself: break to the outer loop, which
					// kills the orphaned group and reports
					// not-completed.
					if _, cancelled := cancellation_requested(); cancelled || time.tick_since(start) >= timeout {
						break
					}
					if total < len(buf) - 1 {
						n := posix.read(pipe_fds[0], &buf[total], uint(int(len(buf)) - total))
						if n > 0 {
							total += int(n)
							continue
						} else if n == 0 {
							eof = true
						} else if posix.errno() == .EAGAIN || posix.errno() == .EINTR {
							break
						} else {
							eof = true
						}
					} else {
						extra: [4096]u8
						n := posix.read(pipe_fds[0], &extra[0], uint(len(extra)))
						if n > 0 {
							truncated = true
							continue
						} else if n == 0 {
							eof = true
						} else if posix.errno() == .EAGAIN || posix.errno() == .EINTR {
							break
						} else {
							eof = true
						}
					}
				}
			}
		}
		if eof && exited {
			break
		}
		time.sleep(2 * time.Millisecond)
	}
	// EOF reached (or the leader was lost): now reap the leader,
	// which stayed unreaped through any group cleanup above.
	// exit_code was captured by the WNOWAIT peek, so a reap error
	// here does not lose it.
	if !reaped {
		for _ in 0 ..< 100 {
			done, _ := try_reap_pid(pid)
			if done {
				reaped = true
				break
			}
			time.sleep(2 * time.Millisecond)
		}
		if !reaped {
			defer_capture_reap_pid(pid)
		}
	}
	if !exec_failed {
		err_byte: u8
		if posix.read(err_fds[0], &err_byte, 1) > 0 {
			exec_failed = true
		}
	}
	posix.close(pipe_fds[0])
	posix.close(err_fds[0])
	if exec_failed {
		return "", truncated, false, true, -1
	}
	if trim_output {
		return strings.trim_space(string(buf[:total])), truncated, true, false, exit_code
	}
	return string(buf[:total]), truncated, true, false, exit_code
}

exec_cmd_capture_bounded_exec :: proc(bin: string, args: []string, buf: []u8, timeout: time.Duration, suppress_stderr := true, trim_output := true) -> (output: string, truncated: bool, completed: bool, exec_failed: bool) {
	output, truncated, completed, exec_failed, _ = exec_cmd_capture_bounded_status(bin, args, buf, timeout, suppress_stderr, trim_output)
	return output, truncated, completed, exec_failed
}

exec_cmd_capture_bounded :: proc(bin: string, args: []string, buf: []u8, timeout: time.Duration, suppress_stderr := true, trim_output := true) -> (output: string, truncated: bool, completed: bool) {
	output, truncated, completed, _, _ = exec_cmd_capture_bounded_status(bin, args, buf, timeout, suppress_stderr, trim_output)
	return output, truncated, completed
}

exec_cmd_in_dir :: proc(dir, bin: string, args: []string) -> bool {
	if GLOBAL_DEBUG {
		fmt.printf("+ (in %s) ", dir)
		for arg, idx in args {
			if idx > 0 do fmt.print(" ")
			fmt.print(arg)
		}
		fmt.println()
	}
	argv := make([]cstring, len(args)+1, context.temp_allocator)
	for i in 0..<len(args) {
		argv[i] = strings.clone_to_cstring(args[i], context.temp_allocator)
	}
	argv[len(args)] = nil
	bin_cstr := strings.clone_to_cstring(bin, context.temp_allocator)
	dir_cstr := strings.clone_to_cstring(dir, context.temp_allocator)
	pid := fork_guarded()
	if pid == 0 {
		if posix.chdir(dir_cstr) != .OK {
			posix._exit(127)
		}
		reset_child_signals()
		posix.execvp(bin_cstr, &argv[0])
		posix._exit(1)
	} else if pid > 0 {
		status: c.int
		posix.waitpid(pid, &status, nil)
		return status == 0
	}
	return false
}

cp_fallback :: proc(src: string, dst: string) -> bool {
	when ODIN_OS == .Linux {
		args := []string{"cp", "--reflink=auto", "-R", src, dst}
		return exec_cmd("cp", args)
	} else {
		args := []string{"cp", "-R", src, dst}
		return exec_cmd("cp", args)
	}
}

cow_copy :: proc(src: string, dst: string) -> bool {
	if clone_tree(src, dst) {
		return true
	}
	if os.exists(dst) {
		_ = os.remove_all(dst)
	}
	return cp_fallback(src, dst)
}

@(private="file")
_gh_token: string
@(private="file")
_gh_token_fetched: bool

find_gh_binary :: proc() -> string {
	// Try common absolute paths first. The child of `posix.execvp` does NOT
	// search PATH for a relative name in some environments, so we need to
	// resolve `gh` to a full path before calling exec.
	candidates := []string{
		"/usr/bin/gh",
		"/usr/local/bin/gh",
		"/opt/homebrew/bin/gh",
		"/home/linuxbrew/.linuxbrew/bin/gh",
	}
	for c in candidates {
		if os.is_file(c) {
			return c
		}
	}
	// Fall back to PATH search.
	if path_env := os.get_env("PATH", context.temp_allocator); len(path_env) > 0 {
		for dir in strings.split(path_env, ":", context.temp_allocator) {
			full := fmt.tprintf("%s/gh", dir)
			if os.is_file(full) {
				return strings.clone(full, context.allocator)
			}
		}
	}
	return ""
}

get_gh_token :: proc() -> string {
	if !_gh_token_fetched {
		_gh_token_fetched = true
		buf: [512]u8
		gh_path := find_gh_binary()
		if len(gh_path) > 0 {
			args := []string{"gh", "auth", "token"}
			token, was_truncated := exec_cmd_capture(gh_path, args, buf[:])
			if !was_truncated && len(token) > 0 {
				_gh_token = token
			}
		}
		if _gh_token == "" {
			_gh_token = os.get_env("GITHUB_TOKEN", context.temp_allocator)
		}
		if _gh_token != "" {
			_gh_token = strings.clone(_gh_token, context.allocator)
		}
	}
	return _gh_token
}
