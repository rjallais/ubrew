// History_Writer tests — Phase 2 of the TINA migration.
//
// The writer is exercised against a redirected history.HISTORY_FILE (same
// swappable-global pattern as installer.CASKROOM_DIR in main_test.odin).
// The concurrent test is the regression net for deleting dag_history_mutex:
// N threads submitting through one writer must lose no updates.
//
// NOTE: the odin test runner executes tests across threads, so every test
// here holds hist_test_mutex for its whole body — the HISTORY_FILE global
// is process-wide. Tmp dirs are still unique per test as belt-and-braces.
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "history"
import "platform"

@(private)
hist_test_mutex: sync.Mutex

// setup_temp_history points history at a fresh file under a unique tmp dir.
// Returns the dir (for cleanup) and the previous HISTORY_FILE (for restore).
@(private)
setup_temp_history :: proc(tag: string) -> (root: string, old: string) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	root = fmt.tprintf("%s/ubrew-histtest-%s-%d", tmp_dir, tag, os.get_pid())
	_ = os.remove_all(root)
	old = history.HISTORY_FILE
	history.HISTORY_FILE = fmt.tprintf("%s/db/history.json", root)
	return root, old
}

@(test)
test_history_writer_install :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)

	root, old_hist := setup_temp_history("install")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}

	writer: History_Writer
	history_writer_submit(&writer, History_Op{kind = .Install, name = "tree", version = "9.1.0"})

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)

	testing.expect_value(t, len(names), 1)
	testing.expect(t, "tree" in entries, "tree must be recorded")
	if "tree" in entries {
		testing.expect_value(t, len(entries["tree"]), 1)
		if len(entries["tree"]) == 1 {
			testing.expect_value(t, entries["tree"][0].version, "9.1.0")
			testing.expect_value(t, entries["tree"][0].action, "install")
		}
	}
}

@(test)
test_history_writer_upgrade_preserves_entries :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)

	root, old_hist := setup_temp_history("upgrade")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}

	writer: History_Writer
	history_writer_submit(&writer, History_Op{kind = .Install, name = "tree", version = "9.1.0"})
	history_writer_submit(&writer, History_Op{kind = .Upgrade, name = "tree", version = "9.2.0", old_version = "9.1.0"})

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)

	// Read-modify-write must preserve the earlier install entry — this is
	// the property the old dag_history_mutex existed to protect.
	testing.expect_value(t, len(names), 1)
	if "tree" in entries {
		testing.expect_value(t, len(entries["tree"]), 2)
		if len(entries["tree"]) == 2 {
			testing.expect_value(t, entries["tree"][0].action, "install")
			testing.expect_value(t, entries["tree"][1].action, "upgrade")
			testing.expect_value(t, entries["tree"][1].version, "9.2.0")
			testing.expect_value(t, entries["tree"][1].from_version, "9.1.0")
		}
	} else {
		testing.expect(t, false, "tree must be recorded")
	}
}

@(test)
test_history_writer_uninstall :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)

	root, old_hist := setup_temp_history("uninstall")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}

	writer: History_Writer
	history_writer_submit(&writer, History_Op{kind = .Install, name = "jq", version = "1.7.1"})
	history_writer_submit(&writer, History_Op{kind = .Uninstall, name = "jq", version = "1.7.1"})

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)

	if "jq" in entries {
		testing.expect_value(t, len(entries["jq"]), 2)
		if len(entries["jq"]) == 2 {
			testing.expect_value(t, entries["jq"][1].action, "uninstall")
		}
	} else {
		testing.expect(t, false, "jq must be recorded")
	}
	_ = names
}

// ── Concurrency: the dag_history_mutex replacement must lose no updates ──

HIST_CONCURRENT_N :: 8

Hist_Submit_Args :: struct {
	writer: ^History_Writer,
	idx:    int,
}

// Each thread gets its own writer instance, as the pool,
// deferred-recovery, and supervised-child paths do: serialization
// must come from the shared history lock, not a shared instance.
Hist_Own_Writer_Args :: struct {
	idx: int,
}

