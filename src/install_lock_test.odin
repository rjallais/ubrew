package main

import "core:c"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:sync"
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

@(test)
test_formula_lock_path_distinct_for_ambiguous_names :: proc(t: ^testing.T) {
	// org/repo_a/b and org/repo/a_b are distinct formulas; a plain
	// `/` -> `_` flattening gave both org_repo_a_b.lock, so legacy
	// workers in one process shared a per-process fcntl lock and
	// either closing its descriptor dropped the other's protection.
	// formula_lock_path reads installer.UBREW_ROOT, which other
	// fixtures replace: hold both globals mutexes (established
	// order) for the whole test so the root cannot change
	// between the compared calls.
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	a := formula_lock_path("org/repo_a/b")
	b := formula_lock_path("org/repo/a_b")
	testing.expect(t, a != b, "ambiguous formula names must not share a lock file")
	testing.expect(t, formula_lock_path("wget") != a, "bare name differs from qualified")
	// Overlong names stay within NAME_MAX (255) including ".lock",
	// and distinct overlong names sharing a prefix still differ.
	long_a := strings.repeat("a", 300, context.temp_allocator)
	long_b := strings.concatenate({strings.repeat("a", 299, context.temp_allocator), "b"}, context.temp_allocator)
	pa := formula_lock_path(long_a)
	pb := formula_lock_path(long_b)
	testing.expect(t, pa != pb, "distinct overlong names must not share a lock file")
	base := pa[strings.last_index_byte(pa, '/') + 1:]
	testing.expect(t, len(base) <= 255, "lock basename within NAME_MAX")
	// Formula lock names are disjoint from claim and cask lock
	// names in the same directory: a formula named
	// claim-/opt/ubrew/bin must not map to that directory's
	// claim lock (claim-_2fopt_2fubrew_2fbin.lock), whose
	// release would drop the formula lock mid-install, and
	// cask-foo must not map to cask foo's lock.
	claim_named := formula_lock_path("claim-/opt/ubrew/bin")
	testing.expect(t, !strings.has_suffix(claim_named, "/claim-_2fopt_2fubrew_2fbin.lock"), "formula lock disjoint from claim lock")
	testing.expect(t, strings.has_suffix(claim_named, "/formula-claim-_2fopt_2fubrew_2fbin.lock"), "formula lock carries formula- prefix")
	testing.expect(t, !strings.has_suffix(formula_lock_path("cask-foo"), "/cask-foo.lock"), "formula lock disjoint from cask lock")
}
