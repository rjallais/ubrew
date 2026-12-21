package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:strings"

@(test)
test_restore_opt_snapshot_does_not_replace_existing_link :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-opt-repair-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	defer {
		_ = os.remove_all(base)
		delete(base, context.allocator)
	}
	opt_dir := fmt.tprintf("%s/opt", base)
	_ = os.make_directory_all(opt_dir, os.perm(0o755))
	link := fmt.tprintf("%s/foo", opt_dir)
	failed_keg := fmt.tprintf("%s/Cellar/foo/2.0", base)
	old_keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(failed_keg, os.perm(0o755))
	_ = os.make_directory_all(old_keg, os.perm(0o755))
	_ = os.symlink("../Cellar/foo/2.0", link)

	// A link that already exists must not be removed/replaced, even when it
	// points at the failed keg. This prevents a check/remove race from
	// clobbering another process's link update.
	restore_opt_snapshot(opt_dir, "foo", "../Cellar/foo/1.0", failed_keg)
	target, err := os.read_link(link, context.temp_allocator)
	testing.expect(t, err == nil, "existing opt symlink should remain")
	testing.expect_value(t, target, "../Cellar/foo/2.0")
}

@(test)
test_restore_opt_snapshot_preserves_external_unlink :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-opt-unlink-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	_ = os.close(tmp)
	_ = os.remove(base)
	opt_dir := fmt.tprintf("%s/opt", base)
	_ = os.make_directory_all(opt_dir, os.perm(0o755))
	defer {
		_ = os.remove_all(base)
		delete(base, context.allocator)
	}
	old_keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(old_keg, os.perm(0o755))
	restore_opt_snapshot(opt_dir, "foo", "../Cellar/foo/1.0", "", false)
	testing.expect(t, !os.exists(fmt.tprintf("%s/foo", opt_dir)), "external unlink stays absent")
}
