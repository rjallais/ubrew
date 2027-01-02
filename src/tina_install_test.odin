// TINA-supervised install tests — Phase 3b.
//
// Covers the pure seams without booting the runtime: child argv
// construction, the outcome→history mapping matrix, and the completion
// transition on a real graph. The full path (spawn → reap → history) is
// verified live via multi-package installs, not here: tina_start installs
// process-wide signal masks and joins threads, which must not run inside
// the test runner's own thread pool.
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true

package main

import "core:c"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "formula"
import "history"
import "installer"
import "platform"

// installer_globals_test_mutex serializes every test that rebinds
// the process-wide installer path globals (UBREW_ROOT, CELLAR_DIR,
// PREFIX, HOMEBREW_PREFIX, CASKROOM_DIR), drives the global
// deferred-recovery queue (queue/drain/consume), persists a
// deferred-recovery payload, mints a history identity
// (new_history_event_id), or arms the
// deferred_recovery_persist_fail_next write-failure seam. The odin test
// runner executes tests across threads (CI does not set
// ODIN_TEST_THREADS=1), so two such tests running concurrently
// see each other's temp roots: recovery then inspects/persists
// under the wrong base and the evidence gate blocks or the keg
// is simply not there. Same pattern as hist_test_mutex in
// history_writer_test.odin. Guard first, before any defer, so the
// globals are restored before the lock is released. Every test
// holding this mutex must also hold hist_test_mutex (in that
// order): recovery consume/drain submits pending history through
// the process-wide history.HISTORY_FILE, so an installer-only test
// running beside a history test writes its foo/bar entries into
// that test's temp history file (and vice versa), corrupting both
// sides' entry counts under CI's parallel runner.
@(private)
installer_globals_test_mutex: sync.Mutex

@(test)
test_install_child_argv_basic :: proc(t: ^testing.T) {
	// NOTE: Install_Job zero value has on_request=false; the parent always
	// fills it from on_request_flags, so set it explicitly here.
	job := Install_Job{name = "tree", on_request = true}
	argv := install_child_argv("/opt/ubrew/ubrew", &job, false, context.allocator)
	defer delete(argv)

	expected := []string{"/opt/ubrew/ubrew", "__install-one", "--no-history", "--expected-name", "tree", "tree"}
	testing.expect_value(t, len(argv), len(expected))
	for i in 0 ..< min(len(argv), len(expected)) {
		testing.expect_value(t, argv[i], expected[i])
	}
}

@(test)
test_install_child_argv_full :: proc(t: ^testing.T) {
	job := Install_Job{name = "gcc", force = true, on_request = false}
	argv := install_child_argv("/opt/ubrew/ubrew", &job, true, context.allocator)
	defer delete(argv)

	expected := []string{
		"/opt/ubrew/ubrew", "__install-one", "--force", "--build-from-source",
		"--no-history", "--as-dependency", "--expected-name", "gcc", "gcc",
	}
	testing.expect_value(t, len(argv), len(expected))
	for i in 0 ..< min(len(argv), len(expected)) {
		testing.expect_value(t, argv[i], expected[i])
	}
}

@(test)
test_install_history_ops_matrix :: proc(t: ^testing.T) {
	// Installed, clean: record Install only.
	ops := install_history_ops(.Installed, false, false)
	testing.expect(t, !ops.uninstall && ops.record && !ops.upgrade, "clean install")

	// Installed, forced upgrade: Uninstall + Upgrade.
	ops = install_history_ops(.Installed, true, true)
	testing.expect(t, ops.uninstall && ops.record && ops.upgrade, "forced upgrade")

	// Installed, forced fresh: Uninstall + Install (not Upgrade).
	ops = install_history_ops(.Installed, true, false)
	testing.expect(t, ops.uninstall && ops.record && !ops.upgrade, "forced fresh install")

	// Failed before removal: no uninstall event.
	ops = install_history_ops(.Failed, false, false)
	testing.expect(t, !ops.uninstall && !ops.record, "failed before removal")

	// Failed after completed removal: preserve uninstall event.
	ops = install_history_ops(.Failed, true, false)
	testing.expect(t, ops.uninstall && !ops.record, "failed after removal")

	// NoOp: already installed, nothing recorded — even when forced.
	ops = install_history_ops(.NoOp, true, true)
	testing.expect(t, !ops.uninstall && !ops.record, "noop records nothing")

	// Skipped: never attempted, nothing recorded.
	ops = install_history_ops(.Skipped, true, false)
	testing.expect(t, !ops.uninstall && !ops.record, "skipped records nothing")

	// Unknown prior version (report lost): no Uninstall/Upgrade naming a
	// possibly stale snapshot version; plain Install still records.
	ops = install_history_ops(.Failed, true, false, false)
	testing.expect(t, !ops.uninstall && !ops.record, "failed, unknown prior: no uninstall")
	ops = install_history_ops(.Installed, true, true, false)
	testing.expect(t, !ops.uninstall && ops.record && !ops.upgrade, "installed, unknown prior: install only")

	// Prior version itself removed: Uninstall + Install, no Upgrade.
	ops = install_history_ops(.Installed, true, true, true, true)
	testing.expect(t, ops.uninstall && ops.record && !ops.upgrade, "prior removed: install not upgrade")
	// Only an older keg removed, prior retained: Uninstall + Upgrade.
	ops = install_history_ops(.Installed, true, true, true, false)
	testing.expect(t, ops.uninstall && ops.record && ops.upgrade, "older removed, prior retained: upgrade stands")

	// Unsettled states: never produce writes (backstop, not a path).
	ops = install_history_ops(.Pending, true, false)
	testing.expect(t, !ops.uninstall && !ops.record, "pending records nothing")
	ops = install_history_ops(.Running, true, false)
	testing.expect(t, !ops.uninstall && !ops.record, "running records nothing")
	// Successful child, version unknown: the owed Install record
	// is skipped, so the batch fails even though the outcome is
	// Installed; with a version (or nothing owed) it does not.
	testing.expect(t, unknown_version_history_failed(true, false), "owed record, unknown version fails batch")
	testing.expect(t, !unknown_version_history_failed(true, true), "owed record with version ok")
	testing.expect(t, !unknown_version_history_failed(false, false), "nothing owed, unknown version ok")
	// The first owed Uninstall (the current removal itself,
	// no preceding obligation) must reach submission: only a
	// preceding superseded-removal obligation blocks it.
	testing.expect(t, batch_preceding_uninstall_settled(true, false), "first owed Uninstall reaches submission")
	testing.expect(t, !batch_preceding_uninstall_settled(true, true), "preceding obligation blocks until submitted")
	testing.expect(t, batch_preceding_uninstall_settled(false, false), "no Uninstall owed is settled")
}

@(test)
test_preservation_suppresses_uninstall_matches_evidence_version :: proc(t: ^testing.T) {
	// Restoring the parent-snapshot version suppresses only that
	// version's Uninstall. When a competitor installed a newer prior
	// (child removed "2") and recovery restored snapshot "1", the
	// confirmed removal of "2" must still be recorded.
	testing.expect(t, preservation_suppresses_uninstall(true, false, "1", "1"), "restored removed version suppresses")
	testing.expect(t, preservation_suppresses_uninstall(false, true, "1", "1"), "preserved removed version suppresses")
	testing.expect(t, !preservation_suppresses_uninstall(true, false, "1", "2"), "restored snapshot does not suppress newer prior removal")
	testing.expect(t, !preservation_suppresses_uninstall(false, true, "1", "2"), "preserved snapshot does not suppress newer prior removal")
	testing.expect(t, !preservation_suppresses_uninstall(false, false, "1", "1"), "no evidence, no suppression")
	testing.expect(t, !preservation_suppresses_uninstall(true, true, "", ""), "empty versions never suppress")
	testing.expect(t, !preservation_suppresses_uninstall(true, false, "1", ""), "unknown removed version not suppressed")
}

@(test)
test_install_outcome_of_status :: proc(t: ^testing.T) {
	// Raw wait-status encoding: exit code N is N<<8 when exited normally.
	testing.expect_value(t, install_outcome_of_status(0), Install_Outcome.Installed)
	testing.expect_value(t, install_outcome_of_status(2 << 8), Install_Outcome.NoOp)
	testing.expect_value(t, install_outcome_of_status(1 << 8), Install_Outcome.Failed)
	testing.expect_value(t, install_outcome_of_status(INSTALL_ONE_REPORT_FAILED_INSTALLED << 8), Install_Outcome.Installed)
	testing.expect_value(t, install_outcome_of_status(INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED << 8), Install_Outcome.Installed)
	testing.expect_value(t, install_outcome_of_status(INSTALL_ONE_REPORT_FAILED_NOOP << 8), Install_Outcome.NoOp)
	testing.expect_value(t, install_outcome_of_status(INSTALL_ONE_REPORT_FAILED << 8), Install_Outcome.Failed)
	testing.expect_value(t, install_outcome_of_status(INSTALL_ONE_REPORT_FAILED_REMOVED << 8), Install_Outcome.Failed)
	testing.expect_value(t, install_outcome_of_status(9), Install_Outcome.Failed) // SIGKILL
	testing.expect_value(t, install_outcome_of_status(-1), Install_Outcome.Failed) // reap error
}

@(test)
test_install_report_failure_removal_statuses :: proc(t: ^testing.T) {
	cases := []struct {
		code: int,
		removed: bool,
		owned: bool,
	}{
		{INSTALL_ONE_REPORT_FAILED, false, false},
		{INSTALL_ONE_REPORT_FAILED_REMOVED, true, false},
		{INSTALL_ONE_REPORT_FAILED_INSTALLED, false, false},
		{INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED, true, false},
		{INSTALL_ONE_REPORT_FAILED_NOOP, false, false},
		{INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED, true, true},
		{INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED, true, true},
	}
	for tc in cases {
		// Report bytes claiming the opposite must not override the exit code.
		report := Install_Kernel_Report{removed_existing = !tc.removed, removed_ubrew_owned = !tc.owned}
		removed, owned, protocol_failed := install_result_removal(i32(tc.code) << 8, report, true)
		testing.expect_value(t, removed, tc.removed)
		testing.expect_value(t, owned, tc.owned)
		testing.expect_value(t, protocol_failed, true)
	}
}

@(test)
test_validated_early_removed_version :: proc(t: ^testing.T) {
	// Early report preserved by the atomic replace, corroborated by
	// the exit status: the removed prior version is retained.
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "1.0",
		prior_version = "1.0",
	}
	testing.expect_value(t, validated_early_removed_version(report, true, true, true), "1.0")
	// Ownership mismatch with the status encoding: not corroborated.
	testing.expect_value(t, validated_early_removed_version(report, true, true, false), "")
	// No completed removal in the status, or no report at all.
	testing.expect_value(t, validated_early_removed_version(report, true, false, true), "")
	testing.expect_value(t, validated_early_removed_version(report, false, true, true), "")
	// A non-prior removal could have been superseded by a later
	// prior removal the failed final write never recorded.
	report.removed_version = "0.9"
	testing.expect_value(t, validated_early_removed_version(report, true, true, true), "")
	// Early report without removal evidence names nothing.
	report.removed_version = "1.0"
	report.removed_existing = false
	testing.expect_value(t, validated_early_removed_version(report, true, true, true), "")
}

@(test)
test_install_report_failure_preserves_install_for_history :: proc(t: ^testing.T) {
	codes := []int{
		INSTALL_ONE_REPORT_FAILED_INSTALLED,
		INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED,
		INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED,
	}
	for code in codes {
		status := i32(code) << 8
		removed, owned, protocol_failed := install_result_removal(status, {}, false)
		ops := install_history_ops(install_outcome_of_status(status), removed, false)
		testing.expect_value(t, protocol_failed, true)
		testing.expect_value(t, ops.record, true)
		testing.expect_value(t, ops.uninstall, code != INSTALL_ONE_REPORT_FAILED_INSTALLED)
		testing.expect_value(t, owned, code == INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED)
	}
}

@(test)
test_install_one_report_failure_code :: proc(t: ^testing.T) {
	cases := []struct {
		outcome: Install_Kernel_Result,
		removed: bool,
		owned: bool,
		code: int,
		expected: Install_Outcome,
	}{
		{.Success, false, false, INSTALL_ONE_REPORT_FAILED_INSTALLED, .Installed},
		{.Success, true, false, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED, .Installed},
		{.Success, true, true, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED, .Installed},
		{.NoOp, false, false, INSTALL_ONE_REPORT_FAILED_NOOP, .NoOp},
		{.NoOp, true, true, INSTALL_ONE_REPORT_FAILED_NOOP, .NoOp},
		{.Failed, false, false, INSTALL_ONE_REPORT_FAILED, .Failed},
		{.Failed, true, false, INSTALL_ONE_REPORT_FAILED_REMOVED, .Failed},
		{.Failed, true, true, INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED, .Failed},
	}
	for tc in cases {
		code := install_one_report_failure_code(tc.outcome, tc.removed, tc.owned)
		testing.expect_value(t, code, tc.code)
		testing.expect_value(t, install_outcome_of_status(i32(code) << 8), tc.expected)
	}
}

@(test)
test_install_report_failure_preserves_removal_for_history :: proc(t: ^testing.T) {
	// Owned removal with both report writes failed: ownership rides the
	// exit code, so Uninstall history is still recorded.
	status := i32(INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED << 8)
	removed, owned, protocol_failed := install_result_removal(status, {}, false)
	outcome := install_outcome_of_status(status)
	ops := install_history_ops(outcome, removed, false)
	testing.expect(t, protocol_failed && ops.uninstall && owned && !ops.record, "owned removal survives report failure")

	// Foreign removal: completed, but no ubrew ownership to record.
	status = INSTALL_ONE_REPORT_FAILED_REMOVED << 8
	removed, owned, protocol_failed = install_result_removal(status, {}, false)
	testing.expect(t, protocol_failed && removed && !owned, "foreign removal carries no ownership")

	status = INSTALL_ONE_REPORT_FAILED << 8
	removed, owned, protocol_failed = install_result_removal(status, {removed_existing = true, removed_ubrew_owned = true}, true)
	outcome = install_outcome_of_status(status)
	ops = install_history_ops(outcome, removed, false)
	testing.expect(t, protocol_failed && !ops.uninstall && !owned && !ops.record, "failed write overrides any report contents")

	removed, owned, protocol_failed = install_result_removal(
		INSTALL_ONE_FAIL << 8,
		{removed_existing = true, removed_ubrew_owned = true},
		true,
	)
	testing.expect(t, !protocol_failed && removed && owned, "ordinary failure still uses its report")
}

@(test)
test_install_parent_recovery_needed_report_failures :: proc(t: ^testing.T) {
	// Failed report-write exits (3/4/8) do not prove kernel
	// cleanup completed: parent recovery must run so an
	// incomplete target is retried from its durable payload
	// instead of the payload being acknowledged away.
	failed_codes := []int{
		INSTALL_ONE_FAIL,
		INSTALL_ONE_REPORT_FAILED,
		INSTALL_ONE_REPORT_FAILED_REMOVED,
		INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED,
	}
	for code in failed_codes {
		outcome := install_outcome_of_status(i32(code) << 8)
		testing.expect(t, install_parent_recovery_needed(outcome, 4242, "foo"),
			"failed child needs parent recovery")
	}
	// Committed/no-op report failures (5/6/9, 7) and clean
	// outcomes never enter recovery: no completed replacement
	// is rolled back.
	settled_codes := []int{
		INSTALL_ONE_OK,
		INSTALL_ONE_NOOP,
		INSTALL_ONE_REPORT_FAILED_INSTALLED,
		INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED,
		INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED,
		INSTALL_ONE_REPORT_FAILED_NOOP,
	}
	for code in settled_codes {
		outcome := install_outcome_of_status(i32(code) << 8)
		testing.expect(t, !install_parent_recovery_needed(outcome, 4242, "foo"),
			"committed/no-op child needs no parent recovery")
	}
	// Never-started jobs have no marker-owned recovery to run;
	// qualified names recover like bare ones.
	testing.expect(t, !install_parent_recovery_needed(.Failed, 0, "foo"), "no child, no recovery")
	testing.expect(t, install_parent_recovery_needed(.Failed, 4242, "user/repo/foo"), "qualified name recovers")
	testing.expect(t, !install_parent_recovery_needed(.Skipped, 4242, "foo"), "skipped job needs no recovery")
}

@(test)
test_exempt_retained_result_file_keeps_alias_alive :: proc(t: ^testing.T) {
	// jobs[i].result_file aliases result_files[i]; exempting the
	// retained report from batch-end temp cleanup must not free
	// the allocation history processing still reads.
	path := strings.clone("/tmp/ubrew_inst_result_123", context.allocator)
	result_files := []string{path}
	job := Install_Job{name = "foo", child_pid = 4242, result_file = result_files[0]}
	retained := make([dynamic]string, context.allocator)
	defer {
		for rf in retained {
			delete(rf, context.allocator)
		}
		delete(retained)
	}
	exempt_retained_result_file(result_files, 0, &retained)
	testing.expect_value(t, result_files[0], "")
	testing.expect_value(t, len(retained), 1)
	testing.expect(t, raw_data(retained[0]) == raw_data(path), "ownership moved, not copied or freed")
	testing.expect_value(t, job.result_file, "/tmp/ubrew_inst_result_123")
	testing.expect_value(t,
		deferred_history_event_id(job.name, job.child_pid, job.result_file),
		"deferred:foo:4242:ubrew_inst_result_123")
	// Exempting an already-exempt slot is a no-op.
	exempt_retained_result_file(result_files, 0, &retained)
	testing.expect_value(t, len(retained), 1)
}

@(test)
test_install_note_completion_propagates :: proc(t: ^testing.T) {
	// Diamond: 0 <- 1,2 <- 3. Fail the root; the transition must flag and
	// drain exactly like the pool/simulator path.
	dep := make([][]int, 4, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1, 2}

	graph := dag_graph_build(dep, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)

	outcomes := make([]Install_Outcome, 4, context.allocator)
	defer delete(outcomes)
	batch := Install_Batch{
		outcomes   = outcomes,
		nodes      = graph.nodes,
		dependents = graph.dependents_flat,
	}

	install_note_completion(&batch, 0, .Failed, true)

	testing.expect_value(t, outcomes[0], Install_Outcome.Failed)
	// Direct dependents flagged; counters drained (1->0).
	testing.expect_value(t, graph.nodes[1].skipped, 1)
	testing.expect_value(t, graph.nodes[1].dep_remaining, 0)
	testing.expect_value(t, graph.nodes[2].skipped, 1)
	testing.expect_value(t, graph.nodes[2].dep_remaining, 0)
	// Transitive dependent untouched by THIS call (its parents notify it
	// when they settle as Skipped); only its counter is intact.
	testing.expect_value(t, graph.nodes[3].dep_remaining, 2)
	testing.expect_value(t, graph.nodes[3].skipped, 0)
}

@(test)
test_run_parallel_install_tina_empty :: proc(t: ^testing.T) {
	// Empty batch returns without booting TINA (safe in the test runner).
	// Guarded like the other queue-consuming tests: the call drains
	// the deferred-recovery queue before its empty-batch return, so
	// unguarded it could consume a parallel recovery test's entry
	// and run its recovery outside the queue mutex.
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	ok, backend_available := run_parallel_install_tina(nil, nil, nil, nil, false)
	testing.expect(t, ok, "empty batch must succeed without booting")
	testing.expect(t, backend_available, "empty batch must not report an unavailable backend")
}

@(test)
test_install_child_argv_macos_dependencies :: proc(t: ^testing.T) {
	job := Install_Job{name = "foo", on_request = true, dependencies_pinned = true, macos_dependencies = []string{"gettext"}}
	argv := install_child_argv("ubrew", &job, false, context.allocator)
	defer delete(argv)
	found := false
	for i in 0 ..< len(argv) - 1 {
		if argv[i] == "--expected-macos-dependency" && argv[i + 1] == "gettext" do found = true
	}
	testing.expect(t, found, "macOS dependency snapshot reaches child")
}

@(test)
test_install_child_argv_marks_empty_macos_snapshot :: proc(t: ^testing.T) {
	job := Install_Job{name = "foo", on_request = true, dependencies_pinned = true, dependencies = []string{"zlib"}}
	argv := install_child_argv("ubrew", &job, false, context.allocator)
	defer delete(argv)
	found := false
	for arg in argv do if arg == "--expected-no-macos-dependencies" do found = true
	testing.expect(t, found, "empty macOS dependency snapshot is explicit")
}

@(test)
test_install_outcome_failed_matrix :: proc(t: ^testing.T) {
	testing.expect(t, !install_outcome_failed(.Installed, false), "installed is success")
	testing.expect(t, !install_outcome_failed(.NoOp, false), "no-op is success")
	// Skipped means the formula never ran (dependency failed or cycle); a
	// pure cycle has no Failed job, so Skipped itself must fail the batch.
	testing.expect(t, install_outcome_failed(.Skipped, false), "skipped fails the batch")
	testing.expect(t, install_outcome_failed(.Failed, false), "failed fails the batch")
	testing.expect(t, install_outcome_failed(.Pending, false), "pending fails the batch")
	testing.expect(t, install_outcome_failed(.Running, false), "running fails the batch")
	testing.expect(t, install_outcome_failed(.Installed, true), "protocol failure fails even when installed")
	testing.expect(t, install_outcome_failed(.NoOp, true), "protocol failure fails even on no-op")
}

@(test)
test_legacy_pool_cycle_fails_batch :: proc(t: ^testing.T) {
	// Pure cycle through the legacy thread pool: no node is ever seeded, so
	// the batch must fail rather than report success installing nothing.
	// (The TINA path covers the same case via .Skipped outcomes.)
	prev := os.get_env("UBREW_TINA_INSTALLS", context.allocator)
	defer {
		os.set_env("UBREW_TINA_INSTALLS", prev)
		delete(prev, context.allocator)
	}
	os.set_env("UBREW_TINA_INSTALLS", "0")
	formulas := []formula.Formula{{name = "cycle-a", version = "1.0"}, {name = "cycle-b", version = "1.0"}}
	deps := [][]int{{1}, {0}}
	ok := run_parallel_formula_install(formulas, []bool{false, false}, []bool{true, true}, deps, false)
	testing.expect(t, !ok, "cyclic batch must fail on the legacy pool")
}

@(test)
test_install_note_reaped_decodes_status :: proc(t: ^testing.T) {
	// Deadline cleanup reaps through install_note_reaped: a child that
	// exited 0 after the last poll must count as Installed (dependent not
	// skipped), a SIGKILLed child as Failed (dependent skipped).
	make_batch :: proc() -> (Install_Batch, DAG_Graph) {
		graph := dag_graph_build([][]int{{}, {0}}, context.allocator)
		batch := Install_Batch{
			jobs     = make([]Install_Job, 2, context.allocator),
			outcomes = make([]Install_Outcome, 2, context.allocator),
			nodes    = graph.nodes,
			dependents = graph.dependents_flat,
		}
		batch.outcomes[0] = .Running
		batch.outcomes[1] = .Pending
		return batch, graph
	}
	free_batch :: proc(batch: ^Install_Batch, graph: ^DAG_Graph) {
		delete(batch.jobs, context.allocator)
		delete(batch.outcomes, context.allocator)
		dag_graph_destroy(graph, context.allocator)
	}

	batch, graph := make_batch()
	install_note_reaped(&batch, 0, 0, 0)
	testing.expect_value(t, batch.outcomes[0], Install_Outcome.Installed)
	testing.expect_value(t, graph.nodes[1].skipped, i32(0))
	free_batch(&batch, &graph)

	batch, graph = make_batch()
	install_note_reaped(&batch, 0, 0, 9) // SIGKILL: signaled, not exited
	testing.expect_value(t, batch.outcomes[0], Install_Outcome.Failed)
	testing.expect_value(t, graph.nodes[1].skipped, i32(1))
	free_batch(&batch, &graph)

	batch, graph = make_batch()
	install_note_reaped(&batch, 0, 0, INSTALL_ONE_NOOP << 8)
	testing.expect_value(t, batch.outcomes[0], Install_Outcome.NoOp)
	testing.expect_value(t, graph.nodes[1].skipped, i32(0))
	free_batch(&batch, &graph)
}

