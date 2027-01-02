package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "installer"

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

	// Restoring a missing link must not depend on a shared scratch path.
	_ = os.remove(link)
	scratch := fmt.tprintf("%s/.ubrew-restore-foo/keep", opt_dir)
	_ = os.make_directory_all(scratch, os.perm(0o755))
	restore_opt_snapshot(opt_dir, "foo", "../Cellar/foo/1.0", failed_keg, true)
	target, err = os.read_link(link, context.temp_allocator)
	testing.expect(t, err == nil, "missing opt link should be restored")
	testing.expect_value(t, target, "../Cellar/foo/1.0")
	testing.expect(t, os.is_dir(scratch), "existing scratch entry should remain")
}

@(test)
test_restore_parked_keg_preserves_recreated_destination :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-parked-keg-*")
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
	rack := fmt.tprintf("%s/Cellar/foo", base)
	bak := fmt.tprintf("%s/.ubrew_bak_1.0", rack)
	orig := fmt.tprintf("%s/1.0", rack)
	marker := fmt.tprintf("%s.active", bak)
	_ = os.make_directory_all(bak, os.perm(0o755))
	_ = os.write_entire_file(fmt.tprintf("%s/parked", bak), transmute([]u8)string("old"))
	_ = os.write_entire_file(marker, transmute([]u8)string("4242\n"))

	// Wrong owner: untouched.
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "9999"), Parked_Keg_Restore.Not_Owned)
	testing.expect(t, os.is_dir(bak), "backup retained for wrong owner")

	// Destination recreated by another installer: both kegs preserved.
	_ = os.make_directory_all(orig, os.perm(0o755))
	_ = os.write_entire_file(fmt.tprintf("%s/recreated", orig), transmute([]u8)string("new"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Occupied)
	testing.expect(t, os.exists(fmt.tprintf("%s/recreated", orig)), "recreated keg must survive rollback")
	testing.expect(t, os.exists(fmt.tprintf("%s/parked", bak)), "parked keg retained on conflict")
	testing.expect(t, os.exists(marker), "marker retained on conflict")

	// A regular file / dangling symlink at the destination also counts.
	_ = os.remove_all(orig)
	_ = os.write_entire_file(orig, transmute([]u8)string("file"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Occupied)
	_ = os.remove(orig)
	_ = os.symlink("nowhere", orig)
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Occupied)
	_ = os.remove(orig)

	// Absent destination: restored, marker removed.
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Restored)
	testing.expect(t, os.exists(fmt.tprintf("%s/parked", orig)), "parked keg restored")
	testing.expect(t, !os.exists(bak), "backup moved")
	testing.expect(t, !os.exists(marker), "marker removed after restore")

	// Stale marker with no backup (killed between marker write and
	// park rename): cleaned up, orig keg untouched, not a failure.
	_ = os.write_entire_file(marker, transmute([]u8)string("4242\n"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Stale_Cleaned)
	testing.expect(t, !os.exists(marker), "stale marker removed")
	testing.expect(t, os.exists(fmt.tprintf("%s/parked", orig)), "orig keg untouched by stale cleanup")
	// Another attempt's stale marker is left alone.
	_ = os.write_entire_file(marker, transmute([]u8)string("9999\n"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Not_Owned)
	testing.expect(t, os.exists(marker), "foreign marker retained")

	// Discard-marked backup after partial deletion: recovery finishes
	// deleting backup and marker and never restores partial contents.
	_ = os.remove_all(orig)
	_ = os.make_directory_all(bak, os.perm(0o755))
	_ = os.write_entire_file(fmt.tprintf("%s/partial", bak), transmute([]u8)string("half-deleted"))
	_ = os.write_entire_file(marker, transmute([]u8)installer.discard_backup_marker_text("4242", "1.0"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Discarded)
	testing.expect(t, !os.exists(bak), "discard-marked backup removed")
	testing.expect(t, !os.exists(marker), "discard marker removed")
	testing.expect(t, !os.exists(orig), "discard-marked partial backup never restored")

	// Already-absent discard-marked backup: stale discard marker removed cleanly.
	_ = os.write_entire_file(marker, transmute([]u8)installer.discard_backup_marker_text("4242", "1.0"))
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Discarded)
	testing.expect(t, !os.exists(marker), "absent discard backup marker removed")
	testing.expect(t, !os.exists(orig), "absent discard backup never restored")
	testing.expect(t, installer.marker_is_discard_owned(installer.discard_backup_marker_text("4242", "1.0", true)), "owned discard marker parsed")
	testing.expect(t, !installer.marker_is_discard_owned(installer.discard_backup_marker_text("4242", "1.0", false)), "unowned discard marker parsed")

	// Failed directory sync before deleting a discard-marked backup retains
	// both backup and marker until a later retry succeeds in syncing.
	_ = os.make_directory_all(bak, os.perm(0o755))
	_ = os.write_entire_file(fmt.tprintf("%s/partial", bak), transmute([]u8)string("half-deleted"))
	_ = os.write_entire_file(marker, transmute([]u8)installer.discard_backup_marker_text("4242", "1.0", true))
	fail_sync :: proc(dir: string) -> os.Error { return .Permission_Denied }
	discard_sync_dir_hook = fail_sync
	defer discard_sync_dir_hook = nil
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Failed)
	testing.expect(t, os.is_dir(bak), "backup retained when discard marker dir sync fails")
	testing.expect(t, os.exists(marker), "marker retained when discard marker dir sync fails")
	discard_sync_dir_hook = nil
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Discarded)
	testing.expect(t, !os.exists(bak), "backup removed once discard marker dir sync succeeds")
	testing.expect(t, !os.exists(marker), "marker removed once discard marker dir sync succeeds")
}

