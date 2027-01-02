package installer

// Unit tests for normalize_unpacked_keg_dir — the post-unpack rename logic
// for bottle tarballs whose top-level directory is not named exactly
// <version>. The Cellar is shared with Homebrew and holds multiple version
// kegs, so the rename must only ever touch the directory the current
// unpack created.
// Run with: odin test src/installer

import "base:runtime"
import "core:c"
import "core:c/libc"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "../cask"
import "../platform"

// Claim sequences take a lock under UBREW_ROOT/db/locks, which
// defaults to /opt/ubrew: on a clean unprivileged machine that
// directory cannot be created and every claim test fails before
// exercising replacement (CI provisions /opt/ubrew, masking it).
// Point UBREW_ROOT at one disposable state root for the whole
// test process, set once here before the parallel test workers
// spawn — rebinding the global inside individual concurrent
// tests would race the other claim tests reading it.
@(private)
installer_test_state_root: string

@(init)
installer_test_state_root_init :: proc "contextless" () {
	context = runtime.default_context()
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	tmp_dir = strings.trim_right(tmp_dir, "/")
	root := fmt.aprintf("%s/ubrew-installer-test-root-%d", tmp_dir, os.get_pid())
	os.remove_all(root)
	if err := os.make_directory_all(fmt.tprintf("%s/db/locks", root)); err != nil {
		delete(root)
		return
	}
	installer_test_state_root = root
	UBREW_ROOT = root
}

@(fini)
installer_test_state_root_fini :: proc "contextless" () {
	context = runtime.default_context()
	if len(installer_test_state_root) > 0 {
		os.remove_all(installer_test_state_root)
		delete(installer_test_state_root)
		installer_test_state_root = ""
	}
}

@(test)
test_normalize_keg_dir_keeps_correctly_named_unpack :: proc(t: ^testing.T) {
	base := test_cellar(t, "libffi-correct-layout")
	defer os.remove_all(base)

	formula := fmt.tprintf("%s/libffi", base)
	mkdir_p(t, fmt.tprintf("%s/3.7.1", formula)) // pre-existing keg (from Homebrew)
	mkdir_p(t, fmt.tprintf("%s/3.8.0", formula)) // freshly unpacked, correct layout

	existing := make(map[string]bool)
	existing["3.7.1"] = true
	defer delete(existing)

	normalize_unpacked_keg_dir(formula, "3.8.0", existing)

	testing.expect(t, os.is_dir(fmt.tprintf("%s/3.7.1", formula)), "pre-existing keg 3.7.1 was preserved")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/3.8.0", formula)), "3.8.0 keg untouched (layout already matched)")
}

@(test)
test_normalize_keg_dir_renames_only_the_unpacked_dir :: proc(t: ^testing.T) {
	base := test_cellar(t, "foo-rename-unpacked")
	defer os.remove_all(base)

	formula := fmt.tprintf("%s/foo", base)
	mkdir_p(t, fmt.tprintf("%s/1.2.3", formula))         // pre-existing keg
	mkdir_p(t, fmt.tprintf("%s/foo-1.2.4", formula))     // pathological bottle top-level dir

	existing := make(map[string]bool)
	existing["1.2.3"] = true
	defer delete(existing)

	normalize_unpacked_keg_dir(formula, "1.2.4", existing)

	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.2.3", formula)), "pre-existing keg 1.2.3 was preserved")
	testing.expect(t, !os.is_dir(fmt.tprintf("%s/foo-1.2.4", formula)), "old unpack dir name was renamed away")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.2.4", formula)), "unpacked dir was renamed to the version")
}

@(test)
test_normalize_keg_dir_never_renames_the_preexisting_keg :: proc(t: ^testing.T) {
	base := test_cellar(t, "mesa-never-touch-old")
	defer os.remove_all(base)

	// Regression for the upgrade warning:
	//   Warning: Failed to rename unpacked directory from 3.7.1 to 3.8.0: ENOTEMPTY
	// When only a pre-existing keg is visible before the unpacked dir in
	// readdir order, the old code attempted to rename the OLD keg. With the
	// target dir absent that would have silently relabeled the wrong keg.
	formula := fmt.tprintf("%s/mesa", base)
	mkdir_p(t, fmt.tprintf("%s/26.1.4", formula)) // pre-existing keg
	mkdir_p(t, fmt.tprintf("%s/ubrew-bottle-dir", formula)) // unpacked, wrong name

	existing := make(map[string]bool)
	existing["26.1.4"] = true
	defer delete(existing)

	normalize_unpacked_keg_dir(formula, "26.2.0", existing)

	testing.expect(t, os.is_dir(fmt.tprintf("%s/26.1.4", formula)), "pre-existing keg 26.1.4 was preserved")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/26.2.0", formula)), "unpacked dir was renamed to 26.2.0")
}

@(test)
test_link_keg_files_replaces_old_directory_symlink :: proc(t: ^testing.T) {
	base := test_cellar(t, "link-dir-symlink")
	defer os.remove_all(base)

	prefix := fmt.tprintf("%s/prefix", base)
	cellar := fmt.tprintf("%s/Cellar", base)
	formula_dir := fmt.tprintf("%s/appstream/", cellar)

	// Create old version 1.1.6
	old_keg := fmt.tprintf("%s/appstream/1.1.6", cellar)
	mkdir_p(t, fmt.tprintf("%s/include/appstream", old_keg))
	write_test_file(t, fmt.tprintf("%s/include/appstream/appstream.h", old_keg), "/* 1.1.6 */")

	// Create new version 1.2.0
	new_keg := fmt.tprintf("%s/appstream/1.2.0", cellar)
	mkdir_p(t, fmt.tprintf("%s/include/appstream", new_keg))
	write_test_file(t, fmt.tprintf("%s/include/appstream/appstream.h", new_keg), "/* 1.2.0 */")
	write_test_file(t, fmt.tprintf("%s/include/appstream/as-version.h", new_keg), "/* version */")

	// Create prefix with old directory symlink: prefix/include/appstream -> old_keg/include/appstream
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	os.symlink(fmt.tprintf("%s/include/appstream", old_keg), fmt.tprintf("%s/include/appstream", prefix))

	linked, deleted, failed := 0, 0, 0
	link_keg_files(new_keg, prefix, formula_dir, false, false, &linked, &deleted, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, deleted, 1) // replaced directory symlink
	testing.expect_value(t, linked, 2)  // 2 header files linked

	// Verify prefix/include/appstream is now a real directory, not a symlink
	_, is_sym := os.read_link(fmt.tprintf("%s/include/appstream", prefix), context.temp_allocator)
	testing.expect(t, is_sym != nil, "prefix/include/appstream must now be a real directory")

	// Verify header files are symlinks to new_keg
	h_target, h_err := os.read_link(fmt.tprintf("%s/include/appstream/appstream.h", prefix), context.temp_allocator)
	testing.expect(t, h_err == nil, "appstream.h symlink must exist")
	testing.expect_value(t, h_target, fmt.tprintf("%s/include/appstream/appstream.h", new_keg))
}

@(test)
test_link_keg_files_handles_dangling_directory_symlink :: proc(t: ^testing.T) {
	base := test_cellar(t, "link-dangling-dir-symlink")
	defer os.remove_all(base)

	prefix := fmt.tprintf("%s/prefix", base)
	cellar := fmt.tprintf("%s/Cellar", base)
	formula_dir := fmt.tprintf("%s/orc/", cellar)

	// Create new version 0.4.43
	new_keg := fmt.tprintf("%s/orc/0.4.43", cellar)
	mkdir_p(t, fmt.tprintf("%s/include/orc-0.4/orc", new_keg))
	write_test_file(t, fmt.tprintf("%s/include/orc-0.4/orc/orc.h", new_keg), "/* orc.h */")

	// Create prefix with dangling directory symlink pointing to deleted 0.4.42
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	os.symlink(fmt.tprintf("%s/orc/0.4.42/include/orc-0.4", cellar), fmt.tprintf("%s/include/orc-0.4", prefix))

	linked, deleted, failed := 0, 0, 0
	link_keg_files(new_keg, prefix, formula_dir, false, false, &linked, &deleted, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, deleted, 1)
	testing.expect_value(t, linked, 1)

	// Verify header file exists and resolves
	h_target, h_err := os.read_link(fmt.tprintf("%s/include/orc-0.4/orc/orc.h", prefix), context.temp_allocator)
	testing.expect(t, h_err == nil, "orc.h symlink must exist")
	testing.expect_value(t, h_target, fmt.tprintf("%s/include/orc-0.4/orc/orc.h", new_keg))
}

@(test)
test_claim_replaceable_link_rechecks_claimed_entry :: proc(t: ^testing.T) {
	// Repair replacement must claim the destination and re-judge
	// the entry actually claimed: a competitor's replacement
	// (another formula, or another version of this formula) is
	// preserved, only a link still pointing into the failed keg
	// is cleared, and a non-symlink entry is never deleted.
	base := test_cellar(t, "claim-repair-link")
	defer os.remove_all(base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	failed_dir := fmt.tprintf("%s/Cellar/app/2.0/", base)
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/2.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/prefix/bin", base))
	write_test_file(t, fmt.tprintf("%s/Cellar/app/1.0/bin/tool", base), "old")
	write_test_file(t, fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base), "failed")
	write_test_file(t, fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base), "bar")
	dst := fmt.tprintf("%s/prefix/bin/tool", base)
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)

	// Still the failed keg's link: cleared for the snapshot link.
	os.symlink(fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base), dst)
	result, _ := claim_replaceable_link(dst, formula_dir, "", failed_dir, "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Cleared)
	testing.expect(t, !os.exists(dst), "failed keg link cleared")

	// Competitor replaced it with another formula's link between
	// the ownership read and the claim: preserved untouched.
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	os.symlink(bar_tool, dst)
	result, _ = claim_replaceable_link(dst, formula_dir, "", failed_dir, "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr := os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "competitor link preserved")
	_ = os.remove(dst)

	// Another version of the same formula is an external
	// selection in repair mode, not the failed keg: preserved.
	old_tool := fmt.tprintf("%s/Cellar/app/1.0/bin/tool", base)
	os.symlink(old_tool, dst)
	result, _ = claim_replaceable_link(dst, formula_dir, "", failed_dir, "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr = os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == old_tool, "other-version link preserved in repair")
	_ = os.remove(dst)

	// A regular file that replaced the link is preserved.
	write_test_file(t, dst, "mine")
	result, _ = claim_replaceable_link(dst, formula_dir, "", failed_dir, "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	testing.expect(t, os.exists(dst), "regular file preserved")
	_ = os.remove(dst)

	// Confirmed absence is already cleared.
	result, _ = claim_replaceable_link(dst, formula_dir, "", failed_dir, "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Cleared)
}

@(test)
test_link_keg_files_repair_claims_destinations :: proc(t: ^testing.T) {
	// Repair (snapshot 1.0, failed 2.0): file and directory links
	// still pointing into the failed keg are replaced from the
	// snapshot; a destination a competitor already repointed at
	// another formula is preserved without failing the repair.
	base := test_cellar(t, "link-repair-claim")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	failed_dir := fmt.tprintf("%s/Cellar/app/2.0/", base)
	snap_keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", snap_keg))
	mkdir_p(t, fmt.tprintf("%s/include/app", snap_keg))
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/2.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/2.0/include/app", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	write_test_file(t, fmt.tprintf("%s/bin/tool", snap_keg), "old tool")
	write_test_file(t, fmt.tprintf("%s/include/app/app.h", snap_keg), "old header")
	write_test_file(t, fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base), "bar other")
	mkdir_p(t, fmt.tprintf("%s/bin", prefix))
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	os.symlink(fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base), fmt.tprintf("%s/bin/tool", prefix))
	os.symlink(fmt.tprintf("%s/Cellar/app/2.0/include/app", base), fmt.tprintf("%s/include/app", prefix))

	linked, deleted, failed, conflicts := 0, 0, 0, 0
	link_keg_files(snap_keg, prefix, formula_dir, false, false, &linked, &deleted, &failed, failed_dir, &conflicts)
	testing.expect_value(t, failed, 0)
	testing.expect_value(t, deleted, 2) // failed file link + failed dir link
	testing.expect_value(t, linked, 2)
	target, terr := os.read_link(fmt.tprintf("%s/bin/tool", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == fmt.tprintf("%s/bin/tool", snap_keg), "snapshot tool link restored")
	target, terr = os.read_link(fmt.tprintf("%s/include/app/app.h", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == fmt.tprintf("%s/include/app/app.h", snap_keg), "snapshot header link restored")

	// Competitor's destination: bin/tool now points at bar.
	// Repair must preserve it and still complete.
	_ = os.remove(fmt.tprintf("%s/bin/tool", prefix))
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base)
	os.symlink(bar_tool, fmt.tprintf("%s/bin/tool", prefix))
	linked, deleted, failed, conflicts = 0, 0, 0, 0
	link_keg_files(snap_keg, prefix, formula_dir, false, false, &linked, &deleted, &failed, failed_dir, &conflicts)
	testing.expect_value(t, failed - conflicts, 0)
	target, terr = os.read_link(fmt.tprintf("%s/bin/tool", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "competitor tool link preserved by repair")
}

@(test)
test_link_selection_committable_distinguishes_conflicts :: proc(t: ^testing.T) {
	// Deliberate foreign conflicts are warnings: the selection may
	// still commit. A non-conflict failure (replacement claim,
	// uninspectable destination, failed symlink) must not: the
	// shared-prefix links may still target the old version.
	testing.expect(t, link_selection_committable(0, 0), "clean pass commits")
	testing.expect(t, link_selection_committable(2, 2), "conflict-only pass commits")
	testing.expect(t, !link_selection_committable(1, 0), "claim failure blocks selection")
	testing.expect(t, !link_selection_committable(3, 2), "mixed failure blocks selection")

	// Integration: a foreign regular file at the destination is a
	// deliberate conflict (failed == conflicts), not a claim
	// failure, so link_formula_keg's gate stays open for it.
	base := test_cellar(t, "link-selection-conflict")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	keg := fmt.tprintf("%s/Cellar/app/2.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	write_test_file(t, fmt.tprintf("%s/bin/tool", keg), "new tool")
	mkdir_p(t, fmt.tprintf("%s/bin", prefix))
	write_test_file(t, fmt.tprintf("%s/bin/tool", prefix), "foreign")
	linked, deleted, failed, conflicts := 0, 0, 0, 0
	link_keg_files(keg, prefix, formula_dir, false, false, &linked, &deleted, &failed, "", &conflicts)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 1)
	testing.expect(t, link_selection_committable(failed, conflicts), "foreign conflict does not block selection")
}

@(test)
test_count_symlink_exist_classifies_competing_entry :: proc(t: ^testing.T) {
	// A competing link created between link_one's inspection and
	// its symlink (Exist) must be classified as inspection would
	// have: a proven foreign conflict counts in both failed and
	// conflicts (committable warning) and is preserved, while
	// inspection errors and non-foreign entries stay fatal.
	base := test_cellar(t, "link-symlink-exist")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	src := fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base)
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/2.0/bin", base))
	write_test_file(t, src, "new tool")
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base)
	write_test_file(t, bar_tool, "bar other")
	mkdir_p(t, fmt.tprintf("%s/bin", prefix))
	dst := fmt.tprintf("%s/bin/tool", prefix)
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)

	// Foreign competing link: conflict in both counters, preserved.
	os.symlink(bar_tool, dst)
	failed, conflicts := 0, 0
	count_symlink_exist(src, dst, formula_dir, "", "", "", false, &failed, &conflicts, &index)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 1)
	testing.expect(t, link_selection_committable(failed, conflicts), "competing foreign link does not block selection")
	target, terr := os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "competing foreign link preserved")

	// Foreign regular file: same conflict classification.
	_ = os.remove(dst)
	write_test_file(t, dst, "foreign")
	failed, conflicts = 0, 0
	count_symlink_exist(src, dst, formula_dir, "", "", "", false, &failed, &conflicts, &index)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 1)

	// Exact link to the keg file appeared: already linked, no
	// counters, as at inspection.
	_ = os.remove(dst)
	os.symlink(src, dst)
	failed, conflicts = 0, 0
	count_symlink_exist(src, dst, formula_dir, "", "", "", false, &failed, &conflicts, &index)
	testing.expect_value(t, failed, 0)
	testing.expect_value(t, conflicts, 0)

	// Under overwrite a foreign entry would have been removed at
	// inspection, so Exist is a fatal failure, not a conflict.
	_ = os.remove(dst)
	os.symlink(bar_tool, dst)
	failed, conflicts = 0, 0
	count_symlink_exist(src, dst, formula_dir, "", "", "", true, &failed, &conflicts, &index)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 0)
	testing.expect(t, !link_selection_committable(failed, conflicts), "overwrite Exist blocks selection")

	// Entry vanished again before re-inspection: inspection
	// error, fatal, no conflict credit.
	_ = os.remove(dst)
	failed, conflicts = 0, 0
	count_symlink_exist(src, dst, formula_dir, "", "", "", false, &failed, &conflicts, &index)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 0)
}

@(test)
test_unlink_keg_files_removes_directory_symlink_and_cleans_empty_dir :: proc(t: ^testing.T) {
	base := test_cellar(t, "unlink-dir-symlink")
	defer os.remove_all(base)

	prefix := fmt.tprintf("%s/prefix", base)
	cellar := fmt.tprintf("%s/Cellar", base)
	formula_dir := fmt.tprintf("%s/appstream/", cellar)

	old_keg := fmt.tprintf("%s/appstream/1.1.6", cellar)
	mkdir_p(t, fmt.tprintf("%s/include/appstream", old_keg))
	write_test_file(t, fmt.tprintf("%s/include/appstream/appstream.h", old_keg), "/* 1.1.6 */")

	// 1. Directory symlink case
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	os.symlink(fmt.tprintf("%s/include/appstream", old_keg), fmt.tprintf("%s/include/appstream", prefix))

	unlinked, failed := 0, 0
	unlink_keg_files(old_keg, prefix, formula_dir, false, &unlinked, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 1)
	testing.expect(t, !os.exists(fmt.tprintf("%s/include/appstream", prefix)), "directory symlink should be unlinked")

	// 2. Individual file symlinks and empty directory pruning case
	mkdir_p(t, fmt.tprintf("%s/include/appstream", prefix))
	os.symlink(fmt.tprintf("%s/include/appstream/appstream.h", old_keg), fmt.tprintf("%s/include/appstream/appstream.h", prefix))

	unlinked, failed = 0, 0
	unlink_keg_files(old_keg, prefix, formula_dir, false, &unlinked, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 1)
	testing.expect(t, !os.exists(fmt.tprintf("%s/include/appstream", prefix)), "empty subdirectory should be pruned")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/include", prefix)), "top-level include directory must be kept")

	// 3. Foreign directory symlink and non-directory file preservation case
	mkdir_p(t, fmt.tprintf("%s/other_keg/include/appstream", cellar))
	write_test_file(t, fmt.tprintf("%s/other_keg/include/appstream/foreign.h", cellar), "/* foreign */")
	os.symlink(fmt.tprintf("%s/other_keg/include/appstream", cellar), fmt.tprintf("%s/include/appstream", prefix))
	write_test_file(t, fmt.tprintf("%s/include/appstream_foreign_file", prefix), "foreign")

	unlinked, failed = 0, 0
	unlink_keg_files(old_keg, prefix, formula_dir, false, &unlinked, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 0)
	testing.expect(t, os.exists(fmt.tprintf("%s/include/appstream", prefix)), "foreign directory symlink must not be deleted")
	testing.expect(t, os.exists(fmt.tprintf("%s/other_keg/include/appstream/foreign.h", cellar)), "file in foreign directory must not be deleted")
	testing.expect(t, os.exists(fmt.tprintf("%s/include/appstream_foreign_file", prefix)), "foreign file must not be deleted")

	// 4. Foreign file symlink preservation: claimed removal must
	// leave a competitor's file link in place (the race the claim
	// protects against cannot be staged deterministically, but the
	// foreign-preservation half of the contract can).
	_ = os.remove(fmt.tprintf("%s/include/appstream", prefix))
	mkdir_p(t, fmt.tprintf("%s/include/appstream", prefix))
	os.symlink(fmt.tprintf("%s/other_keg/include/appstream/foreign.h", cellar), fmt.tprintf("%s/include/appstream/appstream.h", prefix))

	unlinked, failed = 0, 0
	unlink_keg_files(old_keg, prefix, formula_dir, false, &unlinked, &failed)

	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 0)
	foreign_target, foreign_err := os.read_link(fmt.tprintf("%s/include/appstream/appstream.h", prefix), context.temp_allocator)
	testing.expect(t, foreign_err == nil, "foreign file symlink must not be deleted")
	testing.expect_value(t, foreign_target, fmt.tprintf("%s/other_keg/include/appstream/foreign.h", cellar))
}