@(test)
test_opt_links_point_to_keg_in :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-opt-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	target := strings.concatenate({base, "/Cellar/foo/1.0"}, context.temp_allocator)
	_ = os.make_directory_all(target, os.perm(0o755))
	prefix_a := strings.concatenate({base, "/a"}, context.temp_allocator)
	prefix_b := strings.concatenate({base, "/b"}, context.temp_allocator)
	_ = os.make_directory_all(strings.concatenate({prefix_a, "/opt"}, context.temp_allocator), os.perm(0o755))
	_ = os.make_directory_all(strings.concatenate({prefix_b, "/opt"}, context.temp_allocator), os.perm(0o755))

	// No opt links yet (kill before opt step): not committed evidence.
	testing.expect(t, !opt_links_point_to_keg_in([]string{prefix_a, prefix_b}, "foo", target), "missing opt links")
	// Only one prefix linked (kill between the two): still not evidence.
	_ = os.symlink(target, strings.concatenate({prefix_a, "/opt/foo"}, context.temp_allocator))
	testing.expect(t, !opt_links_point_to_keg_in([]string{prefix_a, prefix_b}, "foo", target), "partial opt links")
	// Both linked at the target: linking finished.
	_ = os.symlink(target, strings.concatenate({prefix_b, "/opt/foo"}, context.temp_allocator))
	testing.expect(t, opt_links_point_to_keg_in([]string{prefix_a, prefix_b}, "foo", target), "complete opt links")
	testing.expect(t, !opt_links_point_to_keg_in(nil, "foo", target), "no prefixes is not evidence")

	// Error-bearing classification: confirmed absence/other target
	// is a Mismatch; an opt path that cannot be inspected (parent
	// is a regular file: ENOTDIR) is Unknown, never a Mismatch, so
	// recovery cannot clean up on a transient read failure.
	testing.expect_value(t, opt_links_point_to_keg_state_in([]string{prefix_a, prefix_b}, "foo", target), Keg_Selection_State.Match)
	testing.expect_value(t, opt_links_point_to_keg_state_in([]string{prefix_a}, "missing", target), Keg_Selection_State.Mismatch)
	blocker := strings.concatenate({base, "/blocker"}, context.temp_allocator)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	testing.expect_value(t, opt_links_point_to_keg_state_in([]string{blocker}, "foo", target), Keg_Selection_State.Unknown)
	// A conclusive Mismatch defeats commitment even beside Unknown.
	testing.expect_value(t, opt_links_point_to_keg_state_in([]string{blocker, prefix_a}, "missing", target), Keg_Selection_State.Mismatch)
}

@(test)
test_deferred_recovery_payload_persist_load :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-extract-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		force = true,
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "",
		snapshot_old_version = "1.0",
		target_retained = true,
		target_committed = true,
		snapshot_inspection_failed = true,
		snapshot_selection_generation = 7,
		result_file = "/tmp/ubrew-retained-report",
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist payload")
	// A second attempt for the same formula gets its own file, and
	// another formula's file never enters foo's candidate scan.
	second := payload
	second.pid = 4243
	testing.expect(t, persist_deferred_recovery(base, second), "persist second payload")
	other := payload
	other.pid = 4244
	other.name = "foo-bar"
	other.snapshot_name = "foo-bar"
	testing.expect(t, persist_deferred_recovery(base, other), "persist other formula payload")

	candidates, scan_ok := deferred_recovery_candidate_paths(base, "foo")
	testing.expect(t, scan_ok, "candidate scan succeeds")
	testing.expect_value(t, len(candidates), 2)
	if len(candidates) == 2 {
		testing.expect(t, strings.has_suffix(candidates[0], "foo-4242.json"), "oldest payload first")
		testing.expect(t, strings.has_suffix(candidates[1], "foo-4243.json"), "newer payload second")
		loaded, ok, _ := load_deferred_recovery(candidates[0], "foo")
		testing.expect(t, ok, "load persisted payload")
		if ok {
			defer destroy_deferred_recovery_payload(&loaded)
			testing.expect_value(t, loaded.pid, i64(4242))
			testing.expect_value(t, loaded.name, "foo")
			testing.expect_value(t, loaded.version, "2.0")
			testing.expect_value(t, loaded.old_version, "1.0")
			testing.expect(t, loaded.force && loaded.attempt_mutated, "flags round-trip")
			testing.expect_value(t, loaded.snapshot_old_prefix_opt, "../Cellar/foo/1.0")
			testing.expect(t, loaded.target_retained, "retained-target evidence round-trips")
			testing.expect(t, loaded.target_committed, "committed-target evidence round-trips")
			testing.expect(t, loaded.snapshot_inspection_failed, "snapshot inspection flag round-trips")
			testing.expect_value(t, loaded.snapshot_selection_generation, i64(7))
			testing.expect_value(t, loaded.result_file, "/tmp/ubrew-retained-report")
		}
		// A payload persisted before target_retained /
		// snapshot_inspection_failed existed must still load, with
		// both flags false (no retained-target evidence was
		// recorded by the older writer).
		legacy_path := fmt.tprintf("%s/foo-4240.json", base)
		legacy_json := `{"pid":4240,"name":"foo","version":"2.0","old_version":"1.0","force":true,"attempt_mutated":true,"snapshot_name":"foo","snapshot_failed_version":"2.0","snapshot_old_linked_version":"1.0","snapshot_old_prefix_opt":"../Cellar/foo/1.0","snapshot_old_hb_opt":"","snapshot_old_version":"1.0"}`
		testing.expect(t, os.write_entire_file_from_string(legacy_path, legacy_json) == nil, "write legacy payload fixture")
		legacy, legacy_ok, legacy_read_failed := load_deferred_recovery(legacy_path, "foo")
		testing.expect(t, legacy_ok && !legacy_read_failed, "legacy payload without new fields loads")
		if legacy_ok {
			defer destroy_deferred_recovery_payload(&legacy)
			testing.expect(t, !legacy.target_retained, "legacy payload has no retained-target evidence")
			testing.expect(t, !legacy.target_committed, "legacy payload has no committed-target evidence")
			testing.expect(t, !legacy.snapshot_inspection_failed, "legacy payload snapshot flag defaults false")
			testing.expect_value(t, legacy.snapshot_selection_generation, i64(0))
			testing.expect_value(t, legacy.result_file, "")
			testing.expect_value(t, legacy.version, "2.0")
		}
		_ = os.remove(legacy_path)
		// A payload is never consumed for a different formula, and a
		// path-escaping version is rejected rather than joined into
		// a Cellar path.
		_, wrong_name_ok, wrong_read_failed := load_deferred_recovery(candidates[0], "bar")
		testing.expect(t, !wrong_name_ok, "payload rejected for other formula")
		testing.expect(t, !wrong_read_failed, "invalid payload is not a read failure")
		// A missing payload is neither usable nor a read failure
		// (nothing to retain); an existing but unreadable one is a
		// read failure the caller must retain. A directory at the
		// payload path exists but cannot be read as a file.
		_, missing_ok, missing_read_failed := load_deferred_recovery(fmt.tprintf("%s/nope-1.json", base), "foo")
		testing.expect(t, !missing_ok && !missing_read_failed, "missing payload is not a read failure")
		dir_path := fmt.tprintf("%s/dir-1.json", base)
		testing.expect(t, os.make_directory(dir_path, os.perm(0o755)) == nil, "create directory payload fixture")
		_, dir_ok, dir_read_failed := load_deferred_recovery(dir_path, "foo")
		testing.expect(t, !dir_ok && dir_read_failed, "unreadable existing payload is a read failure")
		// A payload under a regular file fails both read and stat
		// with ENOTDIR: os.exists would call it absent and the
		// payload would be discarded, but the read error itself is
		// not Not_Exist, so it must be retained as a read failure.
		blocker := fmt.tprintf("%s/blocker", base)
		_ = os.write_entire_file_from_string(blocker, "file, not a directory")
		_, blocked_ok, blocked_read_failed := load_deferred_recovery(fmt.tprintf("%s/foo-1.json", blocker), "foo")
		testing.expect(t, !blocked_ok && blocked_read_failed, "stat-failing payload is a read failure, not absent")
	}
	escaping := payload
	escaping.pid = 4245
	escaping.version = "../escape"
	testing.expect(t, !persist_deferred_recovery(base, escaping), "escaping version rejected")
	// No-replace persist (lock-blocked parent): publishes when no
	// attempt payload exists, and keeps the existing payload
	// untouched when one does, so the child's richer evidence is
	// never overwritten outside the formula lock.
	blocked := payload
	blocked.pid = 4246
	testing.expect(t, persist_deferred_recovery_no_replace(base, blocked), "no-replace persist publishes absent payload")
	blocked.version = "3.0"
	blocked.snapshot_failed_version = "3.0"
	testing.expect(t, persist_deferred_recovery_no_replace(base, blocked), "no-replace persist with existing payload is durable")
	kept, kept_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4246), "foo")
	testing.expect(t, kept_ok, "kept payload loads")
	if kept_ok {
		defer destroy_deferred_recovery_payload(&kept)
		testing.expect_value(t, kept.version, "2.0")
	}
	missing_candidates, missing_scan_ok := deferred_recovery_candidate_paths(fmt.tprintf("%s/does-not-exist", base), "foo")
	testing.expect(t, missing_scan_ok, "missing recovery dir scans as empty")
	testing.expect_value(t, len(missing_candidates), 0)
	tail_candidates, tail_scan_ok := deferred_recovery_candidate_paths(base, "foo")
	testing.expect(t, tail_scan_ok, "candidate scan still succeeds")
	testing.expect_value(t, len(tail_candidates), 3)
}

@(test)
test_deferred_recovery_long_formula_name :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A formula name near NAME_MAX must still persist: the final
	// basename `<name>-<pid>.json` and especially the temp
	// basename overflowed 255 bytes, so the child aborted before
	// mutation. Keys are bounded (hash-suffixed), temp names are
	// fixed-length, and both scanners derive the writer's key.
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-long-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	long_a := strings.repeat("a", 300, context.temp_allocator)
	long_b := strings.concatenate({strings.repeat("a", 299, context.temp_allocator), "b"}, context.temp_allocator)
	testing.expect(t, deferred_recovery_main_key(long_a) != deferred_recovery_main_key(long_b), "distinct long names key distinct payloads")
	testing.expect(t, len(deferred_recovery_main_key(long_a)) <= 239, "main key bounded")
	testing.expect(t, len(deferred_supplement_key(long_a)) <= 197, "supplement key bounded")
	testing.expect_value(t, deferred_recovery_main_key("foo"), "foo")
	testing.expect_value(t, deferred_recovery_main_key("org/repo/foo"), "org_2frepo_2ffoo")
	testing.expect(t, deferred_recovery_main_key("org/repo/foo") != deferred_recovery_main_key("org_repo_foo"), "slash and underscore names key distinct payloads")
	testing.expect(t, deferred_supplement_key("org/repo/foo") != deferred_supplement_key("org_repo_foo"), "slash and underscore names key distinct supplements")

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = long_a,
		version = "2.0",
		old_version = "1.0",
		snapshot_name = long_a,
		history_install_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist long-name payload")
	testing.expect(t, persist_deferred_recovery_no_replace(base, payload), "no-replace long-name payload durable")
	candidates, scan_ok := deferred_recovery_candidate_paths(base, long_a)
	testing.expect(t, scan_ok, "long-name candidate scan succeeds")
	testing.expect_value(t, len(candidates), 1)
	if len(candidates) == 1 {
		testing.expect(t, len(os.base(candidates[0])) <= 255, "payload basename within NAME_MAX")
		loaded, ok, _ := load_deferred_recovery(candidates[0], long_a)
		testing.expect(t, ok, "load long-name payload")
		if ok {
			defer destroy_deferred_recovery_payload(&loaded)
			testing.expect_value(t, loaded.name, long_a)
		}
	}
	other_candidates, other_ok := deferred_recovery_candidate_paths(base, long_b)
	testing.expect(t, other_ok && len(other_candidates) == 0, "other long name scans empty")

	testing.expect(t, persist_deferred_supplement(base, payload), "persist long-name supplement")
	supplement_paths, supplement_pids, supplement_ok := deferred_supplement_paths(base, long_a)
	testing.expect(t, supplement_ok, "long-name supplement scan succeeds")
	testing.expect_value(t, len(supplement_paths), 1)
	if len(supplement_paths) == 1 {
		testing.expect(t, len(os.base(supplement_paths[0])) <= 255, "supplement basename within NAME_MAX")
		testing.expect_value(t, int(supplement_pids[0]), 4242)
	}
}

@(test)
test_version_report_matches :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-version-report-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	path := strings.clone(os.name(tmp), context.allocator)
	defer delete(path, context.allocator)
	defer os.remove(path)
	_ = os.close(tmp)

	// Empty report (child died before kernel success) never matches.
	testing.expect(t, !version_report_matches(path, "2.0"), "empty report does not match")
	_ = os.write_entire_file_from_string(path, "2.0")
	testing.expect(t, version_report_matches(path, "2.0"), "exact version matches")
	testing.expect(t, !version_report_matches(path, "2.1"), "different version does not match")
	testing.expect(t, !version_report_matches(path, ""), "empty expected version does not match")
	testing.expect(t, !version_report_matches("", "2.0"), "missing report path does not match")
	testing.expect(t, !version_report_matches(fmt.tprintf("%s.missing", path), "2.0"), "missing report file does not match")
}

@(test)
test_remove_owned_opt_link_inspection_failure :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-opt-remove-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(fmt.tprintf("%s/opt", base), os.perm(0o755))
	target := fmt.tprintf("%s/Cellar/foo/2.0", base)
	other := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(target, os.perm(0o755))
	_ = os.make_directory_all(other, os.perm(0o755))
	link := fmt.tprintf("%s/opt/foo", base)

	// Confirmed missing: no cleanup failure.
	testing.expect(t, !remove_owned_opt_link(link, target), "missing opt link")
	// Another selection's link: preserved, no failure.
	_ = os.symlink(other, link)
	testing.expect(t, !remove_owned_opt_link(link, target), "other selection preserved")
	testing.expect(t, os.exists(link), "other link remains")
	_ = os.remove(link)
	// This attempt's link: removed.
	_ = os.symlink(target, link)
	testing.expect(t, !remove_owned_opt_link(link, target), "owned link removed")
	testing.expect(t, !os.exists(link), "owned link gone")
	// Non-symlink entry: external state, preserved.
	_ = os.write_entire_file(link, transmute([]u8)string("file"))
	testing.expect(t, !remove_owned_opt_link(link, target), "non-symlink preserved")
	testing.expect(t, os.exists(link), "non-symlink remains")
	// Uninspectable link path (through a regular file: ENOTDIR, not
	// Not_Exist): cleanup failure so recovery is retained.
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file(blocker, transmute([]u8)string("file"))
	testing.expect(
		t,
		remove_owned_opt_link(fmt.tprintf("%s/opt/foo", blocker), target),
		"inspection failure retains recovery",
	)
}

@(test)
test_inspect_dir_distinguishes_unknown_from_absent :: proc(t: ^testing.T) {
	// Recovery must not fold a stat failure into absence: a target
	// under a regular file (ENOTDIR) is Unknown and retains recovery,
	// while a missing path is confirmed Absent.
	tmp, tmp_err := os.create_temp_file("", "ubrew-inspect-dir-")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	testing.expect_value(t, inspect_dir(base), Dir_Inspection.Directory)
	testing.expect_value(t, inspect_dir(fmt.tprintf("%s/missing", base)), Dir_Inspection.Absent)
	testing.expect(t, path_confirmed_absent(fmt.tprintf("%s/missing", base)), "missing path confirmed absent")
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	testing.expect_value(t, inspect_dir(blocker), Dir_Inspection.Absent)
	testing.expect_value(t, inspect_dir(fmt.tprintf("%s/keg", blocker)), Dir_Inspection.Unknown)
	testing.expect(t, !path_confirmed_absent(fmt.tprintf("%s/keg", blocker)), "stat-failing path is not confirmed absent")
	testing.expect(t, !path_confirmed_absent(blocker), "existing file is not absent")
	testing.expect_value(t, inspect_path(base), Path_Inspection.Present)
	testing.expect_value(t, inspect_path(blocker), Path_Inspection.Present)
	testing.expect_value(t, inspect_path(fmt.tprintf("%s/missing", base)), Path_Inspection.Absent)
	testing.expect_value(t, inspect_path(fmt.tprintf("%s/keg", blocker)), Path_Inspection.Unknown)
}

@(test)
test_prefer_existing_snapshot_equal_generation :: proc(t: ^testing.T) {
	// Equal generation: the child's complete lock-time snapshot wins,
	// because installs change the selection without advancing it.
	testing.expect(t, prefer_existing_snapshot(false, 3, false, 3), "equal generation: child wins")
	testing.expect(t, prefer_existing_snapshot(false, 3, false, 4), "newer generation: child wins")
	testing.expect(t, !prefer_existing_snapshot(false, 4, false, 3), "older generation: parent wins")
	testing.expect(t, prefer_existing_snapshot(true, 4, false, 3), "complete child beats incomplete parent")
	testing.expect(t, !prefer_existing_snapshot(false, 3, true, 3), "incomplete child never replaces complete parent")
	testing.expect(t, !prefer_existing_snapshot(true, 3, true, 3), "both incomplete: keep parent")
}

@(test)
test_deferred_recovery_markers_owned_scans_all_parked_backups :: proc(t: ^testing.T) {
	tmp, tmp_err := os.create_temp_file("", "ubrew-markers-owned-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	cellar := fmt.tprintf("%s/foo", base)
	_ = os.make_directory_all(cellar, os.perm(0o755))

	// Missing rack: no markers, and that is proven absence.
	owned, unknown := deferred_recovery_markers_owned_in(fmt.tprintf("%s/missing", base), 4242)
	testing.expect(t, !owned && !unknown, "missing rack has no markers")

	// Foreign markers only (another attempt's target and backup).
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_3.0.active", cellar), "9999\n")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_2.0.active", cellar), "9999\n")
	owned, unknown = deferred_recovery_markers_owned_in(cellar, 4242)
	testing.expect(t, !owned && !unknown, "foreign markers are not owned")

	// An owned parked-backup marker for a version other than the
	// payload's old_version (2.0 was restored, 1.0's restore
	// failed): recovery must not be superseded while it survives.
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_1.0.active", cellar), "4242\n")
	owned, unknown = deferred_recovery_markers_owned_in(cellar, 4242)
	testing.expect(t, owned && !unknown, "owned non-old-version parked marker found")

	// An uninspectable marker (a directory at the marker path) is
	// unknown, never absence, even once no owned marker remains.
	_ = os.make_directory(fmt.tprintf("%s/.ubrew_bak_0.9.active", cellar), os.perm(0o755))
	owned, unknown = deferred_recovery_markers_owned_in(cellar, 4242)
	testing.expect(t, owned && unknown, "unreadable marker is unknown")
	_ = os.remove(fmt.tprintf("%s/.ubrew_bak_1.0.active", cellar))
	owned, unknown = deferred_recovery_markers_owned_in(cellar, 4242)
	testing.expect(t, !owned && unknown, "inspection failure alone retains recovery")

	// Enumeration failure (rack under a regular file: ENOTDIR) is
	// unknown too.
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	owned, unknown = deferred_recovery_markers_owned_in(fmt.tprintf("%s/foo", blocker), 4242)
	testing.expect(t, !owned && unknown, "enumeration failure is unknown")
}

@(test)
test_consume_deferred_recovery_retained_unreadable_report :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A retained report the parent could not read may carry the
	// only committed evidence for a fresh install (empty
	// old_version). While it stays unreadable, consume must retain
	// payload and report and leave the keg alone; once readable
	// with committed_version matching, the keg is preserved and
	// payload and report are consumed.
	tmp, tmp_err := os.create_temp_file("", "ubrew-retained-report-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/1.0", foo_cellar)
	marker := fmt.tprintf("%s/.ubrew_target_1.0.active", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(marker, "4242\n")

	// Report under a regular file: read fails with ENOTDIR, not
	// confirmed absence.
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	report_path := fmt.tprintf("%s/report", blocker)
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		old_version = "",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_inspection_failed = true,
		result_file = report_path,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist payload with retained report")
	testing.expect(t, !consume_deferred_recovery("foo"), "unreadable retained report blocks consume")
	testing.expect(t, os.is_dir(keg), "fresh keg preserved while report unreadable")
	testing.expect(t, os.exists(marker), "target marker retained while report unreadable")
	testing.expect(t, os.exists(deferred_recovery_path(base, "foo", 4242)), "payload retained while report unreadable")

	// Report becomes readable and carries committed evidence.
	_ = os.remove(blocker)
	_ = os.make_directory_all(blocker, os.perm(0o755))
	_ = os.write_entire_file_from_string(report_path, "removed_existing=0\ncommitted_version=1.0\n")
	testing.expect(t, consume_deferred_recovery("foo"), "readable committed report lets consume complete")
	testing.expect(t, os.is_dir(keg), "committed fresh keg preserved")
	testing.expect(t, !os.exists(marker), "owned target marker dropped")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed")
	testing.expect(t, !os.exists(report_path), "retained report removed after consume")
}

@(test)
test_consume_deferred_recovery_records_pending_history_once :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// The parent could not read the report, so it recorded no
	// history and queued recovery with both history events
	// pending. While the report stays unreadable nothing is
	// recorded; once readable and confirming commitment, consume
	// submits the missing Uninstall + Install exactly once before
	// discarding report and payload.
	tmp, tmp_err := os.create_temp_file("", "ubrew-pending-history-*")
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

	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/1.0", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_1.0.active", foo_cellar), "4242\n")
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	report_path := fmt.tprintf("%s/report", blocker)
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_inspection_failed = true,
		result_file = report_path,
		history_install_pending = true,
		history_uninstall_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist payload with pending history")
	testing.expect(t, !consume_deferred_recovery("foo"), "unreadable report blocks consume")
	testing.expect(t, !os.exists(history.HISTORY_FILE), "no history recorded while report unreadable")

	_ = os.remove(blocker)
	_ = os.make_directory_all(blocker, os.perm(0o755))
	_ = os.write_entire_file_from_string(report_path,
		"removed_existing=1\nremoved_ubrew_owned=1\nremoved_version=0.9\nprior_version=0.9\ncommitted_version=1.0\n")
	testing.expect(t, consume_deferred_recovery("foo"), "readable committed report lets consume complete")
	testing.expect(t, os.is_dir(keg), "committed keg preserved")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 2)
	if len(foo_entries) == 2 {
		testing.expect(t, foo_entries[0].action == "uninstall" && foo_entries[0].version == "0.9", "pending Uninstall recorded first")
		testing.expect(t, foo_entries[1].action == "install" && foo_entries[1].version == "1.0", "pending Install recorded (prior removal, not Upgrade)")
	}
	// Payload and report are consumed: a second pass records nothing.
	testing.expect(t, consume_deferred_recovery("foo"), "second consume is a no-op")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 2)
}

