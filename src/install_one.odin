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
import "core:sys/posix"
import "api"
import "history"
import "installer"

// Exit contract for `__install-one` (and, later, for parent supervision):
//   0 — installed (parent records Install/Upgrade via its History_Writer)
//   2 — no-op, already installed (parent records nothing)
//   1 — failure: resolve error, install failure, bad usage
//   3 — result report write failed after a failed install, no completed removal
//   4 — result report write failed after a failed install and completed removal
//   5 — result report write failed after a successful install, no completed removal
//   6 — result report write failed after a successful install and completed removal
//   7 — result report write failed after a no-op
//   8 — result report write failed after a failed install and completed
//       removal of a ubrew-owned keg
//   9 — result report write failed after a successful install and
//       completed removal of a ubrew-owned keg
// Codes 4/6 are the same removals of a keg ubrew did not own: ownership
// rides the exit status because the report file that normally carries
// it is exactly what failed to write.
INSTALL_ONE_OK   :: 0
INSTALL_ONE_FAIL :: 1
INSTALL_ONE_NOOP :: 2
INSTALL_ONE_REPORT_FAILED :: 3
INSTALL_ONE_REPORT_FAILED_REMOVED :: 4
INSTALL_ONE_REPORT_FAILED_INSTALLED :: 5
INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED :: 6
INSTALL_ONE_REPORT_FAILED_NOOP :: 7
INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED :: 8
INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED :: 9

// Install_Kernel_Report carries facts about what the kernel actually changed
// (as opposed to the install outcome): whether a pre-existing installed keg
// was removed, and whether parked backups were rolled back on failure.
Install_Kernel_Report :: struct {
	removed_existing: bool,
	rollback:         bool,
	// removed_ubrew_owned: the keg named by removed_version was
	// ubrew-owned, captured before deletion; removal history records
	// Uninstall only then.
	removed_ubrew_owned: bool,
	// removed_version: the specific keg version whose removal
	// completed, preferring a ubrew-owned removal (it owes an
	// Uninstall) and otherwise the prior version. removed_existing alone does not prove
	// the prior version is gone — a forced source install can remove
	// an older keg while retaining the prior one — so history must
	// name this version for Uninstall and use it (not the broad flag)
	// for the Install/Upgrade decision. "" when unknown (legacy
	// report, or removal evidence carried only by an exit status).
	removed_version: string,
	// removed_prior: the prior keg's removal completed, tracked
	// separately from removed_version: a foreign prior removal
	// must not overwrite an owned older removal in the single
	// removed_version slot (its Uninstall would be lost), and an
	// owned older removal must not hide that the prior is gone
	// (the Install/Upgrade decision). Mirrors the deferred
	// payload's removed_prior.
	removed_prior: bool,
	// prior_version: version installed when the child started (after
	// dependency wait), authoritative for parent history decisions.
	prior_version: string,
	// committed_version: target version the kernel committed, persisted
	// to result_file before the kernel returns (and before its target
	// marker is removed), so a child killed before writing the version
	// report still leaves attempt-owned completion evidence.
	committed_version: string,
	// repair_complete: the kernel's own failed-attempt cleanup
	// finished, including link repair from its lock-time
	// snapshot. The parent must not replay its pre-batch snapshot
	// then: that snapshot predates any selection change (e.g. an
	// unlink) the child already accounted for, and replaying it
	// would reverse that change. False when cleanup was
	// incomplete or the child died before reporting, so parent
	// recovery still runs for killed/incomplete children.
	repair_complete: bool,
	// result_file, when set, is where removal evidence is persisted the
	// moment it becomes true (see mark_removed_existing), so a child killed
	// mid-install still leaves the parent proof of the completed removal.
	result_file: string,
	// version_file, when set, is the post-success version report the
	// parent reads. The kernel writes it early when the committed
	// evidence cannot reach result_file (see
	// persist_committed_evidence), so that report alone still proves
	// the commit if the child is then killed.
	version_file: string,
	// report_write_failed: the early removal evidence could not be
	// persisted to result_file. Before further long-running work the
	// kernel aborts through the removal-aware result path instead of
	// risking a kill that leaves the parent no proof of the removal;
	// after a completed install the outcome is preserved and
	// run_install_one's final write/exit code carries the fact.
	report_write_failed: bool,
	// history_failed: a standalone history event could not be
	// persisted (bounded lock wait expired, unreadable history,
	// save failure). The installation itself completed; callers
	// surface this separately instead of reporting plain success
	// and silently losing the event, matching the batch path.
	history_failed: bool,
	// history_obligation_retained: the kernel left a durable
	// pending-history payload for this attempt (see
	// retire_standalone_recovery). The caller must settle it by
	// consuming under the formula lock instead of submitting
	// history directly after the lock was released, so a
	// competing install/uninstall that takes the lock first
	// drains this attempt's Uninstall/Install before recording
	// its own event. False when no payload could be retained;
	// the caller then falls back to direct submission.
	history_obligation_retained: bool,
	// history_commitment_unpersisted: the install committed but
	// both final payload writes (commitment evidence and the
	// pending-history obligation) failed, leaving the
	// pre-mutation payload target_committed=false with no result
	// report. A competing consumer before the acknowledgement
	// could settle the pending Install (and, after a forced
	// replacement, the pending Uninstall, whose removal facts
	// then exist only in this report) as not owed unless
	// attempt-owned marker evidence was retained; the ack must
	// verify both owed events actually persisted before
	// reporting success (see reconcile_history_failed_after_ack).
	history_commitment_unpersisted: bool,
	// history_event_id: unique identity base for this attempt's
	// history events. The kernel mints it per in-process attempt
	// (standalone / legacy pool) or derives it from the result
	// report for a supervised attempt — the same derivation the
	// parent and deferred consumers use — and persists it on
	// the pending-history payload, so retries deduplicate under
	// the same identity while a second attempt for the same
	// formula in the same process (`reinstall foo foo`) records
	// its own events instead of being suppressed as a duplicate
	// of the first. Temp-allocated.
	history_event_id: string,
}

