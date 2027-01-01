package history

import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "../platform"

// Runtime history path. Re-bound by init_paths() after platform.init_paths().
HISTORY_FILE: string = "/opt/ubrew/db/history.json"

init_paths :: proc() {
	root := platform.get_ubrew_root()
	HISTORY_FILE = fmt.aprintf("%s/db/history.json", root)
}

Action :: enum {
	Install,
	Upgrade,
	Downgrade,
	Reinstall,
	Uninstall,
}

action_strings :: [Action]string {
	.Install =    "install",
	.Upgrade =    "upgrade",
	.Downgrade =  "downgrade",
	.Reinstall =  "reinstall",
	.Uninstall =  "uninstall",
}

action_string :: proc(a: Action) -> string {
	s := action_strings
	return s[a]
}

NO_FROM_VERSION :: ""
NO_FROM_REVISION :: -1

Entry :: struct {
	version:       string,
	revision:      int,
	action:        string,
	timestamp:     string,
	from_version:  string,
	from_revision: int,
	// event_id identifies one deferred-history submission attempt
	// (see submit_pending_deferred_history): recording the same
	// event_id twice is a no-op, so an acknowledgement write that
	// fails after the event saved cannot duplicate it on retry.
	// Empty for ordinary events; absent in older history files.
	event_id:      string,
}

has_from_version :: proc(e: Entry) -> bool {
	return len(e.from_version) > 0
}

has_from_revision :: proc(e: Entry) -> bool {
	return e.from_revision != NO_FROM_REVISION
}

iso8601_now :: proc() -> string {
	t := time.now()
	year, month, day := time.date(t)
	hour, minute, second := time.clock(t)
	return fmt.tprintf("%04d-%02d-%02dT%02d:%02d:%02dZ",
		year, int(month), day, hour, minute, second)
}

json_escape :: proc(b: ^strings.Builder, s: string) {
	for c in s {
		switch c {
		case '"':  strings.write_string(b, "\\\"")
		case '\\': strings.write_string(b, "\\\\")
		case '\n': strings.write_string(b, "\\n")
		case '\r': strings.write_string(b, "\\r")
		case '\t': strings.write_string(b, "\\t")
		case '\b': strings.write_string(b, "\\b")
		case '\f': strings.write_string(b, "\\f")
		case:
			// Remaining C0 controls (U+0000-U+001F) have no
			// short escape; JSON forbids them raw, so emit
			// \u00XX or the saved document is unparseable
			// and load_checked refuses the whole history.
			if c < 0x20 {
				fmt.sbprintf(b, "\\u%04x", int(c))
			} else {
				strings.write_rune(b, c)
			}
		}
	}
}

write_entry_json :: proc(b: ^strings.Builder, e: Entry) {
	strings.write_string(b, "{\"version\":\"")
	json_escape(b, e.version)
	strings.write_string(b, "\",\"revision\":")
	fmt.sbprintf(b, "%d", e.revision)
	strings.write_string(b, ",\"action\":\"")
	json_escape(b, e.action)
	strings.write_string(b, "\",\"timestamp\":\"")
	json_escape(b, e.timestamp)
	strings.write_string(b, "\"")
	if has_from_version(e) {
		strings.write_string(b, ",\"from_version\":\"")
		json_escape(b, e.from_version)
		strings.write_rune(b, '"')
	}
	if has_from_revision(e) {
		strings.write_string(b, ",\"from_revision\":")
		fmt.sbprintf(b, "%d", e.from_revision)
	}
	if len(e.event_id) > 0 {
		strings.write_string(b, ",\"event_id\":\"")
		json_escape(b, e.event_id)
		strings.write_rune(b, '"')
	}
	strings.write_rune(b, '}')
}

