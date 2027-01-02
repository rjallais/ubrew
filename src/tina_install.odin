// Supervised batch installs backed by core:nbio (io_uring on Linux, kqueue on
// BSD/macOS, IOCP on Windows).
//
// The parent batch process spawns one `__install-one --no-history` child per
// formula and supervises them with non-blocking fork-per-ready-job plus
// nbio.timeout-driven WNOHANG reaping (same pattern as tap_pull.odin). DAG
// scheduling reuses the exact transition the thread pool and simulator execute
// (dag_dep_completed on the same Formula_DAG_Node layout).
//
// After nbio.run_until returns, the parent applies history in INDEX order via
// its History_Writer (deterministic) and folds outcomes into the error flag.
// Children never touch history.json, so the single-writer invariant spans
// processes with no file locking.
//
// Outcome encoding mirrors install_one.odin: exits 0/5/6/9 = Installed,
// 2/7 = NoOp, anything else (including 3/4/8) = Failed. Report-failure
// statuses 3–9 still fail
// the batch. Jobs never attempted (dependency failed, or cycle) are Skipped.

package main

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:nbio"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "formula"
import "installer"
import "platform"

// Max concurrent installer children. Children are separate processes (not
// threads), so this oversubscribes cores freely; 16 matches the git-pull
// window precedent and the legacy pool's network-bound saturation.
INSTALL_MAX_CONCURRENCY :: 16
// Reap poll interval using core:nbio io_uring timeout.
INSTALL_TICK_DURATION :: 20 * time.Millisecond
// Global budget for the whole batch. On expiry outstanding children are
// SIGKILLed and marked Failed. Never enforced for --build-from-source batches.
INSTALL_DEADLINE :: 60 * time.Minute

Install_Outcome :: enum u8 {
	Pending,   // must stay zero value: outcomes arrays are zero-initialized
	Running,   // spawned, awaiting reap
	Installed, // child exit 0
	NoOp,      // child exit 2 (already installed)
	Failed,    // child exit otherwise, reap error, or deadline kill
	Skipped,   // dependency failed/cycle: never attempted
}

Install_Job :: struct {
	name:                string,
	lookup_token:        string, // optional tap-qualified name (user/repo/name) passed to __install-one
	version:             string, // parent snapshot fallback for history
	version_file:        string, // optional temp file where child writes actual installed version
	result_file:         string, // optional temp file where child writes kernel report
	dependencies:        []string, // parent dependency snapshot for metadata drift check
	macos_dependencies:  []string, // Linux uses_from_macos snapshot
	dependencies_pinned: bool,     // pass expected dependency snapshot to child
	force:               bool,
	on_request:          bool,
	old_version:         string,      // parent snapshot before boot ("")
	child_pid:           posix.pid_t, // PID of spawned child (0 if spawn failed / never started)
	child_status:        c.int,       // raw wait status for result-report recovery
}

Install_Slot :: struct {
	pid:    posix.pid_t,
	job:    int, // -1 = free
	active: bool,
}

Install_Batch :: struct {
	jobs:              []Install_Job,
	outcomes:          []Install_Outcome,
	nodes:             []Formula_DAG_Node,
	dependents:        []int,
	exe:               string, // absolute ubrew path for children
	build_from_source: bool,
	max_concurrency:   int,
}

InstallSupervisor :: struct {
	batch:      ^Install_Batch,
	slots:      [INSTALL_MAX_CONCURRENCY]Install_Slot,
	done_count: int,
	start_tick: time.Tick,
	done:       bool,
}

// Global list of installer children that remained unreaped past the 2-second
// cleanup grace window (e.g. stuck in uninterruptible I/O). Drained
// non-blockingly on subsequent install batches so they don't stay zombies.
// Name/version ride along so stage cleanup can run again once the child is
// actually dead: the immediate cleanup races a still-writing child, whose
// stage dir can be partially recreated after that first scan.
@(private)
Deferred_Install_Reap :: struct {
	pid:     posix.pid_t,
	name:    string, // owned clone
	version: string, // owned clone
	// Recovery payload, present when parent recovery was skipped because
	// the formula lock was held (by this still-alive child or a
	// competitor). Without retaining it, marker-owned recovery and link
	// repair would be dropped permanently for already-reaped children.
	has_recovery:    bool,
	recovery_persisted: bool, // payload also on disk for a later install
	child_reaped:    bool, // skip waitpid in drain; go straight to lock
	old_version:     string, // owned clone
	force:           bool,
	attempt_mutated: bool, // report evidence captured at queue time
	// target_retained: the failed target keg survived cleanup and
	// must never pass the committed-replacement check (its links may
	// have been repaired back onto it in a same-version reinstall).
	target_retained: bool,
	// target_committed: validated committed evidence for the target
	// keg (see Deferred_Recovery_Payload.target_committed); the
	// drain must preserve the keg, not remove it as incomplete.
	target_committed: bool,
	// removal_in_progress: the kernel persisted recovery before a
	// forced same-version removal and had not yet recorded its
	// completion: the original keg may be partially unlinked while
	// receipt/record/opt links still look committed. Such an entry
	// is neither superseded nor a committed replacement until link
	// repair runs (or is retained pending).
	removal_in_progress: bool,
	// result_file: the child's result report retained because the
	// parent could not read it (see parse_install_result_file): it
	// may carry the only committed evidence for a fresh install,
	// so recovery must re-read it before any destructive pass and
	// retain both report and recovery while it stays unreadable.
	// Owned clone; the file itself is removed once recovery
	// completes or is discarded.
	result_file:      string,
	// attempt_result_file: this attempt's result report path,
	// whether or not the report itself is retained above. The
	// basename is the attempt identity (see report_basename):
	// an entry without a retained report still needs it to tell
	// its own payload/supplements/markers from a newer attempt
	// that reused the child PID, exactly as the immediate and
	// queue paths compare attempt_result_file. Owned clone.
	attempt_result_file: string,
	// history_install_pending / history_uninstall_pending: the
	// parent could not record this attempt's Install/Upgrade and/or
	// Uninstall history because the result report was unreadable
	// (or commitment was reported but not yet validated), so the
	// deferred pass that finally reads the report must submit the
	// missing event(s) exactly once before discarding it. Without
	// these flags a later pass cannot tell missing history from
	// history the parent already recorded.
	history_install_pending:   bool,
	history_uninstall_pending: bool,
	// history_install_settled / history_uninstall_settled: a
	// consumer already settled that event (recorded it, or proved
	// it not owed) while the other flag or recovery remained
	// pending. Settlement is tracked separately from pending so a
	// stale queued entry/payload merging later cannot resurrect a
	// cleared flag by OR-ing its older pending=true over it.
	history_install_settled:   bool,
	history_uninstall_settled: bool,
	// removed_version / removed_ubrew_owned: the completed
	// removal facts, carried durably so pending history can
	// settle even when the child's result report (a parent temp
	// file) is gone. Owned clone.
	removed_version:     string,
	removed_ubrew_owned: bool,
	// removed_prior mirrors the payload's prior-removal fact:
	// the prior keg was removed even when removed_version
	// names a different (owned) keg, so deferred history
	// records Install, not Upgrade from the deleted prior.
	removed_prior: bool,
	// history_event_id mirrors the payload's per-attempt identity
	// (see Deferred_Recovery_Payload.history_event_id). Owned clone.
	history_event_id: string,
	snapshot:         Keg_Repair_Snapshots, // all strings owned clones
	attempts:        int,
}
@(private)
deferred_install_reap_mu: sync.Mutex
@(private)
deferred_install_reaps: [dynamic]Deferred_Install_Reap

// append_deferred_install_reap queues entry on the global deferred
// queue. Caller must hold deferred_install_reap_mu. The backing
// buffer is allocated from the process-lifetime heap allocator,
// never the caller's context allocator: under the test runner that
// is a per-test allocator reclaimed when the test finishes, and a
// later test appending into the retained capacity would write into
// freed memory. Same pattern as the platform child-pid registries.
@(private)
append_deferred_install_reap :: proc(entry: Deferred_Install_Reap) {
	if deferred_install_reaps.allocator.procedure == nil {
		deferred_install_reaps = make([dynamic]Deferred_Install_Reap, 0, 4, runtime.heap_allocator())
	}
	append(&deferred_install_reaps, entry)
}

@(private)
defer_install_reap_pid :: proc(pid: posix.pid_t, name, version: string, attempt_result_file := "") {
	if pid <= 0 do return
	entry := Deferred_Install_Reap{
		pid                 = pid,
		name                = strings.clone(name, context.allocator),
		version             = strings.clone(version, context.allocator),
		attempt_result_file = strings.clone(attempt_result_file, context.allocator),
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	defer sync.mutex_unlock(&deferred_install_reap_mu)
	append_deferred_install_reap(entry)
}

@(private)
clone_keg_repair_snapshots :: proc(snap: Keg_Repair_Snapshots) -> Keg_Repair_Snapshots {
	return Keg_Repair_Snapshots{
		name = strings.clone(snap.name, context.allocator),
		failed_version = strings.clone(snap.failed_version, context.allocator),
		old_linked_version = strings.clone(snap.old_linked_version, context.allocator),
		old_prefix_opt_target = strings.clone(snap.old_prefix_opt_target, context.allocator),
		old_hb_opt_target = strings.clone(snap.old_hb_opt_target, context.allocator),
		old_version = strings.clone(snap.old_version, context.allocator),
		inspection_failed = snap.inspection_failed,
		selection_generation = snap.selection_generation,
	}
}

@(private)
destroy_deferred_entry :: proc(entry: ^Deferred_Install_Reap) {
	delete(entry.result_file, context.allocator)
	delete(entry.attempt_result_file, context.allocator)
	delete(entry.removed_version, context.allocator)
	delete(entry.history_event_id, context.allocator)
	delete(entry.name, context.allocator)
	delete(entry.version, context.allocator)
	delete(entry.old_version, context.allocator)
	delete(entry.snapshot.name, context.allocator)
	delete(entry.snapshot.failed_version, context.allocator)
	delete(entry.snapshot.old_linked_version, context.allocator)
	delete(entry.snapshot.old_prefix_opt_target, context.allocator)
	delete(entry.snapshot.old_hb_opt_target, context.allocator)
	delete(entry.snapshot.old_version, context.allocator)
}

// Deferred_Recovery_Payload is the on-disk form of a queued recovery.
// The in-memory queue alone loses recovery when the batch that queued
// it is the process's last: the incomplete target keg and parked backup
// stay in the Cellar and a later non-forced install mistakes the target
// for a completed keg. Persisting the payload lets the next install of
// the formula consume it under the formula lock (see
// consume_deferred_recovery). One file per attempt
// (db/deferred-recovery/<name>-<child pid>.json) so concurrent parents
// queueing recovery for the same formula never overwrite or delete
// each other's payload; marker PID checks still decide what recovery
// may touch.
@(private)
Deferred_Recovery_Payload :: struct {
	pid:                          i64    `json:"pid"`,
	name:                         string `json:"name"`,
	version:                      string `json:"version"`,
	old_version:                  string `json:"old_version"`,
	force:                        bool   `json:"force"`,
	attempt_mutated:              bool   `json:"attempt_mutated"`,
	snapshot_name:                string `json:"snapshot_name"`,
	snapshot_failed_version:      string `json:"snapshot_failed_version"`,
	snapshot_old_linked_version:  string `json:"snapshot_old_linked_version"`,
	snapshot_old_prefix_opt:      string `json:"snapshot_old_prefix_opt"`,
	snapshot_old_hb_opt:          string `json:"snapshot_old_hb_opt"`,
	snapshot_old_version:         string `json:"snapshot_old_version"`,
	// target_retained: cleanup could not remove the failed target
	// keg, so recovery must keep it pending until removal succeeds
	// and must not accept it as a committed replacement — in a
	// forced same-version reinstall, repair restores the linked
	// record and opt links onto the failed keg, which otherwise
	// satisfies every committed check. Payloads persisted before
	// this field existed unmarshal it as false.
	target_retained:              bool   `json:"target_retained"`,
	// repair_pending: link/record repair failed on an earlier
	// recovery pass after ownership markers may already have
	// cleared; orphan supplement retry must keep retrying repair
	// until repair succeeds or a newer selection supersedes it.
	// Absent in older payloads (false).
	repair_pending:               bool   `json:"repair_pending"`,
	// target_committed: the parent validated attempt-owned
	// committed evidence for the target keg (the kernel's
	// committed_version report, or the post-success version
	// report, with the target keg and its receipt present) before
	// queueing this recovery. Recovery must preserve that keg —
	// a fresh install has no old_version, so the on-disk
	// committed-replacement signals alone cannot prove it — while
	// still restoring any owned parked backups. Absent in older
	// payloads (false).
	target_committed:             bool   `json:"target_committed"`,
	// removal_in_progress mirrors Deferred_Install_Reap's phase
	// flag: persisted before a forced same-version removal starts,
	// cleared by the first persist after it completes. While set,
	// the unchanged original selection must not be read as a
	// superseding/committed replacement — its command links may
	// already be removed. Absent in older payloads (false).
	removal_in_progress:          bool   `json:"removal_in_progress"`,
	// snapshot_inspection_failed mirrors
	// Keg_Repair_Snapshots.inspection_failed for the persisted
	// snapshot; absent in older payloads (false).
	snapshot_inspection_failed:   bool   `json:"snapshot_inspection_failed"`,
	// snapshot_selection_generation mirrors
	// Keg_Repair_Snapshots.selection_generation; absent in older
	// payloads (0, the generation before any standalone
	// link/unlink bumped the marker, so a later unlink still
	// invalidates them).
	snapshot_selection_generation: i64   `json:"snapshot_selection_generation"`,
	// result_file: retained child result report the parent could
	// not read when queueing (see Deferred_Install_Reap.result_file).
	// Consume re-reads it before recovery: still unreadable retains
	// payload and report; a committed_version matching version
	// preserves the keg. Absent in older payloads ("").
	result_file:                   string `json:"result_file"`,
	// report_parent_pending: result_file is the supervising
	// parent's own report temp file, referenced by the child's
	// pre-mutation payload before the parent has read it. A
	// competing recovery consumer must not delete it: the parent
	// would treat the missing report as conclusive absence and
	// omit the committed install/removal from history. The parent
	// owns deletion (its batch-end temp cleanup), unless it
	// transfers ownership by queueing retained-report recovery /
	// a supplement (parent-written payloads carry false, and
	// merging a supplement clears it). Absent in older payloads
	// (false: consumer deletes, the pre-existing behaviour).
	report_parent_pending:         bool   `json:"report_parent_pending"`,
	// history_install_pending / history_uninstall_pending mirror
	// Deferred_Install_Reap's pending-history flags (see there).
	// Absent in older payloads (false: no deferred history owed).
	history_install_pending:       bool   `json:"history_install_pending"`,
	history_uninstall_pending:     bool   `json:"history_uninstall_pending"`,
	// history_install_settled / history_uninstall_settled mirror
	// Deferred_Install_Reap's settlement flags (see there). Absent
	// in older payloads (false: nothing settled yet).
	history_install_settled:       bool   `json:"history_install_settled"`,
	history_uninstall_settled:     bool   `json:"history_uninstall_settled"`,
	// removed_version / removed_ubrew_owned mirror the reap
	// entry's completed-removal facts, so pending history
	// settles from the payload alone when the result report
	// temp file did not survive. Absent in older payloads.
	removed_version:               string `json:"removed_version"`,
	removed_ubrew_owned:           bool   `json:"removed_ubrew_owned"`,
	// removed_prior: the prior keg (old_version) was removed,
	// recorded separately when that removal was foreign and a
	// durable owned-removal fact occupies removed_version:
	// overwriting the owned fact would lose its Uninstall,
	// while dropping the foreign prior removal would record
	// an Upgrade from the deleted prior keg. Absent in older
	// payloads (false).
	removed_prior:                 bool   `json:"removed_prior"`,
	// standalone_history_obligation: this supplement record is a
	// distinct history obligation of its own (a removal's
	// Uninstall queued behind an earlier attempt's unsettled
	// Install), not evidence belonging to the main payload at
	// the same PID. It must never merge into that payload —
	// merging folds its Uninstall into the install attempt's
	// flags/removed_version, submitting it before (or instead
	// of) the Install — and settles as an orphan supplement
	// only after the main payloads, in record order. Absent in
	// older payloads (false); see
	// deferred_supplement_standalone_obligation for the legacy
	// shape such records were written with before this field.
	standalone_history_obligation: bool   `json:"standalone_history_obligation"`,
	// removal_pending: a standalone removal obligation published
	// BEFORE the keg deletion it records (so a crash or a failed
	// publication cannot leave replay with the earlier Install
	// and no Uninstall). While true, the deletion is unfinished:
	// consume must not settle the Uninstall while the formula
	// directory still exists. The remover clears it after
	// deletion; confirmed absence of the directory also proves
	// completion when that clear never landed. Absent in older
	// payloads (false: deletion already completed).
	removal_pending:               bool   `json:"removal_pending"`,
	// history_event_id: unique identity base for this attempt's
	// deferred history events, persisted with the payload so a
	// retry settles under the same identity while a distinct
	// attempt never collides. In-process attempts (standalone,
	// legacy pool) have no result report to derive identity from:
	// deriving it from name+PID alone made `reinstall foo foo`
	// reuse the first Install's event ID and silently suppress
	// the second. Absent in older payloads and in supervised
	// payloads, whose identity derives from result_file instead.
	history_event_id:              string `json:"history_event_id"`,
}

@(private)
deferred_recovery_dir :: proc(root: string) -> string {
	return fmt.tprintf("%s/db/deferred-recovery", root)
}

// deferred_recovery_key bounds the formula component of a recovery
// filename to max_len bytes, unambiguously: installer.lock_key_encode
// escapes every byte outside [A-Za-z0-9.-] as _xx (so `/` is _2f and
// `_` itself is _5f), and hash-truncates past the bound. The previous
// `/` -> `_` flattening collided org/repo/foo with org_repo_foo on
// one record path, and the later install read, rejected, and deleted
// the earlier formula's recovery record. Plain names (foo, foo-bar)
// keep their historical spelling. New payloads and supplements are
// always written under this key; scanners additionally read the
// legacy flattened spelling (deferred_recovery_legacy_key) so a
// record written before this change is still found by its own
// formula — and loaders skip a valid record belonging to another
// formula instead of deleting it (see load_deferred_recovery_ex).
@(private)
deferred_recovery_key :: proc(name: string, max_len: int) -> string {
	return installer.lock_key_encode(name, max_len)
}

// deferred_recovery_legacy_key is the pre-encoding key: `/` -> `_`
// for short names, hash-bounded otherwise. Read-only compatibility
// for records already on disk; never used for new writes.
@(private)
deferred_recovery_legacy_key :: proc(name: string, max_len: int) -> string {
	safe, _ := strings.replace_all(name, "/", "_", context.temp_allocator)
	if len(safe) <= max_len && !strings.contains(safe, "~") {
		return safe
	}
	return installer.lock_key_encode(name, max_len)
}

// deferred_recovery_alt_key is the separate namespace new
// records use when the current-key path is occupied by another
// formula's record: org/repo/foo's current key
// (org_2frepo_2ffoo) is also the plain name — and therefore
// the legacy/current key — of the distinct formula
// org_2frepo_2ffoo, whose pending record at the same recycled
// PID must never be replaced by org/repo/foo's write. The
// `~v2~` prefix cannot occur in any legacy flattened key
// (formula names carry no `~`) or plain encoded key (`~`
// encodes as _7e; only a truncated key's `~h` suffix contains
// one, never at the start), so the namespace is disjoint from
// every record another formula could already own.
@(private)
deferred_recovery_alt_key :: proc(name: string, max_len: int) -> string {
	return fmt.tprintf("~v2~%s", deferred_recovery_key(name, max_len - 4))
}

// deferred_recovery_keys lists the filename keys a scanner must
// read for name: the current unambiguous key first, then the
// alternate-namespace key, then the legacy flattened key when
// it differs. Temp-allocated.
@(private)
deferred_recovery_keys :: proc(name: string, max_len: int) -> []string {
	keys := make([dynamic]string, 0, 3, context.temp_allocator)
	append(&keys, deferred_recovery_key(name, max_len))
	append(&keys, deferred_recovery_alt_key(name, max_len))
	if legacy := deferred_recovery_legacy_key(name, max_len); legacy != keys[0] {
		append(&keys, legacy)
	}
	return keys[:]
}

// Key bounds reserve worst-case digit counts so the full basename
// stays within NAME_MAX (255) for any PID/sequence: main payload
// `<key>-<pid>.json` reserves 10 PID digits (239 = 255-1-10-5);
// supplement `<key>-<pid>.supplement-<pid>-<seq>.json` also
// reserves a 19-digit sequence (197 = 255-1-10-12-10-1-19-5).
// Each scanner derives the same keys as its writer.
@(private)
deferred_recovery_main_key :: proc(name: string) -> string {
	return deferred_recovery_key(name, 239)
}

@(private)
deferred_supplement_key :: proc(name: string) -> string {
	return deferred_recovery_key(name, 197)
}

// deferred_recovery_path is the main payload path for name+pid:
// the current-key path, unless a valid record for this same
// formula already sits at the legacy flattened path, in which
// case that record is the one to read, update, or retire (a
// legacy record belonging to the colliding other formula is
// never adopted: the stored name must match). New records are
// therefore always created under the unambiguous key.
@(private)
deferred_recovery_path :: proc(root, name: string, pid: posix.pid_t) -> string {
	path, _ := deferred_recovery_path_ex(root, name, pid)
	return path
}

// deferred_recovery_path_ex is deferred_recovery_path plus the
// inconclusive verdict: a record at the legacy or current path
// exists but could not be read, so its ownership is unknown —
// it may be this formula's own record (whose evidence, e.g.
// target_retained, readers must not lose by looking at another
// path) or the colliding other formula's (which a replacing
// write must never overwrite). The returned path is the
// unreadable record itself, so readers loading it see
// read_failed and retain recovery; replacing writers must
// refuse while inconclusive (persist_deferred_recovery does).
// A no-replace writer may still publish beside it: the rename
// cannot overwrite the occupied path and reports existed, so
// its evidence goes to a supplement instead.
@(private)
deferred_recovery_path_ex :: proc(root, name: string, pid: posix.pid_t) -> (path: string, inconclusive: bool) {
	current := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(root), deferred_recovery_main_key(name), pid)
	alt := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(root), deferred_recovery_alt_key(name, 239), pid)
	// An own record already in the alternate namespace stays
	// the record to update or retire, even if the current
	// path has since freed up: splitting one attempt across
	// both paths would strand whichever copy a consumer
	// settles first.
	if payload, ok, read_failed := load_deferred_recovery(alt, name); ok {
		destroy_deferred_recovery_payload(&payload)
		return alt, false
	} else if read_failed {
		// The alternate record exists but could not be read
		// (only a confirmed Not_Exist is absence): keep this
		// attempt on the alternate path rather than splitting
		// it across alt and current when the read recovers.
		// The alternate namespace is this formula's alone
		// (~v2~ cannot start another formula's key), so the
		// unreadable record is its own torn record, not an
		// ownership question.
		return alt, false
	}
	legacy_key := deferred_recovery_legacy_key(name, 239)
	if legacy_key != deferred_recovery_main_key(name) {
		legacy := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(root), legacy_key, pid)
		if payload, ok, read_failed := load_deferred_recovery(legacy, name); ok {
			destroy_deferred_recovery_payload(&payload)
			return legacy, false
		} else if read_failed {
			// Unreadable legacy record: ownership unknown
			// (this formula's earlier-build record, or the
			// colliding formula's). Returning the current
			// path hid its evidence from readers' unreadable
			// guards and let a replacing write proceed as if
			// no record existed.
			return legacy, true
		}
	}
	// A valid record belonging to another formula at the
	// current path (see deferred_recovery_alt_key) is never
	// replaced: new records go to the alternate namespace,
	// which every scanner reads. An invalid-but-readable
	// record keeps the current path — it may be this
	// formula's own torn record, and the write paths'
	// existing contracts govern it. An unreadable record is
	// inconclusive (below): ownership cannot be inspected.
	if payload, ok, read_failed, foreign_record := load_deferred_recovery_ex(current, name); foreign_record {
		destroy_deferred_recovery_payload(&payload)
		return alt, false
	} else if ok {
		destroy_deferred_recovery_payload(&payload)
	} else if read_failed {
		// Unreadable record at the current path: it may be
		// the colliding formula's record (org/repo/foo's key
		// is org_2frepo_2ffoo's plain name), so a replacing
		// rename here could overwrite that formula's
		// recovery record. Inconclusive until it can be
		// inspected.
		return current, true
	}
	return current, false
}

// deferred_recovery_main_at_path reports whether the record at
// path counts as name's main payload. A record proven to belong
// to another formula does not count (a legacy flattened record
// can sit at either spelling of a colliding formula's key); an
// unreadable or invalid record does (it may be this formula's
// torn record, so orphan supplements stay retained). The load
// decides first: only a confirmed Not_Exist is absence, and
// every other read error is present, matching
// load_deferred_recovery_ex's fail-closed contract — os.exists
// alone folds a stat failure into "absent". os.exists is only
// the tie-break between that confirmed absence and a record
// that was read but did not validate.
@(private)
deferred_recovery_main_at_path :: proc(path, name: string) -> bool {
	payload, ok, read_failed, foreign_record := load_deferred_recovery_ex(path, name)
	if ok {
		destroy_deferred_recovery_payload(&payload)
		return true
	}
	if read_failed {
		return true
	}
	if foreign_record {
		return false
	}
	return os.exists(path)
}

// deferred_recovery_main_exists reports whether a main payload
// for name+pid exists under either key spelling, applying the
// same own-versus-foreign validation to both: a foreign record
// at one spelling does not mask this formula's record at the
// other, and does not by itself retain orphan supplements.
@(private)
deferred_recovery_main_exists :: proc(root, name: string, pid: posix.pid_t) -> bool {
	for key in deferred_recovery_keys(name, 239) {
		path := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(root), key, pid)
		if deferred_recovery_main_at_path(path, name) {
			return true
		}
	}
	return false
}

// deferred_recovery_tmp_path is the atomic-write temp file for a
// payload in dir: a fixed-length basename, never the final
// basename plus a suffix (a near-NAME_MAX final name plus
// `.tmp-<pid>` overflowed NAME_MAX and the write failed before
// any mutation). PID + atomic sequence keep concurrent writers
// in the same directory apart; the `.tmp` suffix and `.ubrew-`
// prefix keep it out of both payload scanners.
@(private)
deferred_recovery_tmp_path :: proc(dir: string) -> string {
	seq := intrinsics.atomic_add(&deferred_recovery_tmp_counter, i64(1))
	return fmt.tprintf("%s/.ubrew-rec-%d-%d.tmp", dir, os.get_pid(), seq)
}

// deferred_recovery_component_safe reports whether s may be joined into
// a Cellar path as one component (empty allowed for absent versions).
@(private)
deferred_recovery_component_safe :: proc(s: string) -> bool {
	return !strings.contains(s, "/") && s != "." && s != ".."
}

// deferred_recovery_name_safe reports whether name may be joined
// into Cellar/opt paths as a formula name, qualified
// (alice/tools/foo) included: every component is a safe package
// name component, so a crafted payload cannot traverse out of
// the Cellar. Qualified installs carry the same pending-history
// obligation as bare ones; rejecting slash names here stranded
// their history submission after the formula lock was released,
// where a competing install could record first.
@(private)
deferred_recovery_name_safe :: proc(name: string) -> bool {
	// Same charset as package_name_safe but no length cap: a
	// near-NAME_MAX registry name must still persist its
	// payload (keys are hash-bounded), even though no Cellar
	// component that long can exist.
	if len(name) == 0 || name[0] == '/' || strings.contains(name, "..") {
		return false
	}
	for r in name {
		if r == '/' || r == '-' || r == '_' || r == '@' || r == '.' || r == '+' {
			continue
		}
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			continue
		}
		return false
	}
	rest := name
	for {
		component := rest
		if idx := strings.index_byte(rest, '/'); idx >= 0 {
			component = rest[:idx]
			rest = rest[idx + 1:]
			if len(component) == 0 || component == "." || component == ".." {
				return false
			}
			continue
		}
		return len(component) > 0 && component != "." && component != ".."
	}
}

@(private)
deferred_recovery_payload_valid :: proc(payload: Deferred_Recovery_Payload, name: string) -> bool {
	if payload.pid <= 0 || payload.name != name || len(name) == 0 ||
	   !deferred_recovery_name_safe(name) {
		return false
	}
	if len(payload.snapshot_name) > 0 && payload.snapshot_name != name {
		return false
	}
	return deferred_recovery_component_safe(payload.version) &&
		deferred_recovery_component_safe(payload.old_version) &&
		deferred_recovery_component_safe(payload.snapshot_failed_version) &&
		deferred_recovery_component_safe(payload.snapshot_old_linked_version) &&
		deferred_recovery_component_safe(payload.snapshot_old_version) &&
		deferred_recovery_component_safe(payload.removed_version)
}

@(private)
destroy_deferred_recovery_payload :: proc(payload: ^Deferred_Recovery_Payload) {
	delete(payload.name, context.allocator)
	delete(payload.version, context.allocator)
	delete(payload.old_version, context.allocator)
	delete(payload.snapshot_name, context.allocator)
	delete(payload.snapshot_failed_version, context.allocator)
	delete(payload.snapshot_old_linked_version, context.allocator)
	delete(payload.snapshot_old_prefix_opt, context.allocator)
	delete(payload.snapshot_old_hb_opt, context.allocator)
	delete(payload.snapshot_old_version, context.allocator)
	delete(payload.result_file, context.allocator)
	delete(payload.removed_version, context.allocator)
	delete(payload.history_event_id, context.allocator)
	payload^ = {}
}

// persist_deferred_recovery writes payload atomically (temp file +
// rename in the same directory) so a crash mid-write never leaves a
// torn payload for the next install to consume.
@(private)
persist_deferred_recovery :: proc(root: string, payload: Deferred_Recovery_Payload) -> bool {
	if !deferred_recovery_payload_valid(payload, payload.name) {
		return false
	}
	path, inconclusive := deferred_recovery_path_ex(root, payload.name, posix.pid_t(payload.pid))
	if inconclusive {
		// Replacing an unreadable record whose ownership is
		// unknown could overwrite the colliding formula's
		// recovery state; refuse and let the caller retain
		// its obligation for a later retry.
		return false
	}
	return persist_payload_to_path(path, payload)
}

// deferred_recovery_persist_fail_next is a test seam: when > 0, the
// next that many payload persists fail as if their temp write
// failed, without touching disk. Fixtures use it to fail an evidence
// write deterministically instead of predicting the atomic temp
// sequence in deferred_recovery_tmp_path — any concurrent payload
// persist or history-identity mint advances that counter, so a
// predicted temp filename is inherently racy under the parallel
// test runner. Production never sets it; tests set it only under
// installer_globals_test_mutex, which every payload-persisting test
// holds, so no concurrent persist can consume the injected failure.
@(private)
deferred_recovery_persist_fail_next: int

@(private)
deferred_recovery_persist_should_fail :: proc() -> bool {
	if deferred_recovery_persist_fail_next > 0 {
		deferred_recovery_persist_fail_next -= 1
		return true
	}
	return false
}

// payload_with_history_event_id fills a pending-history
// payload's empty event identity with the stable derivation
// every consumer computes (name + attempt PID + result-report
// basename), so the persisted record itself carries the ID its
// events deduplicate under — including supervised attempts,
// whose kernel identity was previously only implicit, and
// legacy payloads written before the field existed. An empty
// ID cannot deduplicate: a save followed by a crash before
// acknowledgement would append the event again on replay.
@(private)
payload_with_history_event_id :: proc(payload: Deferred_Recovery_Payload) -> Deferred_Recovery_Payload {
	payload := payload
	if (payload.history_install_pending || payload.history_uninstall_pending) &&
	   len(payload.history_event_id) == 0 {
		payload.history_event_id = deferred_history_event_id(payload.name, posix.pid_t(payload.pid), payload.result_file)
	}
	return payload
}

// persist_payload_to_path atomically writes payload to an explicit
// path (temp file + rename in the same directory).
@(private)
persist_payload_to_path :: proc(final_path: string, payload: Deferred_Recovery_Payload) -> bool {
	payload := payload_with_history_event_id(payload)
	if deferred_recovery_persist_should_fail() {
		return false
	}
	dir := os.dir(final_path)
	if err := os.make_directory_all(dir, os.perm(0o755)); err != nil && !os.is_dir(dir) {
		return false
	}
	data, merr := json.marshal(payload)
	if merr != nil {
		return false
	}
	defer delete(data)
	tmp_path := deferred_recovery_tmp_path(dir)
	if werr := os.write_entire_file(tmp_path, data); werr != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if rerr := os.rename(tmp_path, final_path); rerr != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

// persist_deferred_recovery_no_replace is persist_deferred_recovery
// for a caller that does NOT hold the formula lock: the payload is
// published only if no payload for this attempt exists yet, so the
// child's own (richer) payload is never overwritten and a payload a
// competitor already consumed is not recreated by a blind rename
// over its path. An existing payload counts as persisted (recovery
// is durable either way); the drain merges it under the lock later.
// The one remaining recreation window — competitor consumes and
// installs between the lock try and this rename, leaving the path
// absent — is closed at consume time by the superseded check there.
@(private)
deferred_recovery_tmp_counter: i64

@(private)
persist_deferred_recovery_no_replace :: proc(root: string, payload: Deferred_Recovery_Payload) -> bool {
	persisted, _ := persist_deferred_recovery_no_replace_existed(root, payload)
	return persisted
}

// persist_deferred_recovery_no_replace_existed additionally reports
// whether an attempt payload already existed (the child's own), in
// which case this payload's extra evidence was NOT written and the
// caller must preserve it in a supplement record instead (see
// persist_deferred_supplement).
@(private)
persist_deferred_recovery_no_replace_existed :: proc(root: string, payload: Deferred_Recovery_Payload) -> (persisted, existed: bool) {
	if !deferred_recovery_payload_valid(payload, payload.name) {
		return false, false
	}
	return persist_payload_no_replace_to_path(deferred_recovery_path(root, payload.name, posix.pid_t(payload.pid)), payload)
}

@(private)
persist_payload_no_replace_to_path :: proc(final_path: string, payload: Deferred_Recovery_Payload) -> (persisted, existed: bool) {
	payload := payload_with_history_event_id(payload)
	if deferred_recovery_persist_should_fail() {
		return false, false
	}
	dir := os.dir(final_path)
	if err := os.make_directory_all(dir, os.perm(0o755)); err != nil && !os.is_dir(dir) {
		return false, false
	}
	data, merr := json.marshal(payload)
	if merr != nil {
		return false, false
	}
	defer delete(data)
	tmp_path := deferred_recovery_tmp_path(dir)
	if werr := os.write_entire_file(tmp_path, data); werr != nil {
		_ = os.remove(tmp_path)
		return false, false
	}
	switch platform.rename_no_replace(tmp_path, final_path) {
	case .Ok:
		return true, false
	case .Exists:
		_ = os.remove(tmp_path)
		return true, true // attempt payload already durable; keep it
	case .Unsupported, .Failed:
		_ = os.remove(tmp_path)
		return false, false
	}
	return false, false
}

@(private)
// load_deferred_recovery distinguishes a read failure (payload may
// still be valid but temporarily unreadable: retain it and block
// proceeding) from an invalid payload (safe to discard). A file that
// vanished between listing and reading is neither: nothing to retain.
load_deferred_recovery :: proc(path, name: string) -> (payload: Deferred_Recovery_Payload, ok: bool, read_failed: bool) {
	payload, ok, read_failed, _ = load_deferred_recovery_ex(path, name)
	return payload, ok, read_failed
}

// load_deferred_recovery_ex is load_deferred_recovery plus the
// foreign verdict: the record parses and is valid for its own
// stored formula name, which differs from name. Such a record
// reached this scan only through the legacy flattened key
// collision (org/repo/foo vs org_repo_foo); it is another
// formula's recovery state and must be skipped, never deleted
// as unusable — deleting it strands that formula's pending
// history and lets an incomplete keg pass as installed.
@(private)
load_deferred_recovery_ex :: proc(path, name: string) -> (payload: Deferred_Recovery_Payload, ok: bool, read_failed: bool, foreign_record: bool) {
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		// Decide from the read error itself: os.exists folds every
		// stat failure into "absent", so a valid payload whose read
		// and stat both fail (e.g. a parent directory without search
		// permission) would be discarded as unusable and an
		// incomplete target could read as completed. Only a
		// confirmed Not_Exist is absence; every other error retains
		// the payload and blocks proceeding.
		return {}, false, rerr != .Not_Exist, false
	}
	defer delete(data, context.allocator)
	if uerr := json.unmarshal(data, &payload); uerr != nil {
		destroy_deferred_recovery_payload(&payload)
		return {}, false, false, false
	}
	if !deferred_recovery_payload_valid(payload, name) {
		foreign_record = len(payload.name) > 0 && payload.name != name &&
			deferred_recovery_payload_valid(payload, payload.name)
		destroy_deferred_recovery_payload(&payload)
		return {}, false, false, foreign_record
	}
	return payload, true, false, false
}

