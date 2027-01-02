// Shared post-failure link repair for the in-process kernel and the TINA
// parent supervisor. The snapshot is taken before any install mutation so
// rollback can restore the previous opt selection, linked-keg record, and
// shared/staging links even when the failed attempt never wrote them.

package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "installer"
import "platform"

Keg_Repair_Snapshots :: struct {
	name:                 string,
	failed_version:       string,
	old_linked_version:   string,
	old_prefix_opt_target: string,
	old_hb_opt_target:    string,
	old_version:          string,
	// inspection_failed: some pre-install selection could not be
	// inspected (I/O error), so the empty fields above may mean
	// "unknown", not "absent". Mutation must not start from such a
	// snapshot, and repair must not replay it: doing either can
	// discard a selection rollback can no longer restore.
	inspection_failed:    bool,
	// selection_generation: the formula's selection generation
	// (see bump_selection_generation) when the snapshot was taken.
	// A standalone link/unlink bumps it, so repair can tell that
	// the selection changed after the snapshot — e.g. the user
	// unlinked the formula while a deferred-recovery payload was
	// pending — and must not replay the snapshot over that newer
	// selection. The install attempt's own link mutations do not
	// bump it, so rollback repair still runs.
	selection_generation: i64,
}

// selection_generation_path is the per-formula invalidation marker
// for repair snapshots, beside the locks and deferred-recovery
// payloads under db/. The filename uses the formula lock's
// unambiguous, bounded encoding (see installer.lock_key_encode):
// a plain `/` -> `_` flattening overflowed NAME_MAX for a
// 256-byte registry name (the read then failed instead of
// reporting absence, making every snapshot incomplete) and let
// distinct names such as org/repo_a/b and org/repo/a_b share a
// marker. 255 is NAME_MAX; the marker has no suffix. Encoded
// markers live in their own directory beside the legacy one:
// in the shared directory foo_bar's encoded name (foo_5fbar) is
// also the legacy filename of the distinct formula foo_5fbar,
// whose legacy fallback then read foo_bar's generation as its
// own and skipped a required link restoration. The namespace is
// a sibling directory, not an encoded/ subdirectory of the
// legacy one: a legacy marker for the valid formula `encoded`
// occupies db/selection-generation/encoded as a regular file,
// and a subdirectory there made every namespaced read fail
// ENOTDIR and every bump fail to create the directory, blocking
// generation updates for unrelated formulas.
@(private)
selection_generation_path :: proc(root, name: string) -> string {
	return fmt.tprintf("%s/db/selection-generation-encoded/%s", root, installer.lock_key_encode(name, 255))
}

// selection_generation_prev_namespace_path is where encoded
// markers lived before the sibling namespace: an encoded/
// subdirectory of the legacy directory. Reads fall back to it
// so a generation bumped there still invalidates snapshots
// taken before the move; writes never use it. When the legacy
// `encoded` marker occupies that path as a regular file, no
// marker can live under it and the fallback is absent.
@(private)
selection_generation_prev_namespace_path :: proc(root, name: string) -> string {
	return fmt.tprintf("%s/db/selection-generation/encoded/%s", root, installer.lock_key_encode(name, 255))
}

// selection_generation_prev_encoded_path is where encoded markers
// lived before the encoded/ namespace: directly in
// selection-generation/, sharing it with legacy names. Reads fall
// back to it so a generation bumped by the previous encoding
// still invalidates snapshots taken before the namespace move;
// writes never use it. A present file whose name is ambiguous
// with another formula's legacy marker (foo_bar/foo_5fbar) is
// inconclusive instead of borrowed (see
// selection_generation_shared_marker_ambiguous).
@(private)
selection_generation_prev_encoded_path :: proc(root, name: string) -> string {
	return fmt.tprintf("%s/db/selection-generation/%s", root, installer.lock_key_encode(name, 255))
}

// selection_generation_legacy_path is the pre-encoding marker
// name (plain `/` -> `_`). Existing markers keep their meaning
// across the encoding change: reads fall back to the legacy file
// when the encoded one is absent, so a generation bumped before
// the change still invalidates snapshots taken before it instead
// of resetting to 0. Writes always use the encoded path; the
// legacy file is left in place, since a name that collided with
// this one under the flattening may still read its generation
// from it until its own first bump.
@(private)
selection_generation_legacy_path :: proc(root, name: string) -> string {
	safe, _ := strings.replace_all(name, "/", "_", context.temp_allocator)
	return fmt.tprintf("%s/db/selection-generation/%s", root, safe)
}

// selection_generation_shared_marker_ambiguous reports whether a
// marker file in the shared selection-generation/ directory
// cannot be attributed to name: that directory holds both legacy
// flattenings (`/` -> `_`) and pre-namespace encoded names, and
// the two schemes collide — foo_bar's encoded marker is
// foo_5fbar, which is also foo_5fbar's legacy filename. Reading
// such a file as either formula's generation can borrow the
// other's bump and skip a required link restoration, so an
// ambiguous present marker is inconclusive instead. A fallback
// is unambiguous only when no distinct valid formula name could
// have written the same filename under the other scheme.
@(private)
selection_generation_shared_marker_ambiguous :: proc(name: string, encoded_fallback: bool) -> bool {
	if encoded_fallback {
		// Ambiguous only when encode(name) could itself be a
		// distinct valid formula name whose legacy marker would
		// land on this exact file (foo_bar -> foo_5fbar). A
		// hash-truncated key contains "~h", which no valid
		// legacy name can contain (package_name_safe rejects
		// "~"), so such a marker is attributable to name alone.
		encoded := installer.lock_key_encode(name, 255)
		return encoded != name && package_name_safe(encoded)
	}
	// Legacy fallback: ambiguous when the flattened name is a
	// valid encoding of a distinct valid formula name.
	flat, _ := strings.replace_all(name, "/", "_", context.temp_allocator)
	decoded, ok := selection_generation_decode_key(flat)
	return ok && decoded != name && package_name_safe(decoded) &&
		installer.lock_key_encode(decoded, 255) == flat
}