@(test)
test_unlink_keg_files_skips_confirmed_non_directory_destination :: proc(t: ^testing.T) {
	base := test_cellar(t, "unlink-non-dir-dst")
	defer os.remove_all(base)

	prefix := fmt.tprintf("%s/prefix", base)
	cellar := fmt.tprintf("%s/Cellar", base)
	formula_dir := fmt.tprintf("%s/app/1.0/", cellar)
	old_keg := fmt.tprintf("%s/app/1.0", cellar)
	mkdir_p(t, fmt.tprintf("%s/include/app", old_keg))
	write_test_file(t, fmt.tprintf("%s/include/app/app.h", old_keg), "/* 1.0 */")

	// A foreign regular file sits where the keg has a directory:
	// nothing of this keg's can live under it, so traversal skips
	// it instead of walking in and failing every child inspection.
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	write_test_file(t, fmt.tprintf("%s/include/app", prefix), "foreign")

	unlinked, failed := 0, 0
	unlink_keg_files(old_keg, prefix, formula_dir, false, &unlinked, &failed)
	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 0)
	testing.expect(t, os.is_file(fmt.tprintf("%s/include/app", prefix)), "foreign regular file preserved")
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

test_cellar :: proc(t: ^testing.T, name: string) -> string {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	// Normalize a trailing separator (TMPDIR=/tmp/): fixture paths
	// built from an unclean root carry /tmp//, which ownership
	// helpers comparing against cleaned symlink targets reject.
	tmp_dir = strings.trim_right(tmp_dir, "/")
	base := fmt.tprintf("%s/ubrew-installer-test-%s", tmp_dir, name)
	os.remove_all(base)
	if err := os.make_directory_all(base); err != nil {
		testing.fail_now(t, "could not create test root")
	}
	if canon_c := canonical_realpath(base); canon_c != nil {
		defer libc.free(rawptr(canon_c))
		return strings.clone(string(canon_c), context.temp_allocator)
	}
	return base
}

mkdir_p :: proc(t: ^testing.T, dir: string) {
	if err := os.make_directory_all(dir); err != nil {
		testing.fail_now(t, fmt.tprintf("could not create test dir %q: %v", dir, err))
	}
}

write_test_file :: proc(t: ^testing.T, path, content: string) {
	if err := os.write_entire_file_from_string(path, content); err != nil {
		testing.fail_now(t, fmt.tprintf("could not write test file %q: %v", path, err))
	}
}

@(test)
test_preflight_materialize_and_neutralize_update :: proc(t: ^testing.T) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	test_dir := fmt.tprintf("%s/ubrew-cask-preflight-test", tmp_dir)
	_ = os.remove_all(test_dir)
	_ = os.make_directory_all(test_dir, os.perm(0o755))
	defer os.remove_all(test_dir)

	// 1. Test preflight file creation
	pf1 := cask.Preflight_File{
		path    = "subdir/app.desktop",
		content = "[Desktop Entry]\nName=TestApp\nMimeType=x-scheme-handler/test;\n",
	}
	ok1 := materialize_preflight_file(test_dir, pf1)
	testing.expect(t, ok1, "materialize preflight file")
	target_file := fmt.tprintf("%s/%s", test_dir, pf1.path)
	testing.expect(t, os.is_file(target_file), "preflight file must exist on disk")

	// 2. Test app-update.yml removal
	update_yml := fmt.tprintf("%s/app-update.yml", test_dir)
	_ = os.write_entire_file_from_string(update_yml, "owner: test\nrepo: app\n")
	testing.expect(t, os.is_file(update_yml), "app-update.yml created")

	found_update, ok := find_file_by_basename(test_dir, "app-update.yml")
	testing.expect(t, ok, "find_file_by_basename should find app-update.yml")
	if ok {
		_ = os.remove(found_update)
	}
	testing.expect(t, !os.is_file(update_yml), "app-update.yml neutralized")
}

@(test)
test_preflight_no_overwrite_preserves_existing_file :: proc(t: ^testing.T) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	test_dir := fmt.tprintf("%s/ubrew-cask-no-overwrite-test", tmp_dir)
	_ = os.remove_all(test_dir)
	_ = os.make_directory_all(test_dir, os.perm(0o755))
	defer os.remove_all(test_dir)

	target_file := fmt.tprintf("%s/config.txt", test_dir)
	_ = os.write_entire_file_from_string(target_file, "original content")

	// Preflight file with no_overwrite: true through production helper
	pf_skip := cask.Preflight_File{
		path         = "config.txt",
		content      = "new content",
		no_overwrite = true,
	}
	ok_skip := materialize_preflight_file(test_dir, pf_skip)
	testing.expect(t, ok_skip, "materialize_preflight_file with no_overwrite should succeed (skip)")

	data1, err1 := os.read_entire_file(target_file, context.temp_allocator)
	testing.expect(t, err1 == nil, "read target file after skip")
	testing.expect_value(t, string(data1), "original content")
	delete(data1, context.temp_allocator)

	// Preflight file with no_overwrite: false (overwrite default) through production helper
	pf_overwrite := cask.Preflight_File{
		path         = "config.txt",
		content      = "new content",
		no_overwrite = false,
	}
	ok_overwrite := materialize_preflight_file(test_dir, pf_overwrite)
	testing.expect(t, ok_overwrite, "materialize_preflight_file with default overwrite should succeed")

	data2, err2 := os.read_entire_file(target_file, context.temp_allocator)
	testing.expect(t, err2 == nil, "read target file after overwrite")
	testing.expect_value(t, string(data2), "new content")
	delete(data2, context.temp_allocator)
}

@(test)
test_clear_desktop_mime_defaults_custom_xdg :: proc(t: ^testing.T) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	test_dir := fmt.tprintf("%s/ubrew-custom-xdg-test", tmp_dir)
	_ = os.remove_all(test_dir)
	_ = os.make_directory_all(test_dir, os.perm(0o755))
	defer os.remove_all(test_dir)

	custom_config := fmt.tprintf("%s/config", test_dir)
	custom_data := fmt.tprintf("%s/share", test_dir)
	custom_apps := fmt.tprintf("%s/applications", custom_data)
	_ = os.make_directory_all(custom_config, os.perm(0o755))
	_ = os.make_directory_all(custom_apps, os.perm(0o755))

	// Inject the MIME directories instead of rebinding
	// XDG_CONFIG_HOME/XDG_DATA_HOME process-wide, which races
	// parallel test workers and could rewrite the developer's
	// real associations.
	mime_dirs := []string{custom_config, custom_apps, custom_data}

	// 1. $XDG_CONFIG_HOME/mimeapps.list
	cfg_mime := fmt.tprintf("%s/mimeapps.list", custom_config)
	_ = os.write_entire_file_from_string(
		cfg_mime,
		"[Default Applications]\nx-scheme-handler/app=app-handler.desktop\ntext/plain=app.desktop;other.desktop;\nimage/png=other.desktop;\n",
	)

	// 2. Desktop-specific $XDG_CONFIG_HOME/gnome-mimeapps.list
	cfg_gnome := fmt.tprintf("%s/gnome-mimeapps.list", custom_config)
	_ = os.write_entire_file_from_string(
		cfg_gnome,
		"[Default Applications]\nx-scheme-handler/app=app-handler.desktop;\n[Added Associations]\nx-scheme-handler/app=app-handler.desktop;other-app.desktop;\n",
	)

	// 3. $XDG_DATA_HOME/applications/mimeapps.list
	data_mime := fmt.tprintf("%s/applications/mimeapps.list", custom_data)
	_ = os.write_entire_file_from_string(
		data_mime,
		"[Default Applications]\nx-scheme-handler/app=app-handler.desktop\n",
	)

	// 4. Desktop-specific $XDG_DATA_HOME/applications/kde-mimeapps.list
	data_kde := fmt.tprintf("%s/applications/kde-mimeapps.list", custom_data)
	_ = os.write_entire_file_from_string(
		data_kde,
		"[Added Associations]\ntext/markdown=app.desktop;\n",
	)

	// Remove app-handler.desktop
	clear_desktop_mime_defaults("app-handler.desktop", mime_dirs)

	d1, err1 := os.read_entire_file(cfg_mime, context.temp_allocator)
	testing.expect(t, err1 == nil, "read cfg_mime")
	s1 := string(d1)
	testing.expect(t, !strings.contains(s1, "app-handler.desktop"), "app-handler removed from cfg_mime")
	testing.expect(t, strings.contains(s1, "text/plain=app.desktop;other.desktop;"), "text/plain preserved in cfg_mime")
	testing.expect(t, strings.contains(s1, "image/png=other.desktop;"), "image/png preserved in cfg_mime")
	delete(d1, context.temp_allocator)

	d2, err2 := os.read_entire_file(cfg_gnome, context.temp_allocator)
	testing.expect(t, err2 == nil, "read cfg_gnome")
	s2 := string(d2)
	testing.expect(t, !strings.contains(s2, "app-handler.desktop"), "app-handler removed from cfg_gnome")
	testing.expect(t, strings.contains(s2, "x-scheme-handler/app=other-app.desktop;"), "other-app preserved in cfg_gnome")
	delete(d2, context.temp_allocator)

	d3, err3 := os.read_entire_file(data_mime, context.temp_allocator)
	testing.expect(t, err3 == nil, "read data_mime")
	s3 := string(d3)
	testing.expect(t, !strings.contains(s3, "app-handler.desktop"), "app-handler removed from data_mime")
	delete(d3, context.temp_allocator)

	// Remove app.desktop and ensure other-app.desktop substring is NOT removed
	clear_desktop_mime_defaults("app.desktop", mime_dirs)

	d1b, err1b := os.read_entire_file(cfg_mime, context.temp_allocator)
	testing.expect(t, err1b == nil, "read cfg_mime after second clear")
	s1b := string(d1b)
	testing.expect(t, strings.contains(s1b, "text/plain=other.desktop;"), "app.desktop removed from text/plain list")
	delete(d1b, context.temp_allocator)

	d2b, err2b := os.read_entire_file(cfg_gnome, context.temp_allocator)
	testing.expect(t, err2b == nil, "read cfg_gnome after second clear")
	s2b := string(d2b)
	testing.expect(t, strings.contains(s2b, "other-app.desktop;"), "other-app.desktop not stripped by app.desktop removal")
	delete(d2b, context.temp_allocator)

	d4, err4 := os.read_entire_file(data_kde, context.temp_allocator)
	testing.expect(t, err4 == nil, "read data_kde")
	s4 := string(d4)
	testing.expect(t, !strings.contains(s4, "app.desktop"), "app.desktop removed from data_kde")
	delete(d4, context.temp_allocator)
}

@(test)
test_promote_staged_keg_restores_existing_keg_on_failed_rename :: proc(t: ^testing.T) {
	base := test_cellar(t, "promotion-rollback")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	stage := fmt.tprintf("%s/.ubrew_stage_1.0", fmt.tprintf("%s/Cellar/foo", base))
	mkdir_p(t, keg)
	marker := fmt.tprintf("%s/old-marker", keg)
	_ = os.write_entire_file_from_string(marker, "old")

	// Missing stage path forces the second rename to fail after the old keg
	// has been parked. The old directory and contents must be restored.
	ok := promote_staged_keg(fmt.tprintf("%s/missing", stage), keg, stage)
	testing.expect(t, !ok, "promotion should fail when staged source is missing")
	testing.expect(t, os.is_dir(keg), "previous keg should be restored")
	testing.expect(t, os.is_file(marker), "previous keg contents should survive")
}

