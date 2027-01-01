package history

// Unit tests for the history package.
// Run with: odin test src/history

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"

// ---------------------------------------------------------------------------
// action_string
// ---------------------------------------------------------------------------

@(test)
test_action_string_install :: proc(t: ^testing.T) {
    testing.expect_value(t, action_string(.Install), "install")
}

@(test)
test_action_string_upgrade :: proc(t: ^testing.T) {
    testing.expect_value(t, action_string(.Upgrade), "upgrade")
}

@(test)
test_action_string_downgrade :: proc(t: ^testing.T) {
    testing.expect_value(t, action_string(.Downgrade), "downgrade")
}

@(test)
test_action_string_reinstall :: proc(t: ^testing.T) {
    testing.expect_value(t, action_string(.Reinstall), "reinstall")
}

@(test)
test_action_string_uninstall :: proc(t: ^testing.T) {
    testing.expect_value(t, action_string(.Uninstall), "uninstall")
}

// ---------------------------------------------------------------------------
// has_from_version / has_from_revision
// ---------------------------------------------------------------------------

@(test)
test_has_from_version_true :: proc(t: ^testing.T) {
    e := Entry{from_version = "1.2.3"}
    testing.expect(t, has_from_version(e), "has from_version 1.2.3")
}

@(test)
test_has_from_version_false :: proc(t: ^testing.T) {
    e := Entry{from_version = ""}
    testing.expect(t, !has_from_version(e), "no from_version")
}

@(test)
test_has_from_revision_true :: proc(t: ^testing.T) {
    e := Entry{from_revision = 42}
    testing.expect(t, has_from_revision(e), "has from_revision 42")
}

@(test)
test_has_from_revision_false :: proc(t: ^testing.T) {
    e := Entry{from_revision = NO_FROM_REVISION}
    testing.expect(t, !has_from_revision(e), "NO_FROM_REVISION")
}

// ---------------------------------------------------------------------------
// iso8601_now — basic format check
// ---------------------------------------------------------------------------

@(test)
test_iso8601_now_format :: proc(t: ^testing.T) {
    result := iso8601_now()
    // Expected format: 2026-07-03T12:34:56Z
    testing.expectf(t, len(result) == 20, "expected length 20, got %d: %q", len(result), result)
    testing.expectf(t, result[10] == 'T', "expected T at position 10, got %c", result[10])
    testing.expectf(t, result[19] == 'Z', "expected Z at end, got %c", result[19])
    for i := 0; i < 10; i += 1 {
        if i == 4 || i == 7 {
            testing.expectf(t, result[i] == '-', "expected - at position %d, got %c", i, result[i])
        }
    }
}

// ---------------------------------------------------------------------------
// json_escape
// ---------------------------------------------------------------------------

@(test)
test_json_escape_noop :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, "hello")
    result := strings.to_string(b)
    testing.expect_value(t, result, "hello")
}

@(test)
test_json_escape_quotes :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, `say "hello"`)
    result := strings.to_string(b)
    testing.expect_value(t, result, `say \"hello\"`)
}

@(test)
test_json_escape_backslash :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, `a\b`)
    result := strings.to_string(b)
    testing.expect_value(t, result, `a\\b`)
}

@(test)
test_json_escape_newline :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, "line1\nline2")
    result := strings.to_string(b)
    testing.expect_value(t, result, "line1\\nline2")
}

@(test)
test_json_escape_tab :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, "col1\tcol2")
    result := strings.to_string(b)
    testing.expect_value(t, result, "col1\\tcol2")
}

@(test)
test_json_escape_mixed :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, "tab\there\r\nquote\"and\\back")
    result := strings.to_string(b)
    testing.expect_value(t, result, "tab\\there\\r\\nquote\\\"and\\\\back")
}

@(test)
test_json_escape_control_characters :: proc(t: ^testing.T) {
    b: strings.Builder
    strings.builder_init(&b)
    defer strings.builder_destroy(&b)

    json_escape(&b, "a\x01b\x08c\x0cd\x1fe")
    result := strings.to_string(b)
    testing.expect_value(t, result, "a\\u0001b\\bc\\fd\\u001fe")
}

// ---------------------------------------------------------------------------
// save — atomic replace via unique sibling temp file
// ---------------------------------------------------------------------------

// save tests rebind the process-global HISTORY_FILE (and read
// save_tmp_counter to predict temp names); `odin test src/history`
// runs tests in parallel, so every such test holds this mutex for
// its full body.
@(private)
history_file_test_mutex: sync.Mutex