// selection_generation_decode_key inverts lock_key_encode for a
// non-truncated key: `_` introduces a two-hex-digit byte escape,
// every other byte must be one the encoder emits literally.
// Temp-allocated.
@(private)
selection_generation_decode_key :: proc(key: string) -> (string, bool) {
	builder := strings.builder_make(context.temp_allocator)
	hex_value :: proc(b: byte) -> (byte, bool) {
		switch {
		case b >= '0' && b <= '9':
			return b - '0', true
		case b >= 'a' && b <= 'f':
			return b - 'a' + 10, true
		}
		return 0, false
	}
	for i := 0; i < len(key); i += 1 {
		b := key[i]
		if b == '_' {
			if i + 2 >= len(key) {
				return "", false
			}
			hi, ok_hi := hex_value(key[i + 1])
			lo, ok_lo := hex_value(key[i + 2])
			if !ok_hi || !ok_lo {
				return "", false
			}
			strings.write_byte(&builder, hi << 4 | lo)
			i += 2
			continue
		}
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
		   (b >= '0' && b <= '9') || b == '.' || b == '-' {
			strings.write_byte(&builder, b)
			continue
		}
		return "", false
	}
	return strings.to_string(builder), true
}

// read_selection_generation returns the current generation and
// whether the read was conclusive. A missing marker is generation
// 0 (no standalone link/unlink has invalidated a snapshot yet);
// any other read or parse failure is inconclusive, never folded
// into 0, which could let a stale snapshot replay.
@(private)
read_selection_generation :: proc(root, name: string) -> (i64, bool) {
	// read_marker reports (generation, conclusive, present): a
	// missing marker is conclusively absent, any other read or
	// parse failure is inconclusive (present distinguishes a
	// corrupt marker from an absent one for the legacy fallback).
	// Only a regular file is opened: a FIFO at a marker path
	// would block a plain read indefinitely, and a symlink or
	// device is not a marker this code wrote. The lstat gate is
	// paired with a non-blocking, no-follow open so a swap
	// between the two cannot reintroduce the block.
	read_marker :: proc(path: string) -> (i64, bool, bool) {
		fi, ferr := os.lstat(path, context.temp_allocator)
		if ferr != nil {
			if ferr == .Not_Exist {
				return 0, true, false
			}
			return 0, false, false
		}
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return 0, false, true
		}
		fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.NONBLOCK, .NOFOLLOW})
		if fd < 0 {
			if posix.errno() == .ENOENT {
				return 0, true, false
			}
			return 0, false, true
		}
		defer posix.close(fd)
		buf: [64]byte
		total := 0
		for total < len(buf) {
			n := posix.read(fd, &buf[total], uint(len(buf) - total))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				return 0, false, true
			}
			if n == 0 {
				break
			}
			total += int(n)
		}
		if total == len(buf) {
			// Longer than any generation this code writes.
			return 0, false, true
		}
		gen, ok := strconv.parse_i64(strings.trim_space(string(buf[:total])))
		if !ok || gen < 0 {
			return 0, false, true
		}
		return gen, true, true
	}
	gen, conclusive, present := read_marker(selection_generation_path(root, name))
	if present || !conclusive {
		return gen, conclusive
	}
	// No marker in the current namespace yet: one written in
	// the previous encoded/ subdirectory still carries the
	// generation. A regular file at that subdirectory's path
	// is the legacy marker for the formula `encoded`; nothing
	// can live under it, so the fallback is conclusively
	// absent rather than an ENOTDIR failure for every formula.
	prev_namespace_dir := fmt.tprintf("%s/db/selection-generation/encoded", root)
	namespace_is_dir := false
	if fi, ferr := os.lstat(prev_namespace_dir, context.temp_allocator); ferr == nil {
		namespace_is_dir = fi.type == .Directory
		os.file_info_delete(fi, context.temp_allocator)
		if namespace_is_dir {
			gen, conclusive, present = read_marker(selection_generation_prev_namespace_path(root, name))
			if present || !conclusive {
				return gen, conclusive
			}
		}
	} else if ferr != .Not_Exist {
		return 0, false
	}
	// The previous namespace directory itself is not a marker:
	// for a formula named `encoded`, both fallback paths below
	// name that directory (once another formula's bump created
	// it), and reading it fails EISDIR instead of reporting
	// the missing marker as generation 0. Skip a fallback that
	// resolves to the directory; when it is instead the legacy
	// marker file for `encoded`, the fallback reads it and
	// preserves that formula's generation. A genuinely
	// unreadable marker file at any other path stays
	// inconclusive.
	// No namespaced marker yet: an encoded marker written before
	// any namespace still carries the generation — unless the
	// shared-directory file is ambiguous with another formula's
	// legacy marker (see
	// selection_generation_shared_marker_ambiguous), in which
	// case its generation cannot be attributed and the read is
	// inconclusive rather than borrowed.
	if prev := selection_generation_prev_encoded_path(root, name); prev != prev_namespace_dir || !namespace_is_dir {
		gen, conclusive, present = read_marker(prev)
		if present && conclusive && selection_generation_shared_marker_ambiguous(name, true) {
			return 0, false
		}
		if present || !conclusive {
			return gen, conclusive
		}
	}
	// No encoded marker yet: a marker written under the legacy
	// flattening still carries the generation (see
	// selection_generation_legacy_path). A legacy name past
	// NAME_MAX could never have been written, so there is
	// nothing to fall back to for it.
	legacy := selection_generation_legacy_path(root, name)
	if legacy == selection_generation_path(root, name) ||
	   (legacy == prev_namespace_dir && namespace_is_dir) {
		return 0, true
	}
	if idx := strings.last_index_byte(legacy, '/'); idx >= 0 && len(legacy) - idx - 1 > 255 {
		return 0, true
	}
	gen, conclusive, present = read_marker(legacy)
	if present && conclusive && selection_generation_shared_marker_ambiguous(name, false) {
		// The file may be another formula's pre-namespace
		// encoded marker (foo_bar's foo_5fbar read as
		// foo_5fbar's legacy generation): inconclusive, never
		// borrowed.
		return 0, false
	}
	return gen, conclusive
}