@(test)
test_promote_staged_keg_backup_basename_bounded :: proc(t: ^testing.T) {
	// A stage basename can already fill NAME_MAX (long version):
	// the backup name must stay within it too, or parking the
	// existing keg fails with ENAMETOOLONG and replacement of a
	// long-version keg never succeeds.
	long_stage := strings.repeat("s", 255, context.temp_allocator)
	other_stage := strings.concatenate({long_stage[:254], "t"}, context.temp_allocator)
	backup_name := keg_backup_basename(fmt.tprintf("/rack/%s", long_stage))
	testing.expectf(t, len(backup_name) <= 255, "backup basename within NAME_MAX (%d bytes)", len(backup_name))
	testing.expect(t, backup_name != keg_backup_basename(fmt.tprintf("/rack/%s", other_stage)),
		"long stage names differing only at the tail park distinctly")
	testing.expect_value(t, keg_backup_basename("/rack/.ubrew_stage_1.0_42_123"),
		".ubrew-backup-.ubrew_stage_1.0_42_123")

	base := test_cellar(t, "promotion-long-stage")
	defer os.remove_all(base)
	rack := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/1.0", rack)
	stage := fmt.tprintf("%s/%s", rack, long_stage)
	mkdir_p(t, keg)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/old-marker", keg), "old")
	mkdir_p(t, fmt.tprintf("%s/keg", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/keg/new-marker", stage), "new")
	testing.expect(t, promote_staged_keg(fmt.tprintf("%s/keg", stage), keg, stage),
		"promotion over existing keg succeeds with a NAME_MAX stage")
	testing.expect(t, os.is_file(fmt.tprintf("%s/new-marker", keg)), "replacement keg promoted")
	testing.expect(t, !os.exists(fmt.tprintf("%s/old-marker", keg)), "prior keg replaced")
	testing.expect(t, !os.exists(fmt.tprintf("%s/%s", rack, backup_name)), "backup removed after promotion")
}

@(test)
test_promote_staged_bottle_prefers_formula_rack_when_name_matches_version :: proc(t: ^testing.T) {
	base := test_cellar(t, "formula-version-collision")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/stage", base)
	dest := fmt.tprintf("%s/Cellar/2026/2026", base)
	mkdir_p(t, fmt.tprintf("%s/2026/2026/bin", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2026/2026/bin/tool", stage), "tool")
	testing.expect(t, promote_staged_bottle_keg(stage, "2026", "2026", dest), "formula rack should be selected")
	testing.expect(t, os.is_file(fmt.tprintf("%s/bin/tool", dest)), "promoted formula/version keg contains binary")
}

@(test)
test_promote_staged_bottle_direct_layout_when_name_matches_version :: proc(t: ^testing.T) {
	base := test_cellar(t, "formula-version-direct")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/stage", base)
	dest := fmt.tprintf("%s/Cellar/2026/2026", base)
	// Archive rooted at "<version>/...": stage/2026 is the keg root, not a rack.
	mkdir_p(t, fmt.tprintf("%s/2026/bin", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2026/bin/tool", stage), "tool")
	testing.expect(t, promote_staged_bottle_keg(stage, "2026", "2026", dest), "direct stage/<version> layout should be promoted")
	testing.expect(t, os.is_file(fmt.tprintf("%s/bin/tool", dest)), "promoted keg keeps bin/tool layout")
}

@(test)
test_promote_staged_bottle_normalizes_wrong_named_version_dir :: proc(t: ^testing.T) {
	base := test_cellar(t, "wrong-named-version")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/stage", base)
	dest := fmt.tprintf("%s/Cellar/foo/1.2.3", base)
	mkdir_p(t, fmt.tprintf("%s/foo/1.2.3_1/bin", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/foo/1.2.3_1/bin/tool", stage), "tool")
	testing.expect(t, promote_staged_bottle_keg(stage, "foo", "1.2.3", dest), "single keg-like inner directory should be normalized")
	testing.expect(t, os.is_file(fmt.tprintf("%s/bin/tool", dest)), "normalized keg exposes its binary")
}

@(test)
test_promote_staged_bottle_rejects_nested_rack_as_keg :: proc(t: ^testing.T) {
	base := test_cellar(t, "wrapper-rack-layout")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/stage", base)
	dest := fmt.tprintf("%s/Cellar/foo/1.2.3", base)
	mkdir_p(t, fmt.tprintf("%s/wrapper/foo/1.2.3/bin", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/wrapper/foo/1.2.3/bin/tool", stage), "tool")
	testing.expect(t, !promote_staged_bottle_keg(stage, "foo", "1.2.3", dest), "a rack holding only version dirs is not a keg root")
	testing.expect(t, !os.exists(dest), "no keg is promoted from a nested rack")
	testing.expect(t, os.is_file(fmt.tprintf("%s/wrapper/foo/1.2.3/bin/tool", stage)), "staged contents are left intact for the fallback extraction")
}

@(test)
test_promote_staged_bottle_fallback_stripped_keg_root :: proc(t: ^testing.T) {
	// Fallback extraction (--strip-components=2) turns
	// foo/1.0/bin/tool into fallback/bin/tool: the fallback
	// directory itself is the keg root, with several top-level
	// directories or only bin/.
	base := test_cellar(t, "fallback-stripped-root")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/stage", base)
	dest := fmt.tprintf("%s/Cellar/foo/1.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", stage))
	mkdir_p(t, fmt.tprintf("%s/lib", stage))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/bin/tool", stage), "tool")
	testing.expect(t, promote_staged_bottle_keg(stage, "foo", "1.0", dest, already_stripped = true), "stripped fallback root promoted")
	testing.expect(t, os.is_file(fmt.tprintf("%s/bin/tool", dest)), "promoted keg keeps bin/tool")

	stage2 := fmt.tprintf("%s/stage2", base)
	dest2 := fmt.tprintf("%s/Cellar/bar/2.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", stage2))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/bin/tool", stage2), "tool")
	testing.expect(t, promote_staged_bottle_keg(stage2, "bar", "2.0", dest2, already_stripped = true), "bin-only stripped root promoted")
	testing.expect(t, os.is_file(fmt.tprintf("%s/bin/tool", dest2)), "bin-only keg promoted")

	// Without the stripped flag the same layout is not a keg,
	// and an empty stripped stage promotes nothing.
	stage3 := fmt.tprintf("%s/stage3", base)
	mkdir_p(t, fmt.tprintf("%s/bin", stage3))
	testing.expect(t, !promote_staged_bottle_keg(stage3, "foo", "1.0", fmt.tprintf("%s/Cellar/foo/1.0", base)), "unstripped bin-only stage rejected")
	stage4 := fmt.tprintf("%s/stage4", base)
	mkdir_p(t, stage4)
	testing.expect(t, !promote_staged_bottle_keg(stage4, "foo", "1.0", fmt.tprintf("%s/Cellar/foo/1.0", base), already_stripped = true), "empty stripped stage rejected")
}

@(test)
test_holds_only_version_dirs :: proc(t: ^testing.T) {
	base := test_cellar(t, "holds-only-version-dirs")
	defer os.remove_all(base)
	rack := fmt.tprintf("%s/rack", base)
	mkdir_p(t, fmt.tprintf("%s/1.2.3", rack))
	mkdir_p(t, fmt.tprintf("%s/v2.0", rack))
	mkdir_p(t, fmt.tprintf("%s/.hidden", rack))
	testing.expect(t, holds_only_version_dirs(rack), "version-named dirs (hidden ignored) form a rack")

	mkdir_p(t, fmt.tprintf("%s/bin", rack))
	testing.expect(t, !holds_only_version_dirs(rack), "a keg-style dir means this is not a rack")

	empty := fmt.tprintf("%s/empty", base)
	mkdir_p(t, empty)
	testing.expect(t, !holds_only_version_dirs(empty), "an empty directory is not a rack")
}


@(test)
test_cleanup_bottle_stages_removes_only_attempt_stages :: proc(t: ^testing.T) {
	base := test_cellar(t, "stage-cleanup")
	defer os.remove_all(base)
	owned := []string{".ubrew_stage_1.2_42_123", ".ubrew_stage_1.2_fallback_42_124"}
	other := []string{".ubrew_stage_1.2_420_123", ".ubrew_stage_1.2_fallback_420_124", ".ubrew_stage_1.2_42_123_extra", ".ubrew_stage_1.2_1_42_123", "1.2"}
	groups := [][]string{owned, other}
	for group in groups {
		for name in group {
			dir := fmt.tprintf("%s/%s/bin", base, name)
			mkdir_p(t, dir)
			testing.expect(t, os.write_entire_file_from_string(fmt.tprintf("%s/tool", dir), "data") == nil)
		}
	}

	testing.expect(t, cleanup_bottle_stages(base, "1.2", "42"), "stage cleanup complete")
	for name in owned {
		testing.expect(t, !os.exists(fmt.tprintf("%s/%s", base, name)), "owned stage and contents removed")
	}
	for name in other {
		testing.expect(t, os.is_file(fmt.tprintf("%s/%s/bin/tool", base, name)), "unrelated contents preserved")
	}
}

@(test)
test_bottle_stage_prefix_bounded_for_long_versions :: proc(t: ^testing.T) {
	// A 228-byte version fits its keg directory but the stage
	// basename (prefix + 10-digit timestamp) must stay within
	// NAME_MAX=255 in both normal and fallback forms, or
	// extraction fails with ENAMETOOLONG before tar runs.
	long_version := strings.repeat("1", 228, context.temp_allocator)
	other_version := strings.concatenate({long_version[:227], "2"}, context.temp_allocator)
	fallbacks := [2]bool{false, true}
	for fallback in fallbacks {
		prefix := bottle_stage_prefix(long_version, "12345", fallback)
		testing.expectf(t, len(prefix) + 10 <= 255,
			"stage basename within NAME_MAX (fallback=%v, prefix %d bytes)", fallback, len(prefix))
		testing.expect(t, prefix != bottle_stage_prefix(other_version, "12345", fallback),
			"long versions differing only at the tail stage distinctly")
	}
	// Short versions keep the readable form cleanup already knows.
	testing.expect_value(t, bottle_stage_prefix("1.2", "42", false), ".ubrew_stage_1.2_42_")
	testing.expect_value(t, bottle_stage_prefix("1.2", "42", true), ".ubrew_stage_1.2_fallback_42_")
	// Cleanup derives the same bounded prefix and removes the stage.
	base := test_cellar(t, "stage-long-version")
	defer os.remove_all(base)
	stage := fmt.tprintf("%s/%s1234567890", base, bottle_stage_prefix(long_version, "12345", true))
	mkdir_p(t, stage)
	testing.expect(t, cleanup_bottle_stages(base, long_version, "12345"), "long-version stage cleanup complete")
	testing.expect(t, !os.exists(stage), "long-version stage cleaned up under bounded name")

	// Incomplete cleanup reports false so recovery retains the
	// original version/PID for retry: a rack that cannot be
	// enumerated (a regular file in its place, ENOTDIR — no
	// permission dependence), and a stage removal that fails
	// (read-only rack; root bypasses chmod, so that half is
	// non-root only). A confirmed-absent rack is complete: no
	// stage can remain in it.
	rack_file := fmt.tprintf("%s/rack-file", base)
	testing.expect(t, os.write_entire_file_from_string(rack_file, "x") == nil)
	testing.expect(t, !cleanup_bottle_stages(rack_file, "1.2", "42"), "unenumerable rack reports incomplete")
	testing.expect(t, cleanup_bottle_stages(fmt.tprintf("%s/absent", base), "1.2", "42"), "absent rack is complete")
	if posix.getuid() != 0 {
		ro_rack := fmt.tprintf("%s/ro-rack", base)
		mkdir_p(t, fmt.tprintf("%s/.ubrew_stage_1.2_42_123", ro_rack))
		testing.expect(t, os.chmod(ro_rack, os.perm(0o555)) == nil, "rack made read-only")
		testing.expect(t, !cleanup_bottle_stages(ro_rack, "1.2", "42"), "failed stage removal reports incomplete")
		testing.expect(t, os.exists(fmt.tprintf("%s/.ubrew_stage_1.2_42_123", ro_rack)), "stage retained for retry")
		_ = os.chmod(ro_rack, os.perm(0o755))
		testing.expect(t, cleanup_bottle_stages(ro_rack, "1.2", "42"), "retry after access restored completes")
		testing.expect(t, !os.exists(fmt.tprintf("%s/.ubrew_stage_1.2_42_123", ro_rack)), "stage removed on retry")
	}
}

@(test)
test_cask_token_safe_rejects_path_only_tokens :: proc(t: ^testing.T) {
	// Path-only / root-resolving tokens must never reach a Caskroom
	// join: "/" would select the Caskroom root itself.
	unsafe := []string{"", "/", ".", "..", "a/", "/a", "a//b", "./a", "a/./b", "a/../b", "a..b"}
	for token in unsafe {
		testing.expect(t, !cask_token_safe(token), token)
	}
	safe := []string{"chairlift", "projectbluefin/chairlift", "user/tap/name", "1password"}
	for token in safe {
		testing.expect(t, cask_token_safe(token), token)
	}
}

@(test)
test_link_keg_files_unreadable_tree_counts_failed :: proc(t: ^testing.T) {
	// A subtree that cannot be read was not relinked: it must count
	// as a failure (not a foreign-file conflict), so post-failure
	// repair retains its recovery payload instead of completing.
	base := test_cellar(t, "link-unreadable")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	linked, deleted, failed, conflicts := 0, 0, 0, 0
	link_keg_files(fmt.tprintf("%s/Cellar/app/1.0", base), prefix, formula_dir, false, false, &linked, &deleted, &failed, "", &conflicts)
	testing.expect_value(t, failed, 1)
	testing.expect_value(t, conflicts, 0)
	testing.expect_value(t, linked, 0)
}

@(test)
test_remove_failed_keg_reports_incomplete_removal :: proc(t: ^testing.T) {
	// A removable keg is gone and reports complete; a keg whose
	// removal fails reports incomplete so the caller retains recovery
	// evidence instead of dropping the ownership marker. The slash
	// name keeps the marker write out of the real Cellar in this test.
	base := test_cellar(t, "remove-failed-keg")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/app/1.0", base)
	mkdir_p(t, keg)
	write_test_file(t, fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	testing.expect(t, remove_failed_keg(keg, "test/app", "1.0"), "removable keg reports complete")
	testing.expect(t, !os.exists(keg), "removable keg is gone")

	blocker := fmt.tprintf("%s/blocker", base)
	write_test_file(t, blocker, "file, not a directory")
	testing.expect(t, !remove_failed_keg(fmt.tprintf("%s/1.0", blocker), "test/app", "1.0"), "unremovable keg reports incomplete")
}

@(test)
test_relocate_single_file_elf_probe_failure_fails :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	// An ELF-magic file patchelf cannot probe (truncated/invalid, or
	// patchelf itself unavailable through a parked keg) must fail
	// relocation: empty probe output is not "no placeholders".
	base := test_cellar(t, "elf-probe-failure")
	defer os.remove_all(base)
	path := fmt.tprintf("%s/bin/tool", base)
	mkdir_p(t, fmt.tprintf("%s/bin", base))
	data := []u8{0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	_ = os.write_entire_file(path, data)
	testing.expect(t, !relocate_single_file(path), "failed patchelf probe must fail relocation")
}

@(test)
test_relocate_single_file_elf_without_dynamic_skips_patchelf :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	// Static executables and relocatable objects have no PT_DYNAMIC,
	// hence no RPATH: patchelf --print-rpath exits nonzero on them, so
	// relocation must skip the probe instead of failing the install.
	// A header that does carry PT_DYNAMIC still goes through the probe
	// (and this synthetic one fails it, as a dangling patchelf would).
	base := test_cellar(t, "elf-no-dynamic")
	defer os.remove_all(base)
	mkdir_p(t, fmt.tprintf("%s/bin", base))
	make_elf :: proc(path: string, phdr_types: []u32) {
		data := make([dynamic]u8, 0, 64 + 56 * len(phdr_types), context.temp_allocator)
		append(&data, 0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
		for _ in 0 ..< 48 { append(&data, 0) }
		// e_phoff=64 (offset 32), e_phentsize=56 (54), e_phnum (56).
		data[32] = 64
		data[54] = 56
		data[56] = u8(len(phdr_types))
		for p_type in phdr_types {
			append(&data, u8(p_type), 0, 0, 0)
			for _ in 0 ..< 52 { append(&data, 0) }
		}
		_ = os.write_entire_file(path, data[:])
	}
	static_path := fmt.tprintf("%s/bin/static-tool", base)
	make_elf(static_path, []u32{1}) // PT_LOAD only
	testing.expect(t, relocate_single_file(static_path), "static ELF without PT_DYNAMIC relocates cleanly")
	reloc_path := fmt.tprintf("%s/bin/part.o", base)
	make_elf(reloc_path, []u32{})
	testing.expect(t, relocate_single_file(reloc_path), "relocatable object without program headers relocates cleanly")
	dynamic_path := fmt.tprintf("%s/bin/dynamic-tool", base)
	make_elf(dynamic_path, []u32{1, PT_DYNAMIC})
	testing.expect(t, !relocate_single_file(dynamic_path), "ELF with PT_DYNAMIC still requires a successful patchelf probe")

	// ELF32 gets the same classification: a non-dynamic ELF32 file
	// must skip the patchelf probe (which fails on it and would
	// remove the keg), while an ELF32 PT_DYNAMIC still probes.
	make_elf32 :: proc(path: string, phdr_types: []u32) {
		data := make([dynamic]u8, 0, 52 + 32 * len(phdr_types), context.temp_allocator)
		append(&data, 0x7f, 'E', 'L', 'F', 1, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
		for _ in 0 ..< 36 { append(&data, 0) }
		// e_phoff=52 (offset 28), e_phentsize=32 (42), e_phnum (44).
		data[28] = 52
		data[42] = 32
		data[44] = u8(len(phdr_types))
		for p_type in phdr_types {
			append(&data, u8(p_type), 0, 0, 0)
			for _ in 0 ..< 28 { append(&data, 0) }
		}
		_ = os.write_entire_file(path, data[:])
	}
	static32_path := fmt.tprintf("%s/bin/static32-tool", base)
	make_elf32(static32_path, []u32{1}) // PT_LOAD only
	testing.expect(t, relocate_single_file(static32_path), "static ELF32 without PT_DYNAMIC relocates cleanly")
	reloc32_path := fmt.tprintf("%s/bin/part32.o", base)
	make_elf32(reloc32_path, []u32{})
	testing.expect(t, relocate_single_file(reloc32_path), "ELF32 relocatable object relocates cleanly")
	dynamic32_path := fmt.tprintf("%s/bin/dynamic32-tool", base)
	make_elf32(dynamic32_path, []u32{1, PT_DYNAMIC})
	testing.expect(t, !relocate_single_file(dynamic32_path), "ELF32 with PT_DYNAMIC still requires a successful patchelf probe")
	found, parsed := elf_program_header_state(static32_path, PT_DYNAMIC)
	testing.expect(t, parsed && !found, "ELF32 header parses with no PT_DYNAMIC")

	// Interpreter rewriting is host-only: an ELF32 PT_INTERP must not
	// be reported rewritable (it would get the 64-bit host ld.so),
	// while PT_DYNAMIC classification above still parses ELF32.
	interp32_path := fmt.tprintf("%s/bin/interp32-tool", base)
	make_elf32(interp32_path, []u32{1, PT_INTERP})
	testing.expect(t, !elf_has_interp(interp32_path), "ELF32 interpreter is preserved, not rewritten")
	// ELF64 for a foreign e_machine likewise; host e_machine rewrites.
	interp64_path := fmt.tprintf("%s/bin/interp64-tool", base)
	make_elf(interp64_path, []u32{1, PT_INTERP})
	testing.expect(t, !elf_has_interp(interp64_path), "ELF64 with e_machine 0 is not host-compatible")
	data64, rerr64 := os.read_entire_file(interp64_path, context.temp_allocator)
	testing.expect(t, rerr64 == nil, "read synthetic ELF64")
	if rerr64 == nil {
		defer delete(data64, context.temp_allocator)
		when ODIN_ARCH == .arm64 {
			data64[18] = 183
		} else {
			data64[18] = 62
		}
		_ = os.write_entire_file(interp64_path, data64)
		testing.expect(t, elf_has_interp(interp64_path), "host ELF64 PT_INTERP is rewritable")
	}
}

@(test)
test_remove_owned_link_propagates_cleanup_failure :: proc(t: ^testing.T) {
	// Owned-link cleanup must report incompleteness so callers retain
	// the keg: an uninspectable link path (parent is a regular file)
	// is unknown, not absent. Owned links are removed; foreign and
	// absent links are preserved and complete.
	base := test_cellar(t, "remove-owned-link")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, keg)
	owned := fmt.tprintf("%s/opt-app", base)
	_ = os.symlink(keg, owned)
	testing.expect(t, remove_owned_link(owned, keg), "owned link cleanup complete")
	testing.expect(t, !os.exists(owned), "owned link removed")

	other_link := fmt.tprintf("%s/opt-other", base)
	_ = os.symlink(fmt.tprintf("%s/Cellar/app/2.0", base), other_link)
	testing.expect(t, remove_owned_link(other_link, keg), "foreign link preserved complete")
	if _, lerr := os.read_link(other_link, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "foreign link still present")
	}
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/opt-missing", base), keg), "absent link complete")
	// A non-symlink entry at the destination is external state and
	// is never claimed or removed.
	regular := fmt.tprintf("%s/opt-regular", base)
	write_test_file(t, regular, "not a link")
	testing.expect(t, remove_owned_link(regular, keg), "non-symlink entry preserved complete")
	testing.expect(t, os.exists(regular), "non-symlink entry still present")

	blocker := fmt.tprintf("%s/blocker", base)
	write_test_file(t, blocker, "file, not a directory")
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/app", blocker), keg), "uninspectable link is incomplete, not absent")

	// Staging-bin enumeration failure likewise propagates.
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	write_test_file(t, fmt.tprintf("%s/bin/app", keg), "bin")
	_, bin_complete := unlink_keg_bin_links(keg, fmt.tprintf("%s/bin", blocker))
	testing.expect(t, !bin_complete, "uninspectable staging bin link is incomplete")
	_, empty_complete := unlink_keg_bin_links(fmt.tprintf("%s/Cellar/app/9.9", base), fmt.tprintf("%s/bin", base))
	testing.expect(t, empty_complete, "keg without bin dir has nothing to clean")

	// A near-NAME_MAX basename must still claim: appending the claim
	// suffix to the full basename would exceed the filesystem name
	// limit (ENAMETOOLONG) and strand the owned link.
	long_name := strings.repeat("a", 240, context.temp_allocator)
	long_link := fmt.tprintf("%s/%s", base, long_name)
	_ = os.symlink(keg, long_link)
	testing.expect(t, remove_owned_link(long_link, keg), "long-basename owned link cleanup complete")
	testing.expect(t, !os.exists(long_link), "long-basename owned link removed")
}

@(test)
test_remove_owned_link_recovers_stranded_claim :: proc(t: ^testing.T) {
	// A claim interrupted before restoration (or refused because
	// the destination was recreated) strands the displaced entry
	// under its claim name. The claim name encodes the original
	// basename and the claiming pid, so a later run whose pid
	// check proves the claimer dead finishes the job: a stranded
	// foreign entry is restored to its original path, a stranded
	// owned entry is removed. A live claimer's claim is untouched.
	base := test_cellar(t, "remove-owned-link-stranded")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, keg)
	// A reaped child's pid is provably dead (until reuse, which
	// the liveness check treats as alive and merely defers).
	dead_pid := posix.fork()
	if dead_pid == 0 {
		posix._exit(0)
	}
	status: c.int
	posix.waitpid(dead_pid, &status, nil)

	foreign_target := fmt.tprintf("%s/Cellar/app/2.0", base)
	stranded_foreign := fmt.tprintf("%s/.ubrew-remove-%d-1-opt-app", base, dead_pid)
	_ = os.symlink(foreign_target, stranded_foreign)
	link_path := fmt.tprintf("%s/opt-app", base)
	testing.expect(t, remove_owned_link(link_path, keg), "stranded foreign claim recovery complete")
	if target, lerr := os.read_link(link_path, context.temp_allocator); lerr != nil || target != foreign_target {
		testing.expect(t, false, "stranded foreign entry restored to original path")
	}
	testing.expect(t, !os.exists(stranded_foreign), "stranded foreign claim consumed")

	stranded_owned := fmt.tprintf("%s/.ubrew-remove-%d-2-opt-owned", base, dead_pid)
	_ = os.symlink(keg, stranded_owned)
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/opt-owned", base), keg), "stranded owned claim recovery complete")
	testing.expect(t, !os.exists(stranded_owned), "stranded owned claim removed")
	testing.expect(t, !os.exists(fmt.tprintf("%s/opt-owned", base)), "owned link stays removed")

	// Our own pid's claim may be actively judged by another
	// thread: never recover it from under the claimer.
	live_claim := fmt.tprintf("%s/.ubrew-remove-%d-3-opt-live", base, os.get_pid())
	_ = os.symlink(foreign_target, live_claim)
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/opt-live", base), keg), "live claim left alone, cleanup complete")
	if _, lerr := os.read_link(live_claim, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "live claim untouched")
	}

	// A claim this process retained after its operation
	// completed (restoration refused: a competitor recreated
	// the destination) is abandoned, not active: a same-process
	// cleanup retry recovers it even though its pid is alive,
	// preserving the competitor entry at the destination.
	abandoned_claim := fmt.tprintf("%s/.ubrew-remove-%d-4-opt-abandoned", base, os.get_pid())
	_ = os.symlink(keg, abandoned_claim)
	note_claim_operation_complete(abandoned_claim, "")
	competitor := fmt.tprintf("%s/opt-abandoned", base)
	_ = os.symlink(foreign_target, competitor)
	testing.expect(t, remove_owned_link(competitor, keg), "abandoned same-process claim recovery complete")
	testing.expect(t, !os.exists(abandoned_claim), "abandoned owned claim removed on retry")
	if target, lerr := os.read_link(competitor, context.temp_allocator); lerr != nil || target != foreign_target {
		testing.expect(t, false, "competitor entry preserved during abandoned-claim recovery")
	}
}

// dead_claim_pid returns a reaped child's pid: provably dead until
// reuse, which the liveness check treats as alive and merely
// defers recovery.
dead_claim_pid :: proc() -> posix.pid_t {
	pid := posix.fork()
	if pid == 0 {
		posix._exit(0)
	}
	status: c.int
	posix.waitpid(pid, &status, nil)
	return pid
}

@(test)
test_active_claim_blocks_owned_cleanup :: proc(t: ^testing.T) {
	// A live claimer's claim must never be recovered or mutated,
	// but excluding it from the completion decision would let
	// cleanup delete a keg whose link the claimer will restore:
	// an active claim holding an owned link (encoded or
	// metadata-backed) keeps cleanup incomplete and is left
	// untouched, a proven foreign entry does not block owned
	// cleanup, an unattributable active claim blocks it as
	// unknown, and an active repair claim blocks replacement
	// even holding a foreign entry, which must not be linked
	// over and stranded beside the new link. Our own pid's
	// unregistered claims stand in for another process's active
	// claims (possibly active on another thread).
	base := test_cellar(t, "active-claim-cleanup")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, keg)
	foreign_target := fmt.tprintf("%s/Cellar/app/2.0", base)
	mkdir_p(t, foreign_target)

	// Encoded active claim holding an owned link.
	active_owned := fmt.tprintf("%s/.ubrew-remove-%d-101-opt-active-owned", base, os.get_pid())
	_ = os.symlink(keg, active_owned)
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/opt-active-owned", base), keg),
		"active claim holding owned link keeps cleanup incomplete")
	target, terr := os.read_link(active_owned, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "active owned claim untouched")
	testing.expect(t, !os.exists(fmt.tprintf("%s/opt-active-owned", base)), "owned link not restored by cleanup")

	// Metadata-backed active claim holding an owned link.
	long_name := strings.repeat("a", 240, context.temp_allocator)
	long_link := fmt.tprintf("%s/%s", base, long_name)
	active_meta_owned := fmt.tprintf("%s/.ubrew-remove-%d-102", base, os.get_pid())
	_ = os.symlink(keg, active_meta_owned)
	write_test_file(t, fmt.tprintf("%s.meta", active_meta_owned),
		fmt.tprintf("ubrew-claim-meta-v1\n%s", long_name))
	testing.expect(t, !remove_owned_link(long_link, keg),
		"metadata-backed active claim holding owned link keeps cleanup incomplete")
	target, terr = os.read_link(active_meta_owned, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "metadata-backed active owned claim untouched")
	testing.expect(t, os.exists(fmt.tprintf("%s.meta", active_meta_owned)),
		"active claim metadata untouched")

	// Metadata-backed active claim holding a foreign link:
	// restoring it cannot dangle into the keg, so owned cleanup
	// completes and the claim is still untouched.
	foreign_long_name := strings.repeat("b", 240, context.temp_allocator)
	foreign_long_link := fmt.tprintf("%s/%s", base, foreign_long_name)
	active_meta_foreign := fmt.tprintf("%s/.ubrew-remove-%d-103", base, os.get_pid())
	_ = os.symlink(foreign_target, active_meta_foreign)
	write_test_file(t, fmt.tprintf("%s.meta", active_meta_foreign),
		fmt.tprintf("ubrew-claim-meta-v1\n%s", foreign_long_name))
	testing.expect(t, remove_owned_link(foreign_long_link, keg),
		"metadata-backed active foreign claim does not block owned cleanup")
	target, terr = os.read_link(active_meta_foreign, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "metadata-backed active foreign claim untouched")
	testing.expect(t, os.exists(fmt.tprintf("%s.meta", active_meta_foreign)),
		"active foreign claim metadata untouched")

	// Active repair claim holding a foreign entry: replacement
	// must not clear the absent destination and link over it.
	// The entry must point outside the supplied formula
	// directory (Cellar/app/): a target under it is replaceable,
	// not foreign, and would not cover this case.
	bin_dir := fmt.tprintf("%s/prefix/bin", base)
	mkdir_p(t, bin_dir)
	dst := fmt.tprintf("%s/tool", bin_dir)
	active_repair := fmt.tprintf("%s/.ubrew-repair-%d-104-tool", bin_dir, os.get_pid())
	repair_foreign_target := fmt.tprintf("%s/Cellar/other/1.0", base)
	mkdir_p(t, repair_foreign_target)
	_ = os.symlink(repair_foreign_target, active_repair)
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	result, _ := claim_replaceable_link(dst, fmt.tprintf("%s/Cellar/app/", base), "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Failed)
	testing.expect(t, !os.exists(dst), "destination not cleared over active repair claim")
	target, terr = os.read_link(active_repair, context.temp_allocator)
	testing.expect(t, terr == nil && target == repair_foreign_target, "active repair claim untouched")

	// Claim published after this pass scanned the directory:
	// the cached scan must not let cleanup report complete
	// over the now-absent destination (the competitor would
	// restore the owned link after the keg was deleted). The
	// changed directory is rescanned at the absent-destination
	// decision, and the active claim keeps cleanup incomplete.
	late_dir := fmt.tprintf("%s/late", base)
	mkdir_p(t, late_dir)
	late_index: Stranded_Claim_Index
	stranded_claim_index_init(&late_index)
	defer stranded_claim_index_destroy(&late_index)
	testing.expect(t, ensure_stranded_claims_scanned(&late_index, late_dir), "initial late-dir scan conclusive")
	late_claim := fmt.tprintf("%s/.ubrew-remove-%d-106-tool", late_dir, os.get_pid())
	// A competing claim sequence registers its publication
	// before moving the entry; simulate that record here.
	testing.expect(t, register_claim_publication(late_dir, fmt.tprintf(".ubrew-remove-%d-106-tool", os.get_pid()), "tool"),
		"late claim registered")
	defer unregister_claim_publication(late_claim)
	_ = os.symlink(keg, late_claim)
	late_complete, _ := remove_owned_link_matching(fmt.tprintf("%s/tool", late_dir), keg, "", true, &late_index)
	testing.expect(t, !late_complete, "claim published after scan keeps cleanup incomplete")
	target, terr = os.read_link(late_claim, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "late active claim untouched")

	// Same late claim, but the destination was recreated with a
	// foreign link after the claim moved the owned link aside:
	// the present destination must not hide the claim from the
	// registry check, or cleanup reports complete while the
	// claim still holds the keg's link.
	present_dir := fmt.tprintf("%s/present", base)
	mkdir_p(t, present_dir)
	present_index: Stranded_Claim_Index
	stranded_claim_index_init(&present_index)
	defer stranded_claim_index_destroy(&present_index)
	testing.expect(t, ensure_stranded_claims_scanned(&present_index, present_dir), "initial present-dir scan conclusive")
	present_claim := fmt.tprintf("%s/.ubrew-remove-%d-107-tool", present_dir, os.get_pid())
	testing.expect(t, register_claim_publication(present_dir, fmt.tprintf(".ubrew-remove-%d-107-tool", os.get_pid()), "tool"),
		"present claim registered")
	defer unregister_claim_publication(present_claim)
	_ = os.symlink(keg, present_claim)
	_ = os.symlink(fmt.tprintf("%s/Cellar/bar/1.0", base), fmt.tprintf("%s/tool", present_dir))
	present_complete, _ := remove_owned_link_matching(fmt.tprintf("%s/tool", present_dir), keg, "", true, &present_index)
	testing.expect(t, !present_complete, "claim behind present destination keeps cleanup incomplete")
	target, terr = os.read_link(present_claim, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "present active claim untouched")

	// Claim coordination keys on the canonical directory
	// identity: a symlinked alias and the real directory share
	// one registry (and lock) key, including for a destination
	// directory that does not exist yet under either spelling.
	real_dir := fmt.tprintf("%s/real-bin", base)
	mkdir_p(t, real_dir)
	alias_dir := fmt.tprintf("%s/alias-bin", base)
	_ = os.symlink(real_dir, alias_dir)
	testing.expect_value(t, claim_dir_identity(alias_dir), claim_dir_identity(real_dir))
	testing.expect_value(t, claim_registry_dir(alias_dir), claim_registry_dir(real_dir))
	testing.expect_value(t, claim_dir_identity(fmt.tprintf("%s/absent/sub", alias_dir)),
		claim_dir_identity(fmt.tprintf("%s/absent/sub", real_dir)))
	// `..` after a symlinked component resolves physically,
	// not lexically: alias-sub -> real-bin/sub, so
	// alias-sub/.. is real-bin, not base.
	mkdir_p(t, fmt.tprintf("%s/sub", real_dir))
	alias_sub := fmt.tprintf("%s/alias-sub", base)
	_ = os.symlink(fmt.tprintf("%s/sub", real_dir), alias_sub)
	testing.expect_value(t, claim_dir_identity(fmt.tprintf("%s/..", alias_sub)),
		claim_dir_identity(real_dir))
	testing.expect_value(t, claim_registry_dir(fmt.tprintf("%s/..", alias_sub)),
		claim_registry_dir(real_dir))
	testing.expect_value(t, claim_dir_identity(fmt.tprintf("%s/../absent", alias_sub)),
		claim_dir_identity(fmt.tprintf("%s/absent", real_dir)))
	testing.expect(t, register_claim_publication(alias_dir, ".ubrew-remove-1-1-tool", "tool"),
		"alias claim registered")
	defer unregister_claim_publication(fmt.tprintf("%s/.ubrew-remove-1-1-tool", alias_dir))
	alias_index: Stranded_Claim_Index
	stranded_claim_index_init(&alias_index)
	defer stranded_claim_index_destroy(&alias_index)
	unknown, conclusive := registry_unknown_claim_for(&alias_index, real_dir, "tool")
	testing.expect(t, unknown && conclusive, "registry record found through the real spelling")

	// Bounded active claim with no metadata: its destination is
	// unknown, so cleanup in its directory is incomplete and the
	// claim is retained for its claimer.
	unknown_dir := fmt.tprintf("%s/unknown", base)
	mkdir_p(t, unknown_dir)
	active_unknown := fmt.tprintf("%s/.ubrew-remove-%d-105", unknown_dir, os.get_pid())
	_ = os.symlink(keg, active_unknown)
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/opt-unknown", unknown_dir), keg),
		"unattributable active claim keeps cleanup incomplete")
	target, terr = os.read_link(active_unknown, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "unattributable active claim untouched")
}

// remove_claim_entry_restoring_fake simulates a concurrent
// recoverer settling a deletable claim first by restoring its
// entry to the destination the claim name encodes, so this
// pass's removal reports .Not_Exist with the entry back in place.
remove_claim_entry_restoring_fake :: proc(path: string) -> os.Error {
	dir, name := claim_destination_dir(path)
	_, base, ok := parse_claim_entry_name(".ubrew-remove-", name)
	if ok {
		_ = os.rename(path, fmt.tprintf("%s/%s", dir, base))
	}
	return .Not_Exist
}

// remove_claim_entry_deleting_fake simulates a concurrent
// recoverer settling a deletable claim first by deleting it, so
// this pass's removal reports .Not_Exist with nothing restored.
remove_claim_entry_deleting_fake :: proc(path: string) -> os.Error {
	_ = os.remove(path)
	return .Not_Exist
}

// rename_no_replace_vanishing_fake simulates a claim vanishing
// during restoration: a concurrent recoverer settled it, so the
// restore rename fails and the claim entry is gone.
rename_no_replace_vanishing_fake :: proc(src, dst: string) -> platform.Rename_No_Replace_Result {
	_ = os.remove(src)
	return .Failed
}

// rename_no_replace_restoring_failed_fake simulates a concurrent
// recoverer restoring the claim to its destination first, so
// this pass's restore rename fails with the entry back in place.
rename_no_replace_restoring_failed_fake :: proc(src, dst: string) -> platform.Rename_No_Replace_Result {
	_ = os.rename(src, dst)
	return .Failed
}

@(test)
test_vanished_stranded_claim_reclassifies_destination :: proc(t: ^testing.T) {
	// A stranded claim vanishing mid-recovery does not prove its
	// entry was deleted: a concurrent recoverer judging it
	// foreign to itself may have restored it to the destination.
	// Every vanished-claim branch — removal reporting .Not_Exist,
	// the claim already gone (orphan metadata), and restoration
	// failing on a vanished claim — must reclassify the
	// destination: a restored owned link keeps cleanup
	// incomplete, while a foreign entry or confirmed absence
	// still settles.
	base := test_cellar(t, "vanished-stranded-claim")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	keg_tool := fmt.tprintf("%s/bin/tool", keg)
	write_test_file(t, keg_tool, "tool")
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0", base)
	mkdir_p(t, foreign_target)
	dead_pid := dead_claim_pid()
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)

	// Removal reports .Not_Exist because a concurrent recoverer
	// restored the owned link: incomplete, entry left at the
	// destination, and repeat consultation stays incomplete.
	dst := fmt.tprintf("%s/tool", base)
	stranded := fmt.tprintf("%s/.ubrew-remove-%d-201-tool", base, dead_pid)
	_ = os.symlink(keg_tool, stranded)
	index.remove_claim_entry = remove_claim_entry_restoring_fake
	complete, restored, removed := recover_stranded_claims(
		&index, dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, !complete, "vanished claim with restored owned link is incomplete")
	testing.expect(t, restored, "restored owned link reported restored")
	testing.expect_value(t, removed, 0)
	target, terr := os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg_tool, "restored owned link left at destination")
	testing.expect(t, !os.exists(stranded), "vanished claim gone")
	complete, _, _ = recover_stranded_claims(
		&index, dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, !complete, "repeat consultation over restored owned link stays incomplete")
	_ = os.remove(dst)

	// Removal reports .Not_Exist because a concurrent recoverer
	// deleted the claim and the destination is absent: settled.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	stranded = fmt.tprintf("%s/.ubrew-remove-%d-202-tool", base, dead_pid)
	_ = os.symlink(keg_tool, stranded)
	index.remove_claim_entry = remove_claim_entry_deleting_fake
	complete, restored, removed = recover_stranded_claims(
		&index, dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, complete, "vanished claim with absent destination settles")
	testing.expect(t, !restored, "nothing restored over absent destination")
	testing.expect_value(t, removed, 0)

	// Orphan metadata whose destination holds an owned link:
	// incomplete with the record retained; once the destination
	// holds a foreign entry instead, it settles and the record
	// is removed.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	orphan_dst := fmt.tprintf("%s/orphan", base)
	_ = os.symlink(keg, orphan_dst)
	orphan_meta := fmt.tprintf("%s/.ubrew-remove-%d-203.meta", base, dead_pid)
	write_test_file(t, orphan_meta, "ubrew-claim-meta-v1\norphan")
	complete, restored, _ = recover_stranded_claims(
		&index, orphan_dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, !complete, "orphan metadata over owned destination is incomplete")
	testing.expect(t, restored, "owned destination reported restored")
	testing.expect(t, os.exists(orphan_meta), "orphan metadata retained while incomplete")
	_ = os.remove(orphan_dst)
	_ = os.symlink(foreign_target, orphan_dst)
	complete, restored, _ = recover_stranded_claims(
		&index, orphan_dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, complete, "orphan metadata over foreign destination settles")
	testing.expect(t, restored, "foreign destination reported restored")
	testing.expect(t, !os.exists(orphan_meta), "orphan metadata removed once settled")
	_ = os.remove(orphan_dst)

	// Restoration fails because the claim vanished while an
	// owned link stands at the destination: incomplete.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	vanish_dst := fmt.tprintf("%s/vanish", base)
	_ = os.symlink(keg, vanish_dst)
	stranded = fmt.tprintf("%s/.ubrew-remove-%d-204-vanish", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	index.rename_no_replace = rename_no_replace_vanishing_fake
	complete, restored, _ = recover_stranded_claims(
		&index, vanish_dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, !complete, "claim vanishing during restore over owned destination is incomplete")
	testing.expect(t, restored, "owned destination reported restored after vanished restore")
	target, terr = os.read_link(vanish_dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == keg, "owned destination untouched after vanished restore")
	_ = os.remove(vanish_dst)

	// Restoration fails because a concurrent recoverer restored
	// the foreign entry first: settled, entry preserved.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	restored_dst := fmt.tprintf("%s/restored", base)
	stranded = fmt.tprintf("%s/.ubrew-remove-%d-205-restored", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	index.rename_no_replace = rename_no_replace_restoring_failed_fake
	complete, restored, _ = recover_stranded_claims(
		&index, restored_dst, ".ubrew-remove-", .Owned_Remove, keg, "", true, "", "")
	testing.expect(t, complete, "claim restored by concurrent recoverer settles")
	testing.expect(t, restored, "concurrently restored foreign entry reported restored")
	target, terr = os.read_link(restored_dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "concurrently restored foreign entry preserved")
}

@(test)
test_unlink_keg_files_recovers_absent_destination_claims :: proc(t: ^testing.T) {
	// A dead process moved a competitor's entry into a removal
	// claim and died before restoring it, leaving the destination
	// absent. The unlink retry must recover the stranded entry
	// before skipping the absent destination — for file and
	// directory destinations alike — instead of reporting
	// complete with the entry hidden beside it. A stranded owned
	// entry is deleted, and two stranded foreign entries for one
	// destination cannot both be restored: that is incomplete.
	base := test_cellar(t, "unlink-absent-stranded")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	mkdir_p(t, fmt.tprintf("%s/include/app", keg))
	write_test_file(t, fmt.tprintf("%s/bin/tool", keg), "tool")
	write_test_file(t, fmt.tprintf("%s/bin/owned", keg), "owned")
	write_test_file(t, fmt.tprintf("%s/bin/tool2", keg), "tool2")
	write_test_file(t, fmt.tprintf("%s/include/app/app.h", keg), "header")
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/include/app", base))
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	write_test_file(t, bar_tool, "bar tool")
	mkdir_p(t, fmt.tprintf("%s/bin", prefix))
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	dead_pid := dead_claim_pid()
	stranded_tool := fmt.tprintf("%s/bin/.ubrew-remove-%d-1-tool", prefix, dead_pid)
	_ = os.symlink(bar_tool, stranded_tool)
	bar_app := fmt.tprintf("%s/Cellar/bar/1.0/include/app", base)
	stranded_app := fmt.tprintf("%s/include/.ubrew-remove-%d-2-app", prefix, dead_pid)
	_ = os.symlink(bar_app, stranded_app)
	stranded_owned := fmt.tprintf("%s/bin/.ubrew-remove-%d-3-owned", prefix, dead_pid)
	_ = os.symlink(fmt.tprintf("%s/bin/owned", keg), stranded_owned)

	unlinked, failed := 0, 0
	unlink_keg_files(keg, prefix, formula_dir, false, &unlinked, &failed)
	testing.expect_value(t, failed, 0)
	testing.expect_value(t, unlinked, 1) // the stranded owned entry
	target, terr := os.read_link(fmt.tprintf("%s/bin/tool", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "stranded foreign file entry restored")
	target, terr = os.read_link(fmt.tprintf("%s/include/app", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_app, "stranded foreign directory entry restored")
	testing.expect(t, !os.exists(stranded_tool) && !os.exists(stranded_app) && !os.exists(stranded_owned), "stranded claims consumed")
	testing.expect(t, !os.exists(fmt.tprintf("%s/bin/owned", prefix)), "stranded owned entry stays removed")

	// Two stranded foreign entries for one absent destination:
	// one is restored, the other remains hidden, so the pass is
	// incomplete rather than complete.
	stranded_a := fmt.tprintf("%s/bin/.ubrew-remove-%d-4-tool2", prefix, dead_pid)
	stranded_b := fmt.tprintf("%s/bin/.ubrew-remove-%d-5-tool2", prefix, dead_pid)
	bar_other := fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base)
	write_test_file(t, bar_other, "bar other")
	_ = os.symlink(bar_tool, stranded_a)
	_ = os.symlink(bar_other, stranded_b)
	unlinked, failed = 0, 0
	unlink_keg_files(keg, prefix, formula_dir, false, &unlinked, &failed)
	testing.expect_value(t, failed, 1)
	testing.expect(t, os.exists(fmt.tprintf("%s/bin/tool2", prefix)), "one stranded entry restored")
	_, aerr := os.read_link(stranded_a, context.temp_allocator)
	_, berr := os.read_link(stranded_b, context.temp_allocator)
	testing.expect(t, aerr == nil || berr == nil, "unsettled stranded entry retained")
}

@(test)
test_link_keg_files_recovers_absent_destination_claims :: proc(t: ^testing.T) {
	// Replacement counterpart: an absent link destination may
	// hide a dead claimer's stranded repair claim. link_one must
	// recover it before symlinking over the spot and walk must
	// recover it before make_directory_all, judging a restored
	// foreign entry as the conflict it is; a stranded replaceable
	// entry is deleted and the new link created; two stranded
	// foreign entries for one destination are incomplete beyond
	// a mere conflict.
	base := test_cellar(t, "link-absent-stranded")
	defer os.remove_all(base)
	prefix := fmt.tprintf("%s/prefix", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	keg := fmt.tprintf("%s/Cellar/app/2.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	mkdir_p(t, fmt.tprintf("%s/include/app", keg))
	write_test_file(t, fmt.tprintf("%s/bin/tool", keg), "tool")
	write_test_file(t, fmt.tprintf("%s/bin/tool2", keg), "tool2")
	write_test_file(t, fmt.tprintf("%s/bin/tool3", keg), "tool3")
	write_test_file(t, fmt.tprintf("%s/include/app/app.h", keg), "header")
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/include/app", base))
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	write_test_file(t, bar_tool, "bar tool")
	bar_app := fmt.tprintf("%s/Cellar/bar/1.0/include/app", base)
	mkdir_p(t, fmt.tprintf("%s/bin", prefix))
	mkdir_p(t, fmt.tprintf("%s/include", prefix))
	dead_pid := dead_claim_pid()
	_ = os.symlink(bar_tool, fmt.tprintf("%s/bin/.ubrew-repair-%d-1-tool", prefix, dead_pid))
	_ = os.symlink(fmt.tprintf("%s/Cellar/app/1.0/bin/tool2", base), fmt.tprintf("%s/bin/.ubrew-repair-%d-2-tool2", prefix, dead_pid))
	_ = os.symlink(bar_app, fmt.tprintf("%s/include/.ubrew-repair-%d-3-app", prefix, dead_pid))
	_ = os.symlink(bar_tool, fmt.tprintf("%s/bin/.ubrew-repair-%d-4-tool3", prefix, dead_pid))
	_ = os.symlink(fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base), fmt.tprintf("%s/bin/.ubrew-repair-%d-5-tool3", prefix, dead_pid))

	linked, deleted, failed, conflicts := 0, 0, 0, 0
	link_keg_files(keg, prefix, formula_dir, false, false, &linked, &deleted, &failed, "", &conflicts)
	testing.expect_value(t, linked, 1)    // tool2, after its stranded replaceable entry was deleted
	testing.expect_value(t, deleted, 1)   // the stranded replaceable entry
	testing.expect_value(t, conflicts, 2) // restored foreign tool + restored foreign app dir
	testing.expect_value(t, failed, 3)    // both conflicts plus the unsettled tool3 claim
	testing.expect(t, !link_selection_committable(failed, conflicts), "unsettled stranded entry blocks selection")
	target, terr := os.read_link(fmt.tprintf("%s/bin/tool", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "stranded foreign file entry restored, not linked over")
	target, terr = os.read_link(fmt.tprintf("%s/bin/tool2", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == fmt.tprintf("%s/bin/tool2", keg), "new link created after stranded replaceable deletion")
	target, terr = os.read_link(fmt.tprintf("%s/include/app", prefix), context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_app, "stranded foreign directory entry restored, not walked over")
}

@(test)
test_stranded_claim_index_scans_directory_once :: proc(t: ^testing.T) {
	// Recovery consults the per-pass index by basename: removing
	// many owned links from one destination directory enumerates
	// it once, not once per link, and a stranded claim found by
	// that scan is settled from the index afterwards.
	base := test_cellar(t, "stranded-index-scan-once")
	defer os.remove_all(base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	bin_dir := fmt.tprintf("%s/prefix/bin", base)
	mkdir_p(t, bin_dir)
	for i in 0 ..< 8 {
		_ = os.symlink(fmt.tprintf("%s/bin/tool%d", keg, i), fmt.tprintf("%s/tool%d", bin_dir, i))
	}
	dead_pid := dead_claim_pid()
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	stranded := fmt.tprintf("%s/.ubrew-remove-%d-1-absent", bin_dir, dead_pid)
	_ = os.symlink(foreign_target, stranded)

	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	for i in 0 ..< 8 {
		complete, _ := remove_owned_formula_link_indexed(fmt.tprintf("%s/tool%d", bin_dir, i), formula_dir, "", &index)
		testing.expect(t, complete, "owned link removal complete")
	}
	testing.expect_value(t, index.dir_scans, 1)
	complete, _ := remove_owned_formula_link_indexed(fmt.tprintf("%s/absent", bin_dir), formula_dir, "", &index)
	testing.expect(t, complete, "stranded claim recovery complete")
	testing.expect_value(t, index.dir_scans, 1)
	target, terr := os.read_link(fmt.tprintf("%s/absent", bin_dir), context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded entry restored from the index")
	testing.expect(t, !os.exists(stranded), "stranded claim consumed")
}

// claim_leftovers counts claim and claim-metadata entries left in
// dir, so a settled long-basename claim can be checked to have
// cleaned up both halves.
claim_leftovers :: proc(dir: string) -> int {
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		return -1
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	count := 0
	for info in infos {
		if strings.has_prefix(info.name, ".ubrew-remove-") ||
		   strings.has_prefix(info.name, ".ubrew-repair-") {
			count += 1
		}
	}
	return count
}

@(test)
test_long_basename_stranded_claim_recovers_from_metadata :: proc(t: ^testing.T) {
	// A 240-byte basename cannot be encoded in a claim name
	// within NAME_MAX, so its claim uses the bounded name plus a
	// durable metadata sibling recording the original basename,
	// written before the entry is moved. A crash after the claim
	// therefore still recovers: a stranded foreign entry is
	// restored to the long destination, a stranded owned entry
	// is removed, under either claim prefix, and the metadata
	// record is cleaned up with the claim. Orphan metadata (the
	// claim entry already settled or never landed) is removed
	// without touching the destination, and an in-process
	// long-basename claim leaves neither half behind.
	base := test_cellar(t, "long-basename-stranded-claim")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0", base)
	mkdir_p(t, foreign_target)
	dead_pid := dead_claim_pid()
	long_name := strings.repeat("a", 240, context.temp_allocator)
	long_link := fmt.tprintf("%s/%s", base, long_name)
	metadata := fmt.tprintf("ubrew-claim-meta-v1\n%s", long_name)

	// Stranded foreign removal claim: restored to the long
	// destination instead of the retry reporting complete with
	// the entry hidden under its bounded claim name.
	stranded := fmt.tprintf("%s/.ubrew-remove-%d-1", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	write_test_file(t, fmt.tprintf("%s.meta", stranded), metadata)
	testing.expect(t, remove_owned_link(long_link, keg), "long-basename stranded foreign claim recovery complete")
	target, terr := os.read_link(long_link, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded foreign entry restored to long destination")
	testing.expect_value(t, claim_leftovers(base), 0)
	_ = os.remove(long_link)

	// Stranded owned removal claim: deleted, destination stays
	// absent, metadata cleaned up.
	stranded = fmt.tprintf("%s/.ubrew-remove-%d-2", base, dead_pid)
	_ = os.symlink(keg, stranded)
	write_test_file(t, fmt.tprintf("%s.meta", stranded), metadata)
	testing.expect(t, remove_owned_link(long_link, keg), "long-basename stranded owned claim recovery complete")
	testing.expect(t, !os.exists(long_link), "stranded owned entry stays removed")
	testing.expect_value(t, claim_leftovers(base), 0)

	// Stranded foreign repair claim: restored and preserved.
	bin_dir := fmt.tprintf("%s/prefix/bin", base)
	mkdir_p(t, bin_dir)
	long_dst := fmt.tprintf("%s/%s", bin_dir, long_name)
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-3", bin_dir, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	write_test_file(t, fmt.tprintf("%s.meta", stranded), metadata)
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	result, _ := claim_replaceable_link(long_dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr = os.read_link(long_dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded foreign repair entry restored to long destination")
	testing.expect_value(t, claim_leftovers(bin_dir), 0)
	_ = os.remove(long_dst)

	// Stranded replaceable repair claim: deleted and cleared.
	// Fresh index: the shared one already scanned bin_dir.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-4", bin_dir, dead_pid)
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), stranded)
	write_test_file(t, fmt.tprintf("%s.meta", stranded), metadata)
	result, _ = claim_replaceable_link(long_dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Cleared)
	testing.expect(t, !os.exists(long_dst), "stranded replaceable entry cleared")
	testing.expect_value(t, claim_leftovers(bin_dir), 0)

	// Orphan metadata with no claim entry: removed, and the
	// absent destination is simply complete.
	orphan_meta := fmt.tprintf("%s/.ubrew-remove-%d-5.meta", base, dead_pid)
	write_test_file(t, orphan_meta, metadata)
	testing.expect(t, remove_owned_link(long_link, keg), "orphan claim metadata cleanup complete")
	testing.expect(t, !os.exists(orphan_meta), "orphan claim metadata removed")

	// In-process long-basename claims settle both halves: owned
	// removal and replaceable clearing leave no claim or
	// metadata behind.
	_ = os.symlink(keg, long_link)
	testing.expect(t, remove_owned_link(long_link, keg), "long-basename owned removal complete")
	testing.expect(t, !os.exists(long_link), "long-basename owned link removed")
	testing.expect_value(t, claim_leftovers(base), 0)
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), long_dst)
	result, _ = claim_replaceable_link(long_dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Cleared)
	testing.expect(t, !os.exists(long_dst), "long-basename replaceable link cleared")
	testing.expect_value(t, claim_leftovers(bin_dir), 0)

	// A long foreign link claimed for replacement is restored
	// in-process, again leaving neither half behind.
	_ = os.symlink(foreign_target, long_dst)
	result, _ = claim_replaceable_link(long_dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr = os.read_link(long_dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "long foreign link preserved in-process")
	testing.expect_value(t, claim_leftovers(bin_dir), 0)
}

@(test)
test_unattributable_bounded_claim_reports_incomplete :: proc(t: ^testing.T) {
	// A dead claimer's bounded claim whose metadata is missing
	// (stranded by a version without metadata) or unreadable
	// hides an entry beside some destination in the directory:
	// recovery must report incomplete and retain the entry
	// rather than complete with it hidden.
	base := test_cellar(t, "unattributable-bounded-claim")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, keg)
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0", base)
	mkdir_p(t, foreign_target)
	dead_pid := dead_claim_pid()

	legacy := fmt.tprintf("%s/.ubrew-remove-%d-1", base, dead_pid)
	_ = os.symlink(foreign_target, legacy)
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/opt-app", base), keg),
		"bounded claim without metadata is incomplete, not complete")
	if _, lerr := os.read_link(legacy, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "unattributable claim retained")
	}
	_ = os.remove(legacy)

	corrupt := fmt.tprintf("%s/.ubrew-remove-%d-2", base, dead_pid)
	_ = os.symlink(foreign_target, corrupt)
	write_test_file(t, fmt.tprintf("%s.meta", corrupt), "not claim metadata")
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/opt-app", base), keg),
		"bounded claim with unreadable metadata is incomplete, not complete")
	if _, lerr := os.read_link(corrupt, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "claim with unreadable metadata retained")
	}
}

@(test)
test_unlink_recovers_stranded_repair_claims :: proc(t: ^testing.T) {
	// An owned link may be stranded under .ubrew-repair- (claimed
	// for replacement by a process that died before deleting or
	// restoring it), not only under .ubrew-remove-. Unlink
	// recovery checks both prefixes judged by unlink ownership:
	// an owned stranded repair entry is deleted, a foreign one
	// is restored, one that cannot be settled reports
	// incomplete, and an exact-keg removal restores another
	// keg's link instead of deleting it as replaceable.
	base := test_cellar(t, "unlink-stranded-repair-claim")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	write_test_file(t, foreign_target, "bar tool")
	dead_pid := dead_claim_pid()

	// Stranded owned repair claim, destination absent: deleted.
	stranded := fmt.tprintf("%s/.ubrew-repair-%d-1-tool", base, dead_pid)
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), stranded)
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/tool", base), keg),
		"stranded owned repair claim recovery complete")
	testing.expect(t, !os.exists(stranded), "stranded owned repair claim removed")
	testing.expect(t, !os.exists(fmt.tprintf("%s/tool", base)), "owned link stays removed")

	// Stranded foreign repair claim, destination absent:
	// restored.
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-2-tool", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/tool", base), keg),
		"stranded foreign repair claim recovery complete")
	target, terr := os.read_link(fmt.tprintf("%s/tool", base), context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded foreign repair entry restored")
	testing.expect(t, !os.exists(stranded), "stranded foreign repair claim consumed")

	// Another stranded foreign repair entry while the restored
	// destination is present: it cannot be settled, so cleanup
	// is incomplete and both entries are retained.
	other_target := fmt.tprintf("%s/Cellar/bar/1.0/bin/other", base)
	write_test_file(t, other_target, "bar other")
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-3-tool", base, dead_pid)
	_ = os.symlink(other_target, stranded)
	testing.expect(t, !remove_owned_link(fmt.tprintf("%s/tool", base), keg),
		"unsettled stranded repair claim is incomplete")
	target, terr = os.read_link(fmt.tprintf("%s/tool", base), context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "present foreign link preserved")
	if _, lerr := os.read_link(stranded, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "unsettled stranded repair entry retained")
	}
	_ = os.remove(stranded)
	_ = os.remove(fmt.tprintf("%s/tool", base))

	// Exact-keg ownership: a stranded repair entry pointing at
	// another keg of the same formula is foreign to this keg's
	// removal and is restored, not deleted.
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-4-tool", base, dead_pid)
	_ = os.symlink(fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base), stranded)
	testing.expect(t, remove_owned_link(fmt.tprintf("%s/tool", base), keg),
		"other-keg stranded repair claim recovery complete")
	target, terr = os.read_link(fmt.tprintf("%s/tool", base), context.temp_allocator)
	testing.expect(t, terr == nil && target == fmt.tprintf("%s/Cellar/app/2.0/bin/tool", base),
		"other-keg stranded repair entry restored, not deleted")
	_ = os.remove(fmt.tprintf("%s/tool", base))

	// The unlink-walk entry points check both prefixes too:
	// absent-destination recovery restores a stranded foreign
	// repair entry, and preserved-destination recovery deletes
	// a stranded formula-owned repair entry.
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-5-tool", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	complete, removed := recover_absent_unlink_destination(&index, fmt.tprintf("%s/tool", base), formula_dir, "")
	testing.expect(t, complete, "absent unlink destination repair recovery complete")
	testing.expect_value(t, removed, 0)
	target, terr = os.read_link(fmt.tprintf("%s/tool", base), context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "absent unlink destination repair entry restored")
	_ = os.remove(fmt.tprintf("%s/tool", base))

	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	stranded = fmt.tprintf("%s/.ubrew-repair-%d-6-tool", base, dead_pid)
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), stranded)
	complete2, _, removed2 := recover_unlink_destination(&index, fmt.tprintf("%s/tool", base), formula_dir, "")
	testing.expect(t, complete2, "preserved unlink destination repair recovery complete")
	testing.expect_value(t, removed2, 1)
	testing.expect(t, !os.exists(stranded), "stranded formula-owned repair claim removed")

	// One stranded foreign entry under each prefix for one
	// absent destination: only one can be restored, so the
	// other prefix's entry makes recovery incomplete.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	stranded_remove := fmt.tprintf("%s/.ubrew-remove-%d-7-tool", base, dead_pid)
	stranded_repair := fmt.tprintf("%s/.ubrew-repair-%d-8-tool", base, dead_pid)
	_ = os.symlink(foreign_target, stranded_remove)
	_ = os.symlink(other_target, stranded_repair)
	complete, removed = recover_absent_unlink_destination(&index, fmt.tprintf("%s/tool", base), formula_dir, "")
	testing.expect(t, !complete, "foreign entries under both prefixes cannot both settle")
	testing.expect(t, os.exists(fmt.tprintf("%s/tool", base)), "one stranded entry restored")
	_, rerr := os.read_link(stranded_remove, context.temp_allocator)
	_, perr := os.read_link(stranded_repair, context.temp_allocator)
	testing.expect(t, rerr == nil || perr == nil, "unsettled stranded entry retained")
}

