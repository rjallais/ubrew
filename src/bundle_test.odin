package main

import "core:os"
import "core:strings"
import "core:testing"

@(test)
test_cask_entry_matches_installed :: proc(t: ^testing.T) {
	// Qualified entry matches both installed forms (tap basename and
	// registry flattened), never an unrelated cask.
	testing.expect(t, cask_entry_matches_installed("projectbluefin/chairlift", "chairlift"), "tap basename")
	testing.expect(t, cask_entry_matches_installed("projectbluefin/chairlift", "projectbluefin-chairlift"), "registry flattened")
	testing.expect(t, cask_entry_matches_installed("user/repo/name", "name"), "three-part basename")
	testing.expect(t, cask_entry_matches_installed("user/repo/name", "user-repo-name"), "three-part flattened")
	testing.expect(t, cask_entry_matches_installed("projectbluefin/tap/chairlift", "projectbluefin-chairlift"), "user-name form")
	testing.expect(t, !cask_entry_matches_installed("projectbluefin/chairlift", "other"), "unrelated")
	testing.expect(t, !cask_entry_matches_installed("projectbluefin/chairlift", "other-chairlift"), "other tap flattened")
	// Bare entry matches only itself: no cross-tap suffix matching.
	testing.expect(t, cask_entry_matches_installed("chairlift", "chairlift"), "bare exact")
	testing.expect(t, !cask_entry_matches_installed("chairlift", "projectbluefin-chairlift"), "bare vs flattened")
}

@(test)
test_cask_entry_installed_dir :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-caskroom-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	testing.expect_value(t, cask_entry_installed_dir(base, "projectbluefin/chairlift"), "")
	// An empty leftover directory is not an installed cask.
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift"}, context.temp_allocator), os.perm(0o755))
	testing.expect_value(t, cask_entry_installed_dir(base, "projectbluefin/chairlift"), "")
	// Empty basename falls through to a real flattened install.
	_ = os.make_directory_all(strings.concatenate({base, "/projectbluefin-chairlift/2.0"}, context.temp_allocator), os.perm(0o755))
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/chairlift"), "projectbluefin-chairlift"), "flattened dir found")
	// A version subdir makes the basename form count, but the qualified
	// flattened form wins when both exist: "projectbluefin/chairlift"
	// must not resolve to an unrelated "chairlift" install.
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/1.0"}, context.temp_allocator), os.perm(0o755))
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/chairlift"), "projectbluefin-chairlift"), "qualified flattened preferred over basename")
	// Basename remains the fallback when no qualified form exists.
	_ = os.remove_all(strings.concatenate({base, "/projectbluefin-chairlift"}, context.temp_allocator))
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/chairlift"), "/chairlift"), "basename dir found")
	// Path-only entries never select the Caskroom root, even though a
	// digit-prefixed cask dir (1password) looks like a version dir
	// when the root itself is scanned.
	_ = os.make_directory_all(strings.concatenate({base, "/1password/1.0"}, context.temp_allocator), os.perm(0o755))
	testing.expect_value(t, cask_entry_installed_dir(base, "/"), "")
	testing.expect_value(t, cask_entry_installed_dir(base, "."), "")
	testing.expect_value(t, cask_entry_installed_dir(base, "x/.."), "")
}

@(test)
test_cask_entry_tap_matches :: proc(t: ^testing.T) {
	// Unknown provenance (legacy receipt) still matches, so
	// pre-provenance basename installs stay satisfied.
	testing.expect(t, cask_entry_tap_matches("projectbluefin/tap/chairlift", ""), "legacy unknown tap")
	// Three-part entry: only its own tap satisfies it.
	testing.expect(t, cask_entry_tap_matches("projectbluefin/tap/chairlift", "projectbluefin/tap"), "own tap")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/tap/chairlift", "ublue-os/tap"), "other tap rejected")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/tap/chairlift", "homebrew/cask"), "homebrew cask rejected")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/tap/chairlift", "projectbluefin"), "registry owner alone rejected for three-part")
	// Two-part entry: registry owner or a tap under that owner.
	testing.expect(t, cask_entry_tap_matches("projectbluefin/chairlift", "projectbluefin"), "registry owner")
	testing.expect(t, cask_entry_tap_matches("projectbluefin/chairlift", "projectbluefin/tap"), "owner tap")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/chairlift", "ublue-os/tap"), "other owner tap rejected")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/chairlift", "homebrew/cask"), "homebrew rejected for two-part")
	testing.expect(t, !cask_entry_tap_matches("projectbluefin/chairlift", "projectbluefin-other/tap"), "owner prefix must be a whole component")
	// Bare entry needs no provenance.
	testing.expect(t, cask_entry_tap_matches("chairlift", "ublue-os/tap"), "bare entry any tap")
}