// bump_selection_generation records that a standalone link/unlink
// changed the formula's selection, invalidating every repair
// snapshot taken before it. Callers hold the formula lock, which
// serializes the bump against snapshot capture and repair; the
// write itself is atomic (temp + rename) so a concurrent reader
// never sees a torn marker. Returns false when the marker cannot
// be updated: the caller must not mutate the selection then, or
// a pending snapshot could replay over the change.
bump_selection_generation :: proc(root, name: string) -> bool {
	gen, ok := read_selection_generation(root, name)
	if !ok {
		return false
	}
	path := selection_generation_path(root, name)
	dir := "."
	if idx := strings.last_index_byte(path, '/'); idx > 0 {
		dir = path[:idx]
		if merr := os.make_directory_all(dir, os.perm(0o755)); merr != nil && merr != .Exist {
			return false
		}
	}
	// Short exclusively-created temp name in the marker directory:
	// appending a suffix to the marker path overflows NAME_MAX for
	// a near-limit formula name (250 chars + ".tmp-<pid>"), which
	// made link/unlink refuse the operation. Rename stays atomic
	// within the same directory.
	tmp_file, terr := os.create_temp_file(dir, ".ubrew-gen-*.tmp")
	if terr != nil {
		return false
	}
	tmp := strings.clone(os.name(tmp_file), context.temp_allocator)
	content := fmt.tprintf("%d\n", gen + 1)
	n, werr := os.write(tmp_file, transmute([]u8)content)
	if werr != nil || n != len(content) {
		_ = os.close(tmp_file)
		_ = os.remove(tmp)
		return false
	}
	if cerr := os.close(tmp_file); cerr != nil {
		_ = os.remove(tmp)
		return false
	}
	if rerr := os.rename(tmp, path); rerr != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

// read_raw_link_target returns the raw symlink target and whether the
// inspection was conclusive. Confirmed absence and a confirmed
// non-symlink entry both return ("", true): there is no link target to
// restore, and repair preserves a non-symlink entry as external state.
// An inspection failure returns ("", false) so callers never fold an
// I/O error into absence.
@(private)
read_raw_link_target :: proc(link_path: string, allocator := context.allocator) -> (string, bool) {
	target, lerr := os.read_link(link_path, allocator)
	if lerr == nil {
		return target, true
	}
	if fi, ferr := os.lstat(link_path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if !is_symlink {
			return "", true // non-symlink entry: external state
		}
		return "", false // symlink exists but cannot be read
	} else if ferr == .Not_Exist {
		return "", true // confirmed absent
	}
	return "", false
}

// snapshot_keg_repair captures the pre-install link selection. The
// second result is false when any part of the selection could not be
// inspected: the snapshot is then incomplete (inspection_failed set)
// and the caller must stop before mutating links, because rollback
// from it could discard the uninspected selection.
snapshot_keg_repair :: proc(
	name, failed_version, old_version: string,
	allocator := context.allocator,
) -> (Keg_Repair_Snapshots, bool) {
	snap := Keg_Repair_Snapshots{
		name           = name,
		failed_version = failed_version,
		old_version    = old_version,
	}
	complete := true
	lv, lv_state := installer.linked_keg_record_state(name)
	switch lv_state {
	case .Unknown:
		complete = false
	case .Absent, .External:
		// Confirmed no record, or a non-symlink entry repair
		// preserves as external state: nothing to restore.
	case .Symlink:
		if len(lv) > 0 {
			snap.old_linked_version = strings.clone(lv, allocator)
		} else {
			// A readable record whose version component is empty
			// cannot be restored faithfully; treat as unknown.
			complete = false
		}
	}
	prefix_opt := fmt.tprintf("%s/opt/%s", installer.PREFIX, name)
	prefix_ok: bool
	snap.old_prefix_opt_target, prefix_ok = read_raw_link_target(prefix_opt, allocator)
	complete = complete && prefix_ok
	hb_opt := fmt.tprintf("%s/opt/%s", installer.HOMEBREW_PREFIX, name)
	hb_ok: bool
	snap.old_hb_opt_target, hb_ok = read_raw_link_target(hb_opt, allocator)
	complete = complete && hb_ok
	gen, gen_ok := read_selection_generation(installer.UBREW_ROOT, name)
	snap.selection_generation = gen
	complete = complete && gen_ok
	snap.inspection_failed = !complete
	return snap, complete
}

// snapshot_keg_repair_parent is snapshot_keg_repair for a caller that
// does not already hold the formula lock (the batch parent, before any
// child spawns). Selection links and their generation must be captured
// atomically with respect to a standalone link/unlink, which bumps the
// generation under the lock before mutating links: an unlocked capture
// can pair pre-unlink links with the post-unlink generation, and the
// generation guard in repair would then accept that stale snapshot and
// recreate the removed selection. Take the lock non-blockingly for
// the capture; when another process holds it, consistency cannot be
// established, so return an inspection_failed snapshot that repair
// never replays (the child kernel re-snapshots under its blocking
// lock). Must not be called while this process already holds the
// lock: fcntl locks are per-process, so closing the try-lock fd
// would drop the caller's lock.
snapshot_keg_repair_parent :: proc(
	name, failed_version, old_version: string,
	allocator := context.allocator,
) -> Keg_Repair_Snapshots {
	lock_fd, acquired, _ := try_acquire_formula_lock(name)
	if !acquired {
		return Keg_Repair_Snapshots{
			name              = name,
			failed_version    = failed_version,
			old_version       = old_version,
			inspection_failed = true,
		}
	}
	defer posix.close(lock_fd)
	snap, _ := snapshot_keg_repair(name, failed_version, old_version, allocator)
	return snap
}

// keg_receipt_keg_only reports whether keg's receipts prove this
// name/version was installed keg-only. Keg-only installs deliberately
// have no linked-keg record, so receipt evidence is what
// distinguishes a completed keg-only selection from an unlinked or
// incomplete keg; an existing directory alone must never establish
// completion. Both receipt files are consulted: Homebrew's
// INSTALL_RECEIPT.json carries keg_only (with the version under
// source.versions.stable and no top-level name/version), while
// ubrew historically recorded keg_only only in TAB_FORMULA.json
// (name/version/keg_only) and now writes it to INSTALL_RECEIPT.json
// too. A file without a keg_only field says nothing about keg-only;
// explicit keg_only=false anywhere, or identity fields in either
// file that contradict name/version, are doubt and return false.
// Keg_Selection_State classifies selection evidence for a keg:
// Match (evidence proves this keg is the selection), Mismatch
// (inspection conclusively proves it is not), or Unknown
// (inspection failed, so neither is proven). Destructive recovery
// must distinguish Mismatch from Unknown: folding an inspection
// error into "not committed" authorizes deleting a completed
// replacement whose old backup is already gone.
Keg_Selection_State :: enum {
	Match,
	Mismatch,
	Unknown,
}

@(private)
keg_receipt_keg_only :: proc(keg, name, version: string) -> bool {
	return keg_receipt_keg_only_state(keg, name, version) == .Match
}

@(private)
keg_receipt_keg_only_state :: proc(keg, name, version: string) -> Keg_Selection_State {
	found_true := false
	inconclusive := false
	receipt_files := []string{"INSTALL_RECEIPT.json", "TAB_FORMULA.json"}
	for file in receipt_files {
		data, rerr := os.read_entire_file(fmt.tprintf("%s/%s", keg, file), context.temp_allocator)
		if rerr != nil {
			if rerr != .Not_Exist {
				// Present but unreadable: it might carry the
				// keg-only evidence (or a contradiction).
				inconclusive = true
			}
			continue
		}
		val, jerr := json.parse(data)
		delete(data, context.temp_allocator)
		if jerr != nil {
			inconclusive = true // torn/corrupt receipt: not proof either way
			continue
		}
		obj, is_obj := val.(json.Object)
		if !is_obj {
			json.destroy_value(val)
			inconclusive = true
			continue
		}
		// Identity fields, when present, must not contradict this
		// keg: a receipt copied from another formula or version is
		// not evidence for this one.
		contradiction := false
		if name_val, has_name := obj["name"]; has_name {
			receipt_name, is_str := name_val.(json.String)
			if !is_str || (string(receipt_name) != name &&
			   !strings.has_suffix(string(receipt_name), fmt.tprintf("/%s", name))) {
				contradiction = true
			}
		}
		if version_val, has_version := obj["version"]; has_version {
			receipt_version, is_str := version_val.(json.String)
			if !is_str || string(receipt_version) != version {
				contradiction = true
			}
		}
		if source_val, has_source := obj["source"]; has_source {
			if source, is_source := source_val.(json.Object); is_source {
				if versions_val, has_versions := source["versions"]; has_versions {
					if versions, is_versions := versions_val.(json.Object); is_versions {
						if stable_val, has_stable := versions["stable"]; has_stable {
							stable, is_str := stable_val.(json.String)
							if !is_str {
								contradiction = true
							} else {
								stable_str := string(stable)
								matches := stable_str == version
								if !matches {
									if rev_val, has_rev := versions["revision"]; has_rev {
										rev := 0
										rev_ok := false
										#partial switch rv in rev_val {
										case json.Integer:
											if rv > 0 {
												rev = int(rv)
												rev_ok = true
											}
										case json.Float:
											if rv > 0 && rv == f64(int(rv)) {
												rev = int(rv)
												rev_ok = true
											}
										}
										if rev_ok && fmt.tprintf("%s_%d", stable_str, rev) == version {
											matches = true
										}
									}
								}
								if !matches {
									contradiction = true
								}
							}
						}
					}
				}
			}
		}
		if keg_only_val, has_keg_only := obj["keg_only"]; has_keg_only {
			keg_only, is_bool := keg_only_val.(json.Boolean)
			if !is_bool || !bool(keg_only) {
				contradiction = true
			} else {
				found_true = true
			}
		}
		json.destroy_value(val)
		if contradiction {
			return .Mismatch
		}
	}
	if inconclusive {
		return .Unknown
	}
	return found_true ? .Match : .Mismatch
}