@(test)
test_linked_record_repair_allowed :: proc(t: ^testing.T) {
	testing.expect(t, linked_record_repair_allowed("", "2.0", "1.0"), "absent record may be recreated")
	testing.expect(t, linked_record_repair_allowed("2.0", "2.0", "1.0"), "failed version may be replaced")
	testing.expect(t, linked_record_repair_allowed("1.0", "2.0", "1.0"), "old version already selected")
	testing.expect(t, !linked_record_repair_allowed("3.0", "2.0", "1.0"), "third version is an external selection")
	testing.expect(t, !linked_record_repair_allowed("3.0", "", ""), "any record is external without snapshot")
}

@(test)
test_restore_inspection_errors_retain_recovery :: proc(t: ^testing.T) {
	// A path through a regular file fails inspection with ENOTDIR,
	// not Not_Exist: deterministic stand-in for a transient I/O or
	// permission error, including when tests run as root.
	tmp, tmp_err := os.create_temp_file("", "ubrew-inspect-repair-*")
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
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file(blocker, transmute([]u8)string("file"))

	// Parked backup cannot be inspected: Failed, marker retained
	// (not Stale_Cleaned, which would orphan the backup).
	marker := fmt.tprintf("%s/.ubrew_bak_1.0.active", base)
	_ = os.write_entire_file(marker, transmute([]u8)string("4242\n"))
	bak := fmt.tprintf("%s/.ubrew_bak_1.0", blocker)
	orig := fmt.tprintf("%s/1.0", base)
	testing.expect_value(t, restore_parked_keg(bak, orig, marker, "4242"), Parked_Keg_Restore.Failed)
	testing.expect(t, os.exists(marker), "marker retained when backup inspection fails")

	// Opt link absent but snapshot target cannot be inspected:
	// incomplete (false), and no link is created.
	opt_dir := fmt.tprintf("%s/opt", base)
	_ = os.make_directory_all(opt_dir, os.perm(0o755))
	testing.expect(
		t,
		!restore_opt_snapshot(opt_dir, "foo", "../blocker/Cellar/foo/1.0", fmt.tprintf("%s/Cellar/foo/2.0", base), true),
		"uninspectable opt target keeps recovery pending",
	)
	testing.expect(t, !os.exists(fmt.tprintf("%s/foo", opt_dir)), "no opt link created on inspection failure")
	// Confirmed-missing snapshot target remains a deliberate skip.
	testing.expect(
		t,
		restore_opt_snapshot(opt_dir, "foo", "../Cellar/foo/1.0", fmt.tprintf("%s/Cellar/foo/2.0", base), true),
		"missing opt target is a deliberate skip",
	)
	// Opt link path itself cannot be inspected: incomplete.
	testing.expect(
		t,
		!restore_opt_snapshot(fmt.tprintf("%s/opt", blocker), "foo", "../Cellar/foo/1.0", "", true),
		"uninspectable opt link keeps recovery pending",
	)
}