@(test)
test_consume_persists_in_process_removal_before_report_retention :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// The surviving payload names no removal and the retained
	// report is unreadable: consume folds this process's
	// in-memory removal/commitment facts in, then retains for
	// retry. Those facts must be persisted before the
	// retention, or the retry settles the Uninstall as not
	// owed from the stale on-disk payload.
	tmp, tmp_err := os.create_temp_file("", "ubrew-in-process-removal-*")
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
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	payload := Deferred_Recovery_Payload{
		pid = i64(os.get_pid()),
		name = "foo",
		version = "1.0",
		old_version = "0.9",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		result_file = fmt.tprintf("%s/report", blocker),
		history_install_pending = true,
		history_event_id = "deferred:foo:in-process-test",
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist payload without removal facts")
	testing.expect(t, !consume_deferred_recovery("foo", "1.0", "deferred:foo:in-process-test", "", "0.9", true),
		"unreadable report retains consume")
	loaded, ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", posix.pid_t(os.get_pid())), "foo")
	testing.expect(t, ok, "retained payload reloads")
	if ok {
		defer destroy_deferred_recovery_payload(&loaded)
		testing.expect_value(t, loaded.removed_version, "0.9")
		testing.expect(t, loaded.removed_ubrew_owned, "removal ownership persisted")
		testing.expect(t, loaded.history_uninstall_pending, "Uninstall pending persisted")
		testing.expect(t, loaded.target_committed, "commitment persisted")
		testing.expect_value(t, loaded.history_event_id, "deferred:foo:in-process-test")
	}
	// A foreign keg's removal merges and persists too: no
	// Uninstall is owed for it, but dropping the fact made
	// settlement record an Upgrade from the deleted foreign
	// keg instead of an Install.
	bar_keg := fmt.tprintf("%s/Cellar/bar/1.0", base)
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	bar_payload := Deferred_Recovery_Payload{
		pid = i64(os.get_pid()),
		name = "bar",
		version = "1.0",
		old_version = "0.9",
		snapshot_name = "bar",
		snapshot_failed_version = "1.0",
		result_file = fmt.tprintf("%s/report", blocker),
		history_install_pending = true,
		history_event_id = "deferred:bar:in-process-test",
	}
	testing.expect(t, persist_deferred_recovery(base, bar_payload), "persist bar payload without removal facts")
	testing.expect(t, !consume_deferred_recovery("bar", "1.0", "deferred:bar:in-process-test", "", "0.9", false),
		"unreadable report retains bar consume")
	bar_loaded, bar_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "bar", posix.pid_t(os.get_pid())), "bar")
	testing.expect(t, bar_ok, "retained bar payload reloads")
	if bar_ok {
		defer destroy_deferred_recovery_payload(&bar_loaded)
		testing.expect_value(t, bar_loaded.removed_version, "0.9")
		testing.expect(t, !bar_loaded.removed_ubrew_owned, "foreign removal ownership persisted as foreign")
		testing.expect(t, !bar_loaded.history_uninstall_pending, "no Uninstall pending for a foreign keg")
	}
	// Durable owned removal plus an in-process foreign prior
	// removal: the owned fact and its pending Uninstall
	// survive, and the prior removal records separately.
	baz_keg := fmt.tprintf("%s/Cellar/baz/1.0", base)
	_ = os.make_directory_all(baz_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", baz_keg), "{}")
	baz_payload := Deferred_Recovery_Payload{
		pid = i64(os.get_pid()),
		name = "baz",
		version = "1.0",
		old_version = "0.9",
		snapshot_name = "baz",
		snapshot_failed_version = "1.0",
		result_file = fmt.tprintf("%s/report", blocker),
		history_install_pending = true,
		history_uninstall_pending = true,
		history_event_id = "deferred:baz:in-process-test",
		removed_version = "0.5",
		removed_ubrew_owned = true,
	}
	testing.expect(t, persist_deferred_recovery(base, baz_payload), "persist baz payload with owned removal")
	testing.expect(t, !consume_deferred_recovery("baz", "1.0", "deferred:baz:in-process-test", "", "0.9", false),
		"unreadable report retains baz consume")
	baz_loaded, baz_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "baz", posix.pid_t(os.get_pid())), "baz")
	testing.expect(t, baz_ok, "retained baz payload reloads")
	if baz_ok {
		defer destroy_deferred_recovery_payload(&baz_loaded)
		testing.expect_value(t, baz_loaded.removed_version, "0.5")
		testing.expect(t, baz_loaded.removed_ubrew_owned, "owned removal fact preserved")
		testing.expect(t, baz_loaded.removed_prior, "foreign prior removal recorded separately")
		testing.expect(t, baz_loaded.history_uninstall_pending, "owned Uninstall still pending")
	}
}

@(test)
test_clean_success_history_obligation_replays_and_acks :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A supervised child that completes cleanly leaves a
	// history-only payload (pending flags + removal facts,
	// target_committed, attempt_mutated=false) until the parent
	// acknowledges. If the supervisor dies before batch-end
	// history — and even if its result-report temp file is gone —
	// the next consume records the forced-removal Uninstall and
	// the Install exactly once. A parent that does submit (same
	// event IDs) acks the payload away with no duplicates. An
	// uninstall in the window drains the obligation first, so
	// history stays in operation order: Install, then Uninstall.
	tmp, tmp_err := os.create_temp_file("", "ubrew-history-obligation-*")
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
	seed :: proc(base, name: string, pid: i64) {
		keg := fmt.tprintf("%s/Cellar/%s/1.0", base, name)
		_ = os.make_directory_all(keg, os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{\"source\":\"ubrew\"}")
		payload := Deferred_Recovery_Payload{
			pid = pid,
			name = name,
			version = "1.0",
			old_version = "0.9",
			force = true,
			attempt_mutated = false,
			snapshot_name = name,
			snapshot_failed_version = "1.0",
			snapshot_old_version = "0.9",
			target_committed = true,
			result_file = fmt.tprintf("%s/gone-report-%s", base, name),
			report_parent_pending = true,
			history_install_pending = true,
			history_uninstall_pending = true,
			removed_version = "0.9",
			removed_ubrew_owned = true,
		}
		_ = persist_deferred_recovery(base, payload)
	}

	// Supervisor-death replay, report absent: payload facts alone
	// settle Uninstall 0.9 + Install 1.0 (prior removed), once.
	seed(base, "foo", 4242)
	// The persisted payload carries its stable event identity
	// explicitly, even though the seed left it empty (the
	// supervised shape): replay deduplicates under it instead
	// of appending again after a crash before acknowledgement.
	if seeded, ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo"); ok {
		testing.expect_value(t, seeded.history_event_id, "deferred:foo:4242:gone-report-foo")
		destroy_deferred_recovery_payload(&seeded)
	} else {
		testing.expect(t, false, "seeded payload reloads")
	}
	testing.expect(t, has_pending_deferred_recovery("foo"), "clean-success obligation is discoverable")
	testing.expect(t, consume_deferred_recovery("foo"), "consume replays obligation")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/1.0", base)), "committed keg preserved")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "obligation retired after replay")

	// Parent submits with the deferred event IDs, then acks:
	// payload gone, a later consume records nothing more.
	seed(base, "bar", 4243)
	writer: History_Writer
	event_base := deferred_history_event_id("bar", 4243, fmt.tprintf("%s/gone-report-bar", base))
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Uninstall, name = "bar", version = "0.9", event_id = uninstall_event_id(event_base, "0.9")}), "parent Uninstall submits")
	testing.expect(t, history_writer_submit(&writer, History_Op{kind = .Install, name = "bar", version = "1.0", event_id = fmt.tprintf("%s:install", event_base)}), "parent Install submits")
	ack_deferred_history_payload("bar", 4243, fmt.tprintf("%s/gone-report-bar", base))
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "ack retires obligation payload")
	testing.expect(t, consume_deferred_recovery("bar"), "consume after ack is a no-op")

	// Uninstall during the window: drains the obligation first,
	// so entries are Install then Uninstall (append order), and
	// the keg is removed.
	seed(base, "baz", 4244)
	testing.expect(t, remove_formula("baz", false), "uninstall succeeds after draining obligation")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/baz", base)), "keg removed")

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	replay_names := []string{"foo", "bar"}
	for name in replay_names {
		es := entries[name]
		testing.expect_value(t, len(es), 2)
		if len(es) == 2 {
			testing.expect(t, es[0].action == "uninstall" && es[0].version == "0.9", "forced-removal Uninstall recorded")
			testing.expect(t, es[1].action == "install" && es[1].version == "1.0", "Install recorded exactly once")
		}
	}
	baz := entries["baz"]
	testing.expect_value(t, len(baz), 3)
	if len(baz) == 3 {
		testing.expect(t, baz[0].action == "uninstall" && baz[0].version == "0.9", "forced-removal Uninstall first")
		testing.expect(t, baz[1].action == "install" && baz[1].version == "1.0", "Install before later Uninstall")
		testing.expect(t, baz[2].action == "uninstall" && baz[2].version == "1.0", "uninstall of installed keg last")
	}
}

@(test)
test_consume_in_process_commitment_records_install :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Fresh standalone install whose pre-mutation payload
	// persisted but whose final payload writes both failed: the
	// surviving payload is target_committed=false, both history
	// flags pending, no result report, and the keg is healthy.
	// Settling without the attempt's in-memory committed_version
	// reads the keg as superseded and settles the owed Install
	// as not owed — success with the event lost. The ack must
	// carry the fact, scoped to this process, the committed
	// version, and the attempt identity: a mismatched version,
	// another process's payload, or another attempt's identity
	// records nothing. When settlement itself cannot complete,
	// the obligation is retained with the commitment persisted,
	// so a plain retry still records the Install exactly once.
	tmp, tmp_err := os.create_temp_file("", "ubrew-in-process-commitment-*")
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
	seed :: proc(base, name: string, pid: i64, event_id: string, old_version := "") {
		keg := fmt.tprintf("%s/Cellar/%s/1.0", base, name)
		_ = os.make_directory_all(keg, os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
		_ = os.symlink(keg, fmt.tprintf("%s/prefix/opt/%s", base, name))
		_ = os.symlink(fmt.tprintf("../../../Cellar/%s/1.0", name), fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name))
		payload := Deferred_Recovery_Payload{
			pid = pid,
			name = name,
			version = "1.0",
			old_version = old_version,
			attempt_mutated = true,
			snapshot_name = name,
			snapshot_failed_version = "1.0",
			target_committed = false,
			history_install_pending = true,
			history_uninstall_pending = true,
			history_event_id = event_id,
		}
		_ = persist_deferred_recovery(base, payload)
	}
	own_pid := i64(os.get_pid())

	// Matching fact through the standalone ack: Install recorded
	// once, obligation retired, a second consume adds nothing.
	seed(base, "foo", own_pid, "deferred:foo:test-attempt-foo", "0.9")
	// The ack also carries the attempt's removal facts: the
	// surviving pre-parking payload names no removed version
	// (both final payload writes failed after the old keg was
	// deleted), so without them the Uninstall settles as not
	// owed and is lost while the install reports success.
	rep := Install_Kernel_Report{
		committed_version = "1.0",
		history_event_id = "deferred:foo:test-attempt-foo",
		history_obligation_retained = true,
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.9",
	}
	handled, settled := ack_kernel_history_obligation_committed("foo", &rep)
	testing.expect(t, handled && settled, "ack settles the obligation")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", posix.pid_t(own_pid))), "obligation retired after ack")
	testing.expect(t, consume_deferred_recovery("foo", "1.0", "deferred:foo:test-attempt-foo"), "second consume is a no-op")

	// Mismatched committed version: the fact does not apply.
	seed(base, "bar", own_pid, "deferred:bar:test-attempt-bar")
	testing.expect(t, consume_deferred_recovery("bar", "2.0", "deferred:bar:test-attempt-bar"), "mismatched version consume completes")

	// Another process's payload cannot claim this commitment.
	seed(base, "baz", 4242, "deferred:baz:test-attempt-baz")
	testing.expect(t, consume_deferred_recovery("baz", "1.0", "deferred:baz:test-attempt-baz"), "other-process consume completes")

	// Another attempt in this process (different identity)
	// cannot claim it either.
	seed(base, "qux", own_pid, "deferred:qux:test-attempt-qux")
	testing.expect(t, consume_deferred_recovery("qux", "1.0", "deferred:qux:other-attempt"), "other-attempt consume completes")

	// Settlement cannot complete (history unwritable, a
	// directory at HISTORY_FILE): consume reports unsettled and
	// retains the obligation with the commitment persisted, so
	// the plain retry records the Install.
	seed(base, "zed", own_pid, "deferred:zed:test-attempt-zed")
	_ = os.make_directory_all(fmt.tprintf("%s/db", base), os.perm(0o755))
	// Earlier seeds already recorded history, so HISTORY_FILE is
	// a regular file: move it aside before putting a directory
	// in its place, or make_directory_all silently no-ops and
	// the write succeeds.
	history_aside := fmt.tprintf("%s.aside", history.HISTORY_FILE)
	_ = os.rename(history.HISTORY_FILE, history_aside)
	_ = os.make_directory_all(history.HISTORY_FILE, os.perm(0o755))
	testing.expect(t, !consume_deferred_recovery("zed", "1.0", "deferred:zed:test-attempt-zed"), "history failure leaves settlement incomplete")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "zed", posix.pid_t(own_pid)), "zed")
	testing.expect(t, loaded_ok && loaded.target_committed, "retained obligation carries the commitment")
	testing.expect(t, loaded_ok && loaded.history_install_pending, "Install still pending after history failure")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	_ = os.remove(history.HISTORY_FILE)
	_ = os.rename(history_aside, history.HISTORY_FILE)
	testing.expect(t, consume_deferred_recovery("zed"), "retry consume completes from persisted commitment")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "zed", posix.pid_t(own_pid))), "obligation retired on retry")

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	// foo: the ack's removal facts record the Uninstall ahead
	// of the Install. zed: no removal facts were carried, so
	// only its Install records.
	foo := entries["foo"]
	testing.expect_value(t, len(foo), 2)
	if len(foo) == 2 {
		testing.expect(t, foo[0].action == "uninstall" && foo[0].version == "0.9", "removal Uninstall recorded before Install")
		testing.expect(t, foo[1].action == "install" && foo[1].version == "1.0", "Install recorded exactly once")
	}
	zed := entries["zed"]
	testing.expect_value(t, len(zed), 1)
	if len(zed) == 1 {
		testing.expect(t, zed[0].action == "install" && zed[0].version == "1.0", "Install recorded exactly once")
	}
	unrecorded_names := []string{"bar", "baz", "qux"}
	for name in unrecorded_names {
		testing.expect_value(t, len(entries[name]), 0)
	}
}

@(test)
test_ack_deferred_history_payload_binds_attempt_identity :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Retirement is bound to the attempt's report identity, not
	// formula+PID alone: a newer attempt that reused the PID
	// keeps its main payload and supplements when the older
	// batch acknowledges, while the matching attempt's records
	// are retired. Identity-less records are retained for their
	// own consumer rather than deleted on a guess.
	tmp, tmp_err := os.create_temp_file("", "ubrew-ack-identity-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	seed :: proc(base, name, report: string, pid: i64) {
		payload := Deferred_Recovery_Payload{
			pid = pid,
			name = name,
			version = "1.0",
			snapshot_name = name,
			snapshot_failed_version = "1.0",
			result_file = report,
			history_install_pending = true,
			history_uninstall_pending = true,
		}
		_ = persist_deferred_recovery(base, payload)
		_ = persist_deferred_supplement(base, payload)
	}
	supplement_count :: proc(base, name: string) -> int {
		paths, _, ok := deferred_supplement_paths(base, name)
		return len(paths) if ok else -1
	}

	// Matching identity (same report basename, different
	// directory spelling): main payload and supplement retire.
	seed(base, "foo", fmt.tprintf("%s/ubrew_inst_result_old", base), 4242)
	testing.expect_value(t, supplement_count(base, "foo"), 1)
	ack_deferred_history_payload("foo", 4242, "/tmp/ubrew_inst_result_old")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "matching payload acked away")
	testing.expect_value(t, supplement_count(base, "foo"), 0)

	// Recycled PID: the records on disk belong to a newer
	// attempt with a different report; the older batch's ack
	// must leave both in place.
	seed(base, "bar", fmt.tprintf("%s/ubrew_inst_result_new", base), 4243)
	ack_deferred_history_payload("bar", 4243, "/tmp/ubrew_inst_result_old")
	testing.expect(t, os.exists(deferred_recovery_path(base, "bar", 4243)), "newer attempt payload retained")
	testing.expect_value(t, supplement_count(base, "bar"), 1)
	// The newer attempt's own ack still retires them.
	ack_deferred_history_payload("bar", 4243, "/tmp/ubrew_inst_result_new")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "own payload acked away")
	testing.expect_value(t, supplement_count(base, "bar"), 0)

	// Identity-less payload (no recorded report) and an ack
	// without a report both prove nothing: retain.
	seed(base, "baz", "", 4244)
	ack_deferred_history_payload("baz", 4244, "/tmp/ubrew_inst_result_old")
	testing.expect(t, os.exists(deferred_recovery_path(base, "baz", 4244)), "identity-less payload retained")
	testing.expect_value(t, supplement_count(base, "baz"), 1)
	seed(base, "qux", fmt.tprintf("%s/ubrew_inst_result_old", base), 4245)
	ack_deferred_history_payload("qux", 4245, "")
	testing.expect(t, os.exists(deferred_recovery_path(base, "qux", 4245)), "ack without identity retains payload")
	testing.expect_value(t, supplement_count(base, "qux"), 1)

	// Surviving attempt markers (a parked backup whose removal
	// failed after the new keg committed) keep the payload even
	// when the ack identity matches: deleting it would strand
	// the hidden backup with no consume retry. Once the marker
	// is gone, the same ack retires the records.
	seed(base, "parked", fmt.tprintf("%s/ubrew_inst_result_old", base), 4246)
	_ = os.make_directory_all(fmt.tprintf("%s/Cellar/parked/.ubrew_bak_0.9", base), os.perm(0o755))
	marker := fmt.tprintf("%s/Cellar/parked/.ubrew_bak_0.9.active", base)
	_ = os.write_entire_file_from_string(marker, "4246\n")
	ack_deferred_history_payload("parked", 4246, "/tmp/ubrew_inst_result_old")
	testing.expect(t, os.exists(deferred_recovery_path(base, "parked", 4246)), "parked-backup payload retained by ack")
	testing.expect_value(t, supplement_count(base, "parked"), 1)
	_ = os.remove(marker)
	ack_deferred_history_payload("parked", 4246, "/tmp/ubrew_inst_result_old")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "parked", 4246)), "payload acked once markers are gone")
	testing.expect_value(t, supplement_count(base, "parked"), 0)

	// Extraction-stage cleanup incomplete (rack unenumerable:
	// a regular file where Cellar/<name> belongs): the payload
	// is the stage's only retry record and ack retains it even
	// though history settled and no marker survives. Once the
	// stage cleanup can complete, the same ack retires it.
	seed(base, "staged", fmt.tprintf("%s/ubrew_inst_result_old", base), 4247)
	_ = os.make_directory_all(fmt.tprintf("%s/Cellar", base), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/Cellar/staged", base), "not a rack")
	ack_deferred_history_payload("staged", 4247, "/tmp/ubrew_inst_result_old")
	testing.expect(t, os.exists(deferred_recovery_path(base, "staged", 4247)), "payload retained while stage cleanup incomplete")
	testing.expect_value(t, supplement_count(base, "staged"), 1)
	_ = os.remove(fmt.tprintf("%s/Cellar/staged", base))
	ack_deferred_history_payload("staged", 4247, "/tmp/ubrew_inst_result_old")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "staged", 4247)), "payload acked once stage cleanup completes")
	testing.expect_value(t, supplement_count(base, "staged"), 0)

	// Identity helpers: basename comparison, empty never
	// matches and is never a proven mismatch.
	testing.expect(t, deferred_attempt_report_matches("/a/report-1", "/b/report-1"), "same basename matches")
	testing.expect(t, !deferred_attempt_report_matches("/a/report-1", "/b/report-2"), "different basename does not match")
	testing.expect(t, !deferred_attempt_report_matches("", "/b/report-1"), "empty payload report never matches")
	testing.expect(t, deferred_attempt_report_mismatch("/a/report-1", "/b/report-2"), "different basename mismatches")
	testing.expect(t, !deferred_attempt_report_mismatch("", "/b/report-1"), "empty payload report is unknown, not mismatch")
	testing.expect(t, !deferred_attempt_report_mismatch("/a/report-1", ""), "empty expected report is unknown, not mismatch")
}

@(test)
test_consume_history_barrier_standalone_removal_obligation :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Strict ordering across records: an install obligation
	// whose report is unreadable cannot settle, so a removal
	// Uninstall queued behind it — same PID, as a standalone
	// supplement record — must not settle around it in the same
	// pass, merge into the install payload, or be retired with
	// it. Once the report reads, the Install records first and
	// the removal Uninstall second.
	tmp, tmp_err := os.create_temp_file("", "ubrew-history-barrier-*")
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
	blocker := fmt.tprintf("%s/blocker", base)
	_ = os.write_entire_file_from_string(blocker, "file, not a directory")
	report_path := fmt.tprintf("%s/report", blocker)
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		attempt_mutated = false,
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		target_committed = true,
		result_file = report_path,
		report_parent_pending = true,
		history_install_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist install obligation")
	// Removal obligation in the shape queue_removal_history_obligation
	// writes: same PID as the install payload, no snapshot/report.
	removal := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		history_uninstall_pending = true,
		removed_version = "1.0",
		removed_ubrew_owned = true,
	}
	testing.expect(t, deferred_supplement_standalone_obligation(removal), "legacy removal shape recognized")
	testing.expect(t, persist_deferred_supplement(base, removal), "persist removal obligation")

	testing.expect(t, !consume_deferred_recovery("foo"), "unreadable report blocks consume")
	testing.expect(t, !os.exists(history.HISTORY_FILE), "removal Uninstall does not leapfrog pending Install")
	testing.expect(t, os.exists(deferred_recovery_path(base, "foo", 4242)), "install obligation retained")
	paths, _, scan_ok := deferred_supplement_paths(base, "foo")
	testing.expect(t, scan_ok && len(paths) == 1, "removal obligation retained unmerged")

	_ = os.remove(blocker)
	_ = os.make_directory_all(blocker, os.perm(0o755))
	_ = os.write_entire_file_from_string(report_path,
		"removed_existing=0\nprior_version=\ncommitted_version=1.0\n")
	testing.expect(t, consume_deferred_recovery("foo"), "consume settles both obligations in order")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "install obligation retired")
	paths, _, scan_ok = deferred_supplement_paths(base, "foo")
	testing.expect(t, scan_ok && len(paths) == 0, "removal obligation retired after Install")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 2)
	if len(foo_entries) == 2 {
		testing.expect(t, foo_entries[0].action == "install" && foo_entries[0].version == "1.0", "Install recorded first")
		testing.expect(t, foo_entries[1].action == "uninstall" && foo_entries[1].version == "1.0", "removal Uninstall recorded second")
	}
	// A second pass records nothing more.
	testing.expect(t, consume_deferred_recovery("foo"), "second consume is a no-op")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 2)
}

@(test)
test_consume_deferred_recovery_preserves_parent_pending_report :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A competing consumer applies the child's payload before the
	// supervising parent reads the report: recovery preserves the
	// committed keg AND the report (the parent's only completion
	// evidence for history), instead of deleting it and leaving
	// the parent to treat its absence as conclusive. Once the
	// parent acknowledges via a supplement with pending history,
	// ownership transfers and the consumer deletes the report
	// after settling.
	tmp, tmp_err := os.create_temp_file("", "ubrew-parent-pending-report-*")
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
	names_to_seed := []string{"foo", "bar"}
	for name in names_to_seed {
		keg := fmt.tprintf("%s/Cellar/%s/1.0", base, name)
		_ = os.make_directory_all(keg, os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/Cellar/%s/.ubrew_target_1.0.active", base, name), "4242\n")
	}
	report_path := fmt.tprintf("%s/report", base)
	_ = os.write_entire_file_from_string(report_path,
		"removed_existing=1\nremoved_ubrew_owned=1\nremoved_version=0.9\nprior_version=0.9\ncommitted_version=1.0\n")
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_inspection_failed = true,
		result_file = report_path,
		report_parent_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist child payload")
	testing.expect(t, consume_deferred_recovery("foo"), "competitor consume completes")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/1.0", base)), "committed keg preserved")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed")
	testing.expect(t, os.exists(report_path), "parent-pending report preserved for the parent")

	// Parent acknowledgement: a supplement carrying pending
	// history transfers report ownership to recovery.
	bar_payload := payload
	bar_payload.name = "bar"
	bar_payload.snapshot_name = "bar"
	testing.expect(t, persist_deferred_recovery(base, bar_payload), "persist bar child payload")
	supplement := bar_payload
	supplement.report_parent_pending = false
	supplement.history_install_pending = true
	supplement.history_uninstall_pending = true
	testing.expect(t, persist_deferred_supplement(base, supplement), "persist parent supplement")
	testing.expect(t, consume_deferred_recovery("bar"), "consume with parent supplement completes")
	testing.expect(t, !os.exists(report_path), "acknowledged report removed after history settles")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	testing.expect_value(t, len(entries["bar"]), 2)
}

