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
	// locks are per-process, so this needs a real fork).
	pid := posix.fork()
	testing.expect(t, pid >= 0, "fork must succeed")
	if pid == 0 {
		_, child_acquired, child_ok := try_file_lock(path)
		posix.exit(0 if child_ok && !child_acquired else 1)
	}
	status: c.int
	posix.waitpid(pid, &status, nil)
	testing.expect_value(t, status, c.int(0))

	posix.close(fd)
	fd2, acquired2, ok2 := try_file_lock(path)
	testing.expect(t, ok2 && acquired2, "lock must be acquirable after release")
	if acquired2 {
		posix.close(fd2)
	}
}