@(test)
test_read_raw_link_target_conclusive :: proc(t: ^testing.T) {
	// Snapshot inspection must keep absence and non-symlink entries
	// (conclusive: nothing to restore) distinct from inspection
	// failures (inconclusive: snapshot incomplete, mutation gated).
	tmp, tmp_err := os.create_temp_file("", "ubrew-raw-link-*")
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

	// Readable symlink: raw target, conclusive.
	link := fmt.tprintf("%s/foo", base)
	_ = os.symlink("../Cellar/foo/1.0", link)
	target, conclusive := read_raw_link_target(link, context.temp_allocator)
	testing.expect_value(t, target, "../Cellar/foo/1.0")
	testing.expect(t, conclusive, "readable symlink is conclusive")

	// Confirmed absence: empty, conclusive.
	target, conclusive = read_raw_link_target(fmt.tprintf("%s/missing", base), context.temp_allocator)
	testing.expect_value(t, target, "")
	testing.expect(t, conclusive, "confirmed absence is conclusive")

	// Non-symlink entry: empty, conclusive (external state repair
	// preserves, not a selection to restore).
	regular := fmt.tprintf("%s/regular", base)
	_ = os.write_entire_file(regular, transmute([]u8)string("file"))
	target, conclusive = read_raw_link_target(regular, context.temp_allocator)
	testing.expect_value(t, target, "")
	testing.expect(t, conclusive, "non-symlink entry is conclusive")

	// Path through a regular file fails with ENOTDIR, not
	// Not_Exist: inconclusive, never folded into absence.
	target, conclusive = read_raw_link_target(fmt.tprintf("%s/foo", regular), context.temp_allocator)
	testing.expect_value(t, target, "")
	testing.expect(t, !conclusive, "inspection failure is inconclusive")
}

