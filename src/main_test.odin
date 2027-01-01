package main

import "core:testing"
import "core:os"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "cask"
import "installer"
import "history"

// test_cask_is_installed exercises the cask installation-state predicate
// against a temporary Caskroom: empty dirs, .metadata-only shells, valid
// metadata caskfiles, arbitrary stale child dirs, version dirs, and
// version dirs beside incomplete metadata (either signal counts).
@(test)
test_cask_is_installed :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	root := fmt.tprintf("%s/ubrew-casktest-%d", tmp_dir, os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)

	old := installer.CASKROOM_DIR
	defer {
		installer.CASKROOM_DIR = old
	}
	installer.CASKROOM_DIR = root

	mkdir :: proc(p: string) {
		_ = os.make_directory_all(p, os.perm(0o755))
	}
	write_file :: proc(p, s: string) {
		_ = os.write_entire_file_from_string(p, s)
	}

	// 1. empty dir -> not installed
	mkdir(fmt.tprintf("%s/empty", root))
	testing.expect(t, !cask_is_installed("empty"), "empty dir must not be installed")

	// 2. .metadata shell without a caskfile -> not installed
	mkdir(fmt.tprintf("%s/metaonly/.metadata", root))
	testing.expect(t, !cask_is_installed("metaonly"), ".metadata shell without caskfile must not be installed")

	// 3. .metadata with a caskfile -> installed
	mkdir(fmt.tprintf("%s/metaok/.metadata/1.0.0/20260101.000000/Casks", root))
	write_file(fmt.tprintf("%s/metaok/.metadata/1.0.0/20260101.000000/Casks/metaok.json", root), "{}\n")
	testing.expect(t, cask_is_installed("metaok"), "metadata caskfile must count as installed")

	// 4. arbitrary stale child dir -> not installed
	mkdir(fmt.tprintf("%s/stale/whatever", root))
	testing.expect(t, !cask_is_installed("stale"), "arbitrary child dir must not count as installed")

	// 5. version dir -> installed
	mkdir(fmt.tprintf("%s/ver/3.5.0", root))
	testing.expect(t, cask_is_installed("ver"), "version dir must count as installed")

	// 6. version dir plus incomplete .metadata (no caskfile) -> installed:
	// either signal counts, matching bundle check's listing; otherwise
	// uninstall reports "not installed" for a real version directory.
	mkdir(fmt.tprintf("%s/partial/2.0.0", root))
	mkdir(fmt.tprintf("%s/partial/.metadata", root))
	testing.expect(t, cask_is_installed("partial"), "version dir with incomplete metadata must count as installed")

	// 7. .metadata shell + version dir holding Casks/<flat>.json -> installed
	// via the version directory alone (case 5), not via the spoofed
	// caskfile location, which the metadata check never reads.
	mkdir(fmt.tprintf("%s/spoof/.metadata", root))
	mkdir(fmt.tprintf("%s/spoof/3.5.0/Casks", root))
	write_file(fmt.tprintf("%s/spoof/3.5.0/Casks/spoof.json", root), "{}\n")
	testing.expect(t, cask_is_installed("spoof"), "version dir must count as installed even with empty metadata")

	// 8. named-version dir with contents but no metadata -> installed:
	// a font cask that installed its files and then failed to write
	// metadata must stay removable.
	mkdir(fmt.tprintf("%s/nightlyfont/nightly", root))
	write_file(fmt.tprintf("%s/nightlyfont/nightly/font.ttf", root), "font")
	testing.expect(t, cask_is_installed("nightlyfont"), "non-empty nightly dir must count as installed")

	// 9. "unknown" fallback dir with contents, incomplete metadata
	// beside it -> installed, same reasoning.
	mkdir(fmt.tprintf("%s/unknownfont/unknown", root))
	write_file(fmt.tprintf("%s/unknownfont/unknown/font.ttf", root), "font")
	mkdir(fmt.tprintf("%s/unknownfont/.metadata", root))
	testing.expect(t, cask_is_installed("unknownfont"), "non-empty unknown dir must count as installed")

	// 10. empty named-version dir -> not installed (no evidence).
	mkdir(fmt.tprintf("%s/emptynightly/nightly", root))
	testing.expect(t, !cask_is_installed("emptynightly"), "empty nightly dir must not be installed")

	// 11. arbitrary stray dir with contents -> still not installed.
	mkdir(fmt.tprintf("%s/strayfull/whatever", root))
	write_file(fmt.tprintf("%s/strayfull/whatever/file", root), "x")
	testing.expect(t, !cask_is_installed("strayfull"), "arbitrary child dir with contents must not count as installed")
}

@(test)
test_is_ubrew_owned_receipt_fingerprint :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-keg-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	receipt := fmt.tprintf("%s/INSTALL_RECEIPT.json", base)
	// ubrew's stripped receipt (no homebrew_version first key) is owned;
	// reading it must not free the temp-arena buffer through the heap
	// allocator (that crashed with `free(): invalid pointer`).
	_ = os.write_entire_file_from_string(receipt, "{\"installed_as_dependency\": false}\n")
	testing.expect(t, is_ubrew_owned(base), "ubrew receipt owned")
	_ = os.write_entire_file_from_string(receipt, "{\"homebrew_version\": \"4.6.0\"}\n")
	testing.expect(t, !is_ubrew_owned(base), "homebrew receipt not owned")
	_ = os.remove(receipt)
	testing.expect(t, !is_ubrew_owned(base), "missing receipt not owned")
}

@(test)
test_sort_version_strings_numeric_order :: proc(t: ^testing.T) {
	// Lexicographic order puts "2.0" after "10.0"; consumers take the
	// last element as latest, so the sort must be version-aware.
	versions := []string{"10.0", "2.0", "1.11.1_4", "1.11.1", "1a"}
	sort_version_strings(versions)
	testing.expect_value(t, versions[0], "1.11.1")
	testing.expect_value(t, versions[1], "1.11.1_4")
	testing.expect_value(t, versions[2], "1a")
	testing.expect_value(t, versions[3], "2.0")
	testing.expect_value(t, versions[4], "10.0")
	// Letter-suffixed releases rank between the bare version and the
	// next numeric one (1.1.1 < 1.1.1a < 1.1.2), and trailing-zero
	// equivalence stays consistent with that order.
	testing.expect(t, compare_versions("1.1.1", "1.1.1a") == .LT, "bare before letter suffix")
	testing.expect(t, compare_versions("1.1.1a", "1.1.2") == .LT, "letter suffix before next release")
	testing.expect(t, compare_versions("1", "1.0") == .EQ, "trailing zero equivalent")
	testing.expect(t, compare_versions("1.0a", "1.0") == .GT, "mixed segment newer than release")
	testing.expect(t, compare_versions("1.0a", "1") == .GT, "mixed segment consistent with EQ tail")
	// v/V-prefixed version dirs compare by their numeric version:
	// cleanup must not retain 1.0 and delete v2.0 as older.
	testing.expect(t, compare_versions("v2.0", "1.0") == .GT, "v-prefixed newer")
	testing.expect(t, compare_versions("1.0", "V2.0") == .LT, "V-prefixed newer")
	testing.expect(t, compare_versions("v2.0", "2.0") == .EQ, "prefix alone is not a difference")
	testing.expect(t, compare_versions("v1.0a", "v1.0") == .GT, "prefix with suffix ordering")
	// Empty segments count as zero in the exhausted-input branches,
	// like an explicit trailing ".0"; a non-numeric segment still
	// ranks above the exhausted side.
	testing.expect(t, compare_versions("1.", "1") == .EQ, "trailing empty segment is zero")
	testing.expect(t, compare_versions("1", "1.") == .EQ, "trailing empty segment is zero (reversed)")
	testing.expect(t, compare_versions("1..0", "1") == .EQ, "inner empty segment is zero")
	testing.expect(t, compare_versions("1.a", "1") == .GT, "non-numeric tail segment is newer")
	testing.expect(t, compare_versions("1", "1.a") == .LT, "non-numeric tail segment is newer (reversed)")
	// Prefixed zero spellings are not trailing zeros: only a bare
	// digit run counts, else 1.0 == 1.0.0x0 while 1.0.0 < 1.0.0x0
	// through the segment comparator (non-transitive).
	testing.expect(t, compare_versions("1.0", "1.0.0x0") == .LT, "0x0 tail is not zero")
	testing.expect(t, compare_versions("1.0.0x0", "1.0") == .GT, "0x0 tail is not zero (reversed)")
	testing.expect(t, compare_versions("1.0", "1.0.0o0") == .LT, "0o0 tail is not zero")
	testing.expect(t, compare_versions("1.0.0b0", "1.0") == .GT, "0b0 tail is not zero")
	testing.expect(t, compare_versions("1.0.0", "1.0.0x0") == .LT, "segment order agrees with exhausted side")
	testing.expect(t, compare_versions("1.0.00", "1.0") == .EQ, "bare zero run still equivalent")
	// A HEAD keg ranks above any stable release, so latest-keg
	// selection cannot hide an explicitly requested HEAD keg behind
	// an older dependency keg (autoremove deletes the whole rack).
	testing.expect(t, compare_versions("HEAD-abc123", "2.0") == .GT, "HEAD keg newer than stable")
	testing.expect(t, compare_versions("2.0", "HEAD-abc123") == .LT, "stable older than HEAD keg")
	testing.expect(t, compare_versions("HEAD", "999.0") == .GT, "bare HEAD newer than stable")
	testing.expect(t, compare_versions("HEAD-aaa", "HEAD-bbb") == .LT, "HEAD revisions order lexically")
	testing.expect(t, compare_versions("HEAD-abc", "HEAD-abc") == .EQ, "same HEAD revision equal")
}

