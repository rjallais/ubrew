// Shared post-failure link repair for the in-process kernel and the TINA
// parent supervisor. The snapshot is taken before any install mutation so
// rollback can restore the previous opt selection, linked-keg record, and
// shared/staging links even when the failed attempt never wrote them.

package main

import "core:fmt"
import "core:os"
import "core:strings"
import "installer"

Keg_Repair_Snapshots :: struct {
	name:                 string,
	failed_version:       string,
	old_linked_version:   string,
	old_prefix_opt_target: string,
	old_hb_opt_target:    string,
	old_version:          string,
}

@(private)
read_raw_link_target :: proc(link_path: string, allocator := context.allocator) -> string {
	target, lerr := os.read_link(link_path, allocator)
	if lerr != nil {
		return ""
	}
	return target
}

snapshot_keg_repair :: proc(
	name, failed_version, old_version: string,
	allocator := context.allocator,
) -> Keg_Repair_Snapshots {
	snap := Keg_Repair_Snapshots{
		name           = name,
		failed_version = failed_version,
		old_version    = old_version,
	}
	if lv := installer.linked_keg_record_version(name); len(lv) > 0 {
		snap.old_linked_version = strings.clone(lv, allocator)
	}
	prefix_opt := fmt.tprintf("%s/opt/%s", installer.PREFIX, name)
	snap.old_prefix_opt_target = read_raw_link_target(prefix_opt, allocator)
	hb_opt := fmt.tprintf("%s/opt/%s", installer.HOMEBREW_PREFIX, name)
	snap.old_hb_opt_target = read_raw_link_target(hb_opt, allocator)
	return snap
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
@(private)
restore_opt_snapshot :: proc(
	opt_dir, name, snapshot_target, failed_keg_path: string,
	allow_absent := false,
) {
	link_path := fmt.tprintf("%s/%s", opt_dir, name)
	_, lerr := os.read_link(link_path, context.temp_allocator)
	absent := false
	if lerr != nil {
		if os.exists(link_path) {
			return // non-symlink entry: external state
		}
		absent = true
	}
	if absent {
		if !allow_absent {
			return // external unlink or never-created link
		}
		// A removal without a known owner cannot be distinguished from a
		// concurrent unlink, so preserve it rather than recreate the link.
		if len(snapshot_target) == 0 {
			return
		}
		abs := installer.resolve_link_absolute(link_path, snapshot_target)
		if !os.exists(abs) {
			return
		}
		tmp_link := fmt.tprintf("%s/.ubrew-restore-%s", opt_dir, name)
		_ = os.remove(tmp_link)
		if serr := os.symlink(snapshot_target, tmp_link); serr != nil {
			fmt.eprintf("Warning: failed to restore opt link %s -> %s: %v\n", link_path, snapshot_target, serr)
			return
		}
		if rerr := os.rename(tmp_link, link_path); rerr != nil {
			_ = os.remove(tmp_link)
			fmt.eprintf("Warning: failed to restore opt link %s -> %s: %v\n", link_path, snapshot_target, rerr)
		}
		return
	}
	if !absent {
		if len(failed_keg_path) == 0 || !installer.link_points_to_keg(link_path, failed_keg_path) {
			return // still valid or externally changed
		}
		return // do not replace an existing link, even if it points at the failed keg
	}

	snapshot_valid := false
	if len(snapshot_target) > 0 {
		abs := installer.resolve_link_absolute(link_path, snapshot_target)
		snapshot_valid = os.exists(abs)
	}
	if snapshot_valid {
		if merr := os.make_directory_all(opt_dir, os.perm(0o755)); merr != nil && merr != .Exist {
			fmt.eprintf("Warning: failed to create opt dir %s: %v\n", opt_dir, merr)
			return
		}
		if serr := os.symlink(snapshot_target, link_path); serr != nil {
			fmt.eprintf("Warning: failed to restore opt link %s -> %s: %v\n", link_path, snapshot_target, serr)
		}
		return
	}
}

// repair_prefix_links_after_failure restores the previous link selection
// after a failed install. Opt links are restored independently from the
// linked-keg record. Shared-prefix and staging-bin links are only rewritten
// when the linked record did not change externally; the old linked keg's
// files are relinked only when that keg still exists.
repair_prefix_links_after_failure :: proc(snap: Keg_Repair_Snapshots) {
	if len(snap.name) == 0 {
		return
	}
	failed_keg_path := ""
	if len(snap.failed_version) > 0 {
		failed_keg_path = fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, snap.name, snap.failed_version)
	}

	restore_opt_snapshot(
		fmt.tprintf("%s/opt", installer.PREFIX),
		snap.name,
		snap.old_prefix_opt_target,
		failed_keg_path,
		len(snap.old_prefix_opt_target) > 0,
	)
	if installer.HOMEBREW_PREFIX != installer.PREFIX {
		restore_opt_snapshot(
			fmt.tprintf("%s/opt", installer.HOMEBREW_PREFIX),
			snap.name,
			snap.old_hb_opt_target,
			failed_keg_path,
			len(snap.old_hb_opt_target) > 0,
		)
	}

	cur_linked := installer.linked_keg_record_version(snap.name)
	is_failed_linked := len(snap.failed_version) > 0 && cur_linked == snap.failed_version
	is_old_linked := len(snap.old_linked_version) > 0 && cur_linked == snap.old_linked_version
	changed_externally := len(cur_linked) > 0 && !is_failed_linked && !is_old_linked
	if changed_externally {
		return
	}

	cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, snap.name)
	formula_dir := fmt.tprintf("%s/%s/", installer.CELLAR_DIR, snap.name)

	old_linked_keg_exists := false
	if len(snap.old_linked_version) > 0 {
		old_linked_path := fmt.tprintf("%s/%s", cellar_dir, snap.old_linked_version)
		if os.is_dir(old_linked_path) {
			old_linked_keg_exists = true
			linked_cnt, deleted_cnt, failed := 0, 0, 0
			installer.link_keg_files(
				old_linked_path,
				installer.HOMEBREW_PREFIX,
				formula_dir,
				false,
				false,
				&linked_cnt,
				&deleted_cnt,
				&failed,
			)
			_ = installer.write_linked_keg_record(snap.name, snap.old_linked_version)
		}
	}

	if !old_linked_keg_exists {
		if len(cur_linked) == 0 || is_failed_linked || is_old_linked {
			installer.remove_linked_keg_record(snap.name)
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
	if len(restore_ver) > 0 {
		old_keg_path := fmt.tprintf("%s/%s", cellar_dir, restore_ver)
		if os.is_dir(old_keg_path) {
			bin_dir := fmt.tprintf("%s/bin", installer.PREFIX)
			if merr := os.make_directory_all(bin_dir, os.perm(0o755)); merr != nil && merr != .Exist {
				fmt.eprintf("Warning: failed to create staging bin dir %s: %v\n", bin_dir, merr)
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
						}
					}
				}
			}
		}
	}
}