@(test)
test_selection_generation_bump_invalidates_snapshot :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-selection-gen-*")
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

	// No marker yet: generation 0, conclusive (a snapshot taken
	// now records 0).
	gen, ok := read_selection_generation(base, "foo")
	testing.expect(t, ok, "missing marker is conclusive")
	testing.expect_value(t, gen, i64(0))

	// A standalone unlink bumps it, so the snapshot's generation
	// no longer matches and repair must skip replay.
	testing.expect(t, bump_selection_generation(base, "foo"), "bump succeeds")
	gen, ok = read_selection_generation(base, "foo")
	testing.expect(t, ok, "bumped marker readable")
	testing.expect_value(t, gen, i64(1))
	testing.expect(t, bump_selection_generation(base, "foo"), "second bump succeeds")
	gen, _ = read_selection_generation(base, "foo")
	testing.expect_value(t, gen, i64(2))

	// Other formulae are unaffected.
	gen, ok = read_selection_generation(base, "bar")
	testing.expect(t, ok && gen == 0, "other formula still at generation 0")

	// A formula named `encoded`: its fallback paths name the
	// encoded/ namespace directory foo's bump just created.
	// Reading that directory must not make its missing marker
	// inconclusive; it is generation 0 and bumps normally.
	gen, ok = read_selection_generation(base, "encoded")
	testing.expect(t, ok && gen == 0, "encoded missing marker is generation 0, not the namespace directory")
	testing.expect(t, bump_selection_generation(base, "encoded"), "bump encoded succeeds")
	gen, ok = read_selection_generation(base, "encoded")
	testing.expect(t, ok && gen == 1, "encoded generation bumped")
	gen, ok = read_selection_generation(base, "foo")
	testing.expect(t, ok && gen == 2, "foo unaffected by encoded bump")

	// A corrupt marker is inconclusive, never folded into 0
	// (which would let a stale snapshot replay), and bumping
	// over it fails so the caller refuses to mutate.
	_ = os.write_entire_file_from_string(selection_generation_path(base, "foo"), "garbage\n")
	_, ok = read_selection_generation(base, "foo")
	testing.expect(t, !ok, "corrupt marker is inconclusive")
	testing.expect(t, !bump_selection_generation(base, "foo"), "bump over corrupt marker fails")

	// A 250-character formula name fits the marker filename, but
	// a temp name derived by appending ".tmp-<pid>" to it exceeds
	// NAME_MAX (255) and the bump fails, refusing link/unlink.
	// The short temp name in the same directory must succeed.
	long_name := strings.repeat("a", 250, context.temp_allocator)
	testing.expect(t, bump_selection_generation(base, long_name), "bump succeeds for 250-char name")
	gen, ok = read_selection_generation(base, long_name)
	testing.expect(t, ok && gen == 1, "long-name marker readable after bump")

	// A 256-byte registry name (org/repo/ + 247 chars) overflowed
	// NAME_MAX under the plain `/` -> `_` flattening: the marker
	// read failed instead of reporting absence, making every
	// snapshot incomplete. The bounded lock encoding keeps the
	// filename within the limit, and distinct long names sharing
	// a prefix (and names the flattening collided) key distinct
	// markers.
	registry_name := strings.concatenate(
		[]string{"org/repo/", strings.repeat("a", 247, context.temp_allocator)},
		context.temp_allocator,
	)
	testing.expect_value(t, len(registry_name), 256)
	gen, ok = read_selection_generation(base, registry_name)
	testing.expect(t, ok && gen == 0, "256-byte name marker conclusively absent")
	testing.expect(t, bump_selection_generation(base, registry_name), "bump succeeds for 256-byte name")
	gen, ok = read_selection_generation(base, registry_name)
	testing.expect(t, ok && gen == 1, "256-byte name marker readable after bump")
	registry_sibling := strings.concatenate(
		[]string{"org/repo/", strings.repeat("a", 246, context.temp_allocator), "b"},
		context.temp_allocator,
	)
	gen, ok = read_selection_generation(base, registry_sibling)
	testing.expect(t, ok && gen == 0, "prefix-sharing long name has its own marker")
	testing.expect(
		t,
		selection_generation_path(base, "org/repo_a/b") !=
		selection_generation_path(base, "org/repo/a_b"),
		"flattening-colliding names key distinct markers",
	)

	// A marker written under the legacy flattening keeps its
	// generation across the encoding change: reads fall back to
	// it, and the next bump continues from it under the encoded
	// name instead of resetting to 0 (which could let a snapshot
	// taken before the change replay).
	// Encoded markers are namespaced away from legacy filenames:
	// foo_bar encodes to foo_5fbar, which is also foo_5fbar's
	// legacy filename. Bumping foo_bar must not move foo_5fbar's
	// generation (its snapshot guard compares generations, so a
	// borrowed bump would skip its link restoration). A present
	// shared-directory file at that name is ambiguous — it may
	// be foo_bar's pre-namespace encoded marker or foo_5fbar's
	// legacy marker — so it reads inconclusive for foo_5fbar
	// rather than borrowing either generation.
	testing.expect(t, bump_selection_generation(base, "foo_bar"), "bump foo_bar succeeds")
	gen, ok = read_selection_generation(base, "foo_bar")
	testing.expect(t, ok && gen == 1, "foo_bar generation bumped")
	gen, ok = read_selection_generation(base, "foo_5fbar")
	testing.expect(t, ok && gen == 0, "foo_5fbar unaffected by foo_bar bump")
	_ = os.make_directory_all(fmt.tprintf("%s/db/selection-generation", base), os.perm(0o755))
	_ = os.write_entire_file_from_string(selection_generation_legacy_path(base, "foo_5fbar"), "5\n")
	gen, ok = read_selection_generation(base, "foo_5fbar")
	testing.expect(t, !ok, "ambiguous shared marker inconclusive for foo_5fbar")
	gen, ok = read_selection_generation(base, "foo_bar")
	testing.expect(t, ok && gen == 1, "foo_bar namespace marker unaffected by ambiguous shared file")
	testing.expect(t, !bump_selection_generation(base, "foo_5fbar"), "bump over ambiguous shared marker refused")
	_ = os.remove(selection_generation_legacy_path(base, "foo_5fbar"))
	testing.expect(t, bump_selection_generation(base, "foo_5fbar"), "bump foo_5fbar succeeds once ambiguous file gone")
	gen, ok = read_selection_generation(base, "foo_5fbar")
	testing.expect(t, ok && gen == 1, "foo_5fbar generation bumped in namespace")
	gen, ok = read_selection_generation(base, "foo_bar")
	testing.expect(t, ok && gen == 1, "foo_bar unaffected by foo_5fbar bump")
	// A marker written at the previous encoded location (shared
	// with legacy names) still reads, and its next bump lands in
	// the namespace continuing from it.
	_ = os.write_entire_file_from_string(selection_generation_prev_encoded_path(base, "prev-enc"), "7\n")
	gen, ok = read_selection_generation(base, "prev-enc")
	testing.expect(t, ok && gen == 7, "previous encoded marker still read")
	testing.expect(t, bump_selection_generation(base, "prev-enc"), "bump over previous encoded marker succeeds")
	gen, ok = read_selection_generation(base, "prev-enc")
	testing.expect(t, ok && gen == 8, "bump continues from previous encoded generation")
	// A hash-truncated encoded key contains "~h", which no valid
	// legacy formula name can produce, so a previous shared
	// marker for a maximum-length name is attributable to that
	// name alone and must not read inconclusive.
	max_name_builder := strings.builder_make(context.temp_allocator)
	strings.write_string(&max_name_builder, "org/repo/")
	for _ in 0 ..< 246 {
		strings.write_byte(&max_name_builder, 'a')
	}
	strings.write_byte(&max_name_builder, 'c')
	max_name := strings.to_string(max_name_builder)
	_ = os.write_entire_file_from_string(selection_generation_prev_encoded_path(base, max_name), "9\n")
	gen, ok = read_selection_generation(base, max_name)
	testing.expect(t, ok && gen == 9, "hash-truncated previous encoded marker still read")
	testing.expect(t, bump_selection_generation(base, max_name), "bump over hash-truncated marker succeeds")
	gen, ok = read_selection_generation(base, max_name)
	testing.expect(t, ok && gen == 10, "bump continues from hash-truncated marker generation")

	legacy_path := selection_generation_legacy_path(base, "alice/tools/foo")
	testing.expect(t, legacy_path != selection_generation_path(base, "alice/tools/foo"), "qualified name encodes differently")
	_ = os.write_entire_file_from_string(legacy_path, "3\n")
	gen, ok = read_selection_generation(base, "alice/tools/foo")
	testing.expect(t, ok && gen == 3, "legacy marker generation read")
	testing.expect(t, bump_selection_generation(base, "alice/tools/foo"), "bump over legacy marker succeeds")
	gen, ok = read_selection_generation(base, "alice/tools/foo")
	testing.expect(t, ok && gen == 4, "bump continues from legacy generation")

	// A legacy marker for the formula `encoded` occupies
	// db/selection-generation/encoded as a regular file, where
	// the encoded namespace used to live as a subdirectory:
	// every namespaced read failed ENOTDIR and no bump could
	// create the directory, blocking unrelated formulas. The
	// sibling namespace reads and bumps normally, and the
	// legacy file still carries `encoded`'s own generation.
	legacy_base := fmt.tprintf("%s-legacy-encoded", base)
	_ = os.make_directory_all(fmt.tprintf("%s/db/selection-generation", legacy_base), os.perm(0o755))
	defer os.remove_all(legacy_base)
	_ = os.write_entire_file_from_string(
		fmt.tprintf("%s/db/selection-generation/encoded", legacy_base), "5\n")
	gen, ok = read_selection_generation(legacy_base, "encoded")
	testing.expect(t, ok && gen == 5, "legacy encoded marker generation read")
	gen, ok = read_selection_generation(legacy_base, "foo")
	testing.expect(t, ok && gen == 0, "unrelated formula conclusively absent beside legacy encoded marker")
	testing.expect(t, bump_selection_generation(legacy_base, "foo"), "unrelated bump succeeds beside legacy encoded marker")
	gen, ok = read_selection_generation(legacy_base, "foo")
	testing.expect(t, ok && gen == 1, "unrelated generation bumped")
	testing.expect(t, bump_selection_generation(legacy_base, "encoded"), "encoded bump succeeds over its legacy marker")
	gen, ok = read_selection_generation(legacy_base, "encoded")
	testing.expect(t, ok && gen == 6, "encoded bump continues from legacy generation")
	gen, ok = read_selection_generation(legacy_base, "foo")
	testing.expect(t, ok && gen == 1, "foo unaffected by encoded bump")

	// A marker in the previous encoded/ subdirectory still
	// reads, and its next bump lands in the sibling namespace
	// continuing from it; the formula `encoded` itself is
	// generation 0, not the subdirectory.
	prev_base := fmt.tprintf("%s-prev-namespace", base)
	_ = os.make_directory_all(fmt.tprintf("%s/db/selection-generation/encoded", prev_base), os.perm(0o755))
	defer os.remove_all(prev_base)
	_ = os.write_entire_file_from_string(
		selection_generation_prev_namespace_path(prev_base, "foo"), "7\n")
	gen, ok = read_selection_generation(prev_base, "foo")
	testing.expect(t, ok && gen == 7, "previous-namespace marker still read")
	testing.expect(t, bump_selection_generation(prev_base, "foo"), "bump over previous-namespace marker succeeds")
	gen, ok = read_selection_generation(prev_base, "foo")
	testing.expect(t, ok && gen == 8, "bump continues from previous-namespace generation")
	gen, ok = read_selection_generation(prev_base, "encoded")
	testing.expect(t, ok && gen == 0, "encoded missing marker is generation 0, not the previous namespace directory")

	// A FIFO at a legacy fallback path must not block the read:
	// only regular marker files are opened, anything else is
	// inconclusive. (A blocking open here would hang the test.)
	fifo_base := fmt.tprintf("%s-fifo", base)
	_ = os.make_directory_all(fmt.tprintf("%s/db/selection-generation", fifo_base), os.perm(0o755))
	defer os.remove_all(fifo_base)
	fifo_path := selection_generation_legacy_path(fifo_base, "encoded")
	testing.expect(t, posix.mkfifo(strings.clone_to_cstring(fifo_path, context.temp_allocator), {.IRUSR, .IWUSR}) == .OK,
		"create FIFO at legacy marker path")
	gen, ok = read_selection_generation(fifo_base, "encoded")
	testing.expect(t, !ok, "FIFO marker inconclusive, not opened")
}