@(test)
test_submit_pending_deferred_history_upgrade_and_removed_target :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("pending-deferred")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	// Prior retained, another old keg removed: Uninstall for the
	// removed keg plus Upgrade from the prior version.
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.5",
		prior_version = "1.0",
		committed_version = "2.0",
	}
	submit_pending_deferred_history("bar", "2.0", "1.0", true, true, report, true, Marker_Recovery{}, "deferred:bar:1:report", false)
	// A removed target records no Install, only the proven Uninstall.
	submit_pending_deferred_history("baz", "2.0", "1.0", true, true, report, true, Marker_Recovery{removed_target = true}, "deferred:baz:1:report", false)
	// Nothing pending (parent already recorded): nothing submitted.
	submit_pending_deferred_history("qux", "2.0", "1.0", false, false, report, true, Marker_Recovery{}, "deferred:qux:1:report", false)
	// Early report names a foreign older keg removed first; the
	// payload carries the prior version removed afterwards.
	// The prior-version pair wins: Uninstall for the prior
	// version, then Install (not Upgrade from the deleted keg).
	early_report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = false,
		removed_version = "0.5",
		prior_version = "1.0",
		committed_version = "2.0",
	}
	submit_pending_deferred_history("merged", "2.0", "1.0", true, true, early_report, true, Marker_Recovery{}, "deferred:merged:1:report", false, "1.0", true)
	// Same merge with a stale caller snapshot (old_version is
	// the foreign keg a concurrent install already replaced):
	// the report's lock-time prior_version decides which
	// removal pair wins, not the stale snapshot.
	submit_pending_deferred_history("stale", "2.0", "0.5", true, true, early_report, true, Marker_Recovery{}, "deferred:stale:1:report", false, "1.0", true)
	// Durable owned removal of an older keg, foreign prior
	// removal in the report: the owned Uninstall still records
	// and the replacement is an Install, not an Upgrade from
	// the deleted prior keg.
	foreign_prior_report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = false,
		removed_version = "1.0",
		prior_version = "1.0",
		committed_version = "2.0",
	}
	submit_pending_deferred_history("ownedforeign", "2.0", "1.0", true, true, foreign_prior_report, true, Marker_Recovery{}, "deferred:ownedforeign:1:report", false, "0.5", true)
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	owned_foreign := entries["ownedforeign"]
	testing.expect_value(t, len(owned_foreign), 2)
	if len(owned_foreign) == 2 {
		testing.expect(t, owned_foreign[0].action == "uninstall" && owned_foreign[0].version == "0.5", "owned obligation Uninstall recorded")
		testing.expect(t, owned_foreign[1].action == "install" && owned_foreign[1].version == "2.0", "foreign prior removal records Install")
	}
	bar := entries["bar"]
	testing.expect_value(t, len(bar), 2)
	if len(bar) == 2 {
		testing.expect(t, bar[0].action == "uninstall" && bar[0].version == "0.5", "removed keg Uninstall recorded")
		testing.expect(t, bar[1].action == "upgrade" && bar[1].version == "2.0" && bar[1].from_version == "1.0", "Upgrade recorded from prior version")
	}
	baz := entries["baz"]
	testing.expect_value(t, len(baz), 1)
	if len(baz) == 1 {
		testing.expect(t, baz[0].action == "uninstall", "removed target records only Uninstall")
	}
	testing.expect_value(t, len(entries["qux"]), 0)
	merged := entries["merged"]
	testing.expect_value(t, len(merged), 2)
	if len(merged) == 2 {
		testing.expect(t, merged[0].action == "uninstall" && merged[0].version == "1.0", "payload prior-version Uninstall wins over early report")
		testing.expect(t, merged[1].action == "install" && merged[1].version == "2.0", "replacement records Install, not Upgrade from deleted prior")
	}
	stale := entries["stale"]
	testing.expect_value(t, len(stale), 2)
	if len(stale) == 2 {
		testing.expect(t, stale[0].action == "uninstall" && stale[0].version == "1.0", "report prior-version Uninstall wins over stale snapshot")
		testing.expect(t, stale[1].action == "install" && stale[1].version == "2.0", "stale snapshot does not turn replacement into Upgrade")
	}
}

@(test)
test_submit_pending_deferred_history_retained_commitment :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("pending-retained-commitment")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	// Early removal report from a successful child whose later
	// report writes failed: no committed_version, but the parent
	// retained proven commitment (target_committed) with the
	// pending history. The forced replacement must record the
	// Install (prior removed), not only the Uninstall.
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.9",
		prior_version = "0.9",
	}
	install_settled, uninstall_settled := submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:foo:7:report", true)
	testing.expect(t, install_settled && uninstall_settled, "both flags settle")
	// Without retained commitment, the same report proves no
	// Install: only the Uninstall is recorded.
	submit_pending_deferred_history("bar", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:bar:7:report", false)
	// Retained commitment with a retained prior version records an
	// Upgrade from the report's removal facts.
	upgrade_report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.5",
		prior_version = "0.9",
	}
	submit_pending_deferred_history("baz", "1.0", "0.9", true, true, upgrade_report, true, Marker_Recovery{}, "deferred:baz:7:report", true)
	// Retained commitment never resurrects a removed target.
	submit_pending_deferred_history("qux", "1.0", "0.9", true, true, report, true, Marker_Recovery{removed_target = true}, "deferred:qux:7:report", true)
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo := entries["foo"]
	testing.expect_value(t, len(foo), 2)
	if len(foo) == 2 {
		testing.expect(t, foo[0].action == "uninstall" && foo[0].version == "0.9", "forced replacement Uninstall recorded")
		testing.expect(t, foo[1].action == "install" && foo[1].version == "1.0", "retained commitment records Install without committed_version")
	}
	bar := entries["bar"]
	testing.expect_value(t, len(bar), 1)
	if len(bar) == 1 {
		testing.expect(t, bar[0].action == "uninstall", "no commitment evidence records only Uninstall")
	}
	baz := entries["baz"]
	testing.expect_value(t, len(baz), 2)
	if len(baz) == 2 {
		testing.expect(t, baz[1].action == "upgrade" && baz[1].version == "1.0" && baz[1].from_version == "0.9", "retained commitment + retained prior records Upgrade")
	}
	qux := entries["qux"]
	testing.expect_value(t, len(qux), 1)
	if len(qux) == 1 {
		testing.expect(t, qux[0].action == "uninstall", "removed target records only Uninstall despite retained commitment")
	}
	// Absent report: retained commitment alone proves a plain
	// Install; without it, nothing is recorded and both settle.
	install_settled, uninstall_settled = submit_pending_deferred_history("zed", "1.0", "", true, true, Install_Kernel_Report{}, false, Marker_Recovery{}, "deferred:zed:7:report", true)
	testing.expect(t, install_settled && uninstall_settled, "absent report flags settle")
	submit_pending_deferred_history("yeti", "1.0", "", true, true, Install_Kernel_Report{}, false, Marker_Recovery{}, "deferred:yeti:7:report", false)
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["zed"]), 1)
	if len(entries2["zed"]) == 1 {
		testing.expect(t, entries2["zed"][0].action == "install" && entries2["zed"][0].version == "1.0", "absent report + retained commitment records Install")
	}
	testing.expect_value(t, len(entries2["yeti"]), 0)
}

@(test)
test_submit_pending_deferred_history_idempotent_across_ack_failure :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("pending-idempotent")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.9",
		prior_version = "0.9",
		committed_version = "1.0",
	}
	// First submission saves both events; the acknowledgement
	// (clearing the pending flags) is then lost, so a retry with
	// the same attempt identity must settle without duplicating.
	submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:foo:4242:report", false)
	install_settled, uninstall_settled := submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:foo:4242:report", false)
	testing.expect(t, install_settled && uninstall_settled, "retry settles both flags")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	testing.expect_value(t, len(entries["foo"]), 2)
	if len(entries["foo"]) == 2 {
		testing.expect_value(t, entries["foo"][0].event_id, "deferred:foo:4242:report:uninstall:0.9")
		testing.expect_value(t, entries["foo"][1].event_id, "deferred:foo:4242:report:install")
	}
	// A genuinely new attempt (different identity) records again.
	submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:foo:5555:report2", false)
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 4)

	// Early foreign prior report + durable owned payload: the
	// owned removal keeps its Uninstall, the foreign prior
	// removal makes the replacement an Install, and a retry
	// after the report disappears (payload facts only) reuses
	// the same version-scoped event IDs instead of duplicating.
	foreign_report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = false,
		removed_version = "2",
		prior_version = "2",
		committed_version = "3",
	}
	submit_pending_deferred_history("mergefoo", "3", "2", true, true, foreign_report, true, Marker_Recovery{}, "deferred:mergefoo:7:report", true, "1", true, true)
	submit_pending_deferred_history("mergefoo", "3", "2", true, true, Install_Kernel_Report{}, false, Marker_Recovery{}, "deferred:mergefoo:7:report", true, "1", true, true)
	names3, entries3 := history.load(context.allocator)
	defer history.destroy(&names3, &entries3)
	mergefoo := entries3["mergefoo"]
	testing.expect_value(t, len(mergefoo), 2)
	if len(mergefoo) == 2 {
		testing.expect(t, mergefoo[0].action == "uninstall" && mergefoo[0].version == "1", "owned removal Uninstall preserved over foreign prior report")
		testing.expect(t, mergefoo[1].action == "install" && mergefoo[1].version == "3", "removed foreign prior records Install, not Upgrade")
	}
	// Merge rules and reap-entry serialization carry the fact.
	merged_version, merged_owned, merged_prior := merge_removed_facts("2", false, false, "1", true, false, "2")
	testing.expect(t, merged_version == "1" && merged_owned && merged_prior, "owned pair wins, prior removal preserved")
	entry_payload := deferred_entry_payload(Deferred_Install_Reap{removed_version = "1", removed_ubrew_owned = true, removed_prior = true})
	testing.expect(t, entry_payload.removed_prior, "removed_prior survives entry serialization")
}

@(test)
test_in_process_attempt_history_identity_unique :: proc(t: ^testing.T) {
	// Guard first, in the established order: minting identities
	// advances the shared deferred-recovery counter, and the
	// history submissions below rebind HISTORY_FILE.
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Standalone / legacy-pool attempts have no result report, so
	// name+PID identity collided across attempts: the second
	// `reinstall foo foo` Install was suppressed as a duplicate
	// of the first, leaving Uninstall as the latest event. Each
	// attempt mints a distinct identity, persisted on its
	// payload so a retry of that attempt reuses it unchanged.
	first := new_history_event_id("foo")
	second := new_history_event_id("foo")
	testing.expect(t, first != second, "each in-process attempt gets a unique history identity")
	payload := Deferred_Recovery_Payload{name = "foo", pid = 4242, history_event_id = first}
	testing.expect_value(t, payload_history_event_id(payload), first)
	legacy := Deferred_Recovery_Payload{name = "foo", pid = 4242, result_file = "/tmp/report-abc"}
	testing.expect_value(t, payload_history_event_id(legacy), "deferred:foo:4242:report-abc")

	root, old_hist := setup_temp_history("pending-attempt-identity")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "1.0",
		prior_version = "1.0",
		committed_version = "1.0",
	}
	submit_pending_deferred_history("foo", "1.0", "1.0", true, true, report, true, Marker_Recovery{}, first, true)
	submit_pending_deferred_history("foo", "1.0", "1.0", true, true, report, true, Marker_Recovery{}, second, true)
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo := entries["foo"]
	testing.expect_value(t, len(foo), 4)
	if len(foo) == 4 {
		testing.expect(t, foo[3].action == "install", "second attempt Install is not suppressed")
	}
}

@(test)
test_merge_history_flags_settlement_wins :: proc(t: ^testing.T) {
	// Another consumer settled Uninstall; a stale pending copy
	// must not resurrect it.
	pending, settled := merge_history_flags(true, false, false, true)
	testing.expect(t, !pending && settled, "settled wins over stale pending")
	pending, settled = merge_history_flags(false, true, true, false)
	testing.expect(t, !pending && settled, "local settlement wins over remote pending")
	pending, settled = merge_history_flags(true, false, false, false)
	testing.expect(t, pending && !settled, "unsettled pending preserved")
	pending, settled = merge_history_flags(false, false, true, false)
	testing.expect(t, pending && !settled, "remote pending adopted")
}

@(test)
test_deferred_history_classification_unreadable_committed_report :: proc(t: ^testing.T) {
	// Committed replacement but unreadable report: both events
	// stay pending for the deferred pass; the batch must not
	// guess Upgrade vs Install.
	install_pending, uninstall_pending := deferred_history_pending(true, true, false)
	testing.expect(t, install_pending && uninstall_pending, "committed + unreadable defers both")
	install_pending, uninstall_pending = deferred_history_pending(true, false, false)
	testing.expect(t, !install_pending && !uninstall_pending, "committed + readable records at batch end")
	install_pending, uninstall_pending = deferred_history_pending(false, false, true)
	testing.expect(t, install_pending && !uninstall_pending, "commit reported but unvalidated defers install only")
	install_pending, uninstall_pending = deferred_history_pending(false, true, false)
	testing.expect(t, install_pending && uninstall_pending, "unreadable report defers both")
	testing.expect(t, queue_history_install_pending(true, true, true, false), "unreadable committed queues pending install")
	testing.expect(t, !queue_history_install_pending(true, false, true, false), "readable committed does not queue duplicate install")
	testing.expect(t, queue_history_install_pending(true, false, false, false), "uncommitted queues pending install")
	testing.expect(t, !queue_history_install_pending(true, true, true, true), "removed target queues no install")
	testing.expect(t, !queue_history_install_pending(false, true, false, false), "nothing pending queues nothing")
	// Lock-blocked parent, readable report with no committed
	// version: the uninspected child payload may carry
	// target_committed=true, so Install defers to the consumer's
	// settlement gate. A validated committed replacement records
	// at batch end instead — no duplicate pending Install.
	install_pending, uninstall_pending = deferred_history_pending(false, false, false, payload_uninspected = true)
	testing.expect(t, install_pending && !uninstall_pending, "lock-blocked uninspected payload defers install only")
	install_pending, uninstall_pending = deferred_history_pending(true, false, false, payload_uninspected = true)
	testing.expect(t, !install_pending && !uninstall_pending, "validated commitment records at batch end, no pending duplicate")
	// Empty/absent report (zero-length classifies absent, not
	// read-failed) with pending history on the child's durable
	// payload: the payload consumer settles both events from
	// its removal/commitment facts instead of the batch
	// guessing Upgrade and acking the payload away. A readable
	// report, or no pending flags, keeps the batch-end path.
	testing.expect(t, payload_history_deferred(false, true, true), "absent report + pending payload defers")
	testing.expect(t, payload_history_deferred(false, false, true), "absent report + pending uninstall defers")
	testing.expect(t, payload_history_deferred(false, true, false), "absent report + pending install defers")
	testing.expect(t, !payload_history_deferred(true, true, true), "readable report records at batch end")
	testing.expect(t, !payload_history_deferred(false, false, false), "no pending payload history, nothing to defer")
}

@(test)
test_deferred_supplement_preserves_lock_busy_history :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// The child's payload already exists without the parent's
	// pending-history flags or report path. A lock-blocked parent
	// publish must not overwrite it, and the parent's evidence
	// must survive in a supplement the consumer merges.
	tmp, tmp_err := os.create_temp_file("", "ubrew-supplement-*")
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
	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/1.0", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_1.0.active", foo_cellar), "4242\n")
	report_path := fmt.tprintf("%s/report", base)
	_ = os.write_entire_file_from_string(report_path,
		"removed_existing=1\nremoved_ubrew_owned=1\nremoved_version=0.9\nprior_version=0.9\ncommitted_version=1.0\n")
	child_payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_inspection_failed = true,
	}
	testing.expect(t, persist_deferred_recovery(base, child_payload), "persist child payload")
	parent_payload := child_payload
	parent_payload.result_file = report_path
	parent_payload.history_install_pending = true
	parent_payload.history_uninstall_pending = true
	persisted, existed := persist_deferred_recovery_no_replace_existed(base, parent_payload)
	testing.expect(t, persisted && existed, "lock-busy publish finds child payload")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && !loaded.history_install_pending && len(loaded.result_file) == 0,
		"child payload untouched by lock-busy publish")
	destroy_deferred_recovery_payload(&loaded)
	testing.expect(t, persist_deferred_supplement(base, parent_payload), "persist supplement")
	testing.expect(t, has_pending_deferred_recovery("foo"), "supplement counts as pending recovery")
	testing.expect(t, consume_deferred_recovery("foo"), "consume merges supplement and completes")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	testing.expect_value(t, len(entries["foo"]), 2)
	supplement_paths, _, supplement_scan_ok := deferred_supplement_paths(base, "foo")
	testing.expect(t, supplement_scan_ok && len(supplement_paths) == 0, "supplement retired after merge")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "main payload consumed")
	// Orphan supplement (main payload already gone) still settles
	// its owed history exactly once.
	orphan_report := fmt.tprintf("%s/report2", base)
	_ = os.write_entire_file_from_string(orphan_report,
		"removed_existing=1\nremoved_ubrew_owned=1\nremoved_version=0.9\nprior_version=0.9\ncommitted_version=1.0\n")
	orphan := parent_payload
	orphan.pid = 5555
	orphan.result_file = orphan_report
	testing.expect(t, persist_deferred_supplement(base, orphan), "persist orphan supplement")
	testing.expect(t, consume_deferred_recovery("foo"), "orphan supplement settles")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 4)
	testing.expect(t, consume_deferred_recovery("foo"), "second consume is a no-op")
	names3, entries3 := history.load(context.allocator)
	defer history.destroy(&names3, &entries3)
	testing.expect_value(t, len(entries3["foo"]), 4)
}

@(test)
test_queue_unreadable_payload_publishes_supplement :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Existing payload unreadable (a directory at its path: read
	// fails with neither Not_Exist nor a parse error): queueing
	// retains it untouched but must publish the parent's pending
	// history + retained report path as a supplement, or command
	// exit loses them and the later consumer reads only the
	// child's original flags.
	tmp, tmp_err := os.create_temp_file("", "ubrew-unreadable-payload-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	// Reset the global queue (see drain superseded test).
	sync.mutex_lock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		destroy_deferred_entry(&entry)
	}
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	defer {
		sync.mutex_lock(&deferred_install_reap_mu)
		for &entry in deferred_install_reaps {
			destroy_deferred_entry(&entry)
		}
		deferred_install_reaps = nil
		sync.mutex_unlock(&deferred_install_reap_mu)
	}

	payload_path := deferred_recovery_path(base, "foo", 4242)
	_ = os.make_directory_all(payload_path, os.perm(0o755))
	report_path := fmt.tprintf("%s/report", base)
	_ = os.write_entire_file_from_string(report_path, "committed_version=1.0\n")
	queue_deferred_recovery(
		4242, "foo", "1.0", "0.9", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "1.0"},
		result_file = report_path,
		history_install_pending = true,
		history_uninstall_pending = true,
	)
	testing.expect(t, os.is_dir(payload_path), "unreadable payload retained untouched")
	supplements, supplement_read_failed := load_deferred_supplements(base, "foo", 4242)
	defer destroy_deferred_supplements(&supplements)
	testing.expect(t, !supplement_read_failed, "supplement readable")
	testing.expect_value(t, len(supplements), 1)
	if len(supplements) == 1 {
		payload := supplements[0].payload
		testing.expect(t, payload.history_install_pending && payload.history_uninstall_pending,
			"supplement carries parent pending history")
		testing.expect_value(t, payload.result_file, report_path)
	}
}

@(test)
test_queue_deferred_recovery_preserves_child_old_version :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// The child's payload carries its lock-time prior version.
	// Queueing with the parent's pre-batch snapshot must not
	// overwrite it: recovery's commitment check keys the parked
	// backup off old_version, and the parent's backup may still
	// be present after the child's was deleted.
	tmp, tmp_err := os.create_temp_file("", "ubrew-child-old-version-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		destroy_deferred_entry(&entry)
	}
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	defer {
		sync.mutex_lock(&deferred_install_reap_mu)
		for &entry in deferred_install_reaps {
			destroy_deferred_entry(&entry)
		}
		deferred_install_reaps = nil
		sync.mutex_unlock(&deferred_install_reap_mu)
	}

	child := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.5",
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
	}
	testing.expect(t, persist_deferred_recovery(base, child), "persist child payload")
	queue_deferred_recovery(
		4242, "foo", "2.0", "0.9", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "2.0"},
	)
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "queued payload loads")
	if loaded_ok {
		testing.expect_value(t, loaded.old_version, "1.5")
		destroy_deferred_recovery_payload(&loaded)
	}

	// A fresh child install records old_version="" under its
	// lock; the parent's stale snapshot must not refill it, in
	// the queued payload or through a supplement merge.
	child.old_version = ""
	testing.expect(t, persist_deferred_recovery(base, child), "persist fresh child payload")
	queue_deferred_recovery(
		4242, "foo", "2.0", "0.9", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "2.0"},
	)
	loaded, loaded_ok, _ = load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "queued fresh payload loads")
	if loaded_ok {
		testing.expect_value(t, loaded.old_version, "")
		destroy_deferred_recovery_payload(&loaded)
	}
	dst := Deferred_Recovery_Payload{old_version = ""}
	merge_deferred_supplement(&dst, Deferred_Recovery_Payload{old_version = "0.9"})
	testing.expect_value(t, dst.old_version, "")
}

@(test)
test_merge_deferred_supplement_honors_settled_removal :: proc(t: ^testing.T) {
	// A removal decision persisted in the main payload clears
	// target_committed and settles the Install as not owed; a
	// stale supplement written before the decision must not
	// restore either on merge, or the retry preserves (and
	// records an Install for) the keg recovery removed.
	dst := Deferred_Recovery_Payload{
		target_retained = true,
		history_install_settled = true,
		history_uninstall_pending = true,
	}
	merge_deferred_supplement(&dst, Deferred_Recovery_Payload{
		target_committed = true,
		history_install_pending = true,
	})
	testing.expect(t, !dst.target_committed, "settled removal keeps commitment cleared")
	testing.expect(t, !dst.history_install_pending, "settled removal keeps Install settled")
	testing.expect(t, dst.history_uninstall_pending, "Uninstall obligation survives")

	// Retained-but-uncommitted alone (cleanup still pending, the
	// Install never pending in the main payload) is the same
	// decision and blocks the stale commitment too.
	dst = Deferred_Recovery_Payload{target_retained = true}
	merge_deferred_supplement(&dst, Deferred_Recovery_Payload{target_committed = true})
	testing.expect(t, !dst.target_committed, "retained target does not regain commitment")

	// Without a settled removal, supplement commitment evidence
	// still merges, including a supplement carrying both retained
	// and committed evidence.
	dst = Deferred_Recovery_Payload{history_install_pending = true}
	merge_deferred_supplement(&dst, Deferred_Recovery_Payload{
		target_retained = true,
		target_committed = true,
	})
	testing.expect(t, dst.target_committed, "unsettled payload adopts commitment")
	testing.expect(t, dst.target_retained, "retained evidence merges")
}