// keg_record_or_keg_only reports whether the selection evidence for
// name/version is a linked-keg record at that version, or — for a
// keg-only install, which has no record by design — a confirmed
// absent record plus a keg-only receipt for the keg. External or
// uninspectable records are never folded into absence.
@(private)
keg_record_or_keg_only :: proc(name, version, keg: string) -> bool {
	return keg_record_or_keg_only_state(name, version, keg) == .Match
}

// keg_record_or_keg_only_state is keg_record_or_keg_only with the
// inspection outcome preserved: an uninspectable record (or an
// unreadable keg-only receipt) is Unknown, never a Mismatch, so
// recovery retains the target instead of cleaning it up on a guess.
// A confirmed external (non-symlink) record is a Mismatch: it is
// conclusively neither a record at this version nor absent.
@(private)
keg_record_or_keg_only_state :: proc(name, version, keg: string) -> Keg_Selection_State {
	record_version, state := installer.linked_keg_record_state(name)
	switch state {
	case .Symlink:
		return record_version == version ? .Match : .Mismatch
	case .Absent:
		return keg_receipt_keg_only_state(keg, name, version)
	case .External:
		return .Mismatch
	case .Unknown:
		return .Unknown
	}
	return .Unknown
}

destroy_keg_repair_snapshots :: proc(snap: ^Keg_Repair_Snapshots, allocator := context.allocator) {
	if len(snap.old_linked_version) > 0 {
		delete(snap.old_linked_version, allocator)
	}
	if len(snap.old_prefix_opt_target) > 0 {
		delete(snap.old_prefix_opt_target, allocator)
	}
	if len(snap.old_hb_opt_target) > 0 {
		delete(snap.old_hb_opt_target, allocator)
	}
	snap^ = Keg_Repair_Snapshots{}
}

