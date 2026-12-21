// __install-one arg-parser tests — Phase 3a.
//
// Only the pure parser is unit-tested: run_install_one always os.exits and
// install_formula_one touches the network/filesystem (covered live, not
// here).
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:testing"

@(test)
test_parse_install_one_defaults :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args([]string{"tree"})
	testing.expect(t, ok, "bare formula must parse")
	testing.expect_value(t, parsed.formula, "tree")
	testing.expect(t, !parsed.force, "force defaults false")
	testing.expect(t, !parsed.build_from_source, "build_from_source defaults false")
	testing.expect(t, parsed.on_request, "on_request defaults true")
	testing.expect(t, parsed.record_history, "record_history defaults true")
}

@(test)
test_parse_install_one_all_flags :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args(
		[]string{"--force", "--build-from-source", "--no-history", "--as-dependency", "wget"},
	)
	testing.expect(t, ok, "all flags must parse")
	testing.expect_value(t, parsed.formula, "wget")
	testing.expect(t, parsed.force, "--force must set force")
	testing.expect(t, parsed.build_from_source, "--build-from-source must set build_from_source")
	testing.expect(t, !parsed.record_history, "--no-history must clear record_history")
	testing.expect(t, !parsed.on_request, "--as-dependency must clear on_request")
}

@(test)
test_parse_install_one_shorts :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args([]string{"-f", "-s", "lua"})
	testing.expect(t, ok, "short flags must parse")
	testing.expect(t, parsed.force, "-f must set force")
	testing.expect(t, parsed.build_from_source, "-s must set build_from_source")
	testing.expect_value(t, parsed.formula, "lua")
}

@(test)
test_parse_install_one_rejects :: proc(t: ^testing.T) {
	_, ok_unknown := parse_install_one_args([]string{"--frobnicate", "tree"})
	testing.expect(t, !ok_unknown, "unknown flag must fail")

	_, ok_two := parse_install_one_args([]string{"tree", "jq"})
	testing.expect(t, !ok_two, "two positionals must fail")

	parsed, ok_empty := parse_install_one_args([]string{})
	testing.expect(t, ok_empty, "empty argv parses (caller rejects empty formula)")
	testing.expect_value(t, parsed.formula, "")
}


@(test)
test_parse_install_one_missing_option_values_rejected :: proc(t: ^testing.T) {
	flags := []string{"--version-file", "--expected-version", "--result-file", "--expected-dependency", "--expected-macos-dependency"}
	for flag in flags {
		_, ok := parse_install_one_args([]string{"--expected-dependency", "zlib", flag})
		testing.expect(t, !ok, "option requiring a value rejects missing value")
	}
}

@(test)
test_parse_install_one_macos_dependency_snapshot :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args([]string{"--expected-dependency", "zlib", "--expected-macos-dependency", "gettext", "--expected-version", "1.2", "tree"})
	defer destroy_install_one_args(&parsed)
	testing.expect(t, ok, "dependency snapshots parse")
	testing.expect(t, parsed.dependencies_pinned, "dependency snapshot is pinned")
	testing.expect_value(t, parsed.expected_dependencies[0], "zlib")
	testing.expect_value(t, parsed.expected_macos_dependencies[0], "gettext")
}

@(test)
test_parse_install_one_empty_macos_snapshot :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args([]string{"--expected-dependency", "zlib", "--expected-no-macos-dependencies", "tree"})
	defer destroy_install_one_args(&parsed)
	testing.expect(t, ok && parsed.dependencies_pinned && parsed.macos_dependencies_pinned, "both snapshots are pinned")
	testing.expect_value(t, len(parsed.expected_macos_dependencies), 0)
}