@(test)
test_cask_entry_installed_dir_provenance :: proc(t: ^testing.T) {
	// A basename install recorded from another tap must not satisfy
	// a qualified entry (bundle check/install would otherwise skip
	// the requested cask); the same basename from the requested tap
	// — or with legacy unknown provenance — does.
	tmp, tmp_err := os.create_temp_file("", "ubrew-caskroom-prov-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/.metadata"}, context.temp_allocator), os.perm(0o755))
	receipt := strings.concatenate({base, "/chairlift/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator)

	// Legacy install: no receipt tap recorded.
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/tap/chairlift"), "/chairlift"), "legacy basename accepted")
	// Other tap's chairlift: rejected.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"ublue-os/tap","version":"1.0"}}`)
	testing.expect_value(t, cask_entry_installed_dir(base, "projectbluefin/tap/chairlift"), "")
	testing.expect_value(t, cask_entry_installed_dir(base, "projectbluefin/chairlift"), "")
	// Requested tap's chairlift: accepted.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"projectbluefin/tap","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/tap/chairlift"), "/chairlift"), "own-tap basename accepted")
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/chairlift"), "/chairlift"), "owner-tap basename accepted for two-part")
	// Bare entry still resolves the basename regardless of tap.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"ublue-os/tap","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "chairlift"), "/chairlift"), "bare entry resolves basename")

	// Flattened forms carry no trustworthy provenance either:
	// alice-app can be bob/tools' bare-token cask, not the registry
	// form of alice/tools/app, and must not satisfy (or be removed
	// for) that entry. The registry owner and the entry's own tap
	// are its legitimate provenance; unknown provenance still counts.
	_ = os.remove_all(strings.concatenate({base, "/chairlift"}, context.temp_allocator))
	_ = os.make_directory_all(strings.concatenate({base, "/alice-app/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/alice-app/.metadata"}, context.temp_allocator), os.perm(0o755))
	flat_receipt := strings.concatenate({base, "/alice-app/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-app"), "legacy flattened accepted")
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"bob/tools","version":"1.0"}}`)
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/tools/app"), "")
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/app"), "")
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"alice","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-app"), "registry-owner user-name form accepted")
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"alice/tools","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-app"), "own-tap user-name form accepted")
	// The tap alone cannot separate alice/tools' bare-token cask
	// alice-app from alice/tools/app: the recorded token does.
	// alice-app (token alice-app, tap alice/tools) satisfies
	// neither alice/tools/app nor alice/app.
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"alice/tools","token":"alice-app","version":"1.0"}}`)
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/tools/app"), "")
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/app"), "")
	// The same directory with token app from that tap is the
	// requested cask; a registry token alice/app is too.
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"alice/tools","token":"app","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-app"), "recorded token app accepted")
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"tap":"alice","token":"alice/app","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-app"), "registry token accepted for three-part entry")
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/app"), "/alice-app"), "registry token accepted for two-part entry")
	// Bare flattened name (what bundle dump emits) resolves the
	// exact directory even though the receipt token is qualified.
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice-app"), "/alice-app"), "bare flattened name resolves exact directory")
	// A known token rejects even with no recorded tap.
	_ = os.write_entire_file_from_string(flat_receipt, `{"source":{"token":"alice-app","version":"1.0"}}`)
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/tools/app"), "")
	// The fully flattened form is checked the same way.
	_ = os.make_directory_all(strings.concatenate({base, "/alice-tools-app/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/alice-tools-app/.metadata"}, context.temp_allocator), os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({base, "/alice-tools-app/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator), `{"source":{"tap":"bob/tools","version":"1.0"}}`)
	_ = os.remove_all(strings.concatenate({base, "/alice-app"}, context.temp_allocator))
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/tools/app"), "")
	// Full flattened form, same collision: alice/tools' bare-token
	// alice-tools-app matches the tap but not the token.
	full_receipt := strings.concatenate({base, "/alice-tools-app/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(full_receipt, `{"source":{"tap":"alice/tools","token":"alice-tools-app","version":"1.0"}}`)
	testing.expect_value(t, cask_entry_installed_dir(base, "alice/tools/app"), "")
	_ = os.write_entire_file_from_string(full_receipt, `{"source":{"tap":"alice/tools","token":"alice/tools/app","version":"1.0"}}`)
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "alice/tools/app"), "/alice-tools-app"), "fully qualified recorded token accepted")
}

@(test)
test_cask_entry_installed_versions :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-caskvers-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	testing.expect_value(t, len(cask_entry_installed_versions(base, "projectbluefin/chairlift")), 0)
	// Metadata-only install: a valid .metadata caskfile counts as
	// installed, so its version must resolve too — otherwise bundle
	// queues the cask for upgrade and run_upgrade rejects it as not
	// installed. Another cask's caskfile does not count.
	meta_casks := strings.concatenate({base, "/app/.metadata/1.0/20260101000000.000/Casks"}, context.temp_allocator)
	_ = os.make_directory_all(meta_casks, os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({meta_casks, "/other.json"}, context.temp_allocator), "{}")
	testing.expect_value(t, len(cask_entry_installed_versions(base, "user/repo/app")), 0)
	_ = os.write_entire_file_from_string(strings.concatenate({meta_casks, "/app.json"}, context.temp_allocator), "{}")
	meta_vers := cask_entry_installed_versions(base, "user/repo/app")
	testing.expect(t, len(meta_vers) == 1 && meta_vers[0] == "1.0", "metadata-only install version found")
	// A visible version dir takes precedence over metadata versions.
	_ = os.make_directory_all(strings.concatenate({base, "/app/2.0"}, context.temp_allocator), os.perm(0o755))
	visible_vers := cask_entry_installed_versions(base, "user/repo/app")
	testing.expect(t, len(visible_vers) == 1 && visible_vers[0] == "2.0", "visible version dir wins over metadata")

	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/1.0"}, context.temp_allocator), os.perm(0o755))
	vers := cask_entry_installed_versions(base, "projectbluefin/chairlift")
	testing.expect(t, len(vers) == 1 && vers[0] == "1.0", "basename install versions found")
}