// submit_standalone_history records one history op, folding a
// submission failure into the report and naming the lost event.
submit_standalone_history :: proc(rep: ^Install_Kernel_Report, writer: ^History_Writer, op: History_Op) {
	if !history_writer_submit(writer, op) {
		rep.history_failed = true
		fmt.eprintf("Warning: history event not recorded for %s %s; the installation itself completed\n", op.name, op.version)
	}
}

// standalone_install_ok is the bool contract of the standalone
// install path: NoOp counts as success, but a lost history event
// fails the command even though the keg is installed.
standalone_install_ok :: proc(outcome: Install_Kernel_Result, history_failed: bool) -> bool {
	return outcome != .Failed && !history_failed
}

// history_failed_after_ack reconciles a kernel-set history_failed
// with the acknowledgement outcome. The kernel sets the flag when
// a pending-history payload write fails (e.g. the post-removal
// update carrying the Uninstall facts); when a later payload
// write succeeds, the acknowledgement records both owed events,
// so the flag must clear instead of failing an install whose
// history is in fact saved. It clears only when the ack handled
// and settled the obligation and, where a removal Uninstall is
// owed, the removal facts were confirmed durable before the ack
// consumed the payload (removal_facts_durable): a settled ack
// whose surviving payload never carried those facts settles the
// Uninstall as not owed without recording it, so the flag stays
// set. An unsettled ack leaves the event pending and fails; an
// unhandled ack clears the flag for the direct-submission
// fallback, which submits every owed event itself and folds its
// own result back in (submit_standalone_history /
// dag_submit_history): retaining the kernel's payload-write
// failure would fail the install even when that fallback
// records both events.
history_failed_after_ack :: proc(prior_failed, handled, settled, removal_owed, removal_facts_durable: bool) -> bool {
	if handled && settled && (!removal_owed || removal_facts_durable) {
		return false
	}
	if handled && !settled {
		return true
	}
	if !handled {
		return false
	}
	return prior_failed
}

// removal_history_persisted reports whether persisted history
// already carries this attempt's Uninstall event
// (`<history_event_id>:uninstall:<version>`, matching version). A competing
// lock holder can consume the retained payload, record both owed
// events, and delete the payload before this attempt's
// pre-acknowledgement durability check runs; that check then
// finds no payload or report and reports the facts lost, even
// though the acknowledgement settles and history is correct.
// Checked only after a settled acknowledgement, as the last
// evidence before retaining history_failed. An unreadable
// history file proves nothing and reports false.
removal_history_persisted :: proc(name: string, rep: ^Install_Kernel_Report) -> bool {
	event_id_base := rep.history_event_id
	if len(event_id_base) == 0 && len(rep.result_file) > 0 {
		event_id_base = deferred_history_event_id(name, posix.pid_t(os.get_pid()), rep.result_file)
	}
	if len(event_id_base) == 0 {
		return false
	}
	want := uninstall_event_id(event_id_base, rep.removed_version)
	names, entries, load_ok := history.load_checked(context.allocator)
	defer history.destroy(&names, &entries)
	if !load_ok {
		return false
	}
	for entry in entries[name] {
		if entry.event_id == want && entry.action == "uninstall" &&
		   entry.version == rep.removed_version {
			return true
		}
	}
	return false
}

