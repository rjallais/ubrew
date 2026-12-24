package main

import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(test)
test_formula_lock_excludes_other_processes :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-lock-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	path := strings.clone(os.name(tmp), context.allocator)
	defer delete(path, context.allocator)
	defer os.remove(path)
	_ = os.close(tmp)
	_ = os.remove(path)

	fd, acquired, ok := try_file_lock(path)
	testing.expect(t, ok && acquired, "first lock must be acquired")
	if !acquired do return

	// A second process must not acquire the lock while we hold it (fcntl
	// locks are per-process, so this needs a real fork). The test runner
	// is threaded, so the child sticks to async-signal-safe calls on a
	// path prepared before the fork: no allocation, no runtime helpers.
	path_cstr := strings.clone_to_cstring(path, context.temp_allocator)
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork must succeed")
		posix.close(fd)
		return
	}
	if pid == 0 {
		child_fd := posix.open(path_cstr, {.RDWR}, {})
		if child_fd == -1 {
			posix._exit(2)
		}
		fl := lock_flock()
		// Exit 0 only when the lock is correctly refused.
		posix._exit(0 if posix.fcntl(child_fd, posix.FCNTL_Cmd.SETLK, &fl) != 0 else 1)
	}
	status: c.int
	if posix.waitpid(pid, &status, nil) != pid {
		testing.expect(t, false, "waitpid must reap the lock child")
	} else {
		testing.expect_value(t, status, c.int(0))
	}

	posix.close(fd)
	fd2, acquired2, ok2 := try_file_lock(path)
	testing.expect(t, ok2 && acquired2, "lock must be acquirable after release")
	if acquired2 {
		posix.close(fd2)
	}
}

@(test)
test_lock_contention_errno_classification :: proc(t: ^testing.T) {
	// Only EACCES/EAGAIN mean another process holds the lock; other
	// SETLK errors (ENOLCK, EBADF, ...) are real failures (ok=false),
	// not contention to wait/defer on.
	testing.expect(t, lock_contention_errno(.EACCES))
	testing.expect(t, lock_contention_errno(.EAGAIN))
	testing.expect(t, !lock_contention_errno(.ENOLCK))
	testing.expect(t, !lock_contention_errno(.EBADF))
	testing.expect(t, !lock_contention_errno(.EINVAL))
}