@(test)
test_rack_any_keg_on_request :: proc(t: ^testing.T) {
	// Autoremove removes the whole rack: any explicitly requested
	// keg protects it, even when the selected keg is a dependency.
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	root := fmt.tprintf("%s/ubrew-racktest-%d", tmp_dir, os.get_pid())
	_ = os.remove_all(root)
	defer os.remove_all(root)
	write_receipt :: proc(rack, version: string, on_request: bool) {
		dir := fmt.tprintf("%s/%s", rack, version)
		_ = os.make_directory_all(dir, os.perm(0o755))
		_ = os.write_entire_file_from_string(
			fmt.tprintf("%s/INSTALL_RECEIPT.json", dir),
			fmt.tprintf(`{{"installed_on_request": %s}}`, "true" if on_request else "false"),
		)
	}
	rack := fmt.tprintf("%s/foo", root)
	write_receipt(rack, "2.0", false)
	testing.expect(t, !rack_any_keg_on_request(rack), "dependency-only rack unprotected")
	write_receipt(rack, "HEAD-abc123", true)
	testing.expect(t, rack_any_keg_on_request(rack), "requested HEAD keg protects rack")
	// A keg with no receipt is the legacy safe case.
	rack2 := fmt.tprintf("%s/bar", root)
	write_receipt(rack2, "2.0", false)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", rack2), os.perm(0o755))
	testing.expect(t, rack_any_keg_on_request(rack2), "receiptless keg protects rack")
	testing.expect(t, !rack_any_keg_on_request(fmt.tprintf("%s/missing", root)), "missing rack unprotected")
}

@(test)
test_keg_selection_candidate_excludes_internal_dirs :: proc(t: ^testing.T) {
	// link must never select internal backup/staging dirs: opt links
	// and the linked-keg record would point at a temporary recovery
	// path that deferred recovery later renames away.
	testing.expect(t, !keg_selection_candidate(".ubrew_bak_1.0"), "backup dir is not selectable")
	testing.expect(t, !keg_selection_candidate(".ubrew_stage_1.0_42_123"), "staging dir is not selectable")
	testing.expect(t, !keg_selection_candidate(""), "empty name is not selectable")
	testing.expect(t, keg_selection_candidate("1.0"), "real version is selectable")
	testing.expect(t, keg_selection_candidate("HEAD-abc123"), "HEAD keg is selectable")
}

@(test)
test_preserve_patchelf_tool :: proc(t: ^testing.T) {
	// A forced patchelf switch parks the old keg before relocation;
	// the preserved copy must stay resolvable via PATH meanwhile and
	// PATH/temp state must be restored afterwards.
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	rack := fmt.tprintf("%s/ubrew-patchelf-rack-%d/patchelf", tmp_dir, os.get_pid())
	_ = os.remove_all(fmt.tprintf("%s/ubrew-patchelf-rack-%d", tmp_dir, os.get_pid()))
	defer os.remove_all(fmt.tprintf("%s/ubrew-patchelf-rack-%d", tmp_dir, os.get_pid()))
	_ = os.make_directory_all(fmt.tprintf("%s/1.0/bin", rack), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/bin/patchelf", rack), "#!/bin/sh\nexit 0\n")
	_ = os.chmod(fmt.tprintf("%s/1.0/bin/patchelf", rack), os.perm(0o755))

	saved_path, had_path := os.lookup_env_alloc("PATH", context.allocator)
	defer {
		if had_path {
			_ = os.set_env("PATH", saved_path)
			delete(saved_path, context.allocator)
		} else {
			_ = os.unset_env("PATH")
		}
	}
	_ = os.set_env("PATH", "/usr/bin:/bin")

	tmp_parent := fmt.tprintf("%s/ubrew-patchelf-rack-%d/cache-tmp", tmp_dir, os.get_pid())
	tool, ok := preserve_patchelf_tool(rack, "2.0", tmp_parent)
	testing.expect(t, ok && tool.active, "old keg patchelf must be preserved")
	if !tool.active {
		return
	}
	// The copy executes, so it lives under the caller's UBREW_ROOT
	// cache/tmp parent, not the system temp directory (noexec).
	testing.expect(t, strings.has_prefix(tool.dir, fmt.tprintf("%s/ubrew-patchelf-", tmp_parent)), "preserved copy under cache/tmp parent")
	preserved := fmt.tprintf("%s/patchelf", tool.dir)
	testing.expect(t, os.is_file(preserved), "preserved copy exists outside the parked keg")
	path_now := os.get_env("PATH", context.temp_allocator)
	testing.expect(t, strings.has_prefix(path_now, fmt.tprintf("%s:", tool.dir)), "preserved dir leads PATH")
	testing.expect(t, strings.has_suffix(path_now, ":/usr/bin:/bin"), "original PATH retained behind it")
	dir := strings.clone(tool.dir, context.temp_allocator)
	restore_preserved_tool(&tool)
	testing.expect(t, !tool.active, "restore deactivates")
	testing.expect(t, os.get_env("PATH", context.temp_allocator) == "/usr/bin:/bin", "PATH restored")
	testing.expect(t, !os.exists(dir), "temp copy removed on restore")

	// No parkable old keg (target only): nothing to preserve, still ok.
	tool2, ok2 := preserve_patchelf_tool(rack, "1.0", tmp_parent)
	testing.expect(t, ok2 && !tool2.active, "target-only rack preserves nothing")

	// Same-version replacement removes the target keg itself, so
	// include_target preserves it — the only usable copy.
	tool3, ok3 := preserve_patchelf_tool(rack, "1.0", tmp_parent, true)
	testing.expect(t, ok3 && tool3.active, "include_target preserves the target keg")
	if tool3.active {
		testing.expect(t, os.is_file(fmt.tprintf("%s/patchelf", tool3.dir)), "target copy preserved outside the rack")
		restore_preserved_tool(&tool3)
	}
	testing.expect(t, os.get_env("PATH", context.temp_allocator) == "/usr/bin:/bin", "PATH restored after include_target")
}

// Conflicting-cask replacement must resolve the old cask's metadata
// from its recorded tap, not the bare token: bob/tools/app installed
// the bob-app binary, so removing bare "app" (homebrew/registry
// metadata, or the offline fallback) would orphan it while
// alice/tools/app installs over the directory.
@(test)
test_cask_removal_metadata_token :: proc(t: ^testing.T) {
	testing.expect_value(t, cask_removal_metadata_token("bob/tools", "app"), "bob/tools/app")
	// Registry provenance is the bare owner; its token is user/name.
	testing.expect_value(t, cask_removal_metadata_token("bob", "app"), "bob/app")
	// Homebrew casks fetch by bare token.
	testing.expect_value(t, cask_removal_metadata_token("homebrew/cask", "app"), "app")
	testing.expect_value(t, cask_removal_metadata_token("", "app"), "app")
}

@(test)
test_cask_installed_removal_metadata :: proc(t: ^testing.T) {
	// Forced upgrade alice/tools/app selecting the registry install
	// in Caskroom/alice-app: metadata must resolve from the receipt
	// (tap alice, token alice/app), not the requested token, and
	// known provenance gates artifact cleanup.
	meta, base, known := cask_installed_removal_metadata("alice/tools/app", "alice", "alice/app")
	testing.expect_value(t, meta, "alice/app")
	testing.expect_value(t, base, "app")
	testing.expect(t, known, "recorded tap is known provenance")
	// Bare recorded token qualified by the recorded tap.
	meta, base, known = cask_installed_removal_metadata("app", "alice/tools", "app")
	testing.expect_value(t, meta, "alice/tools/app")
	testing.expect_value(t, base, "app")
	testing.expect(t, known, "tap provenance known")
	// Recorded tap only: requested basename qualified by the tap.
	meta, base, known = cask_installed_removal_metadata("alice/tools/app", "alice", "")
	testing.expect_value(t, meta, "alice/app")
	testing.expect_value(t, base, "app")
	testing.expect(t, known, "tap-only provenance known")
	// Homebrew provenance fetches by bare token, still gated.
	meta, _, known = cask_installed_removal_metadata("app", "homebrew/cask", "app")
	testing.expect_value(t, meta, "app")
	testing.expect(t, known, "homebrew provenance known")
	// Unknown provenance keeps the requested token and the offline
	// fallback (known=false).
	meta, base, known = cask_installed_removal_metadata("alice/tools/app", "", "")
	testing.expect_value(t, meta, "alice/tools/app")
	testing.expect_value(t, base, "app")
	testing.expect(t, !known, "unknown provenance not gated")
	// Recorded bare token without a tap: fetch the recorded token,
	// but provenance is not established.
	meta, base, known = cask_installed_removal_metadata("alice/tools/app", "", "alice-app")
	testing.expect_value(t, meta, "alice-app")
	testing.expect_value(t, base, "alice-app")
	testing.expect(t, !known, "token-only provenance not gated")
}

@(test)
test_cask_removal_metadata_matches :: proc(t: ^testing.T) {
	// The recorded tap's own metadata establishes artifact cleanup.
	testing.expect(t, cask_removal_metadata_matches("bob/tools", "app", "bob/tools", "app", "app", "app"), "own tap")
	testing.expect(t, cask_removal_metadata_matches("bob/tools", "app", "Bob/Tools", "app", "app", "app"), "tap case-insensitive")
	testing.expect(t, cask_removal_metadata_matches("homebrew/cask", "app", "homebrew/cask", "app", "app", "app"), "homebrew")
	// Registry metadata for a basename directory: token is
	// qualified, directory retained as selected. New receipts
	// record registry: provenance; legacy receipts recorded the
	// bare owner prefix with the qualified token.
	testing.expect(t, cask_removal_metadata_matches("registry:bob", "bob/app", "registry:bob", "bob/app", "app", "app"), "registry owner")
	testing.expect(t, cask_removal_metadata_matches("registry:bob", "bob/app", "registry:bob", "bob/app", "app", "bob-app"), "registry flattened dir")
	testing.expect(t, cask_removal_metadata_matches("bob", "bob/app", "registry:bob", "bob/app", "app", "app"), "legacy registry receipt matches registry metadata")
	// Registry provenance is distinct from Ruby tap provenance:
	// a three-part registry token's owner prefix spells the tap
	// name, but neither source establishes the other's cleanup.
	testing.expect(t, cask_removal_metadata_matches("registry:ublue-os/tap", "ublue-os/tap/app", "registry:ublue-os/tap", "ublue-os/tap/app", "app", "app"), "three-part registry matches itself")
	testing.expect(t, !cask_removal_metadata_matches("registry:ublue-os/tap", "ublue-os/tap/app", "ublue-os/tap", "app", "app", "app"), "ruby tap metadata rejected for registry install")
	testing.expect(t, !cask_removal_metadata_matches("ublue-os/tap", "app", "registry:ublue-os/tap", "ublue-os/tap/app", "app", "app"), "registry metadata rejected for ruby tap install")
	testing.expect(t, !cask_removal_metadata_matches("ublue-os/tap", "ublue-os/tap/app", "ublue-os/tap", "app", "app", "app"), "ruby tap metadata rejected for legacy registry install")
	testing.expect(t, cask_removal_metadata_matches("ublue-os/tap", "ublue-os/tap/app", "registry:ublue-os/tap", "ublue-os/tap/app", "app", "app"), "registry metadata matches legacy registry install")
	// A same-named cask from another source does not: neither the
	// requesting tap, nor a registry suffix match for a homebrew
	// install, nor a tap that happens to share the registry token.
	testing.expect(t, !cask_removal_metadata_matches("bob/tools", "app", "alice/tools", "app", "app", "app"), "other tap rejected")
	testing.expect(t, !cask_removal_metadata_matches("homebrew/cask", "app", "someone", "someone/app", "app", "app"), "registry suffix rejected")
	testing.expect(t, !cask_removal_metadata_matches("bob", "bob/app", "bob/app", "app", "app", "app"), "tap sharing registry token rejected")
	// Unknown provenance on either side establishes nothing.
	testing.expect(t, !cask_removal_metadata_matches("", "", "bob/tools", "app", "app", "app"), "unknown recorded tap rejected")
	testing.expect(t, !cask_removal_metadata_matches("bob/tools", "app", "", "app", "app", "app"), "unknown fetched tap rejected")
	// Same tap, different cask (renamed/aliased upstream): the
	// installed artifacts are not established.
	testing.expect(t, !cask_removal_metadata_matches("bob/tools", "app", "bob/tools", "other", "app", "app"), "different token rejected")
	// Removal metadata token strips the registry prefix.
	testing.expect_value(t, cask_removal_metadata_token("registry:ublue-os/tap", "app"), "ublue-os/tap/app")
}

// When artifact cleanup cannot be established, conflicting-cask
// removal must stop before deleting the old directory, so the
// replacement does not proceed over orphaned artifacts.
@(test)
test_remove_conflicting_cask_leaves_dir_when_cleanup_unestablished :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-conflict-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(fmt.tprintf("%s/app/1.0", base), os.perm(0o755))

	old := installer.CASKROOM_DIR
	defer {
		installer.CASKROOM_DIR = old
	}
	installer.CASKROOM_DIR = base

	// An unsafe recorded tap cannot be resolved to metadata; the
	// installed directory must survive the refusal.
	testing.expect(t, !remove_conflicting_cask("app", "app", "../evil", "app"), "unsafe recorded tap refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/app/1.0", base)), "installed dir left in place")
	// A selected directory that is not an installed cask is not
	// deleted either (no offline-fallback removal in this path).
	_ = os.make_directory_all(fmt.tprintf("%s/shell", base), os.perm(0o755))
	testing.expect(t, !remove_conflicting_cask("shell", "shell", "bob/tools", "shell"), "non-installed dir refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/shell", base)), "non-installed dir left in place")
	// The caller recorded bob/tools/app, then a concurrent process
	// replaced the directory with charlie/tools/app before removal
	// captured its fingerprint baseline. Removal must revalidate
	// the caller's provenance and leave the replacement in place,
	// not fetch bob's artifact list and delete charlie's entry.
	_ = os.make_directory_all(fmt.tprintf("%s/app/.metadata", base), os.perm(0o755))
	receipt := fmt.tprintf("%s/app/.metadata/INSTALL_RECEIPT.json", base)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"charlie/tools","token":"app"}}`)
	testing.expect(t, !remove_conflicting_cask("app", "app", "bob/tools", "app"), "replaced provenance refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/app/1.0", base)), "replacement left in place")
	// Same tap, different recorded token: also a different cask
	// than the one the caller's metadata plan was made for.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"other-app"}}`)
	testing.expect(t, !remove_conflicting_cask("app", "app", "bob/tools", "app"), "different token refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/app/1.0", base)), "different-token install left in place")
}