// A parent snapshot taken while another process holds the formula
// lock (e.g. a standalone unlink between its generation bump and
// link removal) cannot pair selection links with a consistent
// generation, so it must come back inspection_failed and never
// replay. Once the lock is free, the capture succeeds normally.
@(test)
test_snapshot_keg_repair_parent_requires_formula_lock :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-parent-snap-*")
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
	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	old_prefix := installer.PREFIX
	old_hb_prefix := installer.HOMEBREW_PREFIX
	installer.UBREW_ROOT = base
	// Rebind the prefix globals too: snapshot inspects opt links
	// under PREFIX/HOMEBREW_PREFIX, and leaving them at the host
	// defaults makes the free-lock capture depend on whether
	// /opt/ubrew is traversable by the test user.
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	name := "ubrew-parent-snap-test"
	// Create the lock file so the child can open it.
	fd, acquired, ok := try_acquire_formula_lock(name)
	testing.expect(t, ok && acquired, "lock initially free")
	if !acquired do return
	posix.close(fd)
	lock_path_cstr := strings.clone_to_cstring(formula_lock_path(name), context.temp_allocator)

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
		// Async-signal-safe calls only post-fork (threaded runner).
		posix.close(fds[0])
		child_fd := posix.open(lock_path_cstr, {.RDWR}, {})
		if child_fd == -1 {
			posix._exit(2)
		}
		fl := lock_flock()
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

	snap := snapshot_keg_repair_parent(name, "2.0", "1.0", context.allocator)
	testing.expect(t, snap.inspection_failed, "snapshot under a held lock must be inspection_failed")
	destroy_keg_repair_snapshots(&snap, context.allocator)

	posix.kill(pid, .SIGKILL)
	status: c.int
	testing.expect(t, posix.waitpid(pid, &status, {}) == pid, "waitpid lock holder")

	snap = snapshot_keg_repair_parent(name, "2.0", "1.0", context.allocator)
	testing.expect(t, !snap.inspection_failed, "snapshot with a free lock must capture normally")
	destroy_keg_repair_snapshots(&snap, context.allocator)
}