// deferred_recovery_candidate_paths lists persisted payload files for
// name, oldest first. The <name>-<digits>.json shape keeps another
// formula's files (foo-bar-123.json for foo) out of the scan. A missing
// directory yields an empty list; any other enumeration failure returns
// ok=false so the caller blocks installation instead of skipping
// recovery that may still be required.
@(private)
deferred_recovery_candidate_paths :: proc(root, name: string) -> (paths: []string, ok: bool) {
	Candidate :: struct {
		path:  string,
		mtime: i64,
	}
	// Both key spellings: current unambiguous and legacy
	// flattened (see deferred_recovery_keys). A legacy-spelling
	// file may belong to the colliding other formula; loaders
	// skip those without deleting them.
	prefixes := make([dynamic]string, 0, 2, context.temp_allocator)
	for key in deferred_recovery_keys(name, 239) {
		append(&prefixes, fmt.tprintf("%s-", key))
	}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	dir := deferred_recovery_dir(root)
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		if err == .Not_Exist {
			return paths, true
		}
		return nil, false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") {
			continue
		}
		matched := false
		for prefix in prefixes {
			if !strings.has_prefix(info.name, prefix) {
				continue
			}
			pid_part := info.name[len(prefix):len(info.name) - len(".json")]
			if len(pid_part) == 0 {
				continue
			}
			digits := true
			for i in 0 ..< len(pid_part) {
				if pid_part[i] < '0' || pid_part[i] > '9' {
					digits = false
					break
				}
			}
			if digits {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		append(&candidates, Candidate{
			path = strings.clone(info.fullpath, context.temp_allocator),
			mtime = time.time_to_unix_nano(info.modification_time),
		})
	}
	slice.sort_by(candidates[:], proc(i, j: Candidate) -> bool {
		if i.mtime != j.mtime {
			return i.mtime < j.mtime
		}
		return i.path < j.path
	})
	paths = make([]string, len(candidates), context.temp_allocator)
	for candidate, i in candidates {
		paths[i] = candidate.path
	}
	return paths, true
}

@(private)
remove_deferred_recovery_file :: proc(root, name: string, pid: posix.pid_t) {
	// Remove this formula's record under either key spelling,
	// but only a record proven to be its own: the legacy path
	// may hold the colliding other formula's record, which is
	// never this attempt's to delete.
	for key in deferred_recovery_keys(name, 239) {
		path := fmt.tprintf("%s/%s-%d.json", deferred_recovery_dir(root), key, pid)
		if payload, ok, _ := load_deferred_recovery(path, name); ok {
			destroy_deferred_recovery_payload(&payload)
			_ = os.remove(path)
		}
	}
}

// report_basename is the per-attempt identity component of a
// result report path: the temp file is unique to one supervised
// job, so its basename distinguishes attempts even when a later
// child reuses the same PID (see deferred_history_event_id, which
// derives the history identity from the same basename).
@(private)
report_basename :: proc(result_file: string) -> string {
	base := result_file
	if idx := strings.last_index_byte(base, '/'); idx >= 0 {
		base = base[idx + 1:]
	}
	return base
}

// deferred_attempt_report_matches reports whether a payload's
// recorded result report is the expected attempt's report. Both
// sides must name a report: an empty recorded path (legacy or
// standalone payload) proves nothing about which attempt the
// payload belongs to, so it never matches.
@(private)
deferred_attempt_report_matches :: proc(payload_result_file, expected_result_file: string) -> bool {
	return len(payload_result_file) > 0 && len(expected_result_file) > 0 &&
		report_basename(payload_result_file) == report_basename(expected_result_file)
}

// deferred_attempt_report_mismatch reports whether a payload
// provably belongs to a different attempt than the expected
// report: both sides name a report and the basenames differ. An
// empty recorded path is unknown identity, not a mismatch.
@(private)
deferred_attempt_report_mismatch :: proc(payload_result_file, expected_result_file: string) -> bool {
	return len(payload_result_file) > 0 && len(expected_result_file) > 0 &&
		report_basename(payload_result_file) != report_basename(expected_result_file)
}

// deferred_entry_attempt_result_file is an entry's attempt identity
// report: the attempt report recorded at queue/defer time, falling
// back to the retained report (same file) for entries queued
// before the identity was recorded separately.
@(private)
deferred_entry_attempt_result_file :: proc(entry: Deferred_Install_Reap) -> string {
	if len(entry.attempt_result_file) > 0 {
		return entry.attempt_result_file
	}
	return entry.result_file
}

// deferred_attempt_identity_mismatch reports whether a payload
// provably belongs to a different attempt than the expected
// result report: the recorded reports differ, or the payload
// carries a persisted per-attempt history identity that is not
// the identity derived from the expected report. The second
// form catches a standalone attempt reusing the PID: its
// result_file is empty (no report mismatch is possible) but
// its history_event_id is unique, and merging or recovering it
// under the expected attempt would adopt its target_committed
// fact and record its installation under both identities. A
// payload with no persisted identity is unknown, not a
// mismatch (legacy records).
@(private)
deferred_attempt_identity_mismatch :: proc(payload: Deferred_Recovery_Payload, name: string, pid: posix.pid_t, expected_result_file: string) -> bool {
	if deferred_attempt_report_mismatch(payload.result_file, expected_result_file) {
		return true
	}
	return len(payload.history_event_id) > 0 && len(expected_result_file) > 0 &&
		payload.history_event_id != deferred_history_event_id(name, pid, expected_result_file)
}

// deferred_payload_identity_mismatch reports whether a deferred
// record provably belongs to a different attempt than entry: the
// recorded result reports differ, or both sides carry a persisted
// per-attempt history identity and they differ. A record or entry
// with no identity on one side is unknown, not a mismatch (legacy
// payloads and entries queued without an attempt report); callers
// that would delete state use
// remove_deferred_recovery_file_if_owned, which also refuses the
// payload-identified/entry-unidentified case.
@(private)
deferred_payload_identity_mismatch :: proc(payload: Deferred_Recovery_Payload, entry: Deferred_Install_Reap) -> bool {
	if deferred_attempt_report_mismatch(payload.result_file, deferred_entry_attempt_result_file(entry)) {
		return true
	}
	if len(payload.history_event_id) == 0 {
		return false
	}
	// The entry's expected identity is its persisted ID, or
	// the derivation from its attempt report when none was
	// persisted yet: a standalone payload at a recycled PID
	// (empty report, unique ID) must not merge into it.
	expected := entry.history_event_id
	if len(expected) == 0 && len(deferred_entry_attempt_result_file(entry)) > 0 {
		expected = deferred_history_event_id(entry.name, entry.pid, deferred_entry_attempt_result_file(entry))
	}
	return len(expected) > 0 && payload.history_event_id != expected
}

// deferred_supplement_identity_mismatch is the record-vs-record
// form: a supplement provably belongs to a different attempt than
// the main payload it would merge into.
@(private)
deferred_supplement_identity_mismatch :: proc(supplement, main: Deferred_Recovery_Payload) -> bool {
	if deferred_attempt_report_mismatch(supplement.result_file, main.result_file) {
		return true
	}
	if len(supplement.history_event_id) > 0 {
		expected := main.history_event_id
		if len(expected) == 0 && len(main.result_file) > 0 {
			expected = deferred_history_event_id(main.name, posix.pid_t(main.pid), main.result_file)
		}
		if len(expected) > 0 && supplement.history_event_id != expected {
			return true
		}
	}
	// An empty recorded report is unknown identity only when
	// the versions agree: a supplement for a different version
	// than the main payload at a recycled PID is another
	// attempt's record, and merging it would record that
	// version's history under this payload's event identity.
	return !deferred_attempt_report_matches(supplement.result_file, main.result_file) &&
		len(supplement.version) > 0 && len(main.version) > 0 &&
		supplement.version != main.version
}

// remove_deferred_recovery_file_if_owned deletes the main payload
// at entry's formula+PID path only when it is not provably a newer
// attempt's record under a recycled PID: identity mismatch, an
// unreadable payload, or an identified payload facing an
// unidentified entry all retain it for its own consumer (consume
// settles it under its own identity). An absent payload is already
// retired; an identity-less payload facing an identified (or
// equally identity-less) entry is the legacy same-attempt shape
// the drain just applied recovery for, so it is deleted rather
// than replayed with stale pending-history flags. Caller must
// hold the formula lock.
@(private)
remove_deferred_recovery_file_if_owned :: proc(root: string, entry: Deferred_Install_Reap) {
	path := deferred_recovery_path(root, entry.name, posix.pid_t(entry.pid))
	payload, ok, _ := load_deferred_recovery(path, entry.name)
	if !ok {
		// Absent (already retired), unreadable, or unusable
		// (consume's to discard): nothing this entry may delete.
		return
	}
	defer destroy_deferred_recovery_payload(&payload)
	if posix.pid_t(payload.pid) != entry.pid {
		return
	}
	if deferred_payload_identity_mismatch(payload, entry) {
		return
	}
	payload_identified := len(payload.result_file) > 0 || len(payload.history_event_id) > 0
	entry_identified := len(deferred_entry_attempt_result_file(entry)) > 0 ||
		len(entry.history_event_id) > 0
	if payload_identified && !entry_identified {
		return
	}
	_ = os.remove(path)
}

// ack_deferred_history_payload retires a supervised attempt's
// durable pending-history obligation after the parent submitted
// (or proved not owed) both history events with the deferred
// event IDs: the main payload and this attempt's supplements are
// deleted under the formula lock. If the lock is busy — e.g. a
// concurrent uninstall is consuming the obligation and recording
// the Install before its Uninstall — everything is left in
// place; that consumer settles via event-ID deduplication and
// retires the payload itself.
//
// Retirement is bound to the attempt identity, not formula+PID
// alone: after this child was reaped, a competing install may
// have settled this obligation and published a new one for the
// same formula under a recycled PID, releasing the lock with its
// obligation still pending. The lock serializes deletion but
// does not prove ownership, so under the lock each record is
// deleted only when its recorded result report matches this
// attempt's report (the same identity the history event IDs
// carry). A mismatched, unreadable, invalid, or identity-less
// record is left for its own consumer, which settles it via
// event-ID deduplication; retaining this attempt's own record
// the same way is safe for the same reason.
@(private)
ack_deferred_history_payload :: proc(name: string, pid: posix.pid_t, result_file: string) {
	if pid <= 0 || len(name) == 0 || len(result_file) == 0 {
		return
	}
	lock_fd, acquired, _ := try_acquire_formula_lock(name)
	if !acquired {
		return
	}
	defer posix.close(lock_fd)
	// Surviving attempt markers mean keg recovery is still owed
	// even though both history events settled: e.g. the parked
	// old keg's removal failed after the new keg committed, so
	// its backup and marker remain for consume_deferred_recovery
	// to retry. Deleting the (history-only) payload here would
	// strand that hidden backup with no automatic retry, unlike
	// the standalone path whose payload stays on disk. Leave
	// every record in place; the next consume settles the
	// already-recorded history by event-ID deduplication and
	// applies the marker recovery. Unknown marker state is
	// likewise retained, never treated as absence.
	if owned, unknown := deferred_recovery_markers_owned(name, pid); owned || unknown {
		return
	}
	main_path := deferred_recovery_path(installer.UBREW_ROOT, name, pid)
	if payload, ok, _ := load_deferred_recovery(main_path, name); ok {
		if posix.pid_t(payload.pid) == pid &&
		   deferred_attempt_report_matches(payload.result_file, result_file) {
			// A successful bottle install can leave its
			// extraction stage behind (stage cleanup failed)
			// with the target marker already removed on
			// return: this payload is the stage's only retry
			// record, and deleting it strands the stage while
			// a later same-version install returns NoOp
			// without retrying. Retry the stage cleanup
			// first; retain every record while it fails.
			if !attempt_stage_cleanup_complete(name, payload.version, pid) {
				destroy_deferred_recovery_payload(&payload)
				return
			}
			_ = os.remove(main_path)
		}
		destroy_deferred_recovery_payload(&payload)
	}
	if paths, pids, scan_ok := deferred_supplement_paths(installer.UBREW_ROOT, name); scan_ok {
		for path, i in paths {
			if pids[i] != pid {
				continue
			}
			if payload, ok, _ := load_deferred_recovery(path, name); ok {
				// A standalone history obligation at this PID is
				// a distinct later record, never this attempt's
				// to retire.
				if posix.pid_t(payload.pid) == pid &&
				   !deferred_supplement_standalone_obligation(payload) &&
				   deferred_attempt_report_matches(payload.result_file, result_file) &&
				   attempt_stage_cleanup_complete(name, payload.version, pid) {
					_ = os.remove(path)
				}
				destroy_deferred_recovery_payload(&payload)
			}
		}
	}
}

// Deferred supplement records preserve evidence a lock-blocked
// parent could not merge into the child's existing payload without
// the formula lock: pending/settled history flags, the retained
// report path, and retained/committed/mutation evidence. Publishing
// no-replace over the child's payload reports success without
// writing, so without a supplement that evidence would live only in
// the parent's memory and die with it — the on-disk payload would
// carry no pending-history flags and no result_file, and the owed
// events would never be recorded. A supplement is a separate
// per-attempt record (<name>-<child pid>.supplement-<parent
// pid>-<seq>.json, same payload format) created no-replace under a
// unique name, so concurrent parents never overwrite each other and
// the child's snapshot is never rewritten without the lock.
// Consumers merge supplements under the formula lock (consume
// pre-merges into the main payload and deletes them; queue/drain
// merge in memory) and an orphan supplement whose main payload was
// already consumed settles its history directly. Event-id
// deduplication and settlement flags make re-merging idempotent.
@(private)
Deferred_Supplement :: struct {
	path:    string, // temp-allocated
	payload: Deferred_Recovery_Payload,
}

// deferred_supplement_worthy reports whether payload carries
// evidence that must survive even when the child's payload already
// exists on disk.
@(private)
deferred_supplement_worthy :: proc(payload: Deferred_Recovery_Payload) -> bool {
	return payload.history_install_pending || payload.history_uninstall_pending ||
		payload.history_install_settled || payload.history_uninstall_settled ||
		len(payload.result_file) > 0 || payload.target_retained ||
		payload.target_committed || payload.attempt_mutated ||
		payload.removal_in_progress
}

// persist_deferred_supplement publishes payload as a new supplement
// record for its attempt. Unique naming + no-replace creation means
// an existing supplement is never overwritten; a name collision
// (parent PID reuse) retries with the next sequence.
@(private)
persist_deferred_supplement :: proc(root: string, payload: Deferred_Recovery_Payload) -> bool {
	_, ok := persist_deferred_supplement_path(root, payload)
	return ok
}

// persist_deferred_supplement_path is persist_deferred_supplement
// plus the published record's path (context.allocator-owned), for
// a caller that must later update its own record in place (the
// removal obligation's removal_pending clear).
@(private)
persist_deferred_supplement_path :: proc(root: string, payload: Deferred_Recovery_Payload) -> (string, bool) {
	if !deferred_recovery_payload_valid(payload, payload.name) {
		return "", false
	}
	key := deferred_supplement_key(payload.name)
	for _ in 0 ..< 16 {
		seq := intrinsics.atomic_add(&deferred_recovery_tmp_counter, i64(1))
		path := fmt.tprintf("%s/%s-%d.supplement-%d-%d.json",
			deferred_recovery_dir(root), key, payload.pid, os.get_pid(), seq)
		persisted, existed := persist_payload_no_replace_to_path(path, payload)
		if persisted && !existed {
			return strings.clone(path, context.allocator), true
		}
		if !existed {
			return "", false
		}
	}
	return "", false
}

// deferred_supplement_paths lists supplement records for name with
// their attempt PIDs, oldest first (like
// deferred_recovery_candidate_paths): orphan supplements settle
// in record order, so a removal obligation queued behind an
// earlier record must not settle before it. A missing directory
// yields an empty list; any other enumeration failure returns
// ok=false.
@(private)
deferred_supplement_paths :: proc(root, name: string) -> (paths: []string, pids: []posix.pid_t, ok: bool) {
	Found :: struct {
		path:  string,
		pid:   posix.pid_t,
		mtime: i64,
	}
	prefixes := make([dynamic]string, 0, 2, context.temp_allocator)
	for key in deferred_recovery_keys(name, 197) {
		append(&prefixes, fmt.tprintf("%s-", key))
	}
	dir := deferred_recovery_dir(root)
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		if err == .Not_Exist {
			return nil, nil, true
		}
		return nil, nil, false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	found := make([dynamic]Found, context.temp_allocator)
	for info in infos {
		if info.type != .Regular || !strings.has_suffix(info.name, ".json") {
			continue
		}
		pid_value := 0
		matched := false
		for prefix in prefixes {
			if !strings.has_prefix(info.name, prefix) {
				continue
			}
			rest := info.name[len(prefix):len(info.name) - len(".json")]
			marker := strings.index(rest, ".supplement-")
			if marker <= 0 {
				continue
			}
			pid_part := rest[:marker]
			value := 0
			digits := true
			for i in 0 ..< len(pid_part) {
				if pid_part[i] < '0' || pid_part[i] > '9' {
					digits = false
					break
				}
				value = value * 10 + int(pid_part[i] - '0')
			}
			if digits && value > 0 {
				pid_value = value
				matched = true
				break
			}
		}
		if !matched {
			continue
		}
		append(&found, Found{
			path = strings.clone(info.fullpath, context.temp_allocator),
			pid = posix.pid_t(pid_value),
			mtime = time.time_to_unix_nano(info.modification_time),
		})
	}
	slice.sort_by(found[:], proc(i, j: Found) -> bool {
		if i.mtime != j.mtime {
			return i.mtime < j.mtime
		}
		return i.path < j.path
	})
	paths = make([]string, len(found), context.temp_allocator)
	pids = make([]posix.pid_t, len(found), context.temp_allocator)
	for entry, i in found {
		paths[i] = entry.path
		pids[i] = entry.pid
	}
	return paths, pids, true
}

// load_deferred_supplements loads supplement records for one attempt
// (pid > 0) or every attempt of name (pid == 0). Unreadable records
// set read_failed so callers retain rather than discard the only
// copy of owed history; invalid records are discarded. Payload
// strings are context.allocator-owned; destroy with
// destroy_deferred_supplements.
@(private)
load_deferred_supplements :: proc(root, name: string, pid: posix.pid_t) -> (supplements: [dynamic]Deferred_Supplement, read_failed: bool) {
	supplements = make([dynamic]Deferred_Supplement, context.temp_allocator)
	paths, pids, scan_ok := deferred_supplement_paths(root, name)
	if !scan_ok {
		return supplements, true
	}
	for path, i in paths {
		if pid > 0 && pids[i] != pid {
			continue
		}
		payload, ok, failed, foreign_record := load_deferred_recovery_ex(path, name)
		if failed {
			read_failed = true
			continue
		}
		if foreign_record {
			// Another formula's record under the legacy
			// flattened key: skip it, never delete it.
			continue
		}
		if !ok {
			_ = os.remove(path)
			continue
		}
		if pid > 0 && posix.pid_t(payload.pid) != pid {
			destroy_deferred_recovery_payload(&payload)
			continue
		}
		append(&supplements, Deferred_Supplement{path = path, payload = payload})
	}
	return supplements, read_failed
}

@(private)
destroy_deferred_supplements :: proc(supplements: ^[dynamic]Deferred_Supplement) {
	for &supplement in supplements {
		destroy_deferred_recovery_payload(&supplement.payload)
	}
}

// deferred_supplement_standalone_obligation reports whether a
// supplement record is a distinct history obligation (see
// Deferred_Recovery_Payload.standalone_history_obligation)
// rather than evidence for the main payload at its PID. The
// explicit field is authoritative; records written before it
// existed are recognized by their shape — a removal obligation
// carries no snapshot, no report, and no Install flag, only the
// removed version as both version and removed_version — which
// attempt supplements (always written with the attempt's
// snapshot) never match.
@(private)
deferred_supplement_standalone_obligation :: proc(payload: Deferred_Recovery_Payload) -> bool {
	if payload.standalone_history_obligation {
		return true
	}
	return len(payload.snapshot_name) == 0 && len(payload.result_file) == 0 &&
		!payload.attempt_mutated && !payload.target_retained &&
		!payload.history_install_pending && payload.history_uninstall_pending &&
		len(payload.version) > 0 && payload.removed_version == payload.version
}

// merge_removed_facts folds a candidate completed-removal pair
// into the current one with mark_removed_version's rules: an
// owned removal keeps the removed_version slot (it owes the
// Uninstall record) against a foreign removal of any version,
// within one ownership class the prior version wins, and a
// prior-version removal that loses the slot is preserved as
// removed_prior for the Install/Upgrade decision. An early
// report naming foreign prior version 2 must not overwrite
// the child's durable owned removal of version 1 (its
// Uninstall would be lost), nor an owned older removal hide
// the prior's removal. Version and ownership stay paired from
// whichever source wins; removed_prior ORs both sources and
// either pair naming the prior version.
@(private)
merge_removed_facts :: proc(current_version: string, current_owned, current_removed_prior: bool, candidate_version: string, candidate_owned, candidate_removed_prior: bool, prior_version: string) -> (string, bool, bool) {
	removed_prior := current_removed_prior || candidate_removed_prior ||
		(len(prior_version) > 0 &&
			(current_version == prior_version || candidate_version == prior_version))
	if len(candidate_version) == 0 {
		return current_version, current_owned, removed_prior
	}
	if len(current_version) == 0 {
		return candidate_version, candidate_owned, removed_prior
	}
	if current_version == candidate_version {
		return current_version, current_owned || candidate_owned, removed_prior
	}
	if current_owned != candidate_owned {
		if candidate_owned {
			return candidate_version, candidate_owned, removed_prior
		}
		return current_version, current_owned, removed_prior
	}
	if len(prior_version) > 0 && candidate_version == prior_version &&
	   current_version != prior_version {
		return candidate_version, candidate_owned, removed_prior
	}
	return current_version, current_owned, removed_prior
}

// merge_deferred_supplement folds a supplement's evidence into dst
// (the main payload or an entry-shaped payload): history flags merge
// settlement-aware, retained/committed/mutation evidence ORs, and
// the retained report path fills an empty one. dst's snapshot and
// identity stay authoritative. A standalone history obligation
// never merges: it is a later operation's record, and folding it
// in would submit its Uninstall as part of this attempt.
@(private)
merge_deferred_supplement :: proc(dst: ^Deferred_Recovery_Payload, src: Deferred_Recovery_Payload) {
	if deferred_supplement_standalone_obligation(src) {
		return
	}
	// A supplement is written by the supervising parent after it
	// attempted to read the report: its existence acknowledges the
	// report and transfers ownership to recovery, so the consumer
	// may delete the report once history settles.
	dst.report_parent_pending = false
	// Judged before the history merge below folds src's own
	// settlement in (see the commitment merge).
	dst_settled_against_commitment := dst.history_install_settled ||
		(dst.target_retained && !dst.target_committed)
	dst.history_install_pending, dst.history_install_settled = merge_history_flags(
		dst.history_install_pending, dst.history_install_settled,
		src.history_install_pending, src.history_install_settled)
	dst.history_uninstall_pending, dst.history_uninstall_settled = merge_history_flags(
		dst.history_uninstall_pending, dst.history_uninstall_settled,
		src.history_uninstall_pending, src.history_uninstall_settled)
	// Commitment evidence merges only into a payload that has not
	// already settled against it: a removal decision persisted in
	// the main payload clears target_committed and settles the
	// Install as not owed (recover_marker_owned_kegs), and a
	// retained-but-uncommitted payload carries that same decision
	// while cleanup is pending. A stale supplement written before
	// the decision must not restore target_committed over it, or
	// the retry preserves (and records an Install for) a keg
	// recovery already decided to remove — the settlement-aware
	// history merge above already refuses to resurrect the
	// pending flag, and the commitment must follow it. A
	// supplement carrying both retained and committed evidence
	// still contributes its commitment.
	dst.target_retained = dst.target_retained || src.target_retained
	if !dst_settled_against_commitment {
		dst.target_committed = dst.target_committed || src.target_committed
	}
	dst.attempt_mutated = dst.attempt_mutated || src.attempt_mutated
	dst.removal_in_progress = dst.removal_in_progress || src.removal_in_progress
	dst.force = dst.force || src.force
	if len(dst.snapshot_name) == 0 && len(src.snapshot_name) > 0 {
		delete(dst.snapshot_name)
		delete(dst.snapshot_failed_version)
		delete(dst.snapshot_old_linked_version)
		delete(dst.snapshot_old_prefix_opt)
		delete(dst.snapshot_old_hb_opt)
		delete(dst.snapshot_old_version)
		dst.snapshot_name = strings.clone(src.snapshot_name)
		dst.snapshot_failed_version = strings.clone(src.snapshot_failed_version)
		dst.snapshot_old_linked_version = strings.clone(src.snapshot_old_linked_version)
		dst.snapshot_old_prefix_opt = strings.clone(src.snapshot_old_prefix_opt)
		dst.snapshot_old_hb_opt = strings.clone(src.snapshot_old_hb_opt)
		dst.snapshot_old_version = strings.clone(src.snapshot_old_version)
		dst.snapshot_inspection_failed = src.snapshot_inspection_failed
		dst.snapshot_selection_generation = src.snapshot_selection_generation
	}
	if len(dst.result_file) == 0 && len(src.result_file) > 0 {
		delete(dst.result_file, context.allocator)
		dst.result_file = strings.clone(src.result_file, context.allocator)
	}
	if len(dst.history_event_id) == 0 && len(src.history_event_id) > 0 {
		delete(dst.history_event_id, context.allocator)
		dst.history_event_id = strings.clone(src.history_event_id, context.allocator)
	}
	if len(dst.version) == 0 && len(src.version) > 0 {
		delete(dst.version, context.allocator)
		dst.version = strings.clone(src.version, context.allocator)
	}
	{
		prior := dst.old_version if len(dst.old_version) > 0 else src.old_version
		merged_version, merged_owned, merged_prior := merge_removed_facts(
			dst.removed_version, dst.removed_ubrew_owned, dst.removed_prior,
			src.removed_version, src.removed_ubrew_owned, src.removed_prior, prior)
		if merged_version != dst.removed_version {
			delete(dst.removed_version, context.allocator)
			dst.removed_version = strings.clone(merged_version, context.allocator)
		}
		dst.removed_ubrew_owned = merged_owned
		dst.removed_prior = merged_prior
	}
	// old_version is deliberately not filled from the supplement:
	// dst is the child's payload, whose lock-time prior version is
	// authoritative even when empty (a fresh install). The
	// supplement carries the parent's pre-batch snapshot, and
	// substituting it would make the commitment check look for a
	// parked backup this attempt never created.
}

// has_pending_deferred_recovery reports whether persisted recovery
// payloads exist for name (or the directory cannot be enumerated, in
// which case payloads may exist unseen). The install job filter uses
// it so an incomplete keg accepted as already installed cannot skip
// recovery: affected jobs stay queued and the kernel consumes the
// payload under the formula lock before its installed check.
has_pending_deferred_recovery :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	candidate_paths, scan_ok := deferred_recovery_candidate_paths(installer.UBREW_ROOT, name)
	if !scan_ok {
		return true
	}
	// A legacy-key file proven to belong to the colliding other
	// formula is not this formula's pending recovery; anything
	// else (own, unreadable, invalid) counts, as before.
	for path in candidate_paths {
		if payload, ok, _, foreign_record := load_deferred_recovery_ex(path, name); ok {
			destroy_deferred_recovery_payload(&payload)
			return true
		} else if !foreign_record {
			return true
		}
	}
	supplement_paths, _, supplement_ok := deferred_supplement_paths(installer.UBREW_ROOT, name)
	if !supplement_ok {
		return true
	}
	for path in supplement_paths {
		if payload, ok, _, foreign_record := load_deferred_recovery_ex(path, name); ok {
			destroy_deferred_recovery_payload(&payload)
			return true
		} else if !foreign_record {
			return true
		}
	}
	return false
}

// retained_report_evidence re-reads a child result report retained
// because the parent could not read it when queueing recovery.
// committed is attempt-owned evidence the kernel committed version
// (the fresh-install proof no on-disk signal can replace);
// read_failed means the report is still inconclusive and recovery
// must retain report and payload instead of running destructively
// with target_committed=false. A report that has since vanished or
// carries no committed version is conclusive absence of that
// evidence, not a failure.
@(private)
retained_report_evidence :: proc(result_file, version: string) -> (report: Install_Kernel_Report, present, committed, read_failed: bool) {
	if len(result_file) == 0 {
		return report, false, false, false
	}
	failed: bool
	report, present, failed = parse_install_result_file(result_file)
	if failed {
		return report, present, false, true
	}
	committed = len(version) > 0 && report.committed_version == version
	return report, present, committed, false
}

// destroy_retained_report frees a retained_report_evidence report's
// owned strings.
@(private)
destroy_retained_report :: proc(report: ^Install_Kernel_Report) {
	delete(report.removed_version, context.allocator)
	delete(report.prior_version, context.allocator)
	delete(report.committed_version, context.allocator)
	report^ = {}
}

// deferred_history_event_id is the attempt-specific identity base
// for deferred history events: formula, child PID, and the retained
// result report's basename (a per-job temp file, unique to this
// attempt and carried identically on the payload, supplement, and
// in-memory entry). Deriving it from durable attempt fields means
// every consumer of the same attempt computes the same identity
// without a separate generation/persistence step, while a later
// attempt — even one reusing the child PID — has a different report
// file and therefore different events. Temp-allocated.
@(private)
deferred_history_event_id :: proc(name: string, pid: posix.pid_t, result_file: string) -> string {
	return fmt.tprintf("deferred:%s:%d:%s", name, pid, report_basename(result_file))
}

// new_history_event_id mints a unique history identity base for
// one in-process installation attempt. The atomic sequence makes
// attempts within a process distinct (`reinstall foo foo`, legacy
// pool tasks for the same formula); the nanosecond timestamp
// makes a later process that reuses the PID distinct from the
// attempt whose payload it consumed. Temp-allocated; the payload
// persists it (history_event_id) so retries reuse it unchanged.
@(private)
new_history_event_id :: proc(name: string) -> string {
	seq := intrinsics.atomic_add(&deferred_recovery_tmp_counter, i64(1))
	return fmt.tprintf("deferred:%s:%d:attempt-%d-%d", name, os.get_pid(), time.time_to_unix_nano(time.now()), seq)
}

// payload_history_event_id is the identity base a payload's
// deferred history settles under: its persisted per-attempt
// identity when present, else the result-report derivation
// (supervised and legacy payloads).
// uninstall_event_id is the stable identity of one removal
// event: version-scoped, so the same removal keeps its ID
// whether it settles through the merged slot, the
// owned-obligation branch, batch submission, or a direct
// standalone/DAG submission, while different removals of one
// attempt stay distinct. An unscoped ID let a retry whose
// evidence source changed (early report gone, payload facts
// only) record the same Uninstall twice.
@(private)
uninstall_event_id :: proc(event_id_base, version: string) -> string {
	return fmt.tprintf("%s:uninstall:%s", event_id_base, version)
}

@(private)
payload_history_event_id :: proc(payload: Deferred_Recovery_Payload) -> string {
	if len(payload.history_event_id) > 0 {
		return payload.history_event_id
	}
	return deferred_history_event_id(payload.name, posix.pid_t(payload.pid), payload.result_file)
}

// merge_history_flags merges one deferred-history flag pair:
// settlement by any consumer wins over a stale pending flag from
// another copy of the same attempt, while newly pending work (no
// settlement recorded) is preserved.
@(private)
merge_history_flags :: proc(dst_pending, dst_settled, src_pending, src_settled: bool) -> (pending, settled: bool) {
	settled = dst_settled || src_settled
	pending = (dst_pending || src_pending) && !settled
	return pending, settled
}

