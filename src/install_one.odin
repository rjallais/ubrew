// __install-one — hidden single-formula install entrypoint.
//
// Phase 3a of the TINA migration (child-process install architecture).
// End-state: the parent batch process spawns one child per formula and
// supervises them from TINA isolates (non-blocking spawn + WNOHANG reap,
// same pattern as tap_pull.odin). This file provides the child side:
//
//   - install_formula_one: the full single-install flow (resolve → kernel →
//     history) with the kernel result preserved. install_formula_by_name is
//     now a thin bool wrapper over it; existing callers are untouched.
//   - `ubrew __install-one`: hidden CLI plumbing (never listed in usage,
//     completions, or alias expansion) for operators and for the future
//     parent supervisor to invoke.

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "api"
import "installer"

// Exit contract for `__install-one` (and, later, for parent supervision):
//   0 — installed (parent records Install/Upgrade via its History_Writer)
//   2 — no-op, already installed (parent records nothing)
//   1 — failure: resolve error, install failure, bad usage
INSTALL_ONE_OK   :: 0
INSTALL_ONE_FAIL :: 1
INSTALL_ONE_NOOP :: 2

// install_formula_one resolves, installs, and (unless record_history is
// false) records history for one formula. record_history=false is the
// future parent-driven mode: the parent applies Install/Uninstall ops
// itself through its own History_Writer, so concurrent children never touch
// history.json and Phase 2's single-writer invariant spans processes.
install_formula_one :: proc(
	formula_name: string,
	build_from_source: bool,
	force: bool = false,
	on_request: bool = true,
	record_history: bool = true,
	version_file: string = "",
	expected_version: string = "",
) -> Install_Kernel_Result {
	if !package_name_safe(formula_name) {
		fmt.printf("ubrew: refusing to install unsafe formula name: %s\n", formula_name)
		return .Failed
	}

	fmt.printf("==> Resolving formula metadata for: %s\n", formula_name)

	f, err := api.fetch_formula(formula_name)
	if err != nil {
		fmt.printf("Error: Failed to fetch formula metadata: %v\n", err)
		return .Failed
	}
	defer api.destroy_formula(f)
	if len(expected_version) > 0 && f.version != expected_version {
		fmt.eprintf("Error: %s metadata changed during install (expected %s, got %s); aborting\n", formula_name, expected_version, f.version)
		return .Failed
	}
	print_formula(f)

	is_upgrade := false
	old_version := ""
	cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
	if os.is_dir(cellar_dir) {
		is_upgrade = true
		if keg_path, ok := exec_formula_latest_keg(f.name); ok {
			if idx := strings.last_index(keg_path, "/"); idx >= 0 {
				old_version = strings.clone(keg_path[idx+1:], context.temp_allocator)
			}
		}
	}

	switch install_formula_kernel(f, build_from_source, force, on_request, record_history) {
	case .Failed:
		return .Failed
	case .NoOp:
		return .NoOp
	case .Success:
		// fall through to history recording
	}

	if len(version_file) > 0 && len(f.version) > 0 {
		if werr := os.write_entire_file(version_file, transmute([]u8)f.version); werr != nil {
			fmt.eprintf("Warning: failed to write installed version report to %s: %v\n", version_file, werr)
		}
	}

	if record_history {
		writer: History_Writer
		if is_upgrade && old_version != "" {
			history_writer_submit(&writer, History_Op{kind = .Upgrade, name = f.name, version = f.version, old_version = old_version})
		} else {
			history_writer_submit(&writer, History_Op{kind = .Install, name = f.name, version = f.version})
		}
	}

	return .Success
}

// ── CLI plumbing (hidden) ────────────────────────────────────────────────

Install_One_Args :: struct {
	formula:           string,
	force:             bool,
	build_from_source: bool,
	on_request:        bool, // false with --as-dependency (parent knows)
	record_history:    bool, // false with --no-history (parent-driven mode)
	version_file:      string,
	expected_version:  string,
}

// parse_install_one_args parses `__install-one` argv. Returns ok=false on
// unknown flags or more than one positional. An empty formula is left for
// the caller to reject (usage error, exit 1).
parse_install_one_args :: proc(args: []string) -> (parsed: Install_One_Args, ok: bool) {
	parsed = Install_One_Args{on_request = true, record_history = true}
	positionals := 0
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if strings.has_prefix(a, "-") {
			switch a {
			case "--force", "-f":
				parsed.force = true
			case "--build-from-source", "-s":
				parsed.build_from_source = true
			case "--no-history":
				parsed.record_history = false
			case "--as-dependency":
				parsed.on_request = false
			case "--version-file":
				if i + 1 >= len(args) do return parsed, false
				i += 1
				parsed.version_file = args[i]
			case "--expected-version":
				if i + 1 >= len(args) do return parsed, false
				i += 1
				parsed.expected_version = args[i]
			case:
				return parsed, false
			}
		} else {
			positionals += 1
			if positionals > 1 do return parsed, false
			parsed.formula = a
		}
	}
	return parsed, true
}

// run_install_one executes the hidden subcommand. Always exits; the process
// boundary IS the isolation (a segfault here cannot take down a parent
// batch — the Phase-3 supervision story in one line).
run_install_one :: proc(args: []string) {
	parsed, ok := parse_install_one_args(args)
	if !ok || len(parsed.formula) == 0 {
		fmt.println("Usage: ubrew __install-one [--force] [--build-from-source] [--no-history] [--as-dependency] [--version-file <path>] [--expected-version <ver>] <formula>")
		os.exit(INSTALL_ONE_FAIL)
	}
	switch install_formula_one(parsed.formula, parsed.build_from_source, parsed.force, parsed.on_request, parsed.record_history, parsed.version_file, parsed.expected_version) {
	case .Success:
		os.exit(INSTALL_ONE_OK)
	case .NoOp:
		os.exit(INSTALL_ONE_NOOP)
	case .Failed:
		os.exit(INSTALL_ONE_FAIL)
	}
}