@(test)
test_submit_pending_deferred_history_recovery_committed_target :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("pending-recovery-committed")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	// Commitment proven by this recovery pass (rec.committed_target)
	// with no committed_version in the report and no retained
	// target_committed: the Install is still owed.
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.9",
		prior_version = "0.9",
	}
	submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true,
		Marker_Recovery{committed_target = true}, "deferred:foo:9:report", false)
	// A removed target is never committed, whatever recovery proved
	// before removing it.
	submit_pending_deferred_history("bar", "1.0", "0.9", true, true, report, true,
		Marker_Recovery{committed_target = true, removed_target = true}, "deferred:bar:9:report", false)
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo := entries["foo"]
	testing.expect_value(t, len(foo), 2)
	if len(foo) == 2 {
		testing.expect(t, foo[1].action == "install" && foo[1].version == "1.0",
			"recovery-proven commitment records Install")
	}
	bar := entries["bar"]
	testing.expect_value(t, len(bar), 1)
	if len(bar) == 1 {
		testing.expect(t, bar[0].action == "uninstall", "removed target records only Uninstall")
	}
}

@(test)
test_deferred_recovery_supersession_qualified_name :: proc(t: ^testing.T) {
	// Qualified recovery (alice/tools/foo) gets the same
	// stale-payload supersession protection as bare names: a
	// lock-blocked parent republishing after a competitor
	// committed must not replay consumed recovery over the
	// healthy keg. An owned marker still blocks both gates, and
	// traversal names/versions fail closed (recovery retained).
	sync.guard(&installer_globals_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-qualified-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	name := "alice/tools/foo"
	rack := fmt.tprintf("%s/Cellar/%s", base, name)
	keg := fmt.tprintf("%s/4.0", rack)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt/alice/tools", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked/alice/tools", base), os.perm(0o755))
	testing.expect(t, os.symlink(keg, fmt.tprintf("%s/prefix/opt/%s", base, name)) == nil, "seed qualified opt link")
	testing.expect(t, os.symlink(keg, fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name)) == nil, "seed qualified linked record")
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = name,
		version = "3.0",
		old_version = "2.0",
		snapshot_name = name,
		snapshot_old_linked_version = "2.0",
	}
	testing.expect(t, deferred_recovery_third_selection(payload), "healthy third selection supersedes qualified payload")
	testing.expect(t, deferred_recovery_superseded(name, "4.0", 4242), "committed target supersedes qualified payload")
	// An owned parked marker blocks both gates: recovery is
	// retained until the parked keg is restored.
	marker := fmt.tprintf("%s/.ubrew_bak_1.0.active", rack)
	_ = os.write_entire_file_from_string(marker, "4242\n")
	testing.expect(t, !deferred_recovery_third_selection(payload), "owned marker blocks qualified third-selection discard")
	testing.expect(t, !deferred_recovery_superseded(name, "4.0", 4242), "owned marker blocks qualified superseded discard")
	_ = os.remove(marker)
	// Traversal or malformed names/versions fail closed.
	bad_names := []string{"../foo", "alice//foo", "alice/../foo", "/alice/foo", "alice/tools/", ""}
	for bad in bad_names {
		testing.expectf(t, !deferred_recovery_superseded(bad, "4.0", 4242), "unsafe name %q not superseded", bad)
		bad_payload := payload
		bad_payload.name = bad
		testing.expectf(t, !deferred_recovery_third_selection(bad_payload), "unsafe name %q no third selection", bad)
	}
	testing.expect(t, !deferred_recovery_superseded(name, "..", 4242), "dotdot version not superseded")
	testing.expect(t, !deferred_recovery_superseded(name, "4.0/x", 4242), "slash version not superseded")
}

@(test)
test_deferred_recovery_parked_backup_and_committed_target :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-recovery-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	// Forced attempt targeting 3.0 parked 2.0 (old_version, since
	// restored) and 1.0 (restore failed, marker survives); a
	// competitor has since committed a healthy 4.0 selection.
	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", foo_cellar), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/4.0", foo_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/4.0/INSTALL_RECEIPT.json", foo_cellar), "{}")
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar), os.perm(0o755))
	bak_marker := fmt.tprintf("%s/.ubrew_bak_1.0.active", foo_cellar)
	_ = os.write_entire_file_from_string(bak_marker, "4242\n")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(fmt.tprintf("%s/4.0", foo_cellar), fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/4.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "3.0",
		old_version = "2.0",
		force = true,
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "3.0",
		snapshot_old_linked_version = "2.0",
		snapshot_old_prefix_opt = "../Cellar/foo/2.0",
		snapshot_old_hb_opt = "../Cellar/foo/2.0",
		snapshot_old_version = "2.0",
	}
	// The owned 1.0 parked marker blocks the third-selection
	// discard; a foreign marker would let the healthy 4.0
	// selection supersede the payload.
	testing.expect(t, !deferred_recovery_third_selection(payload), "owned parked backup blocks third-selection discard")
	_ = os.write_entire_file_from_string(bak_marker, "9999\n")
	testing.expect(t, deferred_recovery_third_selection(payload), "healthy third selection supersedes with no owned markers")
	// A leftover extraction stage of this attempt is retried
	// before supersession discards the payload (the only
	// record naming it); same for the superseded-target check.
	stage := fmt.tprintf("%s/.ubrew_stage_3.0_4242_123", foo_cellar)
	_ = os.make_directory_all(stage, os.perm(0o755))
	testing.expect(t, deferred_recovery_third_selection(payload), "third selection supersedes after stage cleanup")
	testing.expect(t, !os.exists(stage), "attempt stage removed before supersession discard")
	stage4 := fmt.tprintf("%s/.ubrew_stage_4.0_4242_124", foo_cellar)
	_ = os.make_directory_all(stage4, os.perm(0o755))
	testing.expect(t, deferred_recovery_superseded("foo", "4.0", 4242), "committed target supersedes after stage cleanup")
	testing.expect(t, !os.exists(stage4), "attempt stage removed before superseded discard")
	_ = os.write_entire_file_from_string(bak_marker, "4242\n")

	// Consuming recovery restores the parked 1.0 keg, keeps the
	// newer 4.0 selection, and only then consumes the payload.
	testing.expect(t, persist_deferred_recovery(base, payload), "persist foo payload")
	testing.expect(t, consume_deferred_recovery("foo"), "consume completes")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", foo_cellar)), "parked 1.0 restored")
	testing.expect(t, !os.exists(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar)), "parked backup consumed")
	testing.expect(t, !os.exists(bak_marker), "parked marker consumed")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "4.0")
	opt_target, opt_err := os.read_link(fmt.tprintf("%s/prefix/opt/foo", base), context.temp_allocator)
	testing.expect(t, opt_err == nil && opt_target == fmt.tprintf("%s/4.0", foo_cellar), "newer opt selection kept")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed after restore")

	// Fresh install with validated committed evidence: no
	// old_version, so only the evidence preserves the target.
	bar_cellar := fmt.tprintf("%s/Cellar/bar", base)
	bar_keg := fmt.tprintf("%s/1.0", bar_cellar)
	bar_marker := fmt.tprintf("%s/.ubrew_target_1.0.active", bar_cellar)
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	rec := recover_marker_owned_kegs("bar", "1.0", "", "4242", false, true)
	testing.expect(t, rec.committed_target && !rec.removed_target && !rec.incomplete, "committed fresh target preserved")
	testing.expect(t, os.is_dir(bar_keg), "committed keg remains")
	testing.expect(t, !os.exists(bar_marker), "owned target marker dropped")

	// Marker removal failure retains recovery (incomplete) while
	// the committed result stands, so the payload is not consumed
	// with the owned marker stranded. Read-only cellar dir makes
	// the unlink fail; root bypasses chmod, so skip there.
	if posix.getuid() != 0 {
		_ = os.write_entire_file_from_string(bar_marker, "4242\n")
		_ = os.chmod(bar_cellar, os.perm(0o555))
		rec = recover_marker_owned_kegs("bar", "1.0", "", "4242", false, true)
		_ = os.chmod(bar_cellar, os.perm(0o755))
		testing.expect(t, rec.committed_target && rec.incomplete, "marker removal failure retains recovery")
		testing.expect(t, os.exists(bar_marker), "marker survives failed removal")
		rec = recover_marker_owned_kegs("bar", "1.0", "", "4242", false, true)
		testing.expect(t, rec.committed_target && !rec.incomplete && !os.exists(bar_marker), "retry drops marker once removable")
	}

	// The receipt check is kept: without it the evidence does not
	// validate and the owned target is removed as incomplete.
	_ = os.remove(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg))
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242", false, true)
	testing.expect(t, rec.removed_target && !rec.committed_target, "missing receipt defeats committed evidence")
	testing.expect(t, !os.exists(bar_keg), "unreceipted target removed")

	// A receipt that cannot be inspected (symlink loop: stat fails
	// with ELOOP, not Not_Exist) is unknown, not absent: committed
	// recovery stays pending and the keg is retained for retry
	// instead of being deleted as incomplete.
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.symlink("INSTALL_RECEIPT.json", fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg))
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242", false, true)
	testing.expect(t, rec.incomplete && !rec.removed_target && !rec.committed_target, "uninspectable receipt retains committed recovery")
	testing.expect(t, os.is_dir(bar_keg), "keg retained while receipt uninspectable")
	testing.expect(t, os.exists(bar_marker), "marker retained while receipt uninspectable")
	_ = os.remove_all(bar_keg)

	// Control: same keg and receipt without committed evidence is
	// an incomplete target and is removed.
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242")
	testing.expect(t, rec.removed_target && !os.exists(bar_keg), "no evidence: incomplete target removed")

	// Fresh install, committed-evidence persistence failed: payload
	// still target_committed=false and the marker is owned, but the
	// receipt, linked record, and opt links at the target prove the
	// completed keg. With no old_version, recovery must still
	// recognize the commitment instead of deleting the keg.
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	_ = os.symlink(bar_keg, fmt.tprintf("%s/prefix/opt/bar", base))
	_ = os.symlink("../../../Cellar/bar/1.0", fmt.tprintf("%s/prefix/var/homebrew/linked/bar", base))
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242")
	testing.expect(t, rec.committed_target && !rec.removed_target && !rec.incomplete, "fresh signal-committed target preserved without old_version")
	testing.expect(t, os.is_dir(bar_keg), "fresh completed keg remains")
	testing.expect(t, !os.exists(bar_marker), "owned marker dropped for fresh committed keg")
	// Retained-target evidence still blocks the signal branch: the
	// same signals on a retained failed keg do not commit it.
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242", true)
	testing.expect(t, rec.removed_target && !rec.committed_target, "retained fresh target not signal-committed")
	_ = os.remove(fmt.tprintf("%s/prefix/opt/bar", base))
	_ = os.remove(fmt.tprintf("%s/prefix/var/homebrew/linked/bar", base))

	// Selection inspection inconclusive: the completed replacement
	// (receipt + opt link at target, parked backup already gone)
	// must be retained while the linked record cannot be inspected
	// (linked/ replaced by a regular file: ENOTDIR, not absence).
	// Folding that error into "not committed" would delete the
	// replacement with no old version left. Once inspection works
	// again, the same signals commit it and drop the marker.
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	_ = os.write_entire_file_from_string(bar_marker, "4242\n")
	_ = os.symlink(bar_keg, fmt.tprintf("%s/prefix/opt/bar", base))
	_ = os.remove_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/prefix/var/homebrew/linked", base), "file, not a directory")
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242")
	testing.expect(t, rec.incomplete && !rec.removed_target && !rec.committed_target, "uninspectable linked record retains recovery")
	testing.expect(t, os.is_dir(bar_keg), "completed keg retained while record uninspectable")
	testing.expect(t, os.exists(bar_marker), "marker retained while record uninspectable")
	_ = os.remove(fmt.tprintf("%s/prefix/var/homebrew/linked", base))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink("../../../Cellar/bar/1.0", fmt.tprintf("%s/prefix/var/homebrew/linked/bar", base))
	rec = recover_marker_owned_kegs("bar", "1.0", "", "4242")
	testing.expect(t, rec.committed_target && !rec.removed_target && !rec.incomplete, "retry commits once record inspectable")
	testing.expect(t, os.is_dir(bar_keg), "completed keg remains after retry")
	testing.expect(t, !os.exists(bar_marker), "marker dropped after retry")
	_ = os.remove(fmt.tprintf("%s/prefix/opt/bar", base))
	_ = os.remove(fmt.tprintf("%s/prefix/var/homebrew/linked/bar", base))
	_ = os.remove_all(bar_keg)

	// Committed evidence queued for deferred recovery persists in
	// the payload and the drain preserves the keg.
	_ = os.make_directory_all(bar_keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", bar_keg), "{}")
	_ = os.write_entire_file_from_string(bar_marker, "4243\n")
	queue_deferred_recovery(
		4243, "bar", "1.0", "", false, true,
		Keg_Repair_Snapshots{name = "bar", failed_version = "1.0"},
		target_committed = true,
	)
	queued, queued_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "bar", 4243), "bar")
	testing.expect(t, queued_ok && queued.target_committed, "committed evidence persisted in queued payload")
	if queued_ok {
		destroy_deferred_recovery_payload(&queued)
	}
	drain_deferred_install_reaps()
	testing.expect(t, os.is_dir(bar_keg), "drain preserves committed keg")
	testing.expect(t, !os.exists(bar_marker), "drain drops owned target marker")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "drain consumes payload")

	// Committed target plus an owned parked backup: both are
	// preserved/restored in one pass.
	baz_cellar := fmt.tprintf("%s/Cellar/baz", base)
	_ = os.make_directory_all(fmt.tprintf("%s/3.0", baz_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/3.0/INSTALL_RECEIPT.json", baz_cellar), "{}")
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", baz_cellar), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", baz_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_1.0.active", baz_cellar), "4242\n")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_3.0.active", baz_cellar), "4242\n")
	rec = recover_marker_owned_kegs("baz", "3.0", "2.0", "4242", false, true)
	testing.expect(t, rec.committed_target && rec.restored_backup && !rec.incomplete, "committed target and parked backup both handled")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/3.0", baz_cellar)), "committed baz keg remains")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", baz_cellar)), "parked baz 1.0 restored")

	// Owned parked backups restore on marker ownership alone,
	// with no force flag anywhere in the recovery call.
	qux_cellar := fmt.tprintf("%s/Cellar/qux", base)
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", qux_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_1.0.active", qux_cellar), "4242\n")
	rec = recover_marker_owned_kegs("qux", "2.0", "", "4242")
	testing.expect(t, rec.restored_backup && !rec.incomplete, "owned parked backup restored without force flag")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", qux_cellar)), "parked qux 1.0 restored")
}