@(test)
test_link_recovers_stranded_remove_claims :: proc(t: ^testing.T) {
	// A displaced entry may be stranded under .ubrew-remove-
	// (claimed for owned removal by a process that died before
	// restoring a competitor's replacement), not only under
	// .ubrew-repair-. Link recovery checks both prefixes judged
	// by replacement ownership: a stranded foreign removal entry
	// is restored instead of linked over, a replaceable one is
	// deleted, an active removal claim blocks clearing, and
	// claim_replaceable_link preserves a restored foreign entry.
	base := test_cellar(t, "link-stranded-remove-claim")
	defer os.remove_all(base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	mkdir_p(t, fmt.tprintf("%s/prefix/bin", base))
	foreign_target := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	write_test_file(t, foreign_target, "bar tool")
	own_target := fmt.tprintf("%s/Cellar/app/1.0/bin/tool", base)
	write_test_file(t, own_target, "app tool")
	dst := fmt.tprintf("%s/prefix/bin/tool", base)
	dead_pid := dead_claim_pid()
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)

	// Stranded foreign removal claim, destination absent:
	// restored, not linked over.
	stranded := fmt.tprintf("%s/prefix/bin/.ubrew-remove-%d-1-tool", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	complete, removed := recover_absent_link_destination(&index, dst, formula_dir, "", "", "")
	testing.expect(t, complete, "absent link destination removal recovery complete")
	testing.expect_value(t, removed, 0)
	target, terr := os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded foreign removal entry restored")
	testing.expect(t, !os.exists(stranded), "stranded foreign removal claim consumed")
	_ = os.remove(dst)

	// Stranded replaceable removal claim: deleted, destination
	// stays absent for linking.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	stranded = fmt.tprintf("%s/prefix/bin/.ubrew-remove-%d-2-tool", base, dead_pid)
	_ = os.symlink(own_target, stranded)
	complete, removed = recover_absent_link_destination(&index, dst, formula_dir, "", "", "")
	testing.expect(t, complete, "replaceable removal recovery complete")
	testing.expect_value(t, removed, 1)
	testing.expect(t, !os.exists(stranded), "stranded replaceable removal claim removed")
	testing.expect(t, !os.exists(dst), "destination absent for linking")

	// Active removal claim holding a foreign entry: linking
	// must not clear over it while the claimer may restore it.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	active := fmt.tprintf("%s/prefix/bin/.ubrew-remove-%d-3-tool", base, os.get_pid())
	_ = os.symlink(foreign_target, active)
	result, _ := claim_replaceable_link(dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Failed)
	testing.expect(t, !os.exists(dst), "destination not cleared over active removal claim")
	target, terr = os.read_link(active, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "active removal claim untouched")
	_ = os.remove(active)

	// claim_replaceable_link clears the replaceable destination
	// but a stranded foreign removal entry is restored into it:
	// preserved, not cleared for linking over.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	_ = os.symlink(own_target, dst)
	stranded = fmt.tprintf("%s/prefix/bin/.ubrew-remove-%d-4-tool", base, dead_pid)
	_ = os.symlink(foreign_target, stranded)
	result, _ = claim_replaceable_link(dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr = os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == foreign_target, "stranded foreign removal entry restored over cleared destination")
}

// rename_no_replace_unsupported_fake simulates a filesystem
// without atomic no-replace rename (ENOSYS/EINVAL/EOPNOTSUPP).
rename_no_replace_unsupported_fake :: proc(src, dst: string) -> platform.Rename_No_Replace_Result {
	return .Unsupported
}

// rename_no_replace_failed_fake simulates a claim failure that is
// not an unsupported primitive (e.g. a permission error).
rename_no_replace_failed_fake :: proc(src, dst: string) -> platform.Rename_No_Replace_Result {
	return .Failed
}

@(test)
test_claim_fallback_only_on_unsupported :: proc(t: ^testing.T) {
	// Where the filesystem cannot claim atomically, removal and
	// replacement fall back to ownership-verified plain unlink so
	// uninstall is possible at all; the ownership check is still
	// applied, so foreign entries are preserved. Any other claim
	// failure (Failed) must not fall back.
	testing.expect(t, claim_fallback_allowed(.Unsupported), "unsupported primitive may fall back")
	testing.expect(t, !claim_fallback_allowed(.Failed), "other failures must not fall back")
	testing.expect(t, !claim_fallback_allowed(.Exists), "existing claim name must not fall back")
	testing.expect(t, !claim_fallback_allowed(.Ok), "successful claim needs no fallback")

	base := test_cellar(t, "claim-unsupported-fallback")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	formula_dir := fmt.tprintf("%s/Cellar/app/", base)
	mkdir_p(t, fmt.tprintf("%s/bin", keg))
	write_test_file(t, fmt.tprintf("%s/bin/tool", keg), "tool")
	mkdir_p(t, fmt.tprintf("%s/Cellar/bar/1.0/bin", base))
	bar_tool := fmt.tprintf("%s/Cellar/bar/1.0/bin/tool", base)
	write_test_file(t, bar_tool, "bar tool")
	bin_dir := fmt.tprintf("%s/prefix/bin", base)
	mkdir_p(t, bin_dir)
	dst := fmt.tprintf("%s/tool", bin_dir)

	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	index.rename_no_replace = rename_no_replace_unsupported_fake

	// Owned removal succeeds by verified unlink.
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), dst)
	complete, _ := remove_owned_link_matching(dst, keg, "", true, &index)
	testing.expect(t, complete, "owned removal completes without atomic claim")
	testing.expect(t, !os.exists(dst), "owned link removed by fallback")

	// Foreign entry is preserved by the same fallback.
	_ = os.symlink(bar_tool, dst)
	complete, _ = remove_owned_link_matching(dst, keg, "", true, &index)
	testing.expect(t, complete, "foreign preservation completes without atomic claim")
	target, terr := os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "foreign link preserved by fallback")
	_ = os.remove(dst)

	// Replacement clears a replaceable link and preserves a
	// foreign one, both by verified unlink.
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), dst)
	result, _ := claim_replaceable_link(dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Cleared)
	testing.expect(t, !os.exists(dst), "replaceable link cleared by fallback")
	_ = os.symlink(bar_tool, dst)
	result, _ = claim_replaceable_link(dst, formula_dir, "", "", "", &index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Preserved)
	target, terr = os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "foreign link preserved by replacement fallback")
	_ = os.remove(dst)

	// A stranded foreign entry is restored into the absent
	// destination even without no-replace rename. Fresh index:
	// the shared one already scanned bin_dir this pass, and its
	// snapshot rightly does not see claims stranded afterwards.
	stranded_claim_index_destroy(&index)
	stranded_claim_index_init(&index)
	index.rename_no_replace = rename_no_replace_unsupported_fake
	dead_pid := dead_claim_pid()
	stranded := fmt.tprintf("%s/.ubrew-remove-%d-1-tool", bin_dir, dead_pid)
	_ = os.symlink(bar_tool, stranded)
	complete, _ = remove_owned_link_matching(dst, keg, "", true, &index)
	testing.expect(t, complete, "stranded recovery completes without atomic claim")
	target, terr = os.read_link(dst, context.temp_allocator)
	testing.expect(t, terr == nil && target == bar_tool, "stranded entry restored by fallback")
	testing.expect(t, !os.exists(stranded), "stranded claim consumed by fallback")
	_ = os.remove(dst)

	// A non-unsupported claim failure never falls back: the owned
	// link is retained and cleanup reports incomplete.
	failed_index: Stranded_Claim_Index
	stranded_claim_index_init(&failed_index)
	defer stranded_claim_index_destroy(&failed_index)
	failed_index.rename_no_replace = rename_no_replace_failed_fake
	_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), dst)
	complete, _ = remove_owned_link_matching(dst, keg, "", true, &failed_index)
	testing.expect(t, !complete, "failed claim is incomplete, not bypassed")
	testing.expect(t, os.exists(dst), "owned link retained after failed claim")
	result, _ = claim_replaceable_link(dst, formula_dir, "", "", "", &failed_index)
	testing.expect_value(t, result, Claim_Replaceable_Link_Result.Failed)
	testing.expect(t, os.exists(dst), "replaceable link retained after failed claim")
}