@(test)
test_cask_expected_provenance_matches :: proc(t: ^testing.T) {
	// Exact recorded provenance matches, case-insensitively.
	testing.expect(t, cask_expected_provenance_matches("bob/tools", "app", "app", "bob/tools", "app"), "exact provenance")
	testing.expect(t, cask_expected_provenance_matches("bob/tools", "app", "app", "Bob/Tools", "App"), "case-insensitive")
	// A replacement from another tap, or with another token, or
	// with provenance erased, is not the recorded cask.
	testing.expect(t, !cask_expected_provenance_matches("bob/tools", "app", "app", "charlie/tools", "app"), "other tap rejected")
	testing.expect(t, !cask_expected_provenance_matches("bob/tools", "app", "app", "bob/tools", "other-app"), "other token rejected")
	testing.expect(t, !cask_expected_provenance_matches("bob/tools", "app", "app", "", ""), "erased provenance rejected")
	testing.expect(t, !cask_expected_provenance_matches("bob/tools", "bob/app", "app", "bob/tools", "app"), "token form change rejected")
	// Tap-only provenance: the plan assumes the basename token, so
	// an absent token or that basename (bare or qualified) matches,
	// but a token naming a different basename does not.
	testing.expect(t, cask_expected_provenance_matches("bob/tools", "", "app", "bob/tools", ""), "tap-only, token still absent")
	testing.expect(t, cask_expected_provenance_matches("bob/tools", "", "app", "bob/tools", "app"), "tap-only, assumed token")
	testing.expect(t, cask_expected_provenance_matches("bob/tools", "", "app", "bob/tools", "bob/app"), "tap-only, qualified assumed token")
	testing.expect(t, !cask_expected_provenance_matches("bob/tools", "", "app", "bob/tools", "other-app"), "tap-only, different token rejected")
	// No expectation always matches (by-token removal derives its
	// provenance from the directory itself).
	testing.expect(t, cask_expected_provenance_matches("", "", "app", "charlie/tools", "app"), "no expectation")
}

@(test)
test_get_all_versions_excludes_internal_backup_dirs :: proc(t: ^testing.T) {
	// A parked backup (.ubrew_bak_<version>) or staging dir beside
	// real kegs is recovery state, not an installed version:
	// `list --versions` must not report it, even when it is the
	// only trace of the old version during a forced switch.
	tmp, tmp_err := os.create_temp_file("", "ubrew-versions-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	dirs := []string{"1.0", "2.0", ".ubrew_bak_1.0", ".ubrew_stage_2.0"}
	for dir in dirs {
		_ = os.make_directory_all(fmt.tprintf("%s/foo/%s", base, dir), os.perm(0o755))
	}
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/foo/3.0", base), "file, not a keg")

	versions := get_all_versions("foo", base)
	defer {
		for v in versions {
			delete(v, context.allocator)
		}
		delete(versions)
	}
	testing.expect_value(t, len(versions), 2)
	if len(versions) == 2 {
		testing.expect_value(t, versions[0], "1.0")
		testing.expect_value(t, versions[1], "2.0")
	}
	latest := get_latest_version("foo", base)
	testing.expect_value(t, latest, "2.0")
	delete(latest, context.allocator)
}

@(test)
test_cask_installed_fingerprint_detects_replacement :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-fingerprint-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	dir := fmt.tprintf("%s/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", dir), os.perm(0o755))
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", dir)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	before := cask_installed_fingerprint(dir)
	testing.expect_value(t, cask_installed_fingerprint(dir), before)
	// Concurrent replacement by another tap's same-token cask.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"charlie/tools","token":"app"}}`)
	testing.expect(t, cask_installed_fingerprint(dir) != before, "receipt change must change fingerprint")
	// A new version directory is also a different install.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", dir), os.perm(0o755))
	testing.expect(t, cask_installed_fingerprint(dir) != before, "version change must change fingerprint")

	// Metadata-only install: the top level is just .metadata and
	// the receipt provenance is unchanged, so only the validated
	// metadata version entry separates 1.0 from its 2.0
	// replacement.
	meta_dir := fmt.tprintf("%s/meta", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata/1.0/20260101.000000/Casks", meta_dir), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/1.0/20260101.000000/Casks/meta.json", meta_dir), "{}\n")
	meta_receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", meta_dir)
	_ = os.write_entire_file_from_string(meta_receipt, `{"source":{"version":"1.0"}}`)
	meta_before := cask_installed_fingerprint(meta_dir)
	testing.expect_value(t, cask_installed_fingerprint(meta_dir), meta_before)
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata/2.0/20260102.000000/Casks", meta_dir), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/2.0/20260102.000000/Casks/meta.json", meta_dir), "{}\n")
	_ = os.remove_all(fmt.tprintf("%s/.metadata/1.0", meta_dir))
	meta_after := cask_installed_fingerprint(meta_dir)
	testing.expect(t, meta_after != meta_before, "metadata version change must change fingerprint")
	// An unvalidated metadata entry (another cask's caskfile) is
	// not a version of this install and must not move it.
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata/9.9/20260103.000000/Casks", meta_dir), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/9.9/20260103.000000/Casks/other.json", meta_dir), "{}\n")
	testing.expect_value(t, cask_installed_fingerprint(meta_dir), meta_after)
	// Receipt state is part of the identity: corrupt and absent
	// receipts do not fingerprint as the legacy receipt the plan
	// was made against.
	_ = os.write_entire_file_from_string(meta_receipt, "{not json")
	testing.expect(t, cask_installed_fingerprint(meta_dir) != meta_after, "unreadable receipt must change fingerprint")
	_ = os.remove(meta_receipt)
	testing.expect(t, cask_installed_fingerprint(meta_dir) != meta_after, "absent receipt must differ from legacy")
}