@(test)
test_save_replaces_atomically_and_cleans_temp :: proc(t: ^testing.T) {
    sync.mutex_lock(&history_file_test_mutex)
    defer sync.mutex_unlock(&history_file_test_mutex)
    dir := fmt.tprintf("/tmp/ubrew-history-save-test-%d", os.get_pid())
    _ = os.remove_all(dir)
    _ = os.make_directory_all(dir, os.perm(0o755))
    defer _ = os.remove_all(dir)
    old_file := HISTORY_FILE
    defer HISTORY_FILE = old_file
    HISTORY_FILE = fmt.tprintf("%s/history.json", dir)

    names := make([dynamic]string)
    entries := make(map[string][dynamic]Entry)
    defer destroy(&names, &entries)
    record_install(&names, &entries, "foo", "1.0", event_id = "evt-1")
    testing.expect(t, save(names, entries), "first save succeeds")
    // A newly created history is never group/world-writable:
    // the create mode is 0644 (before umask), not
    // Permissions_Default_File's 0666.
    if fi, serr := os.stat(HISTORY_FILE, context.temp_allocator); serr == nil {
        testing.expect(t, transmute(u32)fi.mode & 0o022 == 0, "new history file is not group/world-writable")
        os.file_info_delete(fi, context.temp_allocator)
    } else {
        testing.expect(t, false, "stat new history")
    }
    loaded_names, loaded := load()
    defer destroy(&loaded_names, &loaded)
    testing.expect_value(t, len(loaded["foo"]), 1)
    if len(loaded["foo"]) == 1 {
        testing.expect_value(t, loaded["foo"][0].event_id, "evt-1")
    }
    // No temp sibling is left behind after a successful rename.
    infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
    testing.expect(t, rerr == nil, "read history dir")
    if rerr == nil {
        defer os.file_info_slice_delete(infos, context.allocator)
        testing.expect_value(t, len(infos), 1)
    }

    // A hand-restricted mode survives the atomic replace: the
    // renamed temp file must not widen 0600 to the default.
    _ = os.chmod(HISTORY_FILE, os.perm(0o600))
    testing.expect(t, save(names, entries), "save over restricted history succeeds")
    if fi, serr := os.stat(HISTORY_FILE, context.temp_allocator); serr == nil {
        testing.expect_value(t, fi.mode, os.perm(0o600))
        os.file_info_delete(fi, context.temp_allocator)
    } else {
        testing.expect(t, false, "stat restricted history")
    }

    // A save whose rename cannot land (HISTORY_FILE is now a
    // directory) fails, cleans its temp file, and leaves the
    // existing path untouched instead of truncating it.
    _ = os.remove(HISTORY_FILE)
    _ = os.make_directory_all(HISTORY_FILE, os.perm(0o755))
    testing.expect(t, !save(names, entries), "save over a directory fails")
    testing.expect(t, os.is_dir(HISTORY_FILE), "existing path untouched on failed save")
    infos2, rerr2 := os.read_directory_by_path(dir, -1, context.allocator)
    testing.expect(t, rerr2 == nil, "read history dir after failure")
    if rerr2 == nil {
        defer os.file_info_slice_delete(infos2, context.allocator)
        testing.expect_value(t, len(infos2), 1)
    }
}

@(test)
test_save_retries_past_stale_broader_mode_temp :: proc(t: ^testing.T) {
    sync.mutex_lock(&history_file_test_mutex)
    defer sync.mutex_unlock(&history_file_test_mutex)
    dir := fmt.tprintf("/tmp/ubrew-history-stale-temp-test-%d", os.get_pid())
    _ = os.remove_all(dir)
    _ = os.make_directory_all(dir, os.perm(0o755))
    defer _ = os.remove_all(dir)
    old_file := HISTORY_FILE
    defer HISTORY_FILE = old_file
    HISTORY_FILE = fmt.tprintf("%s/history.json", dir)

    names := make([dynamic]string)
    entries := make(map[string][dynamic]Entry)
    defer destroy(&names, &entries)
    record_install(&names, &entries, "foo", "1.0", event_id = "evt-1")

    // Restricted existing history, plus a stale broader-mode temp
    // sibling occupying the exact name the next save would pick
    // (PID + next sequence, as after a restart reusing both).
    testing.expect(t, os.write_entire_file_from_string(HISTORY_FILE, "{}\n") == nil, "seed history")
    _ = os.chmod(HISTORY_FILE, os.perm(0o600))
    stale := fmt.tprintf("%s.tmp-%d-%d", HISTORY_FILE, os.get_pid(), save_tmp_counter /* atomic_add returns the pre-increment value: this is the first candidate save attempts */)
    testing.expect(t, os.write_entire_file_from_string(stale, "stale") == nil, "seed stale temp")
    _ = os.chmod(stale, os.perm(0o666))

    testing.expect(t, save(names, entries), "save retries past the stale temp name")

    // The stale sibling is untouched: exclusive creation must not
    // truncate it or write history under its broader mode.
    stale_data, serr := os.read_entire_file(stale, context.allocator)
    testing.expect(t, serr == nil, "stale temp still readable")
    if serr == nil {
        defer delete(stale_data, context.allocator)
        testing.expect_value(t, string(stale_data), "stale")
    }
    if fi, ferr := os.stat(stale, context.temp_allocator); ferr == nil {
        testing.expect_value(t, fi.mode, os.perm(0o666))
        os.file_info_delete(fi, context.temp_allocator)
    } else {
        testing.expect(t, false, "stat stale temp")
    }
    // Published history carries the new content at the restricted
    // mode, and no second temp sibling is left behind.
    loaded_names, loaded := load()
    defer destroy(&loaded_names, &loaded)
    testing.expect_value(t, len(loaded["foo"]), 1)
    if fi, ferr := os.stat(HISTORY_FILE, context.temp_allocator); ferr == nil {
        testing.expect_value(t, fi.mode, os.perm(0o600))
        os.file_info_delete(fi, context.temp_allocator)
    } else {
        testing.expect(t, false, "stat published history")
    }
    infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
    testing.expect(t, rerr == nil, "read history dir")
    if rerr == nil {
        defer os.file_info_slice_delete(infos, context.allocator)
        testing.expect_value(t, len(infos), 2) // history.json + untouched stale temp
    }
}