// revision_value parses a revision field: a JSON integer, or a
// float with an exact integral value in int range (some writers
// emit 2.0). A non-integral float is malformed: truncating it
// would silently rewrite the stored revision on the next save,
// so it reports ok=false and load_checked refuses the document.
@(private)
revision_value :: proc(v: json.Value) -> (int, bool) {
	if n, ok := v.(json.Integer); ok {
		return int(n), true
	}
	if f, ok := v.(json.Float); ok {
		// Bounds first: converting an out-of-range float to int
		// is undefined, and NaN fails both comparisons.
		if f >= -9.223372036854776e18 && f < 9.223372036854776e18 {
			n := int(f)
			if f64(n) == f {
				return n, true
			}
		}
	}
	return 0, false
}

// load is the read-only display form: any failure yields whatever
// could be read (usually empty). Writers must use load_checked:
// saving the empty result of a failed load would atomically replace
// an unreadable or corrupt history.json and erase every earlier
// entry and event_id.
load :: proc(allocator := context.allocator) -> (names: [dynamic]string, entries_map: map[string][dynamic]Entry) {
	names, entries_map, _ = load_checked(allocator)
	return names, entries_map
}

// load_checked distinguishes a missing (or empty) history file —
// legitimately empty history — from a read failure, unparseable
// JSON, or a structurally invalid document, which report ok=false.
// The collections are still returned (partial where parsing got
// that far) for display, but a writer must not save them back over
// the file it could not faithfully read.
load_checked :: proc(allocator := context.allocator) -> (names: [dynamic]string, entries_map: map[string][dynamic]Entry, ok: bool) {
	names = make([dynamic]string, allocator)
	entries_map = make(map[string][dynamic]Entry, allocator)

	data, rerr := os.read_entire_file(HISTORY_FILE, allocator)
	if rerr != nil {
		return names, entries_map, rerr == .Not_Exist
	}
	defer delete(data, allocator)

	content := strings.trim_space(string(data))
	if len(content) == 0 { return names, entries_map, true }

	val, perr := json.parse(data)
	if perr != nil {
		fmt.printf("Warning: failed to parse history.json: %v\n", perr)
		return names, entries_map, false
	}
	defer json.destroy_value(val)

	root, is_obj := val.(json.Object)
	if !is_obj { return names, entries_map, false }

	pkgs_val, has_pkgs := root["packages"]
	if !has_pkgs { return names, entries_map, false }
	pkgs_obj, is_obj2 := pkgs_val.(json.Object)
	if !is_obj2 { return names, entries_map, false }

	ok = true

	for pkg_name, pkg_val in pkgs_obj {
		pkg_arr, is_arr := pkg_val.(json.Array)
		if !is_arr { ok = false; continue }
		entries := make([dynamic]Entry, allocator)
		for item in pkg_arr {
			item_obj, is_obj3 := item.(json.Object)
			if !is_obj3 { ok = false; continue }
			e := Entry{from_revision = NO_FROM_REVISION}
			if v, has := item_obj["version"]; has {
				if s, ok2 := v.(json.String); ok2 { e.version = strings.clone(string(s), allocator) } else { ok = false }
			}
			if v, has := item_obj["revision"]; has {
				if n, ok2 := revision_value(v); ok2 { e.revision = n } else { ok = false }
			}
			if v, has := item_obj["action"]; has {
				if s, ok2 := v.(json.String); ok2 { e.action = strings.clone(string(s), allocator) } else { ok = false }
			}
			if v, has := item_obj["timestamp"]; has {
				if s, ok2 := v.(json.String); ok2 { e.timestamp = strings.clone(string(s), allocator) } else { ok = false }
			}
			if v, has := item_obj["from_version"]; has {
				if s, ok2 := v.(json.String); ok2 { e.from_version = strings.clone(string(s), allocator) } else { ok = false }
			}
			if v, has := item_obj["from_revision"]; has {
				if n, ok2 := revision_value(v); ok2 { e.from_revision = n } else { ok = false }
			}
			if v, has := item_obj["event_id"]; has {
				if s, ok2 := v.(json.String); ok2 { e.event_id = strings.clone(string(s), allocator) } else { ok = false }
			}
			append(&entries, e)
		}
		cloned_name := strings.clone(pkg_name, allocator)
		entries_map[cloned_name] = entries
		append(&names, cloned_name)
	}
	return names, entries_map, ok
}