// Absent and legacy receipts keep unknown-provenance compatibility
// for qualified selection; an unreadable receipt refuses qualified
// selection, conflict replacement, and upgrade selection, while a
// plain uninstall of the exact directory still recovers.
@(test)
test_cask_receipt_state_distinguishes_unreadable :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-receipt-state-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
	}
	caskroom := installer.CASKROOM_DIR
	app_dir := fmt.tprintf("%s/app", caskroom)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", app_dir), os.perm(0o755))
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir)

	// Absent receipt: unknown provenance, qualified selection and
	// install classification keep legacy compatibility.
	_, _, state := cask_receipt_source(app_dir)
	testing.expect_value(t, state, Cask_Receipt_State.Absent)
	testing.expect_value(t, cask_entry_installed_dir(caskroom, "alice/tools/app"), app_dir)
	testing.expect_value(t, cask_install_conflict("alice/tools/app", "app", app_dir, "", "", state), Cask_Install_Conflict.None)

	// Valid legacy receipt (no provenance recorded): same.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"version":"1.0"}}`)
	_, _, state = cask_receipt_source(app_dir)
	testing.expect_value(t, state, Cask_Receipt_State.Legacy)
	testing.expect_value(t, cask_entry_installed_dir(caskroom, "alice/tools/app"), app_dir)
	testing.expect_value(t, cask_install_conflict("alice/tools/app", "app", app_dir, "", "", state), Cask_Install_Conflict.None)

	// Recorded provenance from another tap: identified conflict.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	recorded_tap, recorded_token, recorded_state := cask_receipt_source(app_dir)
	testing.expect_value(t, recorded_state, Cask_Receipt_State.Recorded)
	testing.expect_value(t, cask_entry_installed_dir(caskroom, "alice/tools/app"), "")
	testing.expect_value(t, cask_install_conflict("alice/tools/app", "app", app_dir, recorded_tap, recorded_token, recorded_state), Cask_Install_Conflict.Replace)
	// A qualified uninstall must not remove another source's
	// cask occupying the basename directory.
	testing.expect(t, !remove_cask_by_token("alice/tools/app", false), "qualified uninstall leaves other source's cask in place")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "other source's install untouched")

	// Corrupt receipt: unidentifiable, not legacy. Qualified
	// selection, replacement, and upgrade selection all refuse;
	// bundle cleanup preserves the directory it cannot identify.
	_ = os.write_entire_file_from_string(receipt, "{not json")
	_, _, state = cask_receipt_source(app_dir)
	testing.expect_value(t, state, Cask_Receipt_State.Unreadable)
	testing.expect_value(t, cask_entry_installed_dir(caskroom, "alice/tools/app"), "")
	testing.expect_value(t, cask_entry_unreadable_candidate(caskroom, "alice/tools/app"), app_dir)
	testing.expect(t, !cask_installed_form_provenance_matches("alice/tools/app", "app", app_dir), "unreadable receipt must not satisfy qualified entry")
	testing.expect_value(t, cask_install_conflict("alice/tools/app", "app", app_dir, "", "", state), Cask_Install_Conflict.Unreadable)
	kept := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&kept, "alice/tools/app", caskroom)
	testing.expect(t, kept["app"], "cleanup preserves unidentifiable directory")
	_, upgrade_installed, _, _, upgrade_consistent := cask_upgrade_selection(caskroom, "app")
	testing.expect_value(t, upgrade_installed, "app")
	testing.expect(t, !upgrade_consistent, "upgrade refuses unreadable receipt")
	testing.expect(t, !remove_conflicting_cask("app", "app", "bob/tools", "app"), "conflict removal refuses unreadable receipt")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "unidentifiable install left in place")
	testing.expect(t, !remove_cask_by_token("alice/tools/app", true), "qualified uninstall refuses unreadable candidate even forced")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "qualified refusal leaves directory in place")

	// Malformed provenance shapes are unreadable, not legacy.
	_ = os.write_entire_file_from_string(receipt, `{"source":"bob/tools"}`)
	_, _, state = cask_receipt_source(app_dir)
	testing.expect_value(t, state, Cask_Receipt_State.Unreadable)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":42,"token":"app"}}`)
	_, _, state = cask_receipt_source(app_dir)
	testing.expect_value(t, state, Cask_Receipt_State.Unreadable)

	// Plain uninstall of the exact directory still recovers
	// (directory-only), so a corrupt receipt cannot strand it.
	testing.expect(t, remove_cask_by_token("app", false), "plain uninstall recovers unreadable-receipt directory")
	testing.expect(t, !os.exists(app_dir), "recovered directory removed")
}

@(test)
test_cask_upgrade_removal_aborts_on_replacement :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Upgrade selects alice/tools/app, then a concurrent process
	// replaces the directory with bob/tools/app during the
	// confirmation prompt. Removal carrying the selection-time
	// directory + fingerprint must abort and leave the
	// replacement in place, not delete it and reinstall Alice's.
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-upgrade-replacement-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	dir := fmt.tprintf("%s/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", dir), os.perm(0o755))
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", dir)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)

	lookup_name, installed_name, fingerprint, current_version, consistent := cask_upgrade_selection(base, "alice/tools/app")
	testing.expect_value(t, lookup_name, "alice/tools/app")
	testing.expect_value(t, installed_name, "app")
	testing.expect(t, fingerprint != "", "selection captures a fingerprint")
	// Version comes from the same selected directory as the
	// fingerprint, revalidated after the read.
	testing.expect_value(t, current_version, "1.0")
	testing.expect(t, consistent, "stable selection is consistent")
	// A newer version dir is the current version of the same
	// selection, paired with its new fingerprint.
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", dir), os.perm(0o755))
	_, _, fingerprint2, current_version2, consistent2 := cask_upgrade_selection(base, "alice/tools/app")
	testing.expect_value(t, current_version2, "2.0")
	testing.expect(t, consistent2 && fingerprint2 != fingerprint, "newer install captured as one selection")
	_ = os.remove_all(fmt.tprintf("%s/2.0", dir))

	old := installer.CASKROOM_DIR
	defer {
		installer.CASKROOM_DIR = old
	}
	installer.CASKROOM_DIR = base

	// Concurrent replacement by another tap's same-token cask.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	testing.expect(t, !remove_cask_installed("alice/tools/app", installed_name, "", true, false, fingerprint),
		"removal aborts when the selected cask was replaced")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", dir)), "replacement left in place")
}

@(test)
test_cask_upgrade_lock_flats :: proc(t: ^testing.T) {
	// The upgrade holds the lock across removal and install:
	// one directory when both name it, otherwise both in sorted
	// order so concurrent upgrades cannot deadlock.
	first, second := cask_upgrade_lock_flats("app", "app")
	testing.expect_value(t, first, "app")
	testing.expect_value(t, second, "")
	first, second = cask_upgrade_lock_flats("alice-tools-app", "app")
	testing.expect_value(t, first, "alice-tools-app")
	testing.expect_value(t, second, "app")
	first, second = cask_upgrade_lock_flats("app", "alice-tools-app")
	testing.expect_value(t, first, "alice-tools-app")
	testing.expect_value(t, second, "app")

	// Occupied replacement directory: absent and empty
	// directories may receive the upgrade; anything already
	// there (an installed cask's version dir, a stray file, a
	// non-directory entry) must reject it before removal.
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-replacement-*")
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
	testing.expect(t, !cask_replacement_dir_occupied(fmt.tprintf("%s/absent", base)), "absent replacement dir is not occupied")
	_ = os.make_directory_all(fmt.tprintf("%s/empty", base), os.perm(0o755))
	testing.expect(t, !cask_replacement_dir_occupied(fmt.tprintf("%s/empty", base)), "empty replacement dir is not occupied")
	_ = os.make_directory_all(fmt.tprintf("%s/app/1.0", base), os.perm(0o755))
	testing.expect(t, cask_replacement_dir_occupied(fmt.tprintf("%s/app", base)), "installed replacement dir is occupied")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/stray", base), "x")
	testing.expect(t, cask_replacement_dir_occupied(fmt.tprintf("%s/stray", base)), "non-directory replacement entry is occupied")
	_ = os.symlink(fmt.tprintf("%s/empty", base), fmt.tprintf("%s/linked", base))
	testing.expect(t, cask_replacement_dir_occupied(fmt.tprintf("%s/linked", base)), "symlink replacement entry is occupied")
}


// A cask whose recorded source metadata can no longer be fetched
// must still be uninstallable: plain uninstall recovers by
// removing the Caskroom directory alone (with a warning), while
// a replacement removal refuses and leaves it in place. Fetched
// metadata that mismatches is refused by the match check, never
// recovered over.
@(test)
test_cask_metadata_unavailable_recovery :: proc(t: ^testing.T) {
	testing.expect(t, cask_metadata_unavailable_action(true, true) == .Remove_Directory_Only, "known provenance, plain uninstall recovers")
	testing.expect(t, cask_metadata_unavailable_action(true, false) == .Refuse, "known provenance, replacement refuses")
	testing.expect(t, cask_metadata_unavailable_action(false, true) == .Remove_Directory_Only, "unknown provenance, plain uninstall recovers")
	testing.expect(t, cask_metadata_unavailable_action(false, false) == .Remove_Directory_Only, "unknown provenance fallback unchanged")

	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-recovery-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
	}

	// Known-provenance install (receipt tap bob/tools) whose
	// source vanished: directory-only recovery removes it.
	app_dir := fmt.tprintf("%s/Caskroom/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata/1.0/20260101.000000/Casks", app_dir), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/1.0/20260101.000000/Casks/app.json", app_dir), "{}\n")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir), `{"source":{"tap":"bob/tools","token":"app"},"uninstall_artifacts":[]}`)
	fingerprint := cask_installed_fingerprint(app_dir)
	// A directory that changed since selection is not recovered
	// over: the fingerprint revalidation under the lock refuses.
	testing.expect(t, !remove_cask_directory_only(app_dir, "app", "app", fmt.tprintf("%s-changed", fingerprint), "", "", "", "app", false), "changed directory refused")
	testing.expect(t, os.is_dir(app_dir), "changed directory left in place")
	testing.expect(t, remove_cask_directory_only(app_dir, "app", "app", fingerprint, "", "", "", "app", false), "known-provenance directory recovered")
	testing.expect(t, !os.exists(app_dir), "recovered directory removed")

	// Metadata-only install (caskfile, no version directory)
	// recovers too; it is a genuine install, not a shell.
	meta_dir := fmt.tprintf("%s/Caskroom/meta", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata/latest/20260101.000000/Casks", meta_dir), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/latest/20260101.000000/Casks/meta.json", meta_dir), "{}\n")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", meta_dir), `{"source":{"tap":"charlie/tools","token":"meta"}}`)
	testing.expect(t, remove_cask_directory_only(meta_dir, "meta", "meta", cask_installed_fingerprint(meta_dir), "", "", "", "meta", false), "metadata-only directory recovered")
	testing.expect(t, !os.exists(meta_dir), "metadata-only directory removed")

	// A directory with no install evidence is not deleted.
	shell_dir := fmt.tprintf("%s/Caskroom/shell", base)
	_ = os.make_directory_all(fmt.tprintf("%s/whatever", shell_dir), os.perm(0o755))
	testing.expect(t, !remove_cask_directory_only(shell_dir, "shell", "shell", cask_installed_fingerprint(shell_dir), "", "", "", "shell", false), "non-install directory refused")
	testing.expect(t, os.is_dir(shell_dir), "non-install directory left in place")
}