// submit_pending_deferred_history records the history event(s) the
// parent owed this attempt but could not submit (see
// Deferred_Install_Reap.history_install_pending), now that the
// retained report is readable. It mirrors the batch-end history
// rules for a failed-but-committed child: Uninstall names the
// removed keg only when the report proves a completed ubrew-owned
// removal recovery did not restore/preserve; Install/Upgrade
// requires committed evidence for the target — the report's
// committed_version matching it, or target_committed, the
// attempt-owned commitment evidence retained with the pending
// history (version report + report-failure exit, or a clean exit,
// validated by the parent when it deferred) — and recovery not to
// have removed that keg, with a proven prior removal turning the
// Upgrade into an Install. The retained evidence matters when a
// successful child's early removal report never gained a
// committed_version because its later report writes failed: the
// readable report then supplies only the removal facts, and
// rejecting the Install on the missing field would record only
// the Uninstall for a replacement that remains installed. The caller must
// submit before discarding the report/payload. Submission is
// idempotent across an interrupted acknowledgement: saving an event
// and clearing its pending flag are separate writes, so each event
// carries an attempt-specific event_id (event_id_base + kind) that
// history.record deduplicates — a retry after the acknowledgement
// write failed (or the process died between the two) settles
// without appending the event again. The batch outcome stays Failed:
// recording history does not retroactively succeed the batch.
// Returns which pending flags are settled: an event that was not
// owed under the rules above, or whose history write persisted. A
// persistence failure (e.g. history.json readable but not writable)
// leaves its flag unsettled; the caller must retain the payload,
// report, and that flag for retry instead of discarding the only
// evidence of the event. Settled flags clear individually so a
// retry never resubmits an event that did persist.
@(private)
submit_pending_deferred_history :: proc(name, version, old_version: string, install_pending, uninstall_pending: bool, report: Install_Kernel_Report, present: bool, rec: Marker_Recovery, event_id_base: string, target_committed: bool, payload_removed_version := "", payload_removed_owned := false, payload_removed_prior := false) -> (install_settled, uninstall_settled: bool) {
	install_settled = !install_pending
	uninstall_settled = !uninstall_pending
	// Removal facts come from the report when it survives; the
	// payload's durable copy (written by the child at completion)
	// stands in when the parent's report temp file is gone, so a
	// supervisor death plus temp cleanup cannot degrade an
	// Upgrade to an Install or lose the Uninstall. A conclusively
	// absent report with no payload facts proves no removal, so
	// the Uninstall settles as not owed below; retained
	// commitment evidence (target_committed) can still prove the
	// Install, with old_version as the prior version.
	removed_existing := present && report.removed_existing
	removed_version := report.removed_version if removed_existing else ""
	removed_owned := report.removed_ubrew_owned if removed_existing else false
	// The retained report's prior_version is the lock-time
	// snapshot; the caller's old_version can be a stale batch
	// snapshot a concurrent install superseded. Prefer the
	// report's whenever it is present, for both the removal-fact
	// merge below and the Install/Upgrade classification.
	prior_version := report.prior_version if present else old_version
	// Merge the payload's durable removal facts with the same
	// prior-version preference as mark_removed_version: an early
	// report can name an older keg removed first (foreign
	// version 1) while the payload records the prior version 2
	// removed afterwards, its later report writes having
	// failed. Accepting the early report alone would record no
	// Uninstall for the prior version and turn the replacement
	// into an Upgrade from the deleted keg. Version and
	// ownership stay paired from whichever source wins.
	merged_version, merged_owned, merged_removed_prior := merge_removed_facts(
		removed_version, removed_owned,
		present && report.removed_existing && report.removed_prior,
		payload_removed_version, payload_removed_owned, payload_removed_prior,
		prior_version)
	if len(merged_version) > 0 {
		removed_existing = true
		removed_version = merged_version
		removed_owned = merged_owned
	}
	writer: History_Writer
	if uninstall_pending {
		// A durable owned-removal fact the merge above
		// superseded (a foreign prior removal won the single
		// slot) still owes its Uninstall: submit it under a
		// version-scoped event ID so it cannot deduplicate
		// against the merged fact's Uninstall.
		owned_obligation := ""
		if payload_removed_owned && len(payload_removed_version) > 0 &&
		   payload_removed_version != removed_version {
			owned_obligation = payload_removed_version
		} else if present && report.removed_existing && report.removed_ubrew_owned &&
		   len(report.removed_version) > 0 && report.removed_version != removed_version {
			// The report's owned removal likewise survives a
			// foreign prior removal winning the merged slot.
			owned_obligation = report.removed_version
		}
		uninstall_settled = true
		if len(owned_obligation) > 0 &&
		   !preservation_suppresses_uninstall(rec.restored_old_version, rec.old_keg_preserved, rec.preserved_version, owned_obligation) {
			uninstall_settled = history_writer_submit(&writer, History_Op{kind = .Uninstall, name = name, version = owned_obligation, event_id = uninstall_event_id(event_id_base, owned_obligation)})
		}
		if uninstall_settled && removed_existing && removed_owned &&
		   len(removed_version) > 0 &&
		   !preservation_suppresses_uninstall(rec.restored_old_version, rec.old_keg_preserved, rec.preserved_version, removed_version) {
			uninstall_settled = history_writer_submit(&writer, History_Op{kind = .Uninstall, name = name, version = removed_version, event_id = uninstall_event_id(event_id_base, removed_version)})
		}
	}
	// Gate on the Uninstall settling first: history_writer_submit
	// keeps no state between calls, so submitting Install/Upgrade
	// after a failed Uninstall would let it persist ahead of the
	// retried Uninstall. install_settled stays false meanwhile,
	// keeping the payload and report pending for the retry. The
	// exception is a target recovery already removed: its Install
	// is unowed regardless of the Uninstall, so settle that
	// decision now — otherwise the retained payload (still
	// carrying target_committed) retries after the target is
	// absent, removed_target reads false, and the Install for the
	// deleted keg submits once the Uninstall succeeds.
	if install_pending && (rec.removed_target || uninstall_settled) {
		if len(version) > 0 && (report.committed_version == version || target_committed || rec.committed_target) && !rec.removed_target {
			removed_prior := merged_removed_prior ||
				(removed_existing && len(prior_version) > 0 &&
					removed_version == prior_version)
			if len(prior_version) > 0 && prior_version != version && !removed_prior {
				install_settled = history_writer_submit(&writer, History_Op{kind = .Upgrade, name = name, version = version, old_version = prior_version, event_id = fmt.tprintf("%s:install", event_id_base)})
			} else {
				install_settled = history_writer_submit(&writer, History_Op{kind = .Install, name = name, version = version, event_id = fmt.tprintf("%s:install", event_id_base)})
			}
		} else {
			install_settled = true
		}
	}
	return install_settled, uninstall_settled
}

// remove_consumed_report deletes a recovery payload's report after
// consumption, unless the supervising parent may still need to
// read it (report_parent_pending): then the parent's batch-end
// temp cleanup owns deletion. If that parent died before reading,
// the report is a small temp file left for the OS temp reaper —
// deleting it here would instead destroy the only completion
// evidence a live parent is about to read.
@(private)
remove_consumed_report :: proc(payload: Deferred_Recovery_Payload) {
	if len(payload.result_file) > 0 && !payload.report_parent_pending {
		_ = os.remove(payload.result_file)
	}
}

// apply_in_process_commitment folds this process's in-memory
// committed-version fact into payload before its pending history is
// submitted. A standalone attempt whose pre-mutation payload
// persisted but whose final payload writes (committed-evidence
// update and history-obligation retire) both failed leaves that
// payload at target_committed=false with no result report: without
// the fact, settlement reads the healthy keg as superseded and
// settles the owed Install as not owed, and the caller — history
// handled, nothing reported failed — succeeds with the event lost.
// The fact is scoped to this attempt: the payload must belong to
// this process, name the committed version, and carry the attempt's
// identity (its history_event_id, or its result report when the
// attempt has no event identity), so a stale or other-process
// payload — including an earlier same-version attempt in this
// process — can never claim the commitment. An uninstall-only
// payload never gains commitment (its Install was already settled
// or never owed), and a retained failed target is never committed.
// Applied in memory only: every settlement branch that retains the
// payload re-persists it, carrying target_committed=true durably,
// and a branch that cannot settle returns false so the caller
// reports the obligation unsettled instead of plain success.
@(private)
apply_in_process_commitment :: proc(payload: ^Deferred_Recovery_Payload, committed_version, committed_event_id, committed_result_file: string) {
	if len(committed_version) == 0 || payload.target_committed || payload.target_retained {
		return
	}
	if payload.pid != i64(os.get_pid()) || payload.version != committed_version {
		return
	}
	identity_matches := (len(committed_event_id) > 0 && payload.history_event_id == committed_event_id) ||
		(len(committed_event_id) == 0 && len(committed_result_file) > 0 && payload.result_file == committed_result_file)
	if !identity_matches {
		return
	}
	if payload.history_uninstall_pending && !payload.history_install_pending {
		return
	}
	payload.target_committed = true
}

// apply_in_process_removal folds this process's in-memory
// completed-removal facts into payload before its pending
// history is submitted, under the same identity checks as
// apply_in_process_commitment. A standalone forced version
// switch whose final payload writes both failed (after the old
// keg was deleted) leaves the surviving pre-parking payload
// with both history flags pending but no removal facts, and
// retire_standalone_recovery leaves history_failed false
// because an earlier obligation was retained — so the
// acknowledgement settled the Uninstall as not owed and the
// removal event was silently lost while the command reported
// success. Merging the facts here records the Uninstall (ahead
// of the Install, as submit_pending_deferred_history orders
// them); a settlement branch that retains the payload
// re-persists it with the facts durable, and one that cannot
// settle returns false so the caller reports the obligation
// unsettled instead of plain success. Facts already durable on
// the payload win: they were written by the attempt itself and
// may name the prior version a later in-memory summary does
// not. An already-settled Uninstall is never re-pended. A
// foreign keg's removal merges too: no Uninstall row is owed
// for it (submit_pending_deferred_history keeps that ownership
// check, and history_uninstall_pending is set only for owned
// removals), but dropping the fact made settlement record an
// Upgrade from the deleted foreign keg instead of the Install
// the direct path records.
@(private)
apply_in_process_removal :: proc(payload: ^Deferred_Recovery_Payload, removed_version: string, removed_owned: bool, committed_event_id, committed_result_file: string, removed_prior := false) {
	if len(removed_version) == 0 && !removed_prior {
		return
	}
	if payload.pid != i64(os.get_pid()) {
		return
	}
	identity_matches := (len(committed_event_id) > 0 && payload.history_event_id == committed_event_id) ||
		(len(committed_event_id) == 0 && len(committed_result_file) > 0 && payload.result_file == committed_result_file)
	if !identity_matches {
		return
	}
	if removed_prior {
		// The prior removal is its own fact: it must survive
		// whichever version keeps the removed_version slot.
		payload.removed_prior = true
	}
	if len(removed_version) == 0 {
		return
	}
	merged_version, merged_owned, merged_prior := merge_removed_facts(
		payload.removed_version, payload.removed_ubrew_owned, payload.removed_prior,
		removed_version, removed_owned, removed_prior, payload.old_version)
	if merged_version != payload.removed_version {
		delete(payload.removed_version, context.allocator)
		payload.removed_version = strings.clone(merged_version, context.allocator)
	}
	payload.removed_ubrew_owned = merged_owned
	payload.removed_prior = merged_prior
	if merged_owned && !payload.history_uninstall_settled {
		payload.history_uninstall_pending = true
	}
}

// consume_deferred_recovery applies persisted recovery payloads for
// name. The caller must hold the formula install lock: that is what
// makes the marker ownership checks sound against a competitor, and
// it serializes consumption with the install that follows, so an
// incomplete target is removed before the already-installed check
// can mistake it for a completed keg. Each payload file is deleted
// after it is applied (or found unusable); other attempts' files are
// untouched. Returns false when a recovery could not complete (owned
// incomplete target not removable): its payload is retained for the
// next attempt and the caller must not proceed to the
// already-installed check. committed_version/committed_event_id/
// committed_result_file carry the calling attempt's in-memory
// commitment fact (see apply_in_process_commitment), and
// removed_version/removed_owned its completed-removal facts
// (see apply_in_process_removal); other callers leave them
// empty and settlement relies on persisted evidence.
consume_deferred_recovery :: proc(name: string, committed_version := "", committed_event_id := "", committed_result_file := "", removed_version := "", removed_owned := false, removed_prior := false) -> bool {
	if len(name) == 0 {
		return true
	}
	complete := true
	// history_barrier: strict operation ordering across records.
	// Records settle oldest-first (main payloads, then orphan
	// supplements); once an earlier record's history remains
	// unsettled — submission failed, its report/payload is
	// unreadable, or recovery retained it with flags pending —
	// no later record in this pass may settle, or a queued
	// removal Uninstall could leapfrog a still-pending Install
	// if history recovers mid-pass. Later records are left
	// untouched for the next pass, which retries in order.
	history_barrier := false
	if _, _, supplement_scan_ok := deferred_supplement_paths(installer.UBREW_ROOT, name); !supplement_scan_ok {
		fmt.eprintf("Error: could not enumerate deferred recovery supplements for %s; refusing to install until recovery state can be inspected\n", name)
		return false
	}
	candidate_paths, scan_ok := deferred_recovery_candidate_paths(installer.UBREW_ROOT, name)
	if !scan_ok {
		// The recovery directory could not be enumerated: persisted
		// payloads may exist that this scan never saw. Block the install
		// rather than let the already-installed check mistake an
		// incomplete keg for a completed one.
		fmt.eprintf("Error: could not enumerate deferred recovery directory for %s; refusing to install until recovery state can be inspected\n", name)
		return false
	}
	for path in candidate_paths {
		if history_barrier {
			break
		}
		payload, ok, read_failed, foreign_record := load_deferred_recovery_ex(path, name)
		if foreign_record {
			// Another formula's record reached through the
			// legacy flattened key collision: not this
			// formula's recovery, and never deleted here.
			continue
		}
		if !ok {
			if read_failed {
				// Valid payload may be temporarily unreadable: deleting
				// it would let the already-installed check mistake the
				// incomplete target for a completed keg. Retain and
				// report incomplete so the caller does not proceed.
				// Its history state is unknown, so later records
				// must not settle around it either.
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: deferred recovery payload %s unreadable; retaining for retry\n", path)
			} else {
				fmt.eprintf("Warning: discarding unusable deferred recovery payload %s\n", path)
				_ = os.remove(path)
			}
			continue
		}
		// Merge supplement records for this attempt (evidence a
		// lock-blocked parent could not write into the child's
		// payload: pending history, retained report path) and
		// persist the merged payload before retiring them, so
		// the evidence is durable in exactly one place. An
		// unreadable supplement or a failed merged persist
		// retains everything untouched for retry.
		supplements, supplement_read_failed := load_deferred_supplements(installer.UBREW_ROOT, name, posix.pid_t(payload.pid))
		if supplement_read_failed {
			complete = false
			history_barrier = true
			fmt.eprintf("Warning: deferred recovery supplement for %s unreadable; retaining for retry\n", name)
			destroy_deferred_supplements(&supplements)
			destroy_deferred_recovery_payload(&payload)
			continue
		}
		// Standalone history obligations at this PID (a removal
		// queued behind this attempt) are distinct later
		// records: they neither merge into this payload nor
		// retire with it, and settle in the orphan pass below
		// once this payload is gone — or not at all this pass
		// when the barrier trips.
		merged_supplements := 0
		for supplement in supplements {
			if deferred_supplement_standalone_obligation(supplement.payload) {
				continue
			}
			if deferred_supplement_identity_mismatch(supplement.payload, payload) {
				// A different attempt's supplement at this PID
				// (recycled PID): never merge or retire it with
				// this payload; the orphan pass settles it once
				// this main payload is gone.
				continue
			}
			merge_deferred_supplement(&payload, supplement.payload)
			merged_supplements += 1
		}
		if merged_supplements > 0 {
			if !persist_payload_to_path(path, payload) {
				complete = false
				if payload.history_install_pending || payload.history_uninstall_pending {
					history_barrier = true
				}
				fmt.eprintf("Warning: could not persist merged deferred recovery for %s; retaining supplements for retry\n", name)
				destroy_deferred_supplements(&supplements)
				destroy_deferred_recovery_payload(&payload)
				continue
			}
			for supplement in supplements {
				if !deferred_supplement_standalone_obligation(supplement.payload) &&
				   !deferred_supplement_identity_mismatch(supplement.payload, payload) {
					_ = os.remove(supplement.path)
				}
			}
		}
		destroy_deferred_supplements(&supplements)
		// Fold this attempt's in-memory commitment into its own
		// payload before any settlement branch submits pending
		// history (see apply_in_process_commitment): the final
		// payload writes may have failed, leaving the
		// pre-mutation payload uncommitted with no report.
		committed_before := payload.target_committed
		// Own the snapshot: apply_in_process_removal may free
		// payload.removed_version, and comparing against the
		// alias afterwards reads freed storage.
		removed_before := strings.clone(payload.removed_version, context.allocator)
		defer delete(removed_before, context.allocator)
		removed_owned_before := payload.removed_ubrew_owned
		removed_prior_before := payload.removed_prior
		uninstall_pending_before := payload.history_uninstall_pending
		apply_in_process_commitment(&payload, committed_version, committed_event_id, committed_result_file)
		apply_in_process_removal(&payload, removed_version, removed_owned, committed_event_id, committed_result_file, removed_prior)
		if payload.target_committed != committed_before ||
		   payload.removed_version != removed_before ||
		   payload.removed_ubrew_owned != removed_owned_before ||
		   payload.removed_prior != removed_prior_before ||
		   payload.history_uninstall_pending != uninstall_pending_before {
			// Persist the folded facts before any retention
			// branch below (unreadable report, superseded
			// selection): they exist only in this process's
			// memory, and retaining the on-disk payload
			// without them discards the removal/commitment
			// evidence the retry must settle from. A failed
			// persist leaves the obligation unsettled
			// (complete=false, barrier set) even if a later
			// branch would otherwise report success.
			if !persist_payload_to_path(path, payload) {
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: could not persist in-process history facts for %s; retaining recovery for retry\n", name)
			}
		}
		// Read the retained report up front: pending history owed
		// from it must be submitted before any discard below, and a
		// still-unreadable report retains the payload while history
		// is pending even when committed evidence is already known.
		report: Install_Kernel_Report
		report_present, report_committed, report_failed := false, false, false
		if len(payload.result_file) > 0 {
			report, report_present, report_committed, report_failed =
				retained_report_evidence(payload.result_file, payload.version)
		}
		history_pending := payload.history_install_pending || payload.history_uninstall_pending
		if !payload.removal_in_progress &&
		   (deferred_recovery_superseded(name, payload.version, posix.pid_t(payload.pid)) ||
		    deferred_recovery_third_selection(payload)) {
			// A competitor already applied this attempt's recovery
			// and committed a healthy selection (the target version,
			// or a third version this attempt never touched), and
			// this payload was published after that consumption by
			// a parent that could not take the formula lock.
			// Applying it now would recreate consumed recovery
			// state (e.g. target_retained) over the healthy keg
			// and block later installs; discard it instead. Pending
			// history is submitted first (the healthy selection is
			// the committed keg); while the report is unreadable
			// the payload is retained untouched for a later pass
			// rather than discarding the only history evidence.
			if history_pending && report_failed {
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: retained install report %s for %s unreadable; retaining recovery for retry\n", payload.result_file, name)
				destroy_retained_report(&report)
				destroy_deferred_recovery_payload(&payload)
				continue
			}
			if history_pending {
				// Fold report-proven commitment into the payload
				// before submitting/persisting, so a history
				// failure retains it durably instead of relying
				// on the report surviving to the retry.
				if report_committed && !(payload.history_uninstall_pending && !payload.history_install_pending) {
					payload.target_committed = true
				}
				install_settled, uninstall_settled := submit_pending_deferred_history(name, payload.version, payload.old_version,
					payload.history_install_pending, payload.history_uninstall_pending,
					report, report_present, Marker_Recovery{},
					payload_history_event_id(payload), payload.target_committed, payload.removed_version, payload.removed_ubrew_owned, payload.removed_prior)
				if !install_settled || !uninstall_settled {
					// History write failed: retain payload and
					// report with only the unsettled flags.
					if payload.history_install_pending && install_settled {
						payload.history_install_settled = true
					}
					if payload.history_uninstall_pending && uninstall_settled {
						payload.history_uninstall_settled = true
					}
					payload.history_install_pending = payload.history_install_pending && !install_settled
					payload.history_uninstall_pending = payload.history_uninstall_pending && !uninstall_settled
					_ = persist_deferred_recovery(installer.UBREW_ROOT, payload)
					complete = false
					history_barrier = true
					fmt.eprintf("Warning: could not persist pending history for %s; retaining recovery for retry\n", name)
					destroy_retained_report(&report)
					destroy_deferred_recovery_payload(&payload)
					continue
				}
			}
			_ = os.remove(path)
			remove_consumed_report(payload)
			destroy_retained_report(&report)
			destroy_deferred_recovery_payload(&payload)
			continue
		}
		if len(payload.result_file) > 0 {
			// Retained unreadable report: still unreadable (and no
			// already-validated committed evidence, or history
			// still owed from it) retains payload and report for
			// retry; a committed version preserves the keg. An
			// uninstall-only pending payload's report is retained
			// solely for its removal facts after the target was
			// already removed: its committed_version must not
			// resurrect target_committed over a recreated keg.
			if report_failed && (!payload.target_committed || history_pending) {
				complete = false
				if history_pending {
					history_barrier = true
				}
				fmt.eprintf("Warning: retained install report %s for %s unreadable; retaining recovery for retry\n", payload.result_file, name)
				destroy_retained_report(&report)
				destroy_deferred_recovery_payload(&payload)
				continue
			}
			if report_committed && !(payload.history_uninstall_pending && !payload.history_install_pending) {
				payload.target_committed = true
			}
		}
		// The payload as loaded is the durable evidence state:
		// target_retained on it is already persisted, so the
		// pre-link-removal gate only has to persist when it is
		// not yet set (or refresh attempt_mutated).
		rec := recover_marker_owned_kegs(
			name, payload.version, payload.old_version,
			fmt.tprintf("%d", payload.pid),
			payload.target_retained, payload.target_committed,
			&payload, payload.target_retained,
		)
		attempt_mutated := payload.attempt_mutated || payload.removal_in_progress || rec.removed_target ||
			rec.restored_backup || rec.target_marker_owned || rec.parked_marker_owned
		repair_pending := false
		// While an incomplete target keg is retained, prefix repair must
		// wait: recreating its opt links/record would let the next
		// recovery pass mistake it for a committed replacement.
		if attempt_mutated && !rec.incomplete && !install_committed_unless_removal(name, payload.version, "", rec, payload.removal_in_progress) {
			repair_pending = !repair_prefix_links_after_failure(Keg_Repair_Snapshots{
				name = name,
				failed_version = payload.snapshot_failed_version,
				old_linked_version = payload.snapshot_old_linked_version,
				old_prefix_opt_target = payload.snapshot_old_prefix_opt,
				old_hb_opt_target = payload.snapshot_old_hb_opt,
				old_version = payload.snapshot_old_version,
				inspection_failed = payload.snapshot_inspection_failed,
				selection_generation = payload.snapshot_selection_generation,
			})
		}
		if rec.removed_target || rec.restored_backup {
			fmt.printf("==> Recovered deferred install state for %s\n", name)
		}
		if rec.incomplete || repair_pending {
			complete = false
			// Persist this pass's evidence before retaining the
			// payload, incomplete passes included: cleanup may
			// have removed links and then failed inspection,
			// retaining the target, while repair was skipped
			// precisely because recovery is incomplete. Without
			// the updated target_retained on disk, the retry —
			// access restored, record and opt links surviving —
			// takes the committed-replacement branch, skips
			// repair, and consumes the payload with the links
			// removed on the first pass still absent. Mutation
			// evidence likewise: keg markers this attempt owned
			// may already be consumed, so the payload must carry
			// it or the retry would skip the pending repair.
			// Caller holds the formula lock, so this rewrite is
			// serialized with consumption.
			payload.attempt_mutated = attempt_mutated || repair_pending
			if rec.removed_target {
				// The retained keg is gone; only the link
				// repair is still pending. Committed evidence
				// for the removed keg must not carry over to
				// whatever a competitor recreates at its path.
				// Pending history is settled now, before the
				// report is discarded (the helper records no
				// Install for a removed target, only a proven
				// Uninstall), and the flags clear so the retry
				// cannot submit it twice.
				history_settled := true
				if history_pending && !report_failed {
					install_settled, uninstall_settled := submit_pending_deferred_history(name, payload.version, payload.old_version,
						payload.history_install_pending, payload.history_uninstall_pending,
						report, report_present, rec,
						payload_history_event_id(payload), payload.target_committed, payload.removed_version, payload.removed_ubrew_owned, payload.removed_prior)
					if payload.history_install_pending && install_settled {
						payload.history_install_settled = true
					}
					if payload.history_uninstall_pending && uninstall_settled {
						payload.history_uninstall_settled = true
					}
					payload.history_install_pending = payload.history_install_pending && !install_settled
					payload.history_uninstall_pending = payload.history_uninstall_pending && !uninstall_settled
					history_settled = install_settled && uninstall_settled
				}
				payload.target_retained = false
				payload.target_committed = false
				if !payload.history_install_pending {
					// The removed target's Install is settled
					// (recorded, or not owed) even when it
					// was never pending in this payload: the
					// settled state stops a stale supplement
					// merge from restoring its commitment
					// over the removal (see
					// merge_deferred_supplement).
					payload.history_install_settled = true
				}
				if history_settled && len(payload.result_file) > 0 {
					remove_consumed_report(payload)
					delete(payload.result_file, context.allocator)
					payload.result_file = ""
					payload.report_parent_pending = false
				}
			} else if rec.committed_target {
				payload.target_committed = true
				payload.target_retained = false
			} else if rec.retained_target {
				payload.target_retained = true
			}
			if !persist_deferred_recovery(installer.UBREW_ROOT, payload) {
				fmt.eprintf("Warning: could not persist updated deferred recovery evidence for %s; retaining %s for retry\n", name, path)
			}
			if payload.history_install_pending || payload.history_uninstall_pending {
				// This record's history is still owed (not
				// submitted, or submission failed above): later
				// records must not settle around it this pass.
				history_barrier = true
			}
			fmt.eprintf("Warning: deferred recovery for %s incomplete; retaining %s for retry\n", name, path)
		} else {
			// Recovery complete: submit any history the parent
			// owed this attempt before discarding the report
			// and payload that prove it, exactly once.
			history_settled := true
			if history_pending && !report_failed {
				install_settled, uninstall_settled := submit_pending_deferred_history(name, payload.version, payload.old_version,
					payload.history_install_pending, payload.history_uninstall_pending,
					report, report_present, rec,
					payload_history_event_id(payload), payload.target_committed, payload.removed_version, payload.removed_ubrew_owned, payload.removed_prior)
				if payload.history_install_pending && install_settled {
					payload.history_install_settled = true
				}
				if payload.history_uninstall_pending && uninstall_settled {
					payload.history_uninstall_settled = true
				}
				payload.history_install_pending = payload.history_install_pending && !install_settled
				payload.history_uninstall_pending = payload.history_uninstall_pending && !uninstall_settled
				history_settled = install_settled && uninstall_settled
			}
			if !history_settled {
				// Recovery applied but its history event did not
				// persist: retain payload and report (flags above
				// carry only the unsettled event) for retry. Carry
				// recovery-proven commitment into the retained
				// payload: the marker that proved it is already
				// gone, so the retry's superseded branch must not
				// settle the Install as not owed.
				if rec.committed_target && !rec.removed_target {
					payload.target_committed = true
					payload.target_retained = false
				}
				if rec.removed_target {
					// As in the incomplete branch above and
					// the drain: committed evidence for the
					// removed keg must not carry over to a
					// recreated keg (or resurrect its
					// Install on the retry).
					payload.target_committed = false
					payload.target_retained = false
				}
				// Keg recovery is complete; only history
				// remains. Persist that history-only state:
				// retaining attempt_mutated/removal_in_progress
				// would make a later uninstall refuse to
				// remove the recovered keg solely because
				// history is still pending.
				payload.attempt_mutated = false
				payload.removal_in_progress = false
				_ = persist_deferred_recovery(installer.UBREW_ROOT, payload)
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: could not persist pending history for %s; retaining recovery for retry\n", name)
			} else {
				_ = os.remove(path)
				remove_consumed_report(payload)
			}
		}
		destroy_retained_report(&report)
		destroy_deferred_recovery_payload(&payload)
	}
	// Orphan supplements: records whose main payload is gone
	// (consumed by a competitor between the lock-blocked parent's
	// existed check and its supplement write, or retired by the
	// drain), plus standalone history obligations whose main
	// payload settled and was retired above. Their owed history
	// still settles here, oldest first, exactly once via
	// event-id deduplication; a supplement whose main payload
	// still exists was retained above and is left for its merge
	// (or, for a standalone obligation, for the pass after that
	// payload settles). The history barrier applies across the
	// boundary: nothing here settles while an earlier record's
	// history is still owed.
	if history_barrier {
		return complete
	}
	orphans, orphan_read_failed := load_deferred_supplements(installer.UBREW_ROOT, name, 0)
	if orphan_read_failed {
		// An unreadable record's position in the order is
		// unknown; settling the readable ones around it could
		// leapfrog its history, so settle none this pass.
		complete = false
		fmt.eprintf("Warning: deferred recovery supplement for %s unreadable; retaining for retry\n", name)
		destroy_deferred_supplements(&orphans)
		return complete
	}
	for &orphan in orphans {
		if history_barrier {
			break
		}
		payload := &orphan.payload
		if deferred_recovery_main_exists(installer.UBREW_ROOT, name, posix.pid_t(payload.pid)) {
			continue
		}
		orphan_rec := Marker_Recovery{}
		owned, unknown := deferred_recovery_markers_owned(name, posix.pid_t(payload.pid))
		if owned || unknown || payload.repair_pending {
			if unknown || ((owned) && deferred_supplement_standalone_obligation(payload^)) {
				// Inspection inconclusive, or a history-only standalone
				// obligation sharing a recycled PID: do not run
				// marker recovery for it; retain until markers clear.
				complete = false
				if payload.history_install_pending || payload.history_uninstall_pending {
					history_barrier = true
				}
				fmt.eprintf("Warning: deferred recovery supplement for %s retained while attempt markers remain\n", name)
				continue
			}
			// Earlier main payload already retired; recover this
			// orphan recovery supplement directly under the formula
			// lock before settling its history so its markers can
			// clear instead of stranding the formula forever. When
			// markers are already gone and only repair_pending
			// remains, skip marker recovery (PID may be recycled)
			// and retry only prefix link repair.
			if owned {
				orphan_rec = recover_marker_owned_kegs(
					name, payload.version, payload.old_version,
					fmt.tprintf("%d", payload.pid),
					payload.target_retained, payload.target_committed,
					payload, payload.target_retained,
				)
			}
			attempt_mutated := payload.attempt_mutated || payload.removal_in_progress ||
				orphan_rec.removed_target || orphan_rec.restored_backup ||
				orphan_rec.target_marker_owned || orphan_rec.parked_marker_owned
			repair_pending := payload.repair_pending
			if (attempt_mutated || payload.repair_pending) && !orphan_rec.incomplete {
				if install_committed_unless_removal(name, payload.version, "", orphan_rec, payload.removal_in_progress) {
					repair_pending = false
				} else {
					repair_pending = !repair_prefix_links_after_failure(Keg_Repair_Snapshots{
						name = name,
						failed_version = payload.snapshot_failed_version,
						old_linked_version = payload.snapshot_old_linked_version,
						old_prefix_opt_target = payload.snapshot_old_prefix_opt,
						old_hb_opt_target = payload.snapshot_old_hb_opt,
						old_version = payload.snapshot_old_version,
						inspection_failed = payload.snapshot_inspection_failed,
						selection_generation = payload.snapshot_selection_generation,
					})
				}
			}
			if orphan_rec.removed_target {
				payload.target_retained = false
				payload.target_committed = false
			} else if orphan_rec.committed_target {
				payload.target_committed = true
				payload.target_retained = false
			} else if orphan_rec.retained_target {
				payload.target_retained = true
			}
			payload.attempt_mutated = attempt_mutated || repair_pending
			payload.repair_pending = repair_pending
			if orphan_rec.incomplete || repair_pending {
				_ = persist_payload_to_path(orphan.path, payload^)
				complete = false
				if payload.history_install_pending || payload.history_uninstall_pending {
					history_barrier = true
				}
				fmt.eprintf("Warning: deferred recovery supplement for %s recovery incomplete; retaining for retry\n", name)
				continue
			}
			if !payload.history_install_pending && !payload.history_uninstall_pending {
				_ = persist_payload_to_path(orphan.path, payload^)
			}
		}
		if payload.removal_pending && deferred_supplement_standalone_obligation(payload^) {
			// Published before its keg deletion: while the
			// formula directory still exists (or cannot be
			// inspected) the deletion is unfinished, so the
			// Uninstall must not settle and later records
			// must not leapfrog it. Confirmed absence proves
			// the deletion completed even if the remover
			// died before clearing removal_pending.
			if inspect_path(fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)) != .Absent {
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: deferred removal for %s unfinished; retaining obligation for retry\n", name)
				continue
			}
		}
		report: Install_Kernel_Report
		report_present, report_committed, report_failed := false, false, false
		if len(payload.result_file) > 0 {
			report, report_present, report_committed, report_failed = retained_report_evidence(payload.result_file, payload.version)
		}
		if report_committed && !(payload.history_uninstall_pending && !payload.history_install_pending) {
			payload.target_committed = true
		}
		committed_before := payload.target_committed
		// Own the snapshot: apply_in_process_removal may free
		// payload.removed_version, and comparing against the
		// alias afterwards reads freed storage.
		removed_before := strings.clone(payload.removed_version, context.allocator)
		defer delete(removed_before, context.allocator)
		removed_owned_before := payload.removed_ubrew_owned
		removed_prior_before := payload.removed_prior
		uninstall_pending_before := payload.history_uninstall_pending
		apply_in_process_commitment(payload, committed_version, committed_event_id, committed_result_file)
		apply_in_process_removal(payload, removed_version, removed_owned, committed_event_id, committed_result_file, removed_prior)
		if payload.target_committed != committed_before ||
		   payload.removed_version != removed_before ||
		   payload.removed_ubrew_owned != removed_owned_before ||
		   payload.removed_prior != removed_prior_before ||
		   payload.history_uninstall_pending != uninstall_pending_before {
			// Persist folded in-memory facts before any
			// retention/discard branch below, as in the main
			// payload pass: retaining the supplement without
			// them discards the only removal evidence, and a
			// failed persist leaves the obligation unsettled.
			if !persist_payload_to_path(orphan.path, payload^) {
				complete = false
				history_barrier = true
				fmt.eprintf("Warning: could not persist in-process history facts for %s; retaining supplement for retry\n", name)
			}
		}
		if !payload.history_install_pending && !payload.history_uninstall_pending {
			_ = os.remove(orphan.path)
			remove_consumed_report(payload^)
			destroy_retained_report(&report)
			continue
		}
		if report_failed {
			complete = false
			history_barrier = true
			fmt.eprintf("Warning: retained install report %s for %s unreadable; retaining supplement for retry\n", payload.result_file, name)
			destroy_retained_report(&report)
			continue
		}
		// A standalone obligation has no attempt report to derive
		// its event identity from; its record filename carries a
		// unique sequence, so two removals queued by the same
		// process stay distinct events while a retry of this
		// record deduplicates against itself.
		event_id_base := payload_history_event_id(payload^)
		if deferred_supplement_standalone_obligation(payload^) && len(payload.history_event_id) == 0 {
			event_id_base = deferred_history_event_id(name, posix.pid_t(payload.pid), orphan.path)
		}
		install_settled, uninstall_settled := submit_pending_deferred_history(name, payload.version, payload.old_version,
			payload.history_install_pending, payload.history_uninstall_pending,
			report, report_present, orphan_rec,
			event_id_base, payload.target_committed, payload.removed_version, payload.removed_ubrew_owned, payload.removed_prior)
		destroy_retained_report(&report)
		if payload.history_install_pending && install_settled {
			payload.history_install_settled = true
		}
		if payload.history_uninstall_pending && uninstall_settled {
			payload.history_uninstall_settled = true
		}
		payload.history_install_pending = payload.history_install_pending && !install_settled
		payload.history_uninstall_pending = payload.history_uninstall_pending && !uninstall_settled
		if payload.history_install_pending || payload.history_uninstall_pending {
			complete = false
			history_barrier = true
			if !persist_payload_to_path(orphan.path, payload^) {
				fmt.eprintf("Warning: could not persist pending history supplement for %s; retaining for retry\n", name)
			}
			continue
		}
		_ = os.remove(orphan.path)
		remove_consumed_report(payload^)
	}
	destroy_deferred_supplements(&orphans)
	return complete
}