save :: proc(names: [dynamic]string, entries_map: map[string][dynamic]Entry) -> bool {
	b, berr := strings.builder_make(context.allocator)
	if berr != nil {
		fmt.printf("Warning: failed to create string builder for history: %v\n", berr)
		return false
	}
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "{\"packages\":{")

	first_pkg := true
	for name in names {
		entries, ok := entries_map[name]
		if !ok { continue }

		if !first_pkg {
			strings.write_rune(&b, ',')
		}
		first_pkg = false

		strings.write_rune(&b, '"')
		json_escape(&b, name)
		strings.write_string(&b, "\":[")

		first_entry := true
		for e in entries {
			if !first_entry {
				strings.write_rune(&b, ',')
			}
			first_entry = false
			write_entry_json(&b, e)
		}

		strings.write_rune(&b, ']')
	}

	strings.write_string(&b, "}}\n")

	dir := os.dir(HISTORY_FILE)
	os.make_directory_all(dir, os.perm(0o755))

	output := strings.to_string(b)
	// Atomic replace via a unique sibling temp file, renamed over
	// HISTORY_FILE while the caller's lock is held: an in-place
	// truncating write killed mid-write (e.g. a supervised child's
	// deadline SIGKILL) would leave history.json empty or partial,
	// and load would drop every earlier entry and event_id. The
	// temp name is unique per process and save (pid + atomic
	// sequence) so concurrent savers never share a temp file; a
	// killed writer leaves at most a stale temp sibling, never a
	// torn HISTORY_FILE.
	// Preserve an existing HISTORY_FILE's mode: the rename makes
	// the temp file's permissions govern, so a hand-restricted
	// 0600 history would otherwise widen to the default 0644
	// (before umask) after the next save. A new file keeps the
	// previous write_entire_file default of 0644 (before umask),
	// not Permissions_Default_File's 0666: with a permissive
	// umask the broader mode would make a newly created history
	// group- or world-writable.
	perm := os.perm(0o644)
	existing_mode: os.Permissions
	has_existing_mode := false
	if fi, serr := os.stat(HISTORY_FILE, context.temp_allocator); serr == nil {
		existing_mode = fi.mode
		has_existing_mode = true
		perm = fi.mode
		os.file_info_delete(fi, context.temp_allocator)
	}
	// Create the temp file exclusively (O_CREAT|O_EXCL): a stale
	// sibling from a killed save can collide with this name after
	// a restart reuses the PID and sequence, and a truncating open
	// would write the new history under the stale file's possibly
	// broader mode until a later chmod. On collision, retry with
	// the next sequence name, leaving the stale file untouched.
	tmp_path: string
	tmp_file: ^os.File
	for attempt := 0; attempt < 128; attempt += 1 {
		seq := intrinsics.atomic_add(&save_tmp_counter, i64(1))
		candidate := fmt.tprintf("%s.tmp-%d-%d", HISTORY_FILE, os.get_pid(), seq)
		f, oerr := os.open(candidate, os.O_WRONLY | os.O_CREATE | os.O_EXCL, perm)
		if oerr == nil {
			tmp_path = candidate
			tmp_file = f
			break
		}
		if oerr != .Exist {
			fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, oerr)
			return false
		}
	}
	if tmp_file == nil {
		fmt.printf("Warning: failed to write history to %s: no free temporary file name\n", HISTORY_FILE)
		return false
	}
	// Establish the intended permissions before writing any
	// content: creation mode is still subject to umask, so fchmod
	// the exclusively created file to the exact existing mode
	// first. (A new history keeps its 0644-before-umask creation
	// mode, as before.) fchmod on the open descriptor, not the
	// path, so the mode lands on the file just created.
	if has_existing_mode {
		// Map flag by flag: posix.mode_t's backing integer is
		// 16-bit on Darwin and 32-bit on Linux, so a transmute
		// through u32 does not compile on macOS.
		mode: posix.mode_t
		if .Read_User in existing_mode { mode += {.IRUSR} }
		if .Write_User in existing_mode { mode += {.IWUSR} }
		if .Execute_User in existing_mode { mode += {.IXUSR} }
		if .Read_Group in existing_mode { mode += {.IRGRP} }
		if .Write_Group in existing_mode { mode += {.IWGRP} }
		if .Execute_Group in existing_mode { mode += {.IXGRP} }
		if .Read_Other in existing_mode { mode += {.IROTH} }
		if .Write_Other in existing_mode { mode += {.IWOTH} }
		if .Execute_Other in existing_mode { mode += {.IXOTH} }
		if posix.fchmod(posix.FD(os.fd(tmp_file)), mode) != .OK {
			_ = os.close(tmp_file)
			_ = os.remove(tmp_path)
			fmt.printf("Warning: failed to preserve history file mode for %s\n", HISTORY_FILE)
			return false
		}
	}
	remaining := transmute([]u8)output
	for len(remaining) > 0 {
		n, werr := os.write(tmp_file, remaining)
		if werr != nil || n <= 0 {
			_ = os.close(tmp_file)
			_ = os.remove(tmp_path)
			fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, werr)
			return false
		}
		remaining = remaining[n:]
	}
	// Synchronize the temp file's contents before the rename
	// and the containing directory after it, so a reported
	// success is durable, not merely visible: recovery deletes
	// its replay evidence (payload and report) on this success,
	// and atomic replacement alone would let a kernel crash or
	// power loss drop the recorded event with nothing left to
	// replay. A sync failure reports false like any other save
	// failure (history_writer_submit propagates it), so the
	// caller retains that evidence and retries; the event_id
	// deduplication makes the retry safe when the rename had
	// already landed. A filesystem offering no sync at all
	// (some FUSE/NFS mounts reject it with EINVAL) is the one
	// exception, as with claim metadata: the written file still
	// survives a process crash, and refusing every save there
	// would lose history outright instead of only its
	// power-loss durability.
	if serr := sync_history_file(tmp_file); serr != nil && !history_sync_unsupported(serr) {
		_ = os.close(tmp_file)
		_ = os.remove(tmp_path)
		fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, serr)
		return false
	}
	if cerr := os.close(tmp_file); cerr != nil {
		_ = os.remove(tmp_path)
		fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, cerr)
		return false
	}
	if rerr := os.rename(tmp_path, HISTORY_FILE); rerr != nil {
		_ = os.remove(tmp_path)
		fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, rerr)
		return false
	}
	if derr := sync_history_dir(dir); derr != nil && !history_sync_unsupported(derr) {
		fmt.printf("Warning: failed to write history to %s: %v\n", HISTORY_FILE, derr)
		return false
	}
	return true
}