@(test)
test_install_reap_child_kills_descendants_before_reaping :: proc(t: ^testing.T) {
	// A failed leader's descendants are signalled while the zombie
	// leader still reserves the group ID (peek, kill, then reap),
	// so cleanup cannot hit a reused group ID and does not leave
	// the descendant running.
	tmp_file, ferr := os.create_temp_file("", "ubrew_reap_*.pid")
	testing.expect(t, ferr == nil, "create_temp_file")
	if ferr != nil do return
	pid_file := strings.clone(os.name(tmp_file), context.allocator)
	defer delete(pid_file, context.allocator)
	_ = os.close(tmp_file)
	_ = os.remove(pid_file)
	defer os.remove(pid_file)

	script := `sleep 30 & echo $! > "$1"; exit 3`
	pid, fork_ok := platform.exec_cmd_async("sh", []string{"sh", "-c", script, "sh", pid_file})
	testing.expect(t, fork_ok, "fork of sh must succeed")
	if !fork_ok do return

	desc_pid := 0
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil && len(data) > 0 {
			if parsed, ok := strconv.parse_int(strings.trim_space(string(data))); ok && parsed > 0 {
				desc_pid = parsed
			}
			delete(data, context.allocator)
			if desc_pid > 0 do break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, desc_pid > 0, "descendant pid recorded")

	reaped := false
	status: c.int
	for _ in 0 ..< 2000 {
		done, st := install_reap_child(pid)
		if done {
			reaped = true
			status = st
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, reaped, "failed leader reaped")
	testing.expect(t, install_outcome_of_status(status) == .Failed, "exit 3 decodes as Failed")

	terminated := false
	for _ in 0 ..< 2000 {
		if desc_pid <= 0 || !test_pid_running(desc_pid) {
			terminated = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if !terminated && desc_pid > 0 {
		platform.kill_orphaned_process_group(pid, .SIGKILL)
	}
	testing.expect(t, terminated, "descendant terminated by pre-reap group signal")
}

@(test)
test_install_reap_child_lost_never_signals_group :: proc(t: ^testing.T) {
	// A .Lost leader (already reaped elsewhere / auto-reaped under
	// an inherited SIGCHLD=SIG_IGN) must not be group-signalled:
	// ownership of the numeric PID/group ID is gone and it may have
	// been reused by an unrelated process. Descendant cleanup only
	// happens on the confirmed-exit path, where the zombie leader
	// still reserves the group ID.
	tmp_file, ferr := os.create_temp_file("", "ubrew_reap_lost_*.pid")
	testing.expect(t, ferr == nil, "create_temp_file")
	if ferr != nil do return
	pid_file := strings.clone(os.name(tmp_file), context.allocator)
	defer delete(pid_file, context.allocator)
	_ = os.close(tmp_file)
	_ = os.remove(pid_file)
	defer os.remove(pid_file)

	script := `sleep 30 & echo $! > "$1"; exit 3`
	pid, fork_ok := platform.exec_cmd_async("sh", []string{"sh", "-c", script, "sh", pid_file})
	testing.expect(t, fork_ok, "fork of sh must succeed")
	if !fork_ok do return

	desc_pid := 0
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil && len(data) > 0 {
			if parsed, ok := strconv.parse_int(strings.trim_space(string(data))); ok && parsed > 0 {
				desc_pid = parsed
			}
			delete(data, context.allocator)
			if desc_pid > 0 do break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, desc_pid > 0, "descendant pid recorded")
	if desc_pid <= 0 {
		platform.kill_orphaned_process_group(pid, .SIGKILL)
		return
	}
	defer platform.kill_orphaned_process_group(pid, .SIGKILL)

	// Reap the leader ourselves first: the next peek is .Lost, as
	// after an auto-reap. The descendant is still in the group.
	leader_reaped := false
	for _ in 0 ..< 2000 {
		if done, _ := platform.try_reap_pid_status(pid); done {
			leader_reaped = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, leader_reaped, "leader reaped before Lost peek")
	testing.expect(t, platform.peek_child_exit(pid) == .Lost, "reaped leader peeks as Lost")

	done, _ := install_reap_child(pid)
	testing.expect(t, done, "Lost child retired as reaped")
	time.sleep(50 * time.Millisecond)
	testing.expect(t, test_pid_running(desc_pid), "Lost group must not be signalled")
}

@(test)
test_install_cleanup_kill_active_lost_never_signals_group :: proc(t: ^testing.T) {
	// Deadline/early-loop cleanup must apply the same ownership
	// check as install_reap_child: a slot whose leader was
	// auto-reaped (.Lost) after the last poll is retired without
	// signalling its numeric PID/group, which may have been reused.
	tmp_file, ferr := os.create_temp_file("", "ubrew_cleanup_lost_*.pid")
	testing.expect(t, ferr == nil, "create_temp_file")
	if ferr != nil do return
	pid_file := strings.clone(os.name(tmp_file), context.allocator)
	defer delete(pid_file, context.allocator)
	_ = os.close(tmp_file)
	_ = os.remove(pid_file)
	defer os.remove(pid_file)

	script := `sleep 30 & echo $! > "$1"; exit 3`
	pid, fork_ok := platform.exec_cmd_async("sh", []string{"sh", "-c", script, "sh", pid_file})
	testing.expect(t, fork_ok, "fork of sh must succeed")
	if !fork_ok do return
	defer platform.kill_orphaned_process_group(pid, .SIGKILL)

	desc_pid := 0
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil && len(data) > 0 {
			if parsed, ok := strconv.parse_int(strings.trim_space(string(data))); ok && parsed > 0 {
				desc_pid = parsed
			}
			delete(data, context.allocator)
			if desc_pid > 0 do break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, desc_pid > 0, "descendant pid recorded")
	if desc_pid <= 0 do return

	// Reap the leader ourselves: the slot now peeks .Lost, as after
	// an auto-reap under SIGCHLD=SIG_IGN. The descendant remains in
	// the group and must not be signalled by cleanup.
	leader_reaped := false
	for _ in 0 ..< 2000 {
		if done, _ := platform.try_reap_pid_status(pid); done {
			leader_reaped = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, leader_reaped, "leader reaped before Lost peek")
	testing.expect(t, platform.peek_child_exit(pid) == .Lost, "reaped leader peeks as Lost")

	graph := dag_graph_build([][]int{{}}, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)
	batch := Install_Batch{
		jobs     = make([]Install_Job, 1, context.allocator),
		outcomes = make([]Install_Outcome, 1, context.allocator),
		nodes    = graph.nodes,
	}
	defer delete(batch.jobs, context.allocator)
	defer delete(batch.outcomes, context.allocator)
	batch.outcomes[0] = .Running
	sup := InstallSupervisor{batch = &batch}
	for &slot in sup.slots {
		slot.job = -1
	}
	sup.slots[0] = Install_Slot{pid = pid, job = 0, active = true}

	any_active := install_cleanup_kill_active(&sup)
	testing.expect(t, !any_active, "Lost slot needs no reap grace")
	testing.expect(t, !sup.slots[0].active, "Lost slot retired")
	testing.expect_value(t, batch.outcomes[0], Install_Outcome.Failed)
	testing.expect_value(t, sup.done_count, 1)
	time.sleep(50 * time.Millisecond)
	testing.expect(t, test_pid_running(desc_pid), "Lost group must not be signalled by cleanup")
}

@(test)
test_recover_marker_owned_keg_cleans_staging_bin_links :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A keg with bin -> libexec/bin stages PREFIX/bin/tool via
	// link_keg_bin, but unlink_keg_files skips the top-level bin
	// symlink: recovery must clean staging-bin links separately
	// before deleting the target, or the command dangles into the
	// deleted keg. If that cleanup fails, the keg is retained.
	tmp, tmp_err := os.create_temp_file("", "ubrew-staging-bin-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	keg := fmt.tprintf("%s/Cellar/toolpkg/1.0", base)
	marker := fmt.tprintf("%s/Cellar/toolpkg/.ubrew_target_1.0.active", base)
	staged := fmt.tprintf("%s/prefix/bin/tool", base)
	setup_keg :: proc(base, keg, marker, staged: string) {
		_ = os.make_directory_all(fmt.tprintf("%s/libexec/bin", keg), os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/libexec/bin/tool", keg), "#!/bin/sh\n")
		_ = os.symlink("libexec/bin", fmt.tprintf("%s/bin", keg))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
		_ = os.remove(staged)
		_ = os.symlink(fmt.tprintf("%s/bin/tool", keg), staged)
		_ = os.write_entire_file_from_string(marker, "4242\n")
	}

	setup_keg(base, keg, marker, staged)
	rec := recover_marker_owned_kegs("toolpkg", "1.0", "", "4242")
	testing.expect(t, rec.removed_target && !rec.incomplete, "incomplete target removed")
	testing.expect(t, !os.exists(keg), "target keg deleted")
	_, link_err := os.read_link(staged, context.temp_allocator)
	testing.expect(t, link_err != nil, "staging-bin link removed, not left dangling")

	// Cleanup failure (keg bin cannot be enumerated: libexec is a
	// regular file, so bin -> libexec/bin fails with ENOTDIR)
	// retains the keg and marker for retry instead of deleting
	// under the staging link.
	setup_keg(base, keg, marker, staged)
	_ = os.remove_all(fmt.tprintf("%s/libexec", keg))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/libexec", keg), "not a directory")
	rec = recover_marker_owned_kegs("toolpkg", "1.0", "", "4242")
	testing.expect(t, rec.incomplete && !rec.removed_target, "staging-bin cleanup failure retains recovery")
	testing.expect(t, os.is_dir(keg), "keg retained while staging link survives")
	testing.expect(t, os.exists(marker), "marker retained while staging link survives")
	_, link_err = os.read_link(staged, context.temp_allocator)
	testing.expect(t, link_err == nil, "staging link retained with keg")

	// Retry once the keg bin enumerates again completes cleanup.
	_ = os.remove(fmt.tprintf("%s/libexec", keg))
	_ = os.make_directory_all(fmt.tprintf("%s/libexec/bin", keg), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/libexec/bin/tool", keg), "#!/bin/sh\n")
	rec = recover_marker_owned_kegs("toolpkg", "1.0", "", "4242")
	testing.expect(t, rec.removed_target && !rec.incomplete, "retry removes target")
	_, link_err = os.read_link(staged, context.temp_allocator)
	testing.expect(t, link_err != nil, "retry removes staging-bin link")
}

@(test)
test_incomplete_recovery_persists_retained_target_evidence :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Incomplete cleanup that removed links and retained the
	// target must persist target_retained (and mutation evidence)
	// on the payload, in both consume and drain, even though
	// repair was skipped while incomplete. Otherwise the retry,
	// with access restored and record/opt links surviving, takes
	// the committed-replacement branch, skips repair, and consumes
	// the payload with the first pass's removed links still absent.
	tmp, tmp_err := os.create_temp_file("", "ubrew-retained-evidence-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	// Old 1.0 selection, failed 2.0 target with receipt, marker,
	// staging link, and linked record at 2.0; prefix/opt is a
	// regular file so opt inspection fails (ENOTDIR, not absence).
	setup :: proc(base, name, pid_text: string) {
		cellar := fmt.tprintf("%s/Cellar/%s", base, name)
		_ = os.make_directory_all(fmt.tprintf("%s/1.0/bin", cellar), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/2.0/bin", cellar), os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/bin/%s", cellar, name), "old")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/bin/%s", cellar, name), "failed")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", cellar), "{}")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), pid_text)
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/2.0/bin/%s", cellar, name), fmt.tprintf("%s/prefix/bin/%s", base, name))
		_ = os.symlink(fmt.tprintf("../../../Cellar/%s/2.0", name), fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/prefix/opt", base), "not a directory")
	}
	restore_opt :: proc(base, name: string) {
		_ = os.remove(fmt.tprintf("%s/prefix/opt", base))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/Cellar/%s/2.0", base, name), fmt.tprintf("%s/prefix/opt/%s", base, name))
	}
	snapshot_for :: proc(name: string) -> Keg_Repair_Snapshots {
		return Keg_Repair_Snapshots{
			name = name,
			failed_version = "2.0",
			old_linked_version = "1.0",
			old_prefix_opt_target = fmt.tprintf("../Cellar/%s/1.0", name),
			old_hb_opt_target = fmt.tprintf("../Cellar/%s/1.0", name),
			old_version = "1.0",
		}
	}

	// Consume path.
	setup(base, "foo", "4242\n")
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "../Cellar/foo/1.0",
		snapshot_old_version = "1.0",
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist foo payload")
	testing.expect(t, !consume_deferred_recovery("foo"), "opt inspection failure retains consume")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/2.0", base)), "failed keg retained")
	_, bin_err := os.read_link(fmt.tprintf("%s/prefix/bin/foo", base), context.temp_allocator)
	testing.expect(t, bin_err != nil, "first pass removed the staging link")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && loaded.target_retained, "incomplete consume persists target_retained")
	testing.expect(t, loaded_ok && loaded.attempt_mutated, "incomplete consume persists mutation evidence")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	// Access restored: retry must clean up and repair, not accept
	// the retained keg as committed.
	restore_opt(base, "foo")
	testing.expect(t, consume_deferred_recovery("foo"), "retry consume completes")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/2.0", base)), "retained keg removed on retry")
	bin_target, bin_err2 := os.read_link(fmt.tprintf("%s/prefix/bin/foo", base), context.temp_allocator)
	testing.expect(t, bin_err2 == nil && bin_target == fmt.tprintf("%s/Cellar/foo/1.0/bin/foo", base), "old staging link repaired")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed on retry")

	// Drain path: same evidence must reach the persisted payload,
	// not only the in-memory entry.
	_ = os.remove_all(fmt.tprintf("%s/prefix/opt", base))
	setup(base, "bar", "4243\n")
	queue_deferred_recovery(
		4243, "bar", "2.0", "1.0", false, true,
		snapshot_for("bar"),
	)
	drain_deferred_install_reaps()
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/bar/2.0", base)), "drain retains failed keg")
	loaded, loaded_ok, _ = load_deferred_recovery(deferred_recovery_path(base, "bar", 4243), "bar")
	testing.expect(t, loaded_ok && loaded.target_retained, "incomplete drain persists target_retained")
	testing.expect(t, loaded_ok && loaded.attempt_mutated, "incomplete drain persists mutation evidence")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	restore_opt(base, "bar")
	drain_deferred_install_reaps()
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/bar/2.0", base)), "drain retry removes retained keg")
	bin_target, bin_err2 = os.read_link(fmt.tprintf("%s/prefix/bin/bar", base), context.temp_allocator)
	testing.expect(t, bin_err2 == nil && bin_target == fmt.tprintf("%s/Cellar/bar/1.0/bin/bar", base), "drain retry repairs old staging link")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "drain retry consumes payload")

	// Standalone commit evidence: the payload update at successful
	// commit carries target_committed and the report reference, so
	// a kill before payload removal preserves the fresh keg. The
	// pre-mutation form carries the reference with committed false.
	report_path := fmt.tprintf("%s/baz-report", base)
	_ = os.write_entire_file_from_string(report_path, "removed_existing=0\ncommitted_version=1.0\n")
	baz_cellar := fmt.tprintf("%s/Cellar/baz", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", baz_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/INSTALL_RECEIPT.json", baz_cellar), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_1.0.active", baz_cellar), fmt.tprintf("%d\n", os.get_pid()))
	baz_payload_path := fmt.tprintf("%s/db/deferred-recovery/baz-%d.json", base, os.get_pid())
	testing.expect(t, persist_standalone_recovery("baz", "1.0", "", false, Keg_Repair_Snapshots{name = "baz", failed_version = "1.0"}, result_file = report_path), "pre-mutation payload persists")
	loaded, loaded_ok, _ = load_deferred_recovery(baz_payload_path, "baz")
	testing.expect(t, loaded_ok && !loaded.target_committed && loaded.result_file == report_path && loaded.report_parent_pending, "pre-mutation payload carries report reference, uncommitted, parent-pending")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	testing.expect(t, persist_standalone_recovery("baz", "1.0", "", false, Keg_Repair_Snapshots{name = "baz", failed_version = "1.0"}, target_committed = true, result_file = report_path), "commit payload update persists")
	loaded, loaded_ok, _ = load_deferred_recovery(baz_payload_path, "baz")
	testing.expect(t, loaded_ok && loaded.target_committed && loaded.result_file == report_path, "commit payload carries committed evidence and report reference")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	testing.expect(t, consume_deferred_recovery("baz"), "committed standalone payload consumes")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", baz_cellar)), "committed fresh keg preserved")
	testing.expect(t, !os.exists(baz_payload_path), "committed payload consumed")
	// The report is the supervising parent's temp file and the
	// payload says the parent may not have read it yet: consume
	// must not delete the parent's only completion evidence. The
	// parent's batch-end cleanup owns deletion.
	testing.expect(t, os.exists(report_path), "parent-pending report preserved after consume")
}

@(test)
test_recovery_evidence_write_failure_leaves_links_unchanged :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Retained-target evidence must be durable before recovery
	// removes any links. If the evidence write fails (recovery
	// write failing), consume and drain must leave the
	// staging links unchanged: removing them first and then failing
	// to persist would leave target_retained=false on disk, and the
	// retry — access restored, receipt/record/opt surviving — would
	// take the committed branch, skip repair, and consume the
	// payload with the staging commands still missing.
	tmp, tmp_err := os.create_temp_file("", "ubrew-evidence-gate-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	// Failed 2.0 target (receipt, marker, staging link, linked
	// record) over an old 1.0 selection; prefix/opt is a regular
	// file so opt inspection fails and the target would be retained.
	setup :: proc(base, name, pid_text: string) {
		cellar := fmt.tprintf("%s/Cellar/%s", base, name)
		_ = os.make_directory_all(fmt.tprintf("%s/1.0/bin", cellar), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/2.0/bin", cellar), os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/bin/%s", cellar, name), "old")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/bin/%s", cellar, name), "failed")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", cellar), "{}")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), pid_text)
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/2.0/bin/%s", cellar, name), fmt.tprintf("%s/prefix/bin/%s", base, name))
		_ = os.symlink(fmt.tprintf("../../../Cellar/%s/2.0", name), fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/prefix/opt", base), "not a directory")
	}
	restore_opt :: proc(base, name: string) {
		_ = os.remove(fmt.tprintf("%s/prefix/opt", base))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/Cellar/%s/2.0", base, name), fmt.tprintf("%s/prefix/opt/%s", base, name))
	}
	snapshot_for :: proc(name: string) -> Keg_Repair_Snapshots {
		return Keg_Repair_Snapshots{
			name = name,
			failed_version = "2.0",
			old_linked_version = "1.0",
			old_prefix_opt_target = fmt.tprintf("../Cellar/%s/1.0", name),
			old_hb_opt_target = fmt.tprintf("../Cellar/%s/1.0", name),
			old_version = "1.0",
		}
	}
	// Fail exactly the next payload persist, root-proof and
	// without predicting the atomic temp sequence (any concurrent
	// persist or identity mint advances it): the first evidence
	// persist fails, consume's internal retry then persists the
	// retained evidence, and the outer retry writes normally.
	// The seam is armed only under installer_globals_test_mutex,
	// which every payload-persisting test holds.
	defer deferred_recovery_persist_fail_next = 0
	block_evidence_write :: proc() {
		deferred_recovery_persist_fail_next = 1
	}

	// Consume path.
	setup(base, "foo", "4242\n")
	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "../Cellar/foo/1.0",
		snapshot_old_version = "1.0",
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist foo payload")
	block_evidence_write()
	testing.expect(t, !consume_deferred_recovery("foo"), "evidence write failure retains consume")
	_, bin_err := os.read_link(fmt.tprintf("%s/prefix/bin/foo", base), context.temp_allocator)
	testing.expect(t, bin_err == nil, "staging link unchanged when evidence write fails")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/2.0", base)), "failed keg retained")
	restore_opt(base, "foo")
	testing.expect(t, consume_deferred_recovery("foo"), "retry consume completes once evidence persists")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/2.0", base)), "retained keg removed on retry")
	bin_target, bin_err2 := os.read_link(fmt.tprintf("%s/prefix/bin/foo", base), context.temp_allocator)
	testing.expect(t, bin_err2 == nil && bin_target == fmt.tprintf("%s/Cellar/foo/1.0/bin/foo", base), "old staging link repaired on retry")

	// Drain path: same ordering, so a failed evidence write leaves
	// links unchanged instead of relying on the drain's later writes.
	_ = os.remove_all(fmt.tprintf("%s/prefix/opt", base))
	setup(base, "bar", "4243\n")
	queue_deferred_recovery(
		4243, "bar", "2.0", "1.0", false, true,
		snapshot_for("bar"),
	)
	block_evidence_write()
	drain_deferred_install_reaps()
	_, bin_err = os.read_link(fmt.tprintf("%s/prefix/bin/bar", base), context.temp_allocator)
	testing.expect(t, bin_err == nil, "drain staging link unchanged when evidence write fails")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/bar/2.0", base)), "drain retains failed keg")
	restore_opt(base, "bar")
	drain_deferred_install_reaps()
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/bar/2.0", base)), "drain retry removes retained keg")
	bin_target, bin_err2 = os.read_link(fmt.tprintf("%s/prefix/bin/bar", base), context.temp_allocator)
	testing.expect(t, bin_err2 == nil && bin_target == fmt.tprintf("%s/Cellar/bar/1.0/bin/bar", base), "drain retry repairs old staging link")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "drain retry consumes payload")
}

@(test)
test_recovery_removed_target_install_settled_before_deletion :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// An owned target whose receipt is missing is removed even
	// though the payload carries validated target_committed=true
	// and a pending Install. The removal decision must be durable
	// before the keg is deleted: a pass interrupted after the
	// deletion but before the caller clears those fields would
	// otherwise leave them on disk, and the retry — target absent,
	// removed_target false — would record the Install for the
	// deleted keg once the pending Uninstall settles. Pass 1 runs
	// recovery and stops before any caller settlement (the
	// interruption); pass 2 is the retry consume, which must
	// record only the Uninstall. If the clearing write itself
	// fails, the target must not be deleted at all, even when
	// retained-target evidence was already durable.
	tmp, tmp_err := os.create_temp_file("", "ubrew-removed-target-settled-*")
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
	defer deferred_recovery_persist_fail_next = 0

	// Old 1.0 selection still present; owned 2.0 target linked in
	// but with no receipt, so committed evidence cannot preserve
	// it. A foreign 0.9 keg was already removed by the attempt.
	setup :: proc(base, name, pid_text: string) {
		cellar := fmt.tprintf("%s/Cellar/%s", base, name)
		_ = os.make_directory_all(fmt.tprintf("%s/1.0/bin", cellar), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/2.0/bin", cellar), os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/bin/%s", cellar, name), "old")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/bin/%s", cellar, name), "failed")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/INSTALL_RECEIPT.json", cellar), "{\"source\":\"ubrew\"}")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), pid_text)
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/2.0/bin/%s", cellar, name), fmt.tprintf("%s/prefix/bin/%s", base, name))
		_ = os.symlink(fmt.tprintf("%s/2.0", cellar), fmt.tprintf("%s/prefix/opt/%s", base, name))
		_ = os.symlink(fmt.tprintf("../../../Cellar/%s/2.0", name), fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/%s-report", base, name),
			"removed_existing=1\nremoved_ubrew_owned=1\nremoved_version=0.9\nprior_version=1.0\ncommitted_version=2.0\n")
	}
	payload_for :: proc(base, name: string, pid: i64) -> Deferred_Recovery_Payload {
		return Deferred_Recovery_Payload{
			pid = pid,
			name = name,
			version = "2.0",
			old_version = "1.0",
			attempt_mutated = true,
			snapshot_name = name,
			snapshot_failed_version = "2.0",
			snapshot_old_linked_version = "1.0",
			snapshot_old_prefix_opt = fmt.tprintf("../Cellar/%s/1.0", name),
			snapshot_old_hb_opt = fmt.tprintf("../Cellar/%s/1.0", name),
			snapshot_old_version = "1.0",
			target_committed = true,
			result_file = fmt.tprintf("%s/%s-report", base, name),
			history_install_pending = true,
			history_uninstall_pending = true,
			removed_version = "0.9",
			removed_ubrew_owned = true,
		}
	}

	// Pass 1: recovery deletes the target, then the process stops
	// before the caller settles or clears anything.
	setup(base, "foo", "4242\n")
	payload := payload_for(base, "foo", 4242)
	testing.expect(t, persist_deferred_recovery(base, payload), "persist foo payload")
	rec := recover_marker_owned_kegs("foo", "2.0", "1.0", "4242",
		payload.target_retained, payload.target_committed,
		&payload, payload.target_retained)
	testing.expect(t, rec.removed_target && !rec.incomplete, "pass 1 removes the receipt-less target")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/2.0", base)), "target deleted in pass 1")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "payload survives the interruption")
	if loaded_ok {
		testing.expect(t, !loaded.target_committed, "commitment cleared durably before deletion")
		testing.expect(t, !loaded.history_install_pending && loaded.history_install_settled,
			"Install settled as not owed before deletion")
		testing.expect(t, loaded.history_uninstall_pending, "Uninstall still pending for the retry")
		destroy_deferred_recovery_payload(&loaded)
	}
	testing.expect(t, !os.exists(history.HISTORY_FILE), "nothing recorded before the interruption")

	// Pass 2: the retry finds the target absent; only the proven
	// Uninstall records, never the Install for the deleted keg.
	testing.expect(t, consume_deferred_recovery("foo"), "retry consume completes")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed on retry")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/1.0", base)), "old keg preserved")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/2.0", base)), "deleted target stays deleted")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 1)
	if len(foo_entries) == 1 {
		testing.expect(t, foo_entries[0].action == "uninstall" && foo_entries[0].version == "0.9",
			"only the proven Uninstall recorded on retry")
	}
	testing.expect(t, consume_deferred_recovery("foo"), "second consume is a no-op")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 1)

	// Clearing write fails: retained evidence is already durable,
	// but that copy still carries the commitment and pending
	// Install, so the target must stay until the clearing lands.
	setup(base, "bar", "4243\n")
	payload = payload_for(base, "bar", 4243)
	payload.target_retained = true
	testing.expect(t, persist_deferred_recovery(base, payload), "persist bar payload")
	deferred_recovery_persist_fail_next = 1
	rec = recover_marker_owned_kegs("bar", "2.0", "1.0", "4243",
		payload.target_retained, payload.target_committed,
		&payload, true)
	testing.expect(t, rec.incomplete && !rec.removed_target, "clearing write failure retains recovery")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/bar/2.0", base)), "target not deleted when clearing fails")
	testing.expect(t, os.exists(fmt.tprintf("%s/Cellar/bar/.ubrew_target_2.0.active", base)), "marker retained")
	_, bin_err := os.read_link(fmt.tprintf("%s/prefix/bin/bar", base), context.temp_allocator)
	testing.expect(t, bin_err == nil, "staging link unchanged when clearing fails")
	loaded, loaded_ok, _ = load_deferred_recovery(deferred_recovery_path(base, "bar", 4243), "bar")
	testing.expect(t, loaded_ok && loaded.target_committed && loaded.history_install_pending,
		"uncleared payload retained with the target")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}

	// Retry once the write succeeds: deletion proceeds and the
	// payload on disk is already cleared.
	rec = recover_marker_owned_kegs("bar", "2.0", "1.0", "4243",
		payload.target_retained, payload.target_committed,
		&payload, true)
	testing.expect(t, rec.removed_target && !rec.incomplete, "retry removes the target once clearing persists")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/bar/2.0", base)), "target deleted on retry")
	loaded, loaded_ok, _ = load_deferred_recovery(deferred_recovery_path(base, "bar", 4243), "bar")
	testing.expect(t, loaded_ok && !loaded.target_committed &&
		!loaded.history_install_pending && loaded.history_install_settled &&
		loaded.history_uninstall_pending, "retry payload cleared before deletion")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
}

@(test)
test_recovery_retains_when_parked_backup_inspection_unknown :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// A completed forced replacement (receipt + linked record +
	// opt link at the target, owned marker, parked backup already
	// deleted) must survive a transient parked-backup inspection
	// error: folding that error into "backup present" bypassed
	// the commitment check and cleanup deleted the replacement,
	// leaving neither version. Unknown retains target and marker;
	// once inspection conclusively shows the backup absent, the
	// same signals commit it. A confirmed-present backup still
	// allows rollback cleanup.
	tmp, tmp_err := os.create_temp_file("", "ubrew-parked-unknown-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/2.0", foo_cellar)
	marker := fmt.tprintf("%s/.ubrew_target_2.0.active", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(marker, "4242\n")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(keg, fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/2.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))

	// A regular file where the parked path's parent component
	// would be makes lstat fail with ENOTDIR (root-proof):
	// inspection unknown, neither present nor confirmed absent.
	// (An overlong old_version no longer serves: bounded backup
	// names make its parked path inspectable, and confirmed
	// absence there correctly commits.)
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_blocker", foo_cellar), "")
	rec := recover_marker_owned_kegs("foo", "2.0", "blocker/1.0", "4242")
	testing.expect(t, rec.incomplete && !rec.removed_target && !rec.committed_target, "uninspectable parked backup retains recovery")
	testing.expect(t, os.is_dir(keg), "completed replacement retained while parked inspection unknown")
	testing.expect(t, os.exists(marker), "marker retained while parked inspection unknown")

	// Inspection conclusive (backup confirmed absent): commit.
	rec = recover_marker_owned_kegs("foo", "2.0", "1.0", "4242")
	testing.expect(t, rec.committed_target && !rec.removed_target && !rec.incomplete, "retry commits once parked backup confirmed absent")
	testing.expect(t, os.is_dir(keg), "completed replacement remains after retry")
	testing.expect(t, !os.exists(marker), "marker dropped after retry")

	// Confirmed-present backup: rollback cleanup still proceeds.
	_ = os.write_entire_file_from_string(marker, "4242\n")
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar), os.perm(0o755))
	rec = recover_marker_owned_kegs("foo", "2.0", "1.0", "4242")
	testing.expect(t, rec.removed_target && !rec.committed_target, "present parked backup allows rollback cleanup")
	testing.expect(t, !os.exists(keg), "target removed when backup present")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar)), "foreign parked backup left in place")
}

@(test)
test_recovery_preserves_committed_target_on_partial_discard_backup :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-partial-discard-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/2.0", foo_cellar)
	bak := fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar)
	bak_marker := fmt.tprintf("%s.active", bak)
	target_marker := fmt.tprintf("%s/.ubrew_target_2.0.active", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(target_marker, "4242\n")
	_ = os.make_directory_all(bak, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/partial", bak), "half-deleted")
	_ = os.write_entire_file_from_string(bak_marker, installer.discard_backup_marker_text("4242", "1.0"))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(keg, fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/2.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))

	rec := recover_marker_owned_kegs("foo", "2.0", "1.0", "4242")
	testing.expect(t, rec.committed_target && !rec.removed_target && !rec.incomplete, "discard-marked backup commits target instead of deleting it")
	testing.expect(t, os.is_dir(keg), "committed replacement preserved")
	testing.expect(t, !os.exists(target_marker), "target marker removed")
	testing.expect(t, !os.exists(bak), "partial discard-marked backup removed")
	testing.expect(t, !os.exists(bak_marker), "discard marker removed")
	testing.expect(t, !os.exists(fmt.tprintf("%s/1.0", foo_cellar)), "discarded backup never restored")
}

@(test)
test_consume_deferred_recovery_records_discarded_owned_backup_uninstall :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-discard-hist-*")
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

	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/2.0", foo_cellar)
	bak := fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar)
	bak_marker := fmt.tprintf("%s.active", bak)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.make_directory_all(bak, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/partial", bak), "half-deleted")
	_ = os.write_entire_file_from_string(bak_marker, installer.discard_backup_marker_text("4242", "1.0", true))

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		target_committed = true,
		history_install_pending = true,
		history_uninstall_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist committed payload without removed_version")
	testing.expect(t, consume_deferred_recovery("foo"), "consume finishes discarding backup and records history")
	testing.expect(t, os.is_dir(keg), "committed replacement preserved")
	testing.expect(t, !os.exists(bak), "partial discard-marked backup removed")
	testing.expect(t, !os.exists(bak_marker), "discard marker removed after persisting removal fact")

	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 2)
	if len(foo_entries) == 2 {
		testing.expect(t, foo_entries[0].action == "uninstall" && foo_entries[0].version == "1.0", "discarded ubrew-owned backup records Uninstall first")
		testing.expect(t, foo_entries[1].action == "install" && foo_entries[1].version == "2.0", "prior removal records Install")
	}

	testing.expect(t, consume_deferred_recovery("foo"), "second consume is a no-op")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 2)
}