// ack_kernel_history_obligation_committed is
// ack_kernel_history_obligation for the standalone caller, carrying
// the attempt's in-memory commitment fact into the consume: when
// the kernel's final payload writes failed, the surviving
// pre-mutation payload is still target_committed=false with no
// result report, and only rep.committed_version (scoped by
// rep.history_event_id / rep.result_file, see
// apply_in_process_commitment) proves the Install is owed.
// handled/settled keep ack_kernel_history_obligation's contract:
// handled=false falls back to direct submission; settled=false
// retains the obligation for the next lock holder and the caller
// must report the history unsettled, never plain success.
@(private)
ack_kernel_history_obligation_committed :: proc(name: string, rep: ^Install_Kernel_Report) -> (handled, settled: bool) {
	if !rep.history_obligation_retained && !has_pending_deferred_recovery(name) {
		return false, false
	}
	lock_fd, lock_ok := acquire_formula_lock(name)
	if !lock_ok {
		fmt.eprintf("Error: could not acquire install lock for %s to record its history\n", name)
		return true, false
	}
	defer posix.close(lock_fd)
	removed_version := rep.removed_version if rep.removed_existing else ""
	return true, consume_deferred_recovery(name, rep.committed_version, rep.history_event_id, rep.result_file, removed_version, rep.removed_ubrew_owned, rep.removed_prior)
}

// prefer_existing_snapshot reports whether the child's persisted
// snapshot should replace the parent's. The child's is the lock-time
// view: a standalone install can change the selection without
// advancing the generation (only link/unlink bump it), so an equal
// generation does not mean both snapshots describe the same selection
// — the complete child snapshot wins ties. A newer generation (a
// link/unlink landed after the parent snapshot) also wins. An
// incomplete child snapshot never replaces a complete parent one.
@(private)
prefer_existing_snapshot :: proc(parent_inspection_failed: bool, parent_generation: i64, existing_inspection_failed: bool, existing_generation: i64) -> bool {
	if existing_inspection_failed {
		return false
	}
	return parent_inspection_failed || existing_generation >= parent_generation
}

// deferred_recovery_markers_owned reports whether any marker for
// this attempt still carries its PID, and whether marker state
// could not be proven. Every target and parked-backup marker in
// the rack is scanned: a forced attempt parks several versions,
// and checking only the old_version backup marker would let a
// healthy later selection supersede recovery while another
// version's backup (whose restore failed earlier) stays parked
// with its marker — discarding the payload would strand that keg
// hidden forever. Enumeration or marker-inspection failure is
// unknown, never absence, so recovery is retained. Caller must
// hold the formula lock.
@(private)
deferred_recovery_markers_owned :: proc(name: string, pid: posix.pid_t) -> (owned: bool, unknown: bool) {
	return deferred_recovery_markers_owned_in(fmt.tprintf("%s/%s", installer.CELLAR_DIR, name), pid)
}

@(private)
deferred_recovery_markers_owned_in :: proc(cellar_dir: string, pid: posix.pid_t) -> (owned: bool, unknown: bool) {
	infos, rerr := os.read_directory_by_path(cellar_dir, -1, context.allocator)
	if rerr != nil {
		// A missing rack holds no markers; any other enumeration
		// failure may hide an owned parked backup.
		return false, rerr != .Not_Exist
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	pid_text := fmt.tprintf("%d", pid)
	for info in infos {
		// .ubrew_bak_<version>.active and
		// .ubrew_target_<version>.active, with a nonempty version.
		version := ""
		if strings.has_prefix(info.name, ".ubrew_bak_") {
			version = info.name[len(".ubrew_bak_"):]
		} else if strings.has_prefix(info.name, ".ubrew_target_") {
			version = info.name[len(".ubrew_target_"):]
		} else {
			continue
		}
		if !strings.has_suffix(version, ".active") {
			continue
		}
		version = version[:len(version) - len(".active")]
		if len(version) == 0 || version == "." || version == ".." {
			continue
		}
		data, merr := os.read_entire_file(fmt.tprintf("%s/%s", cellar_dir, info.name), context.allocator)
		if merr != nil {
			// The marker was just enumerated under the formula
			// lock, so even Not_Exist here is inconclusive (it
			// vanished mid-scan), not proof no owned marker
			// survives.
			unknown = true
			continue
		}
		matches := installer.marker_owner_pid(string(data)) == pid_text
		delete(data, context.allocator)
		if matches {
			owned = true
		}
	}
	return owned, unknown
}

// keg_selection_committed reports whether name/version is a
// completed selection: keg and receipt present, opt links at the
// keg (the last link step), and either the linked-keg record at
// that version or — keg-only installs have no record by design — a
// confirmed absent record with a keg-only receipt for the keg.
@(private)
keg_selection_committed :: proc(name, version: string) -> bool {
	if len(version) == 0 || strings.contains(version, "/") {
		return false
	}
	keg := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, name, version)
	return os.is_dir(keg) &&
		os.is_file(fmt.tprintf("%s/INSTALL_RECEIPT.json", keg)) &&
		keg_record_or_keg_only(name, version, keg) &&
		opt_links_point_to_keg(name, keg)
}

// attempt_stage_cleanup_complete retries removal of this
// attempt's extraction stages (version + PID). Supersession must
// not discard the payload while a stage removal is still
// failing: the payload is the only record naming that stage.
// Returning false keeps recovery alive, and the recovery pass
// (recover_marker_owned_kegs) retries the same cleanup and
// retains the payload while it fails.
@(private)
attempt_stage_cleanup_complete :: proc(name, version: string, pid: posix.pid_t) -> bool {
	if len(version) == 0 {
		return true
	}
	return installer.cleanup_bottle_stages(
		fmt.tprintf("%s/%s", installer.CELLAR_DIR, name),
		version,
		fmt.tprintf("%d", pid),
	)
}

// deferred_recovery_third_selection reports whether a healthy third
// version — neither this attempt's target, its old version, nor its
// snapshot's linked version — is now selected and no marker of this
// attempt survives. That selection was committed after this
// attempt's recovery was already consumed (the payload reached disk
// only via a lock-blocked parent publishing after the fact), so
// applying the payload could only disturb it. Any surviving owned
// marker — including a parked backup for a version other than
// old_version, whose restore failed on an earlier pass — returns
// false instead: recovery then restores the owned backups while
// link repair preserves the newer selection, and the payload is
// retained until that restoration completes. Any doubt returns
// false so recovery is retained. Caller must hold the formula lock.
@(private)
deferred_recovery_third_selection :: proc(payload: Deferred_Recovery_Payload) -> bool {
	if payload.removal_in_progress {
		// Link repair for the partially unlinked original keg is
		// still owed; repair itself preserves a third selection,
		// so discarding the payload here would lose that work.
		return false
	}
	name := payload.name
	// Qualified names (alice/tools/foo) are accepted on the same
	// terms as bare ones: every path joined below (Cellar rack,
	// opt link, linked record) already carries the qualified name
	// as nested components, and deferred_recovery_name_safe keeps
	// a crafted payload from traversing out of those trees.
	// Rejecting slash names here stranded stale qualified
	// payloads that a lock-blocked parent republished after a
	// competitor committed, replaying consumed recovery over the
	// healthy keg at the next consume.
	if !deferred_recovery_name_safe(name) {
		return false
	}
	linked := installer.linked_keg_record_version(name)
	if len(linked) == 0 {
		// No readable record: a keg-only third selection is
		// identified by the opt link instead, with the keg-only
		// receipt and confirmed-absent record as evidence
		// (keg_selection_committed). An unlinked formula's opt
		// link alone does not qualify.
		opt_target, conclusive := read_raw_link_target(fmt.tprintf("%s/opt/%s", installer.PREFIX, name), context.temp_allocator)
		if !conclusive || len(opt_target) == 0 {
			return false
		}
		linked = raw_target_version(opt_target)
	}
	// The snapshot's opt selections are pre-existing selections, not
	// a third one committed after this attempt: a keg-only selection
	// the snapshot already saw (opt target version, no record) must
	// not discard recovery for the failed target.
	if len(linked) == 0 || !deferred_recovery_component_safe(linked) || linked == payload.version ||
	   linked == payload.old_version || linked == payload.snapshot_old_linked_version ||
	   (len(payload.snapshot_old_prefix_opt) > 0 && linked == raw_target_version(payload.snapshot_old_prefix_opt)) ||
	   (len(payload.snapshot_old_hb_opt) > 0 && linked == raw_target_version(payload.snapshot_old_hb_opt)) {
		return false
	}
	if owned, unknown := deferred_recovery_markers_owned(name, posix.pid_t(payload.pid)); owned || unknown {
		return false
	}
	return keg_selection_committed(name, linked) &&
		attempt_stage_cleanup_complete(name, payload.version, posix.pid_t(payload.pid))
}

// deferred_recovery_superseded reports whether recovery for this
// attempt has already been applied by a competitor that held the
// formula lock: the target version is committed and healthy (keg,
// receipt, opt links, and linked record — or keg-only receipt with
// confirmed absent record) and no marker owned by this attempt
// survives. Publishing the parent's stale payload then would
// recreate consumed recovery state (e.g. target_retained) over the
// healthy replacement and break later installs. Caller must hold the
// formula lock. Any doubt (unreadable marker, missing evidence)
// returns false so recovery is retained.
@(private)
deferred_recovery_superseded :: proc(name, version: string, pid: posix.pid_t) -> bool {
	// Qualified names validated as in deferred_recovery_third_selection:
	// name_safe admits alice/tools/foo, rejects traversal; the
	// version must be a single safe component. Any doubt returns
	// false so legitimate recovery is retained, never discarded.
	if len(version) == 0 || !deferred_recovery_component_safe(version) ||
	   !deferred_recovery_name_safe(name) {
		return false
	}
	if owned, unknown := deferred_recovery_markers_owned(name, pid); owned || unknown {
		return false
	}
	return keg_selection_committed(name, version) &&
		attempt_stage_cleanup_complete(name, version, pid)
}

// queue_deferred_recovery retains recovery for a failed child whose
// formula lock was held at parent-recovery time. Attaches to the existing
// deferred-reap entry when the child is still unreaped; otherwise queues
// a reaped entry the drain retries on the next batch. The payload is
// also persisted so recovery survives this process exiting before the
// next batch; the next install of the formula consumes it under the
// formula lock.
//
// Reload, merge, and publication are serialized with consumption under
// that same lock: publishing without it lets a competitor consume and
// delete the payload, remove the failed target, and install the same
// version between the parent's read and its rename, after which the
// parent recreates stale recovery state over the healthy replacement.
// Callers already holding the lock pass lock_held=true (fcntl locks
// are per-process: re-acquiring and closing a second descriptor would
// drop the caller's lock). Otherwise queue try-acquires; when a
// competitor still holds it, the payload is published no-replace so
// recovery survives this process exiting, the in-memory entry is
// queued, and the drain merges/persists under the lock on a later
// batch.
@(private)
queue_deferred_recovery :: proc(
	pid: posix.pid_t,
	name, version, old_version: string,
	force, attempt_mutated: bool,
	snapshot: Keg_Repair_Snapshots,
	target_retained := false,
	lock_held := false,
	// target_committed: validated committed evidence for the
	// target keg; persisted with the payload (and carried on the
	// in-memory entry for the drain) so a later recovery pass
	// preserves the keg instead of removing it as incomplete.
	target_committed := false,
	// result_file: retained unreadable child report (see
	// Deferred_Recovery_Payload.result_file); persisted with the
	// payload and carried on the in-memory entry for the drain.
	result_file := "",
	// history_install_pending / history_uninstall_pending: history
	// the parent could not record for this attempt (see
	// Deferred_Install_Reap); carried on payload and entry so the
	// deferred pass that reads the report submits it exactly once.
	history_install_pending := false,
	history_uninstall_pending := false,
	// removed_version / removed_ubrew_owned: completed-removal
	// facts for pending history when the report does not survive.
	removed_version := "",
	removed_ubrew_owned := false,
	removed_prior := false,
	// attempt_result_file: this attempt's result report path,
	// whether or not the report itself is retained. When the
	// payload already on disk provably belongs to a different
	// attempt (a competitor settled this obligation and a newer
	// child reused the PID), queueing must not merge into,
	// overwrite, or retire that newer attempt's records.
	attempt_result_file := "",
	// removal_in_progress: forced same-version removal phase (see
	// Deferred_Install_Reap); OR-merged with existing/supplement
	// evidence so queueing never clears a pending link repair.
	removal_in_progress := false,
) {
	held := lock_held
	// The acquired descriptor lives at function scope: a defer
	// inside the acquisition block would run when that block ends,
	// releasing the lock before the identity check and recovery
	// publication below, so a competitor (e.g. a newer attempt
	// under a recycled PID) could publish between check and rename
	// and be overwritten. -1 means this call acquired nothing
	// (lock_held: the caller's descriptor stays open and
	// untouched; lock busy: the no-replace path below applies).
	acquired_lock_fd: posix.FD = -1
	defer if acquired_lock_fd != -1 {
		posix.close(acquired_lock_fd)
	}
	if !held {
		if lock_fd, acquired, _ := try_acquire_formula_lock(name); acquired {
			held = true
			acquired_lock_fd = lock_fd
		}
	}
	// The child kernel may already have persisted its own payload
	// for this attempt (same pid file) carrying evidence the parent
	// cannot see: a retained failed target, or a complete snapshot
	// where the parent's pre-batch snapshot inspection failed.
	// Merge that evidence instead of overwriting it with the
	// parent's weaker view. An unreadable existing payload is
	// retained untouched for the same reason.
	effective_snapshot := snapshot
	// The child's payload, when present, carries the lock-time
	// prior version; the caller's old_version is the parent's
	// pre-batch snapshot and must not overwrite it in the queued
	// payload (recovery's commitment check keys the parked backup
	// off this value). Set from existing below when it loads.
	effective_old_version := old_version
	effective_mutated := attempt_mutated
	effective_retained := target_retained
	effective_committed := target_committed
	effective_removal_in_progress := removal_in_progress
	effective_result_file := result_file
	// Attempt identity for every record merged/retired below and
	// for the queued entry: the attempt report even when the
	// report itself is not retained.
	expected_attempt_file := attempt_result_file if len(attempt_result_file) > 0 else result_file
	effective_history_install_pending := history_install_pending
	effective_history_uninstall_pending := history_uninstall_pending
	effective_history_install_settled := false
	effective_history_uninstall_settled := false
	effective_removed_version := removed_version
	effective_removed_owned := removed_ubrew_owned
	effective_removed_prior := removed_prior
	effective_history_event_id := ""
	existing: Deferred_Recovery_Payload
	existing_ok := false
	existing_read_failed := false
	// existing_foreign: the payload at this PID path is a
	// different attempt's standalone obligation (no recorded
	// report, a different version): it keeps its own version,
	// commitment, and event identity, and this attempt queues
	// beside it as a supplement instead of merging into it.
	existing_foreign := false
	supplements: [dynamic]Deferred_Supplement
	supplement_read_failed := false
	defer destroy_deferred_supplements(&supplements)
	if held {
		existing, existing_ok, existing_read_failed = load_deferred_recovery(
			deferred_recovery_path(installer.UBREW_ROOT, name, pid), name,
		)
		if existing_ok && deferred_attempt_report_mismatch(existing.result_file, attempt_result_file) {
			// The payload at this PID path is a newer attempt's
			// (recycled PID): this attempt's obligation was
			// already settled or superseded before it was
			// published. Merging or overwriting it would retire
			// the newer attempt's recovery, so queue nothing;
			// the caller's history submission still stands, and
			// the identity-bound ack leaves the record alone.
			destroy_deferred_recovery_payload(&existing)
			return
		}
		if existing_ok && len(existing.result_file) == 0 &&
		   ((len(existing.version) > 0 && len(version) > 0 && existing.version != version) ||
		    deferred_attempt_identity_mismatch(existing, name, pid, expected_attempt_file)) {
			// A standalone attempt's payload at this recycled
			// PID: empty report, but a unique history identity
			// that is not this attempt's derived identity —
			// foreign even when both attempts target the same
			// version, so its commitment/identity are never
			// merged into this attempt's queueing.
			existing_foreign = true
		}
		if existing_ok && !existing_foreign && len(effective_history_event_id) == 0 {
			effective_history_event_id = existing.history_event_id
		}
		// Supplement records from an earlier lock-blocked parent
		// carry evidence the child's payload lacks; merge them
		// under the lock and delete them once the merged payload
		// persists below. Standalone history obligations at this
		// PID are distinct later records: never merged into or
		// retired with this attempt's payload.
		supplements, supplement_read_failed = load_deferred_supplements(installer.UBREW_ROOT, name, pid)
		for supplement in supplements {
			src := supplement.payload
			if deferred_supplement_standalone_obligation(src) {
				continue
			}
			if deferred_attempt_identity_mismatch(src, name, pid, expected_attempt_file) {
				// Another attempt's supplement at this recycled
				// PID: leave it for its own consumer.
				continue
			}
			if len(src.result_file) == 0 && len(src.version) > 0 &&
			   len(version) > 0 && src.version != version {
				// Empty report, different version: another
				// attempt's obligation, not this attempt's
				// evidence (see existing_foreign).
				continue
			}
			effective_history_install_pending, effective_history_install_settled = merge_history_flags(
				effective_history_install_pending, effective_history_install_settled,
				src.history_install_pending, src.history_install_settled)
			effective_history_uninstall_pending, effective_history_uninstall_settled = merge_history_flags(
				effective_history_uninstall_pending, effective_history_uninstall_settled,
				src.history_uninstall_pending, src.history_uninstall_settled)
			effective_retained = effective_retained || src.target_retained
			effective_committed = effective_committed || src.target_committed
			effective_mutated = effective_mutated || src.attempt_mutated
			effective_removal_in_progress = effective_removal_in_progress || src.removal_in_progress
			{
				prior := existing.old_version if existing_ok && !existing_foreign && len(existing.old_version) > 0 else src.old_version
				if len(prior) == 0 {
					prior = old_version
				}
				effective_removed_version, effective_removed_owned, effective_removed_prior = merge_removed_facts(
					effective_removed_version, effective_removed_owned, effective_removed_prior,
					src.removed_version, src.removed_ubrew_owned, src.removed_prior, prior)
			}
			if len(effective_result_file) == 0 {
				effective_result_file = src.result_file
			}
			if len(effective_history_event_id) == 0 {
				effective_history_event_id = src.history_event_id
			}
		}
		if !lock_held && !existing_ok && !existing_read_failed && !effective_removal_in_progress &&
		   deferred_recovery_superseded(name, version, pid) {
			// A competitor already consumed this attempt's recovery
			// and committed the same version; queueing the parent's
			// stale evidence would recreate it over the healthy keg.
			// Pending history is settled from the retained report
			// first; while it is unreadable, fall through and queue
			// instead of discarding the only history evidence (the
			// consume superseded branch then retains, submits, and
			// discards once the report reads).
			if effective_history_install_pending || effective_history_uninstall_pending {
				report, present, _, report_failed := retained_report_evidence(effective_result_file, version)
				if report_failed {
					destroy_retained_report(&report)
				} else {
					install_settled, uninstall_settled := submit_pending_deferred_history(name, version, old_version,
						effective_history_install_pending, effective_history_uninstall_pending,
						report, present, Marker_Recovery{},
						effective_history_event_id if len(effective_history_event_id) > 0 else deferred_history_event_id(name, pid, effective_result_file if len(effective_result_file) > 0 else expected_attempt_file), effective_committed, effective_removed_version, effective_removed_owned, effective_removed_prior)
					destroy_retained_report(&report)
					if install_settled && uninstall_settled {
						if len(effective_result_file) > 0 {
							_ = os.remove(effective_result_file)
						}
						for supplement in supplements {
							if !deferred_supplement_standalone_obligation(supplement.payload) &&
						   !deferred_attempt_identity_mismatch(supplement.payload, name, pid, expected_attempt_file) {
								_ = os.remove(supplement.path)
							}
						}
						return
					}
					// History write failed: fall through and queue
					// with only the unsettled flags, retaining
					// the report as their evidence.
					if effective_history_install_pending && install_settled {
						effective_history_install_settled = true
					}
					if effective_history_uninstall_pending && uninstall_settled {
						effective_history_uninstall_settled = true
					}
					effective_history_install_pending = effective_history_install_pending && !install_settled
					effective_history_uninstall_pending = effective_history_uninstall_pending && !uninstall_settled
				}
			} else {
				if len(effective_result_file) > 0 {
					_ = os.remove(effective_result_file)
				}
				for supplement in supplements {
					if !deferred_supplement_standalone_obligation(supplement.payload) &&
						   !deferred_attempt_identity_mismatch(supplement.payload, name, pid, expected_attempt_file) {
						_ = os.remove(supplement.path)
					}
				}
				return
			}
		}
	}
	// effective_snapshot may borrow existing's strings; it is freed
	// manually after the persist and entry clone below (a defer in
	// this scope would run before those uses).
	if existing_ok && !existing_foreign {
		effective_old_version = existing.old_version
		effective_retained = effective_retained || existing.target_retained
		effective_committed = effective_committed || existing.target_committed
		effective_mutated = effective_mutated || existing.attempt_mutated
		effective_removal_in_progress = effective_removal_in_progress || existing.removal_in_progress
		effective_history_install_pending, effective_history_install_settled = merge_history_flags(
			effective_history_install_pending, effective_history_install_settled,
			existing.history_install_pending, existing.history_install_settled)
		effective_history_uninstall_pending, effective_history_uninstall_settled = merge_history_flags(
			effective_history_uninstall_pending, effective_history_uninstall_settled,
			existing.history_uninstall_pending, existing.history_uninstall_settled)
		effective_removed_version, effective_removed_owned, effective_removed_prior = merge_removed_facts(
			effective_removed_version, effective_removed_owned, effective_removed_prior,
			existing.removed_version, existing.removed_ubrew_owned, existing.removed_prior,
			existing.old_version if len(existing.old_version) > 0 else old_version)
		if len(effective_result_file) == 0 {
			effective_result_file = existing.result_file
		}
		if len(effective_history_event_id) == 0 {
			effective_history_event_id = existing.history_event_id
		}
		if prefer_existing_snapshot(snapshot.inspection_failed, snapshot.selection_generation,
		   existing.snapshot_inspection_failed, existing.snapshot_selection_generation) {
			// The child's snapshot is the lock-time view (see
			// prefer_existing_snapshot): the parent's must not
			// overwrite it in the payload.
			effective_snapshot = Keg_Repair_Snapshots{
				name = existing.snapshot_name,
				failed_version = existing.snapshot_failed_version,
				old_linked_version = existing.snapshot_old_linked_version,
				old_prefix_opt_target = existing.snapshot_old_prefix_opt,
				old_hb_opt_target = existing.snapshot_old_hb_opt,
				old_version = existing.snapshot_old_version,
				inspection_failed = existing.snapshot_inspection_failed,
				selection_generation = existing.snapshot_selection_generation,
			}
		}
	}
	// The payload always names this attempt's report, even when
	// the report itself is not retained: the basename is the
	// attempt identity drain/consume verify before merging or
	// deleting records at this PID, and an identity-less payload
	// cannot be told from a newer attempt's under PID reuse.
	// Identity-only references stay parent-pending so a consumer
	// never deletes the parent's temp report.
	payload_result_file := effective_result_file
	payload_report_parent_pending := false
	if len(payload_result_file) == 0 && len(expected_attempt_file) > 0 {
		payload_result_file = expected_attempt_file
		payload_report_parent_pending = true
	} else if len(result_file) == 0 && len(payload_result_file) > 0 &&
	   deferred_attempt_report_matches(payload_result_file, expected_attempt_file) {
		payload_report_parent_pending = true
	}
	effective_payload := Deferred_Recovery_Payload{
		pid = i64(pid),
		name = name,
		version = version,
		old_version = effective_old_version,
		force = force,
		attempt_mutated = effective_mutated,
		snapshot_name = effective_snapshot.name,
		snapshot_failed_version = effective_snapshot.failed_version,
		snapshot_old_linked_version = effective_snapshot.old_linked_version,
		snapshot_old_prefix_opt = effective_snapshot.old_prefix_opt_target,
		snapshot_old_hb_opt = effective_snapshot.old_hb_opt_target,
		snapshot_old_version = effective_snapshot.old_version,
		target_retained = effective_retained,
		target_committed = effective_committed,
		removal_in_progress = effective_removal_in_progress,
		snapshot_inspection_failed = effective_snapshot.inspection_failed,
		snapshot_selection_generation = effective_snapshot.selection_generation,
		result_file = payload_result_file,
		report_parent_pending = payload_report_parent_pending,
		history_install_pending = effective_history_install_pending,
		history_uninstall_pending = effective_history_uninstall_pending,
		history_install_settled = effective_history_install_settled,
		history_uninstall_settled = effective_history_uninstall_settled,
		removed_version = effective_removed_version,
		removed_ubrew_owned = effective_removed_owned,
		removed_prior = effective_removed_prior,
		history_event_id = effective_history_event_id,
	}
	persisted := false
	if !held {
		// A competitor holds the formula lock. Recovery must still
		// be durable across this command exiting — the in-memory
		// entry alone dies with the process, and a child that died
		// under a lock held through every parent try-lock would
		// leave no payload on disk at all. Publish no-replace: the
		// child's own payload (if any) is kept, never overwritten,
		// and the consume-time superseded check discards this
		// payload if a competitor already consumed recovery and
		// committed a healthy selection before it landed. The
		// drain still merges/persists under the lock later.
		existed := false
		persisted, existed = persist_deferred_recovery_no_replace_existed(installer.UBREW_ROOT, effective_payload)
		if (existed || !persisted) && deferred_supplement_worthy(effective_payload) {
			// The child's payload already exists (or publishing
			// failed): this parent's pending-history flags,
			// retained report path, and other evidence were not
			// written anywhere. Preserve them in a separate
			// supplement record the consumer merges under the
			// lock, instead of losing them when this process
			// exits. The child's snapshot stays untouched.
			if persist_deferred_supplement(installer.UBREW_ROOT, effective_payload) {
				if existed {
					persisted = true
				}
			} else {
				fmt.eprintf("Warning: could not persist deferred recovery supplement for %s; pending history will only be retried by this process\n", name)
			}
		}
		if !persisted {
			fmt.eprintf("Warning: could not persist deferred recovery for %s; it will only be retried by this process\n", name)
		}
	} else if existing_foreign {
		// The main payload path holds the earlier standalone
		// obligation: publish this attempt beside it as a
		// supplement (its own version and identity), which the
		// consumer settles once that payload is gone, instead
		// of overwriting it with this child's version under
		// the earlier event identity.
		persisted = persist_deferred_supplement(installer.UBREW_ROOT, effective_payload)
		if !persisted {
			fmt.eprintf("Warning: could not persist deferred recovery supplement for %s; pending history will only be retried by this process\n", name)
		}
	} else if existing_read_failed {
		// The unreadable payload stays untouched, but this
		// parent's additional evidence (pending history, retained
		// report path, retained/committed/mutation facts merged
		// above) exists only in the in-memory entry: if the
		// command exits before another drain, a later consumer
		// reads the child's original flags and the owed history
		// is lost. Publish it as a supplement, exactly as the
		// lock-blocked path does when the child's payload already
		// exists; the consumer merges it under the lock once the
		// main payload reads again.
		fmt.eprintf("Warning: existing deferred recovery payload for %s unreadable; retaining it untouched\n", name)
		if deferred_supplement_worthy(effective_payload) {
			if persist_deferred_supplement(installer.UBREW_ROOT, effective_payload) {
				persisted = true
			} else {
				fmt.eprintf("Warning: could not persist deferred recovery supplement for %s; pending history will only be retried by this process\n", name)
			}
		} else {
			// Nothing beyond the retained payload itself to
			// preserve; it is already durable on disk.
			persisted = true
		}
	} else {
		persisted = persist_deferred_recovery(installer.UBREW_ROOT, effective_payload)
		if supplement_read_failed {
			// An unreadable supplement stays on disk for a later
			// merge; the main payload above must still persist.
			fmt.eprintf("Warning: deferred recovery supplement for %s unreadable; retaining it for retry\n", name)
		}
		if persisted {
			// Supplements are merged into the durable payload
			// now; retire their records. Standalone obligations
			// were not merged and stay for their own settlement.
			for supplement in supplements {
				if !deferred_supplement_standalone_obligation(supplement.payload) &&
						   !deferred_attempt_identity_mismatch(supplement.payload, name, pid, expected_attempt_file) {
					_ = os.remove(supplement.path)
				}
			}
		} else {
			fmt.eprintf("Warning: could not persist deferred recovery for %s; it will only be retried by this process\n", name)
		}
	}
	sync.mutex_lock(&deferred_install_reap_mu)
	defer sync.mutex_unlock(&deferred_install_reap_mu)
	for &entry in deferred_install_reaps {
		// Never merge into a queued entry provably belonging to a
		// different attempt at this recycled PID: it keeps its own
		// version/identity and this attempt queues separately.
		if entry.pid == pid && entry.name == name &&
		   !deferred_attempt_report_mismatch(deferred_entry_attempt_result_file(entry), expected_attempt_file) &&
		   !(len(entry.history_event_id) > 0 && len(expected_attempt_file) > 0 &&
		     entry.history_event_id != deferred_history_event_id(name, pid, expected_attempt_file)) &&
		   (entry.version == version ||
		    deferred_attempt_report_matches(deferred_entry_attempt_result_file(entry), expected_attempt_file)) {
			if entry.has_recovery {
				delete(entry.old_version, context.allocator)
				delete(entry.snapshot.name, context.allocator)
				delete(entry.snapshot.failed_version, context.allocator)
				delete(entry.snapshot.old_linked_version, context.allocator)
				delete(entry.snapshot.old_prefix_opt_target, context.allocator)
				delete(entry.snapshot.old_hb_opt_target, context.allocator)
				delete(entry.snapshot.old_version, context.allocator)
			}
			entry.has_recovery = true
			entry.recovery_persisted = persisted
			entry.old_version = strings.clone(effective_old_version, context.allocator)
			entry.force = force
			entry.attempt_mutated = effective_mutated
			entry.target_retained = entry.target_retained || effective_retained
			entry.target_committed = entry.target_committed || effective_committed
			entry.removal_in_progress = entry.removal_in_progress || effective_removal_in_progress
			entry.history_install_pending, entry.history_install_settled = merge_history_flags(
				entry.history_install_pending, entry.history_install_settled,
				effective_history_install_pending, effective_history_install_settled)
			entry.history_uninstall_pending, entry.history_uninstall_settled = merge_history_flags(
				entry.history_uninstall_pending, entry.history_uninstall_settled,
				effective_history_uninstall_pending, effective_history_uninstall_settled)
			if len(effective_result_file) > 0 && entry.result_file != effective_result_file {
				delete(entry.result_file, context.allocator)
				entry.result_file = strings.clone(effective_result_file, context.allocator)
			}
			if len(expected_attempt_file) > 0 && entry.attempt_result_file != expected_attempt_file {
				delete(entry.attempt_result_file, context.allocator)
				entry.attempt_result_file = strings.clone(expected_attempt_file, context.allocator)
			}
			if len(effective_history_event_id) > 0 && entry.history_event_id != effective_history_event_id {
				delete(entry.history_event_id, context.allocator)
				entry.history_event_id = strings.clone(effective_history_event_id, context.allocator)
			}
			{
				merged_version, merged_owned, merged_prior := merge_removed_facts(
					entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior,
					effective_removed_version, effective_removed_owned, effective_removed_prior,
					effective_old_version)
				if merged_version != entry.removed_version {
					delete(entry.removed_version, context.allocator)
					entry.removed_version = strings.clone(merged_version, context.allocator)
				}
				entry.removed_ubrew_owned = merged_owned
				entry.removed_prior = merged_prior
			}
			entry.snapshot = clone_keg_repair_snapshots(effective_snapshot)
			if existing_ok {
				destroy_deferred_recovery_payload(&existing)
			}
			return
		}
	}
	append_deferred_install_reap(Deferred_Install_Reap{
		pid = pid,
		name = strings.clone(name, context.allocator),
		version = strings.clone(version, context.allocator),
		has_recovery = true,
		recovery_persisted = persisted,
		child_reaped = true,
		old_version = strings.clone(effective_old_version, context.allocator),
		force = force,
		attempt_mutated = effective_mutated,
		target_retained = effective_retained,
		target_committed = effective_committed,
		removal_in_progress = effective_removal_in_progress,
		result_file = strings.clone(effective_result_file, context.allocator),
		attempt_result_file = strings.clone(expected_attempt_file, context.allocator),
		history_install_pending = effective_history_install_pending,
		history_uninstall_pending = effective_history_uninstall_pending,
		history_install_settled = effective_history_install_settled,
		history_uninstall_settled = effective_history_uninstall_settled,
		removed_version = strings.clone(effective_removed_version, context.allocator),
		removed_ubrew_owned = effective_removed_owned,
		removed_prior = effective_removed_prior,
		history_event_id = strings.clone(effective_history_event_id, context.allocator),
		snapshot = clone_keg_repair_snapshots(effective_snapshot),
	})
	if existing_ok {
		destroy_deferred_recovery_payload(&existing)
	}
}

// persist_deferred_entry_recovery writes an in-memory deferred entry's
// recovery payload to disk (same file a later install's
// consume_deferred_recovery reads). Used when retained recovery gains
// new mutation evidence after the entry was queued.
@(private)
persist_deferred_entry_recovery :: proc(entry: Deferred_Install_Reap) -> bool {
	return persist_deferred_entry_recovery_mode(entry, false)
}