@(private)
history_full_sync_unsupported :: proc(err: posix.Errno) -> bool {
	return err == .EINVAL ||
	       err == .ENOTSUP ||
	       err == .EOPNOTSUPP ||
	       err == .ENOTTY ||
	       err == .ENOSYS
}

@(private)
sync_history_file_after_full_failure :: proc(
	f: ^os.File,
	full_err: posix.Errno,
	ordinary_sync: proc(f: ^os.File) -> os.Error,
) -> os.Error {
	if history_full_sync_unsupported(full_err) {
		return ordinary_sync(f)
	}
	if full_err == .NONE {
		return os.Platform_Error(i32(posix.Errno.EIO))
	}
	return os.Platform_Error(i32(full_err))
}

// sync_history_file flushes f to stable storage. On macOS a
// plain fsync does not guarantee the data reaches the drive on
// power loss, so F_FULLFSYNC is used where the filesystem
// supports it, falling back to fsync only for unsupported-op
// errors so real I/O failures still propagate.
@(private)
sync_history_file :: proc(f: ^os.File) -> os.Error {
	when ODIN_OS == .Darwin {
		// F_FULLFSYNC (51) has no posix.FCNTL_Cmd member.
		if posix.fcntl(posix.FD(os.fd(f)), posix.FCNTL_Cmd(51)) == 0 {
			return nil
		}
		full_err := posix.errno()
		return sync_history_file_after_full_failure(f, full_err, os.sync)
	}
	return os.sync(f)
}