hist_own_writer_thread :: proc(t: ^thread.Thread) {
	args := cast(^Hist_Own_Writer_Args)t.data
	writer: History_Writer
	name := fmt.aprintf("own-writer-pkg-%d", args.idx)
	defer delete(name)
	ver := fmt.aprintf("2.0.%d", args.idx)
	defer delete(ver)
	history_writer_submit(&writer, History_Op{kind = .Install, name = name, version = ver})
}

hist_submit_thread :: proc(t: ^thread.Thread) {
	args := cast(^Hist_Submit_Args)t.data
	name := fmt.aprintf("concurrent-pkg-%d", args.idx)
	defer delete(name)
	ver := fmt.aprintf("1.0.%d", args.idx)
	defer delete(ver)
	history_writer_submit(args.writer, History_Op{kind = .Install, name = name, version = ver})
}

@(test)
test_history_writer_concurrent_no_lost_updates :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)

	root, old_hist := setup_temp_history("concurrent")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}

	writer: History_Writer
	args := make([]Hist_Submit_Args, HIST_CONCURRENT_N, context.allocator)
	defer delete(args)
	threads := make([]^thread.Thread, HIST_CONCURRENT_N, context.allocator)
	defer delete(threads)

	for i in 0 ..< HIST_CONCURRENT_N {
		args[i] = Hist_Submit_Args{writer = &writer, idx = i}
		th := thread.create(hist_submit_thread)
		th.data = &args[i]
		thread.start(th)
		threads[i] = th
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)

	testing.expect_value(t, len(names), HIST_CONCURRENT_N)
	for i in 0 ..< HIST_CONCURRENT_N {
		name := fmt.tprintf("concurrent-pkg-%d", i)
		testing.expectf(t, name in entries, "%s must be recorded", name)
		if name in entries {
			testing.expect_value(t, len(entries[name]), 1)
		}
	}
}


@(test)
test_history_writer_distinct_instances_no_lost_updates :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("own-writers")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	args := make([]Hist_Own_Writer_Args, HIST_CONCURRENT_N, context.allocator)
	defer delete(args)
	threads := make([]^thread.Thread, HIST_CONCURRENT_N, context.allocator)
	defer delete(threads)
	for i in 0 ..< HIST_CONCURRENT_N {
		args[i] = Hist_Own_Writer_Args{idx = i}
		th := thread.create(hist_own_writer_thread)
		th.data = &args[i]
		thread.start(th)
		threads[i] = th
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	testing.expect_value(t, len(names), HIST_CONCURRENT_N)
	for i in 0 ..< HIST_CONCURRENT_N {
		name := fmt.tprintf("own-writer-pkg-%d", i)
		testing.expectf(t, name in entries, "%s must be recorded", name)
	}
}

@(test)
test_history_writer_submit_reports_save_failure :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("save-failure")
	dir := os.dir(history.HISTORY_FILE)
	defer {
		history.HISTORY_FILE = old_hist
		// Restore writability before cleanup: the fixture makes
		// the containing directory read-only below.
		_ = os.chmod(dir, os.perm(0o755))
		os.remove_all(root)
	}
	if posix.getuid() == 0 {
		return // root ignores directory write permission
	}
	// A valid, loadable history.json plus a pre-created lock file,
	// then a read-only containing directory: locking (opening the
	// existing lock file) and load_checked both succeed, but
	// history.save cannot create its temp sibling or rename it
	// over history.json. The submit must report that save failure
	// — a fixture that fails at load instead would never reach
	// save and could not pin its reporting.
	testing.expect(t, os.make_directory_all(dir, os.perm(0o755)) == nil, "history dir created")
	valid := "{\"packages\":{\"tree\":[{\"version\":\"9.1.0\",\"revision\":0,\"action\":\"install\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"event_id\":\"evt-1\"}]}}\n"
	testing.expect(t, os.write_entire_file_from_string(history.HISTORY_FILE, valid) == nil, "valid history written")
	lock_path := fmt.tprintf("%s.lock", history.HISTORY_FILE)
	testing.expect(t, os.write_entire_file_from_string(lock_path, "") == nil, "lock file pre-created")
	names, entries, load_ok := history.load_checked(context.allocator)
	testing.expect(t, load_ok && len(names) == 1, "fixture history loads cleanly before save")
	history.destroy(&names, &entries)
	testing.expect(t, os.chmod(dir, os.perm(0o555)) == nil, "history dir made read-only")
	writer: History_Writer
	testing.expect(t, !history_writer_submit(&writer, History_Op{kind = .Install, name = "jq", version = "1.7.1"}), "save failure must be reported, not discarded")
	if data, rerr := os.read_entire_file(history.HISTORY_FILE, context.allocator); rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), valid)
	} else {
		testing.expect(t, false, "original history file must survive the failed save")
	}
}

