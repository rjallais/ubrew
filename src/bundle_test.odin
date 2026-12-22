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
	// A version subdir makes the basename form count.
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/1.0"}, context.temp_allocator), os.perm(0o755))
	testing.expect(t, strings.has_suffix(cask_entry_installed_dir(base, "projectbluefin/chairlift"), "/chairlift"), "basename dir found")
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
	_ = os.make_directory_all(strings.concatenate({base, "/chairlift/1.0"}, context.temp_allocator), os.perm(0o755))
	vers := cask_entry_installed_versions(base, "projectbluefin/chairlift")
	testing.expect(t, len(vers) == 1 && vers[0] == "1.0", "basename install versions found")
}

@(test)
test_add_cask_keep_forms :: proc(t: ^testing.T) {
	// Cleanup must keep every installed form the matcher accepts,
	// including the user-name form of a three-part entry.
	kept := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&kept, "projectbluefin/tap/chairlift")
	forms := []string{"projectbluefin/tap/chairlift", "chairlift", "projectbluefin-tap-chairlift", "projectbluefin-chairlift"}
	for form in forms {
		testing.expect(t, kept[form], form)
	}
	testing.expect(t, !kept["other-chairlift"], "unrelated form not kept")
	// Bare entries keep only themselves.
	bare := make(map[string]bool, context.temp_allocator)
	add_cask_keep_forms(&bare, "chairlift")
	testing.expect(t, bare["chairlift"] && len(bare) == 1, "bare entry keeps only itself")
}