// Batch force-install and reinstall share install_fetched_cask
// with install-by-token: the installed receipt is compared
// before anything is removed, under the per-cask lock, instead
// of handing the requested cask to the low-level remover keyed
// by flattened name.
@(test)
test_install_fetched_cask_provenance_replacement :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-cask-fetched-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	old_cache := installer.CACHE_DIR
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	installer.CACHE_DIR = fmt.tprintf("%s/cache", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
		installer.CACHE_DIR = old_cache
	}

	app_dir := fmt.tprintf("%s/Caskroom/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", app_dir), os.perm(0o755))
	receipt := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)

	// Qualified request over another source's same-directory
	// cask: a verified replacement (removed by its recorded
	// provenance), not "already installed" and not a blind
	// flattened-name removal. A bare request classifies as no
	// conflict; its forced removal resolves metadata from the
	// installed receipt instead (remove_cask_installed).
	testing.expect(t, cask_install_conflict("alice/tools/app", "app", app_dir, "bob/tools", "app") == .Replace, "cross-source qualified request replaces")
	testing.expect(t, cask_install_conflict("app", "app", app_dir, "bob/tools", "app") == .None, "bare request defers to receipt-provenance removal")
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)
	testing.expect(t, cask_install_conflict("alice/tools/app", "app", app_dir, "alice/tools", "app") == .None, "same-source request is no conflict")

	artifacts := []cask.Artifact{cask.Binary_Artifact{source = "app", target = "app"}}
	requested := cask.Cask{token = "app", url = "https://example.invalid/app.zip", artifacts = artifacts}

	// Recorded token proves a different cask but no tap is
	// recorded: forced replacement refuses and leaves the
	// installed directory (and its artifacts) in place rather
	// than removing it by flattened name.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"token":"other-app"}}`)
	testing.expect(t, cask_install_conflict("alice/tools/app", "app", app_dir, "", "other-app") == .Unverifiable, "token-only conflict is unverifiable")
	testing.expect(t, !install_fetched_cask(requested, "alice/tools/app", true), "unverifiable forced replacement refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "unverifiable install left in place")

	// Same provenance, no force: already installed, no
	// reinstall attempted.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)
	testing.expect(t, install_fetched_cask(requested, "alice/tools/app", false), "same cask already installed")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "already-installed directory untouched")

	// Cross-tap conflict without --force: replacement is not
	// atomic and a failed install would not restore the
	// displaced cask, so a plain qualified install must refuse
	// and leave the other tap's cask in place. Only explicit
	// --force authorizes the removal (host-checked first).
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	testing.expect(t, !install_fetched_cask(requested, "alice/tools/app", false), "conflict replacement without force refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "conflicting install left in place without force")
	testing.expect(t, cask_replacement_needs_host_check(.Replace, false), "conflict checks host before force refusal")
	testing.expect(t, cask_replacement_needs_host_check(.Replace, true), "forced conflict removal checks host first")
	testing.expect(t, !cask_replacement_needs_host_check(.Unreadable, true), "unreadable occupant removes nothing")
	testing.expect(t, !cask_replacement_needs_host_check(.Unverifiable, true), "unverifiable occupant removes nothing")

	// Unreadable receipt: the occupant is unidentifiable, so
	// replacement refuses even with --force.
	_ = os.write_entire_file_from_string(receipt, "{not json")
	testing.expect(t, !install_fetched_cask(requested, "alice/tools/app", false), "unreadable occupant refused")
	testing.expect(t, !install_fetched_cask(requested, "alice/tools/app", true), "unreadable occupant refused even forced")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "unidentifiable install left in place")

	// A replacement whose declared checksum did not resolve
	// is rejected by prefetch before either removal branch
	// (forced same-source reinstall and cross-tap replace
	// alike): the working installation stays in place instead
	// of being removed before install_cask_locked's checksum
	// gate refuses the replacement.
	unresolved := requested
	unresolved.sha256_declared = true
	unresolved.sha256 = ""
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)
	testing.expect(t, !install_fetched_cask(unresolved, "alice/tools/app", true), "unresolved-checksum forced reinstall refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "working install left in place on unresolved checksum")
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app"}}`)
	testing.expect(t, !install_fetched_cask(unresolved, "alice/tools/app", true), "unresolved-checksum cross-tap replacement refused")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "conflicting install left in place on unresolved checksum")

	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app"}}`)
	when ODIN_OS == .Linux {
		// Host-incompatible replacement is rejected before the
		// forced removal, leaving the working install in place.
		incompatible := requested
		incompatible.url = "https://example.invalid/app.dmg"
		testing.expect(t, !install_fetched_cask(incompatible, "alice/tools/app", true), "incompatible forced replacement refused")
		testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", app_dir)), "working install left in place")
	}
}