@(test)
test_history_writer_does_not_clobber_unreadable_or_corrupt_history :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("no-clobber")
	defer {
		// Restore the fixture's permissions while HISTORY_FILE
		// still names it: restoring old_hist first would chmod
		// the original history file instead.
		_ = os.chmod(history.HISTORY_FILE, os.perm(0o644))
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	_ = os.make_directory_all(os.dir(history.HISTORY_FILE), os.perm(0o755))
	writer: History_Writer

	// Missing file is legitimately empty history: load_checked ok.
	names, entries, ok := history.load_checked(context.allocator)
	testing.expect(t, ok && len(names) == 0, "missing history loads as empty, ok")
	history.destroy(&names, &entries)

	// Corrupt JSON must not be replaced by the partial state.
	corrupt := "{\"packages\":{\"tree\":[{\"version\":\"9.1.0\""
	_ = os.write_entire_file_from_string(history.HISTORY_FILE, corrupt)
	testing.expect(t, !history_writer_submit(&writer, History_Op{kind = .Install, name = "jq", version = "1.7.1"}),
		"corrupt history submit must fail")
	if data, rerr := os.read_entire_file(history.HISTORY_FILE, context.allocator); rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), corrupt)
	} else {
		testing.expect(t, false, "corrupt history file must survive")
	}

	// Unreadable (mode 0000) but directory-writable: the atomic
	// rename would succeed, so the writer must refuse up front and
	// leave every earlier entry and event_id intact.
	valid := "{\"packages\":{\"tree\":[{\"version\":\"9.1.0\",\"revision\":0,\"action\":\"install\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"event_id\":\"evt-1\"}]}}\n"
	_ = os.write_entire_file_from_string(history.HISTORY_FILE, valid)
	if posix.getuid() != 0 {
		_ = os.chmod(history.HISTORY_FILE, os.perm(0o000))
		testing.expect(t, !history_writer_submit(&writer, History_Op{kind = .Install, name = "jq", version = "1.7.1"}),
			"unreadable history submit must fail")
		_ = os.chmod(history.HISTORY_FILE, os.perm(0o644))
		if data, rerr := os.read_entire_file(history.HISTORY_FILE, context.allocator); rerr == nil {
			defer delete(data, context.allocator)
			testing.expect_value(t, string(data), valid)
		} else {
			testing.expect(t, false, "unreadable history file must survive")
		}
	}
	// Once readable again the same submit lands and preserves the
	// earlier entry.
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Install, name = "jq", version = "1.7.1"}),
		"readable history submit succeeds")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect(t, len(entries2["tree"]) == 1 && len(entries2["jq"]) == 1,
		"earlier entry preserved alongside the new one")
}

@(test)
test_dag_submit_history_failure_fails_batch :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	// Corrupt history: the single/legacy DAG paths must fold the
	// submission failure into the batch result (error_flag), like
	// the supervised backend, without marking the installed node
	// skipped (dependents may still use the completed install).
	root, old_hist := setup_temp_history("dag-submit-failure")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	_ = os.make_directory_all(os.dir(history.HISTORY_FILE), os.perm(0o755))
	corrupt := "{\"packages\":{\"tree\":[{\"version\":\"9.1.0\""
	_ = os.write_entire_file_from_string(history.HISTORY_FILE, corrupt)
	writer: History_Writer
	nodes := [1]Formula_DAG_Node{}
	ctx := DAG_State{history_writer = &writer, nodes = nodes[:]}
	dag_submit_history(&ctx, History_Op{kind = .Install, name = "jq", version = "1.7.1"})
	testing.expect(t, ctx.error_flag, "history submission failure fails the batch")
	testing.expect_value(t, nodes[0].skipped, i32(0))
	// The corrupt file is preserved, not clobbered.
	if data, rerr := os.read_entire_file(history.HISTORY_FILE, context.allocator); rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), corrupt)
	} else {
		testing.expect(t, false, "corrupt history file must survive")
	}
	// A successful submission leaves the batch result alone.
	_ = os.remove(history.HISTORY_FILE)
	ctx.error_flag = false
	dag_submit_history(&ctx, History_Op{kind = .Install, name = "jq", version = "1.7.1"})
	testing.expect(t, !ctx.error_flag, "successful submission does not fail the batch")
}