// persist_deferred_entry_recovery_no_replace is the lock-blocked
// form: publish only if no attempt payload exists yet, so recovery
// is durable across command exit without overwriting the child's
// payload or recreating a consumed one (see
// persist_deferred_recovery_no_replace).
@(private)
persist_deferred_entry_recovery_no_replace :: proc(entry: Deferred_Install_Reap) -> bool {
	payload := deferred_entry_payload(entry)
	persisted, existed := persist_deferred_recovery_no_replace_existed(installer.UBREW_ROOT, payload)
	if (existed || !persisted) && deferred_supplement_worthy(payload) {
		// The child's payload already exists: preserve this
		// entry's pending history / report path in a supplement
		// record instead of losing it on process exit.
		if persist_deferred_supplement(installer.UBREW_ROOT, payload) && existed {
			return true
		}
	}
	return persisted
}

// deferred_entry_payload is the on-disk form of an in-memory entry.
// Without a retained report it still names the attempt report
// (parent-pending) so the persisted record carries the attempt
// identity drain/consume verify under PID reuse.
@(private)
deferred_entry_payload :: proc(entry: Deferred_Install_Reap) -> Deferred_Recovery_Payload {
	result_file := entry.result_file
	report_parent_pending := false
	if len(result_file) == 0 && len(entry.attempt_result_file) > 0 {
		result_file = entry.attempt_result_file
		report_parent_pending = true
	}
	return Deferred_Recovery_Payload{
		pid = i64(entry.pid),
		name = entry.name,
		version = entry.version,
		old_version = entry.old_version,
		force = entry.force,
		attempt_mutated = entry.attempt_mutated,
		snapshot_name = entry.snapshot.name,
		snapshot_failed_version = entry.snapshot.failed_version,
		snapshot_old_linked_version = entry.snapshot.old_linked_version,
		snapshot_old_prefix_opt = entry.snapshot.old_prefix_opt_target,
		snapshot_old_hb_opt = entry.snapshot.old_hb_opt_target,
		snapshot_old_version = entry.snapshot.old_version,
		target_retained = entry.target_retained,
		target_committed = entry.target_committed,
		removal_in_progress = entry.removal_in_progress,
		snapshot_inspection_failed = entry.snapshot.inspection_failed,
		snapshot_selection_generation = entry.snapshot.selection_generation,
		result_file = result_file,
		report_parent_pending = report_parent_pending,
		history_install_pending = entry.history_install_pending,
		history_uninstall_pending = entry.history_uninstall_pending,
		history_install_settled = entry.history_install_settled,
		history_uninstall_settled = entry.history_uninstall_settled,
		removed_version = entry.removed_version,
		removed_ubrew_owned = entry.removed_ubrew_owned,
		removed_prior = entry.removed_prior,
		history_event_id = entry.history_event_id,
	}
}

@(private)
persist_deferred_entry_recovery_mode :: proc(entry: Deferred_Install_Reap, no_replace: bool) -> bool {
	payload := deferred_entry_payload(entry)
	if no_replace {
		return persist_deferred_recovery_no_replace(installer.UBREW_ROOT, payload)
	}
	return persist_deferred_recovery(installer.UBREW_ROOT, payload)
}

// install_committed reports whether the kernel committed the replacement
// before the child died: version file written only after kernel success,
// or linked record at target version with target keg present and no
// attempt-owned markers (marker removal happens on kernel return, so a
// kill during linking still shows an owned marker). Repair must not run
// over a committed replacement: it would delete its linked record.
// version_report_matches reports whether the child's version file
// carries exactly the expected version. The child writes it only
// after kernel success, so a match is this attempt's own completion
// evidence (unlike the linked record, which a competitor could have
// written).
@(private)
version_report_matches :: proc(version_file, version: string) -> bool {
	if len(version_file) == 0 || len(version) == 0 {
		return false
	}
	data, rerr := os.read_entire_file(version_file, context.allocator)
	if rerr != nil {
		return false
	}
	defer delete(data, context.allocator)
	return strings.trim_space(string(data)) == version
}

@(private)
install_committed :: proc(name, version, version_file: string, rec: Marker_Recovery) -> bool {
	if rec.committed_target {
		return true
	}
	if version_report_matches(version_file, version) {
		return true
	}
	if rec.target_marker_owned || rec.parked_marker_owned || len(version) == 0 {
		return false
	}
	target_keg := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, name, version)
	// A linked record at the target is positive evidence linking
	// reached the record step. For keg-only there is no record, and
	// its absence plus a receipt (written before linking) does not
	// prove linking finished: require the opt links, the last link
	// step, as in keg_selection_committed.
	linked_ok := installer.linked_keg_record_version(name) == version
	keg_only_ok := keg_record_or_keg_only(name, version, target_keg) &&
		opt_links_point_to_keg(name, target_keg)
	return (linked_ok || keg_only_ok) && os.is_dir(target_keg) &&
		os.is_file(fmt.tprintf("%s/INSTALL_RECEIPT.json", target_keg))
}

// install_committed_unless_removal is install_committed for the
// removal-in-progress phase: while a forced same-version removal
// may have partially unlinked the original keg, its surviving
// receipt/record/opt links prove nothing about a replacement, so
// only attempt-owned commitment evidence (committed marker state,
// or the post-success version report) suppresses link repair.
@(private)
install_committed_unless_removal :: proc(name, version, version_file: string, rec: Marker_Recovery, removal_in_progress: bool) -> bool {
	if !removal_in_progress {
		return install_committed(name, version, version_file, rec)
	}
	return rec.committed_target || version_report_matches(version_file, version)
}


// Marker_Recovery reports what marker-owned recovery did, plus the
// attempt-ownership evidence it found (markers matching the child PID).
Marker_Recovery :: struct {
	removed_target:      bool,
	restored_backup:     bool,
	restored_old_version: bool,
	old_keg_preserved:   bool,
	// preserved_version names the version restored_old_version /
	// old_keg_preserved actually describe: the old_version recovery
	// was asked about (the parent's snapshot), which may differ from
	// the child's reported prior version when a competitor installed
	// a newer keg between snapshot and lock. Borrowed from the
	// caller's old_version string.
	preserved_version:   string,
	old_keg_corrupted:   bool,
	target_marker_owned: bool,
	parked_marker_owned: bool,
	committed_target:    bool,
	// incomplete: recovery could not finish (owned incomplete target
	// not removable, or an owned backup restoration failed), so it
	// must be retained and retried; proceeding would let the
	// already-installed check mistake an incomplete target for a
	// completed keg, or leave a parked keg hidden forever.
	incomplete: bool,
	// retained_target: the failed target keg is still present after
	// this pass, so retained-target evidence must be persisted with
	// any queued recovery (see Deferred_Recovery_Payload).
	retained_target: bool,
	// retained_evidence_persisted: conservative retained-target
	// evidence was durably persisted before any link removal in
	// this pass (or was already durable), so a later write failure
	// cannot leave target_retained=false on disk over a partially
	// unlinked target.
	retained_evidence_persisted: bool,
	// committed_evidence_persisted: target_committed=true was
	// durably persisted through the evidence payload before the
	// owned target marker was dropped, so the commitment proof
	// survives the marker (see recover_marker_owned_kegs).
	committed_evidence_persisted: bool,
}

// opt_links_point_to_keg_in reports whether opt/<name> under every given
// prefix points at target_path. Opt links are the last step of
// link_formula_keg, after the linked-keg record, so both present is
// positive evidence linking finished; an absent backup is not (a
// non-forced upgrade never parks one).
@(private)
opt_links_point_to_keg_in :: proc(prefixes: []string, name, target_path: string) -> bool {
	return opt_links_point_to_keg_state_in(prefixes, name, target_path) == .Match
}

// opt_links_point_to_keg_state_in classifies the opt links with the
// inspection outcome preserved: a link that cannot be read is
// Unknown, not a Mismatch, so recovery never treats a transient
// read failure as proof the selection lies elsewhere. A confirmed
// absent/non-symlink entry, or a link proven to point at another
// keg, is a Mismatch and conclusively defeats commitment even if
// another prefix is Unknown.
@(private)
opt_links_point_to_keg_state_in :: proc(prefixes: []string, name, target_path: string) -> Keg_Selection_State {
	if len(prefixes) == 0 {
		return .Mismatch
	}
	unknown := false
	for prefix in prefixes {
		opt_link := fmt.tprintf("%s/opt/%s", prefix, name)
		target, conclusive := read_raw_link_target(opt_link, context.temp_allocator)
		if !conclusive {
			unknown = true
			continue
		}
		if len(target) == 0 {
			return .Mismatch // confirmed absent or non-symlink entry
		}
		abs := installer.resolve_link_absolute(opt_link, target)
		if !installer.link_targets_keg(abs, target_path) {
			return .Mismatch
		}
	}
	return unknown ? .Unknown : .Match
}

// opt_links_point_to_keg is opt_links_point_to_keg_in over the real prefixes.
@(private)
opt_links_point_to_keg :: proc(name, target_path: string) -> bool {
	return opt_links_point_to_keg_state(name, target_path) == .Match
}

@(private)
opt_links_point_to_keg_state :: proc(name, target_path: string) -> Keg_Selection_State {
	if installer.HOMEBREW_PREFIX == installer.PREFIX {
		return opt_links_point_to_keg_state_in([]string{installer.PREFIX}, name, target_path)
	}
	return opt_links_point_to_keg_state_in([]string{installer.PREFIX, installer.HOMEBREW_PREFIX}, name, target_path)
}

// remove_owned_opt_link removes opt_link only when inspection proves it
// points at target_path. Returns true when cleanup failed and recovery
// must be retained: a removal error, or an inspection failure that
// cannot distinguish a missing link / another selection's link from
// this attempt's link (deleting the target then would leave a dangling
// opt symlink restore_opt_snapshot deliberately preserves, consuming
// the recovery payload without restoring the previous selection).
// Confirmed absence, a confirmed non-symlink entry, and a link proven
// to belong to another selection are preserved and return false.
@(private)
remove_owned_opt_link :: proc(opt_link, target_path: string) -> bool {
	// Delegate to the installer's claimed removal: inspecting with
	// link_points_to_keg and then removing unconditionally races an
	// external replacement (Homebrew does not honor the formula
	// lock) — the remove would delete the replacement link.
	// remove_owned_link claims the entry atomically, re-judges the
	// claimed target, and preserves a foreign replacement; its
	// contract is inverted (true = cleanup complete: confirmed
	// absent, non-symlink, foreign, or owned-and-removed; false =
	// removal/inspection failure, retain recovery), which maps
	// exactly onto this function's true-means-failed contract.
	return !installer.remove_owned_link(opt_link, target_path)
}

// Path_Inspection classifies a path by lstat for recovery: present
// (any type), confirmed absent, or unknown when lstat fails for a
// reason other than Not_Exist. os.is_dir/os.exists fold every stat
// error into "absent", so recovery decisions that delete kegs,
// markers, or payloads must distinguish unknown from absent: only
// Not_Exist is absence, anything else retains recovery for retry.
@(private)
Path_Inspection :: enum {
	Present,
	Absent,
	Unknown,
}

@(private)
inspect_path :: proc(path: string) -> Path_Inspection {
	if fi, err := os.lstat(path, context.temp_allocator); err == nil {
		os.file_info_delete(fi, context.temp_allocator)
		return .Present
	} else if err == .Not_Exist {
		return .Absent
	}
	return .Unknown
}

// path_confirmed_absent reports whether lstat proves path does not
// exist (see inspect_path).
@(private)
path_confirmed_absent :: proc(path: string) -> bool {
	return inspect_path(path) == .Absent
}

// dir_inspection classifies path for recovery: present directory,
// confirmed absent (or a confirmed non-directory), or unknown when
// stat fails for a reason other than Not_Exist.
@(private)
Dir_Inspection :: enum {
	Directory,
	Absent,
	Unknown,
}

@(private)
inspect_dir :: proc(path: string) -> Dir_Inspection {
	if fi, err := os.stat(path, context.temp_allocator); err == nil {
		is_dir := fi.type == .Directory
		os.file_info_delete(fi, context.temp_allocator)
		return is_dir ? .Directory : .Absent
	} else if err == .Not_Exist {
		return .Absent
	}
	return .Unknown
}