// install_history_persisted is removal_history_persisted for the
// Install/Upgrade event (`<history_event_id>:install`, matching
// committed version). It is the acknowledgement-time check for
// history_commitment_unpersisted attempts: whoever consumed the
// surviving payload first, the completed Install must be in
// persisted history or the event was settled as not owed and
// lost with the payload.
install_history_persisted :: proc(name: string, rep: ^Install_Kernel_Report) -> bool {
	event_id_base := rep.history_event_id
	if len(event_id_base) == 0 && len(rep.result_file) > 0 {
		event_id_base = deferred_history_event_id(name, posix.pid_t(os.get_pid()), rep.result_file)
	}
	if len(event_id_base) == 0 || len(rep.committed_version) == 0 {
		return false
	}
	want := fmt.tprintf("%s:install", event_id_base)
	names, entries, load_ok := history.load_checked(context.allocator)
	defer history.destroy(&names, &entries)
	if !load_ok {
		return false
	}
	for entry in entries[name] {
		if entry.event_id == want &&
		   (entry.action == "install" || entry.action == "upgrade") &&
		   entry.version == rep.committed_version {
			return true
		}
	}
	return false
}

// reconcile_history_failed_after_ack is history_failed_after_ack
// plus the persisted-history evidence above: when a settled ack
// would retain the failure only because the removal facts were
// not confirmed durable before the ack, persisted history
// carrying this attempt's Uninstall settles it instead.
reconcile_history_failed_after_ack :: proc(name: string, rep: ^Install_Kernel_Report, handled, settled, removal_owed, removal_facts_durable: bool) -> bool {
	failed := history_failed_after_ack(rep.history_failed, handled, settled, removal_owed, removal_facts_durable)
	if rep.history_commitment_unpersisted && handled && settled && removal_owed &&
	   !removal_history_persisted(name, rep) {
		// Both final payload writes failed after a forced
		// replacement, so the removal facts existed only in
		// memory: a competing consumer may have settled the
		// surviving payload's Uninstall as not owed before
		// this ack could apply them. Success requires the
		// Uninstall in persisted history (the ack recording
		// it first satisfies this); missing, it is lost and
		// must surface instead of plain success.
		return true
	}
	if rep.history_commitment_unpersisted && handled && settled &&
	   !install_history_persisted(name, rep) {
		// The Install never reached persisted history: a
		// competing consumer settled it as not owed from the
		// uncommitted-looking surviving payload. Surface the
		// loss instead of reporting plain success; do not
		// resubmit here, which would land after the
		// competitor's later event.
		return true
	}
	if failed && handled && settled && removal_owed && !removal_facts_durable &&
	   removal_history_persisted(name, rep) {
		return false
	}
	return failed
}

// removal_facts_durable_for_ack reports whether this attempt's
// completed-removal facts are durably recorded where the
// acknowledgement's consume will read them: the retained result
// report, or this attempt's pending-history payload (matched by
// PID and attempt identity, as in apply_in_process_commitment)
// carrying the removed version/ownership with its Uninstall
// still pending or already settled. Checked before the ack,
// which deletes the payload it settles. Anything unconfirmable
// (payload absent, unreadable, or naming no removal) is false:
// the caller keeps history_failed set rather than clearing it
// over an Uninstall that may have settled unrecorded.
removal_facts_durable_for_ack :: proc(name: string, rep: ^Install_Kernel_Report) -> bool {
	if len(rep.result_file) > 0 {
		report, present, _ := parse_install_result_file(rep.result_file)
		durable := present && report.removed_existing && report.removed_ubrew_owned &&
			report.removed_version == rep.removed_version &&
			(!rep.removed_prior || report.removed_prior)
		delete(report.removed_version, context.allocator)
		delete(report.prior_version, context.allocator)
		delete(report.committed_version, context.allocator)
		if durable {
			return true
		}
	}
	candidate_paths, scan_ok := deferred_recovery_candidate_paths(installer.UBREW_ROOT, name)
	if !scan_ok {
		return false
	}
	for path in candidate_paths {
		payload, ok, _ := load_deferred_recovery(path, name)
		if !ok {
			continue
		}
		identity_matches := payload.pid == i64(os.get_pid()) &&
			((len(rep.history_event_id) > 0 && payload.history_event_id == rep.history_event_id) ||
				(len(rep.history_event_id) == 0 && len(rep.result_file) > 0 &&
					payload.result_file == rep.result_file))
		durable := identity_matches && payload.removed_ubrew_owned &&
			payload.removed_version == rep.removed_version &&
			(!rep.removed_prior || payload.removed_prior) &&
			(payload.history_uninstall_pending || payload.history_uninstall_settled)
		destroy_deferred_recovery_payload(&payload)
		if durable {
			return true
		}
	}
	return false
}

