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
	// Close the read end before forking so neither process holds a
	// reader: if the parent still held it when the child wrote, the
	// write would succeed into the pipe buffer instead of returning
	// EPIPE, making the test scheduling-dependent.
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		testing.expect(t, false, "pipe failed")
		return
	}
	posix.close(fds[0])
	pid := posix.fork()
	if pid < 0 {
		posix.close(fds[1])
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		ignore_sigpipe()
		buf: [16]u8
		n := posix.write(fds[1], &buf[0], len(buf))
		if n != -1 || posix.errno() != .EPIPE {
			posix._exit(4)
		}
		posix._exit(0)
	}
	posix.close(fds[1])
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
	// returns EPIPE and the child exits 4 instead.
	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		testing.expect(t, false, "pipe failed")
		return
	}
	posix.close(fds[0])
	pid := posix.fork()
	if pid < 0 {
		posix.close(fds[1])
		testing.expect(t, false, "fork failed")
		return
	}
	if pid == 0 {
		ignore_sigpipe()
		restore_sigpipe_default()
		buf: [16]u8
		n := posix.write(fds[1], &buf[0], len(buf))
		if n != -1 || posix.errno() != .EPIPE {
			posix._exit(5)
		}
		posix._exit(4)
	}
	posix.close(fds[1])
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid")
	testing.expect(t, posix.WIFSIGNALED(status) && posix.WTERMSIG(status) == .SIGPIPE, "child died by SIGPIPE after restore")
}