@(test)
test_keg_receipt_keg_only_requires_matching_receipt :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-kegonly-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	_ = os.close(tmp)
	_ = os.remove(base)
	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(keg, os.perm(0o755))
	defer {
		_ = os.remove_all(base)
		delete(base, context.allocator)
	}
	// Directory alone is not completion evidence.
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "no receipt rejected")
	receipt := fmt.tprintf("%s/INSTALL_RECEIPT.json", keg)
	_ = os.write_entire_file_from_string(receipt, `{"name":"foo","version":"1.0","keg_only":false}`)
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "non-keg-only receipt rejected")
	_ = os.write_entire_file_from_string(receipt, `{"name":"foo","version":"2.0","keg_only":true}`)
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "version mismatch rejected")
	_ = os.write_entire_file_from_string(receipt, `{"name":"bar","version":"1.0","keg_only":true}`)
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "name mismatch rejected")
	_ = os.write_entire_file_from_string(receipt, `{"name":"foo","version":"1.0","keg_only":true}`)
	testing.expect(t, keg_receipt_keg_only(keg, "foo", "1.0"), "matching keg-only receipt accepted")
	// Legacy ubrew keg: INSTALL_RECEIPT.json has no keg_only field;
	// TAB_FORMULA.json carries it.
	_ = os.write_entire_file_from_string(receipt, `{"name":"foo","version":"1.0"}`)
	tab := fmt.tprintf("%s/TAB_FORMULA.json", keg)
	_ = os.write_entire_file_from_string(tab, `{"name":"foo","version":"1.0","keg_only":true}`)
	testing.expect(t, keg_receipt_keg_only(keg, "foo", "1.0"), "TAB_FORMULA keg-only accepted")
	// Explicit keg_only=false in either file vetoes the other.
	_ = os.write_entire_file_from_string(receipt, `{"name":"foo","version":"1.0","keg_only":false}`)
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "explicit false vetoes")
	// Homebrew receipt: no top-level name/version, version under
	// source.versions.stable.
	_ = os.remove(tab)
	_ = os.write_entire_file_from_string(receipt, `{"keg_only":true,"source":{"tap":"homebrew/core","versions":{"stable":"1.0"}}}`)
	testing.expect(t, keg_receipt_keg_only(keg, "foo", "1.0"), "homebrew keg-only receipt accepted")
	_ = os.write_entire_file_from_string(receipt, `{"keg_only":true,"source":{"tap":"homebrew/core","versions":{"stable":"2.0"}}}`)
	testing.expect(t, !keg_receipt_keg_only(keg, "foo", "1.0"), "homebrew version mismatch rejected")
	// Error-bearing classification: a contradiction is a conclusive
	// Mismatch, but a torn/unparseable receipt is Unknown — recovery
	// must retain the keg rather than clean up on inconclusive
	// keg-only evidence.
	testing.expect_value(t, keg_receipt_keg_only_state(keg, "foo", "1.0"), Keg_Selection_State.Mismatch)
	_ = os.write_entire_file_from_string(receipt, `{"keg_only":tru`)
	testing.expect_value(t, keg_receipt_keg_only_state(keg, "foo", "1.0"), Keg_Selection_State.Unknown)
	_ = os.remove(receipt)
	testing.expect_value(t, keg_receipt_keg_only_state(keg, "foo", "1.0"), Keg_Selection_State.Mismatch)
}

@(test)
test_staging_restore_selected_requires_selection_evidence :: proc(t: ^testing.T) {
	// Previously unlinked: old keg exists (old_version set) but no
	// record and no opt links — staging links must not be recreated.
	unlinked := Keg_Repair_Snapshots{name = "foo", failed_version = "2.0", old_version = "1.0"}
	testing.expect(t, !staging_restore_selected(unlinked), "unlinked formula has no staging selection")
	// Linked selection.
	linked := unlinked
	linked.old_linked_version = "1.0"
	testing.expect(t, staging_restore_selected(linked), "linked formula selected")
	// Keg-only selection: no record, but opt links point at the keg.
	keg_only := unlinked
	keg_only.old_prefix_opt_target = "../Cellar/foo/1.0"
	testing.expect(t, staging_restore_selected(keg_only), "keg-only opt selection")
	keg_only_hb := unlinked
	keg_only_hb.old_hb_opt_target = "../Cellar/foo/1.0"
	testing.expect(t, staging_restore_selected(keg_only_hb), "keg-only hb opt selection")
}
