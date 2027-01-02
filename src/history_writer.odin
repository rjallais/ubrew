// History_Writer — single-writer façade over history.json.
//
// Phase 2 of the TINA migration. End-state (Phase 3+): a TINA HistoryWriter
// isolate owns the file and worker submits become cross-shard messages (op
// structs are small enough for 96B inline payloads; names/versions ride
// along as fixed buffers or transfer-buffer references). This file defines
// the op interface NOW so the pool path and the serial paths stop touching
// history.load/save directly; the mutex-backed synchronous apply is the
// interim backend. Swapping the backend later must not touch callers.
//
// Op strings are borrowed, not owned: submit applies synchronously and
// history.record_* clones everything it keeps. A future mailbox backend
// must clone (or transfer-buffer) payloads at the send boundary instead —
// passing borrowed temp-allocator strings across threads would dangle.

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "history"
import "platform"

History_Op_Kind :: enum u8 {
	Uninstall,
	Install,
	Upgrade,
}

History_Op :: struct {
	kind:        History_Op_Kind,
	name:        string, // borrowed; see above
	version:     string, // borrowed
	old_version: string, // borrowed; Upgrade only
	// event_id, when set, makes submission idempotent: the same
	// deferred event recorded twice (acknowledgement write failed
	// after the save) lands once. Borrowed like the other strings.
	event_id:    string,
}

History_Writer :: struct {
	mutex: sync.Mutex, // interim backend; the TINA mailbox replaces it in Phase 3
}

// Shared serialization for history.json across every writer instance
// and process: the pool's writer, deferred-recovery writers, and
// supervised children (whose kernel can consume pending history
// despite --no-history) each construct their own History_Writer, so
// an instance mutex cannot serialize their load → record → save
// cycles — two writers loading the same file would each save a
// complete replacement and the last would lose the other's event.
// A process-global mutex serializes threads (and keeps this process
// from holding two fcntl lock descriptors at once, since closing
// any descriptor for the lock file releases the process's lock);
// an fcntl write lock on a sibling lock file serializes processes.
@(private)
history_file_mu: sync.Mutex

// A history lock holder only ever runs one load -> record -> save
// cycle, so contention normally clears in milliseconds. The wait is
// nevertheless bounded: a holder stopped (SIGSTOP) or stalled while
// holding the lock must not hang every later writer forever — least
// of all the supervised parent, which submits history after child
// cleanup and before restoring/re-raising a captured cancellation,
// so an unbounded SETLKW would keep the first Ctrl-C from ever
// completing. Once cancellation is captured the remaining wait
// shrinks to a short grace (long enough for a healthy holder to
// finish its cycle and let the event land, short enough that the
// cancellation still completes promptly). On expiry the submit
// reports failure and callers owing exactly-once evidence retain
// their pending-history flags for retry instead of the event being
// silently dropped.
@(private)
HISTORY_LOCK_TIMEOUT :: 30 * time.Second
@(private)
HISTORY_LOCK_CANCEL_GRACE :: 1 * time.Second

// History_Cancel_Deadline holds one shared cancellation grace deadline
// across a sequence of history submissions (e.g. batch finalization),
// so capturing cancellation does not restart HISTORY_LOCK_CANCEL_GRACE
// for every job or event.
History_Cancel_Deadline :: struct {
	armed:    bool,
	deadline: time.Tick,
}

@(private)
history_lock_cancel_expired :: proc(now: time.Tick, cancelled: bool, cancel_deadline: ^History_Cancel_Deadline) -> bool {
	if cancel_deadline == nil || !cancelled {
		return false
	}
	if !cancel_deadline.armed {
		cancel_deadline.armed = true
		cancel_deadline.deadline = time.tick_add(now, HISTORY_LOCK_CANCEL_GRACE)
	}
	return time.tick_diff(cancel_deadline.deadline, now) >= 0
}

// history_lock_wait_expired reports whether the bounded lock wait
// that started at start has run out at now, given whether a
// cancellation has been captured meanwhile.
@(private)
history_lock_wait_expired :: proc(start, now: time.Tick, cancelled: bool, timeout := HISTORY_LOCK_TIMEOUT) -> bool {
	limit := timeout
	if cancelled && HISTORY_LOCK_CANCEL_GRACE < limit {
		limit = HISTORY_LOCK_CANCEL_GRACE
	}
	return time.tick_diff(start, now) >= limit
}