// dependencies_match compares two dependency lists as order-insensitive
// multisets (duplicates matter).
dependencies_match :: proc(expected, actual: []string) -> bool {
	if len(expected) != len(actual) {
		return false
	}
	used := make([]bool, len(actual), context.temp_allocator)
	for e in expected {
		found := false
		for a, idx in actual {
			if !used[idx] && a == e {
				used[idx] = true
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	return true
}

// write_install_result_file persists the kernel report for the parent
// supervisor. Always writes both keys so a present-but-zero report is
// distinguishable from an empty/unsaved temp file.
write_install_result_file :: proc(path: string, report: Install_Kernel_Report) -> bool {
	if len(path) == 0 {
		return true
	}
	removed_val := "1" if report.removed_existing else "0"
	rollback_val := "1" if report.rollback else "0"
	owned_val := "1" if report.removed_ubrew_owned else "0"
	repair_val := "1" if report.repair_complete else "0"
	prior_removed_val := "1" if report.removed_prior else "0"
	content := fmt.tprintf("removed_existing=%s\nrollback=%s\nremoved_ubrew_owned=%s\nremoved_version=%s\nremoved_prior=%s\nprior_version=%s\ncommitted_version=%s\nrepair_complete=%s\n", removed_val, rollback_val, owned_val, report.removed_version, prior_removed_val, report.prior_version, report.committed_version, repair_val)
	// Atomic replace via a sibling temp file: an in-place O_TRUNC rewrite
	// killed mid-write (deadline SIGKILL) would destroy the early
	// removed_existing evidence this report exists to preserve. The result
	// path is unique per job with a single sequential writer, so a
	// deterministic .tmp sibling is safe. Parent cleanup removes a stale
	// .tmp left by a kill between write and rename.
	tmp := fmt.tprintf("%s.tmp", path)
	// O_EXCL: never follow a planted symlink at the deterministic .tmp
	// path. A stale .tmp from a killed earlier write is unlinked first
	// (unlink removes the link itself, not its target).
	_ = os.remove(tmp)
	tmp_cstr := strings.clone_to_cstring(tmp, context.temp_allocator)
	fd := posix.open(tmp_cstr, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if fd < 0 {
		fmt.eprintf("Error: failed to write install result report to %s: %s\n", path, posix.strerror(posix.errno()))
		return false
	}
	written := posix.write(fd, raw_data(content), len(content))
	close_err := posix.close(fd)
	if written != len(content) || close_err != .OK {
		_ = os.remove(tmp)
		fmt.eprintf("Error: failed to write install result report to %s\n", path)
		return false
	}
	if rerr := os.rename(tmp, path); rerr != nil {
		_ = os.remove(tmp)
		fmt.eprintf("Error: failed to write install result report to %s: %v\n", path, rerr)
		return false
	}
	return true
}

// mark_removed_existing records a completed keg removal and, when a result
// file is configured, persists the report immediately. The final write in
// run_install_one overwrites with the same content; the early write is what
// survives a deadline SIGKILL during extraction. Returns false when that
// early evidence could not be persisted: the caller must not start further
// long-running work that a kill could interrupt with no removal record
// left for the parent (atomic replacement only protects a report that was
// written at least once). Callers whose install already completed keep
// their outcome; the final write/exit code carries the removal fact.
mark_removed_existing :: proc(rep: ^Install_Kernel_Report) -> bool {
	rep.removed_existing = true
	if len(rep.result_file) == 0 {
		return true
	}
	if !write_install_result_file(rep.result_file, rep^) {
		rep.report_write_failed = true
		return false
	}
	rep.report_write_failed = false
	return true
}

// mark_removed_version is mark_removed_existing with version-specific
// evidence: version is the keg actually removed and owned its
// pre-deletion ownership. When several old kegs are removed, an
// owned removal keeps the removed_version slot (it owes the
// Uninstall record): a foreign prior removal must not overwrite
// it, nor an owned older removal hide the prior's removal, which
// removed_prior records separately for the Install/Upgrade
// decision. Within one ownership class the prior version wins
// the slot.
mark_removed_version :: proc(rep: ^Install_Kernel_Report, version: string, owned: bool) -> bool {
	if len(version) > 0 {
		if len(rep.prior_version) > 0 && version == rep.prior_version {
			rep.removed_prior = true
		}
		wins_slot := len(rep.removed_version) == 0 ||
			(owned && !rep.removed_ubrew_owned) ||
			(version == rep.prior_version && rep.removed_version != rep.prior_version &&
				owned == rep.removed_ubrew_owned)
		if wins_slot {
			rep.removed_version = strings.clone(version, context.temp_allocator)
			rep.removed_ubrew_owned = owned
		}
	}
	return mark_removed_existing(rep)
}

// report_removed_prior reports whether the report proves the specific
// prior version was removed, as opposed to some other old keg.
report_removed_prior :: proc(rep: Install_Kernel_Report, prior_version: string) -> bool {
	return rep.removed_existing && len(prior_version) > 0 &&
		(rep.removed_version == prior_version ||
			(rep.removed_prior && rep.prior_version == prior_version))
}

// write_version_report persists version to the version report file,
// reporting whether the file carries it afterwards. A report that
// already carries the expected version is left untouched: rewriting
// it would truncate the only commit evidence when both result-report
// attempts failed, and a kill between truncation and the write would
// leave the parent no proof of the completed install.
write_version_report :: proc(version_file, version: string) -> bool {
	if len(version_file) == 0 || len(version) == 0 {
		return false
	}
	if version_report_matches(version_file, version) {
		return true
	}
	// Atomic replace via a sibling temp file, like the result
	// report: an in-place truncating rewrite killed mid-write
	// (deadline SIGKILL) would destroy the previous version
	// report, the fallback commit proof when result-report
	// writes failed. The version path is unique per job with a
	// single sequential writer, so a deterministic .tmp sibling
	// is safe; O_EXCL after unlinking any stale .tmp never
	// follows a planted symlink there.
	tmp := fmt.tprintf("%s.tmp", version_file)
	_ = os.remove(tmp)
	tmp_cstr := strings.clone_to_cstring(tmp, context.temp_allocator)
	fd := posix.open(tmp_cstr, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if fd < 0 {
		fmt.eprintf("Warning: failed to write installed version report to %s: %s\n", version_file, posix.strerror(posix.errno()))
		return false
	}
	// Loop over short writes (and EINTR): a single write can
	// return a partial count, which must not delete a valid
	// report and report failure.
	total := int(len(version))
	written := 0
	write_ok := true
	for written < total {
		n := posix.write(fd, raw_data(version)[written:], uint(total - written))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			write_ok = false
			break
		}
		written += int(n)
	}
	close_err := posix.close(fd)
	if !write_ok || written != total || close_err != .OK {
		_ = os.remove(tmp)
		fmt.eprintf("Warning: failed to write installed version report to %s\n", version_file)
		return false
	}
	if rerr := os.rename(tmp, version_file); rerr != nil {
		_ = os.remove(tmp)
		fmt.eprintf("Warning: failed to write installed version report to %s: %v\n", version_file, rerr)
		return false
	}
	return true
}

// mark_committed_replacement records the committed target version and
// persists it immediately, before the kernel's deferred target-marker
// removal. Without it, a kill after marker removal but before the
// child's version report leaves no attempt-owned evidence and the
// parent records neither the Install nor the replaced Uninstall.
// persist_committed_evidence records the committed version in the
// result file, and when that write fails, persists the version
// report early and retries the result write once before the kernel
// returns .Success. Without it, a fresh install whose result write
// failed and whose child is killed before the normal version report
// looks like a failed install to the parent: no Install history is
// recorded and the batch reports failure for a keg that is in fact
// installed and linked. Returns whether the result file carries the
// evidence; the version report may carry it instead.
persist_committed_evidence :: proc(rep: ^Install_Kernel_Report, version: string) -> bool {
	if mark_committed_replacement(rep, version) {
		return true
	}
	_ = write_version_report(rep.version_file, version)
	return mark_committed_replacement(rep, version)
}

mark_committed_replacement :: proc(rep: ^Install_Kernel_Report, version: string) -> bool {
	// Clone into report-owned (temp) storage like mark_removed_version:
	// version aliases f.version, which destroy_formula frees when
	// install_formula_one returns, before run_install_one serializes
	// the final report.
	rep.committed_version = strings.clone(version, context.temp_allocator)
	if len(rep.result_file) == 0 {
		return true
	}
	if !write_install_result_file(rep.result_file, rep^) {
		rep.report_write_failed = true
		return false
	}
	rep.report_write_failed = false
	return true
}

// install_one_report_failure_code encodes the underlying install outcome and
// completed-removal fact in the exit status used when the result report
// cannot be written, so the parent never mistakes a completed install for a failed one.
install_one_report_failure_code :: proc(outcome: Install_Kernel_Result, removed: bool, removed_owned: bool = false) -> int {
	switch outcome {
	case .Success:
		if removed && removed_owned {
			return INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED
		}
		return INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED if removed else INSTALL_ONE_REPORT_FAILED_INSTALLED
	case .NoOp:
		return INSTALL_ONE_REPORT_FAILED_NOOP
	case .Failed:
		if removed && removed_owned {
			return INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED
		}
		return INSTALL_ONE_REPORT_FAILED_REMOVED if removed else INSTALL_ONE_REPORT_FAILED
	}
	return INSTALL_ONE_REPORT_FAILED
}

// parse_install_result_file reads a report written by the child. Missing,
// empty, or unrecognized files are reported as not present so callers can
// apply their fallback logic instead of mistaking an unwritten temp file for
// a completed no-removal report. A read failure other than confirmed
// absence is reported separately (read_failed): the report may carry
// committed evidence the caller cannot see, so folding it into "absent"
// would let destructive recovery delete a completed fresh installation
// whose only commit proof is in the unreadable report. Callers must
// retain the report and recovery for retry instead.
parse_install_result_file :: proc(path: string) -> (report: Install_Kernel_Report, present: bool, read_failed: bool) {
	if len(path) == 0 {
		return report, false, false
	}
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		return report, false, rerr != .Not_Exist
	}
	defer delete(data, context.allocator)
	if len(data) == 0 {
		return report, false, false
	}
	text := string(data)
	for raw_line in strings.split_lines_iterator(&text) {
		line := strings.trim_space(raw_line)
		if len(line) == 0 {
			continue
		}
		if strings.has_prefix(line, "removed_existing=") {
			report.removed_existing = line[len("removed_existing="):] == "1"
			present = true
		} else if strings.has_prefix(line, "rollback=") {
			report.rollback = line[len("rollback="):] == "1"
			present = true
		} else if strings.has_prefix(line, "removed_ubrew_owned=") {
			report.removed_ubrew_owned = line[len("removed_ubrew_owned="):] == "1"
		} else if strings.has_prefix(line, "removed_version=") {
			report.removed_version = strings.clone(line[len("removed_version="):], context.allocator)
		} else if strings.has_prefix(line, "removed_prior=") {
			report.removed_prior = line[len("removed_prior="):] == "1"
		} else if strings.has_prefix(line, "prior_version=") {
			report.prior_version = strings.clone(line[len("prior_version="):], context.allocator)
		} else if strings.has_prefix(line, "committed_version=") {
			report.committed_version = strings.clone(line[len("committed_version="):], context.allocator)
		} else if strings.has_prefix(line, "repair_complete=") {
			report.repair_complete = line[len("repair_complete="):] == "1"
		}
	}
	return report, present, false
}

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
	report: ^Install_Kernel_Report = nil,
	expected_name: string = "",
	result_file: string = "",
	dependencies_pinned: bool = false,
	expected_dependencies: []string = nil,
	expected_macos_dependencies: []string = nil,
	macos_dependencies_pinned: bool = false,
) -> Install_Kernel_Result {
	local_report: Install_Kernel_Report
	rep := report
	if rep == nil {
		rep = &local_report
	}
	rep^ = Install_Kernel_Report{result_file = result_file, version_file = version_file}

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
	// Pin the canonical name like version/deps: alias resolution can return
	// a renamed formula, and the parent snapshots/history/repair are all
	// scoped to the name it resolved. Standalone installs pass "" and keep
	// intentional alias behavior (history there uses f.name).
	if len(expected_name) > 0 && f.name != expected_name {
		fmt.eprintf("Error: %s metadata changed during install (expected name %s, got %s); aborting\n", formula_name, expected_name, f.name)
		return .Failed
	}
	if len(expected_version) > 0 && f.version != expected_version {
		fmt.eprintf("Error: %s metadata changed during install (expected %s, got %s); aborting\n", formula_name, expected_version, f.version)
		return .Failed
	}
	if dependencies_pinned && !dependencies_match(expected_dependencies, f.dependencies) || macos_dependencies_pinned && !dependencies_match(expected_macos_dependencies, f.uses_from_macos) {
		fmt.eprintf("Error: %s dependencies changed during install; aborting\n", formula_name)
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

	rep.prior_version = old_version
	if len(old_version) > 0 {
		rep.removed_ubrew_owned = is_ubrew_owned(fmt.tprintf("%s/%s", cellar_dir, old_version))
	}

	outcome := install_formula_kernel(f, build_from_source, force, on_request, record_history, rep)
	// The kernel re-captured prior version/ownership under the formula
	// lock; standalone history must use that snapshot, not the pre-lock one.
	old_version = rep.prior_version
	is_upgrade = len(old_version) > 0

	// Settle the kernel's pending-history obligation under the
	// formula lock before recording anything directly: submitting
	// here, after the kernel released the lock, would let a
	// competing install record its Install before this attempt's
	// earlier Uninstall. Direct submission below is only the
	// fallback for when no obligation could be retained.
	history_handled := false
	if record_history && outcome != .NoOp {
		// The committed variant carries rep.committed_version
		// into the consume: if the kernel's final payload
		// writes failed, the surviving pre-mutation payload
		// is target_committed=false with no result report,
		// and settling without the fact would record no
		// Install while still reporting success.
		// A kernel-set history_failed (a pending-history
		// payload write failed, e.g. the post-removal update)
		// is reconciled against the ack: when a later payload
		// write succeeded, the ack records both owed events
		// and the flag clears. Confirm the removal facts are
		// durable before the ack consumes the payload that
		// carries them; without that, a settled ack may have
		// settled the Uninstall as not owed, unrecorded.
		removal_owed := rep.removed_existing && rep.removed_ubrew_owned && len(rep.removed_version) > 0
		removal_facts_durable := false
		if rep.history_failed && removal_owed {
			removal_facts_durable = removal_facts_durable_for_ack(f.name, rep)
		}
		handled, settled := ack_kernel_history_obligation_committed(f.name, rep)
		history_handled = handled
		rep.history_failed = reconcile_history_failed_after_ack(f.name, rep, handled, settled, removal_owed, removal_facts_durable)
		if handled && !settled {
			fmt.eprintf("Warning: history event not recorded for %s %s; the pending-history obligation is retained for the next install or uninstall to drain\n", f.name, f.version)
		}
	}

	switch outcome {
	case .Failed:
		if record_history && !history_handled && force && rep.removed_existing && rep.removed_ubrew_owned && len(rep.removed_version) > 0 {
			// Name the version actually removed: removed_existing may
			// be an older keg while the prior version was retained.
			uninstall_ver := rep.removed_version
			if len(uninstall_ver) > 0 {
				writer: History_Writer
				submit_standalone_history(rep, &writer, History_Op{kind = .Uninstall, name = f.name, version = uninstall_ver, event_id = uninstall_event_id(rep.history_event_id, uninstall_ver) if len(rep.history_event_id) > 0 else ""})
			}
		}
		return .Failed
	case .NoOp:
		return .NoOp
	case .Success:
		// fall through to history recording
	}

	// Skip the rewrite when persist_committed_evidence already left
	// this version as the fallback report (see write_version_report).
	_ = write_version_report(version_file, f.version)

	if record_history && !history_handled {
		writer: History_Writer
		// A forced replacement records the completed removal, then records the
		// newly installed formula as Install (not Upgrade from the removed keg).
		if force && rep.removed_existing && rep.removed_ubrew_owned && len(rep.removed_version) > 0 {
			uninstall_ver := rep.removed_version
			if len(uninstall_ver) > 0 {
				submit_standalone_history(rep, &writer, History_Op{kind = .Uninstall, name = f.name, version = uninstall_ver, event_id = uninstall_event_id(rep.history_event_id, uninstall_ver) if len(rep.history_event_id) > 0 else ""})
			}
		}
		if is_upgrade && old_version != "" && old_version != f.version && !(force && report_removed_prior(rep^, old_version)) {
			submit_standalone_history(rep, &writer, History_Op{kind = .Upgrade, name = f.name, version = f.version, old_version = old_version, event_id = fmt.tprintf("%s:install", rep.history_event_id) if len(rep.history_event_id) > 0 else ""})
		} else {
			submit_standalone_history(rep, &writer, History_Op{kind = .Install, name = f.name, version = f.version, event_id = fmt.tprintf("%s:install", rep.history_event_id) if len(rep.history_event_id) > 0 else ""})
		}
	}

	return .Success
}

// ── CLI plumbing (hidden) ────────────────────────────────────────────────

Install_One_Args :: struct {
	formula:               string,
	force:                 bool,
	build_from_source:     bool,
	on_request:            bool, // false with --as-dependency (parent knows)
	record_history:        bool, // false with --no-history (parent-driven mode)
	version_file:          string,
	expected_version:      string,
	expected_name:         string,
	result_file:           string,
	dependencies_pinned:   bool,
	expected_dependencies: []string,
	expected_macos_dependencies: []string,
	macos_dependencies_pinned: bool,
}

// destroy_install_one_args frees the parser-owned dependency snapshot slice.
destroy_install_one_args :: proc(parsed: ^Install_One_Args, allocator := context.allocator) {
	if parsed.expected_dependencies != nil {
		delete(parsed.expected_dependencies, allocator)
	}
	if parsed.expected_macos_dependencies != nil {
		delete(parsed.expected_macos_dependencies, allocator)
	}
	parsed.expected_dependencies = nil
	parsed.expected_macos_dependencies = nil
}

// parse_install_one_args parses `__install-one` argv. Returns ok=false on
// unknown flags or more than one positional. An empty formula is left for
// the caller to reject (usage error, exit 1).
parse_install_one_args :: proc(args: []string, allocator := context.allocator) -> (parsed: Install_One_Args, ok: bool) {
	parsed = Install_One_Args{on_request = true, record_history = true}
	deps := make([dynamic]string, allocator)
	macos_deps := make([dynamic]string, allocator)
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
				if i + 1 >= len(args) {
					delete(deps)
					delete(macos_deps)
					return parsed, false
				}
				i += 1
				parsed.version_file = args[i]
			case "--expected-version":
				if i + 1 >= len(args) {
					delete(deps)
					delete(macos_deps)
					return parsed, false
				}
				i += 1
				parsed.expected_version = args[i]
			case "--expected-name":
			if i + 1 >= len(args) {
				delete(deps)
				delete(macos_deps)
				return parsed, false
			}
			i += 1
			parsed.expected_name = args[i]
		case "--result-file":
				if i + 1 >= len(args) {
					delete(deps)
					delete(macos_deps)
					return parsed, false
				}
				i += 1
				parsed.result_file = args[i]
			case "--expected-dependency":
				if i + 1 >= len(args) {
					delete(deps)
					delete(macos_deps)
					return parsed, false
				}
				i += 1
				parsed.dependencies_pinned = true
				append(&deps, args[i])
			case "--expected-no-macos-dependencies":
				parsed.macos_dependencies_pinned = true
			case "--expected-macos-dependency":
				if i + 1 >= len(args) {
					delete(deps)
					delete(macos_deps)
					return parsed, false
				}
				i += 1
				parsed.macos_dependencies_pinned = true
				append(&macos_deps, args[i])
			case "--expected-no-dependencies":
				parsed.dependencies_pinned = true
			case:
				delete(deps)
				delete(macos_deps)
				return parsed, false
			}
		} else {
			positionals += 1
			if positionals > 1 {
				delete(deps)
				delete(macos_deps)
				return parsed, false
			}
			parsed.formula = a
		}
	}
	if len(deps) > 0 {
		parsed.expected_dependencies = deps[:]
	} else {
		delete(deps)
	}
	if len(macos_deps) > 0 {
		parsed.expected_macos_dependencies = macos_deps[:]
	} else {
		delete(macos_deps)
	}
	return parsed, true
}