// recover_marker_owned_kegs removes the incomplete target keg and restores
// parked backups owned by expected_pid. Caller must hold the formula
// install lock. Shared by parent recovery after a failed child and by the
// deferred-reap drain, where a child that outlived the kill grace finally
// dies: without the drain pass, its parked old keg would stay hidden.
//
// target_committed carries validated attempt-owned committed
// evidence for the target keg (kernel committed_version report or
// post-success version report, keg + receipt present when the
// parent validated it): the target is then preserved and marked
// committed instead of removed as incomplete, while owned parked
// backups are still restored. The keg and receipt are rechecked
// here; marker ownership still decides whether the marker may be
// dropped.
//
// evidence_payload, when given, is this attempt's recovery payload:
// after the committed-target check and before removing any links,
// conservative retained-target evidence (target_retained and
// attempt_mutated) is persisted through it. If that write fails and
// the evidence was not already durable
// (retained_evidence_already_persisted), links are left unchanged
// and recovery stays incomplete: removing links first and then
// failing to persist would leave target_retained=false on disk, and
// the retry — access restored, receipt/record/opt links surviving —
// would take the committed branch, skip repair, and consume the
// payload with the removed links still absent. Symmetrically,
// commitment proven here (validated evidence, or inferred from
// receipt/record/opt signals while the owned marker survives) is
// persisted through it as target_committed=true before the marker
// is dropped: the marker is what lets this pass prove commitment,
// so dropping it while the payload still says
// target_committed=false leaves a healthy target with no marker
// that the retry's superseded branch settles with the Install
// history not owed. A failed commitment persist retains marker
// and recovery (incomplete) for retry. The removal decision is
// made durable at the same gate, before any link or keg removal:
// the persisted copy clears target_committed and settles a pending
// Install as not owed. Otherwise a pass interrupted after deleting
// an owned target whose receipt is missing (so validated
// commitment no longer preserves it) but before the caller clears
// those fields would leave the payload still carrying
// target_committed=true with the Install pending; the retry finds
// the target absent, removed_target reads false, and the Install
// for the deleted keg submits once the Uninstall settles. If that
// clearing write fails, the target is not deleted either —
// retained evidence already on disk does not cover it, since that
// copy may still carry the commitment and pending Install.
@(private)
has_owned_discard_backup_marker :: proc(cellar_dir, expected_pid: string) -> (has_discard, unknown: bool) {
	infos, rerr := os.read_directory_by_path(cellar_dir, 0, context.allocator)
	if rerr != nil {
		return false, rerr != .Not_Exist
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	prefix :: ".ubrew_bak_"
	for info in infos {
		if info.type != .Regular || !strings.has_prefix(info.name, prefix) || !strings.has_suffix(info.name, ".active") {
			continue
		}
		data, merr := os.read_entire_file(fmt.tprintf("%s/%s", cellar_dir, info.name), context.allocator)
		if merr != nil {
			if merr != .Not_Exist {
				unknown = true
			}
			continue
		}
		text := string(data)
		matched := installer.marker_owner_pid(text) == expected_pid && installer.marker_is_discard(text)
		delete(data, context.allocator)
		if matched {
			return true, false
		}
	}
	return false, unknown
}

@(private)
recover_marker_owned_kegs :: proc(
	name, version, old_version, expected_pid: string,
	target_retained := false,
	target_committed := false,
	evidence_payload: ^Deferred_Recovery_Payload = nil,
	retained_evidence_already_persisted := false,
) -> (rec: Marker_Recovery) {
	cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
	// cleanup_attempted separates evidence that target cleanup
	// actually began (links/record/keg removal entered) from an
	// inspection-only failure that left the target untouched.
	// Only the former may persist retained-target evidence:
	// target_retained disables signal-based commitment detection,
	// so classifying an unmodified, possibly completed replacement
	// as retained after an inconclusive inspection would make the
	// retry delete it once inspection succeeds.
	cleanup_attempted := false
	// First remove an incomplete target keg created by this attempt
	// (only when its ownership marker matches this child's PID), for
	// both forced and non-forced bottle installs, so the next retry
	// never mistakes it for a completed keg.

	if len(version) > 0 {
		target_path := fmt.tprintf("%s/%s", cellar_dir, version)
		// Error-bearing target inspection: os.is_dir folds a stat
		// failure into "absent", which would skip link cleanup and
		// keg removal, drop the marker below, and consume the
		// recovery payload — leaving an incomplete target the next
		// install accepts as completed. Only confirmed absence is
		// absent; unknown retains recovery (marker and payload)
		// for retry.
		target_state := inspect_dir(target_path)
		// Validated committed evidence, rechecked against the keg
		// and receipt still being present. Unlike the signal-based
		// branch below, this evidence cannot be manufactured by
		// link repair onto a retained failed keg, so it also
		// overrides target_retained when both were persisted.
		// Error-bearing receipt inspection: os.is_file folds every
		// stat error into "absent", so a transient failure would
		// defeat validated committed evidence and the cleanup below
		// would delete the completed keg (a fresh install's empty
		// old_version also blocks the signal-based fallback). Only
		// Not_Exist is a confirmed missing receipt; any other error
		// retains recovery and the target for retry.
		receipt_present := false
		receipt_unknown := false
		if fi, rerr := os.stat(fmt.tprintf("%s/INSTALL_RECEIPT.json", target_path), context.temp_allocator); rerr == nil {
			receipt_present = fi.type == .Regular
			os.file_info_delete(fi, context.temp_allocator)
		} else if rerr != .Not_Exist {
			receipt_unknown = true
		}
		committed_evidence := target_committed && target_state == .Directory && receipt_present
		if committed_evidence {
			rec.committed_target = true
		} else if receipt_unknown && target_state == .Directory {
			fmt.eprintf("Warning: could not inspect receipt of target keg %s; retaining recovery for retry\n", target_path)
			rec.incomplete = true
		} else if target_committed && target_state == .Unknown {
			// Committed evidence cannot be revalidated while the
			// keg cannot be inspected: retain recovery instead of
			// consuming the payload (and its evidence) or removing
			// the keg on a guess.
			fmt.eprintf("Warning: could not inspect committed target keg %s; retaining recovery for retry\n", target_path)
			rec.incomplete = true
		}
		target_marker := fmt.tprintf("%s/%s", cellar_dir, installer.target_marker_name(version))
		tdata, terr := os.read_entire_file(target_marker, context.allocator)
		if terr != nil && terr != .Not_Exist {
			// The marker exists but cannot be read: ownership of the
			// target keg is unproven, so recovery must be retained
			// rather than letting the already-installed check accept
			// a possibly incomplete keg.
			rec.incomplete = true
		}
		if terr == nil {
			matches := installer.marker_owner_pid(string(tdata)) == expected_pid
			rec.target_marker_owned = matches
			delete(tdata, context.allocator)
			if matches {
				// Committed replacement whose marker survived: kernel
				// deletes the parked backup only after linking the new
				// keg, so record at target version + target present +
				// backup gone + opt links at the target (the last link
				// step) means a kill landed between backup deletion
				// and marker removal. Deleting the target would lose
				// both versions; keep it, drop the marker. The opt
				// check is load-bearing: a non-forced upgrade never
				// parks a backup, and its linked record is written
				// before opt links finish, so without it a kill
				// mid-opt-link would declare an unlinked keg committed
				// and skip repair.
				parked_path := fmt.tprintf("%s/%s", cellar_dir, installer.backup_dir_name(old_version))
				if target_state == .Unknown && !target_committed {
					fmt.eprintf("Warning: could not inspect target keg %s; retaining recovery for retry\n", target_path)
					rec.incomplete = true
				}
				// Receipt required too: linked record + opt links are
				// written during linking; without receipt evidence a
				// kill in that window (or a failed receipt write) would
				// strand a keg autoremove cannot see dependency edges
				// for. Receipt is written before linking, so its
				// presence is completion evidence.
				// A retained failed target must never take the
				// committed branch: in a forced same-version
				// reinstall the snapshot's old version equals the
				// failed version, so repair restored the record
				// and opt links onto the failed keg and every
				// committed signal below is satisfied by the
				// failure itself. Keep it pending until the
				// cleanup in the else branch succeeds.
				// Signal-based commitment needs no old_version: a
				// fresh install whose committed-evidence write
				// failed (payload still target_committed=false,
				// marker still owned) is proven complete by the
				// same receipt + linked record/keg-only + opt
				// links at the target, and deleting it would lose
				// the completed keg. target_retained still blocks
				// this branch (see above), and a surviving parked
				// backup for old_version blocks it as before; a
				// fresh install parks nothing, so the absent
				// `.ubrew_bak_` path is the same check.
				// Selection inspection is error-bearing: a
				// linked-record or opt-link read failure is
				// Unknown, not proof of a different selection.
				// Folding it into signal_committed=false would
				// authorize the destructive cleanup below over
				// a completed replacement whose parked backup
				// is already deleted, leaving neither version.
				// Cleanup requires a conclusive Mismatch from
				// at least one check; Unknown with no Mismatch
				// retains target, marker, and payload for retry.
				signal_committed := false
				selection_unknown := false
				parked_unknown := false
				if !target_retained && target_state == .Directory && receipt_present {
					// Parked-backup inspection is error-bearing
					// too: path_confirmed_absent alone folds an
					// inspection error into "backup present",
					// which bypasses the commitment check and
					// lets cleanup delete a completed
					// replacement whose backup is actually
					// already deleted. A confirmed-present
					// backup keeps rollback available; an
					// unknown one retains target, marker, and
					// payload until inspection is conclusive,
					// unless commitment is already ruled out
					// (conclusive Mismatch, or a distinct old
					// keg still present to roll back to).
					parked_state := inspect_path(parked_path)
					if parked_state == .Present {
						discard_committed, discard_unknown := has_owned_discard_backup_marker(cellar_dir, expected_pid)
						if discard_committed {
							// An owned discard-marked backup is only written after
							// replacement succeeded and old-keg unlinking finished,
							// so recovery must preserve the committed target and let
							// the backup loop finish discarding the partial backup.
							signal_committed = true
						} else if discard_unknown {
							parked_unknown = true
							rec.incomplete = true
						}
					} else {
						discard_committed, discard_unknown := has_owned_discard_backup_marker(cellar_dir, expected_pid)
						if discard_committed {
							signal_committed = true
						} else {
							record_state := keg_record_or_keg_only_state(name, version, target_path)
							opt_state := opt_links_point_to_keg_state(name, target_path)
							// Retention matters when the target may be
							// the sole copy: a fresh install, a
							// same-version reinstall, or a forced
							// replacement whose parked old keg is
							// already deleted. When a distinct old keg
							// is still present, cleanup is a rollback
							// to it (retained-target evidence below
							// still prevents a later miscommit), so
							// an uninspectable opt link there keeps
							// the existing partial-cleanup progress.
							sole_copy := len(old_version) == 0 || old_version == version ||
								inspect_dir(fmt.tprintf("%s/%s", cellar_dir, old_version)) != .Directory
							if parked_state == .Absent {
								signal_committed = record_state == .Match && opt_state == .Match
								selection_unknown = sole_copy &&
									record_state != .Mismatch && opt_state != .Mismatch &&
									(record_state == .Unknown || opt_state == .Unknown)
								if selection_unknown {
									fmt.eprintf("Warning: could not inspect selection for %s %s; retaining recovery for retry\n", name, version)
									rec.incomplete = true
								}
							} else {
								parked_unknown = !committed_evidence && (sole_copy || discard_unknown) &&
									record_state != .Mismatch && opt_state != .Mismatch
								if parked_unknown {
									fmt.eprintf("Warning: could not inspect parked backup %s; retaining recovery for retry\n", parked_path)
									rec.incomplete = true
								}
							}
						}
					}
				}
				// Persist conservative retained-target evidence
				// before removing any links (see the function
				// comment): only when this pass will actually
				// enter link removal, never over a committed
				// target or an uninspectable receipt.
				evidence_blocked := false
				if !committed_evidence && !signal_committed && !selection_unknown && !parked_unknown &&
				   target_state == .Directory && !receipt_unknown &&
				   evidence_payload != nil {
					conservative := evidence_payload^
					conservative.target_retained = true
					conservative.attempt_mutated = true
					// This pass has conclusively decided to
					// remove the target (no committed or
					// signal-committed branch), so its
					// Install is not owed: clear the
					// commitment and settle that flag in
					// the same durable write, before the
					// keg is deleted (see the function
					// comment). Settling, not just
					// clearing pending, also stops a stale
					// supplement copy from resurrecting
					// the pending Install on merge, and
					// makes the retained report's
					// committed_version harmless on the
					// retry (an uninstall-only payload
					// never regains target_committed).
					// Settle unconditionally, not only when
					// pending here: the pending flag and the
					// commitment may live only in a
					// supplement, and the settled state in
					// this payload is what stops the
					// supplement merge from restoring either
					// over the removal decision (see
					// merge_deferred_supplement).
					removal_clearing_needed := conservative.target_committed ||
						conservative.history_install_pending ||
						!conservative.history_install_settled
					conservative.target_committed = false
					conservative.history_install_pending = false
					conservative.history_install_settled = true
					if persist_deferred_recovery(installer.UBREW_ROOT, conservative) {
						rec.retained_evidence_persisted = true
						evidence_payload.target_retained = true
						evidence_payload.attempt_mutated = true
						evidence_payload.target_committed = false
						evidence_payload.history_install_pending = conservative.history_install_pending
						evidence_payload.history_install_settled = conservative.history_install_settled
					} else if retained_evidence_already_persisted && !removal_clearing_needed {
						rec.retained_evidence_persisted = true
					} else {
						evidence_blocked = true
						rec.incomplete = true
						rec.retained_target = true
						fmt.eprintf("Warning: could not persist retained-target evidence for %s; leaving links unchanged for retry\n", name)
					}
				}
				if committed_evidence || signal_committed {
					// Kernel committed this keg (validated
					// evidence, or receipt/record/opt signals
					// above): keep it, drop only this attempt's
					// marker. Parked backups are still restored
					// below. Persist the commitment through the
					// evidence payload first (see the function
					// comment): once the marker is gone nothing
					// on disk proves this attempt committed the
					// healthy target, and a history failure
					// retaining the payload would otherwise
					// retry into the superseded branch with
					// target_committed=false and settle the
					// Install as not owed. Updating the payload
					// in place carries the commitment into every
					// subsequent payload write by the caller.
					rec.committed_target = true
					committed_persisted := evidence_payload == nil
					if evidence_payload != nil {
						committed := evidence_payload^
						committed.target_committed = true
						committed.target_retained = false
						if persist_deferred_recovery(installer.UBREW_ROOT, committed) {
							committed_persisted = true
							rec.committed_evidence_persisted = true
							evidence_payload.target_committed = true
							evidence_payload.target_retained = false
						}
					}
					if committed_persisted {
						// A marker that cannot be removed
						// retains recovery for retry:
						// consuming the payload would
						// strand the owned marker with
						// nothing left to clean it up.
						// committed_target stands; only
						// marker cleanup is still owed.
						if merr := os.remove(target_marker); merr != nil && merr != .Not_Exist {
							fmt.eprintf("Warning: could not remove target marker %s; retaining recovery for retry\n", target_marker)
							rec.incomplete = true
						}
					} else {
						rec.incomplete = true
						fmt.eprintf("Warning: could not persist committed-target evidence for %s; retaining marker and recovery for retry\n", name)
					}
				} else if evidence_blocked {
					// Retained evidence could not be persisted:
					// keg, marker, and links all stay for retry.
				} else if target_state == .Directory && receipt_unknown {
					// Receipt state unknown (see above): deleting the
					// target could destroy a committed keg whose
					// receipt merely could not be inspected. Keep
					// keg and marker; rec.incomplete retains the
					// recovery payload for retry.
				} else if selection_unknown || parked_unknown {
					// Selection or parked-backup inspection
					// inconclusive (see above): keep keg,
					// marker, and links; rec.incomplete
					// retains the recovery payload for retry.
					// Confirmed-incomplete targets (a
					// conclusive Mismatch) still reach the
					// cleanup below.
				} else if target_state == .Directory {
					cleanup_attempted = true
					// Remove any links created by the failed target
					// before deleting it (important for fresh installs
					// and upgrades alike).
					unlinked, ufailed := 0, 0
					target_dir_prefix := fmt.tprintf("%s/", target_path)
					// Staging-bin links separately: a keg whose bin
					// is a symlink (bin -> libexec/bin) stages
					// PREFIX/bin/tool via link_keg_bin, but the
					// shared-file walk skips the top-level bin
					// symlink and its libexec walk addresses
					// PREFIX/libexec/bin/tool instead. Without
					// this, deleting the target leaves the staging
					// command dangling and repair accepts the
					// dangling destination as already restored.
					// Failure counts into ufailed, retaining the
					// keg and marker below for retry.
					if _, bin_complete := installer.unlink_keg_bin_links(target_path, fmt.tprintf("%s/bin", installer.PREFIX)); !bin_complete {
						ufailed += 1
					}
					installer.unlink_keg_files(target_path, installer.PREFIX, target_dir_prefix, false, &unlinked, &ufailed)
					if installer.HOMEBREW_PREFIX != installer.PREFIX {
						installer.unlink_keg_files(target_path, installer.HOMEBREW_PREFIX, target_dir_prefix, false, &unlinked, &ufailed)
					}
					// Remove opt links that point at this owned failed target
					// for fresh installs and upgrades before restoring snapshot state.
					// A failed removal must retain the keg: deleting it
					// would leave a dangling opt symlink that
					// restore_opt_snapshot deliberately preserves, so the
					// backup restore could not repair the previous opt
					// selection either.
					cleanup_failed := ufailed > 0
					opt_link := fmt.tprintf("%s/opt/%s", installer.PREFIX, name)
					if remove_owned_opt_link(opt_link, target_path) {
						cleanup_failed = true
					}
					if installer.HOMEBREW_PREFIX != installer.PREFIX {
						hb_opt_link := fmt.tprintf("%s/opt/%s", installer.HOMEBREW_PREFIX, name)
						if remove_owned_opt_link(hb_opt_link, target_path) {
							cleanup_failed = true
						}
					}
					if cleanup_failed {
						fmt.eprintf("Warning: could not remove all links for incomplete target keg %s; retaining keg and marker for retry\n", target_path)
						rec.incomplete = true
					} else {
						// Claimed exact-target removal: a
						// version check followed by an
						// unconditional remove races a
						// Homebrew replacement of the record
						// (it does not honor the formula lock)
						// and would delete the newer
						// selection's record. A foreign
						// replacement is preserved and
						// completes; failure retains recovery.
						record_removed := installer.remove_linked_keg_record_if_version(name, version)
						if !record_removed {
							fmt.eprintf("Warning: could not remove linked record for %s; retaining keg and marker for retry\n", name)
							rec.incomplete = true
						} else if rem_err := os.remove_all(target_path); rem_err != nil {
							fmt.eprintf("Warning: failed to remove incomplete target keg %s: %v\n", target_path, rem_err)
							rec.incomplete = true
						} else {
							rec.removed_target = true
						}
					}
				}
				if inspect_dir(target_path) == .Absent {
					// As above: marker-removal failure
					// retains recovery; removed_target
					// stands, only cleanup is owed.
					if merr := os.remove(target_marker); merr != nil && merr != .Not_Exist {
						fmt.eprintf("Warning: could not remove target marker %s; retaining recovery for retry\n", target_marker)
						rec.incomplete = true
					}
				}
				// rmdir(2) removes cellar_dir only if it is now empty.
				_ = os.remove(cellar_dir)
			}
		}
	}

	// A target cleanup already proved could not be removed stays
	// pending while it is present, even if its marker has since
	// become foreign or vanished (ownership to delete it is then
	// unproven): consuming the recovery here would let the
	// already-installed check accept the failed keg. Confirmed
	// absence satisfies the retained evidence.
	if target_retained && len(version) > 0 && !rec.removed_target && !rec.committed_target {
		target_path := fmt.tprintf("%s/%s", cellar_dir, version)
		if inspect_dir(target_path) != .Absent {
			rec.incomplete = true
			rec.retained_target = true
		}
	}
	if rec.incomplete && cleanup_attempted && len(version) > 0 && !rec.removed_target && !rec.committed_target &&
	   rec.target_marker_owned {
		// Owned target survived actual cleanup: callers queueing
		// recovery must persist the retained-target evidence with
		// it. An inspection-only failure (selection, parked-backup,
		// receipt, or target state unknown) never reaches cleanup
		// and must not set it — see cleanup_attempted above; the
		// retry re-inspects and can still prove commitment.
		if inspect_dir(fmt.tprintf("%s/%s", cellar_dir, version)) != .Absent {
			rec.retained_target = true
		}
	}

	// Restore all parked backup directories owned by this attempt
	// so link repair never depends on directory enumeration order.
	// Ownership markers, not the attempt's force flag, decide:
	// gating on force would consume the payload and strand an
	// owned backup whenever the flag and the parking disagree.
	// Skip while target cleanup is incomplete: restoring now would
	// remove the backup, and the retry's committed-target check
	// (backup absent) would accept the retained target without the
	// link repair the first pass could not finish.
	if !rec.incomplete {
		infos, rerr := os.read_directory_by_path(cellar_dir, 0, context.allocator)
		if rerr == nil {
			defer os.file_info_slice_delete(infos, context.allocator)
			prefix :: ".ubrew_bak_"
			for info in infos {
				// Backup directories, plus stale marker files whose
				// backup never landed (killed between marker write
				// and park rename): restore_parked_keg cleans those.
				is_backup_dir := info.type == .Directory && strings.has_prefix(info.name, prefix)
				is_stale_marker := info.type == .Regular && strings.has_prefix(info.name, prefix) &&
					strings.has_suffix(info.name, ".active")
				if !is_backup_dir && !is_stale_marker {
					continue
				}
				ver := info.name[len(prefix):]
				if is_stale_marker {
					ver = ver[:len(ver) - len(".active")]
				}
				if len(ver) == 0 do continue
				bak_path := fmt.tprintf("%s/%s%s", cellar_dir, prefix, ver)
				marker_path := fmt.tprintf("%s.active", bak_path)
				// A bounded backup name truncates a long
				// version to a hashed key; the marker
				// content records the full version, which
				// is the restore destination. An unreadable
				// marker keeps the key spelling:
				// restore_parked_keg then fails closed and
				// retains both for retry.
				marker_discard_owned := false
				if marker_data, merr := os.read_entire_file(marker_path, context.temp_allocator); merr == nil {
					marker_text := string(marker_data)
					if recorded := installer.marker_recorded_version(marker_text); len(recorded) > 0 &&
					   !strings.contains(recorded, "/") && recorded != "." && recorded != ".." {
						ver = strings.clone(recorded, context.temp_allocator)
					}
					marker_discard_owned = installer.marker_is_discard(marker_text) &&
						installer.marker_is_discard_owned(marker_text)
					delete(marker_data, context.temp_allocator)
				}
				orig_path := fmt.tprintf("%s/%s", cellar_dir, ver)
				// Only restore backups owned by this attempt's child PID,
				// and never delete a keg recreated at orig_path meanwhile:
				// the marker proves ownership of the backup, not of the
				// destination (parked versions are never the target).
				defer_discard_marker := evidence_payload != nil
				outcome := restore_parked_keg(bak_path, orig_path, marker_path, expected_pid, defer_discard_marker)
				if outcome != .Not_Owned {
					rec.parked_marker_owned = true
				}
				switch outcome {
				case .Not_Owned:
					if os.is_dir(orig_path) && ver == old_version {
						rec.old_keg_preserved = true
					rec.preserved_version = old_version
					}
				case .Occupied:
					// A keg of this version exists again; do not record
					// an Uninstall for it. Backup stays parked (warned)
					// and recovery is incomplete: retaining the payload
					// is the only retry that can restore it once the
					// destination is resolved, instead of leaving the
					// old keg hidden with no record.
					rec.incomplete = true
					if ver == old_version {
						rec.old_keg_preserved = true
					rec.preserved_version = old_version
					}
				case .Failed:
					// Backup and marker are retained by
					// restore_parked_keg; mark recovery incomplete so
					// every caller retains/queues a retry instead of
					// deleting the payload and leaving the previous
					// keg hidden with no automatic restoration.
					rec.incomplete = true
					if ver == old_version {
						rec.old_keg_corrupted = true
					}
				case .Restored, .Restored_Marker_Pending:
					if ver == old_version {
						rec.restored_old_version = true
					rec.preserved_version = old_version
					}
					rec.restored_backup = true
					if outcome == .Restored_Marker_Pending {
						// Keg is back but its marker survives: retain
						// recovery so the retry (stale-marker path,
						// same owner PID) removes it instead of a
						// later forced install skipping parking.
						rec.incomplete = true
					}
				case .Stale_Cleaned:
					// Killed before the park rename: orig keg never
					// moved, stale marker removed. Nothing restored,
					// nothing incomplete.
					if ver == old_version && os.is_dir(orig_path) {
						rec.old_keg_preserved = true
					rec.preserved_version = old_version
					}
				case .Discarded:
					// Commit persisted before backup deletion began;
					// persist the completed removal fact (including
					// pre-deletion ownership captured in the marker)
					// before dropping the discard marker so history
					// settlement still records Uninstall.
					if evidence_payload != nil {
						persisted_ok := true
						if len(ver) > 0 {
							is_prior := len(old_version) > 0 && ver == old_version
							updated := evidence_payload^
							merged_version, merged_owned, merged_prior := merge_removed_facts(
								updated.removed_version, updated.removed_ubrew_owned, updated.removed_prior,
								ver, marker_discard_owned, is_prior, updated.old_version)
							updated.removed_version = merged_version
							updated.removed_ubrew_owned = merged_owned
							updated.removed_prior = merged_prior
							if merged_owned && !updated.history_uninstall_settled {
								updated.history_uninstall_pending = true
							}
							if persist_deferred_recovery(installer.UBREW_ROOT, updated) {
								prev_removed := evidence_payload.removed_version
								if merged_version != prev_removed {
									evidence_payload.removed_version = strings.clone(merged_version, context.allocator)
									delete(prev_removed, context.allocator)
								}
								evidence_payload.removed_ubrew_owned = merged_owned
								evidence_payload.removed_prior = merged_prior
								evidence_payload.history_uninstall_pending = updated.history_uninstall_pending
							} else {
								persisted_ok = false
								rec.incomplete = true
								fmt.eprintf("Warning: could not persist discarded-backup removal evidence for %s %s; retaining marker %s for retry\n", name, ver, marker_path)
							}
						}
						if persisted_ok {
							if merr := os.remove(marker_path); merr != nil && merr != .Not_Exist {
								rec.incomplete = true
								fmt.eprintf("Warning: could not remove discard marker %s after persisting removal evidence; retaining recovery for retry\n", marker_path)
							}
						}
					}
				}
			}
		} else if rerr != .Not_Exist {
			// The cellar could not be enumerated: parked backups this
			// scan never saw may exist, so recovery is incomplete and
			// the payload must be retained for a later retry. A missing
			// cellar simply means there is nothing parked.
			rec.incomplete = true
		}
	}

	// Extraction stages of this attempt (version + PID) are
	// recovery state too: a stage whose removal failed in the
	// kernel/parent cleanup is retried here, under the formula
	// lock, with the payload's original version and PID, and a
	// still-failing removal keeps recovery incomplete so the
	// payload is retained instead of consumed with the stage
	// stranded under the dead attempt's name.
	if len(version) > 0 {
		if !installer.cleanup_bottle_stages(cellar_dir, version, expected_pid) {
			rec.incomplete = true
		}
	}

	return rec
}

@(private)
drain_deferred_install_reaps :: proc() {
	Reaped :: struct {
		entry:  Deferred_Install_Reap,
		status: c.int,
	}
	reaped_entries := make([dynamic]Reaped, context.temp_allocator)
	sync.mutex_lock(&deferred_install_reap_mu)
	i := 0
	for i < len(deferred_install_reaps) {
		entry := deferred_install_reaps[i]
		if entry.child_reaped {
			append(&reaped_entries, Reaped{entry = entry, status = 1})
			unordered_remove(&deferred_install_reaps, i)
			continue
		}
		reaped, status := install_reap_child(entry.pid)
		if reaped {
			append(&reaped_entries, Reaped{entry = entry, status = status})
			unordered_remove(&deferred_install_reaps, i)
		} else {
			i += 1
		}
	}
	sync.mutex_unlock(&deferred_install_reap_mu)
	// Outside the lock: descendant cleanup + stage removal can do real I/O.
	for reaped in reaped_entries {
		entry := reaped.entry
		stage_cleanup_failed := false
		// Stage cleanup is bound to this attempt by the formula
		// lock, not by PID+version alone: a new installer that
		// reused the child's PID and is extracting the same
		// version holds the lock, and cleaning its active stage
		// by name would delete the extraction in progress.
		// Acquire the lock before cleaning and reuse it for
		// recovery below; when it is busy, treat cleanup as
		// failed so recovery requeues/persists instead of
		// dropping the entry with the stage unexamined.
		stage_lock_fd: posix.FD = -1
		stage_lock_acquired := false
		stage_lock_tried := false
		if !entry.child_reaped {
			// Group cleanup already happened pre-reap in
			// install_reap_child; signalling here, after the
			// leader was reaped, could hit a reused group ID.
			if len(entry.version) > 0 {
				stage_lock_tried = true
				fd, acquired, _ := try_acquire_formula_lock(entry.name)
				if acquired {
					stage_lock_fd = fd
					stage_lock_acquired = true
					stage_cleanup_failed = !installer.cleanup_bottle_stages(
						fmt.tprintf("%s/%s", installer.CELLAR_DIR, entry.name),
						entry.version,
						fmt.tprintf("%d", entry.pid),
					)
				} else {
					stage_cleanup_failed = true
				}
			}
		}
		// Retry recovery skipped while the formula lock was held, now
		// that the child is dead. A zombie that actually exited
		// Installed/NoOp needs none, unless its stage cleanup
		// failed: recovery (recover_marker_owned_kegs) retries
		// the stage under the lock and retains the payload
		// while it still fails, instead of dropping the entry
		// with the stage stranded. Lock still busy: re-queue
		// with a bounded attempt count instead of dropping
		// recovery.
		needs_recovery := (entry.has_recovery || stage_cleanup_failed ||
			 install_outcome_of_status(reaped.status) == .Failed)
		if needs_recovery {
			lock_fd, lock_acquired := stage_lock_fd, stage_lock_acquired
			if !stage_lock_tried {
				lock_fd, lock_acquired, _ = try_acquire_formula_lock(entry.name)
			}
			if !lock_acquired {
				// Lock still busy: make recovery durable before
				// requeueing or giving up, or command exit loses
				// it entirely (the entry may never have been
				// queued with recovery while the child was alive).
				if !entry.has_recovery {
					entry.has_recovery = true
					entry.force = true
				}
				if !entry.recovery_persisted {
					entry.recovery_persisted = persist_deferred_entry_recovery_no_replace(entry)
				}
				entry.attempts += 1
				if entry.attempts >= 32 {
					// In-process retries stop here, but a persisted
					// payload is still consumed by the next install
					// of the formula under its lock.
					if entry.recovery_persisted {
						fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
					} else {
						fmt.eprintf("Warning: giving up deferred recovery for %s after %d attempts; check %s/%s for parked/incomplete kegs\n", entry.name, entry.attempts, installer.CELLAR_DIR, entry.name)
					}
					destroy_deferred_entry(&entry)
				} else {
					entry.child_reaped = true
					entry.has_recovery = true
					sync.mutex_lock(&deferred_install_reap_mu)
					append_deferred_install_reap(entry)
					sync.mutex_unlock(&deferred_install_reap_mu)
				}
				continue
			}
			child_payload_merged := false
			identity_mismatch := false
			{
				// The persisted payload may carry evidence this
				// entry could not see when it was queued (it was
				// unreadable then): merge it now, and never run
				// recovery while it is still unreadable — with
				// target_retained unknown, the committed-target
				// check could accept a retained failed keg and
				// the payload deletion below would consume the
				// only retry evidence.
				existing, existing_ok, existing_read_failed := load_deferred_recovery(
					deferred_recovery_path(installer.UBREW_ROOT, entry.name, entry.pid),
					entry.name,
				)
				if existing_read_failed {
					entry.attempts += 1
					posix.close(lock_fd)
					if entry.attempts >= 32 {
						fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
						destroy_deferred_entry(&entry)
					} else {
						entry.child_reaped = true
						sync.mutex_lock(&deferred_install_reap_mu)
						append_deferred_install_reap(entry)
						sync.mutex_unlock(&deferred_install_reap_mu)
					}
					continue
				}
				if existing_ok && deferred_payload_identity_mismatch(existing, entry) {
					// The payload at this PID path provably belongs
					// to a newer attempt (recycled PID): merging it
					// would adopt its snapshot/flags under this
					// entry's old target version, recovery keyed
					// by PID would touch its markers, and the
					// payload deletion below would retire its
					// recovery. Leave every record untouched; the
					// mismatch branch below settles only this
					// entry's own pending history. The entry's
					// attempt identity is recorded even without a
					// retained report, so this check is valid
					// across PID reuse.
					identity_mismatch = true
					destroy_deferred_recovery_payload(&existing)
				} else if existing_ok && entry.has_recovery {
					child_payload_merged = true
					// Lock-time prior version from the child's
					// payload, even when empty (fresh): the
					// entry may carry the parent's pre-batch
					// snapshot, whose parked backup this
					// attempt never created.
					delete(entry.old_version, context.allocator)
					entry.old_version = strings.clone(existing.old_version, context.allocator)
					entry.target_retained = entry.target_retained || existing.target_retained
					entry.target_committed = entry.target_committed || existing.target_committed
					entry.attempt_mutated = entry.attempt_mutated || existing.attempt_mutated
					entry.removal_in_progress = entry.removal_in_progress || existing.removal_in_progress
					entry.history_install_pending, entry.history_install_settled = merge_history_flags(
						entry.history_install_pending, entry.history_install_settled,
						existing.history_install_pending, existing.history_install_settled)
					entry.history_uninstall_pending, entry.history_uninstall_settled = merge_history_flags(
						entry.history_uninstall_pending, entry.history_uninstall_settled,
						existing.history_uninstall_pending, existing.history_uninstall_settled)
					if len(entry.result_file) == 0 && len(existing.result_file) > 0 {
						entry.result_file = strings.clone(existing.result_file, context.allocator)
					}
					if len(entry.history_event_id) == 0 && len(existing.history_event_id) > 0 {
						entry.history_event_id = strings.clone(existing.history_event_id, context.allocator)
					}
					{
						merged_version, merged_owned, merged_prior := merge_removed_facts(
							entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior,
							existing.removed_version, existing.removed_ubrew_owned, existing.removed_prior,
							existing.old_version)
						if merged_version != entry.removed_version {
							delete(entry.removed_version, context.allocator)
							entry.removed_version = strings.clone(merged_version, context.allocator)
						}
						entry.removed_ubrew_owned = merged_owned
						entry.removed_prior = merged_prior
					}
					if prefer_existing_snapshot(entry.snapshot.inspection_failed, entry.snapshot.selection_generation,
					   existing.snapshot_inspection_failed, existing.snapshot_selection_generation) {
						merged := clone_keg_repair_snapshots(Keg_Repair_Snapshots{
							name = existing.snapshot_name,
							failed_version = existing.snapshot_failed_version,
							old_linked_version = existing.snapshot_old_linked_version,
							old_prefix_opt_target = existing.snapshot_old_prefix_opt,
							old_hb_opt_target = existing.snapshot_old_hb_opt,
							old_version = existing.snapshot_old_version,
							inspection_failed = existing.snapshot_inspection_failed,
							selection_generation = existing.snapshot_selection_generation,
						})
						delete(entry.snapshot.name, context.allocator)
						delete(entry.snapshot.failed_version, context.allocator)
						delete(entry.snapshot.old_linked_version, context.allocator)
						delete(entry.snapshot.old_prefix_opt_target, context.allocator)
						delete(entry.snapshot.old_hb_opt_target, context.allocator)
						delete(entry.snapshot.old_version, context.allocator)
						entry.snapshot = merged
					}
					destroy_deferred_recovery_payload(&existing)
				} else if existing_ok {
					destroy_deferred_recovery_payload(&existing)
				}
			}
			// Supplement records from a lock-blocked parent carry
			// pending history / report evidence the child's
			// payload lacks; merge them under the lock. They are
			// not deleted here: consume's pre-merge/orphan pass
			// retires them, and event-id deduplication plus
			// settlement flags make re-merging idempotent. An
			// unreadable supplement retains the entry, like an
			// unreadable payload, so its owed history is not
			// discarded with the report.
			supplements, supplement_read_failed := load_deferred_supplements(installer.UBREW_ROOT, entry.name, entry.pid)
			if supplement_read_failed {
				destroy_deferred_supplements(&supplements)
				entry.attempts += 1
				posix.close(lock_fd)
				if entry.attempts >= 32 {
					fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
					destroy_deferred_entry(&entry)
				} else {
					entry.child_reaped = true
					entry.has_recovery = true
					sync.mutex_lock(&deferred_install_reap_mu)
					append_deferred_install_reap(entry)
					sync.mutex_unlock(&deferred_install_reap_mu)
				}
				continue
			}
			for supplement in supplements {
				src := supplement.payload
				if deferred_supplement_standalone_obligation(src) {
					// Distinct later obligation, not this
					// entry's evidence; consume settles it
					// after this attempt's payload.
					continue
				}
				if deferred_payload_identity_mismatch(src, entry) {
					// Another attempt's supplement at this
					// recycled PID: leave it for its own
					// consumer, never merge its flags/snapshot.
					continue
				}
				entry.has_recovery = true
				// As in merge_deferred_supplement: a settled or
				// retained-uncommitted entry must not regain
				// commitment from a stale supplement.
				entry_settled_against_commitment := entry.history_install_settled ||
					(entry.target_retained && !entry.target_committed)
				entry.history_install_pending, entry.history_install_settled = merge_history_flags(
					entry.history_install_pending, entry.history_install_settled,
					src.history_install_pending, src.history_install_settled)
				entry.history_uninstall_pending, entry.history_uninstall_settled = merge_history_flags(
					entry.history_uninstall_pending, entry.history_uninstall_settled,
					src.history_uninstall_pending, src.history_uninstall_settled)
				entry.target_retained = entry.target_retained || src.target_retained
				if !entry_settled_against_commitment {
					entry.target_committed = entry.target_committed || src.target_committed
				}
				entry.attempt_mutated = entry.attempt_mutated || src.attempt_mutated
				entry.removal_in_progress = entry.removal_in_progress || src.removal_in_progress
				if len(entry.result_file) == 0 && len(src.result_file) > 0 {
					entry.result_file = strings.clone(src.result_file, context.allocator)
				}
				if len(entry.history_event_id) == 0 && len(src.history_event_id) > 0 {
					entry.history_event_id = strings.clone(src.history_event_id, context.allocator)
				}
				{
					prior := entry.old_version if len(entry.old_version) > 0 else src.old_version
					merged_version, merged_owned, merged_prior := merge_removed_facts(
						entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior,
						src.removed_version, src.removed_ubrew_owned, src.removed_prior, prior)
					if merged_version != entry.removed_version {
						delete(entry.removed_version, context.allocator)
						entry.removed_version = strings.clone(merged_version, context.allocator)
					}
					entry.removed_ubrew_owned = merged_owned
					entry.removed_prior = merged_prior
				}
				if !child_payload_merged && len(entry.old_version) == 0 && len(src.old_version) > 0 {
					delete(entry.old_version, context.allocator)
					entry.old_version = strings.clone(src.old_version, context.allocator)
				}
				if len(entry.snapshot.name) == 0 && len(src.snapshot_name) > 0 {
					merged := clone_keg_repair_snapshots(Keg_Repair_Snapshots{
						name = src.snapshot_name,
						failed_version = src.snapshot_failed_version,
						old_linked_version = src.snapshot_old_linked_version,
						old_prefix_opt_target = src.snapshot_old_prefix_opt,
						old_hb_opt_target = src.snapshot_old_hb_opt,
						old_version = src.snapshot_old_version,
						inspection_failed = src.snapshot_inspection_failed,
						selection_generation = src.snapshot_selection_generation,
					})
					delete(entry.snapshot.name, context.allocator)
					delete(entry.snapshot.failed_version, context.allocator)
					delete(entry.snapshot.old_linked_version, context.allocator)
					delete(entry.snapshot.old_prefix_opt_target, context.allocator)
					delete(entry.snapshot.old_hb_opt_target, context.allocator)
					delete(entry.snapshot.old_version, context.allocator)
					entry.snapshot = merged
				}
			}
			destroy_deferred_supplements(&supplements)
			// Read the retained report up front, as in consume:
			// pending history must be submitted before any discard,
			// and an unreadable report retains the entry while
			// history is pending.
			report: Install_Kernel_Report
			report_present, report_committed, report_failed := false, false, false
			if len(entry.result_file) > 0 {
				report, report_present, report_committed, report_failed =
					retained_report_evidence(entry.result_file, entry.version)
			}
			if identity_mismatch {
				// Newer attempt's payload at this recycled PID
				// (see the merge guard above): its payload,
				// supplements, and markers are left untouched
				// for its own consumer. Marker recovery here is
				// PID-scoped, so running it could remove the
				// newer incomplete target or restore its parked
				// backups under this entry's old version, and
				// persisting/deleting the payload path would
				// retire its recovery. Only this entry's own
				// pending history settles, from its own report
				// and flags; a failure retains the entry
				// in memory (never overwriting the newer
				// payload), and at the attempt bound its
				// obligation is preserved as an identity-bound
				// supplement the orphan pass settles once the
				// newer main payload is gone.
				fmt.eprintf("Warning: deferred recovery payload for %s belongs to a newer attempt; leaving it for its own consumer\n", entry.name)
				history_pending := entry.history_install_pending || entry.history_uninstall_pending
				history_settled := true
				if history_pending && report_failed {
					history_settled = false
				} else if history_pending {
					if report_committed && !(entry.history_uninstall_pending && !entry.history_install_pending) {
						entry.target_committed = true
					}
					install_settled, uninstall_settled := submit_pending_deferred_history(entry.name, entry.version, entry.old_version,
						entry.history_install_pending, entry.history_uninstall_pending,
						report, report_present, Marker_Recovery{},
						entry.history_event_id if len(entry.history_event_id) > 0 else deferred_history_event_id(entry.name, entry.pid, deferred_entry_attempt_result_file(entry)), entry.target_committed, entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior)
					if entry.history_install_pending && install_settled {
						entry.history_install_settled = true
					}
					if entry.history_uninstall_pending && uninstall_settled {
						entry.history_uninstall_settled = true
					}
					entry.history_install_pending = entry.history_install_pending && !install_settled
					entry.history_uninstall_pending = entry.history_uninstall_pending && !uninstall_settled
					history_settled = install_settled && uninstall_settled
				}
				if !history_settled {
					entry.attempts += 1
					destroy_retained_report(&report)
					if entry.attempts >= 32 {
						entry.has_recovery = true
						// Persist under the formula lock, like
						// every other drain publication: closing
						// first lets a competitor consume/publish
						// between the identity check above and
						// this write.
						_ = persist_deferred_supplement(installer.UBREW_ROOT, deferred_entry_payload(entry))
						fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
						destroy_deferred_entry(&entry)
					} else {
						entry.child_reaped = true
						entry.has_recovery = true
						sync.mutex_lock(&deferred_install_reap_mu)
						append_deferred_install_reap(entry)
						sync.mutex_unlock(&deferred_install_reap_mu)
					}
					posix.close(lock_fd)
					continue
				}
				if len(entry.result_file) > 0 {
					_ = os.remove(entry.result_file)
				}
				posix.close(lock_fd)
				destroy_retained_report(&report)
				destroy_deferred_entry(&entry)
				continue
			}
			if entry.has_recovery && !entry.removal_in_progress &&
			   (deferred_recovery_superseded(entry.name, entry.version, entry.pid) ||
			    deferred_recovery_third_selection(deferred_entry_payload(entry))) {
				// Same supersession checks as consume, under
				// the formula lock: another installer already
				// consumed this attempt's payload (existing_ok
				// false above) and committed a healthy
				// selection, so this in-memory entry is stale.
				// Replaying it would keep its old
				// target_retained over the healthy keg, mark
				// the target incomplete, and republish the
				// obsolete payload. The helpers return false
				// while any marker is still owned or marker
				// inspection is inconclusive, preserving those
				// entries for the recovery pass below. Pending
				// history is submitted first; while the report is
				// unreadable the entry is retained instead of
				// discarding the only history evidence.
				if (entry.history_install_pending || entry.history_uninstall_pending) && report_failed {
					entry.attempts += 1
					destroy_retained_report(&report)
					if entry.attempts >= 32 {
						if !entry.recovery_persisted {
							// Persist under the formula lock:
							// closing first lets a competitor
							// consume/publish between the
							// supersession check above and this
							// write, and the stale payload could
							// overwrite its recovery.
							entry.recovery_persisted = persist_deferred_entry_recovery(entry)
						}
						fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
						destroy_deferred_entry(&entry)
					} else {
						entry.child_reaped = true
						sync.mutex_lock(&deferred_install_reap_mu)
						append_deferred_install_reap(entry)
						sync.mutex_unlock(&deferred_install_reap_mu)
					}
					posix.close(lock_fd)
					continue
				}
				if entry.history_install_pending || entry.history_uninstall_pending {
					if report_committed && !(entry.history_uninstall_pending && !entry.history_install_pending) {
						entry.target_committed = true
					}
					install_settled, uninstall_settled := submit_pending_deferred_history(entry.name, entry.version, entry.old_version,
						entry.history_install_pending, entry.history_uninstall_pending,
						report, report_present, Marker_Recovery{},
						entry.history_event_id if len(entry.history_event_id) > 0 else deferred_history_event_id(entry.name, entry.pid, deferred_entry_attempt_result_file(entry)), entry.target_committed, entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior)
					if !install_settled || !uninstall_settled {
						if entry.history_install_pending && install_settled {
							entry.history_install_settled = true
						}
						if entry.history_uninstall_pending && uninstall_settled {
							entry.history_uninstall_settled = true
						}
						entry.history_install_pending = entry.history_install_pending && !install_settled
						entry.history_uninstall_pending = entry.history_uninstall_pending && !uninstall_settled
						entry.has_recovery = true
						entry.recovery_persisted = persist_deferred_entry_recovery(entry)
						fmt.eprintf("Warning: could not persist pending history for %s; retaining recovery for retry\n", entry.name)
						posix.close(lock_fd)
						destroy_retained_report(&report)
						if !entry.recovery_persisted && entry.attempts < 32 {
							entry.attempts += 1
							entry.child_reaped = true
							sync.mutex_lock(&deferred_install_reap_mu)
							append_deferred_install_reap(entry)
							sync.mutex_unlock(&deferred_install_reap_mu)
						} else {
							destroy_deferred_entry(&entry)
						}
						continue
					}
				}
				remove_deferred_recovery_file_if_owned(installer.UBREW_ROOT, entry)
				if len(entry.result_file) > 0 {
					_ = os.remove(entry.result_file)
				}
				posix.close(lock_fd)
				destroy_retained_report(&report)
				destroy_deferred_entry(&entry)
				continue
			}
			if len(entry.result_file) > 0 {
				// Retained unreadable report: still unreadable
				// retains recovery for a later drain/consume
				// instead of destructive recovery with
				// target_committed=false, or discarding history
				// still owed from it.
				if report_failed && (!entry.target_committed || entry.history_install_pending || entry.history_uninstall_pending) {
					entry.attempts += 1
					if entry.attempts >= 32 {
						if !entry.recovery_persisted {
							entry.has_recovery = true
							// Persist under the formula lock:
							// closing first lets a competitor
							// consume/publish between the merge
							// above and this write, and the stale
							// payload could overwrite its
							// recovery.
							entry.recovery_persisted = persist_deferred_entry_recovery(entry)
						}
						fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
						destroy_deferred_entry(&entry)
					} else {
						entry.child_reaped = true
						entry.has_recovery = true
						sync.mutex_lock(&deferred_install_reap_mu)
						append_deferred_install_reap(entry)
						sync.mutex_unlock(&deferred_install_reap_mu)
					}
					posix.close(lock_fd)
					destroy_retained_report(&report)
					continue
				}
				if report_committed && !(entry.history_uninstall_pending && !entry.history_install_pending) {
					entry.target_committed = true
				}
			}
			force := entry.force if entry.has_recovery else true
			// Same pre-link-removal evidence gate as consume: the
			// drain's later payload writes can fail (or the command
			// exit first), so retained evidence must be durable
			// before links are removed, not only refreshed after.
			evidence_payload := deferred_entry_payload(entry)
			evidence_payload.force = force
			rec := recover_marker_owned_kegs(
				entry.name, entry.version, entry.old_version,
				fmt.tprintf("%d", entry.pid), entry.target_retained,
				entry.target_committed,
				&evidence_payload,
				entry.recovery_persisted && entry.target_retained,
			)
			if rec.retained_evidence_persisted {
				entry.has_recovery = true
				entry.recovery_persisted = true
				entry.target_retained = entry.target_retained || evidence_payload.target_retained
				entry.attempt_mutated = entry.attempt_mutated || evidence_payload.attempt_mutated
				// The evidence gate durably cleared the
				// commitment and settled the pending
				// Install before removing the target;
				// carry that into the entry so a later
				// drain persist (e.g. history still
				// unsettled behind an unreadable report)
				// cannot overwrite the cleared payload
				// with the stale pending Install.
				entry.target_committed = evidence_payload.target_committed
				entry.history_install_pending = evidence_payload.history_install_pending
				entry.history_install_settled = evidence_payload.history_install_settled
			}
			if rec.committed_evidence_persisted {
				entry.has_recovery = true
				entry.recovery_persisted = true
				entry.target_committed = true
				entry.target_retained = false
			}
			if rec.removed_target {
				// Settle pending history before discarding the
				// report (no Install for a removed target, only a
				// proven Uninstall) and clear the flags so a retry
				// or the completion path cannot submit it twice.
				history_settled := true
				if (entry.history_install_pending || entry.history_uninstall_pending) && !report_failed {
					install_settled, uninstall_settled := submit_pending_deferred_history(entry.name, entry.version, entry.old_version,
						entry.history_install_pending, entry.history_uninstall_pending,
						report, report_present, rec,
						entry.history_event_id if len(entry.history_event_id) > 0 else deferred_history_event_id(entry.name, entry.pid, deferred_entry_attempt_result_file(entry)), entry.target_committed, entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior)
					if entry.history_install_pending && install_settled {
						entry.history_install_settled = true
					}
					if entry.history_uninstall_pending && uninstall_settled {
						entry.history_uninstall_settled = true
					}
					entry.history_install_pending = entry.history_install_pending && !install_settled
					entry.history_uninstall_pending = entry.history_uninstall_pending && !uninstall_settled
					history_settled = install_settled && uninstall_settled
				}
				entry.target_retained = false
				entry.target_committed = false
				if history_settled && len(entry.result_file) > 0 {
					// Committed evidence for the removed keg must
					// not carry over to a recreated keg.
					_ = os.remove(entry.result_file)
					delete(entry.result_file, context.allocator)
					entry.result_file = ""
				}
			} else if rec.committed_target {
				entry.target_committed = true
				entry.target_retained = false
			} else if rec.retained_target {
				entry.target_retained = true
			}
			attempt_mutated := entry.attempt_mutated || entry.removal_in_progress || rec.removed_target || rec.restored_backup ||
				rec.target_marker_owned || rec.parked_marker_owned
			repair_pending := false
			if entry.has_recovery && attempt_mutated && !rec.incomplete && !install_committed_unless_removal(entry.name, entry.version, "", rec, entry.removal_in_progress) {
				repair_pending = !repair_prefix_links_after_failure(entry.snapshot)
			}
			if rec.incomplete || repair_pending {
				// Owned incomplete target not removable, or link/record
				// repair still pending: retain the payload and retry on
				// a later drain (bounded), so a later install consumes
				// it under the lock instead of mistaking the target for
				// a completed keg.
				entry.attempts += 1
				// Publish the retained payload below while still holding
				// the formula lock, serialized with consumption; the
				// lock is closed after the persist/queue.
				// Keg markers this attempt owned may already be consumed;
				// carry the mutation evidence on the retained entry or
				// the retry would skip the still-pending link repair.
				entry.attempt_mutated = attempt_mutated || repair_pending
				if entry.attempts >= 32 && entry.has_recovery {
					// Persist this pass's evidence (retained/
					// committed target, mutation) while still
					// holding the formula lock, incomplete
					// passes included: the in-memory entry is
					// about to be dropped, and a payload left
					// with target_retained=false lets the next
					// consume mistake the retained keg for a
					// committed replacement and skip repair.
					entry.recovery_persisted = persist_deferred_entry_recovery(entry) || rec.retained_evidence_persisted
					fmt.eprintf("Warning: giving up in-process deferred recovery for %s after %d attempts; the next install will consume the persisted recovery\n", entry.name, entry.attempts)
					destroy_deferred_entry(&entry)
				} else {
					if !entry.has_recovery {
						entry.has_recovery = true
						entry.force = force
					}
					// Refresh (or create) the persisted payload
					// under the formula lock so a later process's
					// consume sees this pass's retained/committed
					// and mutation evidence, not only the
					// in-memory entry's: an incomplete pass that
					// removed links and retained the target must
					// not leave target_retained=false on disk.
					entry.recovery_persisted = persist_deferred_entry_recovery(entry) || rec.retained_evidence_persisted
					entry.child_reaped = true
					sync.mutex_lock(&deferred_install_reap_mu)
					append_deferred_install_reap(entry)
					sync.mutex_unlock(&deferred_install_reap_mu)
				}
				posix.close(lock_fd)
				destroy_retained_report(&report)
				continue
			}
			// Recovery complete: submit any history the parent owed
			// this attempt before discarding the report and payload
			// that prove it, exactly once.
			history_settled := true
			if (entry.history_install_pending || entry.history_uninstall_pending) && !report_failed {
				install_settled, uninstall_settled := submit_pending_deferred_history(entry.name, entry.version, entry.old_version,
					entry.history_install_pending, entry.history_uninstall_pending,
					report, report_present, rec,
					entry.history_event_id if len(entry.history_event_id) > 0 else deferred_history_event_id(entry.name, entry.pid, deferred_entry_attempt_result_file(entry)), entry.target_committed, entry.removed_version, entry.removed_ubrew_owned, entry.removed_prior)
				if entry.history_install_pending && install_settled {
					entry.history_install_settled = true
				}
				if entry.history_uninstall_pending && uninstall_settled {
					entry.history_uninstall_settled = true
				}
				entry.history_install_pending = entry.history_install_pending && !install_settled
				entry.history_uninstall_pending = entry.history_uninstall_pending && !uninstall_settled
				history_settled = install_settled && uninstall_settled
			}
			if !history_settled {
				// Carry recovery-proven commitment into the
				// retained payload (marker already dropped):
				// the retry must not settle the Install as
				// not owed from a healthy, marker-less target.
				if rec.committed_target && !rec.removed_target {
					entry.target_committed = true
					entry.target_retained = false
				}
				// History-only retention, as in consume:
				// recovery is complete, so the retained
				// payload must not carry mutation/removal
				// flags that block a later uninstall.
				entry.attempt_mutated = false
				entry.removal_in_progress = false
				entry.has_recovery = true
				entry.recovery_persisted = persist_deferred_entry_recovery(entry)
				fmt.eprintf("Warning: could not persist pending history for %s; retaining recovery for retry\n", entry.name)
				posix.close(lock_fd)
				destroy_retained_report(&report)
				if !entry.recovery_persisted && entry.attempts < 32 {
					entry.attempts += 1
					entry.child_reaped = true
					sync.mutex_lock(&deferred_install_reap_mu)
					append_deferred_install_reap(entry)
					sync.mutex_unlock(&deferred_install_reap_mu)
				} else {
					destroy_deferred_entry(&entry)
				}
				continue
			}
			if entry.has_recovery {
				// Recovery applied: the persisted payload for this
				// attempt must not be replayed by a later install.
				remove_deferred_recovery_file_if_owned(installer.UBREW_ROOT, entry)
			}
			if len(entry.result_file) > 0 {
				_ = os.remove(entry.result_file)
			}
			posix.close(lock_fd)
			destroy_retained_report(&report)
		}
		if stage_lock_acquired && !needs_recovery {
			posix.close(stage_lock_fd)
		}
		destroy_deferred_entry(&entry)
	}
}

// ── Pure helpers (unit-tested) ───────────────────────────────────────────

install_child_argv :: proc(
	exe: string,
	job: ^Install_Job,
	build_from_source: bool,
	allocator := context.allocator,
) -> []string {
	capacity := 8
	if job.dependencies_pinned {
		capacity += (len(job.dependencies) + len(job.macos_dependencies)) * 2
	}
	argv := make([dynamic]string, 0, capacity, allocator)
	append(&argv, exe)
	append(&argv, "__install-one")
	if job.force do append(&argv, "--force")
	if build_from_source do append(&argv, "--build-from-source")
	append(&argv, "--no-history")
	if !job.on_request do append(&argv, "--as-dependency")
	if len(job.version_file) > 0 {
		append(&argv, "--version-file")
		append(&argv, job.version_file)
	}
	if len(job.version) > 0 {
		append(&argv, "--expected-version")
		append(&argv, job.version)
	}
	// Pin the canonical name the parent snapshotted; the lookup token may be
	// a tap-qualified alias that resolves to a different f.name in the child.
	append(&argv, "--expected-name")
	append(&argv, job.name)
	if len(job.result_file) > 0 {
		append(&argv, "--result-file")
		append(&argv, job.result_file)
	}
	if job.dependencies_pinned {
		if len(job.dependencies) == 0 {
			append(&argv, "--expected-no-dependencies")
		} else {
			for dep in job.dependencies {
				append(&argv, "--expected-dependency")
				append(&argv, dep)
			}
		}
		if len(job.macos_dependencies) == 0 {
			append(&argv, "--expected-no-macos-dependencies")
		} else {
			for dep in job.macos_dependencies {
				append(&argv, "--expected-macos-dependency")
				append(&argv, dep)
			}
		}
	}
	if len(job.lookup_token) > 0 {
		append(&argv, job.lookup_token)
	} else {
		append(&argv, job.name)
	}
	return argv[:]
}

Install_History_Ops :: struct {
	uninstall: bool, // record Uninstall (forced removal completed)
	record:    bool, // record Install/Upgrade below
	upgrade:   bool, // record Upgrade (else Install)
}

// successful_report_history_deferred reports whether a successful
// child's unreadable report must be retained with pending-history
// recovery instead of recording history at batch end. A clean exit
// does not make an inconclusive report read conclusive: the report
// hides whether a prior keg was removed (Uninstall + Install) or
// retained (Upgrade), and batch-end cleanup would delete it.
@(private)
successful_report_history_deferred :: proc(outcome: Install_Outcome, report_read_failed: bool, child_pid: posix.pid_t, name: string) -> bool {
	return outcome == .Installed && report_read_failed && child_pid > 0
}

// installed_unknown_removal_history_deferred reports whether an
// installed child's report-write failure (exit 9) proved a
// removal the parent cannot name: the exit status carries
// removal/ownership but not the removed version, and no
// corroborated early report supplies it (queue_removed_version
// empty). The child's durable payload retains the exact removal
// facts, so both history events defer to the deferred pass —
// recording at batch end would settle the pair and the
// acknowledgement would delete the payload that could recover
// the missing facts. A foreign removal owes no Uninstall, but
// it still decides Install vs Upgrade (a removed prior keg
// makes the replacement an Install), so ownership does not
// gate deferral; the Uninstall submission itself stays
// ownership-gated in submit_pending_deferred_history. A known
// removed version records at batch end as before; a failed
// child takes the recovery path, which queues its own pending
// Uninstall.
@(private)
installed_unknown_removal_history_deferred :: proc(outcome: Install_Outcome, protocol_failed, removed_completed, removed_owned: bool, queue_removed_version: string, child_pid: posix.pid_t, name: string) -> bool {
	_ = removed_owned // ownership gates Uninstall, not deferral (see above)
	return outcome == .Installed && protocol_failed && removed_completed &&
		len(queue_removed_version) == 0 && child_pid > 0
}

// deferred_history_pending classifies history the parent cannot
// record at batch end. An unreadable report defers BOTH decisions,
// even when commitment is already proven (version file + keg +
// receipt): the report hides whether the prior keg was removed
// (Uninstall + Install) or retained (Upgrade), so recording Upgrade
// from the parent's prior version now would be a guess the deferred
// Uninstall cannot later correct. A readable commit report whose
// keg could not yet be validated defers only Install/Upgrade.
//
// payload_uninspected is the lock-blocked case: the parent could
// not take the formula lock, so it never read the child's own
// payload. A child can persist target_committed=true there and die
// before writing its committed report or version file; with a
// readable report showing no committed_version, nothing above
// defers the Install, and consumption would keep the committed keg
// with no Install ever recorded. Mark Install pending and retain
// the readable report: submit_pending_deferred_history remains the
// gate — it records only when the merged payload proves
// target_committed (or the report proves committed_version) and
// recovery did not remove the target, and settles as not owed
// otherwise, so no uncommitted installation is recorded.
@(private)
deferred_history_pending :: proc(committed_replacement, report_read_failed, commit_reported: bool, payload_uninspected := false) -> (install_pending, uninstall_pending: bool) {
	install_pending = report_read_failed || (!committed_replacement && (commit_reported || payload_uninspected))
	uninstall_pending = report_read_failed
	return install_pending, uninstall_pending
}

// payload_history_deferred reports whether the child's durable
// payload, not the batch, must settle this attempt's history:
// the payload carries pending Install/Uninstall flags but the
// result report is absent or empty (parse_install_result_file
// classifies a zero-length report as absent, not read-failed —
// e.g. report/version writes failed and the child was then
// SIGKILLed, leaving only the payload's removal/commitment
// facts). Recording at batch end would guess Upgrade from the
// parent's prior version, and the acknowledgement could then
// retire the payload holding the proven Uninstall + Install.
// A readable report keeps the batch-end path.
@(private)
payload_history_deferred :: proc(report_present, payload_install_pending, payload_uninstall_pending: bool) -> bool {
	return !report_present && (payload_install_pending || payload_uninstall_pending)
}

// queue_history_install_pending reports whether a pending
// Install/Upgrade must ride with queued recovery: not when recovery
// removed the target (no Install is owed), and not when the batch
// itself records it (commitment validated with a readable report).
// With an unreadable report the batch records nothing, so the
// pending flag carries even for a proven-committed target.
@(private)
queue_history_install_pending :: proc(install_pending, report_read_failed, committed_replacement, removed_target: bool) -> bool {
	return install_pending && !removed_target && (report_read_failed || !committed_replacement)
}

// prior_known is false when the child's report is absent after a protocol
// failure: the exit status carries removal/ownership but not the removed
// version, and the parent's batch-start snapshot may name a version a
// competitor replaced before the child took the lock. Version-dependent
// records (Uninstall, Upgrade) are then skipped rather than naming a
// version that was not removed; a plain Install record still stands.
// removed_prior is the version-specific evidence that the prior
// version itself was removed: only then is the replacement an Install
// rather than an Upgrade. A removal of some other old keg (prior
// retained) still records its Uninstall, and the Upgrade stands.
install_history_ops :: proc(outcome: Install_Outcome, removed_completed: bool, is_upgrade: bool, prior_known: bool = true, removed_prior: bool = false) -> Install_History_Ops {
	ops: Install_History_Ops
	switch outcome {
	case .Installed:
		ops.uninstall = removed_completed
		ops.record = true
		ops.upgrade = is_upgrade && !removed_prior
	case .Failed:
		ops.uninstall = removed_completed
	case .NoOp, .Skipped, .Pending, .Running:
	}
	if !prior_known {
		ops.uninstall = false
		ops.upgrade = false
	}
	return ops
}

// install_outcome_failed folds one job into the batch result. Only a clean
// Installed/NoOp counts as success: Skipped (dependency failed or cycle)
// means the formula never ran, so a pure cycle must fail the batch even
// though no individual job Failed. A protocol failure fails regardless.
install_outcome_failed :: proc(outcome: Install_Outcome, protocol_failed: bool) -> bool {
	if protocol_failed do return true
	return outcome != .Installed && outcome != .NoOp
}

// unknown_version_history_failed reports whether a successful
// child's Install/Upgrade history record was skipped because
// neither its version report nor the validated target keg yielded
// a version. The record stays unacknowledged (the child's durable
// payload and the retained report carry the obligation for the
// deferred consumer), but the batch must not report success for a
// history event it could not record.
@(private)
unknown_version_history_failed :: proc(record_owed, have_version: bool) -> bool {
	return record_owed && !have_version
}

// install_parent_recovery_needed reports whether the batch parent
// must run (or queue) marker-owned recovery for a finished child.
// Every Failed child qualifies, including report-write failures
// (exit 3/4/8): a failed result report does not establish that
// kernel cleanup completed, and skipping recovery let the
// batch-end history acknowledgement delete the durable payload
// of an incomplete cleanup, after which a later install accepted
// the retained target as installed. The outcome alone separates
// those from committed/no-op report failures (exit 5/6/9 decode
// Installed, 7 decodes NoOp), so a completed replacement is
// never rolled back here; recovery additionally preserves any
// target with validated committed evidence.
@(private)
install_parent_recovery_needed :: proc(outcome: Install_Outcome, child_pid: posix.pid_t, name: string) -> bool {
	return outcome == .Failed && child_pid > 0
}

// exempt_retained_result_file removes result_files[i] from the
// batch-end temp-file cleanup (the queued recovery owns the
// retained report file now) without freeing the path allocation:
// jobs[i].result_file aliases the same allocation, and history
// processing still reads it (deferred event ID, ack identity)
// after the exemption. Ownership moves to retained, whose
// allocations the caller frees once the batch loop is done.
@(private)
exempt_retained_result_file :: proc(result_files: []string, i: int, retained: ^[dynamic]string) {
	if len(result_files[i]) > 0 {
		append(retained, result_files[i])
		result_files[i] = ""
	}
}

install_outcome_of_status :: proc(status: c.int) -> Install_Outcome {
	if posix.WIFEXITED(status) {
		switch posix.WEXITSTATUS(status) {
		case INSTALL_ONE_OK, INSTALL_ONE_REPORT_FAILED_INSTALLED, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED:
			return .Installed
		case INSTALL_ONE_NOOP, INSTALL_ONE_REPORT_FAILED_NOOP:
			return .NoOp
		}
	}
	return .Failed
}

// A protocol failure makes uncorroborated report bytes untrustworthy
// for the removal fact itself: the exit status carries the kernel
// removal fact and whether the removed keg was ubrew-owned, so
// Uninstall history survives a report write failure without claiming
// foreign removals. The one exception is the validated early-report
// pair below, which the status corroborates exactly.
install_result_removal :: proc(status: c.int, report: Install_Kernel_Report, present: bool) -> (removed, removed_owned, protocol_failed: bool) {
	if posix.WIFEXITED(status) {
		switch posix.WEXITSTATUS(status) {
		case INSTALL_ONE_REPORT_FAILED_REMOVED_OWNED, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED_OWNED:
			return true, true, true
		case INSTALL_ONE_REPORT_FAILED_REMOVED, INSTALL_ONE_REPORT_FAILED_INSTALLED_REMOVED:
			return true, false, true
		case INSTALL_ONE_REPORT_FAILED, INSTALL_ONE_REPORT_FAILED_INSTALLED, INSTALL_ONE_REPORT_FAILED_NOOP:
			return false, false, true
		}
	}
	return present && report.removed_existing, present && report.removed_ubrew_owned, false
}

// validated_early_removed_version returns the removed version named
// by a report that survived a final report-write failure, or "".
// The report file is replaced atomically, so a failed final write
// leaves the early report (persisted the moment the removal
// completed) intact rather than torn. That early pair is retained
// only when the exit status corroborates it exactly: removal
// completed, ownership matches the status encoding, and the removed
// version is the prior version — a non-prior removal could have
// been superseded by a later prior removal the failed final write
// never recorded, so naming it would misrecord history. Anything
// else keeps the protocol-failure rule: report bytes name nothing.
@(private)
validated_early_removed_version :: proc(report: Install_Kernel_Report, present, removed, removed_owned: bool) -> string {
	if !present || !removed || !report.removed_existing {
		return ""
	}
	if report.removed_ubrew_owned != removed_owned {
		return ""
	}
	if len(report.removed_version) == 0 || report.removed_version != report.prior_version {
		return ""
	}
	return report.removed_version
}

// preservation_suppresses_uninstall reports whether restored/preserved
// evidence covers the removed version, so its Uninstall record must
// be suppressed (the keg is back, or never left). The evidence names
// preserved_version — the version recovery was asked about, from the
// parent's snapshot — not the child's reported prior version: when a
// competitor installed a newer keg between snapshot and lock, the
// child removes that newer prior while recovery restores the older
// snapshot version, and restoring the old keg must not suppress the
// confirmed removal of the newer one.
@(private)
preservation_suppresses_uninstall :: proc(restored, preserved: bool, preserved_version, removed_version: string) -> bool {
	return (restored || preserved) &&
		len(removed_version) > 0 &&
		removed_version == preserved_version
}

install_note_completion :: proc(
	batch: ^Install_Batch,
	job_idx: int,
	outcome: Install_Outcome,
	parent_failed: bool,
) {
	batch.outcomes[job_idx] = outcome
	node := &batch.nodes[job_idx]
	for i in 0 ..< node.dependents_count {
		dep_idx := batch.dependents[node.dependents_start + i]
		_ = dag_dep_completed(batch.nodes, dep_idx, parent_failed)
	}
}

// ── core:nbio supervision loop ───────────────────────────────────────────

@(private)
install_schedule_tick :: proc(self: ^InstallSupervisor) {
	op := nbio.timeout(INSTALL_TICK_DURATION, install_nbio_tick_cb)
	if op != nil {
		op.user_data[0] = self
	}
}

@(private)
install_nbio_tick_cb :: proc(op: ^nbio.Operation) {
	self := (^InstallSupervisor)(op.user_data[0])
	if self == nil do return

	install_reap_ready(self)
	install_mark_skipped(self)

	if self.done_count >= len(self.batch.jobs) {
		self.done = true
		return
	}
	// Cancellation before spawning, same reasoning as the deadline
	// below: children run in their own process groups, so the
	// terminal's Ctrl-C reached only this parent. Forward the captured
	// signal to the child groups and stop scheduling; the post-loop
	// cleanup reaps within a bounded grace (then SIGKILLs stragglers)
	// and the normal recovery/history processing still runs before
	// the signal is re-raised.
	if sig, cancelled := platform.cancellation_requested(); cancelled {
		platform.forward_cancellation_to_children(sig)
		self.done = true
		return
	}
	// Deadline before spawning: a dependent freed by this tick's reap must
	// not start (and begin forced removal) only to be killed by post-loop
	// cleanup. Reap outcomes above are already recorded.
	if !self.batch.build_from_source && time.tick_since(self.start_tick) >= INSTALL_DEADLINE {
		// Leave active slots intact so the post-loop cleanup block owns
		// SIGKILL + waitpid reaping for every deadline-killed child.
		self.done = true
		return
	}

	install_spawn_wave(self)

	if install_stuck(self) {
		install_mark_stuck(self)
	}

	install_schedule_tick(self)
}

@(private)
install_active_count :: proc(self: ^InstallSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if slot.active do count += 1
	}
	return count
}