@(private)
acquire_history_file_lock :: proc(timeout := HISTORY_LOCK_TIMEOUT, cancel_deadline: ^History_Cancel_Deadline = nil) -> (posix.FD, bool) {
	_, cancelled := platform.cancellation_requested()
	if history_lock_cancel_expired(time.tick_now(), cancelled, cancel_deadline) {
		return -1, false
	}
	dir := os.dir(history.HISTORY_FILE)
	_ = os.make_directory_all(dir, os.perm(0o755))
	lock_path := fmt.tprintf("%s.lock", history.HISTORY_FILE)
	fd := posix.open(strings.clone_to_cstring(lock_path, context.temp_allocator), {.RDWR, .CREAT}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd == -1 {
		return -1, false
	}
	fl := posix.flock {
		l_start  = 0,
		l_len    = 0,
		l_pid    = 0,
		l_type   = posix.Lock_Type.WRLCK,
		l_whence = 0, // SEEK_SET
	}
	start := time.tick_now()
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLK, &fl) != 0 {
		err := posix.errno()
		if err != .EINTR && err != .EACCES && err != .EAGAIN {
			posix.close(fd)
			return -1, false
		}
		_, cancelled = platform.cancellation_requested()
		now := time.tick_now()
		if history_lock_cancel_expired(now, cancelled, cancel_deadline) ||
		   history_lock_wait_expired(start, now, cancelled && cancel_deadline == nil, timeout) {
			posix.close(fd)
			return -1, false
		}
		time.sleep(5 * time.Millisecond)
	}
	return fd, true
}

// history_writer_submit applies one op as load → record → save, serialised
// through the shared history lock (see above). This is the ONLY
// sanctioned mutation path for history.json; grep for history.save
// outside this file should find nothing. Read-only history.load
// callers (status queries) are unaffected. Returns false when the
// event was not persisted (lock or save failure) so callers owing
// exactly-once evidence (pending-history recovery) can retain it.
history_writer_submit :: proc(writer: ^History_Writer, op: History_Op, cancel_deadline: ^History_Cancel_Deadline = nil) -> bool {
	sync.guard(&writer.mutex)
	sync.guard(&history_file_mu)
	lock_fd, lock_ok := acquire_history_file_lock(cancel_deadline = cancel_deadline)
	if !lock_ok {
		fmt.eprintf("Warning: could not lock history file %s; event not recorded\n", history.HISTORY_FILE)
		return false
	}
	defer posix.close(lock_fd)

	h_names, h_entries, load_ok := history.load_checked(context.allocator)
	defer history.destroy(&h_names, &h_entries)
	if !load_ok {
		// Unreadable/corrupt history: saving the partial state
		// would atomically replace the file and erase every
		// earlier entry and event_id. Report failure so pending
		// history is retained for retry once the file is fixed.
		fmt.eprintf("Warning: could not read history file %s; event not recorded\n", history.HISTORY_FILE)
		return false
	}

	added := false
	switch op.kind {
	case .Uninstall:
		added = history.record_uninstall(&h_names, &h_entries, op.name, op.version, event_id = op.event_id)
	case .Install:
		added = history.record_install(&h_names, &h_entries, op.name, op.version, event_id = op.event_id)
	case .Upgrade:
		added = history.record_upgrade(&h_names, &h_entries, op.name, op.version, op.old_version, event_id = op.event_id)
	}
	if !added {
		// Duplicate event_id: the event is visible, but that
		// does not prove its save completed — the rename may
		// have landed while directory synchronization failed,
		// and that save reported false, so recovery retained
		// the event and is retrying it here. Acknowledging
		// without retrying the sync would let recovery drop
		// its replay evidence over an unsynchronized
		// replacement a power loss can still lose. Save the
		// unchanged history again (rename + directory sync)
		// and propagate any failure.
		return history.save(h_names, h_entries)
	}
	return history.save(h_names, h_entries)
}