@(test)
test_remove_owned_link_normalizes_absolute_targets :: proc(t: ^testing.T) {
	// An absolute target spelling through the owned keg but
	// resolving elsewhere (Cellar/app/1.0/../2.0/...) is foreign:
	// prefix-matching the uncleaned target would claim and delete
	// version 2.0's link during 1.0 cleanup. A dangling target that
	// cleans back inside the keg is still owned.
	base := test_cellar(t, "remove-owned-link-dotdot")
	defer os.remove_all(base)
	keg := fmt.tprintf("%s/Cellar/app/1.0", base)
	mkdir_p(t, keg)
	mkdir_p(t, fmt.tprintf("%s/Cellar/app/2.0/bin", base))
	write_test_file(t, fmt.tprintf("%s/Cellar/app/2.0/bin/app", base), "bin")

	foreign_link := fmt.tprintf("%s/opt-foreign", base)
	_ = os.symlink(fmt.tprintf("%s/Cellar/app/1.0/../2.0/bin/app", base), foreign_link)
	testing.expect(t, !link_points_to_keg(foreign_link, keg), "dotdot target into 2.0 is not owned by 1.0")
	testing.expect(t, remove_owned_link(foreign_link, keg), "foreign dotdot link preserved complete")
	if _, lerr := os.read_link(foreign_link, context.temp_allocator); lerr != nil {
		testing.expect(t, false, "foreign dotdot link still present")
	}

	dangling := fmt.tprintf("%s/opt-dangling", base)
	_ = os.symlink(fmt.tprintf("%s/Cellar/app/2.0/../1.0/bin/app", base), dangling)
	testing.expect(t, link_points_to_keg(dangling, keg), "dangling dotdot target into 1.0 is owned")
	testing.expect(t, remove_owned_link(dangling, keg), "dangling owned link cleanup complete")
	if _, lerr := os.read_link(dangling, context.temp_allocator); lerr == nil {
		testing.expect(t, false, "dangling owned link removed")
	}
}