// sync_history_dir fsyncs dir so the rename that replaced
// HISTORY_FILE within it is durable.
@(private)
sync_history_dir :: proc(dir: string) -> os.Error {
	fd, err := os.open(dir)
	if err != nil {
		return err
	}
	defer os.close(fd)
	return os.sync(fd)
}

// history_sync_unsupported reports whether a sync failure means
// the filesystem offers no sync at all, as opposed to a real
// I/O failure (see save).
@(private)
history_sync_unsupported :: proc(err: os.Error) -> bool {
	if err == .Unsupported {
		return true
	}
	code, is_platform := os.is_platform_error(err)
	if !is_platform {
		return false
	}
	return code == i32(posix.Errno.EINVAL) ||
	       code == i32(posix.Errno.ENOTSUP) ||
	       code == i32(posix.Errno.EOPNOTSUPP) ||
	       code == i32(posix.Errno.ENOSYS)
}

@(private)
save_tmp_counter: i64

// record appends one entry and returns whether it was added. A
// non-empty event_id already present for name is a duplicate
// submission of the same deferred event: nothing is appended and
// false is returned, so the caller can treat it as already recorded.
record :: proc(names: ^[dynamic]string, entries_map: ^map[string][dynamic]Entry,
               name: string, version: string, action: Action,
               from_version: string = NO_FROM_VERSION, from_revision: int = NO_FROM_REVISION,
               allocator := context.allocator, event_id: string = "") -> bool {
	if len(event_id) > 0 {
		if existing, ok := entries_map^[name]; ok {
			for e in existing {
				if e.event_id == event_id {
					return false
				}
			}
		}
	}
	ts := strings.clone(iso8601_now(), allocator)
	entry := Entry{
		version =       strings.clone(version, allocator),
		revision =      0,
		action =        strings.clone(action_string(action), allocator),
		timestamp =     ts,
		from_version =  strings.clone(from_version, allocator),
		from_revision = from_revision,
		event_id =      strings.clone(event_id, allocator),
	}

	if existing, ok := entries_map^[name]; ok {
		append(&existing, entry)
		entries_map^[name] = existing
	} else {
		entries := make([dynamic]Entry, allocator)
		append(&entries, entry)
		cloned_name := strings.clone(name, allocator)
		entries_map^[cloned_name] = entries
		append(names, cloned_name)
	}
	return true
}

record_install :: proc(names: ^[dynamic]string, entries_map: ^map[string][dynamic]Entry,
                       name: string, version: string, allocator := context.allocator,
                       event_id: string = "") -> bool {
	return record(names, entries_map, name, version, .Install, allocator = allocator, event_id = event_id)
}

record_upgrade :: proc(names: ^[dynamic]string, entries_map: ^map[string][dynamic]Entry,
                       name: string, version: string, from_ver: string, from_rev: int = 0,
                       allocator := context.allocator, event_id: string = "") -> bool {
	return record(names, entries_map, name, version, .Upgrade, from_ver, from_rev, allocator, event_id)
}

record_uninstall :: proc(names: ^[dynamic]string, entries_map: ^map[string][dynamic]Entry,
                         name: string, version: string, allocator := context.allocator,
                         event_id: string = "") -> bool {
	return record(names, entries_map, name, version, .Uninstall, allocator = allocator, event_id = event_id)
}

destroy :: proc(names: ^[dynamic]string, entries_map: ^map[string][dynamic]Entry) {
	for name, entries in entries_map {
		delete(name)
		for e in entries {
			delete(e.version)
			delete(e.action)
			delete(e.from_version)
			delete(e.timestamp)
			delete(e.event_id)
		}
		delete(entries)
	}
	delete(entries_map^)
	delete(names^)
}
