// __install-one arg-parser tests — Phase 3a.
//
// Only the pure parser is unit-tested: run_install_one always os.exits and
// install_formula_one touches the network/filesystem (covered live, not
// here).
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:sync"
import "core:time"
import "history"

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
	flags := []string{"--version-file", "--expected-version", "--expected-name", "--result-file", "--expected-dependency", "--expected-macos-dependency"}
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

@(test)
test_parse_install_one_expected_name :: proc(t: ^testing.T) {
	parsed, ok := parse_install_one_args([]string{"--expected-name", "dash-shell", "dash"})
	testing.expect(t, ok, "expected-name must parse")
	testing.expect_value(t, parsed.expected_name, "dash-shell")
	testing.expect_value(t, parsed.formula, "dash")
}

@(test)
test_mark_removed_existing_persists_evidence :: proc(t: ^testing.T) {
	// Simulate a deadline kill after removal: the report file must already
	// carry removed_existing=1 before any final write happens.
	tmp, tmp_err := os.create_temp_file("", "ubrew-result-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	path := strings.clone(os.name(tmp), context.allocator)
	defer delete(path, context.allocator)
	defer os.remove(path)
	_ = os.close(tmp)

	rep := Install_Kernel_Report{result_file = path}
	mark_removed_existing(&rep)
	testing.expect(t, rep.removed_existing, "removal fact set")
	parsed, present, _ := parse_install_result_file(path)
	testing.expect(t, present, "early report must be present")
	testing.expect(t, parsed.removed_existing, "early report must record removal")

	// Atomic replace: no temp sibling remains, and a stale garbage .tmp
	// (kill between temp write and rename) never shadows the evidence.
	tmp_path := strings.concatenate({path, ".tmp"}, context.temp_allocator)
	testing.expect(t, !os.exists(tmp_path), "temp sibling renamed away")
	_ = os.write_entire_file_from_string(tmp_path, "garbage")
	defer os.remove(tmp_path)
	parsed2, present2, _ := parse_install_result_file(path)
	testing.expect(t, present2 && parsed2.removed_existing, "evidence survives stale temp")

	// No result file configured: in-memory only, no crash.
	// Committed evidence persists before kernel return / marker removal.
	mark_committed_replacement(&rep, "2.0")
	parsed3, present3, _ := parse_install_result_file(path)
	testing.expect(t, present3 && parsed3.committed_version == "2.0", "committed version persisted")
	testing.expect(t, parsed3.removed_existing, "removal evidence retained alongside committed")
	// A clean-rollback report carries repair_complete so the
	// parent skips replaying its pre-batch snapshot; an early
	// report (removal evidence only) must not claim it.
	testing.expect(t, !parsed3.repair_complete, "early report does not claim repair complete")
	rep.repair_complete = true
	testing.expect(t, write_install_result_file(path, rep), "final report writes")
	parsed4, present4, _ := parse_install_result_file(path)
	testing.expect(t, present4 && parsed4.repair_complete, "repair_complete round-trips")

	// A temporarily unreadable report is not an absent report: the
	// read failure is reported separately so recovery can retain
	// the report instead of deleting a possibly committed keg.
	// Confirmed absence (and no path) is not a read failure.
	_, missing_present, missing_failed := parse_install_result_file(fmt.tprintf("%s.no-such-report", path))
	testing.expect(t, !missing_present && !missing_failed, "missing report is absent, not unreadable")
	_, empty_present, empty_failed := parse_install_result_file("")
	testing.expect(t, !empty_present && !empty_failed, "no report path is absent, not unreadable")
	blocker := strings.concatenate({path, ".blocker"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file_from_string(blocker, "file, not a directory") == nil, "write blocker")
	defer os.remove(blocker)
	_, blocked_present, blocked_failed := parse_install_result_file(fmt.tprintf("%s/report", blocker))
	testing.expect(t, !blocked_present && blocked_failed, "unreadable report reports read failure")

	rep2: Install_Kernel_Report
	testing.expect(t, mark_removed_existing(&rep2), "no result file is not a failure")
	testing.expect(t, rep2.removed_existing, "removal fact set without file")

	// Unwritable result file (parent dir missing): the failure must
	// propagate so the kernel aborts before further long-running work
	// instead of risking a kill with no removal evidence for the parent.
	rep3 := Install_Kernel_Report{result_file = strings.concatenate({path, ".no-such-dir/report"}, context.temp_allocator)}
	testing.expect(t, !mark_removed_existing(&rep3), "failed early write must propagate")
	testing.expect(t, rep3.removed_existing, "removal fact still set on write failure")
	testing.expect(t, rep3.report_write_failed, "write failure recorded on report")
}

@(test)
test_mark_removed_version_specific_evidence :: proc(t: ^testing.T) {
	// Removing an older keg while the prior is retained must not read
	// as prior removal; the Uninstall names the older keg.
	rep := Install_Kernel_Report{prior_version = "2.0"}
	testing.expect(t, mark_removed_version(&rep, "1.0", true), "mark older removal")
	testing.expect_value(t, rep.removed_version, "1.0")
	testing.expect(t, !report_removed_prior(rep, "2.0"), "prior retained: not prior removal")
	// A later foreign prior removal does not overwrite the
	// owned older removal (its Uninstall would be lost); the
	// prior removal is recorded separately and still decides
	// Install vs Upgrade.
	testing.expect(t, mark_removed_version(&rep, "2.0", false), "mark prior removal")
	testing.expect_value(t, rep.removed_version, "1.0")
	testing.expect(t, rep.removed_ubrew_owned, "owned removal keeps the slot")
	testing.expect(t, rep.removed_prior, "prior removal recorded separately")
	testing.expect(t, report_removed_prior(rep, "2.0"), "prior removal proven")
	// Reverse order: foreign prior first, owned older second
	// reaches the same evidence.
	rep_rev := Install_Kernel_Report{prior_version = "2.0"}
	testing.expect(t, mark_removed_version(&rep_rev, "2.0", false), "mark foreign prior first")
	testing.expect(t, mark_removed_version(&rep_rev, "1.0", true), "mark owned older second")
	testing.expect_value(t, rep_rev.removed_version, "1.0")
	testing.expect(t, rep_rev.removed_ubrew_owned && rep_rev.removed_prior, "owned slot plus prior fact")
	testing.expect(t, report_removed_prior(rep_rev, "2.0"), "prior removal proven in reverse order")
	// removed_version round-trips through the result file.
	tmp, tmp_err := os.create_temp_file("", "ubrew-result-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	path := strings.clone(os.name(tmp), context.allocator)
	defer delete(path, context.allocator)
	defer os.remove(path)
	_ = os.close(tmp)
	rep.result_file = path
	testing.expect(t, write_install_result_file(path, rep), "report writes")
	parsed, present, _ := parse_install_result_file(path)
	testing.expect(t, present, "report present")
	testing.expect_value(t, parsed.removed_version, "1.0")
	testing.expect(t, parsed.removed_prior, "removed_prior round-trips through the result file")
}

@(test)
test_persist_committed_evidence_falls_back_to_version_report :: proc(t: ^testing.T) {
	// Result write fails (parent dir missing): the version report
	// is persisted early so a kill before the normal report still
	// leaves the parent commit evidence for a fresh install.
	tmp, tmp_err := os.create_temp_file("", "ubrew-version-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	version_path := strings.clone(os.name(tmp), context.allocator)
	defer delete(version_path, context.allocator)
	defer os.remove(version_path)
	_ = os.close(tmp)

	rep := Install_Kernel_Report{
		result_file  = strings.concatenate({version_path, ".no-such-dir/report"}, context.temp_allocator),
		version_file = version_path,
	}
	testing.expect(t, !persist_committed_evidence(&rep, "2.0"), "result write still failing after retry")
	testing.expect(t, rep.report_write_failed, "write failure recorded")
	testing.expect(t, version_report_matches(version_path, "2.0"), "early version report carries commit evidence")

	// Writable result file: evidence lands there, no fallback needed.
	result_path := strings.concatenate({version_path, ".result"}, context.temp_allocator)
	defer os.remove(result_path)
	rep2 := Install_Kernel_Report{result_file = result_path, version_file = version_path}
	testing.expect(t, persist_committed_evidence(&rep2, "3.0"), "result write succeeds")
	parsed, present, _ := parse_install_result_file(result_path)
	testing.expect(t, present && parsed.committed_version == "3.0", "committed version in result file")
}

@(test)
test_write_version_report_preserves_existing_report :: proc(t: ^testing.T) {
	// A fallback report already carrying the version must not be
	// rewritten (truncation would destroy the only commit evidence
	// if the child is killed mid-write). An unchanged mtime proves
	// the skip.
	tmp, tmp_err := os.create_temp_file("", "ubrew-version-keep-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	version_path := strings.clone(os.name(tmp), context.allocator)
	defer delete(version_path, context.allocator)
	defer os.remove(version_path)
	_ = os.close(tmp)

	testing.expect(t, write_version_report(version_path, "2.0"), "initial report writes")
	testing.expect(t, version_report_matches(version_path, "2.0"), "report carries version")
	fi, stat_err := os.stat(version_path, context.temp_allocator)
	testing.expect(t, stat_err == nil, "stat version report")
	mtime := fi.modification_time
	os.file_info_delete(fi, context.temp_allocator)
	time.sleep(5 * time.Millisecond)
	testing.expect(t, write_version_report(version_path, "2.0"), "matching report preserved without rewrite")
	testing.expect(t, version_report_matches(version_path, "2.0"), "preserved report intact")
	fi2, stat_err2 := os.stat(version_path, context.temp_allocator)
	testing.expect(t, stat_err2 == nil, "stat preserved report")
	testing.expect(t, fi2.modification_time == mtime, "matching report not rewritten")
	os.file_info_delete(fi2, context.temp_allocator)
	// A different version still goes through the normal write,
	// atomically: a stale .tmp symlink is never followed, and no
	// temp sibling survives the rename.
	victim := fmt.tprintf("%s.victim", version_path)
	testing.expect(t, os.write_entire_file_from_string(victim, "victim") == nil, "seed symlink victim")
	defer os.remove(victim)
	testing.expect(t, os.symlink(victim, fmt.tprintf("%s.tmp", version_path)) == nil, "seed stale temp symlink")
	testing.expect(t, write_version_report(version_path, "3.0"), "changed version writes")
	testing.expect(t, version_report_matches(version_path, "3.0"), "report updated")
	testing.expect(t, !os.exists(fmt.tprintf("%s.tmp", version_path)), "no temp sibling left")
	if data, rerr := os.read_entire_file(victim, context.allocator); rerr == nil {
		defer delete(data, context.allocator)
		testing.expect_value(t, string(data), "victim")
	} else {
		testing.expect(t, false, "victim readable")
	}
	testing.expect(t, !write_version_report("", "3.0"), "empty path rejected")
	testing.expect(t, !write_version_report(version_path, ""), "empty version rejected")
}

@(test)
test_standalone_install_ok_history_failure :: proc(t: ^testing.T) {
	// A lost standalone history event fails the command even though
	// the installation completed; NoOp still counts as success.
	testing.expect(t, standalone_install_ok(.Success, false), "clean install ok")
	testing.expect(t, standalone_install_ok(.NoOp, false), "no-op ok")
	testing.expect(t, !standalone_install_ok(.Success, true), "lost history event fails")
	testing.expect(t, !standalone_install_ok(.Failed, false), "failed install fails")
	testing.expect(t, !standalone_install_ok(.Failed, true), "failed install with lost history fails")
}

@(test)
test_history_failed_after_ack :: proc(t: ^testing.T) {
	// Post-removal payload write failed (kernel set the flag),
	// later writes succeeded, and the ack recorded both owed
	// events: the flag clears, so the standalone install
	// succeeds instead of reporting a lost event that was saved.
	testing.expect(t, !history_failed_after_ack(true, true, true, true, true), "settled ack with durable removal facts clears")
	testing.expect(t, standalone_install_ok(.Success, history_failed_after_ack(true, true, true, true, true)), "reconciled install ok")
	// No removal owed: a settled ack alone confirms the Install.
	testing.expect(t, !history_failed_after_ack(true, true, true, false, false), "settled ack without removal clears")
	// Removal facts never became durable: the settled ack may
	// have settled the Uninstall as not owed, unrecorded, so
	// the flag stays set.
	testing.expect(t, history_failed_after_ack(true, true, true, true, false), "lost removal facts keep failure")
	// Event still pending: unsettled ack fails whether or not
	// the kernel had already set the flag.
	testing.expect(t, history_failed_after_ack(true, true, false, true, true), "unsettled ack keeps failure")
	testing.expect(t, history_failed_after_ack(false, true, false, false, false), "unsettled ack sets failure")
	// Unhandled ack: the direct-submission fallback submits
	// every owed event and folds its own result in, so the
	// kernel's payload-write failure clears instead of failing
	// an install whose fallback records both events.
	testing.expect(t, !history_failed_after_ack(true, false, false, true, true), "unhandled ack clears prior failure for fallback")
	testing.expect(t, !history_failed_after_ack(false, false, false, false, false), "unhandled ack keeps prior success")
	// Clean attempt, settled ack: stays clean.
	testing.expect(t, !history_failed_after_ack(false, true, true, true, true), "clean settled ack stays clean")
}

@(test)
test_reconcile_history_failed_after_ack_persisted :: proc(t: ^testing.T) {
	// Competing-consumer ordering: the retained payload was
	// consumed and deleted by another lock holder, which
	// recorded both events, before this attempt's durability
	// check ran. The settled ack plus persisted Uninstall
	// clears the failure; without the persisted event it stays.
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("reconcile")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	rep := Install_Kernel_Report{
		history_failed = true,
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "1.0",
		history_event_id = "deferred:foo:4242:attempt-1",
	}
	testing.expect(t, reconcile_history_failed_after_ack("foo", &rep, true, true, true, false), "no persisted Uninstall keeps failure")
	writer: History_Writer
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Uninstall, name = "foo", version = "1.0", event_id = "deferred:foo:4242:attempt-1:uninstall:1.0"}), "competing consumer records Uninstall")
	testing.expect(t, !reconcile_history_failed_after_ack("foo", &rep, true, true, true, false), "persisted Uninstall clears failure after settled ack")
	testing.expect(t, reconcile_history_failed_after_ack("foo", &rep, true, false, true, false), "unsettled ack still fails despite persisted Uninstall")
}

@(test)
test_reconcile_commitment_unpersisted_verifies_install :: proc(t: ^testing.T) {
	// Both final payload writes failed, so the acknowledgement
	// must verify the completed Install actually persisted: a
	// settled ack with no persisted Install means a competing
	// consumer settled it as not owed, and the loss surfaces as
	// history_failed instead of plain success.
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("commitment-unpersisted")
	defer {
		history.HISTORY_FILE = old_hist
		os.remove_all(root)
	}
	rep := Install_Kernel_Report{
		history_commitment_unpersisted = true,
		committed_version = "2.0",
		history_event_id = "deferred:foo:4242:attempt-1",
	}
	testing.expect(t, reconcile_history_failed_after_ack("foo", &rep, true, true, false, false), "settled ack without persisted Install fails")
	writer: History_Writer
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Upgrade, name = "foo", version = "2.0", event_id = "deferred:foo:4242:attempt-1:install"}), "consumer records Install")
	testing.expect(t, !reconcile_history_failed_after_ack("foo", &rep, true, true, false, false), "persisted Install clears after settled ack")
	testing.expect(t, reconcile_history_failed_after_ack("foo", &rep, true, false, false, false), "unsettled ack still fails")

	// Forced replacement, both final writes failed: the removal
	// facts existed only in memory, so a competing consumer
	// could settle the Uninstall as not owed. Even with the
	// Install persisted and history_failed initially unset, a
	// settled ack without the persisted Uninstall fails; once
	// the ack (or competitor) records it, success stands.
	rep2 := Install_Kernel_Report{
		history_commitment_unpersisted = true,
		committed_version = "2.0",
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "1.0",
		history_event_id = "deferred:foo:4242:attempt-2",
	}
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Install, name = "foo", version = "2.0", event_id = "deferred:foo:4242:attempt-2:install"}), "consumer records Install")
	testing.expect(t, reconcile_history_failed_after_ack("foo", &rep2, true, true, true, false), "settled ack without persisted Uninstall fails")
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Uninstall, name = "foo", version = "1.0", event_id = "deferred:foo:4242:attempt-2:uninstall:1.0"}), "ack records Uninstall")
	testing.expect(t, !reconcile_history_failed_after_ack("foo", &rep2, true, true, true, false), "persisted Uninstall clears after settled ack")
}