@(test)
test_cask_install_conflict_recorded_name_without_tap :: proc(t: ^testing.T) {
	// alice-app with a recorded token naming a different cask and
	// no recorded tap: the conflict is proven but verified removal
	// is impossible, so install must refuse rather than claim
	// "already installed". Both fields unknown keeps legacy
	// compatibility; a known tap makes it replaceable.
	tmp, tmp_err := os.create_temp_file("", "ubrew-caskconflict-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	flat_dir := strings.concatenate({base, "/alice-app"}, context.temp_allocator)
	_ = os.make_directory_all(strings.concatenate({flat_dir, "/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({flat_dir, "/.metadata"}, context.temp_allocator), os.perm(0o755))
	receipt := strings.concatenate({flat_dir, "/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator)

	_ = os.write_entire_file_from_string(receipt, `{"source":{"token":"alice-app","version":"1.0"}}`)
	testing.expect_value(t, cask_install_conflict("alice/app", "alice-app", flat_dir, "", "alice-app"), Cask_Install_Conflict.Unverifiable)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"version":"1.0"}}`)
	testing.expect_value(t, cask_install_conflict("alice/app", "alice-app", flat_dir, "", ""), Cask_Install_Conflict.None)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","token":"app","version":"1.0"}}`)
	testing.expect_value(t, cask_install_conflict("alice/app", "alice-app", flat_dir, "bob/tools", "app"), Cask_Install_Conflict.Replace)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice","token":"alice/app","version":"1.0"}}`)
	testing.expect_value(t, cask_install_conflict("alice/app", "alice-app", flat_dir, "alice", "alice/app"), Cask_Install_Conflict.None)
	// Bare requests never conflict with their exact directory.
	testing.expect_value(t, cask_install_conflict("alice-app", "alice-app", flat_dir, "bob/tools", "alice-app"), Cask_Install_Conflict.None)
}

@(test)
test_cask_replacement_needs_host_check :: proc(t: ^testing.T) {
	// Branches that remove the installed cask before installing
	// (cross-tap replacement, forced reinstall) must check host
	// compatibility first, or an incompatible replacement deletes
	// the working installation and then fails. Branches that
	// remove nothing need no check.
	testing.expect(t, cask_replacement_needs_host_check(.Replace, false), "replacement removal checks host first")
	testing.expect(t, cask_replacement_needs_host_check(.Replace, true), "forced replacement checks host first")
	testing.expect(t, cask_replacement_needs_host_check(.None, true), "forced reinstall checks host first")
	testing.expect(t, !cask_replacement_needs_host_check(.None, false), "already installed removes nothing")
	testing.expect(t, !cask_replacement_needs_host_check(.Unverifiable, false), "unverifiable conflict removes nothing")
	testing.expect(t, !cask_replacement_needs_host_check(.Unverifiable, true), "unverifiable conflict removes nothing even forced")
}

@(test)
test_cask_upgrade_lookup_token_resolved_identity :: proc(t: ^testing.T) {
	// alice/tools/app satisfied by the registry install alice-app
	// (tap alice, token alice/app): metadata lookup must carry
	// alice/app, the identity the registry resolves exactly, not
	// the requested three-part name.
	tmp, tmp_err := os.create_temp_file("", "ubrew-casklookup-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(strings.concatenate({base, "/alice-app/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/alice-app/.metadata"}, context.temp_allocator), os.perm(0o755))
	receipt := strings.concatenate({base, "/alice-app/.metadata/INSTALL_RECEIPT.json"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice","token":"alice/app","version":"1.0"}}`)
	testing.expect_value(t, cask_upgrade_lookup_token(base, "alice/tools/app"), "alice/app")
	testing.expect_value(t, cask_upgrade_lookup_token(base, "alice-app"), "alice/app")
	// Own-tap install: bare recorded token qualified by its tap.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","token":"app","version":"1.0"}}`)
	testing.expect_value(t, cask_upgrade_lookup_token(base, "alice/tools/app"), "alice/tools/app")
	// Unknown provenance keeps the requested name; not installed too.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"version":"1.0"}}`)
	testing.expect_value(t, cask_upgrade_lookup_token(base, "alice/tools/app"), "alice/tools/app")
	testing.expect_value(t, cask_upgrade_lookup_token(base, "bob/tools/app"), "bob/tools/app")
}

@(test)
test_add_cask_keep_forms :: proc(t: ^testing.T) {
	// Cleanup must keep every installed form the matcher accepts,
	// including the user-name form of a three-part entry.
	tmp, tmp_err := os.create_temp_file("", "ubrew-keepforms-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	// No receipt (legacy unknown provenance): basename still kept.
	kept := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&kept, "projectbluefin/tap/chairlift", base)
	forms := []string{"projectbluefin/tap/chairlift", "chairlift", "projectbluefin-tap-chairlift", "projectbluefin-chairlift"}
	for form in forms {
		testing.expect(t, kept[form], form)
	}
	testing.expect(t, !kept["other-chairlift"], "unrelated form not kept")
	// Known provenance from another tap: the basename cask does not
	// satisfy the entry, so cleanup must not keep it; the flattened
	// forms still encode the entry's own source.
	meta := strings.concatenate({base, "/chairlift/.metadata"}, context.temp_allocator)
	_ = os.make_directory_all(meta, os.perm(0o755))
	receipt := strings.concatenate({meta, "/INSTALL_RECEIPT.json"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"bob/tools","version":"1.0"}}`)
	mismatch := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&mismatch, "alice/tools/chairlift", base)
	testing.expect(t, !mismatch["chairlift"], "other-tap basename not kept")
	testing.expect(t, mismatch["alice-tools-chairlift"] && mismatch["alice-chairlift"], "flattened forms kept")
	// A flattened directory whose receipt identifies another tap's
	// cask is not kept on this entry's behalf either.
	flat_meta := strings.concatenate({base, "/alice-chairlift/.metadata"}, context.temp_allocator)
	_ = os.make_directory_all(flat_meta, os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({flat_meta, "/INSTALL_RECEIPT.json"}, context.temp_allocator), `{"source":{"tap":"bob/tools","version":"1.0"}}`)
	flat_mismatch := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&flat_mismatch, "alice/tools/chairlift", base)
	testing.expect(t, !flat_mismatch["alice-chairlift"], "other-tap flattened form not kept")
	testing.expect(t, flat_mismatch["alice-tools-chairlift"], "uninstalled flattened form still kept")
	// Matching provenance keeps the basename.
	_ = os.write_entire_file_from_string(receipt, `{"source":{"tap":"alice/tools","version":"1.0"}}`)
	match := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&match, "alice/tools/chairlift", base)
	testing.expect(t, match["chairlift"], "matching-tap basename kept")
	// Bare entries keep only themselves.
	bare := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&bare, "chairlift", base)
	testing.expect(t, bare["chairlift"] && len(bare) == 1, "bare entry keeps only itself")
}

@(test)
test_cask_metadata_has_caskfile_accepts_rb_and_json :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-caskmeta-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	meta := strings.concatenate({base, "/chairlift/.metadata/1.0/20260101000000.000/Casks"}, context.temp_allocator)
	_ = os.make_directory_all(meta, os.perm(0o755))
	cask_dir := strings.concatenate({base, "/chairlift"}, context.temp_allocator)
	// Empty .metadata shell does not count.
	testing.expect(t, !cask_metadata_has_caskfile(cask_dir, "chairlift"), "empty metadata rejected")
	// Ruby caskfile form counts, as does the JSON form.
	rb := strings.concatenate({meta, "/chairlift.rb"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(rb, "cask")
	testing.expect(t, cask_metadata_has_caskfile(cask_dir, "chairlift"), "rb caskfile accepted")
	_ = os.remove(rb)
	json := strings.concatenate({meta, "/chairlift.json"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(json, "{}")
	testing.expect(t, cask_metadata_has_caskfile(cask_dir, "chairlift"), "json caskfile accepted")
	// Another cask's caskfile does not count.
	testing.expect(t, !cask_metadata_has_caskfile(cask_dir, "other"), "other cask rejected")
}

@(test)
test_list_installed_casks_in_metadata_only :: proc(t: ^testing.T) {
	// Bundle check reads list_installed_casks; a validated
	// metadata-only install must appear there (bundle install's
	// cask_entry_installed_dir already accepts it), while empty
	// metadata and empty dirs must not.
	tmp, tmp_err := os.create_temp_file("", "ubrew-casklist-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	meta_casks := strings.concatenate({base, "/app/.metadata/1.0/20260101000000.000/Casks"}, context.temp_allocator)
	_ = os.make_directory_all(meta_casks, os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({meta_casks, "/app.json"}, context.temp_allocator), "{}")
	_ = os.make_directory_all(strings.concatenate({base, "/empty/.metadata/1.0"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/shell"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/visible/2.0"}, context.temp_allocator), os.perm(0o755))
	// Stray non-version dir must not list as an installed cask.
	_ = os.make_directory_all(strings.concatenate({base, "/stale/whatever"}, context.temp_allocator), os.perm(0o755))
	// Stray dir beside valid metadata: metadata version wins, the
	// stray name must not read as the installed version.
	mixed_meta := strings.concatenate({base, "/mixed/.metadata/1.5/20260101000000.000/Casks"}, context.temp_allocator)
	_ = os.make_directory_all(mixed_meta, os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({mixed_meta, "/mixed.json"}, context.temp_allocator), "{}")
	_ = os.make_directory_all(strings.concatenate({base, "/mixed/whatever"}, context.temp_allocator), os.perm(0o755))
	// Populated named-version dir beside an empty "unknown" dir: the
	// empty candidate must not be selected as the installed version
	// (compare_versions ranks "unknown" last).
	_ = os.make_directory_all(strings.concatenate({base, "/named/stable"}, context.temp_allocator), os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({base, "/named/stable/app.bin"}, context.temp_allocator), "x")
	_ = os.make_directory_all(strings.concatenate({base, "/named/unknown"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/named/whatever"}, context.temp_allocator), os.perm(0o755))

	pkgs := list_installed_casks_in(base)
	defer {
		for pkg in pkgs {
			delete(pkg.name, context.allocator)
			delete(pkg.version, context.allocator)
		}
		delete(pkgs)
	}
	testing.expect_value(t, len(pkgs), 4)
	found_app, found_visible, found_mixed, found_named := false, false, false, false
	for pkg in pkgs {
		if pkg.name == "app" && pkg.version == "1.0" do found_app = true
		if pkg.name == "visible" && pkg.version == "2.0" do found_visible = true
		if pkg.name == "mixed" && pkg.version == "1.5" do found_mixed = true
		if pkg.name == "named" && pkg.version == "stable" do found_named = true
	}
	testing.expect(t, found_app, "metadata-only cask listed")
	testing.expect(t, found_visible, "visible cask listed")
	testing.expect(t, found_mixed, "metadata version wins over stray dir")
	testing.expect(t, found_named, "populated stable wins over empty unknown")
}

@(test)
test_cask_entry_latest_installed_version_metadata_only :: proc(t: ^testing.T) {
	// The Brewfile lock must record a metadata-only install's actual
	// version, not "latest": version resolution goes through
	// cask_entry_installed_versions, not visible version dirs only.
	tmp, tmp_err := os.create_temp_file("", "ubrew-casklock-")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	meta_casks := strings.concatenate({base, "/app/.metadata/1.0/20260101000000.000/Casks"}, context.temp_allocator)
	_ = os.make_directory_all(meta_casks, os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({meta_casks, "/app.json"}, context.temp_allocator), "{}")
	testing.expect_value(t, cask_entry_latest_installed_version(base, "user/repo/app"), "1.0")
	testing.expect_value(t, cask_entry_latest_installed_version(base, "user/repo/missing"), "")
	// Newest visible version wins when several are installed.
	_ = os.make_directory_all(strings.concatenate({base, "/app/1.9"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/app/1.10"}, context.temp_allocator), os.perm(0o755))
	testing.expect_value(t, cask_entry_latest_installed_version(base, "user/repo/app"), "1.10")
	// The Brewfile lock must not record "unknown" for a populated
	// stable install with an empty unknown/ beside it.
	_ = os.make_directory_all(strings.concatenate({base, "/named/stable"}, context.temp_allocator), os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({base, "/named/stable/app.bin"}, context.temp_allocator), "x")
	_ = os.make_directory_all(strings.concatenate({base, "/named/unknown"}, context.temp_allocator), os.perm(0o755))
	testing.expect_value(t, cask_entry_latest_installed_version(base, "named"), "stable")
	// Numeric-first, like listing/upgrade: a populated stable/
	// beside a numeric version does not outrank it in the lock.
	_ = os.make_directory_all(strings.concatenate({base, "/mixed/0.9"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({base, "/mixed/stable"}, context.temp_allocator), os.perm(0o755))
	_ = os.write_entire_file_from_string(strings.concatenate({base, "/mixed/stable/app.bin"}, context.temp_allocator), "x")
	testing.expect_value(t, cask_entry_latest_installed_version(base, "mixed"), "0.9")
}

@(test)
test_upgrade_request_kinds_preserves_brewfile_type :: proc(t: ^testing.T) {
	// A Brewfile brew entry selects only the formula, never an
	// unlisted same-named cask; a cask entry selects only its cask
	// even when a same-named formula is installed.
	formula, cask := upgrade_request_kinds(Upgrade_Request{name = "foo", typed = true}, false, false)
	testing.expect(t, formula && !cask, "brew entry selects formula only")
	formula, cask = upgrade_request_kinds(Upgrade_Request{name = "alice/tools/app", is_cask = true, typed = true}, false, false)
	testing.expect(t, !formula && cask, "qualified cask entry selects cask only")
	// Bare CLI names keep selecting both kinds, subject to flags.
	formula, cask = upgrade_request_kinds(Upgrade_Request{name = "foo"}, false, false)
	testing.expect(t, formula && cask, "bare name selects both")
	formula, cask = upgrade_request_kinds(Upgrade_Request{name = "foo"}, true, false)
	testing.expect(t, formula && !cask, "--formula restricts bare name")
	formula, cask = upgrade_request_kinds(Upgrade_Request{name = "foo"}, false, true)
	testing.expect(t, !formula && cask, "--cask restricts bare name")
}
