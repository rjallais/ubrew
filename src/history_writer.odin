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
import "history"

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

@(private)
acquire_history_file_lock :: proc() -> (posix.FD, bool) {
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
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLKW, &fl) != 0 {
		if posix.errno() != .EINTR {
			posix.close(fd)
			return -1, false
		}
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
history_writer_submit :: proc(writer: ^History_Writer, op: History_Op) -> bool {
	sync.guard(&writer.mutex)
	sync.guard(&history_file_mu)
	lock_fd, lock_ok := acquire_history_file_lock()
	if !lock_ok {
		fmt.eprintf("Warning: could not lock history file %s; event not recorded\n", history.HISTORY_FILE)
		return false
	}
	defer posix.close(lock_fd)

	h_names, h_entries := history.load(context.allocator)
	defer history.destroy(&h_names, &h_entries)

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
		// Duplicate event_id: this exact deferred event is
		// already persisted, so submission is settled without
		// rewriting the file.
		return true
	}
	return history.save(h_names, h_entries)
}