@(test)
test_drain_discards_superseded_in_memory_recovery :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Reset the global queue: its backing array was allocated
	// under a previous test's tracking allocator and freed when
	// that test ended, so appending into the dangling capacity
	// can overwrite this test's live entry-string clones.
	sync.mutex_lock(&deferred_install_reap_mu)
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	// Another installer consumed this attempt's payload and
	// committed the same version healthy; the in-memory entry
	// still carries target_retained=true. Draining it must apply
	// consume's supersession checks and discard the entry
	// instead of marking the healthy keg incomplete and
	// republishing the obsolete payload. An entry that still
	// owns a parked-backup marker is preserved and restored.
	tmp, tmp_err := os.create_temp_file("", "ubrew-drain-superseded-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	// Failed foo 2.0 target (keg + receipt, no selection yet):
	// queue its recovery with retained-target evidence, as the
	// parent does while a competitor holds the formula lock.
	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	keg := fmt.tprintf("%s/2.0", foo_cellar)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	report_path := fmt.tprintf("%s/report", base)
	_ = os.write_entire_file_from_string(report_path, "committed_version=2.0\n")
	queue_deferred_recovery(
		4242, "foo", "2.0", "1.0", true, true,
		Keg_Repair_Snapshots{
			name = "foo",
			failed_version = "2.0",
			old_linked_version = "1.0",
			old_prefix_opt_target = "../Cellar/foo/1.0",
			old_hb_opt_target = "../Cellar/foo/1.0",
			old_version = "1.0",
		},
		target_retained = true,
		result_file = report_path,
	)
	testing.expect(t, os.exists(deferred_recovery_path(base, "foo", 4242)), "recovery queued and persisted")

	// The competitor consumes the payload and commits the same
	// version healthy (opt link + linked record at the keg, no
	// markers): the in-memory entry is now stale.
	_ = os.remove(deferred_recovery_path(base, "foo", 4242))
	_ = os.symlink(keg, fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/2.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))
	drain_deferred_install_reaps()
	testing.expect(t, os.is_dir(keg), "healthy keg preserved by superseded drain")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "obsolete payload not republished")
	testing.expect(t, !os.exists(report_path), "retained report discarded with superseded entry")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "2.0")
	opt_target, opt_err := os.read_link(fmt.tprintf("%s/prefix/opt/foo", base), context.temp_allocator)
	testing.expect(t, opt_err == nil && opt_target == keg, "healthy opt selection kept")

	// Owned parked-backup marker: not superseded, drain restores
	// the parked keg and keeps the healthy selection.
	_ = os.make_directory_all(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_bak_1.0.active", foo_cellar), "4242\n")
	queue_deferred_recovery(
		4242, "foo", "2.0", "1.0", true, false,
		Keg_Repair_Snapshots{name = "foo", failed_version = "2.0", old_version = "1.0"},
	)
	drain_deferred_install_reaps()
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", foo_cellar)), "owned parked backup restored by drain")
	testing.expect(t, !os.exists(fmt.tprintf("%s/.ubrew_bak_1.0", foo_cellar)), "parked backup consumed")
	testing.expect(t, os.is_dir(keg), "healthy keg kept while parked backup restored")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "no payload left after owned-marker drain")
}

@(test)
test_consume_removal_in_progress_repairs_partially_unlinked_keg :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Forced same-version reinstall whose removal failed partway:
	// staging-bin link already removed, shared-prefix cleanup
	// failed before opt/record changed, so the original keg still
	// carries receipt + linked record + opt link and looks like a
	// committed replacement. The removal_in_progress payload must
	// not be discarded as superseded; consume must restore the
	// missing command link instead.
	tmp, tmp_err := os.create_temp_file("", "ubrew-removal-in-progress-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(fmt.tprintf("%s/bin", keg), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/bin/foo", keg), "#!/bin/sh\n")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(keg, fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/1.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))
	staging_link := fmt.tprintf("%s/prefix/bin/foo", base)
	testing.expect(t, !os.exists(staging_link), "staging link missing before consume")

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		old_version = "1.0",
		force = true,
		attempt_mutated = true,
		removal_in_progress = true,
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = keg,
		snapshot_old_hb_opt = keg,
		snapshot_old_version = "1.0",
	}
	testing.expect(t, !deferred_recovery_third_selection(payload), "removal phase is not a third selection")
	testing.expect(t, persist_deferred_recovery(base, payload), "persist removal-in-progress payload")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && loaded.removal_in_progress, "removal phase round-trips")
	if loaded_ok do destroy_deferred_recovery_payload(&loaded)

	testing.expect(t, consume_deferred_recovery("foo"), "consume completes after repair")
	link_target, link_err := os.read_link(staging_link, context.temp_allocator)
	testing.expect(t, link_err == nil && link_target == fmt.tprintf("%s/bin/foo", keg), "staging link restored by consume")
	testing.expect(t, os.is_dir(keg), "original keg preserved")
	testing.expect_value(t, installer.linked_keg_record_version("foo"), "1.0")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed after repair")
}

@(test)
test_successful_child_unreadable_report_defers_history :: proc(t: ^testing.T) {
	testing.expect(t, successful_report_history_deferred(.Installed, true, 4242, "foo"), "installed + unreadable report defers")
	testing.expect(t, !successful_report_history_deferred(.Installed, false, 4242, "foo"), "readable report records at batch end")
	testing.expect(t, !successful_report_history_deferred(.Failed, true, 4242, "foo"), "failed child uses recovery path")
	testing.expect(t, !successful_report_history_deferred(.Installed, true, 0, "foo"), "no child pid cannot queue")
	testing.expect(t, successful_report_history_deferred(.Installed, true, 4242, "tap/foo"), "qualified name defers like bare")
}

@(test)
test_installed_unknown_removal_defers_history :: proc(t: ^testing.T) {
	// Exit 9 (installed, report write failed, owned removal): the
	// status proves the removal but cannot name it, so both
	// events defer to the payload's durable facts instead of the
	// batch recording Install and acking the payload away.
	testing.expect(t, installed_unknown_removal_history_deferred(.Installed, true, true, true, "", 4242, "foo"),
		"installed + unnamed owned removal defers both events")
	// A corroborated early report names the removal: batch end
	// records Uninstall + Install itself, nothing defers.
	testing.expect(t, !installed_unknown_removal_history_deferred(.Installed, true, true, true, "0.9", 4242, "foo"),
		"named removal records at batch end")
	// Foreign removal owes no Uninstall, but still decides
	// Install vs Upgrade, so it defers like an owned removal;
	// no removal owes nothing.
	testing.expect(t, installed_unknown_removal_history_deferred(.Installed, true, true, false, "", 4242, "foo"),
		"unnamed foreign removal defers classification")
	testing.expect(t, !installed_unknown_removal_history_deferred(.Installed, true, false, false, "", 4242, "foo"),
		"no removal does not defer")
	// Without a protocol failure the readable report names the
	// facts; a failed child queues through the recovery path.
	testing.expect(t, !installed_unknown_removal_history_deferred(.Installed, false, true, true, "", 4242, "foo"),
		"readable report does not defer")
	testing.expect(t, !installed_unknown_removal_history_deferred(.Failed, true, true, true, "", 4242, "foo"),
		"failed child uses recovery path")
	testing.expect(t, !installed_unknown_removal_history_deferred(.Installed, true, true, true, "", 0, "foo"),
		"no child pid cannot queue")
	testing.expect(t, installed_unknown_removal_history_deferred(.Installed, true, true, true, "", 4242, "tap/foo"),
		"qualified name defers like bare")
}

// Exit-9 batch end, end to end at the queue seam: the child
// committed a forced replacement, every report write failed
// (empty report), and its durable payload carries the removal
// facts with both history events pending. The parent queues with
// no removal facts of its own; queueing must preserve the
// payload's facts and pending flags (not settle Install ahead of
// the unnamed Uninstall), and the deferred consumer then records
// Uninstall before Install, exactly once.
@(test)
test_installed_unknown_removal_queue_preserves_payload_history :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-unknown-removal-*")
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
	sync.mutex_lock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		destroy_deferred_entry(&entry)
	}
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	defer {
		sync.mutex_lock(&deferred_install_reap_mu)
		for &entry in deferred_install_reaps {
			destroy_deferred_entry(&entry)
		}
		deferred_install_reaps = nil
		sync.mutex_unlock(&deferred_install_reap_mu)
	}

	keg := fmt.tprintf("%s/Cellar/foo/1.0", base)
	_ = os.make_directory_all(keg, os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg), "{\"source\":\"ubrew\"}")
	report_path := fmt.tprintf("%s/report", base)
	_ = os.write_entire_file_from_string(report_path, "")
	child := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		old_version = "0.9",
		force = true,
		attempt_mutated = false,
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		snapshot_old_version = "0.9",
		target_committed = true,
		result_file = report_path,
		report_parent_pending = true,
		history_install_pending = true,
		history_uninstall_pending = true,
		removed_version = "0.9",
		removed_ubrew_owned = true,
	}
	testing.expect(t, persist_deferred_recovery(base, child), "persist child payload with removal facts")

	// Parent batch end for exit 9: no corroborated removal facts,
	// both events pending, target committed.
	queue_deferred_recovery(
		4242, "foo", "1.0", "0.9", true, false,
		Keg_Repair_Snapshots{name = "foo", failed_version = "1.0", old_version = "0.9"},
		false, false, true,
		result_file = report_path,
		history_install_pending = true,
		history_uninstall_pending = true,
		removed_version = "",
		removed_ubrew_owned = false,
		attempt_result_file = report_path,
	)
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "queued payload survives batch end (no ack)")
	if loaded_ok {
		testing.expect(t, loaded.history_install_pending && loaded.history_uninstall_pending,
			"both events still pending after queueing")
		testing.expect_value(t, loaded.removed_version, "0.9")
		testing.expect(t, loaded.removed_ubrew_owned, "payload removal ownership preserved")
		destroy_deferred_recovery_payload(&loaded)
	}
	testing.expect(t, !os.exists(history.HISTORY_FILE), "no Install recorded ahead of the unnamed Uninstall")

	testing.expect(t, consume_deferred_recovery("foo"), "deferred consumer settles both events")
	testing.expect(t, os.is_dir(keg), "committed keg preserved")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload retired after settlement")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 2)
	if len(foo_entries) == 2 {
		testing.expect(t, foo_entries[0].action == "uninstall" && foo_entries[0].version == "0.9",
			"recovered Uninstall recorded first")
		testing.expect(t, foo_entries[1].action == "install" && foo_entries[1].version == "1.0",
			"Install recorded after Uninstall")
	}
}

// queue_deferred_recovery's lock ownership: a lock it acquires is
// released when it returns (not leaked), and a caller-owned lock
// (lock_held=true) is never closed by queueing — closing any
// descriptor for the file would drop the caller's fcntl lock.
// fcntl locks are per-process, so exclusion is probed from a
// forked child using only async-signal-safe calls on a path
// prepared before the fork.
@(test)
test_queue_deferred_recovery_lock_ownership :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-queue-lock-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		destroy_deferred_entry(&entry)
	}
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	defer {
		sync.mutex_lock(&deferred_install_reap_mu)
		for &entry in deferred_install_reaps {
			destroy_deferred_entry(&entry)
		}
		deferred_install_reaps = nil
		sync.mutex_unlock(&deferred_install_reap_mu)
	}

	// lock_refused_in_child reports whether a forked child is
	// refused the lock at path (another process — this one —
	// Exit 0 = refused, 1 = acquired, 2 = open failed; ok=false
	// on fork/waitpid failure, abnormal exit, or open failure.
	lock_refused_in_child :: proc(path: string) -> (status: int, ok: bool) {
		path_cstr := strings.clone_to_cstring(path, context.temp_allocator)
		pid := posix.fork()
		if pid < 0 {
			return -1, false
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
			posix._exit(0 if posix.fcntl(child_fd, posix.FCNTL_Cmd.SETLK, &fl) != 0 else 1)
		}
		wstatus: c.int
		if posix.waitpid(pid, &wstatus, nil) != pid || !posix.WIFEXITED(wstatus) {
			return -1, false
		}
		code := int(posix.WEXITSTATUS(wstatus))
		if code == 2 {
			return code, false
		}
		return code, true
	}

	// Acquired by queueing: released on return.
	queue_deferred_recovery(
		4242, "foo", "1.0", "0.9", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "1.0"},
	)
	foo_status, foo_ok := lock_refused_in_child(formula_lock_path("foo"))
	testing.expect(t, foo_ok && foo_status == 1,
		"queue-acquired formula lock released on return")

	// Caller-owned: queueing must not close the caller's lock.
	lock_fd, lock_acquired, lock_ok := try_acquire_formula_lock("bar")
	testing.expect(t, lock_ok && lock_acquired, "caller formula lock acquired")
	if !lock_acquired do return
	defer posix.close(lock_fd)
	queue_deferred_recovery(
		4243, "bar", "1.0", "0.9", false, true,
		Keg_Repair_Snapshots{name = "bar", failed_version = "1.0"},
		lock_held = true,
	)
	bar_status, bar_ok := lock_refused_in_child(formula_lock_path("bar"))
	testing.expect(t, bar_ok && bar_status == 0,
		"caller-owned formula lock still held after queueing")
}

@(test)
test_submit_pending_deferred_history_reports_persistence_failure :: proc(t: ^testing.T) {
	sync.guard(&hist_test_mutex)
	root, old_hist := setup_temp_history("pending-save-failure")
	defer {
		history.HISTORY_FILE = old_hist
		_ = os.remove_all(root)
	}
	_ = os.make_directory_all(history.HISTORY_FILE, os.perm(0o755))
	report := Install_Kernel_Report{
		removed_existing = true,
		removed_ubrew_owned = true,
		removed_version = "0.9",
		prior_version = "0.9",
		committed_version = "1.0",
	}
	install_settled, uninstall_settled := submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{}, "deferred:foo:1:report", false)
	testing.expect(t, !install_settled && !uninstall_settled, "unwritable history leaves both flags unsettled for retention")
	// A target recovery already removed owes no Install, so that
	// decision settles even while the Uninstall cannot persist:
	// retaining install_pending would let the retry (target now
	// absent, removed_target false) record an Install for the
	// deleted keg once the Uninstall succeeds.
	install_settled, uninstall_settled = submit_pending_deferred_history("foo", "1.0", "0.9", true, true, report, true, Marker_Recovery{removed_target = true}, "deferred:foo:1:report", true)
	testing.expect(t, install_settled && !uninstall_settled, "removed target settles unowed Install despite failed Uninstall")
}

@(test)
test_inspection_only_recovery_does_not_persist_retained_target :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Two-pass consumer: a completed forced replacement (old keg and
	// parked backup already gone) whose opt link cannot be inspected
	// on the first pass must not persist target_retained — that flag
	// disables signal-based commitment detection, so the retry would
	// delete the only remaining keg. Once inspection succeeds, the
	// retry proves commitment and preserves it.
	tmp, tmp_err := os.create_temp_file("", "ubrew-inspection-only-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}

	cellar := fmt.tprintf("%s/Cellar/foo", base)
	_ = os.make_directory_all(fmt.tprintf("%s/2.0/bin", cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/bin/foo", cellar), "new")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", cellar), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), "4242\n")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/bin", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(fmt.tprintf("%s/2.0/bin/foo", cellar), fmt.tprintf("%s/prefix/bin/foo", base))
	_ = os.symlink("../../../Cellar/foo/2.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))
	// prefix/opt as a regular file: opt inspection is Unknown.
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/prefix/opt", base), "not a directory")

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "../Cellar/foo/1.0",
		snapshot_old_version = "1.0",
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist payload")
	testing.expect(t, !consume_deferred_recovery("foo"), "opt inspection failure retains consume")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/2.0", cellar)), "target untouched by inspection-only pass")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "payload retained")
	if loaded_ok {
		testing.expect(t, !loaded.target_retained, "inspection-only failure must not persist target_retained")
		destroy_deferred_recovery_payload(&loaded)
	}

	// Inspection succeeds on retry: commitment is proven and the
	// completed replacement is preserved, payload consumed.
	_ = os.remove(fmt.tprintf("%s/prefix/opt", base))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.symlink(fmt.tprintf("%s/2.0", cellar), fmt.tprintf("%s/prefix/opt/foo", base))
	testing.expect(t, consume_deferred_recovery("foo"), "retry completes")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/2.0", cellar)), "completed replacement preserved")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed")
}

@(test)
test_consume_signal_committed_persists_commitment_before_marker_drop :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Child died after linking: payload target_committed=false,
	// owned marker survives, receipt/record/opt prove commitment.
	// Recovery must persist that inferred commitment before
	// dropping the marker; if the pending Install history then
	// fails to write, the retained payload must carry
	// target_committed=true or the retry (healthy target, no
	// marker) takes the superseded branch and settles the Install
	// as not owed. A failed commitment persist retains the marker.
	tmp, tmp_err := os.create_temp_file("", "ubrew-signal-committed-*")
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

	// Healthy committed 2.0 selection over old 1.0, owned marker.
	setup :: proc(base, name, pid_text: string) {
		cellar := fmt.tprintf("%s/Cellar/%s", base, name)
		_ = os.make_directory_all(fmt.tprintf("%s/1.0", cellar), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/2.0", cellar), os.perm(0o755))
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", cellar), "{}")
		_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), pid_text)
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
		_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
		_ = os.symlink(fmt.tprintf("%s/2.0", cellar), fmt.tprintf("%s/prefix/opt/%s", base, name))
		_ = os.symlink(fmt.tprintf("../../../Cellar/%s/2.0", name), fmt.tprintf("%s/prefix/var/homebrew/linked/%s", base, name))
	}
	payload_for :: proc(base, name: string, pid: i64, history_pending: bool) -> Deferred_Recovery_Payload {
		return Deferred_Recovery_Payload{
			pid = pid,
			name = name,
			version = "2.0",
			old_version = "1.0",
			attempt_mutated = true,
			snapshot_name = name,
			snapshot_failed_version = "2.0",
			snapshot_old_linked_version = "1.0",
			snapshot_old_prefix_opt = fmt.tprintf("../Cellar/%s/1.0", name),
			snapshot_old_hb_opt = fmt.tprintf("../Cellar/%s/1.0", name),
			snapshot_old_version = "1.0",
			target_committed = false,
			result_file = fmt.tprintf("%s/%s-report", base, name),
			report_parent_pending = true,
			history_install_pending = history_pending,
		}
	}

	// History unwritable (a directory at HISTORY_FILE, root-proof):
	// first consume proves commitment, drops the marker, fails the
	// Install write, and retains the payload.
	setup(base, "foo", "4242\n")
	testing.expect(t, persist_deferred_recovery(base, payload_for(base, "foo", 4242, true)), "persist foo payload")
	_ = os.make_directory_all(fmt.tprintf("%s/db", base), os.perm(0o755))
	_ = os.make_directory_all(history.HISTORY_FILE, os.perm(0o755))
	testing.expect(t, !consume_deferred_recovery("foo"), "history failure retains consume")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/foo/.ubrew_target_2.0.active", base)), "marker dropped after commitment persisted")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/foo/2.0", base)), "committed keg preserved")
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && loaded.target_committed, "retained payload carries inferred commitment")
	testing.expect(t, loaded_ok && loaded.history_install_pending, "Install still pending after history failure")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}

	// Retry with history writable: healthy target, no marker, so
	// the superseded branch settles from the persisted commitment
	// and records the completed Install exactly once.
	_ = os.remove(history.HISTORY_FILE)
	testing.expect(t, consume_deferred_recovery("foo"), "retry consume completes")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload consumed on retry")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 1)
	if len(foo_entries) == 1 {
		testing.expect(t, foo_entries[0].action == "upgrade" && foo_entries[0].version == "2.0", "completed Upgrade recorded on retry")
	}

	// Commitment persist itself fails (the write-failure seam,
	// as in the retained-evidence gate fixture): the marker and
	// payload stay for retry instead of dropping the only
	// commitment proof.
	setup(base, "bar", "4243\n")
	testing.expect(t, persist_deferred_recovery(base, payload_for(base, "bar", 4243, false)), "persist bar payload")
	defer deferred_recovery_persist_fail_next = 0
	deferred_recovery_persist_fail_next = 1
	testing.expect(t, !consume_deferred_recovery("bar"), "commitment persist failure retains consume")
	testing.expect(t, os.exists(fmt.tprintf("%s/Cellar/bar/.ubrew_target_2.0.active", base)), "marker retained when commitment persist fails")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/bar/2.0", base)), "committed keg retained")
	testing.expect(t, os.exists(deferred_recovery_path(base, "bar", 4243)), "payload retained")
	testing.expect(t, consume_deferred_recovery("bar"), "retry completes once commitment persists")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Cellar/bar/.ubrew_target_2.0.active", base)), "marker dropped on retry")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/Cellar/bar/2.0", base)), "committed keg preserved on retry")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "bar", 4243)), "payload consumed on retry")
}

@(test)
test_drain_recycled_pid_newer_payload_untouched :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Reset the global queue (see the drain-superseded test).
	sync.mutex_lock(&deferred_install_reap_mu)
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	// An old queued entry (no retained report) outlives its child;
	// a newer attempt of the same formula at the same recycled PID
	// has published its own payload and left an incomplete target.
	// Drain must validate attempt identity before merging: merging
	// the newer payload would adopt its snapshot/flags under the
	// old target version, PID-keyed recovery could touch its
	// markers, and payload deletion would retire its recovery.
	// Only the old entry's own pending history settles.
	tmp, tmp_err := os.create_temp_file("", "ubrew-drain-recycled-pid-*")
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

	// Old attempt committed foo 1.0; queue its recovery with a
	// pending Install and an attempt report that is not retained.
	foo_cellar := fmt.tprintf("%s/Cellar/foo", base)
	_ = os.make_directory_all(fmt.tprintf("%s/1.0", foo_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/1.0/INSTALL_RECEIPT.json", foo_cellar), "{}")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	old_report := fmt.tprintf("%s/report-old", base)
	queue_deferred_recovery(
		4242, "foo", "1.0", "", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "1.0"},
		target_committed = true,
		history_install_pending = true,
		attempt_result_file = old_report,
	)
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && loaded.result_file == old_report && loaded.report_parent_pending,
		"queued payload carries attempt identity without a retained report")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	// The old selection is healthy by drain time.
	_ = os.symlink(fmt.tprintf("%s/1.0", foo_cellar), fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/1.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))

	// Competitor consumed the old recovery; a newer attempt at the
	// recycled PID targets 2.0, leaves it incomplete with its
	// marker, and publishes its own payload and supplement.
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", foo_cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", foo_cellar), "{}")
	newer_marker := fmt.tprintf("%s/.ubrew_target_2.0.active", foo_cellar)
	_ = os.write_entire_file_from_string(newer_marker, "4242\n")
	newer_payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "../Cellar/foo/1.0",
		snapshot_old_version = "1.0",
		target_retained = true,
		result_file = fmt.tprintf("%s/report-new", base),
		report_parent_pending = true,
		history_install_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, newer_payload), "persist newer payload")
	testing.expect(t, persist_deferred_supplement(base, newer_payload), "persist newer supplement")

	// Payload deletion is identity-checked too: neither the old
	// entry nor an unidentified entry may delete the newer record.
	remove_deferred_recovery_file_if_owned(base, Deferred_Install_Reap{
		pid = 4242, name = "foo", attempt_result_file = old_report,
	})
	testing.expect(t, os.exists(deferred_recovery_path(base, "foo", 4242)), "mismatched entry cannot delete newer payload")
	remove_deferred_recovery_file_if_owned(base, Deferred_Install_Reap{pid = 4242, name = "foo"})
	testing.expect(t, os.exists(deferred_recovery_path(base, "foo", 4242)), "unidentified entry cannot delete identified payload")

	drain_deferred_install_reaps()
	testing.expect(t, os.is_dir(fmt.tprintf("%s/2.0", foo_cellar)), "newer incomplete target untouched by old drain")
	testing.expect(t, os.exists(newer_marker), "newer marker untouched by old drain")
	loaded, loaded_ok, _ = load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok && loaded.version == "2.0" && loaded.target_retained,
		"newer payload neither merged over nor deleted")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	supplements, supplement_read_failed := load_deferred_supplements(base, "foo", 4242)
	testing.expect(t, !supplement_read_failed && len(supplements) == 1, "newer supplement left for its own consumer")
	destroy_deferred_supplements(&supplements)
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 1)
	if len(foo_entries) == 1 {
		testing.expect(t, foo_entries[0].action == "install" && foo_entries[0].version == "1.0",
			"old entry's own Install settled, newer attempt's not adopted")
	}

	// The newer attempt's own consumer still recovers it: the
	// incomplete 2.0 target is removed, 1.0 stays selected, and no
	// Install for the removed target is recorded.
	testing.expect(t, consume_deferred_recovery("foo"), "newer payload consumes")
	testing.expect(t, !os.exists(fmt.tprintf("%s/2.0", foo_cellar)), "newer incomplete target removed by its consumer")
	testing.expect(t, !os.exists(newer_marker), "newer marker consumed")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/1.0", foo_cellar)), "old keg remains selected")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "newer payload consumed")
	names2, entries2 := history.load(context.allocator)
	defer history.destroy(&names2, &entries2)
	testing.expect_value(t, len(entries2["foo"]), 1)
}