Parked_Keg_Restore :: enum {
	Restored,      // backup renamed back to orig_path, marker removed
	Restored_Marker_Pending, // restored, but marker removal failed; retry must remove it
	Discarded,     // discard-marked backup deleted (or already gone) and marker removed
	Occupied,      // orig_path was recreated by someone else; backup+marker retained
	Failed,        // rename failed; backup+marker retained
	Not_Owned,     // marker missing or owned by another attempt; untouched
	Stale_Cleaned, // owned marker but no backup (killed before the park
	               // rename); stale marker removed, nothing to restore
}

// restore_parked_keg renames a parked .ubrew_bak_<version> keg back to its
// original path, but only when this attempt owns the backup (marker PID
// match) AND the destination is still absent. The marker proves ownership
// of the backup, not of whatever now sits at orig_path: parked versions are
// never the install target, so an occupied destination was recreated by
// another installer while this attempt ran and must be preserved. On
// Occupied/Failed the backup and marker are retained and named in a warning
// so the parked keg is recoverable instead of silently deleted or orphaned.
// The rename itself is no-replace (renameat2/renameatx_np via platform),
// so a destination recreated after the exists-check is preserved too; the
// check is only an early exit for the common occupied case.
@(private)
discard_sync_dir_hook: proc(dir: string) -> os.Error