@(test)
test_history_lock_wait_bounded_and_cancellation_aware :: proc(t: ^testing.T) {
	// Pure bound arithmetic: the full timeout applies normally; a
	// captured cancellation shrinks the remaining wait to the grace.
	start := time.tick_now()
	testing.expect(t, !history_lock_wait_expired(start, time.tick_add(start, 29 * time.Second), false),
		"within the lock timeout")
	testing.expect(t, history_lock_wait_expired(start, time.tick_add(start, 31 * time.Second), false),
		"past the lock timeout")
	testing.expect(t, !history_lock_wait_expired(start, time.tick_add(start, 500 * time.Millisecond), true),
		"within the cancellation grace")
	testing.expect(t, history_lock_wait_expired(start, time.tick_add(start, 2 * time.Second), true),
		"cancellation grace expires long before the full timeout")
}

@(test)
test_history_lock_acquisition_times_out_under_stalled_holder :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("lock-timeout")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	_ = os.make_directory_all(os.dir(history.HISTORY_FILE), os.perm(0o755))
	// Create the lock file so the holder child can open it.
	fd, lock_ok := acquire_history_file_lock()
	testing.expect(t, lock_ok, "history lock initially free")
	if !lock_ok do return
	posix.close(fd)
	lock_path_cstr := strings.clone_to_cstring(fmt.tprintf("%s.lock", history.HISTORY_FILE), context.temp_allocator)

	fds: [2]posix.FD
	if posix.pipe(&fds) != .OK {
		testing.expect(t, false, "pipe failed")
		return
	}
	pid := posix.fork()
	if pid < 0 {
		testing.expect(t, false, "fork failed")
		posix.close(fds[0])
		posix.close(fds[1])
		return
	}
	if pid == 0 {
		// Async-signal-safe calls only post-fork (threaded runner):
		// hold the lock and stall, like a SIGSTOPped writer.
		posix.close(fds[0])
		child_fd := posix.open(lock_path_cstr, {.RDWR}, {})
		if child_fd == -1 {
			posix._exit(2)
		}
		fl := posix.flock{l_type = posix.Lock_Type.WRLCK}
		if posix.fcntl(child_fd, posix.FCNTL_Cmd.SETLK, &fl) != 0 {
			posix._exit(3)
		}
		ready := [1]u8{'r'}
		_ = posix.write(fds[1], &ready[0], 1)
		for {
			posix.pause()
		}
	}
	posix.close(fds[1])
	ready: [1]u8
	n := posix.read(fds[0], &ready[0], 1)
	posix.close(fds[0])
	testing.expect(t, n == 1, "lock holder child ready")

	start := time.tick_now()
	_, acquired := acquire_history_file_lock(200 * time.Millisecond)
	elapsed := time.tick_since(start)
	testing.expect(t, !acquired, "contended history lock must time out, not hang")
	testing.expectf(t, elapsed < 5 * time.Second, "lock wait bounded (took %v)", elapsed)

	posix.kill(pid, .SIGKILL)
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid lock holder")

	fd2, lock_ok2 := acquire_history_file_lock()
	testing.expect(t, lock_ok2, "history lock acquirable after holder dies")
	if lock_ok2 {
		posix.close(fd2)
	}
}