@(private)
install_stuck :: proc(self: ^InstallSupervisor) -> bool {
	return install_active_count(self) == 0 && self.done_count < len(self.batch.jobs)
}

@(private)
install_mark_stuck :: proc(self: ^InstallSupervisor) {
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] == .Pending {
			install_note_completion(self.batch, i, .Skipped, true)
			self.done_count += 1
		}
	}
}

// install_note_reaped records a reaped child's decoded outcome. Shared by
// the supervision loop and deadline cleanup: a child that exited 0 after
// the last poll is a zombie whose status SIGKILL cannot change, so cleanup
// must decode it exactly like a normal reap instead of forcing .Failed
// (which would record Uninstall but omit the completed Install).
@(private)
install_note_reaped :: proc(batch: ^Install_Batch, job_idx: int, pid: posix.pid_t, status: c.int) {
	batch.jobs[job_idx].child_status = status
	outcome := install_outcome_of_status(status)
	// No group signal here: the leader is already reaped, so its
	// group ID may have been reused. install_reap_child signals
	// the group before reaping.
	install_note_completion(batch, job_idx, outcome, outcome == .Failed)
}

// install_reap_child reaps pid if it has exited, signalling its
// process group first when the exit was a failure: the unreaped
// zombie leader keeps the group ID reserved, so the signal cannot
// reach an unrelated group that reused the ID after the reap.
// Descendants of a failed leader must not keep mutating the rack
// unsupervised. A .Lost child (ECHILD: auto-reaped elsewhere, e.g.
// an inherited SIGCHLD=SIG_IGN) is never signalled: ownership of
// the PID is gone, so its numeric group ID may already belong to
// an unrelated process (see peek_child_exit's contract, and
// tap_pull's identical rule). Group existence alone cannot prove
// the members are ours — a reused ID also has members — so
// descendant cleanup is limited to the confirmed-exit path above,
// where the zombie leader still reserves the ID. reaped=false
// means still running (or the peek/reap was interrupted); poll
// again.
@(private)
install_reap_child :: proc(pid: posix.pid_t) -> (reaped: bool, status: c.int) {
	switch platform.peek_child_exit(pid) {
	case .Running:
		return false, 0
	case .Exited_Failed:
		platform.kill_live_process_group(pid, .SIGKILL)
	case .Lost, .Exited_Ok:
	}
	return platform.try_reap_pid_status(pid)
}

@(private)
install_reap_ready :: proc(self: ^InstallSupervisor) {
	for &slot in self.slots {
		if !slot.active do continue
		reaped, status := install_reap_child(slot.pid)
		if !reaped do continue
		install_note_reaped(self.batch, slot.job, slot.pid, status)
		self.done_count += 1
		slot.active = false
		slot.job = -1
	}
}

@(private)
install_mark_skipped :: proc(self: ^InstallSupervisor) {
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] != .Pending do continue
		if self.batch.nodes[i].skipped == 0 do continue
		install_note_completion(self.batch, i, .Skipped, true)
		self.done_count += 1
	}
}

@(private)
install_free_slot :: proc(self: ^InstallSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if count >= self.batch.max_concurrency do return -1
		if !slot.active do return count
		count += 1
	}
	return -1
}

@(private)
install_spawn_wave :: proc(self: ^InstallSupervisor) {
	// Never start a job after cancellation: the initial wave runs
	// before the first tick, so the tick's check alone would let a
	// Ctrl-C during spawning launch the whole wave.
	if _, cancelled := platform.cancellation_requested(); cancelled {
		return
	}
	for i in 0 ..< len(self.batch.jobs) {
		if self.batch.outcomes[i] != .Pending do continue
		if self.batch.nodes[i].skipped != 0 do continue
		if self.batch.nodes[i].dep_remaining != 0 do continue
		slot_idx := install_free_slot(self)
		if slot_idx < 0 do return
		if _, cancelled := platform.cancellation_requested(); cancelled {
			return
		}
		job := &self.batch.jobs[i]
		argv := install_child_argv(self.batch.exe, job, self.batch.build_from_source, context.temp_allocator)
		pid, fork_ok := platform.exec_cmd_async_env(self.batch.exe, argv, nil, detach_from_terminal = true)
		if !fork_ok {
			install_note_completion(self.batch, i, .Failed, true)
			self.done_count += 1
		} else {
			job.child_pid = pid
			self.slots[slot_idx] = Install_Slot{pid = pid, job = i, active = true}
			self.batch.outcomes[i] = .Running
		}
	}
}