restore_parked_keg :: proc(bak_path, orig_path, marker_path, expected_pid: string, defer_discard_marker := false) -> Parked_Keg_Restore {
	data, merr := os.read_entire_file(marker_path, context.allocator)
	if merr != nil {
		if merr == .Not_Exist {
			return .Not_Owned
		}
		// The marker exists but cannot be read: ownership is unproven.
		// Report failure so recovery is retained and retried instead of
		// treating the backup as foreign and leaving the keg parked.
		fmt.eprintf("Warning: could not read ownership marker %s: %v\n", marker_path, merr)
		return .Failed
	}
	marker_text := string(data)
	owned := installer.marker_owner_pid(marker_text) == expected_pid
	is_discard := installer.marker_is_discard(marker_text)
	delete(data, context.allocator)
	if !owned {
		return .Not_Owned
	}
	if is_discard {
		// Re-confirm the discard marker's directory entry is durable before
		// deleting any files: write_file_atomic_sync may have renamed the
		// marker over the old one and then failed its directory fsync.
		marker_dir, _ := installer.claim_destination_dir(marker_path)
		sync_err: os.Error
		if discard_sync_dir_hook != nil {
			sync_err = discard_sync_dir_hook(marker_dir)
		} else {
			sync_err = installer.sync_claim_dir(marker_dir)
		}
		if sync_err != nil && !installer.claim_sync_unsupported(sync_err) {
			fmt.eprintf("Warning: could not sync discard marker directory %s: %v; backup and marker retained for retry\n", marker_dir, sync_err)
			return .Failed
		}
		// Commit already persisted before deletion began: finish removing
		// the backup (if still present) and marker, and never restore its
		// potentially partial contents over a committed install.
		if bak_fi, bak_err := os.lstat(bak_path, context.temp_allocator); bak_err != nil {
			if bak_err != .Not_Exist {
				fmt.eprintf("Warning: could not inspect discard-marked backup %s: %v; marker retained for retry\n", bak_path, bak_err)
				return .Failed
			}
		} else {
			os.file_info_delete(bak_fi, context.temp_allocator)
			if rerr := os.remove_all(bak_path); rerr != nil {
				fmt.eprintf("Warning: failed to finish removing discard-marked backup %s: %v; marker retained for retry\n", bak_path, rerr)
				return .Failed
			}
		}
		if !defer_discard_marker {
			if merr := os.remove(marker_path); merr != nil && merr != .Not_Exist {
				fmt.eprintf("Warning: removed discard-marked backup %s but could not remove marker %s: %v\n", bak_path, marker_path, merr)
				return .Failed
			}
		}
		return .Discarded
	}
	// Error-bearing backup inspection: os.exists folds inspection
	// errors into absence, and removing the marker on a transient
	// I/O error would orphan the still-parked backup (later recovery
	// would see .Not_Owned). Only confirmed absence is stale.
	if bak_fi, bak_err := os.lstat(bak_path, context.temp_allocator); bak_err != nil {
		if bak_err != .Not_Exist {
			fmt.eprintf("Warning: could not inspect parked backup %s: %v; marker retained for retry\n", bak_path, bak_err)
			return .Failed
		}
		// Marker is written before the park rename; a kill in between
		// leaves no backup and orig_path was never moved. Remove the
		// stale marker instead of failing recovery forever.
		if rerr := os.remove(marker_path); rerr != nil {
			fmt.eprintf("Warning: could not remove stale backup marker %s: %v\n", marker_path, rerr)
			return .Failed // marker kept; the retry removes it
		}
		return .Stale_Cleaned
	} else {
		os.file_info_delete(bak_fi, context.temp_allocator)
	}
	if fi, lerr := os.lstat(orig_path, context.temp_allocator); lerr == nil {
		os.file_info_delete(fi, context.temp_allocator)
		fmt.eprintf(
			"Warning: %s was recreated during install; keeping parked keg at %s instead of overwriting it\n",
			orig_path,
			bak_path,
		)
		return .Occupied
	} else if lerr != .Not_Exist {
		// Destination state unknown: do not rename into it.
		fmt.eprintf("Warning: could not inspect restore destination %s: %v; backup retained for retry\n", orig_path, lerr)
		return .Failed
	}
	switch platform.rename_no_replace(bak_path, orig_path) {
	case .Ok:
		// restored below
	case .Exists:
		fmt.eprintf(
			"Warning: %s was recreated during install; keeping parked keg at %s instead of overwriting it\n",
			orig_path,
			bak_path,
		)
		return .Occupied
	case .Unsupported:
		// No atomic no-replace primitive on this OS/filesystem: plain
		// rename could replace a destination recreated after the
		// exists-check (rename(2) replaces an empty directory). Retain
		// the backup and marker so recovery can retry instead of
		// reporting a restoration that may have clobbered a racer.
		fmt.eprintf("Warning: cannot safely restore backup keg %s -> %s without an atomic no-replace rename; backup retained at %s\n", bak_path, orig_path, bak_path)
		return .Failed
	case .Failed:
		fmt.eprintf("Warning: failed to restore backup keg %s -> %s\n", bak_path, orig_path)
		return .Failed
	}
	if rerr := os.remove(marker_path); rerr != nil {
		fmt.eprintf("Warning: restored %s but could not remove backup marker %s: %v\n", orig_path, marker_path, rerr)
		return .Restored_Marker_Pending
	}
	return .Restored
}

@(private)
raw_target_version :: proc(target: string) -> string {
	trimmed := strings.trim_right(target, "/")
	if idx := strings.last_index_byte(trimmed, '/'); idx >= 0 {
		return trimmed[idx + 1:]
	}
	return trimmed
}

// restore_opt_snapshot restores one opt symlink independently. It only acts
// when the link is absent. A link still pointing at the failed keg is left
// untouched because unlink-then-create cannot safely guard against a
// concurrent replacement. The raw pre-install target spelling is
// preserved; a snapshot whose target no longer exists is skipped. A failed-keg
// symlink is left in place rather than risking removal of a racing replacement.
// Returns false only on a retryable I/O failure (inspection, mkdir/symlink); deliberate
// preservation of external state returns true.
@(private)
restore_opt_snapshot :: proc(
	opt_dir, name, snapshot_target, failed_keg_path: string,
	allow_absent := false,
) -> bool {
	link_path := fmt.tprintf("%s/%s", opt_dir, name)
	_, lerr := os.read_link(link_path, context.temp_allocator)
	absent := false
	if lerr != nil {
		// Distinguish confirmed absence from an inspection failure:
		// treating the latter as absent (or as external state) would
		// report success and let recovery consume its payload without
		// restoring the link. A confirmed non-symlink entry is
		// external state and is preserved.
		if fi, ferr := os.lstat(link_path, context.temp_allocator); ferr == nil {
			is_symlink := fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
			if !is_symlink {
				return true // non-symlink entry: external state
			}
			fmt.eprintf("Warning: could not read opt link %s: %v; link recovery remains pending\n", link_path, lerr)
			return false
		} else if ferr == .Not_Exist {
			absent = true
		} else {
			fmt.eprintf("Warning: could not inspect opt link %s: %v; link recovery remains pending\n", link_path, ferr)
			return false
		}
	}
	if absent {
		if !allow_absent {
			return true // external unlink or never-created link
		}
		// A removal without a known owner cannot be distinguished from a
		// concurrent unlink, so preserve it rather than recreate the link.
		if len(snapshot_target) == 0 {
			return true
		}
		abs := installer.resolve_link_absolute(link_path, snapshot_target)
		// Only a confirmed-missing snapshot target is a deliberate
		// skip; an inspection error keeps recovery pending so the
		// payload is retained for retry.
		if target_fi, terr := os.stat(abs, context.temp_allocator); terr != nil {
			if terr == .Not_Exist {
				return true
			}
			fmt.eprintf("Warning: could not inspect opt target %s: %v; link recovery remains pending\n", abs, terr)
			return false
		} else {
			os.file_info_delete(target_fi, context.temp_allocator)
		}
		if merr := os.make_directory_all(opt_dir, os.perm(0o755)); merr != nil && merr != .Exist {
			fmt.eprintf("Warning: failed to create opt dir %s: %v\n", opt_dir, merr)
			return false
		}
		// symlink fails with Exist if another process selects a target first.
		if serr := os.symlink(snapshot_target, link_path); serr != nil && serr != .Exist {
			fmt.eprintf("Warning: failed to restore opt link %s -> %s: %v\n", link_path, snapshot_target, serr)
			return false
		}
		return true
	}
	// Present (valid, externally changed, or pointing at the failed keg):
	// never replace an existing link.
	return true
}