@(test)
test_remove_formula_retains_keg_when_link_cleanup_fails :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Incomplete shared-prefix link cleanup (here: the claimed
	// removal cannot rename in a read-only prefix/bin) must
	// retain the keg and report failure, not delete the keg
	// beneath the surviving owned link and report success.
	// Root bypasses chmod, so the failure half is non-root only.
	if posix.getuid() == 0 {
		return
	}
	tmp, tmp_err := os.create_temp_file("", "ubrew-remove-link-cleanup-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	defer {
		_ = os.chmod(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
		_ = os.remove_all(base)
		delete(base, context.allocator)
	}
	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	old_prefix := installer.PREFIX
	old_hb_prefix := installer.HOMEBREW_PREFIX
	old_hist := history.HISTORY_FILE
	installer.UBREW_ROOT = base
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	history.HISTORY_FILE = fmt.tprintf("%s/db/history.json", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
		history.HISTORY_FILE = old_hist
	}
	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(fmt.tprintf("%s/bin", keg), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/bin/tool", keg), "x")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{\"source\":\"ubrew\"}")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	testing.expect(t, os.symlink(fmt.tprintf("%s/bin/tool", keg), fmt.tprintf("%s/prefix/bin/tool", base)) == nil, "seed prefix link")
	testing.expect(t, os.symlink(keg, fmt.tprintf("%s/prefix/opt/foo", base)) == nil, "seed opt link")
	testing.expect(t, os.chmod(fmt.tprintf("%s/prefix/bin", base), os.perm(0o555)) == nil, "prefix bin made read-only")

	testing.expect(t, !remove_formula("foo", false), "uninstall reports failure when link cleanup is incomplete")
	testing.expect(t, os.is_dir(keg), "keg retained beneath surviving link")
	testing.expect(t, os.exists(fmt.tprintf("%s/prefix/bin/tool", base)), "owned link retained")
	testing.expect(t, os.exists(fmt.tprintf("%s/prefix/opt/foo", base)), "opt link preserved for retry")

	_ = os.chmod(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
	testing.expect(t, remove_formula("foo", false), "uninstall succeeds once link cleanup can complete")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo", base)), "keg removed on retry")
	testing.expect(t, !os.exists(fmt.tprintf("%s/prefix/bin/tool", base)), "prefix link removed on retry")
}

@(test)
test_autoremove_pending_candidates_drops_failed :: proc(t: ^testing.T) {
	// A candidate whose removal failed (e.g. deferred recovery
	// unreadable) must not be reselected on the next pass, or
	// autoremove loops forever on the still-installed formula.
	candidates := []string{"aaa", "bbb", "ccc"}
	failed := make(map[string]bool, context.temp_allocator)
	failed["bbb"] = true
	pending := autoremove_pending_candidates(candidates, failed)
	testing.expect_value(t, len(pending), 2)
	if len(pending) == 2 {
		testing.expect_value(t, pending[0], "aaa")
		testing.expect_value(t, pending[1], "ccc")
	}
	failed["aaa"] = true
	failed["ccc"] = true
	testing.expect_value(t, len(autoremove_pending_candidates(candidates, failed)), 0)
}

@(test)
test_remove_formula_history_only_obligation_does_not_block_removal :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	// This test also rebinds history.HISTORY_FILE, so it must hold
	// hist_test_mutex too (same lock order as the tina_install
	// tests): without it, parallel history tests rebind
	// HISTORY_FILE mid-test and both sides read each other's file.
	sync.guard(&hist_test_mutex)
	// A previous install's unsettled history must not keep the
	// keg in service when history is unwritable: removal
	// proceeds, and its Uninstall queues behind the pending
	// Install so history stays in operation order. Also covers
	// the in-process obligation ack: retire retains the
	// obligation, ack drains it under the formula lock.
	tmp, tmp_err := os.create_temp_file("", "ubrew-history-only-remove-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	defer {
		_ = os.chmod(fmt.tprintf("%s/db", base), os.perm(0o755))
		_ = os.remove_all(base)
		delete(base, context.allocator)
	}
	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	old_prefix := installer.PREFIX
	old_hb_prefix := installer.HOMEBREW_PREFIX
	old_hist := history.HISTORY_FILE
	installer.UBREW_ROOT = base
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	history.HISTORY_FILE = fmt.tprintf("%s/db/history.json", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
		history.HISTORY_FILE = old_hist
	}

	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{\"source\":\"ubrew\"}")
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		old_version = "0.9",
		force = true,
		attempt_mutated = false,
		snapshot_name = "foo",
		target_committed = true,
		history_install_pending = true,
		history_uninstall_pending = true,
		removed_version = "0.9",
		removed_ubrew_owned = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "seed history-only obligation")
	testing.expect(t, deferred_history_only("foo"), "seeded payload is history-only")

	// History unwritable deterministically, independent of
	// privileges: a directory at HISTORY_FILE cannot be read as
	// history (load_checked fails, writers refuse) even as root,
	// where chmod 0555 would not bind. db/ itself stays writable
	// so deferred recovery and the formula lock still work.
	// Preserve any existing history file and restore it before
	// draining.
	_ = os.make_directory_all(fmt.tprintf("%s/db/locks", base), os.perm(0o755))
	history_backup := fmt.tprintf("%s/db/history.json.preserved", base)
	had_history := os.exists(history.HISTORY_FILE)
	if had_history {
		testing.expect(t, os.rename(history.HISTORY_FILE, history_backup) == nil, "preserve existing history file")
	}
	testing.expect(t, os.make_directory_all(history.HISTORY_FILE, os.perm(0o755)) == nil, "obstruct history path with directory")
	testing.expect(t, remove_formula("foo", false), "history-only failure does not block keg removal")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo", base)), "keg removed despite unwritable history")
	testing.expect(t, has_pending_deferred_recovery("foo"), "history remains pending while obstructed")
	_ = os.remove_all(history.HISTORY_FILE)
	if had_history {
		testing.expect(t, os.rename(history_backup, history.HISTORY_FILE) == nil, "restore preserved history file")
	}

	testing.expect(t, consume_deferred_recovery("foo"), "obligations drain once history is writable")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo := entries["foo"]
	testing.expect_value(t, len(foo), 3)
	if len(foo) == 3 {
		testing.expect(t, foo[0].action == "uninstall" && foo[0].version == "0.9", "forced-removal Uninstall first")
		testing.expect(t, foo[1].action == "install" && foo[1].version == "1.0", "pending Install before removal Uninstall")
		testing.expect(t, foo[2].action == "uninstall" && foo[2].version == "1.0", "queued removal Uninstall last")
	}

	// In-process obligation: retire retains it, ack settles it.
	bar_keg := fmt.tprintf("%s/Cellar/bar/1.0", base)
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	rep := Install_Kernel_Report{removed_existing = true, removed_version = "0.9", removed_ubrew_owned = true}
	retire_standalone_recovery("bar", "1.0", "0.9", true, Keg_Repair_Snapshots{name = "bar"}, &rep, true, true, true, true)
	testing.expect(t, rep.history_obligation_retained, "retire retains in-process obligation")
	handled, settled := ack_kernel_history_obligation("bar", &rep)
	testing.expect(t, handled && settled, "ack drains obligation under the formula lock")
	testing.expect(t, !has_pending_deferred_recovery("bar"), "obligation retired after ack")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	bar := entries2["bar"]
	testing.expect_value(t, len(bar), 2)
	if len(bar) == 2 {
		testing.expect(t, bar[0].action == "uninstall" && bar[0].version == "0.9", "removal Uninstall recorded first")
		testing.expect(t, bar[1].action == "install" && bar[1].version == "1.0", "Install recorded after Uninstall")
	}

	// Qualified names drain the same obligation: retire retains
	// it instead of deleting the payload, and the ack records
	// Uninstall then Install under the formula lock, so a
	// competing install cannot record first.
	qual_keg := fmt.tprintf("%s/Cellar/alice/tools/foo/1.0", base)
	_ = os.make_directory_all(qual_keg, os.perm(0o755))
	qual_rep := Install_Kernel_Report{removed_existing = true, removed_version = "0.9", removed_ubrew_owned = true, history_event_id = "deferred:alice/tools/foo:test"}
	retire_standalone_recovery("alice/tools/foo", "1.0", "0.9", true, Keg_Repair_Snapshots{name = "alice/tools/foo"}, &qual_rep, true, true, true, true)
	testing.expect(t, qual_rep.history_obligation_retained, "retire retains qualified obligation")
	testing.expect(t, has_pending_deferred_recovery("alice/tools/foo"), "qualified obligation pending")
	qual_handled, qual_settled := ack_kernel_history_obligation("alice/tools/foo", &qual_rep)
	testing.expect(t, qual_handled && qual_settled, "ack drains qualified obligation")
	testing.expect(t, !has_pending_deferred_recovery("alice/tools/foo"), "qualified obligation retired after ack")
	names_q, entries_q := history.load(context.allocator)
	defer history.destroy(&names_q, &entries_q)
	qual := entries_q["alice/tools/foo"]
	testing.expect_value(t, len(qual), 2)
	if len(qual) == 2 {
		testing.expect(t, qual[0].action == "uninstall" && qual[0].version == "0.9", "qualified removal Uninstall first")
		testing.expect(t, qual[1].action == "install" && qual[1].version == "1.0", "qualified Install after Uninstall")
	}

	// Completed install interrupted before recovery retirement:
	// the payload still carries attempt_mutated/removal flags.
	// Consume finishes recovery but cannot record history
	// (obstructed again), retaining a history-only payload;
	// remove_formula must judge that post-consume state and
	// remove the keg instead of refusing over pending history.
	mut_keg := fmt.tprintf("%s/Cellar/mutated/1.0", base)
	_ = os.make_directory_all(mut_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", mut_keg), "{\"source\":\"ubrew\"}")
	mut_payload := Deferred_Recovery_Payload{
		pid = 4243,
		name = "mutated",
		version = "1.0",
		old_version = "0.9",
		force = true,
		attempt_mutated = true,
		removal_in_progress = true,
		snapshot_name = "mutated",
		target_committed = true,
		history_install_pending = true,
		history_uninstall_pending = true,
		removed_version = "0.9",
		removed_ubrew_owned = true,
	}
	testing.expect(t, persist_deferred_recovery(base, mut_payload), "seed mutated payload")
	testing.expect(t, !deferred_history_only("mutated"), "mutated payload is not history-only before consume")
	had_history2 := os.exists(history.HISTORY_FILE)
	if had_history2 {
		testing.expect(t, os.rename(history.HISTORY_FILE, history_backup) == nil, "preserve history file again")
	}
	testing.expect(t, os.make_directory_all(history.HISTORY_FILE, os.perm(0o755)) == nil, "obstruct history path again")
	testing.expect(t, remove_formula("mutated", false), "post-consume history-only state does not block removal")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/mutated", base)), "recovered keg removed despite pending history")
	testing.expect(t, deferred_history_only("mutated"), "retained payload is history-only after consume")
	_ = os.remove_all(history.HISTORY_FILE)
	if had_history2 {
		testing.expect(t, os.rename(history_backup, history.HISTORY_FILE) == nil, "restore history file again")
	}
	testing.expect(t, consume_deferred_recovery("mutated"), "mutated obligations drain once history is writable")

	// Removal obligation published before deletion
	// (removal_pending): while the keg still exists consume must
	// not settle its Uninstall, and a retry finds the same
	// record instead of queueing a second one. Once the keg is
	// gone, absence proves completion and the Uninstall settles
	// even though removal_pending was never cleared.
	baz_keg := fmt.tprintf("%s/Cellar/baz/2.0", base)
	_ = os.make_directory_all(baz_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", baz_keg), "{\"source\":\"ubrew\"}")
	obligation_path, queued := queue_removal_history_obligation("baz", "2.0")
	testing.expect(t, queued, "removal obligation queued before deletion")
	defer if len(obligation_path) > 0 {
		delete(obligation_path, context.allocator)
	}
	if existing, found := pending_removal_obligation("baz", "2.0"); found {
		testing.expect_value(t, existing, obligation_path)
		delete(existing, context.allocator)
	} else {
		testing.expect(t, false, "pending removal obligation found for retry")
	}
	testing.expect(t, !consume_deferred_recovery("baz"), "unfinished removal does not settle")
	testing.expect(t, has_pending_deferred_recovery("baz"), "unfinished removal obligation retained")
	_ = os.remove_all(fmt.tprintf("%s/Cellar/baz", base))
	testing.expect(t, consume_deferred_recovery("baz"), "completed removal settles by keg absence")
	testing.expect(t, !has_pending_deferred_recovery("baz"), "removal obligation consumed")
	names3, entries3 := history.load(context.allocator)
	defer history.destroy(&names3, &entries3)
	baz := entries3["baz"]
	testing.expect_value(t, len(baz), 1)
	if len(baz) == 1 {
		testing.expect(t, baz[0].action == "uninstall" && baz[0].version == "2.0", "queued removal Uninstall recorded once")
	}
}

@(test)
test_upgrade_selection_version_allowed :: proc(t: ^testing.T) {
	// Absent, old (skipped relinking), and new (normal linked
	// result) selections may be finalized over; a third version
	// selected after the install released the formula lock may not.
	testing.expect(t, upgrade_selection_version_allowed("", "1.0", "2.0"), "absent selection")
	testing.expect(t, upgrade_selection_version_allowed("1.0", "1.0", "2.0"), "old selection")
	testing.expect(t, upgrade_selection_version_allowed("2.0", "1.0", "2.0"), "new selection")
	testing.expect(t, !upgrade_selection_version_allowed("3.0", "1.0", "2.0"), "third selection rejected")
}

// Upgrade finalization runs after the install kernel released the
// formula lock: a concurrent forced install may have removed the
// new keg or selected a third version in between. Finalize must
// revalidate under the lock and write nothing in either case,
// while the normal old-selection state still finalizes.
@(test)
test_finalize_formula_upgrade_revalidates_under_lock :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-upgrade-finalize-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	old_prefix := installer.PREFIX
	old_hb_prefix := installer.HOMEBREW_PREFIX
	installer.UBREW_ROOT = base
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	versions := []string{"1.0", "2.0", "3.0"}
	for version in versions {
		_ = os.make_directory_all(fmt.tprintf("%s/Cellar/foo/%s", base, version), os.perm(0o755))
	}

	// Target keg removed by a concurrent forced install: no
	// dangling linked record/opt links, old keg retained.
	testing.expect(t, !finalize_formula_upgrade("foo", "1.0", "9.9"), "missing target refused")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/1.0", base)), "old keg retained on missing target")

	// A third version selected after our install: finalize must
	// not overwrite that selection or delete the old keg.
	testing.expect(t, installer.write_linked_keg_record("foo", "3.0"), "seed third-version record")
	testing.expect(t, installer.write_opt_links("foo", "3.0"), "seed third-version opt links")
	testing.expect(t, !finalize_formula_upgrade("foo", "1.0", "2.0"), "third-version selection refused")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "3.0")
	if target, err := os.read_link(fmt.tprintf("%s/prefix/opt/foo", base), context.temp_allocator); err == nil {
		testing.expect_value(t, target, fmt.tprintf("%s/Cellar/foo/3.0", base))
	} else {
		testing.expect(t, false, "opt link readable after refused finalize")
	}
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/1.0", base)), "old keg retained on third-version selection")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/2.0", base)), "new keg retained on third-version selection")

	// Normal state (selection still at the old version, as when
	// relinking was skipped): records repoint at the new keg and
	// the old keg is deleted.
	testing.expect(t, installer.write_linked_keg_record("foo", "1.0"), "seed old-version record")
	testing.expect(t, installer.write_opt_links("foo", "1.0"), "seed old-version opt links")
	testing.expect(t, finalize_formula_upgrade("foo", "1.0", "2.0"), "old-selection finalize succeeds")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "2.0")
	if target, err := os.read_link(fmt.tprintf("%s/prefix/opt/foo", base), context.temp_allocator); err == nil {
		testing.expect_value(t, target, fmt.tprintf("%s/Cellar/foo/2.0", base))
	} else {
		testing.expect(t, false, "opt link readable after finalize")
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/1.0", base)), "old keg deleted")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/2.0", base)), "new keg retained")

	// A qualified request (alice/tools/foo) installs under the
	// canonical keg Cellar/foo: finalize must judge and write
	// the canonical keg paths and records, not
	// Cellar/alice/tools/foo (which does not exist, so the
	// upgrade failed after the new version was installed and
	// the old keg and stale records stayed).
	_ = os.make_directory_all(fmt.tprintf("%s/Cellar/foo/1.0", base), os.perm(0o755))
	testing.expect(t, installer.write_linked_keg_record("foo", "1.0"), "seed old-version record for qualified finalize")
	testing.expect(t, installer.write_opt_links("foo", "1.0"), "seed old-version opt links for qualified finalize")
	testing.expect(t, finalize_formula_upgrade("alice/tools/foo", "1.0", "2.0"), "qualified-name finalize succeeds")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "2.0")
	if target, err := os.read_link(fmt.tprintf("%s/prefix/opt/foo", base), context.temp_allocator); err == nil {
		testing.expect_value(t, target, fmt.tprintf("%s/Cellar/foo/2.0", base))
	} else {
		testing.expect(t, false, "opt link readable after qualified finalize")
	}
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/1.0", base)), "old keg deleted by qualified finalize")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/alice", base)), "no qualified keg tree created")
}