@(test)
test_cask_metadata_caskfile_exists :: proc(t: ^testing.T) {
	// Font-install rollback keys on this: no caskfile means the
	// partial install is invisible to installed checks and must be
	// removed; a landed caskfile (receipt-only failure) keeps it.
	base := test_cellar(t, "cask-metadata-caskfile")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/font-rolling", base)
	mkdir_p(t, fmt.tprintf("%s/rolling", cask_dir))
	testing.expect(t, !cask_metadata_caskfile_exists(cask_dir, "font-rolling"), "no metadata, no caskfile")
	meta_casks := fmt.tprintf("%s/.metadata/rolling/20260101000000.000/Casks", cask_dir)
	mkdir_p(t, meta_casks)
	testing.expect(t, !cask_metadata_caskfile_exists(cask_dir, "font-rolling"), "empty metadata shell is not a caskfile")
	write_test_file(t, fmt.tprintf("%s/other.json", meta_casks), "{}")
	testing.expect(t, !cask_metadata_caskfile_exists(cask_dir, "font-rolling"), "another cask's caskfile does not count")
	write_test_file(t, fmt.tprintf("%s/font-rolling.json", meta_casks), "{}")
	testing.expect(t, cask_metadata_caskfile_exists(cask_dir, "font-rolling"), "json caskfile counts")
}

@(test)
test_dir_entries_state :: proc(t: ^testing.T) {
	// Font-install rollback removes the whole fonts directory only
	// on a conclusively empty snapshot. An enumeration failure must
	// stay Unknown, not fold into Empty, or a metadata failure on
	// retry could delete a previous install's fonts.
	base := test_cellar(t, "dir-entries-state")
	defer os.remove_all(base)
	fonts_dir := fmt.tprintf("%s/fonts", base)
	testing.expect(t, dir_entries_state(fonts_dir) == .Empty, "missing directory is conclusively empty")

	mkdir_p(t, fonts_dir)
	testing.expect(t, dir_entries_state(fonts_dir) == .Empty, "empty directory is empty")

	write_test_file(t, fmt.tprintf("%s/previous.ttf", fonts_dir), "font")
	testing.expect(t, dir_entries_state(fonts_dir) == .Has_Entries, "directory with a font has entries")

	blocker := fmt.tprintf("%s/blocker", base)
	write_test_file(t, blocker, "file, not a directory")
	testing.expect(t, dir_entries_state(fmt.tprintf("%s/fonts", blocker)) == .Unknown, "uninspectable directory is unknown, not empty")
	testing.expect(t, dir_entries_state(blocker) == .Unknown, "regular file in place of directory is unknown, not empty")
}

@(test)
test_cask_lock_excludes_other_processes :: proc(t: ^testing.T) {
	// Same-token cask installs/removals serialize on the per-cask
	// lock, so a font install's snapshot/rollback cannot delete
	// fonts a concurrent install just copied. fcntl locks are
	// per-process, so exclusion needs a real fork; the child sticks
	// to async-signal-safe calls on a path prepared before the fork.
	base := test_cellar(t, "cask-lock")
	defer os.remove_all(base)
	fd, ok := acquire_cask_lock_at(base, "font-app")
	testing.expect(t, ok, "first cask lock must be acquired")
	if !ok do return
	lock_path := fmt.tprintf("%s/db/locks/cask-font-app.lock", base)
	testing.expect(t, os.exists(lock_path), "cask lock file created under db/locks")

	path_cstr := strings.clone_to_cstring(lock_path, context.temp_allocator)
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
		fl := posix.flock {
			l_start  = 0,
			l_len    = 0,
			l_pid    = 0,
			l_type   = posix.Lock_Type.WRLCK,
			l_whence = c.short(0),
		}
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
	fd2, ok2 := acquire_cask_lock_at(base, "font-app")
	testing.expect(t, ok2, "cask lock must be acquirable after release")
	if ok2 {
		posix.close(fd2)
	}
}

@(test)
test_cask_lock_key_within_name_max :: proc(t: ^testing.T) {
	// A 246-byte token passes cask_token_safe, but cask-<token>.lock
	// is 256 bytes: ENAMETOOLONG at NAME_MAX=255 stopped both install
	// and removal. The key must bound the basename while distinct
	// long tokens sharing a prefix keep distinct locks, and short
	// tokens keep their readable key.
	testing.expect_value(t, cask_lock_key("font-app"), "font-app")
	long_a := strings.repeat("a", 246, context.temp_allocator)
	long_b := strings.concatenate({strings.repeat("a", 245, context.temp_allocator), "b"}, context.temp_allocator)
	ka := cask_lock_key(long_a)
	kb := cask_lock_key(long_b)
	testing.expect(t, ka != kb, "distinct long tokens must not share a cask lock")
	testing.expect(t, len("cask-") + len(ka) + len(".lock") <= 255, "cask lock basename within NAME_MAX")
	// The lock is actually acquirable for the 246-byte token.
	base := test_cellar(t, "cask-lock-long")
	defer os.remove_all(base)
	fd, ok := acquire_cask_lock_at(base, long_a)
	testing.expect(t, ok, "cask lock for 246-byte token must be acquired")
	if ok {
		posix.close(fd)
	}
}

@(test)
test_linked_keg_record_state_at :: proc(t: ^testing.T) {
	// An unreadable or non-symlink linked record is not absent:
	// repair must preserve external state and keep unknown state
	// pending instead of deleting or replacing the entry.
	base := test_cellar(t, "linked-record-state")
	defer os.remove_all(base)
	record := fmt.tprintf("%s/linked-app", base)
	ver, state := linked_keg_record_state_at(record)
	testing.expect(t, ver == "" && state == .Absent, "missing record is absent")

	_ = os.symlink(fmt.tprintf("%s/Cellar/app/1.0", base), record)
	ver, state = linked_keg_record_state_at(record)
	testing.expect(t, ver == "1.0" && state == .Symlink, "dangling symlink record version known")
	_ = os.remove(record)

	write_test_file(t, record, "not a symlink")
	ver, state = linked_keg_record_state_at(record)
	testing.expect(t, ver == "" && state == .External, "regular file record is external state")

	blocker := fmt.tprintf("%s/blocker", base)
	write_test_file(t, blocker, "file, not a directory")
	ver, state = linked_keg_record_state_at(fmt.tprintf("%s/app", blocker))
	testing.expect(t, ver == "" && state == .Unknown, "uninspectable record is unknown, not absent")
}

@(test)
test_remove_cask_artifact_propagates_failures :: proc(t: ^testing.T) {
	base := test_cellar(t, "artifact-removal")
	defer os.remove_all(base)
	// Confirmed absence is success: already-gone artifacts must not
	// block uninstall.
	testing.expect(t, remove_cask_artifact(fmt.tprintf("%s/missing", base)), "missing artifact counts as removed")
	// A regular file (e.g. a BIN_DIR symlink target entry) removes.
	file_path := fmt.tprintf("%s/tool", base)
	_ = os.write_entire_file_from_string(file_path, "x")
	testing.expect(t, remove_cask_artifact(file_path), "file artifact removed")
	testing.expect(t, !os.exists(file_path), "file artifact gone")
	// A non-empty directory removed as a file fails and is reported,
	// so remove_cask can stop before deleting the Caskroom entry.
	dir_path := fmt.tprintf("%s/tree", base)
	mkdir_p(t, dir_path)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/inner", dir_path), "x")
	testing.expect(t, !remove_cask_artifact(dir_path), "non-empty dir as file removal fails")
	testing.expect(t, os.is_dir(dir_path), "failed artifact remains for retry")
	testing.expect(t, remove_cask_artifact(dir_path, true), "tree artifact removed with all=true")
	// A parent directory replaced by a regular file: the artifact
	// under it cannot exist (removal fails ENOTDIR, not Not_Exist),
	// so it counts as absent and the replacement file is preserved.
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "replacement")
	testing.expect(t, remove_cask_artifact(fmt.tprintf("%s/tool", blocker)), "artifact under non-directory parent counts as absent")
	testing.expect(t, remove_cask_artifact(fmt.tprintf("%s/sub/tool", blocker), true), "tree artifact under non-directory parent counts as absent")
	testing.expect(t, os.is_file(blocker), "replacement parent file preserved")
}

@(test)
test_remove_owned_cask_links_sweeps_only_owned :: proc(t: ^testing.T) {
	// Stale links from an older installed version (tool-old)
	// are swept by proven ownership; another cask's link and a
	// regular file in the same bin dir are preserved.
	base := test_cellar(t, "cask-link-sweep")
	defer os.remove_all(base)
	bin_dir := fmt.tprintf("%s/bin", base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, bin_dir)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/Caskroom/other/1.0", base))
	write_test_file(t, fmt.tprintf("%s/1.0/tool-old", cask_dir), "old")
	write_test_file(t, fmt.tprintf("%s/Caskroom/other/1.0/tool", base), "other")
	_ = os.symlink(fmt.tprintf("%s/1.0/tool-old", cask_dir), fmt.tprintf("%s/tool-old", bin_dir))
	_ = os.symlink(fmt.tprintf("%s/1.0/gone", cask_dir), fmt.tprintf("%s/dangling", bin_dir))
	_ = os.symlink(fmt.tprintf("%s/Caskroom/other/1.0/tool", base), fmt.tprintf("%s/other-tool", bin_dir))
	write_test_file(t, fmt.tprintf("%s/mine", bin_dir), "mine")

	testing.expect(t, remove_owned_cask_links(bin_dir, cask_dir), "sweep succeeds")
	testing.expect(t, !os.exists(fmt.tprintf("%s/tool-old", bin_dir)), "stale owned link swept")
	_, dangling_err := os.read_link(fmt.tprintf("%s/dangling", bin_dir), context.temp_allocator)
	testing.expect(t, dangling_err != nil, "dangling owned link swept")
	testing.expect(t, os.exists(fmt.tprintf("%s/other-tool", bin_dir)), "foreign link preserved")
	testing.expect(t, os.is_file(fmt.tprintf("%s/mine", bin_dir)), "regular file preserved")
	testing.expect(t, remove_owned_cask_links(fmt.tprintf("%s/absent", base), cask_dir), "missing bin dir is success")
}

@(test)
test_cask_artifact_manifest_read_and_remove :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-manifest")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/.metadata", cask_dir))
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", cask_dir)

	// Legacy receipt: no manifest.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)
	_, state := read_cask_artifact_manifest(cask_dir)
	testing.expect_value(t, state, Cask_Artifact_Manifest_State.Absent)

	// Present manifest round-trips and removes its records.
	stale_copy := fmt.tprintf("%s/share/tool-old.desktop", base)
	mkdir_p(t, fmt.tprintf("%s/share", base))
	write_test_file(t, stale_copy, "[Desktop Entry]\n")
	stale_tree := fmt.tprintf("%s/share/app-data", base)
	mkdir_p(t, stale_tree)
	write_test_file(t, fmt.tprintf("%s/data", stale_tree), "x")
	copy_digest, copy_digest_ok := cask_artifact_digest(stale_copy, false)
	tree_digest, tree_digest_ok := cask_artifact_digest(stale_tree, true)
	testing.expect(t, copy_digest_ok && tree_digest_ok, "artifact digests computed")
	manifest := fmt.tprintf(
		`{{"ubrew_artifacts":[{{"path":%q,"digest":%q}},{{"path":%q,"tree":true,"digest":%q}}]}}`,
		stale_copy, copy_digest, stale_tree, tree_digest,
	)
	_ = os.write_entire_file_from_string(receipt, manifest)
	records, state2 := read_cask_artifact_manifest(cask_dir)
	testing.expect_value(t, state2, Cask_Artifact_Manifest_State.Present)
	testing.expect_value(t, len(records), 2)
	// Disposable MIME root: removing the .desktop record must
	// never read or rewrite the developer's real HOME/XDG
	// mimeapps.list.
	mime_dir := fmt.tprintf("%s/mime-config", base)
	mkdir_p(t, mime_dir)
	mimeapps := fmt.tprintf("%s/mimeapps.list", mime_dir)
	write_test_file(t, mimeapps, "[Default Applications]\ntext/plain=tool-old.desktop;other.desktop;\n")
	ok, removed_desktop := remove_cask_artifact_records(records, cask_dir, nil, []string{mime_dir})
	testing.expect(t, ok && removed_desktop, "manifest records removed")
	testing.expect(t, !os.exists(stale_copy), "stale copy removed")
	testing.expect(t, !os.exists(stale_tree), "stale tree removed")
	mime_data, mime_err := os.read_entire_file(mimeapps, context.temp_allocator)
	testing.expect(t, mime_err == nil, "read seeded mimeapps.list")
	if mime_err == nil {
		defer delete(mime_data, context.temp_allocator)
		testing.expect(t, !strings.contains(string(mime_data), "tool-old.desktop"), "removed desktop association cleared")
		testing.expect(t, strings.contains(string(mime_data), "other.desktop"), "unrelated association preserved")
	}

	// Malformed manifests are refused, not guessed at.
	bad_manifests := []string{
		`{"ubrew_artifacts":"tool-old"}`,
		`{"ubrew_artifacts":[{"path":"relative/tool"}]}`,
		`{"ubrew_artifacts":[{"path":"/"}]}`,
		`{"ubrew_artifacts":[{"path":"/tmp/../etc/tool"}]}`,
	}
	for bad in bad_manifests {
		_ = os.write_entire_file_from_string(receipt, bad)
		_, bad_state := read_cask_artifact_manifest(cask_dir)
		testing.expect_value(t, bad_state, Cask_Artifact_Manifest_State.Malformed)
	}
}

// A copied artifact another cask replaced (same path, new
// content) survives manifest removal; the unchanged recorded
// copy is removed; a legacy record without a digest preserves
// its destination instead of deleting unproven ownership.
@(test)
test_cask_artifact_manifest_copied_identity :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-manifest-identity")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/.metadata", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/share", base))

	replaced := fmt.tprintf("%s/share/helper.desktop", base)
	write_test_file(t, replaced, "app-a")
	replaced_digest, digest_ok := cask_artifact_digest(replaced, false)
	testing.expect(t, digest_ok, "digest of recorded copy")
	write_test_file(t, replaced, "app-b-replacement")

	unchanged := fmt.tprintf("%s/share/unchanged.desktop", base)
	write_test_file(t, unchanged, "app-a")
	unchanged_digest, _ := cask_artifact_digest(unchanged, false)

	legacy := fmt.tprintf("%s/share/legacy.desktop", base)
	write_test_file(t, legacy, "legacy")

	records := []Cask_Artifact_Record{
		{path = replaced, digest = replaced_digest},
		{path = unchanged, digest = unchanged_digest},
		{path = legacy},
	}
	// Disposable MIME root: removing unchanged.desktop must
	// never clear associations from the developer's real
	// HOME/XDG mimeapps.list.
	mime_dir := fmt.tprintf("%s/mime-config", base)
	mkdir_p(t, mime_dir)
	ok, _ := remove_cask_artifact_records(records, cask_dir, nil, []string{mime_dir})
	testing.expect(t, ok, "manifest identity removal completes")
	testing.expect(t, os.is_file(replaced), "another cask's replacement copy preserved")
	testing.expect(t, !os.exists(unchanged), "unchanged recorded copy removed")
	testing.expect(t, os.is_file(legacy), "legacy record without identity preserved")
}

// A copied artifact claimed for removal by a process that died
// while digesting it: the destination is absent and the tree is
// hidden under its claim name beside a generic artifact (outside
// BIN_DIR). Retry must recover the claim by digest instead of
// accepting absence and stranding the hidden tree; a claim with
// different content is restored and preserved.
@(test)
test_cask_artifact_manifest_recovers_stranded_copied_claim :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-manifest-stranded-claim")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/.metadata", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/share", base))
	dead_pid := dead_claim_pid()

	tree := fmt.tprintf("%s/share/app-data", base)
	mkdir_p(t, tree)
	write_test_file(t, fmt.tprintf("%s/data", tree), "x")
	tree_digest, digest_ok := cask_artifact_digest(tree, true)
	testing.expect(t, digest_ok, "digest of recorded tree")
	claim := fmt.tprintf("%s/share/.ubrew-remove-%d-1-app-data", base, dead_pid)
	testing.expect(t, os.rename(tree, claim) == nil, "strand claimed tree")
	records := []Cask_Artifact_Record{{path = tree, tree = true, digest = tree_digest}}
	ok, _ := remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, ok, "stranded copied claim removal completes")
	testing.expect(t, !os.exists(claim), "matching stranded claim deleted")
	testing.expect(t, !os.exists(tree), "destination stays absent")

	foreign_path := fmt.tprintf("%s/share/helper", base)
	write_test_file(t, foreign_path, "app-a")
	foreign_digest, _ := cask_artifact_digest(foreign_path, false)
	foreign_claim := fmt.tprintf("%s/share/.ubrew-remove-%d-2-helper", base, dead_pid)
	write_test_file(t, foreign_claim, "someone else")
	_ = os.remove(foreign_path)
	records = []Cask_Artifact_Record{{path = foreign_path, digest = foreign_digest}}
	ok, _ = remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, ok, "foreign_path stranded claim removal completes")
	testing.expect(t, os.is_file(foreign_path), "foreign_path claimed entry restored")
	testing.expect(t, !os.exists(foreign_claim), "foreign_path claim consumed")

	// Destination recreated after the claim was stranded: the
	// matching hidden claim is still settled and the
	// replacement preserved, instead of the recreated path
	// skipping recovery and stranding the claim.
	recreated := fmt.tprintf("%s/share/recreated", base)
	write_test_file(t, recreated, "app-a")
	recreated_digest, _ := cask_artifact_digest(recreated, false)
	recreated_claim := fmt.tprintf("%s/share/.ubrew-remove-%d-3-recreated", base, dead_pid)
	testing.expect(t, os.rename(recreated, recreated_claim) == nil, "strand recreated claim")
	write_test_file(t, recreated, "user replacement")
	records = []Cask_Artifact_Record{{path = recreated, digest = recreated_digest}}
	ok, _ = remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, ok, "recreated destination claim recovery completes")
	testing.expect(t, !os.exists(recreated_claim), "matching claim beside replacement deleted")
	recreated_data, recreated_err := os.read_entire_file(recreated, context.temp_allocator)
	testing.expect(t, recreated_err == nil && string(recreated_data) == "user replacement", "replacement preserved")
	if recreated_err == nil {
		delete(recreated_data, context.temp_allocator)
	}

	// A foreign claim blocked by the replacement cannot be
	// settled: removal stays incomplete (receipt retained)
	// and both entries survive.
	blocked := fmt.tprintf("%s/share/blocked", base)
	write_test_file(t, blocked, "app-a")
	blocked_digest, _ := cask_artifact_digest(blocked, false)
	blocked_claim := fmt.tprintf("%s/share/.ubrew-remove-%d-4-blocked", base, dead_pid)
	write_test_file(t, blocked_claim, "someone else")
	write_test_file(t, blocked, "user replacement")
	records = []Cask_Artifact_Record{{path = blocked, digest = blocked_digest}}
	ok, _ = remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, !ok, "foreign claim blocked by replacement stays incomplete")
	testing.expect(t, os.is_file(blocked_claim), "blocked foreign claim retained")
	blocked_data, blocked_err := os.read_entire_file(blocked, context.temp_allocator)
	testing.expect(t, blocked_err == nil && string(blocked_data) == "user replacement", "blocking replacement preserved")
	if blocked_err == nil {
		delete(blocked_data, context.temp_allocator)
	}
}

// A recorded copied file replaced by a directory (and a
// recorded tree replaced by a file) is a foreign replacement
// to preserve, completing removal instead of failing every
// retry on the same entry. The claimed removal re-digests
// what it actually claimed, so a replacement landing between
// the caller's digest check and the delete is restored, not
// deleted.
@(test)
test_cask_artifact_manifest_type_replacement_and_claim :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-manifest-type-replacement")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/.metadata", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/share", base))

	file_now_dir := fmt.tprintf("%s/share/helper", base)
	write_test_file(t, file_now_dir, "app-a")
	file_digest, _ := cask_artifact_digest(file_now_dir, false)
	_ = os.remove(file_now_dir)
	mkdir_p(t, file_now_dir)
	write_test_file(t, fmt.tprintf("%s/user-data", file_now_dir), "mine")

	tree_now_file := fmt.tprintf("%s/share/app-data", base)
	mkdir_p(t, tree_now_file)
	write_test_file(t, fmt.tprintf("%s/data", tree_now_file), "x")
	tree_digest, _ := cask_artifact_digest(tree_now_file, true)
	_ = os.remove_all(tree_now_file)
	write_test_file(t, tree_now_file, "user file")

	records := []Cask_Artifact_Record{
		{path = file_now_dir, digest = file_digest},
		{path = tree_now_file, tree = true, digest = tree_digest},
	}
	ok, _ := remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, ok, "type replacements complete manifest removal")
	testing.expect(t, os.is_file(fmt.tprintf("%s/user-data", file_now_dir)), "replacement directory preserved")
	testing.expect(t, os.is_file(tree_now_file), "replacement file preserved")

	// Claimed removal with content replaced after the digest
	// check: the claimed entry is re-digested and restored.
	raced := fmt.tprintf("%s/share/raced", base)
	write_test_file(t, raced, "app-a")
	raced_digest, _ := cask_artifact_digest(raced, false)
	write_test_file(t, raced, "app-b-new-copy")
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	testing.expect(t, remove_copied_cask_artifact_claimed(
		Cask_Artifact_Record{path = raced, digest = raced_digest}, &index),
		"claimed removal of replacement completes")
	raced_data, raced_err := os.read_entire_file(raced, context.temp_allocator)
	testing.expect(t, raced_err == nil && string(raced_data) == "app-b-new-copy",
		"another cask's newly copied file restored, not deleted")
	if raced_err == nil {
		delete(raced_data, context.temp_allocator)
	}

	// Claimed removal of the exact recorded content deletes it.
	write_test_file(t, raced, "app-a")
	testing.expect(t, remove_copied_cask_artifact_claimed(
		Cask_Artifact_Record{path = raced, digest = raced_digest}, &index),
		"claimed removal of recorded copy completes")
	testing.expect(t, !os.exists(raced), "recorded copy deleted through claim")
}