// linked_record_repair_allowed reports whether the linked-keg record still
// points at a state this repair owns: absent, the failed version, or the
// pre-install linked version. Anything else is an external selection made
// after the snapshot and must be preserved.
@(private)
linked_record_repair_allowed :: proc(cur_linked, failed_version, old_linked_version: string) -> bool {
	if len(cur_linked) == 0 {
		return true
	}
	if len(failed_version) > 0 && cur_linked == failed_version {
		return true
	}
	return len(old_linked_version) > 0 && cur_linked == old_linked_version
}

// linked_record_repair_check classifies the current record for a
// repair mutation: allowed only for a confirmed absent record or a
// readable symlink at a state this repair owns. A non-symlink record
// is external state to preserve; an uninspectable record is unknown
// and must keep recovery pending rather than read as absent.
@(private)
linked_record_repair_check :: proc(name, failed_version, old_linked_version: string) -> (allowed: bool, unknown: bool) {
	cur_linked, state := installer.linked_keg_record_state(name)
	switch state {
	case .Unknown:
		return false, true
	case .External:
		return false, false
	case .Absent, .Symlink:
		return linked_record_repair_allowed(cur_linked, failed_version, old_linked_version), false
	}
	return false, true
}

// staging_restore_selected reports whether the snapshot proves a
// keg was selected before the failed attempt, so its staging-bin
// links existed and repair may recreate them: a linked-keg record,
// or an opt link (keg-only installs create staging and opt links
// despite having no record). A previously unlinked formula has
// neither — unlink removes record, opt links, and staging links —
// yet still has an old keg (snap.old_version, the latest keg
// regardless of selection); recreating staging links from that
// fallback alone would reverse the unlink, including for a
// keg-only formula. Pure, so tests can pin the unlinked case.
@(private)
staging_restore_selected :: proc(snap: Keg_Repair_Snapshots) -> bool {
	return len(snap.old_linked_version) > 0 ||
		len(snap.old_prefix_opt_target) > 0 ||
		len(snap.old_hb_opt_target) > 0
}