@(test)
test_load_checked_rejects_nonintegral_float_revisions :: proc(t: ^testing.T) {
    sync.mutex_lock(&history_file_test_mutex)
    defer sync.mutex_unlock(&history_file_test_mutex)
    dir := fmt.tprintf("/tmp/ubrew-history-revision-test-%d", os.get_pid())
    _ = os.remove_all(dir)
    _ = os.make_directory_all(dir, os.perm(0o755))
    defer _ = os.remove_all(dir)
    old_file := HISTORY_FILE
    defer HISTORY_FILE = old_file
    HISTORY_FILE = fmt.tprintf("%s/history.json", dir)

    // Integral floats from other writers still load.
    testing.expect(t, os.write_entire_file_from_string(HISTORY_FILE,
        `{"packages":{"foo":[{"version":"1.0","revision":2.0,"action":"upgrade","timestamp":"2026-01-01T00:00:00Z","from_version":"0.9","from_revision":1.0}]}}`) == nil,
        "seed integral-float history")
    names, entries, ok := load_checked()
    testing.expect(t, ok, "integral float revisions load")
    testing.expect_value(t, len(entries["foo"]), 1)
    if len(entries["foo"]) == 1 {
        testing.expect_value(t, entries["foo"][0].revision, 2)
        testing.expect_value(t, entries["foo"][0].from_revision, 1)
    }
    destroy(&names, &entries)

    // Non-integral floats are malformed, never truncated.
    testing.expect(t, os.write_entire_file_from_string(HISTORY_FILE,
        `{"packages":{"foo":[{"version":"1.0","revision":2.5,"action":"install","timestamp":"2026-01-01T00:00:00Z"}]}}`) == nil,
        "seed fractional revision history")
    names2, entries2, ok2 := load_checked()
    testing.expect(t, !ok2, "fractional revision refused")
    destroy(&names2, &entries2)

    testing.expect(t, os.write_entire_file_from_string(HISTORY_FILE,
        `{"packages":{"foo":[{"version":"1.0","revision":2,"action":"upgrade","timestamp":"2026-01-01T00:00:00Z","from_version":"0.9","from_revision":1.5}]}}`) == nil,
        "seed fractional from_revision history")
    names3, entries3, ok3 := load_checked()
    testing.expect(t, !ok3, "fractional from_revision refused")
    destroy(&names3, &entries3)
}

@(test)
test_sync_history_file_full_sync_failure_propagates :: proc(t: ^testing.T) {
    ordinary_called := false
    // Helper cannot capture a local variable; use a package-local flag.
    _ = ordinary_called
    test_ordinary_sync_ok :: proc(f: ^os.File) -> os.Error {
        _ = f
        return nil
    }
    test_ordinary_sync_err :: proc(f: ^os.File) -> os.Error {
        _ = f
        return os.Platform_Error(i32(posix.Errno.EACCES))
    }
    // A real I/O error from F_FULLFSYNC must propagate even though
    // ordinary fsync would succeed.
    eio_res := sync_history_file_after_full_failure(nil, .EIO, test_ordinary_sync_ok)
    testing.expect(t, eio_res != nil, "EIO from F_FULLFSYNC must not be masked by successful fsync")
    // Unsupported-operation errors fall back to ordinary sync.
    enotty_res := sync_history_file_after_full_failure(nil, .ENOTTY, test_ordinary_sync_ok)
    testing.expect(t, enotty_res == nil, "ENOTTY falls back to ordinary sync")
    einval_res := sync_history_file_after_full_failure(nil, .EINVAL, test_ordinary_sync_err)
    testing.expect(t, einval_res == os.Platform_Error(i32(posix.Errno.EACCES)), "EINVAL returns ordinary sync result")
}