// A generic directory artifact must not copy into a
// populated destination and record the user's files as owned:
// only an absent/empty destination, or a tree a prior manifest
// proves is this cask's own exact content, is cleared.
@(test)
test_generic_dir_destination_prepare :: proc(t: ^testing.T) {
	base := test_cellar(t, "generic-dir-destination")
	defer os.remove_all(base)
	dest := fmt.tprintf("%s/config/app", base)
	mkdir_p(t, dest)
	write_test_file(t, fmt.tprintf("%s/user-settings", dest), "mine")
	testing.expect(t, !generic_dir_destination_prepare(dest, nil),
		"populated foreign destination refused")
	testing.expect(t, os.is_file(fmt.tprintf("%s/user-settings", dest)),
		"user files preserved on refusal")

	// Proven own tree (prior manifest digest matches): cleared.
	digest, digest_ok := cask_artifact_digest(dest, true)
	testing.expect(t, digest_ok, "digest of existing tree")
	prior := []Cask_Artifact_Record{{path = normalize_cask_artifact_path(dest), tree = true, digest = digest}}
	testing.expect(t, generic_dir_destination_prepare(dest, prior),
		"proven own tree cleared for reinstall")
	testing.expect(t, !os.exists(dest), "own tree removed before copy")

	// Changed since the record: no longer proven, refused.
	mkdir_p(t, dest)
	write_test_file(t, fmt.tprintf("%s/user-settings", dest), "changed")
	testing.expect(t, !generic_dir_destination_prepare(dest, prior),
		"changed tree refused despite prior record")
	testing.expect(t, os.is_file(fmt.tprintf("%s/user-settings", dest)),
		"changed tree preserved")

	// Empty directory and absent destination are ready; a
	// regular file in the way is refused.
	empty := fmt.tprintf("%s/empty", base)
	mkdir_p(t, empty)
	testing.expect(t, generic_dir_destination_prepare(empty, nil), "empty destination ready")
	testing.expect(t, !os.exists(empty), "empty destination removed so copy lands at target")
	testing.expect(t, generic_dir_destination_prepare(fmt.tprintf("%s/absent", base), nil),
		"absent destination ready")
	file_dest := fmt.tprintf("%s/a-file", base)
	write_test_file(t, file_dest, "x")
	testing.expect(t, !generic_dir_destination_prepare(file_dest, nil),
		"file destination refused")
	testing.expect(t, os.is_file(file_dest), "file destination preserved")
	testing.expect(t, !generic_dir_destination_prepare("/usr/local/", nil),
		"protected normalized directory refused even before absent/empty check")

	// Trailing-slash spelling computes the claim beside the normalized
	// destination rather than inside the directory being renamed.
	_ = os.remove_all(dest)
	mkdir_p(t, dest)
	write_test_file(t, fmt.tprintf("%s/user-settings", dest), "mine")
	testing.expect(t, generic_dir_destination_prepare(fmt.tprintf("%s/", dest), prior),
		"trailing-slash proven own tree cleared for reinstall")
	testing.expect(t, !os.exists(dest), "trailing-slash own tree removed before copy")

	// Stranded .ubrew-remove- claim with matching partial-removal metadata
	// is settled before accepting an absent destination.
	dead_pid := dead_claim_pid()
	claim_dir := fmt.tprintf("%s/config", base)
	claim_path := fmt.tprintf("%s/.ubrew-remove-%d-1", claim_dir, dead_pid)
	mkdir_p(t, claim_path)
	write_test_file(t, fmt.tprintf("%s/user-settings", claim_path), "mine")
	testing.expect(t, write_claim_metadata(fmt.tprintf("%s%s", claim_path, CLAIM_METADATA_SUFFIX), claim_dir, "app") == nil,
		"seed base claim metadata")
	partial_meta, partial_ok := write_partial_claim_metadata(claim_path, "app", digest, digest)
	testing.expect(t, partial_ok, "seed partial claim metadata")
	testing.expect(t, generic_dir_destination_prepare(dest, prior),
		"stranded matching claim settled before accepting absent destination")
	testing.expect(t, !os.exists(claim_path), "stranded claim tree removed")
	testing.expect(t, !os.exists(partial_meta), "partial claim metadata removed")

	// Ambiguous empty-remainder partial claim keeps destination refused.
	ambig_path := fmt.tprintf("%s/.ubrew-remove-%d-2", claim_dir, dead_pid)
	mkdir_p(t, ambig_path)
	write_test_file(t, fmt.tprintf("%s/user-settings", ambig_path), "changed")
	testing.expect(t, write_claim_metadata(fmt.tprintf("%s%s", ambig_path, CLAIM_METADATA_SUFFIX), claim_dir, "app") == nil,
		"seed ambiguous claim metadata")
	ambig_meta, ambig_ok := write_partial_claim_metadata(ambig_path, "app", digest, "")
	testing.expect(t, ambig_ok, "seed ambiguous empty-remainder metadata")
	testing.expect(t, !generic_dir_destination_prepare(dest, prior),
		"ambiguous empty-remainder claim blocks reinstall")
	testing.expect(t, os.is_dir(ambig_path), "ambiguous claim retained")
	testing.expect(t, os.exists(ambig_meta), "ambiguous metadata retained")
	_ = os.remove_all(ambig_path)
	_ = os.remove(ambig_meta)
	_ = os.remove(fmt.tprintf("%s%s", ambig_path, CLAIM_METADATA_SUFFIX))

	// Verified partial-removal marker (unsupported-claim fallback) resumes
	// removal under the lock; ambiguous or changed trees stay refused.
	mkdir_p(t, dest)
	write_test_file(t, fmt.tprintf("%s/user-settings", dest), "mine")
	testing.expect(t, write_partial_remove_marker(dest, digest, digest), "seed verified partial-remove marker")
	testing.expect(t, generic_dir_destination_prepare(dest, prior), "verified partial removal resumed")
	testing.expect(t, !os.exists(dest), "partial-remove tree deleted")
	_, _, still_marked := read_partial_remove_marker(dest)
	testing.expect(t, !still_marked, "partial-remove marker cleared")

	mkdir_p(t, dest)
	write_test_file(t, fmt.tprintf("%s/user-settings", dest), "changed")
	testing.expect(t, write_partial_remove_marker(dest, digest, ""), "seed ambiguous partial-remove marker")
	testing.expect(t, !generic_dir_destination_prepare(dest, prior), "ambiguous partial-remove marker refused")
	testing.expect(t, os.is_dir(dest), "ambiguous partial-remove tree preserved")
	_ = remove_partial_remove_marker(dest)
}

// An interrupted sweep's stranded claim hiding a competitor's
// link (original destination absent) is recovered through its
// original destination by the next sweep, encoded and
// metadata-backed alike, instead of reporting success with
// the link still hidden under its claim name.
@(test)
test_remove_owned_cask_links_recovers_stranded_claims :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-claim-sweep")
	defer os.remove_all(base)
	bin_dir := fmt.tprintf("%s/bin", base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, bin_dir)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/Caskroom/other/1.0", base))
	write_test_file(t, fmt.tprintf("%s/Caskroom/other/1.0/tool-old", base), "other")
	// Encoded claim, dead claimer PID, foreign target.
	dead_pid := dead_claim_pid()
	_ = os.symlink(
		fmt.tprintf("%s/Caskroom/other/1.0/tool-old", base),
		fmt.tprintf("%s/.ubrew-remove-%d-1-tool-old", bin_dir, dead_pid),
	)
	testing.expect(t, remove_owned_cask_links(bin_dir, cask_dir), "sweep recovers encoded claim")
	testing.expect(t, os.exists(fmt.tprintf("%s/tool-old", bin_dir)), "competitor link restored to original destination")
	// Metadata-backed claim for a long basename.
	long_base := "tool-with-a-very-long-name-that-needs-metadata"
	write_test_file(t, fmt.tprintf("%s/Caskroom/other/1.0/%s", base, long_base), "other")
	stem := fmt.tprintf(".ubrew-remove-%d-2", dead_pid)
	_ = os.symlink(
		fmt.tprintf("%s/Caskroom/other/1.0/%s", base, long_base),
		fmt.tprintf("%s/%s", bin_dir, stem),
	)
	testing.expect(t, write_claim_metadata(fmt.tprintf("%s/%s%s", bin_dir, stem, CLAIM_METADATA_SUFFIX), bin_dir, long_base) == nil, "seed claim metadata")
	testing.expect(t, remove_owned_cask_links(bin_dir, cask_dir), "sweep recovers metadata claim")
	testing.expect(t, os.exists(fmt.tprintf("%s/%s", bin_dir, long_base)), "metadata claim restored to original destination")
}

// A v2 partial-removal claim under BIN_DIR is a copied tree's
// remainder: the link sweep must not settle it as a foreign
// symlink claim (restoring the remainder and deleting the v2
// metadata that ties it to the manifest digest), or the next
// manifest pass preserves the remainder as foreign and drops
// the receipt. Copied-artifact recovery settles it instead.
@(test)
test_remove_owned_cask_links_preserves_v2_copied_claim :: proc(t: ^testing.T) {
	base := test_cellar(t, "cask-v2-claim-sweep")
	defer os.remove_all(base)
	bin_dir := fmt.tprintf("%s/bin", base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, bin_dir)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	claim_path := fmt.tprintf("%s/.ubrew-remove-%d-1-tool-tree", bin_dir, dead_claim_pid())
	mkdir_p(t, claim_path)
	write_test_file(t, fmt.tprintf("%s/kept.txt", claim_path), "remainder")
	digest, digest_ok := cask_artifact_digest(claim_path, true)
	testing.expect(t, digest_ok, "remainder digest computed")
	meta_path, meta_ok := write_partial_claim_metadata(claim_path, "tool-tree", digest, digest)
	testing.expect(t, meta_ok, "v2 claim metadata written")
	testing.expect(t, !remove_owned_cask_links(bin_dir, cask_dir), "sweep leaves v2 copied claim pending")
	testing.expect(t, os.is_dir(claim_path), "v2 claim remainder not restored by sweep")
	testing.expect(t, os.exists(meta_path), "v2 claim metadata preserved by sweep")
	testing.expect(t, !os.exists(fmt.tprintf("%s/tool-tree", bin_dir)), "destination stays absent after sweep")
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	record := Cask_Artifact_Record{path = fmt.tprintf("%s/tool-tree", bin_dir), tree = true, digest = digest}
	testing.expect(t, recover_copied_artifact_claims(&index, record), "copied recovery settles v2 claim")
	testing.expect(t, !os.exists(claim_path), "v2 claim remainder removed by copied recovery")
	testing.expect(t, !os.exists(meta_path), "v2 claim metadata retired by copied recovery")
}

@(test)
test_cask_artifact_manifest_unclean_and_symlink_records :: proc(t: ^testing.T) {
	// A trailing-slash UBREW_BIN recorded //tool: the reader
	// accepts the safely-normalized record (no ".." traversal)
	// instead of rejecting its own receipt forever, and the
	// producer now records clean absolute paths. A symlink
	// record whose destination another cask has replaced is
	// preserved; an owned symlink record is removed.
	base := test_cellar(t, "cask-manifest-unclean")
	defer os.remove_all(base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/.metadata", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/Caskroom/other/1.0", base))
	mkdir_p(t, fmt.tprintf("%s/bin", base))
	write_test_file(t, fmt.tprintf("%s/1.0/tool", cask_dir), "tool")
	write_test_file(t, fmt.tprintf("%s/Caskroom/other/1.0/tool", base), "other")
	owned_link := fmt.tprintf("%s/bin/tool", base)
	foreign_link := fmt.tprintf("%s/bin/tool-old", base)
	_ = os.symlink(fmt.tprintf("%s/1.0/tool", cask_dir), owned_link)
	_ = os.symlink(fmt.tprintf("%s/Caskroom/other/1.0/tool", base), foreign_link)
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", cask_dir)
	manifest := fmt.tprintf(
		`{{"ubrew_artifacts":[{{"path":%q,"symlink":true}},{{"path":%q,"symlink":true}}]}}`,
		fmt.tprintf("%s/bin//tool", base), foreign_link,
	)
	_ = os.write_entire_file_from_string(receipt, manifest)
	records, state := read_cask_artifact_manifest(cask_dir)
	testing.expect_value(t, state, Cask_Artifact_Manifest_State.Present)
	testing.expect_value(t, len(records), 2)
	if len(records) == 2 {
		testing.expect_value(t, records[0].path, owned_link)
		testing.expect(t, records[0].symlink, "symlink record round-trips")
	}
	ok, _ := remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, ok, "manifest removal succeeds")
	_, owned_err := os.read_link(owned_link, context.temp_allocator)
	testing.expect(t, owned_err != nil, "owned symlink record removed")
	testing.expect(t, os.exists(foreign_link), "another cask's replacement link preserved")

	// A stale .desktop record whose destination another cask
	// has replaced keeps both the foreign link and its MIME
	// associations: clearing is deferred until cleanup proves
	// this installation's desktop artifact was removed.
	foreign_desktop := fmt.tprintf("%s/share/tool-old.desktop", base)
	mkdir_p(t, fmt.tprintf("%s/share", base))
	write_test_file(t, fmt.tprintf("%s/Caskroom/other/1.0/tool-old.desktop", base), "[Desktop Entry]\n")
	_ = os.symlink(fmt.tprintf("%s/Caskroom/other/1.0/tool-old.desktop", base), foreign_desktop)
	mime_dir := fmt.tprintf("%s/mime-config", base)
	mkdir_p(t, mime_dir)
	mimeapps := fmt.tprintf("%s/mimeapps.list", mime_dir)
	write_test_file(t, mimeapps, "[Default Applications]\ntext/plain=tool-old.desktop;\n")
	desktop_records := []Cask_Artifact_Record{{path = foreign_desktop, symlink = true}}
	desktop_ok, desktop_removed := remove_cask_artifact_records(desktop_records, cask_dir, nil, []string{mime_dir})
	testing.expect(t, desktop_ok, "foreign desktop record cleanup succeeds")
	testing.expect(t, !desktop_removed, "preserved foreign desktop not reported removed")
	testing.expect(t, os.exists(foreign_desktop), "foreign desktop link preserved")
	mime_data, mime_err := os.read_entire_file(mimeapps, context.temp_allocator)
	testing.expect(t, mime_err == nil, "read seeded mimeapps.list")
	if mime_err == nil {
		defer delete(mime_data, context.temp_allocator)
		testing.expect(t, strings.contains(string(mime_data), "tool-old.desktop"), "foreign desktop association preserved")
	}

	// Traversal stays malformed however it cleans.
	_ = os.write_entire_file_from_string(receipt, fmt.tprintf(`{{"ubrew_artifacts":[{{"path":%q}}]}}`, fmt.tprintf("%s/bin/../etc/tool", base)))
	_, bad_state := read_cask_artifact_manifest(cask_dir)
	testing.expect_value(t, bad_state, Cask_Artifact_Manifest_State.Malformed)

	// The producer records clean absolute paths, with the
	// parent directory resolved physically (the leaf link
	// itself never resolves).
	new_records := make([dynamic]Cask_Artifact_Record, 0, 2, context.temp_allocator)
	record_cask_artifact(&new_records, fmt.tprintf("%s/bin//tool", base), symlink = true)
	testing.expect_value(t, len(new_records), 1)
	if len(new_records) == 1 {
		testing.expect_value(t, new_records[0].path,
			fmt.tprintf("%s/tool", claim_dir_identity(fmt.tprintf("%s/bin", base))))
		testing.expect(t, new_records[0].symlink, "producer marks symlink records")
	}
	// `..` after a symlinked parent component records the file
	// the install actually wrote (real/bin/tool), not the
	// lexically collapsed bin/tool under base.
	mkdir_p(t, fmt.tprintf("%s/real/sub", base))
	mkdir_p(t, fmt.tprintf("%s/real/bin", base))
	_ = os.symlink(fmt.tprintf("%s/real/sub", base), fmt.tprintf("%s/alias", base))
	fallback_records := make([dynamic]Cask_Artifact_Record, 0, 1, context.temp_allocator)
	record_cask_artifact(&fallback_records, fmt.tprintf("%s/alias/../bin/tool", base))
	testing.expect_value(t, len(fallback_records), 1)
	if len(fallback_records) == 1 {
		testing.expect_value(t, fallback_records[0].path,
			fmt.tprintf("%s/tool", claim_dir_identity(fmt.tprintf("%s/real/bin", base))))
	}
}

// An unreadable claim publication record is inconclusive, not
// conclusive absence: it may name a claim published after the
// cached scan, and treating it as skippable let recovery reuse
// the stale scan and report complete cleanup while the claim
// still held an owned link. A directory in the registry stands
// in for the unreadable record (its read fails, not Not_Exist).
@(test)
test_registry_unreadable_record_inconclusive :: proc(t: ^testing.T) {
	base := test_cellar(t, "registry-unreadable")
	defer os.remove_all(base)
	dir := fmt.tprintf("%s/bin", base)
	mkdir_p(t, dir)
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	unknown, conclusive := registry_unknown_claim_for(&index, dir, "tool")
	testing.expect(t, !unknown && conclusive, "no registry records is conclusive absence")
	mkdir_p(t, fmt.tprintf("%s/.ubrew-remove-1-1-tool", claim_registry_dir(dir)))
	defer os.remove_all(claim_registry_dir(dir))
	unknown, conclusive = registry_unknown_claim_for(&index, dir, "tool")
	testing.expect(t, !unknown && !conclusive, "unreadable registry record is inconclusive")
}

// BIN_DIR replaced by a regular file: no recorded link can
// exist beneath it, so manifest symlink removal and the bin
// sweep both complete (preserving the replacement file)
// instead of retaining the Caskroom entry on every retry.
@(test)
test_bin_dir_replaced_by_file_cleanup_completes :: proc(t: ^testing.T) {
	base := test_cellar(t, "bin-dir-file")
	defer os.remove_all(base)
	bin_dir := fmt.tprintf("%s/bin", base)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	write_test_file(t, bin_dir, "replacement")
	records := []Cask_Artifact_Record{{path = fmt.tprintf("%s/tool", bin_dir), symlink = true}}
	complete, _ := remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, complete, "manifest link under non-directory bin counts as absent")
	// A copied (non-symlink) record under the same
	// non-directory ancestor likewise completes: recovery
	// cannot enumerate the ancestor, so confirmed absence
	// must be judged before copied-claim recovery.
	copied_records := []Cask_Artifact_Record{{
		path = fmt.tprintf("%s/tool", bin_dir),
		digest = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
	}}
	copied_complete, _ := remove_cask_artifact_records(copied_records, cask_dir)
	testing.expect(t, copied_complete, "copied artifact under non-directory bin counts as absent")
	testing.expect(t, remove_owned_cask_links(bin_dir, cask_dir), "bin sweep over non-directory bin completes")
	testing.expect(t, os.is_file(bin_dir), "replacement bin file preserved")
	// A dangling symlink bin dir likewise holds no links.
	dangling := fmt.tprintf("%s/dangling-bin", base)
	_ = os.symlink(fmt.tprintf("%s/gone", base), dangling)
	testing.expect(t, remove_owned_cask_links(dangling, cask_dir), "bin sweep over dangling symlink bin completes")
}