// A duplicate event_id must not acknowledge success without
// retrying the save: the visible event may come from a rename
// whose directory synchronization failed (that save reported
// false and recovery retained the event). With the directory
// read-only the retry save cannot land, so the duplicate
// submit must report failure and recovery keeps its evidence.
@(test)
test_history_writer_duplicate_resaves :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("duplicate-resave")
	dir := os.dir(history.HISTORY_FILE)
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.chmod(dir, os.perm(0o755))
		os.remove_all(root)
	}
	if posix.getuid() == 0 {
		return // root ignores directory write permission
	}
	testing.expect(t, os.make_directory_all(dir, os.perm(0o755)) == nil, "history dir created")
	valid := "{\"packages\":{\"tree\":[{\"version\":\"9.1.0\",\"revision\":0,\"action\":\"install\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"event_id\":\"evt-1\"}]}}\n"
	testing.expect(t, os.write_entire_file_from_string(history.HISTORY_FILE, valid) == nil, "valid history written")
	lock_path := fmt.tprintf("%s.lock", history.HISTORY_FILE)
	testing.expect(t, os.write_entire_file_from_string(lock_path, "") == nil, "lock file pre-created")
	writer: History_Writer
	op := History_Op{kind = .Install, name = "tree", version = "9.1.0", event_id = "evt-1"}
	testing.expect(t, history_writer_submit(&writer, op), "duplicate submit succeeds when the resave lands")
	testing.expect(t, os.chmod(dir, os.perm(0o555)) == nil, "history dir made read-only")
	testing.expect(t, !history_writer_submit(&writer, op),
		"duplicate submit must retry the save and report its failure, not acknowledge an unsynchronized event")
}

@(test)
test_history_cancel_deadline_shared_and_skips_wait :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("shared-cancel-deadline")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}

	deadline: History_Cancel_Deadline
	t0 := time.tick_now()
	testing.expect(t, !history_lock_cancel_expired(t0, false, &deadline), "not armed before cancellation")
	testing.expect(t, !deadline.armed, "deadline stays unarmed while uncancelled")
	testing.expect(t, !history_lock_cancel_expired(t0, true, &deadline), "arms on first cancellation check")
	testing.expect(t, deadline.armed, "deadline is armed")
	t1 := time.tick_add(t0, 600 * time.Millisecond)
	testing.expect(t, !history_lock_cancel_expired(t1, true, &deadline), "within shared grace")
	t2 := time.tick_add(t0, 1100 * time.Millisecond)
	testing.expect(t, history_lock_cancel_expired(t2, true, &deadline), "shared grace expires from initial arm time")
	testing.expect(t, history_lock_cancel_expired(time.tick_add(t2, 100 * time.Millisecond), true, &deadline),
		"subsequent call does not reset grace period")

	// Pre-expired shared deadline with cancellation active must refuse
	// before creating or opening the lock file. Set a known capturable
	// SIGINT disposition first in case the test runner inherited SIG_IGN,
	// preserving and restoring the original disposition on cleanup.
	prev_int: posix.sigaction_t
	has_prev_int := posix.sigaction(.SIGINT, nil, &prev_int) == .OK
	_ = posix.signal(.SIGINT, auto_cast posix.SIG_DFL)
	guard := platform.install_cancellation_handler()
	defer {
		_, _ = platform.restore_cancellation_handler(guard)
		reset_guard := platform.install_cancellation_handler()
		_, _ = platform.restore_cancellation_handler(reset_guard)
		if has_prev_int {
			_ = posix.sigaction(.SIGINT, &prev_int, nil)
		}
	}
	posix.raise(.SIGINT)
	_, cancelled := platform.cancellation_requested()
	testing.expect(t, cancelled, "cancellation captured")

	expired := History_Cancel_Deadline{
		armed = true,
		deadline = time.tick_add(time.tick_now(), -10 * time.Millisecond),
	}
	writer: History_Writer
	testing.expect(t, !history_writer_submit(&writer, History_Op{kind = .Install, name = "pkg", version = "1.0"}, &expired),
		"expired shared deadline rejects submit")
	lock_path := fmt.tprintf("%s.lock", history.HISTORY_FILE)
	testing.expect(t, !os.exists(lock_path), "expired shared deadline must not begin a lock wait or create lock file")
}