// install_reap_grace reaps active slots for up to grace, decoding each
// child's real status. Slots still active on return are the caller's to
// SIGKILL/defer. A child stuck in uninterruptible I/O cannot hang it.
@(private)
install_reap_grace :: proc(self: ^InstallSupervisor, batch: ^Install_Batch, grace: time.Duration) {
	reap_start := time.tick_now()
	for {
		remaining := false
		for &slot in self.slots {
			if !slot.active do continue
			reaped, status := install_reap_child(slot.pid)
			if reaped {
				// Decode, don't force .Failed: the child may have
				// exited successfully after the last poll (zombie
				// status is unaffected by any signal sent above).
				install_note_reaped(batch, slot.job, slot.pid, status)
				self.done_count += 1
				slot.active = false
				slot.job = -1
			} else {
				remaining = true
			}
		}
		if !remaining || time.tick_since(reap_start) >= grace {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
}

// install_cleanup_kill_active SIGKILLs every active slot's process
// group for deadline/cancellation/early-loop cleanup, returning
// whether any slot still needs the reap grace. A .Lost slot
// (ECHILD: auto-reaped under an inherited SIGCHLD=SIG_IGN after
// the last polling pass) is retired without signalling: ownership
// of its numeric PID/group ID is gone and the ID may already
// belong to an unrelated process — the same rule install_reap_child
// and tap_pull's cleanup apply. Confirmed exits keep the group
// cleanup (the zombie leader still reserves the ID) and running
// leaders are killed as before.
@(private)
install_cleanup_kill_active :: proc(self: ^InstallSupervisor) -> bool {
	any_active := false
	for &slot in self.slots {
		if !slot.active do continue
		if platform.peek_child_exit(slot.pid) == .Lost {
			reaped, status := install_reap_child(slot.pid)
			if reaped {
				install_note_reaped(self.batch, slot.job, slot.pid, status)
				self.done_count += 1
				slot.active = false
				slot.job = -1
				continue
			}
		}
		platform.kill_live_process_group(slot.pid, .SIGKILL)
		any_active = true
	}
	return any_active
}

// ── Entry point ──────────────────────────────────────────────────────────

// tina_backend_available reports whether core:nbio's event loop (io_uring on
// Linux) can be acquired on this host.
tina_backend_available :: proc() -> bool {
	return tina_backend_platform_probe()
}

// tina_installs_enabled reports whether the core:nbio-supervised child-process
// batch path is active. UBREW_TINA_INSTALLS=0/false/no selects the legacy
// in-process thread pool in run_parallel_formula_install. Defaults on.
tina_installs_enabled :: proc() -> bool {
	v := os.get_env("UBREW_TINA_INSTALLS", context.temp_allocator)
	if v != "" {
		lower := strings.to_lower(v, context.temp_allocator)
		if v == "0" || lower == "false" || lower == "no" || lower == "off" {
			return false
		}
	}
	return tina_backend_available()
}

snapshot_old_version :: proc(name: string, allocator := context.allocator) -> string {
	if os.is_dir(fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)) {
		if keg_path, ok := exec_formula_latest_keg(name); ok {
			if idx := strings.last_index(keg_path, "/"); idx >= 0 {
				return strings.clone(keg_path[idx+1:], allocator)
			}
		}
	}
	return ""
}

// batch_preceding_uninstall_settled reports whether the
// Uninstall obligation preceding this attempt's own removal
// (a superseded owned removal) still blocks submission: only
// an owed preceding obligation does. The current removal's
// own Uninstall is submitted after it and gates the Install
// on its settlement; it is never itself the blocker.
@(private)
batch_preceding_uninstall_settled :: proc(ops_uninstall, preceding_obligation_owed: bool) -> bool {
	return !ops_uninstall || !preceding_obligation_owed
}

// run_parallel_install_tina installs a batch (n >= 2; singles stay in-process
// via the fast path) as supervised __install-one children driven by core:nbio,
// then applies history in index order through a local History_Writer.
//
// Returns (batch succeeded, backend available). When nothing has been
// attempted yet (event loop cannot be acquired, or per-job prep fails before
// any child spawns) the second result is false, so the caller can run the
// batch on the legacy thread pool instead.
run_parallel_install_tina :: proc(
	formulas: []formula.Formula,
	force_flags: []bool,
	on_request_flags: []bool,
	dep_indices: [][]int,
	build_from_source: bool,
) -> (bool, bool) {
	n := len(formulas)
	drain_deferred_install_reaps()
	if n == 0 do return true, true

	if nbio.acquire_thread_event_loop() != nil {
		return false, false
	}
	defer nbio.release_thread_event_loop()

	graph := dag_graph_build(dep_indices, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)

	jobs := make([]Install_Job, n, context.allocator)
	defer delete(jobs)
	outcomes := make([]Install_Outcome, n, context.allocator)
	defer delete(outcomes)
	old_versions := make([]string, n, context.allocator)
	defer delete(old_versions)
	defer {
		for v in old_versions do delete(v, context.allocator)
	}
	repair_snapshots := make([]Keg_Repair_Snapshots, n, context.allocator)
	defer {
		for i in 0 ..< n {
			destroy_keg_repair_snapshots(&repair_snapshots[i], context.allocator)
		}
		delete(repair_snapshots, context.allocator)
	}
	lookup_tokens := make([]string, n, context.allocator)
	defer delete(lookup_tokens)
	defer {
		for tok in lookup_tokens {
			if len(tok) > 0 do delete(tok, context.allocator)
		}
	}
	version_files := make([]string, n, context.allocator)
	defer delete(version_files)
	defer {
		for vf in version_files {
			if len(vf) > 0 {
				_ = os.remove(vf)
				_ = os.remove(fmt.tprintf("%s.tmp", vf))
				delete(vf, context.allocator)
			}
		}
	}
	result_files := make([]string, n, context.allocator)
	defer delete(result_files)
	defer {
		for rf in result_files {
			if len(rf) > 0 {
				_ = os.remove(rf)
				_ = os.remove(fmt.tprintf("%s.tmp", rf))
				delete(rf, context.allocator)
			}
		}
	}
	// Path allocations of reports retained by queued recovery:
	// exempt from the temp-file cleanup above (the file must
	// survive), but the allocation must stay alive while
	// jobs[i].result_file aliases it through history processing
	// (see exempt_retained_result_file). Freed here, after the
	// batch loop, without removing the retained files.
	retained_result_allocations := make([dynamic]string, context.allocator)
	defer {
		for rf in retained_result_allocations {
			delete(rf, context.allocator)
		}
		delete(retained_result_allocations)
	}
	for i in 0 ..< n {
		old_versions[i] = snapshot_old_version(formulas[i].name, context.allocator)
		// The parent snapshot only feeds parent-side repair; the
		// child kernel re-snapshots under the formula lock and stops
		// before mutating when its inspection fails. Capture it
		// under the same lock (non-blocking): an unlocked capture
		// could pair pre-unlink links with the post-unlink
		// generation and slip past repair's generation guard.
		// When the lock is held, the snapshot is inspection_failed
		// and never replayed (see parent recovery below).
		repair_snapshots[i] = snapshot_keg_repair_parent(formulas[i].name, formulas[i].version, old_versions[i], context.allocator)
		if len(formulas[i].tap) > 0 && !strings.has_prefix(formulas[i].tap, "homebrew/") && !strings.contains(formulas[i].name, "/") {
			lookup_tokens[i] = fmt.aprintf("%s/%s", formulas[i].tap, formulas[i].name, allocator = context.allocator)
		}
		if vf, vferr := os.create_temp_file("", "ubrew_inst_ver_*"); vferr == nil {
			version_files[i] = strings.clone(os.name(vf), context.allocator)
			_ = os.close(vf)
		}
		if rf, rferr := os.create_temp_file("", "ubrew_inst_result_*"); rferr == nil {
			result_files[i] = strings.clone(os.name(rf), context.allocator)
			_ = os.close(rf)
		} else {
			// No child has spawned yet, so the legacy pool (which needs no
			// result files) can still run the whole batch.
			fmt.eprintf("Warning: failed to prepare install result report for %s: %v; falling back to legacy pool\n", formulas[i].name, rferr)
			return false, false
		}
		jobs[i] = Install_Job{
			name                = formulas[i].name,
			lookup_token        = lookup_tokens[i],
			version             = formulas[i].version,
			version_file        = version_files[i],
			result_file         = result_files[i],
			dependencies        = formulas[i].dependencies,
			macos_dependencies  = formulas[i].uses_from_macos,
			dependencies_pinned = true,
			force               = force_flags[i],
			on_request          = on_request_flags[i],
			old_version         = old_versions[i],
		}
	}

	exe_path := os.args[0]
	exe_owned := false
	if resolved, err := os.get_executable_path(context.allocator); err == nil && len(resolved) > 0 {
		exe_path = resolved
		exe_owned = true
	}
	defer if exe_owned do delete(exe_path, context.allocator)

	batch := Install_Batch{
		jobs              = jobs,
		outcomes          = outcomes,
		nodes             = graph.nodes,
		dependents        = graph.dependents_flat,
		exe               = exe_path,
		build_from_source = build_from_source,
		max_concurrency   = INSTALL_MAX_CONCURRENCY,
	}

	sup := InstallSupervisor{
		batch      = &batch,
		start_tick = time.tick_now(),
	}
	for &slot in sup.slots {
		slot.job = -1
	}

	// Capture SIGINT/SIGTERM for the whole supervised section: children
	// run in their own process groups, so without this a Ctrl-C kills
	// only the parent and the children keep mutating unsupervised. The
	// guard is restored (and any captured signal re-raised) after the
	// recovery/history processing below.
	cancel_guard := platform.install_cancellation_handler()
	install_spawn_wave(&sup)
	if install_stuck(&sup) {
		install_mark_stuck(&sup)
	}
	if sup.done_count < len(batch.jobs) {
		install_schedule_tick(&sup)
		_ = nbio.run_until(&sup.done)
	}
	// Shared cleanup for cancellation, deadline expiry and early backend
	// tick error. On cancellation the signal was already forwarded by
	// the tick; forward again here to cover paths where no tick ran
	// (cancelled during the initial spawn wave), then give children a
	// bounded grace to exit on it before SIGKILLing stragglers. Reaping
	// is bounded either way so a child stuck in uninterruptible I/O
	// cannot hang return. Normally completed batches have zero active
	// slots, so this is a no-op.
	if sig, cancelled := platform.cancellation_requested(); cancelled {
		platform.forward_cancellation_to_children(sig)
		if install_active_count(&sup) > 0 {
			install_reap_grace(&sup, &batch, 2 * time.Second)
		}
	}
	any_active := install_cleanup_kill_active(&sup)
	if any_active {
		install_reap_grace(&sup, &batch, 2 * time.Second)
		for &slot in sup.slots {
			if !slot.active do continue
			defer_install_reap_pid(slot.pid, batch.jobs[slot.job].name, batch.jobs[slot.job].version, batch.jobs[slot.job].result_file)
			install_note_completion(&batch, slot.job, .Failed, true)
			sup.done_count += 1
			slot.active = false
			slot.job = -1
		}
	}
	for outcome, i in batch.outcomes {
		if outcome == .Pending {
			install_note_completion(&batch, i, .Skipped, true)
			sup.done_count += 1
		}
	}

	writer: History_Writer
	cancel_deadline: History_Cancel_Deadline
	failed := false
	for i in 0 ..< n {
		// If a forced child was killed while its older keg was parked as
		// .ubrew_bak_<v>, restore the intact backup back to <v> unless that
		// path was recreated meanwhile (then both kegs are kept).
		restored_backup := false
		restored_old_version := false
		old_keg_preserved := false
		preserved_version := ""
		old_keg_corrupted := false
		committed_replacement := false
		child_report, report_present, report_read_failed := parse_install_result_file(jobs[i].result_file)
		removed_completed, removed_owned, protocol_failed := install_result_removal(jobs[i].child_status, child_report, report_present)
		// Attempt-owned commit reports: a matching version report
		// (written only after kernel success) or the committed
		// version the kernel persisted before its target marker was
		// removed (covers a kill after marker removal but before
		// the version report). Both files are unique to this job,
		// so only this attempt's evidence counts; the linked-record
		// fallback is not used here, as it can match a keg this
		// child did not commit.
		//
		// The report fact is kept separate from history validation:
		// committed_replacement (history) additionally requires the
		// target keg and receipt present right now, but
		// commit_reported is passed into recovery (and persisted
		// with any queued payload) as target_committed even when
		// that inspection fails. os.is_dir/os.is_file fold a
		// transient stat failure into "absent", and discarding the
		// report on that basis would let recovery — whose own
		// error-bearing inspections may then succeed — remove the
		// completed keg as incomplete, the fresh-install case
		// where no old_version lets the signal-based committed
		// branch fire. Recovery rechecks keg and receipt with
		// error-bearing inspections and decides preserve vs retain
		// vs confirmed-absence removal.
		commit_reported := false
		if outcomes[i] == .Failed && len(jobs[i].version) > 0 &&
		   (version_report_matches(jobs[i].version_file, jobs[i].version) ||
		    child_report.committed_version == jobs[i].version) {
			commit_reported = true
			target_keg := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, jobs[i].name, jobs[i].version)
			if os.is_dir(target_keg) &&
			   os.is_file(fmt.tprintf("%s/INSTALL_RECEIPT.json", target_keg)) {
				committed_replacement = true
			}
		}
		// An unreadable report with no version-file commit evidence
		// is inconclusive, not absent: it may carry the kernel's
		// committed_version for a completed fresh install (empty
		// old_version, so no signal-based branch can prove it).
		// Destructive recovery must not run on
		// target_committed=false; retain the report with the queued
		// recovery so a later pass re-reads it first.
		retained_result_file := ""
		if report_read_failed || commit_reported {
			// Commit-reported too: the child's pre-mutation
			// payload references this report, and when the
			// parent cannot take the formula lock its
			// no-replace queue preserves that payload without
			// the parent's stronger committed evidence. The
			// report must survive batch-end temp cleanup so
			// the later consumer can re-read the committed
			// version from it instead of deleting the fresh
			// keg on target_committed=false.
			retained_result_file = jobs[i].result_file
		}
		// History this parent cannot record for a failed child
		// (see deferred_history_pending): an unreadable report
		// defers both decisions even when commitment is proven,
		// because the removal facts decide Install vs Upgrade.
		// The flags ride with any queued recovery so the deferred
		// pass that reads the report submits exactly the missing
		// event(s); the batch outcome stays Failed either way.
		history_install_pending, history_uninstall_pending := deferred_history_pending(
			committed_replacement, report_read_failed, commit_reported)
		// Removal facts a queued recovery may carry for this
		// attempt. A final report names them authoritatively; a
		// report-write failure leaves only the early report,
		// whose removal pair counts solely when the exit status
		// corroborates it exactly (validated_early_removed_version)
		// — an uncorroborated early version must not overwrite
		// the child payload's durable facts when queueing merges.
		queue_removed_version := child_report.removed_version if child_report.removed_existing else ""
		queue_removed_owned := child_report.removed_ubrew_owned
		// The prior-removal fact rides with the pair: a forced
		// replacement can remove owned foo/1 and foreign prior
		// foo/2, and dropping removed_prior turned the deferred
		// Install into an Upgrade from the deleted prior. An
		// early report's flag is uncorroborated, like its pair.
		queue_removed_prior := !protocol_failed && child_report.removed_existing && child_report.removed_prior
		// The child payload's durable removal pair, filled in
		// when the payload is inspected under the lock below:
		// it can name a newer removal than the early report
		// (see merge_removed_facts), and both the queued
		// evidence and batch-end history must use the merged
		// pair, never the stale early one alone.
		payload_removed_version := ""
		payload_removed_owned := false
		payload_removed_prior := false
		payload_prior_version := ""
		if protocol_failed {
			queue_removed_version = validated_early_removed_version(
				child_report, report_present, removed_completed, removed_owned)
			queue_removed_owned = removed_owned && len(queue_removed_version) > 0
			if (outcomes[i] == .Failed || outcomes[i] == .Installed) && removed_completed && removed_owned &&
			   len(queue_removed_version) == 0 {
				// The exit status proves an owned removal the
				// parent cannot name: the Uninstall is owed but
				// unrecordable here. Carry it as pending with
				// the retained report so the deferred consumer
				// settles it from the payload/report facts
				// instead of the acknowledgement retiring the
				// only evidence. (The history section below
				// likewise leaves it unsettled, so no ack runs.)
				// An installed replacement (exit 9) defers its
				// Install too: recording it at batch end ahead
				// of the unnamed Uninstall would settle the pair
				// in the wrong order and ack away the payload
				// carrying the removal facts (see
				// installed_unknown_removal_history_deferred).
				history_uninstall_pending = true
				if outcomes[i] == .Installed {
					history_install_pending = true
				}
				if len(retained_result_file) == 0 {
					retained_result_file = jobs[i].result_file
				}
			}
		}
		history_install_settled := false
		history_uninstall_settled := false
		report_retained := false
		history_deferred := false
		// payload_deferred_history: the validated child payload
		// carries pending history the absent/empty report cannot
		// settle (see payload_history_deferred).
		payload_deferred_history := false
		// recovery_queued: a queue_deferred_recovery below owns
		// this attempt's payload/entry, so the batch-end history
		// acknowledgement must not retire it.
		recovery_queued := false
		// Recovery runs for every failed child, report-write
		// failures (exit 3/4/8) included: the failed report does
		// not prove kernel cleanup completed, and the durable
		// payload is the only evidence an incomplete target must
		// be retried before a later install accepts it. Committed
		// report failures decode Installed/NoOp and never enter
		// here, and validated committed evidence is preserved by
		// the recovery pass itself, so no completed replacement
		// is rolled back. The early report a failed final write
		// leaves behind is stale (repair_complete in particular),
		// so the pass below keys cleanup completion off the
		// child's durable payload instead of the report bytes.
		if install_parent_recovery_needed(outcomes[i], jobs[i].child_pid, jobs[i].name) {
			expected_pid := fmt.tprintf("%d", jobs[i].child_pid)
			cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, jobs[i].name)
			// No stage cleanup before the lock: PID+version do
			// not bind a stage to this attempt (a new installer
			// reusing the child's PID may be extracting the
			// same version under the lock), so cleaning by
			// name here could delete its active stage. The
			// recovery pass below retries stage removal under
			// the lock (recover_marker_owned_kegs, keeping
			// recovery incomplete while it fails), or, when
			// the lock is busy, the queued deferred
			// recovery's consume does.

			// Recovery mutates the rack (target deletion, parked restore,
			// link repair), so it needs the same per-formula lock the
			// kernel holds: without it, a competitor that took the lock
			// after this child exited could have its in-progress keg
			// deleted here. Try-lock only: a still-alive deferred child
			// or competitor must not hang batch return.
			lock_fd, lock_acquired, _ := try_acquire_formula_lock(jobs[i].name)
			if !lock_acquired {
				// Retain recovery for the next batch's drain instead of
				// dropping it: the holder may be a competitor, and an
				// already-reaped child has no other retry path. The
				// child's payload was never inspected (no lock), so
				// it may carry target_committed=true from a child
				// that died before its committed report: defer the
				// Install decision and retain the report for the
				// consumer's settlement gate (see
				// deferred_history_pending).
				uninstall_pending_before := history_uninstall_pending
				history_install_pending, history_uninstall_pending = deferred_history_pending(
					committed_replacement, report_read_failed, commit_reported, payload_uninspected = true)
				// Preserve a pending Uninstall the classification
				// above does not model (owned removal proven by
				// exit status but unnamed after a report failure).
				history_uninstall_pending = history_uninstall_pending || uninstall_pending_before
				if history_install_pending && len(retained_result_file) == 0 {
					retained_result_file = jobs[i].result_file
				}
				// A report-write failure leaves cleanup completion
				// unproven (the early report's repair_complete is
				// stale), so queue mutation evidence conservatively
				// and let the consumer's payload merge and repair
				// guards sort out a clean rollback.
				queue_attempt_mutated := (child_report.removed_existing || child_report.rollback) && !child_report.repair_complete
				if protocol_failed {
					queue_attempt_mutated = true
				}
				queue_deferred_recovery(
					jobs[i].child_pid, jobs[i].name, jobs[i].version, jobs[i].old_version,
					jobs[i].force, queue_attempt_mutated,
					repair_snapshots[i],
					target_committed = commit_reported,
					result_file = retained_result_file,
					history_install_pending = history_install_pending,
					history_uninstall_pending = history_uninstall_pending,
					removed_version = queue_removed_version,
					removed_ubrew_owned = queue_removed_owned,
					removed_prior = queue_removed_prior,
					attempt_result_file = jobs[i].result_file,
				)
				recovery_queued = true
				report_retained = len(retained_result_file) > 0
				fmt.eprintf("Warning: deferring recovery for %s: its install lock is held; incomplete keg/backup left in %s for deferred recovery by a later install\n", jobs[i].name, cellar_dir)
			} else {

				// The child kernel may have persisted retained-
				// target evidence (and a complete snapshot) for
				// this attempt; honor it here too, or parent
				// recovery could accept the retained failed keg
				// as committed before queueing ever merges it.
				child_target_retained := false
				child_target_committed := commit_reported
				child_removal_in_progress := false
				effective_snapshot := repair_snapshots[i]
				// effective_snapshot may borrow existing's strings;
				// freed manually after repair/queue below.
				existing, existing_ok, existing_read_failed := load_deferred_recovery(
					deferred_recovery_path(installer.UBREW_ROOT, jobs[i].name, jobs[i].child_pid),
					jobs[i].name,
				)
				// A payload provably naming a different attempt's
				// report is a newer attempt's record under a
				// recycled PID (a competitor settled this
				// obligation, then published its own): its
				// evidence must not be merged, recovered, queued
				// over, or acknowledged by this parent. Marker
				// ownership is PID-scoped too, so recovery itself
				// is skipped, not just the merge.
				identity_mismatch := existing_ok &&
					deferred_attempt_identity_mismatch(existing, jobs[i].name, jobs[i].child_pid, jobs[i].result_file)
				if existing_ok && !identity_mismatch {
					payload_removed_version = strings.clone(existing.removed_version, context.temp_allocator)
					payload_removed_owned = existing.removed_ubrew_owned
					payload_removed_prior = existing.removed_prior
					payload_prior_version = strings.clone(existing.old_version, context.temp_allocator)
					queue_removed_version, queue_removed_owned, queue_removed_prior = merge_removed_facts(
						queue_removed_version, queue_removed_owned, queue_removed_prior,
						payload_removed_version, payload_removed_owned, payload_removed_prior,
						payload_prior_version if len(payload_prior_version) > 0 else jobs[i].old_version)
					child_target_retained = existing.target_retained
					child_removal_in_progress = existing.removal_in_progress
					child_target_committed = child_target_committed || existing.target_committed
					// Preserve any history settlement already
					// recorded on the existing payload: the
					// evidence payload below may overwrite it
					// before link removal, and resurrecting a
					// settled flag would resubmit its event.
					history_install_pending, history_install_settled = merge_history_flags(
						history_install_pending, history_install_settled,
						existing.history_install_pending, existing.history_install_settled)
					history_uninstall_pending, history_uninstall_settled = merge_history_flags(
						history_uninstall_pending, history_uninstall_settled,
						existing.history_uninstall_pending, existing.history_uninstall_settled)
					payload_deferred_history = payload_history_deferred(
						report_present,
						existing.history_install_pending && !existing.history_install_settled,
						existing.history_uninstall_pending && !existing.history_uninstall_settled)
					if len(retained_result_file) == 0 {
						retained_result_file = existing.result_file
					}
					if prefer_existing_snapshot(effective_snapshot.inspection_failed, effective_snapshot.selection_generation,
					   existing.snapshot_inspection_failed, existing.snapshot_selection_generation) {
						effective_snapshot = Keg_Repair_Snapshots{
							name = existing.snapshot_name,
							failed_version = existing.snapshot_failed_version,
							old_linked_version = existing.snapshot_old_linked_version,
							old_prefix_opt_target = existing.snapshot_old_prefix_opt,
							old_hb_opt_target = existing.snapshot_old_hb_opt,
							old_version = existing.snapshot_old_version,
							inspection_failed = existing.snapshot_inspection_failed,
							selection_generation = existing.snapshot_selection_generation,
						}
					}
				}
				// Cleanup completion for the repair gate below. A
				// final report's repair_complete is authoritative;
				// after a report-write failure the surviving early
				// report predates cleanup, so completion is proven
				// only by the child's durable payload having been
				// retired to a history-only obligation
				// (attempt_mutated=false, no retained target) —
				// the clean-rollback retire. Anything else (an
				// attempt_mutated payload, a retained target, or
				// no payload at all) leaves cleanup unproven and
				// recovery/repair must run.
				repair_complete := child_report.repair_complete
				if protocol_failed {
					repair_complete = existing_ok && !identity_mismatch &&
						!existing.attempt_mutated && !existing.target_retained &&
						!existing.removal_in_progress
				}
				rec: Marker_Recovery
				if identity_mismatch {
					fmt.eprintf("Warning: deferred recovery payload for %s belongs to a newer attempt; leaving it for its own consumer\n", jobs[i].name)
				} else if (existing_read_failed || report_read_failed) && !child_target_committed {
					// The payload may carry target_retained=true
					// (and the child's complete snapshot), but it
					// cannot be read right now. Running recovery
					// with child_target_retained=false could
					// accept the retained failed keg as committed
					// and drop its marker; guessing true could
					// delete a committed replacement whose
					// payload only persisted pre-mutation
					// evidence. Skip this pass instead: mark
					// recovery incomplete so it is queued below
					// (queue_deferred_recovery retains the
					// unreadable payload untouched) and a later
					// install consumes it under the lock. With
					// validated committed evidence recovery is
					// safe to run despite the unreadable payload:
					// the target is preserved regardless of any
					// retained-target evidence it may carry, and
					// link repair is suppressed for a committed
					// target, so the unknown snapshot is never
					// replayed.
					if report_read_failed {
						fmt.eprintf("Warning: install report for %s unreadable; retaining report and recovery for retry\n", jobs[i].name)
					} else {
						fmt.eprintf("Warning: deferred recovery payload for %s unreadable; retaining recovery for retry\n", jobs[i].name)
					}
					rec.incomplete = true
				} else {
					// The child's payload carries its lock-time
				// prior version; recovery's commitment check
				// keys the parked backup off it, so it must
				// not use the parent's pre-batch snapshot
				// (jobs[i].old_version, kept for batch history
				// identity below). A surviving child backup
				// still takes the rollback Present branch.
					child_old_version := jobs[i].old_version
					if existing_ok && !identity_mismatch {
						child_old_version = existing.old_version
					}
					// Removal facts for the evidence payload: the
					// corroborated queue facts, else the child
					// payload's durable copy — overwriting it with
					// empty facts would lose the pending Uninstall
					// naming when the report does not survive.
					evidence_removed_version := queue_removed_version
					evidence_removed_owned := queue_removed_owned
					evidence_removed_prior := queue_removed_prior
					if existing_ok && !identity_mismatch {
						evidence_removed_version, evidence_removed_owned, evidence_removed_prior = merge_removed_facts(
							evidence_removed_version, evidence_removed_owned, evidence_removed_prior,
							existing.removed_version, existing.removed_ubrew_owned, existing.removed_prior,
							existing.old_version if len(existing.old_version) > 0 else jobs[i].old_version)
					}
					evidence_attempt_mutated := (child_report.removed_existing || child_report.rollback) && !child_report.repair_complete
					if protocol_failed {
						// Early-report mutation facts are stale;
						// the durable payload carries the truth.
						evidence_attempt_mutated = existing_ok && !identity_mismatch && existing.attempt_mutated
					}
					// The evidence payload always names this
					// attempt's report, even when the report file
					// itself is not retained: the basename is the
					// attempt identity the batch-end ack verifies
					// under the lock, and an identity-less payload
					// could not be retired safely under PID reuse.
					// Identity-only references stay parent-pending
					// so a consumer never deletes the parent's
					// temp report; batch cleanup owns the file.
					evidence_result_file := retained_result_file
					evidence_report_parent_pending := false
					if len(evidence_result_file) == 0 {
						evidence_result_file = jobs[i].result_file
						evidence_report_parent_pending = len(evidence_result_file) > 0
					}
				// Same pre-link-removal evidence gate as
					// consume/drain: queueing below can fail to
					// persist, so retained evidence must be
					// durable before links are removed. The
					// child's own payload, when present, is the
					// already-durable state.
					evidence_payload := Deferred_Recovery_Payload{
						pid = i64(jobs[i].child_pid),
						name = jobs[i].name,
						version = jobs[i].version,
						old_version = child_old_version,
						force = jobs[i].force,
						attempt_mutated = evidence_attempt_mutated,
						snapshot_name = effective_snapshot.name,
						snapshot_failed_version = effective_snapshot.failed_version,
						snapshot_old_linked_version = effective_snapshot.old_linked_version,
						snapshot_old_prefix_opt = effective_snapshot.old_prefix_opt_target,
						snapshot_old_hb_opt = effective_snapshot.old_hb_opt_target,
						snapshot_old_version = effective_snapshot.old_version,
						target_retained = child_target_retained,
						target_committed = child_target_committed,
						removal_in_progress = child_removal_in_progress,
						snapshot_inspection_failed = effective_snapshot.inspection_failed,
						snapshot_selection_generation = effective_snapshot.selection_generation,
						result_file = evidence_result_file,
						report_parent_pending = evidence_report_parent_pending,
						history_install_pending = history_install_pending,
						history_uninstall_pending = history_uninstall_pending,
						history_install_settled = history_install_settled,
						history_uninstall_settled = history_uninstall_settled,
						removed_version = evidence_removed_version,
						removed_ubrew_owned = evidence_removed_owned,
						removed_prior = evidence_removed_prior,
						history_event_id = existing.history_event_id if existing_ok && !identity_mismatch else "",
					}
					rec = recover_marker_owned_kegs(
						jobs[i].name, jobs[i].version, child_old_version,
						expected_pid, child_target_retained,
						child_target_committed,
						&evidence_payload,
						existing_ok && existing.target_retained,
					)
				}
				committed_replacement = committed_replacement || rec.committed_target
				restored_backup = rec.restored_backup
				restored_old_version = rec.restored_old_version
				old_keg_preserved = rec.old_keg_preserved
				// rec.preserved_version may borrow the child
				// payload's old_version, freed below via
				// destroy_deferred_recovery_payload before
				// history processing compares it: clone into
				// iteration-lived storage.
				preserved_version = strings.clone(rec.preserved_version, context.temp_allocator)
				old_keg_corrupted = rec.old_keg_corrupted

				// Repair prefix links only with attempt-owned mutation
				// evidence: the parent snapshot predates the batch, so
				// replaying it for a child that
				// never mutated anything (fetch error, metadata drift)
				// could resurrect links or flip them back from a newer
				// external selection. Markers, removal/rollback report
				// facts, and recovery actions all prove this attempt
				// touched the rack.
				// Report mutation facts count only from a final
				// report: after a report-write failure the early
				// report predates cleanup, so the durable
				// payload's attempt_mutated stands in for it.
				attempt_mutated :=
					child_removal_in_progress ||
					rec.removed_target ||
					rec.restored_backup ||
					rec.target_marker_owned ||
					rec.parked_marker_owned ||
					(!protocol_failed && (child_report.removed_existing || child_report.rollback)) ||
					(protocol_failed && existing_ok && !identity_mismatch && existing.attempt_mutated)
				// Removal evidence alone does not prove the replacement
				// incomplete: a kill after kernel success must not let
				// repair delete the committed replacement's record.
				repair_pending := false
				// A child that reported a clean rollback already
				// repaired links from its lock-time snapshot;
				// replaying the parent's pre-batch snapshot here
				// could reverse a selection change (e.g. an
				// unlink) that landed before the child took the
				// lock. Parent repair remains for killed or
				// incomplete children, which never report it.
				if attempt_mutated && !repair_complete && !identity_mismatch && !rec.incomplete && !install_committed_unless_removal(jobs[i].name, jobs[i].version, jobs[i].version_file, rec, child_removal_in_progress) {
					if effective_snapshot.inspection_failed {
						// Never replay an incomplete snapshot: it
						// could discard the uninspected selection.
						// The child kernel gates mutation on its
						// own complete snapshot and repairs from
						// it, so parent replay is redundant when
						// the child returned; if it was killed,
						// warn rather than guess.
						fmt.eprintf("Warning: link repair snapshot for %s incomplete (inspection failed); skipping parent link repair\n", jobs[i].name)
					} else {
						repair_pending = !repair_prefix_links_after_failure(effective_snapshot)
					}
				}
				if !identity_mismatch && (rec.incomplete || repair_pending) {
					// Owned incomplete target not removable, or link/record
					// repair still pending: persist recovery so the next
					// install retries it under the lock before its
					// already-installed check. attempt_mutated stays true
					// so the retry still performs the pending repair after
					// this attempt's markers are gone.
					queue_deferred_recovery(
						jobs[i].child_pid, jobs[i].name, jobs[i].version, jobs[i].old_version,
						jobs[i].force, (attempt_mutated || repair_pending) && !repair_complete, effective_snapshot,
						rec.retained_target || child_target_retained, true,
						(child_target_committed || rec.committed_target) && !rec.removed_target,
						// Retain the report for pending Uninstall
						// facts even when the target was removed;
						// the deferred pass must not treat its
						// committed_version as target evidence
						// then (uninstall-only pending guard).
						result_file = retained_result_file if !rec.removed_target || history_uninstall_pending else "",
						history_install_pending = queue_history_install_pending(history_install_pending, report_read_failed || payload_deferred_history, committed_replacement, rec.removed_target),
						history_uninstall_pending = history_uninstall_pending,
						removed_version = queue_removed_version,
						removed_ubrew_owned = queue_removed_owned,
						removed_prior = queue_removed_prior,
						attempt_result_file = jobs[i].result_file,
						removal_in_progress = child_removal_in_progress,
					)
					recovery_queued = true
					report_retained = len(retained_result_file) > 0 && (!rec.removed_target || history_uninstall_pending)
					if repair_pending && !rec.incomplete {
						fmt.eprintf("Warning: link/record repair for %s incomplete; recovery left in %s for deferred retry by a later install\n", jobs[i].name, cellar_dir)
					} else {
						fmt.eprintf("Warning: recovery for %s incomplete; incomplete keg left in %s for deferred recovery by a later install\n", jobs[i].name, cellar_dir)
					}
				} else if !identity_mismatch && history_uninstall_pending {
					// Recovery completed, but the removal facts
					// are still not recordable here — an unreadable
					// report hides them, or a report-write failure
					// proved an owned removal without naming it:
					// queue pending-history recovery so the
					// deferred pass submits the missing Uninstall
					// (and Install/Upgrade, if not recorded below)
					// from the payload/report facts, instead of
					// discarding them with the batch temp files.
					queue_deferred_recovery(
						jobs[i].child_pid, jobs[i].name, jobs[i].version, jobs[i].old_version,
						jobs[i].force, attempt_mutated && !repair_complete, effective_snapshot,
						rec.retained_target || child_target_retained, true,
						(child_target_committed || rec.committed_target) && !rec.removed_target,
						result_file = retained_result_file,
						history_install_pending = queue_history_install_pending(history_install_pending, report_read_failed || payload_deferred_history, committed_replacement, rec.removed_target),
						history_uninstall_pending = history_uninstall_pending,
						removed_version = queue_removed_version,
						removed_ubrew_owned = queue_removed_owned,
						removed_prior = queue_removed_prior,
						attempt_result_file = jobs[i].result_file,
						removal_in_progress = child_removal_in_progress,
					)
					recovery_queued = true
					report_retained = len(retained_result_file) > 0
				}
				// Recovery completed after the evidence gate
				// persisted a payload: it now carries this
				// attempt's pending-history obligation, so it is
				// retired by the batch-end acknowledgement below
				// (after history submission), not deleted here —
				// deleting it first would reopen the supervisor-
				// death window the obligation exists to close.
				if existing_ok {
					destroy_deferred_recovery_payload(&existing)
				}
				posix.close(lock_fd)
			}
		}

		unknown_removal_deferred := installed_unknown_removal_history_deferred(
			outcomes[i], protocol_failed, removed_completed, removed_owned,
			queue_removed_version, jobs[i].child_pid, jobs[i].name)
		if successful_report_history_deferred(outcomes[i], report_read_failed, jobs[i].child_pid, jobs[i].name) ||
		   unknown_removal_deferred {
			// Successful child whose history facts are not in
			// hand — unreadable report, or an installed
			// report-write failure proving an owned removal it
			// cannot name (exit 9): retain the report with
			// pending-history recovery and defer both history
			// decisions until the report/payload supplies them,
			// exactly as for a failed child. The target is
			// committed, so the deferred pass preserves the keg
			// and submits the proven Uninstall before the
			// Install/Upgrade, once. Only corroborated removal
			// facts ride along (queue_removed_*): an
			// uncorroborated early-report version must not
			// overwrite the child payload's durable facts when
			// queueing merges.
			queue_deferred_recovery(
				jobs[i].child_pid, jobs[i].name, jobs[i].version, jobs[i].old_version,
				jobs[i].force, false, repair_snapshots[i],
				false, false, true,
				result_file = retained_result_file,
				history_install_pending = true,
				history_uninstall_pending = true,
				removed_version = queue_removed_version,
				removed_ubrew_owned = queue_removed_owned,
				removed_prior = queue_removed_prior,
				attempt_result_file = jobs[i].result_file,
			)
			recovery_queued = true
			report_retained = len(retained_result_file) > 0
			// The queued payload owns both decisions even if the
			// report path itself could not be retained: batch-end
			// history must not guess, and the acknowledgement
			// must not retire the payload (recovery_queued).
			history_deferred = true
			// History remains unsettled at batch end (payload/report
			// retained for retry), so the batch is incomplete even
			// though the child itself installed successfully.
			failed = true
			if unknown_removal_deferred && !report_read_failed {
				fmt.eprintf("Warning: install report for %s lost after an owned removal; deferring history until the deferred payload supplies the removal facts\n", jobs[i].name)
			} else {
				fmt.eprintf("Warning: install report for %s unreadable; retaining report and deferring history for retry\n", jobs[i].name)
			}
		}

		if (report_read_failed && report_retained) || payload_deferred_history {
			// The retained unreadable report — or, with an
			// absent/empty report, the child's durable
			// payload (see payload_history_deferred) — owns
			// both history decisions: the batch must not
			// record a guessed Upgrade from the parent's
			// prior version while the deferred pass will
			// submit the proven events, and the
			// acknowledgement must not retire the payload
			// carrying them.
			history_deferred = true
			failed = true
		}

		if report_retained {
			// The queued recovery owns the retained report now;
			// exempt it from the batch-end temp-file cleanup. The
			// consume/drain pass that completes recovery removes
			// it. The path allocation itself stays alive in
			// retained_result_allocations: jobs[i].result_file
			// aliases it and history processing below still
			// reads it for the deferred event ID and ack identity.
			exempt_retained_result_file(result_files, i, &retained_result_allocations)
		}

		// After a report write failure with completed removal, an existing
		// same-version keg may be the replacement, not the original.
		if outcomes[i] == .Failed && !restored_backup && !old_keg_preserved && !old_keg_corrupted && !protocol_failed {
			if jobs[i].child_pid <= 0 {
				// Child never started, so it could not have removed any keg.
				old_keg_preserved = true
				preserved_version = jobs[i].old_version
			} else if removed_completed && report_present && !protocol_failed &&
			   len(child_report.removed_version) > 0 &&
			   child_report.removed_version == jobs[i].old_version {
				// The child confirmed removal of the prior keg itself,
				// so a directory now at its path (same-version
				// reinstall) is the incomplete replacement, not the
				// preserved original; inferring preservation would
				// suppress the confirmed Uninstall history record.
				// Removal of a different old keg proves nothing about
				// the prior keg, so fall through to the directory
				// check for it. Restored-backup and
				// occupied-destination evidence above still count.
			} else if len(jobs[i].old_version) > 0 {
				old_keg_path := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, jobs[i].name, jobs[i].old_version)
				if os.is_dir(old_keg_path) {
					old_keg_preserved = true
					preserved_version = jobs[i].old_version
				}
			}
		}

		// Record the exact version reported by the child via version_file.
		// If a version_file was configured but the child could not report its
		// version, do NOT silently fall back to the parent's stale snapshot.
		rec_version := jobs[i].version
		have_version := true
		if outcomes[i] == .Installed && len(jobs[i].version_file) > 0 {
			have_version = false
			if data, rerr := os.read_entire_file(jobs[i].version_file, context.allocator); rerr == nil {
				defer delete(data, context.allocator)
				reported := strings.trim_space(string(data))
				// A partial write can leave a nonempty prefix ("2." for
				// 2.0): only accept the report when it matches the
				// expected version, else fall through to the
				// validated-keg check below.
				if len(reported) > 0 && (len(jobs[i].version) == 0 || reported == jobs[i].version) {
					rec_version = strings.clone(reported, context.temp_allocator)
					have_version = true
				}
			}
			if !have_version && len(jobs[i].version) > 0 {
				// Child enforces --expected-version before installing; if the
				// report write failed (e.g. full tmpfs), recover only when the
				// validated target keg directory exists in the Cellar.
				validated_keg := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, jobs[i].name, jobs[i].version)
				if os.is_dir(validated_keg) {
					rec_version = jobs[i].version
					have_version = true
				}
			}
			if !have_version {
				fmt.eprintf("Warning: child did not report installed version for %s; skipping history record\n", jobs[i].name)
			}
		}
		// Child's prior version (captured after dependency wait) is
		// authoritative over the parent's batch-start snapshot when the
		// report is present, even when empty (fresh install). With no
		// report after a protocol failure the removed version is unknown
		// (status 8/9 carry removal/ownership only) and the snapshot may
		// be stale, so it must not name the removed/prior version.
		prior_version := jobs[i].old_version
		prior_known := true
		if report_present {
			prior_version = child_report.prior_version
		} else if protocol_failed {
			prior_version = ""
			prior_known = false
			if removed_completed {
				fmt.eprintf("Warning: %s removed an existing keg but its report was lost; skipping version-dependent history records\n", jobs[i].name)
			}
		}
		is_upgrade := len(prior_version) > 0 && prior_version != rec_version
		// Version-specific removal evidence: name the keg actually
		// removed for Uninstall, and let only a proven prior removal
		// turn the Upgrade into an Install. Unknown removed version
		// (report lost / legacy report) names nothing.
		removed_version := ""
		if report_present && !protocol_failed {
			removed_version = child_report.removed_version
		} else if protocol_failed {
			// Final report write failed, but the early report the
			// atomic replace preserved may still name the removed
			// prior version; retain it when the exit status
			// corroborates the pair, or the Uninstall record is
			// skipped for a removal that provably completed.
			removed_version = validated_early_removed_version(child_report, report_present, removed_completed, removed_owned)
		}
		// Merge the payload's durable pair before classifying:
		// an early report naming foreign prior version 2 must
		// not overwrite the payload's owned removal of version
		// 1, nor turn the replacement into an Upgrade from the
		// deleted prior (removed_prior tracks that separately).
		merged_removed_prior := false
		{
			merge_prior := payload_prior_version if len(payload_prior_version) > 0 else prior_version
			report_removed_prior := report_present && !protocol_failed &&
				child_report.removed_existing && child_report.removed_prior
			merged_version, merged_owned, merged_prior := merge_removed_facts(
				removed_version, removed_owned, report_removed_prior,
				payload_removed_version, payload_removed_owned, payload_removed_prior, merge_prior)
			merged_removed_prior = merged_prior
			if merged_version != removed_version || merged_owned != removed_owned {
				removed_version = merged_version
				removed_owned = merged_owned
				removed_completed = true
			}
		}
		removed_prior := merged_removed_prior ||
			(report_present && !protocol_failed && report_removed_prior(child_report, prior_version)) ||
			(removed_completed && len(prior_version) > 0 && removed_version == prior_version)
		ops := install_history_ops(outcomes[i], removed_completed, is_upgrade, prior_known, removed_prior)
		// A committed replacement preserved by recovery is recorded even
		// though the killed child counts as a batch failure.
		if committed_replacement && outcomes[i] == .Failed {
			ops.record = true
			ops.upgrade = is_upgrade && !removed_prior
		}
		if history_deferred {
			// Removal facts are in the retained unreadable report;
			// recording Upgrade/Install now would guess them.
			ops.uninstall = false
			ops.record = false
		}
		if unknown_version_history_failed(ops.record, have_version) &&
		   !history_deferred && !recovery_queued && jobs[i].child_pid > 0 {
			// The Install/Upgrade is owed but its version could
			// not be confirmed here (version report unreadable
			// or mismatched, target keg unvalidated). Merely
			// exempting the report from cleanup leaves no
			// recovery payload owning the skipped event when
			// the child's own payload write failed, so route
			// both events through the deferred-history queue:
			// the payload carries the target version and
			// removal facts, and the deferred consumer submits
			// them exactly once under the attempt event IDs.
			if len(retained_result_file) == 0 {
				retained_result_file = jobs[i].result_file
			}
			queue_deferred_recovery(
				jobs[i].child_pid, jobs[i].name, jobs[i].version, jobs[i].old_version,
				jobs[i].force, false, repair_snapshots[i],
				false, false, true,
				result_file = retained_result_file,
				history_install_pending = true,
				history_uninstall_pending = true,
				removed_version = queue_removed_version,
				removed_ubrew_owned = queue_removed_owned,
				removed_prior = queue_removed_prior,
				attempt_result_file = jobs[i].result_file,
			)
			recovery_queued = true
			report_retained = len(retained_result_file) > 0
			history_deferred = true
			// History remains unsettled at batch end, so the
			// batch stays failed (see
			// unknown_version_history_failed below, whose
			// ops.record this deferral clears).
			failed = true
			ops.uninstall = false
			ops.record = false
			if report_retained {
				exempt_retained_result_file(result_files, i, &retained_result_allocations)
			}
		}
		// Restored/preserved evidence suppresses the Uninstall only
		// when it concerns the very version that was removed. The
		// evidence describes preserved_version (the parent snapshot
		// recovery was asked about), which can differ from the
		// child's prior_version; matching against prior_version
		// would let restoring the snapshot keg suppress the
		// confirmed removal of a newer prior keg.
		removed_version_preserved := preservation_suppresses_uninstall(
			restored_old_version, old_keg_preserved, preserved_version, removed_version)
		// Submit with the same attempt event IDs the deferred
		// consumer uses, so whichever side records first (this
		// batch end, or a concurrent uninstall/next install
		// consuming the child's durable pending-history payload)
		// the other settles as a duplicate and appends nothing —
		// that is what keeps Install before a later Uninstall in
		// append order. A history event that could not persist
		// (bounded lock wait expired, unreadable history file,
		// save failure), a missing reported version, or a
		// completed removal whose version is unknown leaves the
		// obligation unacknowledged: payload and report are
		// retained for the deferred consumer instead of the event
		// vanishing behind the batch result, and the batch stays
		// failed.
		// Always a stable, non-empty identity: the result-report
		// basename is unique to this job even when the child
		// never spawned, and an empty ID cannot deduplicate a
		// replay after a crash before acknowledgement.
		event_id_base := deferred_history_event_id(jobs[i].name, jobs[i].child_pid, jobs[i].result_file)
		// A durable owned removal the merge superseded (a
		// foreign prior removal or another owned version won
		// the slot) still owes its Uninstall, under its
		// version-scoped ID, as in submit_pending_deferred_history.
		owned_obligation := ""
		if payload_removed_owned && len(payload_removed_version) > 0 &&
		   payload_removed_version != removed_version {
			owned_obligation = payload_removed_version
		} else if report_present && !protocol_failed && child_report.removed_existing &&
		   child_report.removed_ubrew_owned && len(child_report.removed_version) > 0 &&
		   child_report.removed_version != removed_version {
			owned_obligation = child_report.removed_version
		}
		// preceding_uninstall_settled tracks only the
		// obligation owed before this attempt's own Uninstall
		// (the superseded owned removal above): when the
		// current removal is itself the owed Uninstall, it
		// must still reach submission below. Folding it into
		// this initialization left uninstall_settled=false
		// with no submission attempted, so a successful
		// supervised batch recorded neither event.
		preceding_obligation_owed := len(owned_obligation) > 0 &&
			!preservation_suppresses_uninstall(restored_old_version, old_keg_preserved, preserved_version, owned_obligation)
		uninstall_settled := batch_preceding_uninstall_settled(ops.uninstall, preceding_obligation_owed)
		if ops.uninstall && len(owned_obligation) > 0 &&
		   !preservation_suppresses_uninstall(restored_old_version, old_keg_preserved, preserved_version, owned_obligation) {
			uninstall_settled = history_writer_submit(&writer, History_Op{kind = .Uninstall, name = jobs[i].name, version = owned_obligation, event_id = uninstall_event_id(event_id_base, owned_obligation)}, &cancel_deadline)
			if !uninstall_settled {
				failed = true
			}
		}
		if ops.uninstall && uninstall_settled && removed_owned && len(removed_version) > 0 && !removed_version_preserved {
			uninstall_settled = history_writer_submit(&writer, History_Op{kind = .Uninstall, name = jobs[i].name, version = removed_version, event_id = uninstall_event_id(event_id_base, removed_version)}, &cancel_deadline)
			if !uninstall_settled {
				failed = true
			}
		}
		install_settled := !ops.record
		// As in submit_pending_deferred_history: never submit
		// Install/Upgrade ahead of an unsettled Uninstall, or it
		// persists before the retried Uninstall. install_settled
		// stays false, retaining payload and report for replay.
		if ops.record && have_version && uninstall_settled {
			if ops.upgrade {
				install_settled = history_writer_submit(&writer, History_Op{kind = .Upgrade, name = jobs[i].name, version = rec_version, old_version = prior_version, event_id = fmt.tprintf("%s:install", event_id_base)}, &cancel_deadline)
			} else {
				install_settled = history_writer_submit(&writer, History_Op{kind = .Install, name = jobs[i].name, version = rec_version, event_id = fmt.tprintf("%s:install", event_id_base)}, &cancel_deadline)
			}
			if !install_settled {
				failed = true
			}
		}
		if !history_deferred && !report_retained && !recovery_queued {
			if install_settled && uninstall_settled {
				// Acknowledge the child's durable obligation:
				// both events are recorded or proven not owed.
				// Retirement is bound to this attempt's report
				// identity, verified under the formula lock, so
				// a newer attempt's record under a recycled PID
				// is never deleted here.
				ack_deferred_history_payload(jobs[i].name, jobs[i].child_pid, jobs[i].result_file)
			} else if len(result_files[i]) > 0 {
				// Unsettled: exempt the report from batch-end
				// temp cleanup; the retained payload references
				// it for the deferred consumer's replay. Keep
				// the path allocation alive like the retained
				// case above: jobs[i].result_file aliases it.
				exempt_retained_result_file(result_files, i, &retained_result_allocations)
			}
		}
		if install_outcome_failed(outcomes[i], protocol_failed) {
			failed = true
		}
		if unknown_version_history_failed(ops.record, have_version) {
			failed = true
		}
	}
	// Recovery and history are applied; now restore the previous
	// dispositions and re-raise any captured cancellation so the
	// process still terminates as interrupted (or the launcher's own
	// handler runs) instead of continuing with later commands.
	if sig, cancelled := platform.restore_cancellation_handler(cancel_guard); cancelled {
		posix.raise(sig)
	}
	return !failed, true
}