// A claimed tree removal that fails partway keeps its cleanup
// obligation: the record stays incomplete (receipt retained)
// and a later pass removes the remainder, instead of judging
// the remainder's changed digest a foreign replacement and
// completing over owned files left behind. Root bypasses the
// read-only subdirectory, so there the first pass simply
// completes.
@(test)
test_copied_tree_partial_removal_retries :: proc(t: ^testing.T) {
	base := test_cellar(t, "copied-tree-partial")
	defer os.remove_all(base)
	parent := fmt.tprintf("%s/fonts", base)
	tree := fmt.tprintf("%s/app-fonts", parent)
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	mkdir_p(t, fmt.tprintf("%s/sub", tree))
	write_test_file(t, fmt.tprintf("%s/removable.ttf", tree), "font")
	write_test_file(t, fmt.tprintf("%s/sub/kept.ttf", tree), "font")
	digest, digest_ok := cask_artifact_digest(tree, true)
	testing.expect(t, digest_ok, "tree digest computed")
	records := []Cask_Artifact_Record{{path = tree, tree = true, digest = digest}}
	if posix.getuid() != 0 {
		testing.expect(t, os.chmod(fmt.tprintf("%s/sub", tree), os.perm(0o555)) == nil, "subdirectory made read-only")
	}
	complete, _ := remove_cask_artifact_records(records, cask_dir)
	if posix.getuid() == 0 {
		testing.expect(t, complete, "root removal completes")
		testing.expect(t, !os.exists(tree), "tree removed")
		return
	}
	testing.expect(t, !complete, "partial tree removal stays incomplete")
	// Restore write permission wherever the remainder sits
	// (retained claim beside the destination) and retry: the
	// obligation must remove the remaining owned files.
	infos, err := os.read_directory_by_path(parent, -1, context.allocator)
	testing.expect(t, err == nil, "parent enumerable after partial removal")
	if err == nil {
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			_ = os.chmod(fmt.tprintf("%s/%s/sub", parent, info.name), os.perm(0o755))
			_ = os.chmod(fmt.tprintf("%s/%s", parent, info.name), os.perm(0o755))
		}
	}
	complete, _ = remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, complete, "retry completes partial tree removal")
	remaining, rerr := os.read_directory_by_path(parent, -1, context.allocator)
	testing.expect(t, rerr == nil, "parent enumerable after retry")
	if rerr == nil {
		defer os.file_info_slice_delete(remaining, context.allocator)
		testing.expect_value(t, len(remaining), 0)
	}
}

// The unsupported-claim partial-removal marker round-trips and
// never overwrites a foreign file at the marker name.
@(test)
test_partial_remove_marker_round_trip :: proc(t: ^testing.T) {
	base := test_cellar(t, "partial-marker")
	defer os.remove_all(base)
	path := fmt.tprintf("%s/app-fonts", base)
	record_digest := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	remaining_digest := "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	testing.expect(t, write_partial_remove_marker(path, record_digest, remaining_digest), "marker written")
	got_record, got_remaining, marker_ok := read_partial_remove_marker(path)
	testing.expect(t, marker_ok, "marker readable")
	testing.expect_value(t, got_record, record_digest)
	testing.expect_value(t, got_remaining, remaining_digest)
	testing.expect(t, remove_partial_remove_marker(path), "marker removed")
	_, _, marker_ok = read_partial_remove_marker(path)
	testing.expect(t, !marker_ok, "marker gone")
	write_test_file(t, partial_remove_marker_path(path), "foreign")
	testing.expect(t, !write_partial_remove_marker(path, record_digest, remaining_digest), "foreign marker name not overwritten")
}

// Recovery filenames stay within NAME_MAX for versions that
// fit a keg directory: a 235-byte target version and a
// 238-byte installed version previously overflowed their
// marker names and aborted the install/switch. Short versions
// keep the historical spelling; truncated keys are distinct
// per version and the marker content records the full version
// for readers recovering it from the rack scan.
@(test)
test_recovery_marker_names_bounded :: proc(t: ^testing.T) {
	testing.expect_value(t, target_marker_name("1.2.3"), ".ubrew_target_1.2.3.active")
	testing.expect_value(t, backup_dir_name("1.2.3"), ".ubrew_bak_1.2.3")
	testing.expect_value(t, backup_marker_name("1.2.3"), ".ubrew_bak_1.2.3.active")
	testing.expect_value(t, target_marker_text("4242", "1.2.3"), "4242\n")
	long_target := strings.repeat("a", 235, context.temp_allocator)
	testing.expect(t, len(target_marker_name(long_target)) <= 255, "235-byte target marker within NAME_MAX")
	long_installed := strings.repeat("b", 238, context.temp_allocator)
	testing.expect(t, len(backup_marker_name(long_installed)) <= 255, "238-byte backup marker within NAME_MAX")
	testing.expect(t, len(backup_dir_name(long_installed)) <= 255, "238-byte backup dir within NAME_MAX")
	other := strings.concatenate({strings.repeat("b", 237, context.temp_allocator), "c"}, context.temp_allocator)
	testing.expect(t, backup_dir_name(long_installed) != backup_dir_name(other), "distinct long versions key distinct backups")
	text := backup_marker_text("4242", long_installed)
	testing.expect_value(t, marker_owner_pid(text), "4242")
	testing.expect_value(t, marker_recorded_version(text), long_installed)
	testing.expect_value(t, marker_recorded_version("4242\n"), "")
	// The bounded names are actually creatable.
	base := test_cellar(t, "bounded-markers")
	defer os.remove_all(base)
	testing.expect(t, os.write_entire_file_from_string(
		fmt.tprintf("%s/%s", base, target_marker_name(long_target)), target_marker_text("4242", long_target)) == nil,
		"bounded target marker created")
	testing.expect(t, os.make_directory(fmt.tprintf("%s/%s", base, backup_dir_name(long_installed)), os.perm(0o755)) == nil,
		"bounded backup dir created")
	testing.expect(t, os.write_entire_file_from_string(
		fmt.tprintf("%s/%s", base, backup_marker_name(long_installed)), text) == nil,
		"bounded backup marker created")
}

// A declared-but-unresolved cask checksum fails closed before
// download; only an explicit no_check (or no declaration at
// all) skips verification.
@(test)
test_cask_sha256_unresolved_fails_closed :: proc(t: ^testing.T) {
	testing.expect(t, cask_sha256_unresolved(cask.Cask{sha256_declared = true}), "declared empty sha unresolved")
	testing.expect(t, cask_sha256_unresolved(cask.Cask{sha256_declared = true, sha256 = "not-a-checksum"}), "declared invalid sha unresolved")
	testing.expect(t, !cask_sha256_unresolved(cask.Cask{sha256_declared = true, sha256 = "no_check"}), "explicit no_check skips")
	testing.expect(t, !cask_sha256_unresolved(cask.Cask{sha256_declared = true, sha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}), "valid sha resolves")
	testing.expect(t, !cask_sha256_unresolved(cask.Cask{}), "undeclared sha not gated")
	testing.expect(t, !download_cask_archive(cask.Cask{token = "app", url = "https://example.com/app.tar.gz", sha256_declared = true}, "/nonexistent-dir/app.tar.gz"), "unresolved declared sha stops download")
	// Gate-passing path: a pre-seeded archive whose checksum
	// matches is accepted through download_or_cache (the
	// self-recursive call this replaced never returned).
	base := test_cellar(t, "cask-archive-gate")
	defer os.remove_all(base)
	dl_path := fmt.tprintf("%s/app.tar.gz", base)
	write_test_file(t, dl_path, "abc")
	testing.expect(t, download_cask_archive(cask.Cask{token = "app", url = "https://example.com/app.tar.gz", sha256_declared = true, sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"}, dl_path), "matching pre-seeded archive passes the gate")
}

// An encoded claim name must leave room for its partial-removal
// metadata sibling (`<claim name>.meta`): a 251-255 byte encoded
// name passed the old check, then metadata creation failed with
// ENAMETOOLONG and cleanup restored the remainder as foreign
// content. Such basenames use the bounded metadata-backed form.
@(test)
test_claim_entry_name_reserves_metadata_suffix :: proc(t: ^testing.T) {
	saw_bounded := false
	for base_len in 200 ..= 255 {
		base := strings.repeat("a", base_len, context.temp_allocator)
		name, encoded := claim_entry_name(".ubrew-remove-", fmt.tprintf("/bin/%s", base), 7)
		if encoded {
			testing.expectf(t, len(name) + len(CLAIM_METADATA_SUFFIX) <= 255,
				"encoded claim name leaves room for .meta (%d bytes)", len(name))
		} else {
			saw_bounded = true
			testing.expectf(t, len(name) + len(CLAIM_METADATA_SUFFIX) <= 255,
				"bounded claim name leaves room for .meta (%d bytes)", len(name))
		}
	}
	testing.expect(t, saw_bounded, "near-NAME_MAX basenames use the bounded claim form")
}

// A generic directory recorded before a later artifact copy
// lands inside it must carry the completed tree's digest in
// the receipt, or manifest cleanup preserves the installation
// as changed content. Finalizing recomputes from final
// contents; an uninspectable artifact loses its identity.
@(test)
test_finalize_cask_artifact_digests_after_nested_copy :: proc(t: ^testing.T) {
	base := test_cellar(t, "finalize-digests")
	defer os.remove_all(base)
	tree := fmt.tprintf("%s/app-data", base)
	mkdir_p(t, tree)
	write_test_file(t, fmt.tprintf("%s/first.txt", tree), "first")
	records := make([dynamic]Cask_Artifact_Record, context.temp_allocator)
	record_cask_artifact(&records, tree, true)
	testing.expect_value(t, len(records), 1)
	stale_digest := records[0].digest
	testing.expect(t, len(stale_digest) > 0, "tree digest recorded at copy time")
	// Later artifact copy inside the recorded tree.
	write_test_file(t, fmt.tprintf("%s/second.txt", tree), "second")
	record_cask_artifact(&records, fmt.tprintf("%s/second.txt", tree))
	finalize_cask_artifact_digests(records[:])
	final_digest, digest_ok := cask_artifact_digest(tree, true)
	testing.expect(t, digest_ok, "final tree digest computed")
	testing.expect(t, records[0].digest != stale_digest, "stale tree digest replaced")
	testing.expect_value(t, records[0].digest, final_digest)
	// Manifest cleanup now removes the completed tree.
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	complete, _ := remove_cask_artifact_records(records[:], cask_dir)
	testing.expect(t, complete, "manifest cleanup completes")
	testing.expect(t, !os.exists(tree), "completed tree removed, not preserved as changed")
}

// A reserved partial-removal marker (empty remainder digest,
// written before destructive removal) does not prove ownership
// of a changed tree: it is indistinguishable from a
// replacement populated after the original was deleted and
// before the marker cleared, so cleanup stays pending and
// preserves it. A recorded remainder digest matching the
// current tree does prove ownership and completes.
@(test)
test_partial_remove_marker_reservation_retries_remainder :: proc(t: ^testing.T) {
	base := test_cellar(t, "partial-marker-reserve")
	defer os.remove_all(base)
	tree := fmt.tprintf("%s/app-fonts", base)
	mkdir_p(t, tree)
	write_test_file(t, fmt.tprintf("%s/a.ttf", tree), "a")
	write_test_file(t, fmt.tprintf("%s/b.ttf", tree), "b")
	digest, digest_ok := cask_artifact_digest(tree, true)
	testing.expect(t, digest_ok, "tree digest computed")
	// Simulate the partial removal: one file gone, remainder
	// digest no longer matches the record.
	testing.expect(t, os.remove(fmt.tprintf("%s/a.ttf", tree)) == nil, "partial removal simulated")
	testing.expect(t, write_partial_remove_marker(tree, digest, ""), "reservation marker written")
	got_record, got_remaining, marker_ok := read_partial_remove_marker(tree)
	testing.expect(t, marker_ok && got_record == digest && got_remaining == "", "empty-remainder marker round-trips")
	cask_dir := fmt.tprintf("%s/Caskroom/app", base)
	mkdir_p(t, fmt.tprintf("%s/1.0", cask_dir))
	records := []Cask_Artifact_Record{{path = tree, tree = true, digest = digest}}
	complete, _ := remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, !complete, "unknown remainder keeps cleanup pending")
	testing.expect(t, os.is_file(fmt.tprintf("%s/b.ttf", tree)), "ambiguous tree preserved, not deleted")
	testing.expect(t, os.exists(partial_remove_marker_path(tree)), "marker retained while pending")
	// Confirmed owned remainder: recorded remainder digest
	// matches the current tree.
	remaining_digest, remaining_ok := cask_artifact_digest(tree, true)
	testing.expect(t, remaining_ok, "remainder digest computed")
	testing.expect(t, write_partial_remove_marker(tree, digest, remaining_digest), "confirmed remainder marker written")
	complete, _ = remove_cask_artifact_records(records, cask_dir)
	testing.expect(t, complete, "confirmed remainder removal completes")
	testing.expect(t, !os.exists(tree), "confirmed remainder removed")
	testing.expect(t, !os.exists(partial_remove_marker_path(tree)), "marker retired")
}

// Replacement validation stages the archive before upgrade
// removes the working cask: an archive missing its declared
// binary fails validation, one containing it passes.
@(test)
test_validate_cask_replacement_missing_binary :: proc(t: ^testing.T) {
	base := test_cellar(t, "validate-replacement")
	defer os.remove_all(base)
	payload := fmt.tprintf("%s/payload", base)
	mkdir_p(t, payload)
	write_test_file(t, fmt.tprintf("%s/README", payload), "no binary here")
	archive := fmt.tprintf("%s/app.tar.gz", base)
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive created")
	replacement := cask.Cask{
		token = "app",
		url = "https://example.invalid/app.tar.gz",
		artifacts = []cask.Artifact{cask.Binary_Artifact{source = "app", target = "app"}},
	}
	testing.expect(t, !validate_cask_replacement_at(replacement, archive, base),
		"archive missing declared binary does not validate")
	write_test_file(t, fmt.tprintf("%s/app", payload), "#!/bin/sh\n")
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive recreated")
	testing.expect(t, validate_cask_replacement_at(replacement, archive, base),
		"archive containing declared binary validates")
}

// Font replacement validation matches install_font_cask, which
// copies only declared artifacts: an archive holding only an
// undeclared font must not validate, or upgrade removes the
// working cask and then fails to install the replacement.
@(test)
test_validate_cask_replacement_undeclared_font :: proc(t: ^testing.T) {
	base := test_cellar(t, "validate-font-replacement")
	defer os.remove_all(base)
	payload := fmt.tprintf("%s/payload", base)
	mkdir_p(t, payload)
	write_test_file(t, fmt.tprintf("%s/Other.ttf", payload), "font")
	archive := fmt.tprintf("%s/font.tar.gz", base)
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive created")
	replacement := cask.Cask{
		token = "font-app",
		url = "https://example.invalid/font.tar.gz",
		artifacts = []cask.Artifact{cask.Font_Artifact{name = "Missing.ttf"}},
	}
	testing.expect(t, !validate_cask_replacement_at(replacement, archive, base),
		"archive with only an undeclared font does not validate")
	write_test_file(t, fmt.tprintf("%s/Missing.ttf", payload), "font")
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive recreated")
	testing.expect(t, validate_cask_replacement_at(replacement, archive, base),
		"archive containing the declared font validates")
}

// Generic PNG artifact fallback must actually extract a PNG from
// app.asar (via find_and_extract_asar_icon) before upgrade removes
// the working cask.
@(test)
test_validate_cask_replacement_asar_icon :: proc(t: ^testing.T) {
	base := test_cellar(t, "validate-asar-icon")
	defer os.remove_all(base)
	payload := fmt.tprintf("%s/payload", base)
	mkdir_p(t, payload)
	asar_path := fmt.tprintf("%s/resources/app.asar", payload)
	testing.expect(t, create_synthetic_asar(asar_path, "README.txt", "no icon"), "create asar without any png")
	archive := fmt.tprintf("%s/electron.tar.gz", base)
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive created")
	replacement := cask.Cask{
		token = "electron-app",
		url = "https://example.invalid/electron.tar.gz",
		artifacts = []cask.Artifact{cask.Generic_Artifact{source = "myicon.png", target = "myicon.png"}},
	}
	testing.expect(t, !validate_cask_replacement_at(replacement, archive, base),
		"app.asar without extractable PNG must fail validation")
	traversal := cask.Cask{
		token = "electron-app",
		url = "https://example.invalid/electron.tar.gz",
		artifacts = []cask.Artifact{cask.Generic_Artifact{source = "../escape.png", target = "myicon.png"}},
	}
	testing.expect(t, create_synthetic_asar(asar_path, "myicon.png", "REALPNG"), "create asar with declared icon")
	testing.expect(t, platform.exec_cmd("tar", []string{"tar", "-czf", archive, "-C", payload, "."}), "archive recreated")
	testing.expect(t, !validate_cask_replacement_at(traversal, archive, base),
		"unsafe PNG traversal path must fail validation")
	testing.expect(t, validate_cask_replacement_at(replacement, archive, base),
		"app.asar containing declared PNG validates")
}

// Symlinked parent directories must yield the same tree digest as the
// resolved physical path so unchanged trees reinstall cleanly, while
// modified content produces a different digest.
@(test)
test_cask_artifact_digest_symlinked_parent_matches_and_detects_change :: proc(t: ^testing.T) {
	base := test_cellar(t, "digest-symlink-parent")
	defer os.remove_all(base)
	real_parent := fmt.tprintf("%s/real", base)
	tree := fmt.tprintf("%s/app-data", real_parent)
	mkdir_p(t, tree)
	write_test_file(t, fmt.tprintf("%s/file.txt", tree), "original")
	alias_parent := fmt.tprintf("%s/alias", base)
	testing.expect(t, os.symlink(real_parent, alias_parent) == nil, "symlink parent created")
	alias_tree := fmt.tprintf("%s/app-data", alias_parent)

	real_digest, rok := cask_artifact_digest(tree, true)
	alias_digest, aok := cask_artifact_digest(alias_tree, true)
	testing.expect(t, rok && aok, "both tree digests computed")
	testing.expect_value(t, alias_digest, real_digest)

	write_test_file(t, fmt.tprintf("%s/file.txt", tree), "changed")
	changed_digest, cok := cask_artifact_digest(alias_tree, true)
	testing.expect(t, cok, "changed tree digest computed")
	testing.expect(t, changed_digest != real_digest, "changed content changes digest")
}

// finalize_cask_artifact_digests must re-digest only directory trees so a
// concurrent writer to a shared regular file (e.g. a .desktop file) cannot
// cause this install's receipt to adopt the other install's digest.
@(test)
test_finalize_cask_artifact_digests_keeps_regular_file_digest :: proc(t: ^testing.T) {
	base := test_cellar(t, "finalize-shared-desktop")
	defer os.remove_all(base)
	desktop_path := fmt.tprintf("%s/code.desktop", base)
	write_test_file(t, desktop_path, "[Desktop Entry]\nName=InstallA\n")
	records := make([dynamic]Cask_Artifact_Record, context.temp_allocator)
	record_cask_artifact(&records, desktop_path)
	testing.expect_value(t, len(records), 1)
	digest_a := records[0].digest
	testing.expect(t, len(digest_a) > 0, "install A digest recorded")

	// Simulate install B overwriting the shared desktop file before finalize.
	write_test_file(t, desktop_path, "[Desktop Entry]\nName=InstallB\n")
	finalize_cask_artifact_digests(records[:])
	testing.expect_value(t, records[0].digest, digest_a)
}

// AppImage replacement validation extracts in a temp staging dir and
// requires a declared binary before upgrade removes the working cask.
@(test)
test_validate_cask_replacement_appimage_extracted_binary :: proc(t: ^testing.T) {
	base := test_cellar(t, "validate-appimage")
	defer os.remove_all(base)
	fake_appimage := fmt.tprintf("%s/tool.AppImage", base)
	script := "#!/bin/sh\nif [ \"$1\" = \"--appimage-extract\" ]; then\n  mkdir -p squashfs-root/usr/bin\n  printf '#!/bin/sh\\n' > squashfs-root/usr/bin/other\n  exit 0\nfi\nexit 1\n"
	write_test_file(t, fake_appimage, script)
	testing.expect(t, os.chmod(fake_appimage, os.perm(0o755)) == nil, "chmod fake appimage")
	c := cask.Cask{
		token = "tool",
		url = "https://example.invalid/tool.AppImage",
		artifacts = []cask.Artifact{cask.AppImage_Artifact{source = "usr/bin/tool", target = "tool"}},
	}
	testing.expect(t, !validate_cask_replacement_at(c, fake_appimage, base),
		"extracted AppImage missing declared binary must fail validation")

	script_ok := "#!/bin/sh\nif [ \"$1\" = \"--appimage-extract\" ]; then\n  mkdir -p squashfs-root/usr/bin\n  printf '#!/bin/sh\\n' > squashfs-root/usr/bin/tool\n  exit 0\nfi\nexit 1\n"
	write_test_file(t, fake_appimage, script_ok)
	testing.expect(t, os.chmod(fake_appimage, os.perm(0o755)) == nil, "chmod valid fake appimage")
	testing.expect(t, validate_cask_replacement_at(c, fake_appimage, base),
		"extracted AppImage containing declared binary validates")

	placeholder_cask := cask.Cask{
		token = "tool",
		url = "https://example.invalid/tool.AppImage",
		artifacts = []cask.Artifact{cask.AppImage_Artifact{source = "tool-{arch}", target = ""}},
	}
	resolved_name, rok := first_appimage_standalone_target(placeholder_cask)
	testing.expect(t, rok, "standalone target resolved")
	testing.expect(t, !strings.contains(resolved_name, "{arch}"), "standalone target resolves arch placeholder")
}
