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

import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "history"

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
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	// history.json as a directory: readable state, unwritable file.
	_ = os.make_directory_all(history.HISTORY_FILE, os.perm(0o755))
	writer: History_Writer
	testing.expect(t, !history_writer_submit(&writer, History_Op{kind = .Install, name = "tree", version = "9.1.0"}), "save failure must be reported, not discarded")
}
