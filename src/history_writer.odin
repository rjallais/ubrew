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

import "core:sync"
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
}

History_Writer :: struct {
	mutex: sync.Mutex, // interim backend; the TINA mailbox replaces it in Phase 3
}

// history_writer_submit applies one op as load → record → save, serialised
// through the writer. This is the ONLY sanctioned mutation path for
// history.json; grep for history.save outside this file should find nothing.
// Read-only history.load callers (status queries) are unaffected.
history_writer_submit :: proc(writer: ^History_Writer, op: History_Op) {
	sync.guard(&writer.mutex)

	h_names, h_entries := history.load(context.allocator)
	defer history.destroy(&h_names, &h_entries)

	switch op.kind {
	case .Uninstall:
		history.record_uninstall(&h_names, &h_entries, op.name, op.version)
	case .Install:
		history.record_install(&h_names, &h_entries, op.name, op.version)
	case .Upgrade:
		history.record_upgrade(&h_names, &h_entries, op.name, op.version, op.old_version)
	}
	history.save(h_names, h_entries)
}