// repair_prefix_links_after_failure restores the previous link selection
// after a failed install. Opt links are restored independently from the
// linked-keg record. Shared-prefix and staging-bin links are only rewritten
// when the linked record did not change externally; the old linked keg's
// files are relinked only when that keg still exists.
//
// Returns false when a retryable I/O failure left restoration incomplete
// (opt link, keg links, linked record, or staging bin could not be written):
// callers retaining deferred recovery must keep the payload so a later
// attempt finishes the repair. Deliberate preservation of external state
// (a third-version selection, an existing link, a missing snapshot target)
// is not a failure and returns true.
repair_prefix_links_after_failure :: proc(snap: Keg_Repair_Snapshots) -> bool {
	complete := true
	if len(snap.name) == 0 {
		return complete
	}
	if snap.inspection_failed {
		// The snapshot never captured the full pre-install
		// selection; replaying it could remove a linked record or
		// skip restoring an opt link whose prior target is unknown.
		// Stay pending so recovery evidence is retained instead of
		// reporting a rollback that discarded the selection.
		fmt.eprintf("Warning: link repair snapshot for %s is incomplete (inspection failed); recovery remains pending\n", snap.name)
		return false
	}
	if cur_gen, gen_ok := read_selection_generation(installer.UBREW_ROOT, snap.name); !gen_ok {
		// Cannot tell whether the selection changed after the
		// snapshot; stay pending rather than replay over a
		// possible intervening unlink.
		fmt.eprintf("Warning: could not inspect selection generation for %s; link recovery remains pending\n", snap.name)
		return false
	} else if cur_gen != snap.selection_generation {
		// A standalone link/unlink changed the selection after
		// this snapshot (e.g. the user unlinked the formula
		// while deferred recovery was pending). That newer
		// selection wins: recreating the snapshot's opt links
		// or linked record would reverse it. Deliberate
		// preservation, not a failure.
		fmt.eprintf("Warning: link selection for %s changed after the repair snapshot; skipping snapshot replay\n", snap.name)
		return true
	}
	failed_keg_path := ""
	if len(snap.failed_version) > 0 {
		failed_keg_path = fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, snap.name, snap.failed_version)
	}

	complete = restore_opt_snapshot(
		fmt.tprintf("%s/opt", installer.PREFIX),
		snap.name,
		snap.old_prefix_opt_target,
		failed_keg_path,
		len(snap.old_prefix_opt_target) > 0,
	) && complete
	if installer.HOMEBREW_PREFIX != installer.PREFIX {
		complete = restore_opt_snapshot(
			fmt.tprintf("%s/opt", installer.HOMEBREW_PREFIX),
			snap.name,
			snap.old_hb_opt_target,
			failed_keg_path,
			len(snap.old_hb_opt_target) > 0,
		) && complete
	}

	if allowed, unknown := linked_record_repair_check(snap.name, snap.failed_version, snap.old_linked_version); !allowed {
		if unknown {
			fmt.eprintf("Warning: could not inspect linked record for %s; link recovery remains pending\n", snap.name)
			return false
		}
		return complete // record now points at a third version: external selection
	}

	cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, snap.name)
	formula_dir := fmt.tprintf("%s/%s/", installer.CELLAR_DIR, snap.name)

	old_linked_keg_exists := false
	old_linked_unknown := false
	if len(snap.old_linked_version) > 0 {
		old_linked_path := fmt.tprintf("%s/%s", cellar_dir, snap.old_linked_version)
		// os.is_dir folds every stat error into "absent": a keg that
		// exists but cannot be stat'd (rack search permission, I/O
		// error) would lose its linked record and consume recovery.
		// Only Not_Exist (or a non-directory) is absence; anything
		// else is unknown: keep the record, retain recovery.
		old_linked_fi, old_linked_err := os.stat(old_linked_path, context.temp_allocator)
		if old_linked_err == nil {
			defer os.file_info_delete(old_linked_fi, context.temp_allocator)
		}
		if old_linked_err != nil && old_linked_err != .Not_Exist {
			fmt.eprintf("Warning: could not stat old linked keg %s: %v\n", old_linked_path, old_linked_err)
			old_linked_unknown = true
			complete = false
		} else if old_linked_err == nil && old_linked_fi.type == .Directory {
			old_linked_keg_exists = true
			linked_cnt, deleted_cnt, failed, conflicts := 0, 0, 0, 0
			// Scope replacement to the failed keg: a concurrent process
			// may have re-selected another version after the snapshot,
			// and its links must survive this repair.
			repair_scope := ""
			if len(failed_keg_path) > 0 {
				repair_scope = fmt.tprintf("%s/", failed_keg_path)
			}
			installer.link_keg_files(
				old_linked_path,
				installer.HOMEBREW_PREFIX,
				formula_dir,
				false,
				false,
				&linked_cnt,
				&deleted_cnt,
				&failed,
				repair_scope,
				&conflicts,
			)
			// Conflicts are deliberately preserved foreign files, the
			// same state a normal install accepts as a warning; only
			// real I/O failures keep recovery pending.
			if failed > conflicts {
				complete = false
			}
			// Recheck immediately before mutating: link_keg_files above is
			// a long window in which a concurrent install/link (or brew,
			// sharing the prefix) may have selected a third version.
			// Preserve that selection instead of overwriting it.
			if allowed, unknown := linked_record_repair_check(snap.name, snap.failed_version, snap.old_linked_version); allowed {
				if !installer.write_linked_keg_record(snap.name, snap.old_linked_version) {
					complete = false
				}
			} else if unknown {
				fmt.eprintf("Warning: could not inspect linked record for %s; link recovery remains pending\n", snap.name)
				complete = false
			}
		}
	}

	if !old_linked_keg_exists && !old_linked_unknown {
		// Same recheck before removal: only drop a record that still
		// points at the failed/old version (or is already absent).
		if allowed, unknown := linked_record_repair_check(snap.name, snap.failed_version, snap.old_linked_version); allowed {
			if !installer.remove_linked_keg_record(snap.name) {
				complete = false
			}
		} else if unknown {
			fmt.eprintf("Warning: could not inspect linked record for %s; link recovery remains pending\n", snap.name)
			complete = false
		}
	}

	restore_ver := snap.old_linked_version
	if len(restore_ver) == 0 {
		if len(snap.old_prefix_opt_target) > 0 {
			restore_ver = raw_target_version(snap.old_prefix_opt_target)
		} else if len(snap.old_hb_opt_target) > 0 {
			restore_ver = raw_target_version(snap.old_hb_opt_target)
		} else {
			restore_ver = snap.old_version
		}
	}
	if len(restore_ver) > 0 && staging_restore_selected(snap) {
		old_keg_path := fmt.tprintf("%s/%s", cellar_dir, restore_ver)
		// Error-bearing inspection, as above: os.is_dir folds stat
		// errors into absence, which would skip staging restoration
		// and still report complete, consuming the recovery payload.
		old_keg_is_dir := false
		if keg_fi, keg_err := os.stat(old_keg_path, context.temp_allocator); keg_err == nil {
			old_keg_is_dir = keg_fi.type == .Directory
			os.file_info_delete(keg_fi, context.temp_allocator)
		} else if keg_err != .Not_Exist {
			fmt.eprintf("Warning: could not stat old keg %s: %v; staging recovery remains pending\n", old_keg_path, keg_err)
			complete = false
		}
		if old_keg_is_dir {
			bin_dir := fmt.tprintf("%s/bin", installer.PREFIX)
			if merr := os.make_directory_all(bin_dir, os.perm(0o755)); merr != nil && merr != .Exist {
				fmt.eprintf("Warning: failed to create staging bin dir %s: %v\n", bin_dir, merr)
				complete = false
			} else {
				// Repair only missing destinations; never replace a binary or
				// link selected by another formula or process.
				if infos, rerr := os.read_directory_by_path(fmt.tprintf("%s/bin", old_keg_path), -1, context.allocator); rerr == nil {
					defer os.file_info_slice_delete(infos, context.allocator)
					for info in infos {
						if info.type != .Regular && info.type != .Symlink do continue
						dst := fmt.tprintf("%s/%s", bin_dir, info.name)
						if os.exists(dst) do continue
						if serr := os.symlink(info.fullpath, dst); serr != nil && serr != .Exist {
							fmt.eprintf("Warning: failed to restore staging bin link %s: %v\n", dst, serr)
							complete = false
						}
					}
				} else if rerr != .Not_Exist {
					// A keg with no bin/ dir (library-only) has nothing
					// to stage; only real read failures stay pending.
					complete = false
				}
			}
		}
	}
	return complete
}
