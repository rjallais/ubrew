// Per-formula install lock.
//
// Two ubrew processes installing the same formula raced on the target
// marker, parked backups, links, and the linked-keg record: the second
// process overwrote the first's .ubrew_target_<v>.active marker, and if it
// then failed, its cleanup removed the first process's completed keg (the
// marker "proved" ownership because it had been legitimately overwritten).
// Only mutual exclusion fixes that; a unique attempt token does not.
//
// The lock is an fcntl advisory lock held across the whole install kernel,
// so snapshots, parking, linking, and cleanup for one formula serialize
// across processes. The kernel releases it on process death (including
// SIGKILL), so there is no stale-lock state to reclaim. POSIX fcntl locks
// are per-process: legacy-pool threads in one process do not serialize
// against each other, and closing any descriptor for the file drops the
// process's lock, so a batch must never contain the same canonical
// formula twice (job building dedupes alias+canonical requests).
// `brew` does not honor this lock.

package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "installer"

@(private)
formula_lock_path :: proc(name: string) -> string {
	// Unambiguous, bounded encoding (see installer.lock_key_encode):
	// distinct names such as org/repo_a/b and org/repo/a_b must not
	// share a lock file — fcntl locks are per-process, so two legacy
	// workers on one shared file would each believe they held it,
	// and either closing its descriptor would drop the other's
	// protection. The "formula-" prefix keeps this namespace
	// disjoint from the claim locks ("claim-<dir key>.lock") and
	// cask locks ("cask-<key>.lock") sharing db/locks: a formula
	// literally named claim-/opt/ubrew/bin otherwise mapped to the
	// claim lock for that bin directory, and releasing the claim
	// lock mid-install dropped the formula lock with it.
	// 242 = 255 (NAME_MAX) - len("formula-") - len(".lock").
	return fmt.tprintf("%s/db/locks/formula-%s.lock", installer.UBREW_ROOT, installer.lock_key_encode(name, 242))
}

@(private)
open_lock_file :: proc(path: string) -> (posix.FD, bool) {
	if idx := strings.last_index_byte(path, '/'); idx > 0 {
		_ = os.make_directory_all(path[:idx], os.perm(0o755))
	}
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.RDWR, .CREAT}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	return fd, fd != -1
}

@(private)
lock_flock :: proc() -> posix.flock {
	return posix.flock{
		l_start  = 0,
		l_len    = 0,
		l_pid    = 0,
		l_type   = posix.Lock_Type.WRLCK,
		l_whence = c.short(0), // SEEK_SET
	}
}

// lock_contention_errno reports whether a SETLK failure means another
// process holds the lock (EACCES/EAGAIN) rather than a real lock error
// such as ENOLCK, which must surface as ok=false instead of a false
// "waiting for another process" / deferred-retry-as-held outcome.
@(private)
lock_contention_errno :: proc(err: posix.Errno) -> bool {
	return err == .EACCES || err == .EAGAIN
}

// try_file_lock attempts a non-blocking exclusive lock; acquired=false means
// another process holds it (not an error). Used by tests and by the
// blocking acquire to decide whether to print a waiting message.
@(private)
try_file_lock :: proc(path: string) -> (fd: posix.FD, acquired: bool, ok: bool) {
	fd, ok = open_lock_file(path)
	if !ok {
		return -1, false, false
	}
	fl := lock_flock()
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLK, &fl) != 0 {
		// Read errno before close, which can change it.
		err := posix.errno()
		if err == .EINTR {
			// A caught signal interrupted the attempt; that is
			// neither contention nor a lock failure, so retry
			// instead of aborting the install (the blocking
			// SETLKW path below already retries EINTR).
			continue
		}
		posix.close(fd)
		if lock_contention_errno(err) {
			return -1, false, true
		}
		return -1, false, false
	}
	return fd, true, true
}

// try_acquire_formula_lock is the non-blocking form for parent-side
// recovery: it must never wait on a competitor (or a still-alive deferred
// child) while holding up batch return. acquired=false means another
// process holds the lock; ok=false means the lock file itself failed.
// Either way the caller must not mutate the rack.
try_acquire_formula_lock :: proc(name: string) -> (fd: posix.FD, acquired: bool, ok: bool) {
	return try_file_lock(formula_lock_path(name))
}

// acquire_formula_lock blocks until this process holds the formula's install
// lock. Closing the returned fd releases it. ok=false means the lock file
// could not be opened/locked at all; the caller must not install unlocked.
acquire_formula_lock :: proc(name: string) -> (posix.FD, bool) {
	path := formula_lock_path(name)
	fd, acquired, ok := try_file_lock(path)
	if !ok {
		return -1, false
	}
	if acquired {
		return fd, true
	}
	fmt.printf("==> Waiting for another ubrew process installing %s...\n", name)
	fd, ok = open_lock_file(path)
	if !ok {
		return -1, false
	}
	fl := lock_flock()
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLKW, &fl) != 0 {
		if posix.errno() != .EINTR {
			posix.close(fd)
			return -1, false
		}
	}
	return fd, true
}