@(test)
test_remove_cask_uses_installed_artifact_manifest :: proc(t: ^testing.T) {
	// Installed v1 created tool-old (link) and a stale copy;
	// the fetched v2 declares only tool-new. Removal must use
	// the installed version's manifest (plus the owned-link
	// sweep), not just the fetched list, or tool-old is left
	// dangling into the deleted Caskroom directory.
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	base := fmt.tprintf("%s/ubrew-cask-manifest-remove-%d", strings.trim_right(tmp_dir, "/"), os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)

	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	old_bin := installer.BIN_DIR
	old_home := os.get_env("HOME", context.temp_allocator)
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	installer.BIN_DIR = fmt.tprintf("%s/bin", base)
	_ = os.set_env("HOME", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
		installer.BIN_DIR = old_bin
		_ = os.set_env("HOME", old_home)
	}

	app_dir := fmt.tprintf("%s/Caskroom/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", app_dir), os.perm(0o755))
	_ = os.make_directory_all(installer.BIN_DIR, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/tool-old", app_dir), "old")
	_ = os.symlink(fmt.tprintf("%s/1.0/tool-old", app_dir), fmt.tprintf("%s/tool-old", installer.BIN_DIR))
	stale_copy := fmt.tprintf("%s/share/tool-old.txt", base)
	_ = os.make_directory_all(fmt.tprintf("%s/share", base), os.perm(0o755))
	_ = os.write_entire_file_from_string(stale_copy, "stale")
	receipt := fmt.tprintf(
		`{{"source":{{"tap":"alice/tools","token":"app","version":"1.0"}},"ubrew_artifacts":[{{"path":%q}},{{"path":%q,"digest":"a03f2386ae06b21109577020844df367857b72c2fcce384c1896fed98a89c82b"}}]}}`,
		fmt.tprintf("%s/tool-old", installer.BIN_DIR), stale_copy,
	)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir), receipt)

	artifacts := []cask.Artifact{cask.Binary_Artifact{source = "tool-new", target = "tool-new"}}
	fetched := cask.Cask{token = "app", version = "2.0", url = "https://example.invalid/app.tar.gz", artifacts = artifacts}
	testing.expect(t, installer.remove_cask_locked(fetched, "app"), "removal succeeds")
	_, link_err := os.read_link(fmt.tprintf("%s/tool-old", installer.BIN_DIR), context.temp_allocator)
	testing.expect(t, link_err != nil, "installed version's tool-old link removed")
	testing.expect(t, !os.exists(stale_copy), "installed version's stale copy removed")
	testing.expect(t, !os.exists(app_dir), "Caskroom directory removed")
}

@(test)
test_retire_standalone_recovery_reports_persist_failure :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	// The kernel's marker-retention decision keys off this
	// result: a failed obligation persist with an earlier
	// obligation already retained leaves history_failed false
	// (the pre-mutation payload survives), so the return value
	// is the only signal both final writes failed.
	tmp, tmp_err := os.create_temp_file("", "ubrew-retire-")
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
	installer.UBREW_ROOT = base
	defer installer.UBREW_ROOT = old_root

	rep := Install_Kernel_Report{
		history_obligation_retained = true,
		history_event_id = "deferred:foo:4242:attempt-1",
	}
	snap: Keg_Repair_Snapshots
	defer deferred_recovery_persist_fail_next = 0
	deferred_recovery_persist_fail_next = 1
	testing.expect(t, !retire_standalone_recovery("foo", "2.0", "1.0", false, snap, &rep, true, true, true, true), "failed persist reports false")
	testing.expect(t, !rep.history_failed, "earlier retained obligation keeps history_failed false")
	testing.expect(t, retire_standalone_recovery("foo", "2.0", "1.0", false, snap, &rep, true, true, true, true), "successful persist reports true")
}

// Bundle installation reports its outcome so the command can
// fail (and skip the lockfile) when an entry fails to install,
// instead of exiting successfully over a missing entry.
@(test)
test_bundle_install_entries_reports_outcome :: proc(t: ^testing.T) {
	testing.expect(t, bundle_install_entries(nil, false), "empty bundle succeeds")
	skipped := []Brewfile_Entry{{kind = "mas", name = "12345"}}
	testing.expect(t, bundle_install_entries(skipped, false), "unsupported entries are skipped, not failures")
}

// A rack holding only parked recovery state is not a usable
// install bundle may skip with "Using": the formula must route
// through the install kernel to recover.
@(test)
test_bundle_formula_usable_requires_usable_keg :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-bundle-usable-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	installer.UBREW_ROOT = base
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
	}
	rack := fmt.tprintf("%s/foo", installer.CELLAR_DIR)
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", rack), os.perm(0o755))
	testing.expect(t, !bundle_formula_usable("foo"), "parked-only rack is not usable")
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", rack), os.perm(0o755))
	testing.expect(t, bundle_formula_usable("foo"), "usable keg with no pending recovery")
	testing.expect(t, !bundle_formula_usable("missing"), "absent formula is not usable")
}

// An upgrade replacement must provably come from the installed
// cask's recorded source: a tap replacement over a registry
// install (owner-only recorded tap) is refused even though
// removal metadata could fall back to the registry record.
@(test)
test_cask_upgrade_replacement_matches :: proc(t: ^testing.T) {
	testing.expect(t, cask_upgrade_replacement_matches("alice", "alice/tools/app", "alice", "alice/tools/app", "alice-tools-app"),
		"registry replacement matches registry install")
	testing.expect(t, !cask_upgrade_replacement_matches("alice", "alice/tools/app", "alice/tools", "app", "alice-tools-app"),
		"tap replacement over registry install refused")
	testing.expect(t, cask_upgrade_replacement_matches("alice/tools", "app", "alice/tools", "app", "app"),
		"tap replacement matches tap install")
	testing.expect(t, !cask_upgrade_replacement_matches("alice/tools", "app", "bob/tools", "app", "app"),
		"other tap replacement refused")
	testing.expect(t, cask_upgrade_replacement_matches("", "", "alice/tools", "app", "app"),
		"unknown recorded provenance allows")
	testing.expect(t, cask_upgrade_replacement_matches("homebrew/cask", "app", "homebrew/cask", "app", "app"),
		"homebrew replacement matches")
	// Three-part registry install vs Ruby tap replacement (and
	// the reverse): identical owner spelling, different source.
	testing.expect(t, !cask_upgrade_replacement_matches("registry:ublue-os/tap", "ublue-os/tap/app", "ublue-os/tap", "app", "app"),
		"ruby tap replacement over registry install refused")
	testing.expect(t, cask_upgrade_replacement_matches("registry:ublue-os/tap", "ublue-os/tap/app", "registry:ublue-os/tap", "ublue-os/tap/app", "app"),
		"registry replacement matches registry install")
	testing.expect(t, !cask_upgrade_replacement_matches("ublue-os/tap", "app", "registry:ublue-os/tap", "ublue-os/tap/app", "app"),
		"registry replacement over ruby tap install refused")
	// Upgrade lookup preserves the recorded source: registry
	// receipts (explicit or legacy shape) fetch from the
	// registry, tap and homebrew receipts do not.
	testing.expect(t, cask_upgrade_fetch_is_registry("registry:alice/tools", "alice/tools/app"), "explicit registry receipt")
	testing.expect(t, cask_upgrade_fetch_is_registry("alice", "alice/app"), "legacy registry receipt")
	testing.expect(t, cask_upgrade_fetch_is_registry("ublue-os/tap", "ublue-os/tap/app"), "legacy three-part registry receipt")
	testing.expect(t, !cask_upgrade_fetch_is_registry("alice/tools", "app"), "ruby tap receipt")
	testing.expect(t, !cask_upgrade_fetch_is_registry("homebrew/cask", "app"), "homebrew receipt")
	testing.expect(t, !cask_upgrade_fetch_is_registry("", ""), "unknown provenance")
}