// run_install_one executes the hidden subcommand. Always exits; the process
// boundary IS the isolation (a segfault here cannot take down a parent
// batch — the Phase-3 supervision story in one line).
run_install_one :: proc(args: []string) {
	parsed, ok := parse_install_one_args(args)
	if !ok || len(parsed.formula) == 0 {
		destroy_install_one_args(&parsed)
		fmt.println("Usage: ubrew __install-one [--force] [--build-from-source] [--no-history] [--as-dependency] [--version-file <path>] [--expected-version <ver>] [--expected-name <name>] [--result-file <path>] [--expected-dependency <name>]... [--expected-macos-dependency <name>]... [--expected-no-dependencies] [--expected-no-macos-dependencies] <formula>")
		os.exit(INSTALL_ONE_FAIL)
	}
	report: Install_Kernel_Report
	outcome := install_formula_one(
		parsed.formula,
		parsed.build_from_source,
		parsed.force,
		parsed.on_request,
		parsed.record_history,
		parsed.version_file,
		parsed.expected_version,
		&report,
		parsed.expected_name,
		parsed.result_file,
		parsed.dependencies_pinned,
		parsed.expected_dependencies,
		parsed.expected_macos_dependencies,
		parsed.macos_dependencies_pinned,
	)
	report_written := write_install_result_file(parsed.result_file, report)
	destroy_install_one_args(&parsed)
	if !report_written {
		os.exit(install_one_report_failure_code(outcome, report.removed_existing, report.removed_ubrew_owned))
	}
	if report.history_failed {
		// Installed (or removal completed), but the history event
		// was lost: nonzero so the operator sees the failure.
		// Supervised children run --no-history and never set this.
		os.exit(INSTALL_ONE_FAIL)
	}
	switch outcome {
	case .Success:
		os.exit(INSTALL_ONE_OK)
	case .NoOp:
		os.exit(INSTALL_ONE_NOOP)
	case .Failed:
		os.exit(INSTALL_ONE_FAIL)
	}
}