@(test)
test_consume_competitor_first_retained_marker_records_install :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	// Standalone attempt completed but both final payload writes
	// failed: the surviving payload is the pre-mutation one
	// (target_committed=false, both history flags pending, no
	// result report), and the kernel retained its owned target
	// marker as completion evidence. A competing consumer taking
	// the lock before the attempt's acknowledgement must record
	// the Install (and the owed Uninstall) exactly once from
	// that evidence instead of settling it as not owed.
	tmp, tmp_err := os.create_temp_file("", "ubrew-competitor-first-")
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
	_ = os.make_directory_all(fmt.tprintf("%s/db", base), os.perm(0o755))

	cellar := fmt.tprintf("%s/Cellar/foo", base)
	_ = os.make_directory_all(fmt.tprintf("%s/2.0", cellar), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/2.0/INSTALL_RECEIPT.json", cellar), "{}")
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar), "4242\n")
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/opt", base), os.perm(0o755))
	_ = os.make_directory_all(fmt.tprintf("%s/prefix/var/homebrew/linked", base), os.perm(0o755))
	_ = os.symlink(fmt.tprintf("%s/2.0", cellar), fmt.tprintf("%s/prefix/opt/foo", base))
	_ = os.symlink("../../../Cellar/foo/2.0", fmt.tprintf("%s/prefix/var/homebrew/linked/foo", base))

	payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "2.0",
		old_version = "1.0",
		attempt_mutated = true,
		snapshot_name = "foo",
		snapshot_failed_version = "2.0",
		snapshot_old_linked_version = "1.0",
		snapshot_old_prefix_opt = "../Cellar/foo/1.0",
		snapshot_old_hb_opt = "../Cellar/foo/1.0",
		snapshot_old_version = "1.0",
		target_committed = false,
		history_event_id = "deferred:foo:4242:attempt-1",
		history_install_pending = true,
		history_uninstall_pending = true,
		removed_version = "1.0",
		removed_ubrew_owned = true,
	}
	testing.expect(t, persist_deferred_recovery(base, payload), "persist standalone payload")

	// Competitor-first: plain consume, no in-memory commitment.
	testing.expect(t, consume_deferred_recovery("foo"), "competitor consume completes")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "foo", 4242)), "payload retired")
	testing.expect(t, !os.exists(fmt.tprintf("%s/.ubrew_target_2.0.active", cellar)), "marker dropped")
	testing.expect(t, os.is_dir(fmt.tprintf("%s/2.0", cellar)), "committed keg preserved")

	// The original acknowledgement afterwards is a no-op: the
	// events land exactly once, Uninstall before Install.
	testing.expect(t, consume_deferred_recovery("foo", "2.0", "deferred:foo:4242:attempt-1"), "ack consume no-ops")
	names, entries := history.load(context.allocator)
	defer history.destroy(&names, &entries)
	foo_entries := entries["foo"]
	testing.expect_value(t, len(foo_entries), 2)
	if len(foo_entries) == 2 {
		testing.expect(t, foo_entries[0].action == "uninstall" && foo_entries[0].version == "1.0", "Uninstall recorded first")
		testing.expect(t, foo_entries[1].action == "install" && foo_entries[1].version == "2.0", "Install recorded second")
	}
}

@(test)
test_deferred_recovery_key_collision_legacy_records :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	// org/repo/foo and org_repo_foo shared one flattened record
	// path: the later install read the earlier formula's record,
	// rejected it, and deleted it. New records key unambiguously;
	// a legacy flattened record is still found by its own
	// formula and skipped (never deleted) by the colliding one.
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-collision-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	legacy_payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "org/repo/foo",
		version = "2.0",
		history_install_pending = true,
	}
	// Seed the legacy flattened spelling directly.
	legacy_path := fmt.tprintf("%s/db/deferred-recovery/org_repo_foo-4242.json", base)
	testing.expect(t, persist_payload_to_path(legacy_path, legacy_payload), "seed legacy payload")
	legacy_supplement := fmt.tprintf("%s/db/deferred-recovery/org_repo_foo-4242.supplement-4243-1.json", base)
	testing.expect(t, persist_payload_to_path(legacy_supplement, legacy_payload), "seed legacy supplement")

	// Own formula finds it; the colliding formula's loaders skip
	// it without deleting it.
	own_candidates, own_ok := deferred_recovery_candidate_paths(base, "org/repo/foo")
	testing.expect(t, own_ok && len(own_candidates) == 1, "own formula scans legacy record")
	other_candidates, other_ok := deferred_recovery_candidate_paths(base, "org_repo_foo")
	testing.expect(t, other_ok && len(other_candidates) == 1, "colliding formula scan reaches legacy record")
	_, load_ok, _, foreign_record := load_deferred_recovery_ex(legacy_path, "org_repo_foo")
	testing.expect(t, !load_ok && foreign_record, "legacy record is foreign to colliding formula")
	supplements, supplement_failed := load_deferred_supplements(base, "org_repo_foo", 0)
	testing.expect(t, !supplement_failed && len(supplements) == 0, "foreign supplement skipped")
	destroy_deferred_supplements(&supplements)
	testing.expect(t, os.exists(legacy_path), "foreign main record not deleted")
	testing.expect(t, os.exists(legacy_supplement), "foreign supplement not deleted")

	// New writes for the colliding formula use its own key and
	// leave the legacy record intact; removal likewise.
	other_payload := legacy_payload
	other_payload.name = "org_repo_foo"
	testing.expect(t, persist_deferred_recovery(base, other_payload), "persist colliding formula payload")
	testing.expect(t, os.exists(legacy_path), "legacy record survives colliding persist")
	testing.expect(t, deferred_recovery_path(base, "org_repo_foo", 4242) != legacy_path, "colliding formula keys its own path")
	remove_deferred_recovery_file(base, "org_repo_foo", 4242)
	testing.expect(t, os.exists(legacy_path), "legacy record survives colliding removal")
	testing.expect(t, !os.exists(deferred_recovery_path(base, "org_repo_foo", 4242)), "colliding record removed")

	// The owning formula still resolves, loads, and retires it.
	testing.expect_value(t, deferred_recovery_path(base, "org/repo/foo", 4242), legacy_path)
	loaded, loaded_ok, _ := load_deferred_recovery(legacy_path, "org/repo/foo")
	testing.expect(t, loaded_ok, "legacy record loads for its own formula")
	if loaded_ok {
		destroy_deferred_recovery_payload(&loaded)
	}
	remove_deferred_recovery_file(base, "org/repo/foo", 4242)
	testing.expect(t, !os.exists(legacy_path), "own legacy record retired")
}

@(test)
test_deferred_recovery_main_exists_foreign_and_unreadable :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	// Orphan supplements settle only when no main payload for
	// the attempt remains, so this check must apply the same
	// own-versus-foreign validation to both key spellings and
	// fail closed on an unreadable record: a foreign legacy
	// record at the current-key path (org_2frepo_2ffoo is both
	// org/repo/foo's current key and that formula's legacy
	// spelling) must not retain the supplement, and a legacy
	// record whose stat/read fails must not read as absent.
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-main-exists-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))
	dir := fmt.tprintf("%s/db/deferred-recovery", base)

	// Absent under both spellings.
	testing.expect(t, !deferred_recovery_main_exists(base, "org/repo/foo", 4242), "no main payload")

	// Foreign legacy record at the current-key path: not this
	// formula's main payload, but it is its owner's (found via
	// the owner's legacy spelling).
	foreign_payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "org_2frepo_2ffoo",
		version = "2.0",
		history_install_pending = true,
	}
	current_path := fmt.tprintf("%s/org_2frepo_2ffoo-4242.json", dir)
	testing.expect(t, persist_payload_to_path(current_path, foreign_payload), "seed foreign record at current-key path")
	testing.expect(t, !deferred_recovery_main_exists(base, "org/repo/foo", 4242), "foreign record at current-key path does not count")
	testing.expect(t, deferred_recovery_main_exists(base, "org_2frepo_2ffoo", 4242), "foreign record counts for its owner")

	// This formula's own legacy record still counts despite
	// the foreign record at the current-key path, and the
	// successful load behind the check frees its payload.
	own_payload := foreign_payload
	own_payload.name = "org/repo/foo"
	legacy_path := fmt.tprintf("%s/org_repo_foo-4242.json", dir)
	testing.expect(t, persist_payload_to_path(legacy_path, own_payload), "seed own legacy record")
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	backing := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	own_exists := deferred_recovery_main_exists(base, "org/repo/foo", 4242)
	context.allocator = backing
	testing.expect(t, own_exists, "own legacy record counts past foreign current-key record")
	testing.expect_value(t, len(track.allocation_map), 0)
	mem.tracking_allocator_destroy(&track)
	_ = os.remove(legacy_path)
	_ = os.remove(current_path)

	// An invalid (torn) record at the current-key path counts:
	// it may be this formula's, so supplements stay retained.
	testing.expect(t, os.write_entire_file_from_string(current_path, "{torn") == nil, "seed torn current-key record")
	testing.expect(t, deferred_recovery_main_exists(base, "org/repo/foo", 4242), "torn current-key record counts")
	_ = os.remove(current_path)

	// A legacy record that cannot be stat'ed or read (symlink
	// loop: ELOOP, not Not_Exist) counts as present instead of
	// letting the orphan supplement settle without it.
	testing.expect(t, os.symlink("org_repo_foo-4242.json", legacy_path) == nil, "seed unreadable legacy record")
	testing.expect(t, !os.exists(legacy_path), "stat fails on the legacy symlink loop")
	testing.expect(t, deferred_recovery_main_exists(base, "org/repo/foo", 4242), "unreadable legacy record counts as present")
}

// org/repo/foo's current key (org_2frepo_2ffoo) is the plain
// name of a distinct formula: its pending record at the same
// recycled PID must never be replaced by org/repo/foo's write.
// The new record goes to the alternate namespace, which the
// candidate scan and path derivation both read, and updates
// stay there.
@(test)
test_deferred_recovery_foreign_record_not_replaced :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-foreign-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	_ = os.make_directory_all(base, os.perm(0o755))

	foreign_payload := Deferred_Recovery_Payload{
		pid = 4242,
		name = "org_2frepo_2ffoo",
		version = "1.0",
		snapshot_name = "org_2frepo_2ffoo",
		history_install_pending = true,
	}
	// Seed the foreign record directly at the colliding
	// legacy/current-key path: persisting it through
	// persist_deferred_recovery would encode its underscores
	// (org_5f2frepo_5f2ffoo) and never collide.
	foreign_path := fmt.tprintf("%s/org_2frepo_2ffoo-4242.json", deferred_recovery_dir(base))
	_ = os.make_directory_all(deferred_recovery_dir(base), os.perm(0o755))
	testing.expect(t, persist_payload_to_path(foreign_path, foreign_payload), "seed foreign record at colliding path")

	own := Deferred_Recovery_Payload{
		pid = 4242,
		name = "org/repo/foo",
		version = "2.0",
		snapshot_name = "org/repo/foo",
		history_install_pending = true,
	}
	testing.expect(t, persist_deferred_recovery(base, own), "persist colliding formula payload")
	kept, kept_ok, _ := load_deferred_recovery(foreign_path, "org_2frepo_2ffoo")
	testing.expect(t, kept_ok, "foreign record still loads")
	if kept_ok {
		defer destroy_deferred_recovery_payload(&kept)
		testing.expect_value(t, kept.version, "1.0")
	}
	own_path := deferred_recovery_path(base, "org/repo/foo", 4242)
	testing.expect_value(t, own_path, fmt.tprintf("%s/~v2~org_2frepo_2ffoo-4242.json", deferred_recovery_dir(base)))
	loaded, loaded_ok, _ := load_deferred_recovery(own_path, "org/repo/foo")
	testing.expect(t, loaded_ok, "own record loads from alternate namespace")
	if loaded_ok {
		defer destroy_deferred_recovery_payload(&loaded)
		testing.expect_value(t, loaded.version, "2.0")
	}
	candidates, scan_ok := deferred_recovery_candidate_paths(base, "org/repo/foo")
	testing.expect(t, scan_ok, "candidate scan succeeds")
	found_own := false
	for candidate in candidates {
		if candidate == own_path {
			found_own = true
		}
	}
	testing.expect(t, found_own, "candidate scan finds alternate-namespace record")
	testing.expect(t, deferred_recovery_main_exists(base, "org/repo/foo", 4242), "main exists sees alternate record")
	// Updates stay in the alternate namespace.
	own.version = "3.0"
	testing.expect(t, persist_deferred_recovery(base, own), "update own payload")
	testing.expect_value(t, deferred_recovery_path(base, "org/repo/foo", 4242), own_path)
	kept2, kept2_ok, _ := load_deferred_recovery(foreign_path, "org_2frepo_2ffoo")
	testing.expect(t, kept2_ok, "foreign record survives update")
	if kept2_ok {
		defer destroy_deferred_recovery_payload(&kept2)
		testing.expect_value(t, kept2.version, "1.0")
	}
}

// An unreadable record at the legacy or current path is
// inconclusive, not absent: path derivation returns that
// record (so readers see read_failed and retain recovery
// instead of losing its evidence) and a replacing persist
// refuses rather than overwriting a record that may belong
// to the colliding formula.
@(test)
test_deferred_recovery_unreadable_record_inconclusive :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-deferred-unreadable-*")
	testing.expect(t, tmp_err == nil, "create temp file")
	if tmp_err != nil do return
	base := strings.clone(os.name(tmp), context.allocator)
	defer delete(base, context.allocator)
	defer os.remove_all(base)
	_ = os.close(tmp)
	_ = os.remove(base)
	dir := deferred_recovery_dir(base)
	_ = os.make_directory_all(dir, os.perm(0o755))
	own := Deferred_Recovery_Payload{
		pid = 4242,
		name = "org/repo/foo",
		version = "2.0",
		snapshot_name = "org/repo/foo",
		history_install_pending = true,
	}

	// Unreadable legacy record (symlink loop: ELOOP).
	legacy_path := fmt.tprintf("%s/org_repo_foo-4242.json", dir)
	testing.expect(t, os.symlink("org_repo_foo-4242.json", legacy_path) == nil, "seed unreadable legacy record")
	path, inconclusive := deferred_recovery_path_ex(base, "org/repo/foo", 4242)
	testing.expect(t, inconclusive, "unreadable legacy record is inconclusive")
	testing.expect_value(t, path, legacy_path)
	testing.expect(t, !persist_deferred_recovery(base, own), "persist refuses over unreadable legacy record")
	_, _, read_failed := load_deferred_recovery(path, "org/repo/foo")
	testing.expect(t, read_failed, "reader sees the unreadable legacy record")
	_ = os.remove(legacy_path)

	// Unreadable record at the current-key path, which the
	// colliding formula org_2frepo_2ffoo may own.
	current_path := fmt.tprintf("%s/org_2frepo_2ffoo-4242.json", dir)
	testing.expect(t, os.symlink("org_2frepo_2ffoo-4242.json", current_path) == nil, "seed unreadable current-key record")
	path, inconclusive = deferred_recovery_path_ex(base, "org/repo/foo", 4242)
	testing.expect(t, inconclusive, "unreadable current-key record is inconclusive")
	testing.expect_value(t, path, current_path)
	testing.expect(t, !persist_deferred_recovery(base, own), "persist refuses over unreadable current-key record")
	// The no-replace writer cannot overwrite it either: it
	// reports the occupied path as existed, so evidence goes
	// to a supplement instead of replacing the record.
	persisted, existed := persist_deferred_recovery_no_replace_existed(base, own)
	testing.expect(t, persisted && existed, "no-replace persist reports occupied unreadable path")
}

// Removal-fact merges prefer the pair naming the prior
// version: an early report naming foreign version 1 must not
// overwrite or outrank the durable payload's prior version 2
// (owned), or history records Upgrade 2 -> 3 instead of
// Uninstall 2 before Install 3.
@(test)
test_merge_removed_facts_prior_preference :: proc(t: ^testing.T) {
	version, owned, removed_prior := merge_removed_facts("1", false, false, "2", true, false, "2")
	testing.expect_value(t, version, "2")
	testing.expect(t, owned && removed_prior, "ownership stays paired with the winning version")
	version, owned, removed_prior = merge_removed_facts("2", true, false, "1", false, false, "2")
	testing.expect_value(t, version, "2")
	testing.expect(t, owned, "prior pair already current stands")
	version, owned, removed_prior = merge_removed_facts("", false, false, "1", false, false, "2")
	testing.expect_value(t, version, "1")
	testing.expect(t, !owned, "empty current takes candidate pair")
	version, owned, removed_prior = merge_removed_facts("1", false, false, "", false, false, "2")
	testing.expect_value(t, version, "1")
	// Supplement merge applies the same preference.
	dst := Deferred_Recovery_Payload{
		name = strings.clone("foo", context.allocator),
		old_version = strings.clone("2", context.allocator),
		removed_version = strings.clone("1", context.allocator),
	}
	defer destroy_deferred_recovery_payload(&dst)
	src := Deferred_Recovery_Payload{
		name = "foo", old_version = "2",
		removed_version = "2", removed_ubrew_owned = true,
	}
	merge_deferred_supplement(&dst, src)
	testing.expect_value(t, dst.removed_version, "2")
	testing.expect(t, dst.removed_ubrew_owned, "supplement prior pair wins in merge")
}

// A temporarily unreadable alternate record is not absent:
// the path probe must keep the attempt on the alternate path
// instead of splitting it across alt and current.
@(test)
test_deferred_recovery_unreadable_alt_kept :: proc(t: ^testing.T) {
	base := fmt.tprintf("/tmp/ubrew-deferred-alt-unreadable-%d", os.get_pid())
	_ = os.remove_all(base)
	defer os.remove_all(base)
	testing.expect(t, os.make_directory_all(deferred_recovery_dir(base), os.perm(0o755)) == nil, "create recovery dir")
	alt := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(base),
		deferred_recovery_alt_key("org/repo/foo", 239), 4242)
	// A directory at the record path stands in for an
	// unreadable record (root-proof read failure).
	testing.expect(t, os.make_directory(alt, os.perm(0o755)) == nil, "plant unreadable alt record")
	testing.expect_value(t, deferred_recovery_path(base, "org/repo/foo", 4242), alt)
}

// A pending standalone payload with no recorded report at a
// PID a later supervised child reuses, for a different
// version, is that earlier attempt's obligation: queueing the
// child must not merge its version into the earlier payload's
// commitment/event identity (recording a version never
// installed under the earlier event), nor inherit that
// identity. The child queues beside it as a supplement.
@(test)
test_queue_deferred_recovery_foreign_standalone_payload :: proc(t: ^testing.T) {
	sync.guard(&installer_globals_test_mutex)
	sync.guard(&hist_test_mutex)
	tmp, tmp_err := os.create_temp_file("", "ubrew-foreign-standalone-*")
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
	installer.CELLAR_DIR = fmt.tprintf("%s/Cellar", base)
	installer.PREFIX = fmt.tprintf("%s/prefix", base)
	installer.HOMEBREW_PREFIX = installer.PREFIX
	defer {
		installer.UBREW_ROOT = old_root
		installer.CELLAR_DIR = old_cellar
		installer.PREFIX = old_prefix
		installer.HOMEBREW_PREFIX = old_hb_prefix
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		destroy_deferred_entry(&entry)
	}
	deferred_install_reaps = nil
	sync.mutex_unlock(&deferred_install_reap_mu)
	defer {
		sync.mutex_lock(&deferred_install_reap_mu)
		for &entry in deferred_install_reaps {
			destroy_deferred_entry(&entry)
		}
		deferred_install_reaps = nil
		sync.mutex_unlock(&deferred_install_reap_mu)
	}

	standalone := Deferred_Recovery_Payload{
		pid = 4242,
		name = "foo",
		version = "1.0",
		snapshot_name = "foo",
		snapshot_failed_version = "1.0",
		target_committed = true,
		history_install_pending = true,
		history_event_id = "deferred:foo:4242:standalone-1",
	}
	testing.expect(t, persist_deferred_recovery(base, standalone), "persist standalone payload")
	queue_deferred_recovery(
		4242, "foo", "2.0", "1.0", false, true,
		Keg_Repair_Snapshots{name = "foo", failed_version = "2.0"},
		history_install_pending = true,
		attempt_result_file = fmt.tprintf("%s/ubrew_inst_result_child", base),
	)
	loaded, loaded_ok, _ := load_deferred_recovery(deferred_recovery_path(base, "foo", 4242), "foo")
	testing.expect(t, loaded_ok, "standalone payload still loads")
	if loaded_ok {
		testing.expect_value(t, loaded.version, "1.0")
		testing.expect_value(t, loaded.history_event_id, "deferred:foo:4242:standalone-1")
		testing.expect(t, loaded.target_committed, "standalone commitment retained")
		destroy_deferred_recovery_payload(&loaded)
	}
	supplements, supplement_read_failed := load_deferred_supplements(base, "foo", 4242)
	defer destroy_deferred_supplements(&supplements)
	testing.expect(t, !supplement_read_failed, "supplements readable")
	testing.expect_value(t, len(supplements), 1)
	if len(supplements) == 1 {
		child := supplements[0].payload
		testing.expect_value(t, child.version, "2.0")
		testing.expect(t, !child.target_committed, "child does not inherit standalone commitment")
		testing.expect(t, child.history_event_id != "deferred:foo:4242:standalone-1",
			"child does not inherit standalone event identity")
		testing.expect(t, deferred_supplement_identity_mismatch(child, standalone),
			"child supplement is a different attempt than standalone payload")
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	testing.expect_value(t, len(deferred_install_reaps), 1)
	if len(deferred_install_reaps) == 1 {
		testing.expect_value(t, deferred_install_reaps[0].version, "2.0")
		testing.expect(t, deferred_install_reaps[0].history_event_id != "deferred:foo:4242:standalone-1",
			"queued entry does not inherit standalone event identity")
	}
	sync.mutex_unlock(&deferred_install_reap_mu)
}

// A standalone attempt reusing a PID has an empty result_file
// but a unique history_event_id: identity comparison must
// reject it for the expected supervised attempt even at the
// same version, while the expected attempt's own payload
// (derived identity) and legacy identity-less payloads pass.
@(test)
test_deferred_attempt_event_identity_mismatch :: proc(t: ^testing.T) {
	expected_file := "/tmp/ubrew-result-abc.json"
	standalone := Deferred_Recovery_Payload{
		name = "foo", pid = 4242, version = "1.0",
		result_file = "", history_event_id = "deferred:foo:4242:attempt-123-1",
		target_committed = true,
	}
	testing.expect(t, deferred_attempt_identity_mismatch(standalone, "foo", 4242, expected_file),
		"standalone payload at recycled PID is a different attempt")
	own := Deferred_Recovery_Payload{
		name = "foo", pid = 4242, version = "1.0",
		result_file = expected_file,
		history_event_id = deferred_history_event_id("foo", 4242, expected_file),
	}
	testing.expect(t, !deferred_attempt_identity_mismatch(own, "foo", 4242, expected_file),
		"own payload matches derived identity")
	legacy := Deferred_Recovery_Payload{name = "foo", pid = 4242, version = "1.0"}
	testing.expect(t, !deferred_attempt_identity_mismatch(legacy, "foo", 4242, expected_file),
		"identity-less legacy payload is unknown, not mismatch")
	entry := Deferred_Install_Reap{name = "foo", pid = 4242, attempt_result_file = expected_file}
	testing.expect(t, deferred_payload_identity_mismatch(standalone, entry),
		"drain entry derives expected identity from attempt report")
	testing.expect(t, !deferred_payload_identity_mismatch(own, entry),
		"drain entry accepts own payload")
}