// Link/unlink identity follows the rack the installer created:
// a registry-only qualified formula keeps its full name for
// lock/recovery/generation, a tap formula resolves to its
// basename rack, and an absent formula keeps the full name.
@(test)
test_formula_rack_identity :: proc(t: ^testing.T) {
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	cellar := fmt.tprintf("%s/ubrew-rack-identity-%d/Cellar", tmp_dir, os.get_pid())
	_ = os.remove_all(fmt.tprintf("%s/ubrew-rack-identity-%d", tmp_dir, os.get_pid()))
	defer os.remove_all(fmt.tprintf("%s/ubrew-rack-identity-%d", tmp_dir, os.get_pid()))
	identity, rack := formula_rack_identity(cellar, "alice/tools/foo")
	testing.expect_value(t, identity, "alice/tools/foo")
	testing.expect_value(t, rack, fmt.tprintf("%s/alice/tools/foo", cellar))
	_ = os.make_directory_all(fmt.tprintf("%s/foo/1.0", cellar), os.perm(0o755))
	identity, rack = formula_rack_identity(cellar, "alice/tools/foo")
	testing.expect_value(t, identity, "foo")
	testing.expect_value(t, rack, fmt.tprintf("%s/foo", cellar))
	_ = os.make_directory_all(fmt.tprintf("%s/alice/tools/foo/1.0", cellar), os.perm(0o755))
	identity, rack = formula_rack_identity(cellar, "alice/tools/foo")
	testing.expect_value(t, identity, "alice/tools/foo")
	testing.expect_value(t, rack, fmt.tprintf("%s/alice/tools/foo", cellar))
	identity, _ = formula_rack_identity(cellar, "foo")
	testing.expect_value(t, identity, "foo")
}

// A font tree the manifest cleanup preserved (digest changed
// by a user-added file) must survive the non-font fallback
// when the fetched definition is no longer a font cask; the
// recursive font deletion is a legacy no-manifest cover only.
@(test)
test_remove_cask_preserves_manifest_rejected_font_dir :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	base := fmt.tprintf("%s/ubrew-cask-font-preserve-%d", strings.trim_right(tmp_dir, "/"), os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	old_bin := installer.BIN_DIR
	old_home := os.get_env("HOME", context.temp_allocator)
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	installer.BIN_DIR = fmt.tprintf("%s/bin", base)
	_ = os.set_env("HOME", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
		installer.BIN_DIR = old_bin
		_ = os.set_env("HOME", old_home)
	}
	app_dir := fmt.tprintf("%s/Caskroom/app", base)
	fonts_dir := fmt.tprintf("%s/.local/share/fonts/ubrew/app", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", app_dir), os.perm(0o755))
	_ = os.make_directory_all(installer.BIN_DIR, os.perm(0o755))
	_ = os.make_directory_all(fonts_dir, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/installed.ttf", fonts_dir), "font")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/user-added.ttf", fonts_dir), "mine")
	receipt := fmt.tprintf(
		`{{"source":{{"tap":"alice/tools","token":"app","version":"1.0"}},"ubrew_artifacts":[{{"path":%q,"tree":true,"digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]}}`,
		fonts_dir,
	)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir), receipt)
	artifacts := []cask.Artifact{cask.Binary_Artifact{source = "tool", target = "tool"}}
	fetched := cask.Cask{token = "app", version = "2.0", url = "https://example.invalid/app.tar.gz", artifacts = artifacts}
	testing.expect(t, installer.remove_cask_locked(fetched, "app"), "removal succeeds")
	testing.expect(t, os.is_file(fmt.tprintf("%s/user-added.ttf", fonts_dir)), "user-added font preserved")
	testing.expect(t, os.is_file(fmt.tprintf("%s/installed.ttf", fonts_dir)), "modified font tree preserved whole")

	// Legacy install without a manifest: the font cover still
	// removes the ubrew-namespaced tree.
	legacy_dir := fmt.tprintf("%s/Caskroom/legacy", base)
	legacy_fonts := fmt.tprintf("%s/.local/share/fonts/ubrew/legacy", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", legacy_dir), os.perm(0o755))
	_ = os.make_directory_all(legacy_fonts, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/old.ttf", legacy_fonts), "font")
	legacy := cask.Cask{token = "legacy", version = "2.0", url = "https://example.invalid/legacy.tar.gz", artifacts = artifacts}
	testing.expect(t, installer.remove_cask_locked(legacy, "legacy"), "legacy removal succeeds")
	testing.expect(t, !os.exists(legacy_fonts), "legacy font tree removed without manifest")
}

// Definition-based artifact deletion is a legacy no-manifest
// cover only: with a manifest present, a generic tree the
// digest check preserves (user-added file) must not be deleted
// by the fetched definition first, and a malformed manifest
// must fail removal before anything is deleted.
@(test)
test_remove_cask_manifest_ownership_before_definition_cleanup :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	base := fmt.tprintf("%s/ubrew-cask-manifest-order-%d", strings.trim_right(tmp_dir, "/"), os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	old_root := installer.UBREW_ROOT
	old_caskroom := installer.CASKROOM_DIR
	old_bin := installer.BIN_DIR
	old_home := os.get_env("HOME", context.temp_allocator)
	installer.UBREW_ROOT = base
	installer.CASKROOM_DIR = fmt.tprintf("%s/Caskroom", base)
	installer.BIN_DIR = fmt.tprintf("%s/bin", base)
	_ = os.set_env("HOME", base)
	defer {
		installer.UBREW_ROOT = old_root
		installer.CASKROOM_DIR = old_caskroom
		installer.BIN_DIR = old_bin
		_ = os.set_env("HOME", old_home)
	}
	app_dir := fmt.tprintf("%s/Caskroom/app", base)
	tree := fmt.tprintf("%s/share/app-data", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", app_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", app_dir), os.perm(0o755))
	_ = os.make_directory_all(installer.BIN_DIR, os.perm(0o755))
	_ = os.make_directory_all(tree, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/installed.txt", tree), "installed")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/user-added.txt", tree), "mine")
	receipt := fmt.tprintf(
		`{{"source":{{"tap":"alice/tools","token":"app","version":"1.0"}},"ubrew_artifacts":[{{"path":%q,"tree":true,"digest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}]}}`,
		tree,
	)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", app_dir), receipt)
	artifacts := []cask.Artifact{cask.Generic_Artifact{source = "app-data", target = tree}}
	fetched := cask.Cask{token = "app", version = "2.0", url = "https://example.invalid/app.tar.gz", artifacts = artifacts}
	testing.expect(t, installer.remove_cask_locked(fetched, "app"), "removal succeeds")
	testing.expect(t, os.is_file(fmt.tprintf("%s/user-added.txt", tree)), "user-added file in generic tree preserved")
	testing.expect(t, os.is_file(fmt.tprintf("%s/installed.txt", tree)), "modified generic tree preserved whole")

	// Malformed manifest: removal fails and deletes nothing.
	bad_dir := fmt.tprintf("%s/Caskroom/bad", base)
	bad_tree := fmt.tprintf("%s/share/bad-data", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", bad_dir), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.metadata", bad_dir), os.perm(0o755))
	_ = os.make_directory_all(bad_tree, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/keep.txt", bad_tree), "keep")
	_ = os.write_entire_file_from_string(
		fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", bad_dir),
		`{"ubrew_artifacts":"not-a-list"}`,
	)
	bad_artifacts := []cask.Artifact{cask.Generic_Artifact{source = "bad-data", target = bad_tree}}
	bad := cask.Cask{token = "bad", version = "2.0", url = "https://example.invalid/bad.tar.gz", artifacts = bad_artifacts}
	testing.expect(t, !installer.remove_cask_locked(bad, "bad"), "malformed manifest removal fails")
	testing.expect(t, os.is_file(fmt.tprintf("%s/keep.txt", bad_tree)), "malformed manifest deletes no artifacts")
	testing.expect(t, os.is_dir(bad_dir), "malformed manifest retains Caskroom entry")
}

// Linked-keg record cleanup claims the exact record: a newer
// selection's record (replaced after any version check, e.g. by
// Homebrew, which does not honor the formula lock) is preserved,
// while the exact version's record is removed.
@(test)
test_remove_linked_keg_record_if_version_claims_exact :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	base := fmt.tprintf("%s/ubrew-linked-record-claim-%d", strings.trim_right(tmp_dir, "/"), os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	old_root := installer.UBREW_ROOT
	old_cellar := installer.CELLAR_DIR
	old_prefix := installer.PREFIX
	old_hb_prefix := installer.HOMEBREW_PREFIX
	installer.UBREW_ROOT = base
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	_ = os.make_directory_all(fmt.tprintf("%s/Cellar/foo/1.0", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/Cellar/foo/2.0", base), os.perm(0o755))
	testing.expect(t, installer.write_linked_keg_record("foo", "2.0"), "seed newer record")
	testing.expect(t, installer.remove_linked_keg_record_if_version("foo", "1.0"), "foreign record cleanup completes")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "2.0")
	testing.expect(t, installer.remove_linked_keg_record_if_version("foo", "2.0"), "exact record removal completes")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "")
	testing.expect(t, installer.remove_linked_keg_record_if_version("foo", "2.0"), "absent record completes")
}
