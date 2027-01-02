package installer

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:io"
import "core:c/libc"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:time"
import "core:slice"
import "core:sync"
import "../cask"
import "../formula"
import "../kernel"
import "../store"
import "../platform"
import "../http"

when ODIN_ARCH == .amd64 {
	INTERPRETER :: "/lib64/ld-linux-x86-64.so.2"
} else when ODIN_ARCH == .arm64 {
	INTERPRETER :: "/lib/ld-linux-aarch64.so.1"
} else {
	INTERPRETER :: "/lib64/ld-linux-x86-64.so.2"
}

// is_safe_binary_name returns true if the name contains only characters
// that are safe to interpolate into a shell command (alphanumeric, '-',
// '_', '.'). Rejects path components and separators.
is_safe_binary_name :: proc(name: string) -> bool {
	if len(name) == 0 || strings.contains(name, "/") || strings.contains(name, "\\") || name == "." || name == ".." {
		return false
	}
	for c in name {
		if !((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
			 (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.') {
			return false
		}
	}
	return true
}

is_safe_to_remove_dir :: proc(path: string) -> bool {
	if path == "/" || path == "/opt" || path == "/usr" || path == "/usr/local" || path == "/home" {
		return false
	}
	norm := normalize_cask_artifact_path(path)
	if len(norm) > 0 && (norm == "/opt" || norm == "/usr" || norm == "/usr/local" || norm == "/home") {
		return false
	}
	home := os.get_env("HOME", context.temp_allocator)
	if home != "" {
		protected := [7]string{
			home,
			fmt.tprintf("%s/Desktop", home),
			fmt.tprintf("%s/Downloads", home),
			fmt.tprintf("%s/Documents", home),
			fmt.tprintf("%s/.config", home),
			fmt.tprintf("%s/.local", home),
			fmt.tprintf("%s/.local/share", home),
		}
		for p in protected {
			if path == p || (len(norm) > 0 && norm == p) {
				return false
			}
			if norm_p := normalize_cask_artifact_path(p); len(norm_p) > 0 && (path == norm_p || (len(norm) > 0 && norm == norm_p)) {
				return false
			}
		}
	}
	return true
}

// Runtime-resolved path roots. Defaults match the historical /opt/ubrew
// layout; rebound by init_paths() from the same platform resolution used
// for Cellar/Caskroom so UBREW_ROOT/UBREW_PREFIX env vars take effect.
UBREW_ROOT: string = platform.DEFAULT_UBREW_ROOT
PREFIX:     string = platform.DEFAULT_UBREW_ROOT + "/prefix"
CACHE_DIR:  string = platform.DEFAULT_UBREW_ROOT + "/cache"

// Runtime-resolved Homebrew install prefix (where Cellar/Caskroom/bin
// actually live). This is the correct target for rewriting Homebrew
// bottle placeholders (`@@HOMEBREW_PREFIX@@`) — bottles are installed
// into the *shared* Homebrew prefix, so replacing the placeholder with
// PREFIX (ubrew's own stage/prefix) yields RUNPATHs and symlinks that
// point at a nonexistent /opt/ubrew/prefix/Cellar/... layout.
//
// It must stay distinct from PREFIX: PREFIX is also used below to derive
// the staged-link bin dir (`fmt.tprintf("%s/bin", PREFIX)`), which is
// ubrew's own prefix even in default shared mode. Rebinding PREFIX to the
// brew prefix would silently move the staged-link layout into the Cellar.
// Rebound in init_paths() from the same platform resolver as the cells.
HOMEBREW_PREFIX: string = platform.DEFAULT_HOMEBREW_PREFIX

// Runtime-resolved Cellar / Caskroom / bin paths. Set by init_paths().
// Defaults match the Homebrew layout so both tools stay in sync by default.
CELLAR_DIR:   string = platform.CELLAR_DIR
CASKROOM_DIR: string = platform.CASKROOM_DIR
BIN_DIR:      string = platform.BIN_DIR

// init_paths rebinds the path variables from the environment via the
// platform resolver. Must be called once at process start (main does this).
init_paths :: proc() {
	platform.init_paths()
	UBREW_ROOT  = platform.get_ubrew_root()
	PREFIX      = platform.get_ubrew_prefix()
	CACHE_DIR   = platform.get_cache_dir()
	CELLAR_DIR   = platform.cellar_dir
	CASKROOM_DIR = platform.caskroom_dir
	BIN_DIR      = platform.bin_dir
	HOMEBREW_PREFIX = platform.get_homebrew_prefix()
}

ensure_dir :: proc(path: string) -> bool {
	if err := os.make_directory_all(path, os.perm(0o755)); err != nil {
		if os.is_dir(path) {
			return true
		}
		fmt.printf("Error: failed to create %s: %v\n", path, err)
		return false
	}
	return true
}

expand_home :: proc(path: string, allocator := context.allocator) -> string {
	home_dir := os.get_env("HOME", context.temp_allocator)
	if home_dir == "" {
		return strings.clone(path, allocator)
	}

	p := path
	expanded := false
	if p == "~" {
		p = home_dir
		expanded = true
	} else if strings.has_prefix(p, "~/") {
		p = strings.concatenate({home_dir, p[1:]}, context.temp_allocator)
		expanded = true
	}

	if p == "$HOME" {
		p = home_dir
		expanded = true
	} else if strings.has_prefix(p, "$HOME/") {
		p = strings.concatenate({home_dir, p[5:]}, context.temp_allocator)
		expanded = true
	}

	if expanded {
		return strings.clone(p, allocator)
	}
	return strings.clone(path, allocator)
}

dir_name :: proc(path: string) -> string {
	idx := strings.last_index_byte(path, '/')
	if idx == -1 {
		return "."
	}
	return path[:idx]
}

Desktop_Env :: enum {
	Unknown,
	GNOME,
	KDE,
	Sway,
	Hyprland,
	Cinnamon,
	MATE,
	XFCE,
}

detect_desktop :: proc() -> Desktop_Env {
	desktop := strings.to_lower(os.get_env("XDG_CURRENT_DESKTOP", context.temp_allocator), context.temp_allocator)
	session := strings.to_lower(os.get_env("XDG_SESSION_DESKTOP", context.temp_allocator), context.temp_allocator)
	de := desktop
	if len(de) == 0 {
		de = session
	}

	if strings.contains(de, "gnome") { return .GNOME }
	if strings.contains(de, "kde") || strings.contains(de, "plasma") { return .KDE }
	if strings.contains(de, "sway") { return .Sway }
	if strings.contains(de, "hyprland") { return .Hyprland }
	if strings.contains(de, "cinnamon") { return .Cinnamon }
	if strings.contains(de, "mate") { return .MATE }
	if strings.contains(de, "xfce") { return .XFCE }

	return .Unknown
}

wallpaper_product_name :: proc(token: string) -> string {
	base := os.base(token)
	base = strings.trim_suffix(base, "-wallpapers")
	base = strings.trim_suffix(base, "-wallpapers-extra")
	base = strings.trim_suffix(base, "-extra")
	return base
}

wallpaper_install_dir :: proc(home_dir: string, product: string, de: Desktop_Env) -> string {
	#partial switch de {
	case .KDE:
		return fmt.tprintf("%s/.local/share/wallpapers/%s", home_dir, product)
	}
	return fmt.tprintf("%s/.local/share/backgrounds/%s", home_dir, product)
}

is_elf_file :: proc(path: string) -> bool {
	f, err := os.open(path, os.O_RDONLY)
	if err != nil {
		return false
	}
	defer os.close(f)

	buf: [4]u8
	n, read_err := os.read(f, buf[:])
	if read_err != nil || n != 4 {
		return false
	}

	return buf[0] == 0x7f && buf[1] == 'E' && buf[2] == 'L' && buf[3] == 'F'
}

is_macho_file :: proc(path: string) -> bool {
	f, err := os.open(path, os.O_RDONLY)
	if err != nil {
		return false
	}
	defer os.close(f)

	buf: [4]u8
	n, read_err := os.read(f, buf[:])
	if read_err != nil || n != 4 {
		return false
	}

	magic := (u32(buf[0]) << 24) | (u32(buf[1]) << 16) | (u32(buf[2]) << 8) | u32(buf[3])
	magic_le := (u32(buf[3]) << 24) | (u32(buf[2]) << 16) | (u32(buf[1]) << 8) | u32(buf[0])

	// 0xFEEDFACE, 0xFEEDFACF, 0xCAFEBABE
	if magic == 0xFEEDFACE || magic == 0xFEEDFACF || magic == 0xCAFEBABE {
		return true
	}
	if magic_le == 0xFEEDFACE || magic_le == 0xFEEDFACF || magic_le == 0xCAFEBABE {
		return true
	}
	return false
}

// ELF program header types: interpreter request and dynamic linking
// information. A file without PT_DYNAMIC (static executable,
// relocatable object) has no RPATH for patchelf to print or rewrite —
// patchelf --print-rpath exits nonzero on such valid files.
PT_INTERP  :: 3
PT_DYNAMIC :: 2

// Read the file's ELF header and program headers in a single syscall pair
// and return true iff the file is an ELF executable (or PIE) that carries
// a PT_INTERP segment AND is compatible with the host INTERPRETER this
// package rewrites to: ELF64, little-endian, host e_machine. Shared
// objects and statically-linked binaries return false, as do ELF32 or
// foreign-arch executables — their interpreter must be preserved, never
// replaced with the host's 64-bit ld.so. (PT_DYNAMIC classification in
// elf_program_header_state still parses every class/arch.) We use this
// to skip `patchelf --set-interpreter` on binaries that have no
// interpreter to rewrite — calling patchelf on such files prints a
// noisy "cannot find section '.interp'" warning and forks a child
// process for nothing.
elf_has_interp :: proc(path: string) -> bool {
	if !elf_host_interp_compatible(path) {
		return false
	}
	found, _ := elf_program_header_state(path, PT_INTERP)
	return found
}

// elf_host_interp_compatible reports whether the ELF header at path is
// ELF64 little-endian for the host architecture INTERPRETER targets
// (e_machine 62 = x86-64, 183 = AArch64).
elf_host_interp_compatible :: proc(path: string) -> bool {
	f, err := os.open(path, os.O_RDONLY)
	if err != nil {
		return false
	}
	defer os.close(f)
	header: [20]u8
	n, read_err := os.read(f, header[:])
	if read_err != nil || n < 20 {
		return false
	}
	if header[0] != 0x7f || header[1] != 'E' || header[2] != 'L' || header[3] != 'F' {
		return false
	}
	// EI_CLASS=ELF64 (2), EI_DATA=little-endian (1): both host
	// interpreters above are 64-bit little-endian loaders.
	if header[4] != 2 || header[5] != 1 {
		return false
	}
	e_machine := u16(header[18]) | (u16(header[19]) << 8)
	when ODIN_ARCH == .arm64 {
		return e_machine == 183
	} else {
		return e_machine == 62
	}
}

// elf_program_header_state reports whether the ELF header at path
// carries a program header of the given type. Both ELF classes
// (32- and 64-bit) and both byte orders are parsed: a non-dynamic
// ELF32 file (static executable, relocatable object) has no RPATH
// for patchelf to print, and probing it would fail relocation and
// remove the keg. parsed=false means the header could not be
// classified (not ELF, truncated, absurd table): callers that must
// not guess (RPATH relocation) fall back to probing with patchelf
// and treat a failed probe as fatal, while a parsed header with no
// PT_DYNAMIC proves there is no RPATH to relocate.
elf_program_header_state :: proc(path: string, wanted: u32) -> (found: bool, parsed: bool) {
	f, err := os.open(path, os.O_RDONLY)
	if err != nil {
		return false, false
	}
	defer os.close(f)

	// Read the full ELF header (64 bytes covers both classes; a
	// 52-byte ELF32 header at EOF reads short but complete).
	header: [64]u8
	n, read_err := os.read(f, header[:])
	if read_err != nil || n < 16 {
		return false, false
	}
	if header[0] != 0x7f || header[1] != 'E' || header[2] != 'L' || header[3] != 'F' {
		return false, false
	}
	is_64: bool
	switch header[4] {
	case 1:
		is_64 = false
	case 2:
		is_64 = true
	case:
		return false, false
	}
	is_le: bool
	switch header[5] {
	case 1:
		is_le = true
	case 2:
		is_le = false
	case:
		return false, false
	}
	header_size := 64 if is_64 else 52
	if n < header_size {
		return false, false
	}

	read_u16 :: proc(b: []u8, off: int, is_le: bool) -> u16 {
		if is_le {
			return u16(b[off]) | (u16(b[off + 1]) << 8)
		}
		return (u16(b[off]) << 8) | u16(b[off + 1])
	}
	read_u32 :: proc(b: []u8, off: int, is_le: bool) -> u32 {
		v: u32 = 0
		for i in 0 ..< 4 {
			shift := u8(i * 8) if is_le else u8((3 - i) * 8)
			v |= u32(b[off + i]) << shift
		}
		return v
	}
	read_u64 :: proc(b: []u8, off: int, is_le: bool) -> u64 {
		v: u64 = 0
		for i in 0 ..< 8 {
			shift := u8(i * 8) if is_le else u8((7 - i) * 8)
			v |= u64(b[off + i]) << shift
		}
		return v
	}

	// Header layout after e_ident[16]:
	//   ELF32: e_type(2) e_machine(2) e_version(4) e_entry(4)
	//          e_phoff(4)@28 ... e_ehsize(2)@40 e_phentsize(2)@42
	//          e_phnum(2)@44; each Phdr is 32 bytes, p_type at 0.
	//   ELF64: e_type(2) e_machine(2) e_version(4) e_entry(8)
	//          e_phoff(8)@32 ... e_ehsize(2)@52 e_phentsize(2)@54
	//          e_phnum(2)@56; each Phdr is 56 bytes, p_type at 0.
	e_phoff: u64
	e_phentsize, e_phnum: u16
	phdr_size: int
	if is_64 {
		e_phoff = read_u64(header[:], 32, is_le)
		e_phentsize = read_u16(header[:], 54, is_le)
		e_phnum = read_u16(header[:], 56, is_le)
		phdr_size = 56
	} else {
		e_phoff = u64(read_u32(header[:], 28, is_le))
		e_phentsize = read_u16(header[:], 42, is_le)
		e_phnum = read_u16(header[:], 44, is_le)
		phdr_size = 32
	}

	if e_phnum == 0 {
		// No program headers (relocatable object): parsed, and no
		// segment of any type is present.
		return false, true
	}
	// e_phnum == 0xffff (PN_XNUM) keeps the real count in the first
	// section header; that is beyond the absurd-table guard below
	// and stays unparsed rather than guessed.
	if int(e_phentsize) != phdr_size || e_phoff == 0 || e_phnum > 1024 {
		return false, false
	}

	if _, seek_err := os.seek(f, i64(e_phoff), io.Seek_From.Start); seek_err != nil {
		return false, false
	}
	phdr: [56]u8
	for _ in 0 ..< int(e_phnum) {
		n3, perr := os.read(f, phdr[:phdr_size])
		if perr != nil || n3 != phdr_size {
			return false, false
		}
		if read_u32(phdr[:], 0, is_le) == wanted {
			return true, true
		}
	}
	return false, true
}

// relocate_keg_binaries rewrites ELF interpreters under dir. Returns
// false when relocation could not be verified/completed on Linux:
// patchelf is a required tool there, and a failed probe (e.g. patchelf
// resolved only through a parked old keg, so PREFIX/bin/patchelf
// dangles during a forced install) must fail the install — with the
// caller's rollback restoring the parked keg — instead of reporting
// success with unrelocated placeholders. On non-Linux platforms ELF
// interpreter rewriting does not apply and this is a no-op success.
relocate_keg_binaries :: proc(dir: string, relocated_count: ^int) -> bool {
	when ODIN_OS != .Linux {
		return true
	}
	infos, read_err := os.read_directory_by_path(dir, -1, context.allocator)
	if read_err != nil {
		fmt.eprintf("Error: could not read %s for ELF relocation: %v\n", dir, read_err)
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.type == .Directory {
			if !relocate_keg_binaries(info.fullpath, relocated_count) {
				return false
			}
		} else if info.type == .Regular {
			is_exec := .Execute_User in info.mode || .Execute_Group in info.mode || .Execute_Other in info.mode
			if is_exec && elf_has_interp(info.fullpath) {
				// Probe the current interpreter. patchelf forks a
				// child process to print it; if it already matches
				// the target we skip the write entirely. This
				// eliminates redundant writes for x86_64 Linux
				// bottles that ship with the right ld.so path
				// (which is most of them, since Homebrew targets
				// the same path on x86_64 Linux). A failed probe is
				// not "already correct": empty output from a tool
				// that could not run must fail relocation.
				print_buf: [512]u8
				print_args := []string{"patchelf", "--print-interpreter", info.fullpath}
				current, _, probe_ok := platform.exec_cmd_capture_status("patchelf", print_args, print_buf[:])
				if !probe_ok {
					fmt.eprintf("Error: patchelf --print-interpreter failed for %s (patchelf unavailable?)\n", info.fullpath)
					return false
				}
				current = strings.trim_space(current)
				if current == INTERPRETER {
					continue
				}
				chmod_args := []string{"chmod", "+w", info.fullpath}
				if !platform.exec_cmd("chmod", chmod_args) {
					fmt.eprintf("Error: chmod +w failed for %s\n", info.fullpath)
					return false
				}
				patch_args := []string{"patchelf", "--set-interpreter", INTERPRETER, info.fullpath}
				if !platform.exec_cmd("patchelf", patch_args) {
					fmt.eprintf("Error: patchelf --set-interpreter failed for %s\n", info.fullpath)
					return false
				}
				relocated_count^ += 1
			}
		}
	}
	return true
}

relocate_single_file :: proc(path: string) -> bool {
	// 1. If it's a symlink
	target, read_link_err := os.read_link(path, context.temp_allocator)
	if read_link_err == nil {
		if strings.contains(target, "@@HOMEBREW_PREFIX@@") || strings.contains(target, "@@HOMEBREW_CELLAR@@") {
			new_target, _ := strings.replace_all(target, "@@HOMEBREW_CELLAR@@", CELLAR_DIR, context.temp_allocator)
			new_target, _ = strings.replace_all(new_target, "@@HOMEBREW_PREFIX@@", HOMEBREW_PREFIX, context.temp_allocator)
			os.remove(path)
			sym_err := os.symlink(new_target, path)
			if sym_err != nil {
				return false
			}
		}
		return true
	}

	// 2. If it's a regular file
	if is_elf_file(path) {
		when ODIN_OS != .Linux {
			// ELF RPATH placeholders do not apply off Linux, where
			// patchelf is not a required tool.
			return true
		}
		if has_dynamic, parsed := elf_program_header_state(path, PT_DYNAMIC); parsed && !has_dynamic {
			// Static executable or relocatable object: no dynamic
			// section, hence no RPATH placeholders. patchelf
			// --print-rpath exits nonzero on these valid files, so
			// probing would fail the whole install.
			return true
		}
		rpath_buf: [2048]u8
		rpath_args := []string{"patchelf", "--print-rpath", path}
		// Empty output is success only when patchelf actually ran
		// (no RPATH). A failed probe — e.g. patchelf dangling through
		// a parked old keg during a forced install — must fail
		// relocation instead of reading as "no placeholders" and
		// shipping @@HOMEBREW_*@@ RPATHs.
		rpath, rpath_truncated, rpath_ok := platform.exec_cmd_capture_status("patchelf", rpath_args, rpath_buf[:], true)
		if !rpath_ok {
			fmt.eprintf("Error: patchelf --print-rpath failed for %s (patchelf unavailable?)\n", path)
			return false
		}
		if rpath_truncated {
			fmt.eprintf("Error: rpath for %s exceeded buffer\n", path)
			return false
		}
		rpath = strings.trim_space(rpath)
		if strings.contains(rpath, "@@HOMEBREW_PREFIX@@") || strings.contains(rpath, "@@HOMEBREW_CELLAR@@") {
			new_rpath, _ := strings.replace_all(rpath, "@@HOMEBREW_CELLAR@@", CELLAR_DIR, context.temp_allocator)
			new_rpath, _ = strings.replace_all(new_rpath, "@@HOMEBREW_PREFIX@@", HOMEBREW_PREFIX, context.temp_allocator)
			chmod_args := []string{"chmod", "+w", path}
			if !platform.exec_cmd("chmod", chmod_args) {
				return false
			}
			set_args := []string{"patchelf", "--set-rpath", new_rpath, path}
			if !platform.exec_cmd("patchelf", set_args) {
				return false
			}
		}
	} else if is_macho_file(path) {
		return relocate_macho_file(path)
	} else {
		data, read_err := os.read_entire_file(path, context.temp_allocator)
		if read_err == nil && len(data) > 0 {
			content := string(data)
			if strings.contains(content, "@@HOMEBREW_PREFIX@@") || strings.contains(content, "@@HOMEBREW_CELLAR@@") {
				new_content, _ := strings.replace_all(content, "@@HOMEBREW_CELLAR@@", CELLAR_DIR, context.temp_allocator)
				new_content, _ = strings.replace_all(new_content, "@@HOMEBREW_PREFIX@@", HOMEBREW_PREFIX, context.temp_allocator)
				chmod_args := []string{"chmod", "+w", path}
				if !platform.exec_cmd("chmod", chmod_args) {
					return false
				}
				werr := os.write_entire_file_from_string(path, new_content)
				if werr != nil {
					return false
				}
			}
		}
	}
	return true
}

// relocate_macho_file rewrites Homebrew bottle Mach-O placeholders
// (`@@HOMEBREW_PREFIX@@` / `@@HOMEBREW_CELLAR@@`) inside LC_RPATH and
// LC_LOAD_DYLIB load commands so the dynamic linker can resolve
// dependencies at launch on macOS.
//
// Mach-O bottles ship from the Homebrew build farm with those
// placeholders inserted by `bottle.rb` and intended to be substituted
// by the consumer installer. Without translation, dyld follows
// unreplaced paths on launch and the kernel rejects the process with
// `Bad CPU type in executable` / `code signature invalid` / `Killed`
// (seen concretely on macOS arm64 for `perl` in the CI smoke test,
// regression #221).
//
// `install_name_tool` unconditionally strips the ad-hoc code signature
// on the file it modifies, so we follow up with
// `codesign --force --sign -` to re-sign ad-hoc — otherwise launch
// fails with `code signature invalid` for any binary that originally
// bore one (which is all of them after bottle.rb writes the bottle).
//
// On non-Darwin platforms this is a no-op so the call site in
// relocate_single_file remains portable.
relocate_macho_file :: proc(path: string) -> bool {
	when ODIN_OS == .Darwin {
		// 1. Scan for placeholders. `otool -l` dumps the load-command
		//    stream; if neither substring is present there is nothing
		//    to rewrite and we skip both tools. This preserves the
		//    existing code signature in the common case.
		lbuf: [65536]u8
		otool_args := []string{"otool", "-l", path}
		load_cmds, truncated := platform.exec_cmd_capture("otool", otool_args, lbuf[:], true)
		if truncated {
			fmt.eprintf("Error: otool output for %s exceeded buffer\n", path)
			return false
		}
		needs_rewrite := strings.contains(load_cmds, "@@HOMEBREW_PREFIX@@") ||
		                 strings.contains(load_cmds, "@@HOMEBREW_CELLAR@@")
		if !needs_rewrite {
			return true
		}

		// 2. Bottled Mach-O files are 0o555; install_name_tool
		//    refuses to write read-only files. Make writable first.
		chmod_args := []string{"chmod", "+w", path}
		if !platform.exec_cmd("chmod", chmod_args) {
			return false
		}

		// 3. Rewrite each placeholder in the binary's load commands.
		lines := strings.split(load_cmds, "\n", context.temp_allocator)
		current_cmd: string
		for line in lines {
			trimmed := strings.trim_space(line)
			if strings.has_prefix(trimmed, "cmd ") {
				current_cmd = strings.trim_space(trimmed[len("cmd "):])
			} else if strings.has_prefix(trimmed, "path ") || strings.has_prefix(trimmed, "name ") {
				parts := strings.fields(trimmed, context.temp_allocator)
				if len(parts) >= 2 {
					old_path := parts[1]
					if strings.contains(old_path, "@@HOMEBREW_PREFIX@@") || strings.contains(old_path, "@@HOMEBREW_CELLAR@@") {
						new_path, _ := strings.replace_all(old_path, "@@HOMEBREW_CELLAR@@", CELLAR_DIR, context.temp_allocator)
						new_path, _ = strings.replace_all(new_path, "@@HOMEBREW_PREFIX@@", HOMEBREW_PREFIX, context.temp_allocator)
						
						tool_args := make([dynamic]string, context.allocator)
						defer delete(tool_args)
						
						if current_cmd == "LC_RPATH" {
							append(&tool_args, "-rpath")
							append(&tool_args, old_path)
							append(&tool_args, new_path)
						} else if current_cmd == "LC_ID_DYLIB" {
							append(&tool_args, "-id")
							append(&tool_args, new_path)
						} else if current_cmd == "LC_LOAD_DYLIB" || current_cmd == "LC_LOAD_WEAK_DYLIB" || current_cmd == "LC_REEXPORT_DYLIB" {
							append(&tool_args, "-change")
							append(&tool_args, old_path)
							append(&tool_args, new_path)
						}
						
						if len(tool_args) > 0 {
							append(&tool_args, path)
							if !platform.exec_cmd("install_name_tool", tool_args[:]) {
								fmt.eprintf("Error: install_name_tool failed for %s with command %s\n", path, current_cmd)
								return false
							}
						}
					}
				}
			}
		}

		// 4. Re-sign ad-hoc.
		if !platform.exec_cmd(
			"codesign",
			[]string{"--force", "--sign", "-", path},
		) {
			fmt.eprintf("Error: codesign failed for %s\n", path)
			return false
		}
	}
	return true
}

relocate_keg_placeholders :: proc(dir: string) -> bool {
	if fd, fd_err := os.open(dir); fd_err == nil {
		defer os.close(fd)
		if infos, read_err := os.read_directory_by_path(dir, -1, context.temp_allocator); read_err == nil {
			for info in infos {
				if info.type == .Directory {
					if !relocate_keg_placeholders(info.fullpath) {
						return false
					}
				} else {
					if !relocate_single_file(info.fullpath) {
						return false
					}
				}
			}
		} else {
			return false
		}
	} else {
		return false
	}
	return true
}

// normalize_unpacked_keg_dir post-processes a bottle tarball unpack under
// Cellar/<name>/. Homebrew bottles normally unpack to
// Cellar/<name>/<version>/ directly, but some (older or third-party)
// bottles use a different top-level directory name and need a rename.
//
// The Cellar is shared with Homebrew and can hold several version kegs, so
// this must only ever rename the directory the current unpack created —
// `existing` maps directory names that were already present before the
// unpack. Never touch a pre-existing keg.
normalize_unpacked_keg_dir :: proc(formula_cellar_dir: string, version: string, existing: map[string]bool) {
	infos, read_err := os.read_directory_by_path(formula_cellar_dir, -1, context.allocator)
	if read_err != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	for info in infos {
		if info.type != .Directory {
			continue
		}
		if info.name == version {
			// Bottle layout already matches — nothing to do.
			return
		}
		if info.name in existing {
			// Pre-existing keg (e.g. an older Homebrew install): leave it.
			continue
		}
		dst_path := fmt.tprintf("%s/%s", formula_cellar_dir, version)
		if rename_err := os.rename(info.fullpath, dst_path); rename_err != nil {
			fmt.printf("Warning: Failed to rename unpacked directory from %s to %s: %v\n", info.name, version, rename_err)
		}
		return
	}
}

// keg_backup_basename names the parked prior keg beside its
// destination. It is bounded within NAME_MAX (255) independently
// of the stage basename: bottle_stage_prefix already spends the
// full budget on the stage name, so prefixing it verbatim would
// overflow for long versions and the backup rename would fail
// with ENAMETOOLONG. A long stage name is keyed by a truncated
// head plus a hash of the whole name, so distinct stages still
// park under distinct backups (and the caller's no-clobber check
// refuses rather than overwriting if one already exists).
// Temp-allocated.
@(private)
keg_backup_basename :: proc(stage_dir: string) -> string {
	base := os.base(stage_dir)
	if len(".ubrew-backup-") + len(base) <= 255 {
		return fmt.tprintf(".ubrew-backup-%s", base)
	}
	digest := hash.hash_bytes(hash.Algorithm.SHA256, transmute([]u8)base, context.temp_allocator)
	encoded, _ := hex.encode(digest[:8], context.temp_allocator)
	head := 255 - len(".ubrew-backup-") - 1 - len(encoded)
	return fmt.tprintf(".ubrew-backup-%s-%s", base[:head], string(encoded))
}

// promote_staged_keg preserves an existing keg until the replacement rename
// succeeds. The backup stays beside the destination so rename remains on the
// same filesystem; a failed promotion restores the previous directory.
promote_staged_keg :: proc(stage_path, keg_path, stage_dir: string) -> bool {
	if !ensure_dir(dir_name(keg_path)) {
		return false
	}
	backup := fmt.tprintf("%s/%s", dir_name(keg_path), keg_backup_basename(stage_dir))
	if os.exists(backup) {
		fmt.eprintf("Warning: refusing bottle promotion with existing backup %s\n", backup)
		return false
	}
	if os.exists(keg_path) {
		if os.rename(keg_path, backup) != nil {
			return false
		}
		if os.rename(stage_path, keg_path) != nil {
			if os.rename(backup, keg_path) != nil {
				fmt.eprintf("Error: failed to restore prior keg %s from %s\n", keg_path, backup)
			}
			return false
		}
		if os.remove_all(backup) != nil {
			fmt.eprintf("Warning: promoted bottle but could not remove prior keg backup %s\n", backup)
		}
		return true
	}
	return os.rename(stage_path, keg_path) == nil
}

// holds_only_version_dirs reports whether dir looks like a formula rack: it
// has at least one visible subdirectory and every one of them is named like a
// version. A keg root holds bin/, lib/, share/, etc., so it never matches.
holds_only_version_dirs :: proc(dir: string) -> bool {
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	version_dirs := 0
	for info in infos {
		if info.type != .Directory || strings.has_prefix(info.name, ".") {
			continue
		}
		if !name_looks_like_version(info.name) {
			return false
		}
		version_dirs += 1
	}
	return version_dirs > 0
}

name_looks_like_version :: proc(name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	if name[0] >= '0' && name[0] <= '9' {
		return true
	}
	return (name[0] == 'v' || name[0] == 'V') && len(name) > 1 && name[1] >= '0' && name[1] <= '9'
}

// known_keg_top_level reports whether name is a directory a keg
// root itself holds (bin/, lib/, share/, ...), as opposed to a
// rack or version directory wrapping a keg root.
@(private)
known_keg_top_level :: proc(name: string) -> bool {
	names := [?]string{"bin", "sbin", "lib", "libexec", "include", "share", "etc", "var", "Frameworks", ".bottle"}
	for known in names {
		if name == known {
			return true
		}
	}
	return false
}

// dir_has_known_keg_entry reports whether dir directly holds a
// keg-root entry: a known keg directory (or a symlink standing in
// for one, e.g. bin -> libexec/bin), or the install receipt a keg
// root carries.
@(private)
dir_has_known_keg_entry :: proc(dir: string) -> bool {
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.name == "INSTALL_RECEIPT.json" {
			return true
		}
		if known_keg_top_level(info.name) && (info.type == .Directory || info.type == .Symlink) {
			return true
		}
	}
	return false
}

// single_inner_is_wrapped_version_dir reports whether rack's sole
// visible subdirectory is plausibly a wrong-named version
// directory wrapping a keg root: its name looks like a version, or
// it itself holds keg-root entries (bin/, lib/, ...). A sole inner
// directory that is itself a keg directory (bin/, lib/, ...) or
// holds no keg entries (pkgconfig/, doc/) is keg content, not a
// version directory: normalizing it away would discard everything
// beside it in the rack.
@(private)
single_inner_is_wrapped_version_dir :: proc(rack: string) -> bool {
	infos, rerr := os.read_directory_by_path(rack, -1, context.allocator)
	if rerr != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	inner_count := 0
	inner_name := ""
	inner_path := ""
	for info in infos {
		if info.type != .Directory || strings.has_prefix(info.name, ".") {
			continue
		}
		inner_count += 1
		inner_name = info.name
		inner_path = info.fullpath
	}
	if inner_count != 1 || known_keg_top_level(inner_name) {
		return false
	}
	if name_looks_like_version(inner_name) {
		return true
	}
	return dir_has_known_keg_entry(strings.clone(inner_path, context.temp_allocator))
}

// stripped_stage_is_keg_root reports whether a --strip-components=2
// stage directory is itself the keg root, so it must be promoted
// whole before any rack normalization can discard part of it. The
// strip already removed <formula>/<version>, so a stage holding a
// keg directory at its top level (lib/libfoo.so beside
// lib/pkgconfig/foo.pc) is a keg root, not a rack named "lib" whose
// sole inner directory "pkgconfig" could be normalized into the
// version directory, losing libfoo.so. Likewise a stage with no
// recognizable wrapped marker — no direct <version> directory, no
// <formula> rack holding <version> or a plausible wrong-named
// version directory, and no sole rack holding either — has no
// evidence of an extra wrapper layer, and promoting the root
// preserves all of it. A stage carrying one of those markers is
// genuinely wrapped (an extra archive layer survived the strip)
// and is left to promote_staged_bottle_keg_wrapped, as is a bare
// rack of version directories.
@(private)
stripped_stage_is_keg_root :: proc(stage_dir, formula_name, version: string) -> bool {
	infos, rerr := os.read_directory_by_path(stage_dir, -1, context.allocator)
	if rerr != nil || len(infos) == 0 {
		if rerr == nil {
			os.file_info_slice_delete(infos, context.allocator)
		}
		return false
	}
	dir_count := 0
	sole_rack := ""
	for info in infos {
		if info.name == "INSTALL_RECEIPT.json" ||
		   (known_keg_top_level(info.name) && (info.type == .Directory || info.type == .Symlink)) {
			os.file_info_slice_delete(infos, context.allocator)
			return true
		}
		if info.type == .Directory {
			dir_count += 1
			sole_rack = strings.clone(info.fullpath, context.temp_allocator)
		}
	}
	os.file_info_slice_delete(infos, context.allocator)
	if holds_only_version_dirs(stage_dir) {
		return false
	}
	if os.is_dir(fmt.tprintf("%s/%s", stage_dir, version)) {
		return false
	}
	if len(formula_name) > 0 {
		formula_rack := fmt.tprintf("%s/%s", stage_dir, formula_name)
		if os.is_dir(formula_rack) &&
		   (os.is_dir(fmt.tprintf("%s/%s", formula_rack, version)) ||
			   single_inner_is_wrapped_version_dir(formula_rack)) {
			return false
		}
	}
	if dir_count == 1 &&
	   (os.is_dir(fmt.tprintf("%s/%s", sole_rack, version)) ||
		   single_inner_is_wrapped_version_dir(sole_rack)) {
		return false
	}
	return true
}

// sole_version_like_keg_dir returns the stage's only entry when it
// is a wrong-named version directory holding keg-root entries
// directly (stage/9.9/lib/libfoo.so for version 1.0): that
// directory is the keg root. Without this, rack normalization
// would treat 9.9 as a rack and normalize its sole inner
// directory (lib/) into the version directory, discarding the
// lib/ prefix and anything beside it. A version directory holding
// the exact version (stage/9.9/1.0/...) is a rack instead and is
// left to the wrapped promotion. Temp-allocated; "" when the stage
// has no such sole directory.
@(private)
sole_version_like_keg_dir :: proc(stage_dir, version: string) -> string {
	infos, rerr := os.read_directory_by_path(stage_dir, -1, context.allocator)
	if rerr != nil {
		return ""
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	if len(infos) != 1 || infos[0].type != .Directory {
		return ""
	}
	if infos[0].name == version || !name_looks_like_version(infos[0].name) {
		return ""
	}
	sole := strings.clone(infos[0].fullpath, context.temp_allocator)
	if os.is_dir(fmt.tprintf("%s/%s", sole, version)) {
		return ""
	}
	if !dir_has_known_keg_entry(sole) {
		return ""
	}
	return sole
}

// promote_staged_bottle_keg locates the extracted keg inside stage_dir and
// moves it to keg_dir. Bottle archives normally contain
// <formula>/<version>/... (optionally prefixed with "./"), but some use
// another top-level rack name, a wrong-named inner version directory, or
// place <version>/ directly at the archive root. Extraction runs without
// --strip-components so a leading "./" cannot leave an extra nesting level.
promote_staged_bottle_keg :: proc(stage_dir, formula_name, version, keg_dir: string, already_stripped := false) -> bool {
	if already_stripped {
		// Fallback extraction used --strip-components=2, so a
		// foo/1.0/bin/tool archive lands as stage/bin/tool: the
		// stage directory itself is already the keg root.
		// Recognize that root before the wrapped promotion's
		// arbitrary rack normalization can mistake a keg
		// directory for a rack (stage/lib/pkgconfig beside
		// stage/lib/libfoo.so) and promote only part of the keg.
		// A stage still carrying a formula/version wrapped
		// marker falls through to the wrapped promotion below.
		if stripped_stage_is_keg_root(stage_dir, formula_name, version) {
			return promote_staged_keg(stage_dir, keg_dir, stage_dir)
		}
		if sole := sole_version_like_keg_dir(stage_dir, version); len(sole) > 0 {
			return promote_staged_keg(sole, keg_dir, stage_dir)
		}
	}
	if promote_staged_bottle_keg_wrapped(stage_dir, formula_name, version, keg_dir) {
		return true
	}
	if !already_stripped {
		return false
	}
	// The wrapped layouts did not match either; promote the root
	// when it holds keg contents (not an empty dir, not a bare
	// rack of version directories).
	infos, rerr := os.read_directory_by_path(stage_dir, -1, context.allocator)
	if rerr != nil || len(infos) == 0 {
		if rerr == nil {
			os.file_info_slice_delete(infos, context.allocator)
		}
		return false
	}
	os.file_info_slice_delete(infos, context.allocator)
	if holds_only_version_dirs(stage_dir) {
		return false
	}
	return promote_staged_keg(stage_dir, keg_dir, stage_dir)
}

promote_staged_bottle_keg_wrapped :: proc(stage_dir, formula_name, version, keg_dir: string) -> bool {
	if len(stage_dir) == 0 || len(version) == 0 || len(keg_dir) == 0 {
		return false
	}

	// Direct stage/<version>/ layout (e.g. archive rooted at "1.2/...").
	direct := fmt.tprintf("%s/%s", stage_dir, version)
	if os.is_dir(direct) {
		if formula_name == version {
			// stage/<name> is ambiguous: it can be the extracted keg
			// itself (archive rooted at "<version>/...") or a rack
			// holding "<name>/<version>/...". A rack holds only
			// version-named directories; a keg root holds bin/, lib/.
			if !holds_only_version_dirs(direct) {
				return promote_staged_keg(direct, keg_dir, stage_dir)
			}
		} else if !os.is_dir(fmt.tprintf("%s/%s", stage_dir, formula_name)) {
			return promote_staged_keg(direct, keg_dir, stage_dir)
		}
	}

	// Locate the formula rack: stage/<formula_name> when present, otherwise a
	// sole top-level directory (some third-party bottles use another name).
	rack := ""
	preferred := fmt.tprintf("%s/%s", stage_dir, formula_name)
	if os.is_dir(preferred) {
		rack = preferred
	} else {
		infos, rerr := os.read_directory_by_path(stage_dir, -1, context.allocator)
		if rerr != nil {
			return false
		}
		defer os.file_info_slice_delete(infos, context.allocator)
		dir_count := 0
		sole := ""
		for info in infos {
			if info.type != .Directory {
				continue
			}
			dir_count += 1
			sole = info.fullpath
		}
		if dir_count != 1 {
			return false
		}
		rack = strings.clone(sole, context.temp_allocator)
	}

	version_dir := fmt.tprintf("%s/%s", rack, version)
	if !os.is_dir(version_dir) {
		// Direct stage/<version>/ layout, after the formula-rack check so a
		// formula named like its version cannot add an extra nesting level.
		direct := fmt.tprintf("%s/%s", stage_dir, version)
		if rack != preferred && os.is_dir(direct) {
			return promote_staged_keg(direct, keg_dir, stage_dir)
		}

		// Normalize a wrong-named inner version directory when there is a
		// single candidate directory inside the rack.
		infos, rerr := os.read_directory_by_path(rack, -1, context.allocator)
		if rerr != nil {
			return false
		}
		defer os.file_info_slice_delete(infos, context.allocator)
		inner_count := 0
		inner_path := ""
		for info in infos {
			if info.type != .Directory || strings.has_prefix(info.name, ".") {
				continue
			}
			inner_count += 1
			inner_path = info.fullpath
		}
		if inner_count != 1 {
			return false
		}
		// A wrapper/<formula>/<version>/... archive leaves a rack here, not a
		// keg root; renaming it would nest the real keg one level too deep.
		if holds_only_version_dirs(inner_path) {
			return false
		}
		if os.rename(inner_path, version_dir) != nil {
			return false
		}
	}
	if !os.is_dir(version_dir) {
		return false
	}
	return promote_staged_keg(version_dir, keg_dir, stage_dir)
}

// ── brew-parity formula linking ─────────────────────────────────────────
// ubrew shares Homebrew's Cellar, so after a keg lands there Homebrew's
// own symlink state must point at it — otherwise `brew upgrade`,
// `brew uninstall`, `brew list` etc. trip over stale links referencing
// superseded kegs. This mirrors what `brew link` does for a keg:
//   1. symlink every keg file into the Homebrew prefix (bin, lib, ...)
//   2. write $HOMEBREW_PREFIX/var/homebrew/linked/<name> -> ../../../Cellar/<name>/<version>
//   3. write $HOMEBREW_PREFIX/opt/<name> -> ../Cellar/<name>/<version>
// plus ubrew's own staging links (PREFIX/bin, PREFIX/opt) for isolated
// installs.

// resolve_link_absolute resolves a symlink target against the link's own
// directory. brew writes relative targets (e.g. ../Cellar/libgit2/1.9.7/
// ...) while ubrew writes absolute ones; resolving both makes "does this
// link belong to our keg" checks version-independent.
resolve_link_absolute :: proc(link_path, raw_target: string) -> string {
	if strings.has_prefix(raw_target, "/") {
		// Clean absolute targets too: /Cellar/foo/1/../2/bin/tool
		// resolves into version 2, and returning it verbatim would
		// prefix-match keg /Cellar/foo/1 in ownership checks.
		// filepath.clean is lexical, so dangling owned links still
		// resolve without the target existing.
		cleaned, _ := filepath.clean(raw_target, context.temp_allocator)
		return cleaned
	}
	joined := fmt.tprintf("%s/%s", dir_name(link_path), raw_target)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	return cleaned
}

// canonical_realpath resolves path through every symlink component
// (realpath(3)). os.read_directory_by_path derives its fullpaths from
// /proc/self/fd, which is already canonical, so a formula_dir built from
// the configured CELLAR_DIR can differ in spelling when a prefix
// component is a symlink (e.g. /home -> var/home). The caller must free
// the returned pointer with posix.free; nil means resolution failed.
canonical_realpath :: proc(path: string) -> cstring {
	when ODIN_OS == .Windows {
		return nil
	} else {
		cpath := strings.clone_to_cstring(path, context.temp_allocator)
		return posix.realpath(cpath, nil)
	}
}

// link_targets_formula reports whether an absolute, cleaned symlink
// target belongs to formula_dir, matching either the configured spelling
// or the canonical one (canon_formula_dir must end with '/').
link_targets_formula :: proc(abs_target, formula_dir, canon_formula_dir: string) -> bool {
	if strings.has_prefix(abs_target, formula_dir) {
		return true
	}
	return len(canon_formula_dir) > 0 && strings.has_prefix(abs_target, canon_formula_dir)
}

// link_target_replaceable reports whether an existing link target belongs
// to formula_dir and may be replaced. During repair (repair_failed_dir
// non-empty) only links resolving inside that keg — the failed attempt's —
// are replaceable; links to other versions of the same formula are external
// selections to preserve. repair_failed_dir/repair_canon follow the same
// trailing-"/" convention as formula_dir/canon_formula_dir.
@(private)
link_target_replaceable :: proc(abs, formula_dir, canon, repair_failed_dir, repair_canon: string) -> (same_formula, replaceable: bool) {
	same := link_targets_formula(abs, formula_dir, canon)
	if !same {
		return false, false
	}
	if len(repair_failed_dir) == 0 {
		return true, true
	}
	return true, link_targets_formula(abs, repair_failed_dir, repair_canon)
}

// link_belongs_to_formula reports whether the symlink at link_path
// resolves into formula_dir, spellings of either the configured or the
// canonical path.
link_belongs_to_formula :: proc(link_path, formula_dir: string) -> bool {
	target, lerr := os.read_link(link_path, context.temp_allocator)
	if lerr != nil {
		return false
	}
	abs := resolve_link_absolute(link_path, target)
	dir := formula_dir
	if !strings.has_suffix(dir, "/") {
		dir = fmt.tprintf("%s/", dir)
	}
	if strings.has_prefix(abs, dir) {
		return true
	}
	canon_c := canonical_realpath(formula_dir)
	if canon_c == nil {
		return false
	}
	defer posix.free(canon_c)
	canon_dir := fmt.tprintf("%s/", string(canon_c))
	return strings.has_prefix(abs, canon_dir)
}

// path_has_dotdot reports whether path contains a ".." segment.
@(private)
path_has_dotdot :: proc(path: string) -> bool {
	for seg in strings.split(path, "/", context.temp_allocator) {
		if seg == ".." {
			return true
		}
	}
	return false
}

// canonical_path_with_tail resolves path physically even when
// leaf components do not exist yet, by calling realpath(3) on the
// longest existing ancestor and appending the remaining tail only
// when the tail contains no ".." segments. Temp-allocated.
@(private)
canonical_path_with_tail :: proc(path: string) -> (string, bool) {
	if canon_c := canonical_realpath(path); canon_c != nil {
		defer posix.free(canon_c)
		return strings.clone(string(canon_c), context.temp_allocator), true
	}
	cur := strings.trim_right(path, "/")
	tail := make([dynamic]string, context.temp_allocator)
	for len(cur) > 0 && cur != "/" {
		slash := strings.last_index_byte(cur, '/')
		if slash < 0 {
			break
		}
		seg := cur[slash + 1:]
		if seg == ".." {
			// Cannot safely resolve ".." past a missing component.
			return "", false
		}
		if len(seg) > 0 && seg != "." {
			append(&tail, seg)
		}
		parent := cur[:slash]
		if len(parent) == 0 {
			parent = "/"
		}
		if canon_c := canonical_realpath(parent); canon_c != nil {
			defer posix.free(canon_c)
			b := strings.builder_make(context.temp_allocator)
			strings.write_string(&b, strings.trim_right(string(canon_c), "/"))
			for i := len(tail) - 1; i >= 0; i -= 1 {
				strings.write_byte(&b, '/')
				strings.write_string(&b, tail[i])
			}
			res := strings.to_string(b)
			if len(res) == 0 {
				return "/", true
			}
			return res, true
		}
		cur = parent
	}
	return "", false
}

// link_targets_keg reports whether an absolute, cleaned symlink target
// belongs to the exact keg dir, matching either the configured spelling
// (when free of ".." segments) or the physically resolved one.
link_targets_keg :: proc(abs_target, keg_dir: string) -> bool {
	if len(abs_target) == 0 || len(keg_dir) == 0 {
		return false
	}
	// Lexical normalization is safe only when keg_dir has no ".."
	// segments; across symlink components, "symlink/.." does not
	// equal the lexical parent.
	if !path_has_dotdot(keg_dir) {
		cleaned_keg, _ := filepath.clean(keg_dir, context.temp_allocator)
		trimmed_keg := strings.trim_right(cleaned_keg, "/")
		dir := fmt.tprintf("%s/", trimmed_keg)
		if abs_target == trimmed_keg || strings.has_prefix(abs_target, dir) {
			return true
		}
	}
	if canon_path, ok := canonical_path_with_tail(keg_dir); ok {
		canon_trimmed := strings.trim_right(canon_path, "/")
		canon_dir := fmt.tprintf("%s/", canon_trimmed)
		return abs_target == canon_trimmed || strings.has_prefix(abs_target, canon_dir)
	}
	return false
}

// resolve_link_physical resolves link_path's raw symlink target
// against the link's own directory, preserving raw ".." segments
// until physical resolution (via realpath on existing prefixes)
// completes. Returns ok=false if resolution cannot complete.
@(private)
resolve_link_physical :: proc(link_path, raw_target: string) -> (string, bool) {
	raw_abs := raw_target if strings.has_prefix(raw_target, "/") else fmt.tprintf("%s/%s", dir_name(link_path), raw_target)
	if !path_has_dotdot(raw_abs) {
		return canonical_path_with_tail(raw_abs)
	}
	if canon_c := canonical_realpath(raw_abs); canon_c != nil {
		defer posix.free(canon_c)
		return strings.clone(string(canon_c), context.temp_allocator), true
	}
	// Resolve left-to-right so "symlink/.." collapses physically even
	// when trailing components (e.g. a deleted keg) do not exist.
	cur := "/"
	parts := strings.split(raw_abs, "/", context.temp_allocator)
	for part in parts {
		if len(part) == 0 || part == "." {
			continue
		}
		if part == ".." {
			if canon_c := canonical_realpath(cur); canon_c != nil {
				cur = strings.clone(string(canon_c), context.temp_allocator)
				posix.free(canon_c)
			}
			if cur == "/" {
				continue
			}
			slash := strings.last_index_byte(cur, '/')
			if slash <= 0 {
				cur = "/"
			} else {
				cur = cur[:slash]
			}
			continue
		}
		next := fmt.tprintf("/%s", part) if cur == "/" else fmt.tprintf("%s/%s", cur, part)
		if canon_c := canonical_realpath(next); canon_c != nil {
			cur = strings.clone(string(canon_c), context.temp_allocator)
			posix.free(canon_c)
		} else {
			cur = next
		}
	}
	return cur, true
}

// link_target_owned evaluates symlink ownership using raw targets so
// both target and keg path are physically resolved whenever either
// carries ".." segments (avoiding mismatches or false matches across
// symlinked ancestors).
@(private)
link_target_owned :: proc(link_path, raw_target, owner_dir, canon_dir: string, exact_keg: bool) -> bool {
	if exact_keg {
		raw_abs := raw_target if strings.has_prefix(raw_target, "/") else fmt.tprintf("%s/%s", dir_name(link_path), raw_target)
		if path_has_dotdot(raw_abs) || path_has_dotdot(owner_dir) {
			if phys_target, ok := resolve_link_physical(link_path, raw_target); ok {
				return link_targets_keg(phys_target, owner_dir)
			}
			return false
		}
	}
	return owned_link_target(resolve_link_absolute(link_path, raw_target), owner_dir, canon_dir, exact_keg)
}

// link_points_to_keg reports whether the symlink at link_path resolves into
// the exact keg dir (spelling-agnostic).
link_points_to_keg :: proc(link_path, keg_dir: string) -> bool {
	target, lerr := os.read_link(link_path, context.temp_allocator)
	if lerr != nil {
		return false
	}
	return link_target_owned(link_path, target, keg_dir, "", true)
}

// remove_owned_link_claim_counter makes claim names unique within
// this process; the PID makes them unique across processes.
@(private)
remove_owned_link_claim_counter: i64

// rename_no_replace_supported probes whether dir's filesystem
// supports atomic no-replace rename, by renaming a scratch file
// within it. conclusive=false when the probe itself could not
// run (scratch creation or an unrelated rename failure): the
// caller then keeps its previous behaviour rather than treating
// an inconclusive probe as proof either way. Parking a working
// keg uses ordinary rename but restoring it requires no-replace
// rename, so a replacement install checks this first and stops
// without touching the keg where restoration could never run.
rename_no_replace_supported :: proc(dir: string) -> (supported, conclusive: bool) {
	scratch, serr := os.create_temp_file(dir, ".ubrew-rename-probe-*")
	if serr != nil {
		return false, false
	}
	src := strings.clone(os.name(scratch), context.temp_allocator)
	_ = os.close(scratch)
	dst := fmt.tprintf("%s.dst", src)
	switch platform.rename_no_replace(src, dst) {
	case .Ok:
		_ = os.remove(dst)
		return true, true
	case .Unsupported:
		_ = os.remove(src)
		return false, true
	case .Exists, .Failed:
		_ = os.remove(src)
		return false, false
	}
	return false, false
}

// remove_owned_link removes link_path only when inspection proves it
// points into keg_dir. Returns false when cleanup is incomplete and
// the keg must be retained: a removal error, or an inspection failure
// that cannot distinguish a missing/foreign link from this keg's link
// (deleting the keg then would leave a dangling link with no recovery
// evidence). Confirmed absence, a confirmed non-symlink entry, and a
// link proven to belong elsewhere are preserved and return true.
//
// The destination is not coordinated by the per-formula lock: two
// formulas shipping the same binary name install concurrently, so a
// competitor can replace link_path between the ownership inspection
// and a plain remove, and the remove would delete the competitor's
// fresh link. The owned link is therefore claimed atomically first
// (no-replace rename to a unique sibling name, which moves whatever
// entry is actually there at that instant), ownership is re-judged
// on the claimed entry, and only a still-owned entry is deleted. A
// claimed foreign entry is renamed back no-replace; if the
// destination was recreated meanwhile, the claimed entry is retained
// beside it and cleanup reports incomplete rather than deleting or
// clobbering either link. Where the filesystem cannot claim
// atomically at all, removal falls back to rechecking ownership
// immediately before a plain unlink (see
// remove_owned_link_unsupported_fallback), so uninstall remains
// possible without bypassing the ownership check.
remove_owned_link :: proc(link_path, keg_dir: string) -> bool {
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	complete, _ := remove_owned_link_matching(link_path, keg_dir, "", true, &index)
	return complete
}

// remove_owned_formula_link is remove_owned_link with formula-wide
// ownership (any keg under formula_dir, trailing-"/" convention, plus
// its canonical spelling), for the unlink_keg_files walk.
remove_owned_formula_link :: proc(link_path, formula_dir, canon_dir: string) -> bool {
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	complete, _ := remove_owned_link_matching(link_path, formula_dir, canon_dir, false, &index)
	return complete
}

// remove_owned_formula_link_indexed is remove_owned_formula_link
// sharing a pass's stranded-claim index, for the unlink walk.
remove_owned_formula_link_indexed :: proc(link_path, formula_dir, canon_dir: string, index: ^Stranded_Claim_Index) -> (complete: bool, stranded_removed: int) {
	return remove_owned_link_matching(link_path, formula_dir, canon_dir, false, index)
}

// owned_link_target judges a resolved symlink target against the
// ownership scope: one exact keg, or a whole formula directory.
owned_link_target :: proc(abs_target, owner_dir, canon_dir: string, exact_keg: bool) -> bool {
	if exact_keg {
		return link_targets_keg(abs_target, owner_dir)
	}
	return link_targets_formula(abs_target, owner_dir, canon_dir)
}

// claim_entry_name names a claim sibling so the displaced entry's
// original path is recoverable after an interruption. The usual
// form encodes it in the name alone:
// `<prefix><pid>-<seq>-<basename>` (encoded=true). A near-NAME_MAX
// basename that would leave no room for the partial-removal
// metadata sibling (`<claim name>.meta`, appended by
// write_partial_claim_metadata when deleting a claimed tree
// fails partway) within the filesystem limit
// instead gets the bounded form `<prefix><pid>-<seq>`
// (encoded=false), which does not embed the basename at all: the
// original basename is then persisted in a durable metadata
// sibling (`<claim name>.meta`, see write_claim_metadata) before
// the entry is moved, and the recovery scanner rejoins the two.
claim_entry_name :: proc(prefix, path: string, seq: i64) -> (name: string, encoded: bool) {
	base := path
	if idx := strings.last_index_byte(path, '/'); idx >= 0 {
		base = path[idx + 1:]
	}
	name = fmt.tprintf("%s%d-%d-%s", prefix, os.get_pid(), seq, base)
	if len(name) + len(CLAIM_METADATA_SUFFIX) > 255 {
		return fmt.tprintf("%s%d-%d", prefix, os.get_pid(), seq), false
	}
	return name, true
}

// claim_name_read_number reads a decimal run at the start of s.
claim_name_read_number :: proc(s: string) -> (value, consumed: int, valid: bool) {
	for consumed < len(s) && s[consumed] >= '0' && s[consumed] <= '9' {
		value = value * 10 + int(s[consumed] - '0')
		consumed += 1
	}
	return value, consumed, consumed > 0
}

// parse_claim_entry_name splits an encoded claim name into
// claiming pid and original basename. The bounded (metadata)
// form reports ok=false; parse_claim_stem_name recognises it.
parse_claim_entry_name :: proc(prefix, name: string) -> (pid: int, base: string, ok: bool) {
	if !strings.has_prefix(name, prefix) {
		return 0, "", false
	}
	rest := name[len(prefix):]
	pid_value, n, valid := claim_name_read_number(rest)
	if !valid || n >= len(rest) || rest[n] != '-' {
		return 0, "", false
	}
	rest = rest[n + 1:]
	_, n, valid = claim_name_read_number(rest)
	if !valid || n >= len(rest) || rest[n] != '-' || n + 1 >= len(rest) {
		return 0, "", false
	}
	return pid_value, rest[n + 1:], true
}

// parse_claim_stem_name recognises exactly the bounded claim form
// `<prefix><pid>-<seq>` (nothing after the sequence), returning
// the claiming pid. A metadata sibling is this name plus
// CLAIM_METADATA_SUFFIX, so stripping that suffix and parsing the
// stem identifies the claim a metadata file belongs to — and an
// encoded claim for a basename ending in ".meta" never parses as
// a stem, so the two forms cannot be confused.
parse_claim_stem_name :: proc(prefix, name: string) -> (pid: int, ok: bool) {
	if !strings.has_prefix(name, prefix) {
		return 0, false
	}
	rest := name[len(prefix):]
	pid_value, n, valid := claim_name_read_number(rest)
	if !valid || n >= len(rest) || rest[n] != '-' {
		return 0, false
	}
	rest = rest[n + 1:]
	_, n, valid = claim_name_read_number(rest)
	if !valid || n != len(rest) {
		return 0, false
	}
	return pid_value, true
}

// Claim metadata for bounded (long-basename) claims: a sibling
// file `<claim name>.meta` holding a header line followed by the
// original basename verbatim (a basename may itself contain
// newlines, so everything after the header is the basename).
CLAIM_METADATA_SUFFIX :: ".meta"
CLAIM_METADATA_HEADER :: "ubrew-claim-meta-v1\n"
// Partial-removal claim metadata (v2): header, decimal basename
// length, basename, then the manifest record digest and the
// digest of what a failed removal left behind, newline
// separated. Written when deleting a claimed copied tree fails
// partway: restoring the remainder and retiring the claim made
// the next pass judge the changed digest as a foreign
// replacement, completing the record (and deleting the
// receipt) with owned files still on disk. The v2 record keeps
// the cleanup obligation attached to the retained claim until
// the remainder is gone; a remainder whose digest no longer
// matches either recorded digest was changed by someone else
// and is preserved as foreign.
CLAIM_METADATA_V2_HEADER :: "ubrew-claim-meta-v2\n"

// claim_destination_dir splits path into its directory ("." for a
// bare basename, "/" for a root entry) and basename.
claim_destination_dir :: proc(path: string) -> (dir, base: string) {
	if idx := strings.last_index_byte(path, '/'); idx >= 0 {
		return path[:idx] if idx > 0 else "/", path[idx + 1:]
	}
	return ".", path
}

// sync_claim_dir fsyncs dir so a directory entry created or
// renamed within it (claim metadata, the claim itself) is durable,
// not merely visible to a later process after a crash.
sync_claim_dir :: proc(dir: string) -> os.Error {
	fd, err := os.open(dir)
	if err != nil {
		return err
	}
	defer os.close(fd)
	return os.sync(fd)
}

// claim_sync_unsupported reports whether a sync failure means the
// filesystem offers no fsync at all (some FUSE/NFS mounts reject
// directory fsync with EINVAL), as opposed to a real I/O failure.
// The written metadata still survives a process crash — the
// interruption recovery exists for — so an unsupported sync does
// not block the claim, exactly as encoded claims never synced;
// any other sync failure aborts before the entry is moved.
claim_sync_unsupported :: proc(err: os.Error) -> bool {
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

// write_claim_metadata durably records base as the original
// basename of the bounded claim at meta_path, before the claimed
// entry is moved: the file is created exclusively (an existing
// metadata file means the claim name is taken, reported as
// .Exist so the caller picks the next sequence rather than
// overwriting another claim's record), written, fsynced, and the
// directory fsynced, so a crash at any later point leaves a
// recovery record at least as durable as the claim rename that
// follows it (where the filesystem offers no fsync, the written
// record still survives a process crash; see
// claim_sync_unsupported). On any other failure the partial file
// is removed and the caller must not move the entry.
write_claim_metadata :: proc(meta_path, dir, base: string) -> os.Error {
	fd, err := os.open(meta_path, os.O_WRONLY | os.O_CREATE | os.O_EXCL, os.Permissions_Default_File)
	if err != nil {
		return err
	}
	content := fmt.tprintf("%s%s", CLAIM_METADATA_HEADER, base)
	written := 0
	for written < len(content) {
		n, werr := os.write(fd, transmute([]byte)content[written:])
		if werr != nil {
			_ = os.close(fd)
			_ = os.remove(meta_path)
			return werr
		}
		if n <= 0 {
			_ = os.close(fd)
			_ = os.remove(meta_path)
			return .Invalid_Write
		}
		written += n
	}
	if serr := os.sync(fd); serr != nil && !claim_sync_unsupported(serr) {
		_ = os.close(fd)
		_ = os.remove(meta_path)
		return serr
	}
	if cerr := os.close(fd); cerr != nil {
		_ = os.remove(meta_path)
		return cerr
	}
	if derr := sync_claim_dir(dir); derr != nil && !claim_sync_unsupported(derr) {
		_ = os.remove(meta_path)
		return derr
	}
	return nil
}

// read_claim_metadata reads and validates a claim metadata file,
// returning the recorded original basename (temp-allocated).
// Anything else — unreadable, not a regular file, wrong header,
// or a basename that is empty, contains a separator or NUL, or
// is "." or ".." — reports ok=false: such a record cannot name
// the destination its claim displaced.
read_claim_metadata :: proc(meta_path: string) -> (base: string, ok: bool) {
	if fi, ferr := os.lstat(meta_path, context.temp_allocator); ferr == nil {
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return "", false
		}
	} else {
		return "", false
	}
	data, rerr := os.read_entire_file(meta_path, context.temp_allocator)
	if rerr != nil {
		return "", false
	}
	defer delete(data, context.temp_allocator)
	content := string(data)
	if strings.has_prefix(content, CLAIM_METADATA_V2_HEADER) {
		partial_base, _, _, partial_ok := parse_partial_claim_metadata(content)
		if !partial_ok {
			return "", false
		}
		base = partial_base
	} else if strings.has_prefix(content, CLAIM_METADATA_HEADER) {
		base = content[len(CLAIM_METADATA_HEADER):]
	} else {
		return "", false
	}
	if len(base) == 0 || len(base) > 4096 || base == "." || base == ".." ||
	   strings.contains(base, "/") || strings.contains(base, "\x00") {
		return "", false
	}
	return strings.clone(base, context.temp_allocator), true
}

// parse_partial_claim_metadata parses v2 claim metadata content
// (see CLAIM_METADATA_V2_HEADER), returning the basename and the
// record/remainder digests. The remainder digest may be empty
// when the remainder could not be digested after the failed
// removal; the record digest must be a valid SHA-256.
@(private)
parse_partial_claim_metadata :: proc(content: string) -> (base, record_digest, remaining_digest: string, ok: bool) {
	if !strings.has_prefix(content, CLAIM_METADATA_V2_HEADER) {
		return "", "", "", false
	}
	rest := content[len(CLAIM_METADATA_V2_HEADER):]
	nl := strings.index_byte(rest, '\n')
	if nl <= 0 {
		return "", "", "", false
	}
	base_len := 0
	for i in 0 ..< nl {
		if rest[i] < '0' || rest[i] > '9' {
			return "", "", "", false
		}
		base_len = base_len * 10 + int(rest[i] - '0')
		if base_len > 4096 {
			return "", "", "", false
		}
	}
	rest = rest[nl + 1:]
	if base_len == 0 || len(rest) < base_len + 1 {
		return "", "", "", false
	}
	base = rest[:base_len]
	rest = rest[base_len:]
	if len(rest) == 0 || rest[0] != '\n' {
		return "", "", "", false
	}
	rest = rest[1:]
	nl = strings.index_byte(rest, '\n')
	if nl < 0 {
		return "", "", "", false
	}
	record_digest = rest[:nl]
	remaining_digest = strings.trim_right(rest[nl + 1:], "\n")
	if !store.is_valid_sha256(record_digest) ||
	   (len(remaining_digest) > 0 && !store.is_valid_sha256(remaining_digest)) {
		return "", "", "", false
	}
	return base, record_digest, remaining_digest, true
}

// read_partial_claim_metadata reads a claim's v2 metadata, if
// any: ok=false for v1/absent/unreadable metadata.
@(private)
read_partial_claim_metadata :: proc(meta_path: string) -> (base, record_digest, remaining_digest: string, ok: bool) {
	if len(meta_path) == 0 {
		return "", "", "", false
	}
	if fi, ferr := os.lstat(meta_path, context.temp_allocator); ferr == nil {
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return "", "", "", false
		}
	} else {
		return "", "", "", false
	}
	data, rerr := os.read_entire_file(meta_path, context.temp_allocator)
	if rerr != nil {
		return "", "", "", false
	}
	defer delete(data, context.temp_allocator)
	parsed_base, parsed_record, parsed_remaining, parsed_ok := parse_partial_claim_metadata(string(data))
	if !parsed_ok {
		return "", "", "", false
	}
	return strings.clone(parsed_base, context.temp_allocator),
		strings.clone(parsed_record, context.temp_allocator),
		strings.clone(parsed_remaining, context.temp_allocator), true
}

// write_partial_claim_metadata records the partial-removal
// obligation for the retained claim at claim_path, replacing
// any v1 metadata. It refuses to overwrite an existing entry
// at the metadata path that is not claim metadata for this
// basename (an encoded claim for a basename ending in ".meta"
// can occupy that name): the caller then falls back to
// restoring the remainder. Returns the metadata path.
// write_file_atomic_sync writes content to a unique short temp
// sibling in target_path's directory, syncs it, and renames it
// over target_path so any existing recovery record stays intact
// if writing the replacement fails.
write_file_atomic_sync :: proc(target_path, content: string) -> bool {
	dir, _ := claim_destination_dir(target_path)
	f, ferr := os.create_temp_file(dir, ".ubrew-meta-*")
	if ferr != nil {
		return false
	}
	tmp_path := strings.clone(os.name(f), context.allocator)
	defer delete(tmp_path, context.allocator)
	closed := false
	promoted := false
	defer if !closed {
		_ = os.close(f)
	}
	defer if !promoted {
		_ = os.remove(tmp_path)
	}
	if _, werr := os.write_string(f, content); werr != nil {
		return false
	}
	if serr := os.sync(f); serr != nil && !claim_sync_unsupported(serr) {
		return false
	}
	if cerr := os.close(f); cerr != nil {
		closed = true
		return false
	}
	closed = true
	if rerr := os.rename(tmp_path, target_path); rerr != nil {
		return false
	}
	promoted = true
	if serr := sync_claim_dir(dir); serr != nil && !claim_sync_unsupported(serr) {
		return false
	}
	return true
}

@(private)
write_partial_claim_metadata :: proc(claim_path, base, record_digest, remaining_digest: string) -> (string, bool) {
	meta_path := fmt.tprintf("%s%s", claim_path, CLAIM_METADATA_SUFFIX)
	if fi, ferr := os.lstat(meta_path, context.temp_allocator); ferr == nil {
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return "", false
		}
		if existing_base, existing_ok := read_claim_metadata(meta_path); !existing_ok || existing_base != base {
			return "", false
		}
	} else if ferr != .Not_Exist {
		return "", false
	}
	content := fmt.tprintf("%s%d\n%s\n%s\n%s\n", CLAIM_METADATA_V2_HEADER, len(base), base, record_digest, remaining_digest)
	if !write_file_atomic_sync(meta_path, content) {
		return "", false
	}
	return meta_path, true
}

// Partial-removal marker for filesystems without atomic claim:
// the remainder stays at its destination, so the obligation is
// a validated sibling marker instead of claim metadata. The
// name is keyed by the encoded basename (bounded, unambiguous);
// content is the v2 header form without a basename (the marker
// name already keys it): record digest, remainder digest.
PARTIAL_REMOVE_MARKER_PREFIX :: ".ubrew-partial-remove-"

@(private)
partial_remove_marker_path :: proc(path: string) -> string {
	dir, base := claim_destination_dir(path)
	name := fmt.tprintf("%s%s", PARTIAL_REMOVE_MARKER_PREFIX, lock_key_encode(base, 200))
	switch dir {
	case ".":
		return name
	case "/":
		return fmt.tprintf("/%s", name)
	case:
		return fmt.tprintf("%s/%s", dir, name)
	}
}

@(private)
write_partial_remove_marker :: proc(path, record_digest, remaining_digest: string) -> bool {
	marker_path := partial_remove_marker_path(path)
	if fi, ferr := os.lstat(marker_path, context.temp_allocator); ferr == nil {
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return false
		}
		if _, _, existing_ok := read_partial_remove_marker(path); !existing_ok {
			return false // not our marker: never overwrite it
		}
	} else if ferr != .Not_Exist {
		return false
	}
	content := fmt.tprintf("%s%s\n%s\n", CLAIM_METADATA_V2_HEADER, record_digest, remaining_digest)
	return write_file_atomic_sync(marker_path, content)
}

@(private)
read_partial_remove_marker :: proc(path: string) -> (record_digest, remaining_digest: string, ok: bool) {
	marker_path := partial_remove_marker_path(path)
	if fi, ferr := os.lstat(marker_path, context.temp_allocator); ferr == nil {
		is_regular := fi.type == .Regular
		os.file_info_delete(fi, context.temp_allocator)
		if !is_regular {
			return "", "", false
		}
	} else {
		return "", "", false
	}
	data, rerr := os.read_entire_file(marker_path, context.temp_allocator)
	if rerr != nil {
		return "", "", false
	}
	defer delete(data, context.temp_allocator)
	content := string(data)
	if !strings.has_prefix(content, CLAIM_METADATA_V2_HEADER) {
		return "", "", false
	}
	rest := content[len(CLAIM_METADATA_V2_HEADER):]
	nl := strings.index_byte(rest, '\n')
	if nl < 0 {
		return "", "", false
	}
	record_digest = strings.clone(rest[:nl], context.temp_allocator)
	remaining_digest = strings.clone(strings.trim_right(rest[nl + 1:], "\n"), context.temp_allocator)
	if !store.is_valid_sha256(record_digest) ||
	   (len(remaining_digest) > 0 && !store.is_valid_sha256(remaining_digest)) {
		return "", "", false
	}
	return record_digest, remaining_digest, true
}

@(private)
remove_partial_remove_marker :: proc(path: string) -> bool {
	if rerr := os.remove(partial_remove_marker_path(path)); rerr != nil && rerr != .Not_Exist {
		return false
	}
	return true
}

// remove_claim_metadata deletes a settled claim's metadata file
// ("" for encoded claims, which have none). Confirmed absence is
// success — a concurrent recoverer may have cleaned it — while
// any other failure reports false so the pass stays incomplete
// and a retry's orphan-metadata recovery can finish the cleanup.
remove_claim_metadata :: proc(meta_path: string) -> bool {
	if len(meta_path) == 0 {
		return true
	}
	if rerr := os.remove(meta_path); rerr != nil && rerr != .Not_Exist {
		fmt.eprintf("Warning: could not remove claim metadata %s: %v\n", meta_path, rerr)
		return false
	}
	return true
}

// claim_pid_alive reports whether pid may still be running its
// claim: signal 0 succeeding, or failing for a reason other than
// no-such-process (EPERM, pid reuse), both count as alive and
// merely defer recovery.
claim_pid_alive :: proc(pid: int) -> bool {
	if pid <= 0 {
		return false
	}
	if pid == os.get_pid() {
		return true
	}
	if posix.kill(posix.pid_t(pid), .NONE) == .OK {
		return true
	}
	return posix.errno() != .ESRCH
}

// Abandoned claims: claims this process created whose operation
// has completed while the claim (or its metadata record) is
// still retained beside its destination, e.g. restoration
// refused because a competitor recreated the destination. A
// live PID alone does not prove a claim operation is still
// active, so the stranded-claim scanner must distinguish these
// from claims another thread is still judging: only claims
// registered here (keyed by claim basename, unique by pid+seq)
// may be recovered while their pid is this process. Active
// claims are never registered, so recovery can never touch one.
@(private)
abandoned_claims_mu: sync.Mutex
@(private)
abandoned_claims: map[string]bool

@(private)
claim_basename :: proc(path: string) -> string {
	if idx := strings.last_index_byte(path, '/'); idx >= 0 {
		return path[idx + 1:]
	}
	return path
}

// note_claim_operation_complete registers claim_path as abandoned
// when the completed operation retained it (or its metadata), and
// unregisters it when nothing remains. Deferred by the claiming
// operations so every return path is covered.
@(private)
note_claim_operation_complete :: proc(claim_path, meta_path: string) {
	retained := false
	if _, err := os.lstat(claim_path, context.temp_allocator); err != .Not_Exist {
		retained = true
	}
	if len(meta_path) > 0 {
		if _, err := os.lstat(meta_path, context.temp_allocator); err != .Not_Exist {
			retained = true
		}
	}
	if !retained {
		unregister_claim_publication(claim_path)
	}
	sync.guard(&abandoned_claims_mu)
	if abandoned_claims == nil {
		// Process-lifetime registry: heap allocator, not the
		// caller's (test-tracked) context allocator.
		abandoned_claims = make(map[string]bool, runtime.heap_allocator())
	}
	name := claim_basename(claim_path)
	if retained {
		if name not_in abandoned_claims {
			abandoned_claims[strings.clone(name, runtime.heap_allocator())] = true
		}
	} else if name in abandoned_claims {
		for key in abandoned_claims {
			if key == name {
				delete_key(&abandoned_claims, key)
				delete(key, runtime.heap_allocator())
				break
			}
		}
	}
}

// claim_abandoned_by_this_process reports whether the claim named
// claim_name (a basename or metadata stem) was retained by a
// completed operation in this process.
@(private)
claim_abandoned_by_this_process :: proc(claim_name: string) -> bool {
	sync.guard(&abandoned_claims_mu)
	return claim_name in abandoned_claims
}

// claim_recoverable_pid reports whether a claim by pid may be
// recovered now: the claimer is dead, or it is this process and
// the claim was abandoned by a completed operation.
@(private)
claim_recoverable_pid :: proc(pid: int, claim_name: string) -> bool {
	if pid == os.get_pid() {
		return claim_abandoned_by_this_process(claim_name)
	}
	return !claim_pid_alive(pid)
}

Claim_Recovery_Mode :: enum {
	Owned_Remove,
	Replaceable,
}

// Stranded_Claim is one claim found by a directory scan, indexed
// by destination directory, claim prefix and the original
// basename — encoded in the claim name, or recorded in its
// metadata sibling for a bounded long-basename claim (whose claim
// entry may already be gone, leaving orphan metadata that
// recovery settles by removing the record). A recoverable claim
// (dead claimer, or this process's abandoned claim) is settled by
// recovery; an active claim (live claimer) is tracked separately
// via the active flag purely for the cleanup-completion decision:
// recovery never deletes, restores or otherwise mutates it, but
// its contents can still keep cleanup incomplete (see
// active_claim_complete), since the claimer may yet restore an
// owned link the caller would otherwise delete the keg beneath.
Stranded_Claim :: struct {
	dir:        string, // owned clone
	claim_path: string, // owned clone
	meta_path:  string, // owned clone, "" for encoded claims
	prefix:     string, // claim-name prefix literal
	base:       string, // owned clone of the original basename
	active:     bool,   // live claimer: judge read-only, never settle
	settled:    bool,   // deleted, restored, or confirmed vanished
}

// Stranded_Claim_Index is the per-pass stranded-claim cache: each
// destination directory is enumerated at most once per link/unlink
// pass (both claim prefixes in the same scan), and recovery for a
// path consults the index by basename instead of rescanning the
// whole directory for every owned-link removal or replacement,
// which was quadratic in the number of links sharing a directory.
// The index is a snapshot of claims stranded before the pass
// reached each directory, refreshed when a recovery decision
// for an absent destination finds the directory changed since
// the scan (a claim published after the scan must not be
// missed: see ensure_stranded_claims_scanned). It is
// deliberately per-pass state, never a global: parallel installs
// run link passes concurrently in-process on shared prefix
// directories, so each pass owns its index outright.
Claim_Dir_Scan :: struct {
	conclusive: bool,      // enumeration conclusive
	mtime:      time.Time, // directory mtime at scan time
	mtime_ok:   bool,
}

Stranded_Claim_Index :: struct {
	scanned_dirs: map[string]Claim_Dir_Scan,
	probed_dirs:  map[string]bool, // dirs already probed for no-replace support
	claims:       [dynamic]Stranded_Claim,
	// claims_by_destination indexes claims by destination
	// directory, claim prefix and original basename, so recovery
	// consults only the claims for its own path.
	claims_by_destination: map[string][dynamic]int,
	// unattributable_claims holds "dir\x00prefix" keys where the
	// scan found a bounded claim whose original basename cannot
	// be recovered (metadata missing — a claim stranded by a
	// version without metadata — or unreadable), whether its
	// claimer is dead or still active. Such an entry is hidden
	// beside some destination in that directory, so recovery
	// there reports incomplete rather than complete until it is
	// settled or removed by hand.
	unattributable_claims: map[string]bool,
	dir_scans:    int,
	// rename_no_replace is the atomic-claim primitive; nil means
	// platform.rename_no_replace. It is a field, not a global, so
	// a pass (or a test simulating a filesystem without the
	// primitive) carries its own without racing other passes.
	rename_no_replace: proc(src, dst: string) -> platform.Rename_No_Replace_Result,
	// remove_claim_entry deletes a deletable stranded claim; nil
	// means os.remove. A field for the same reason as
	// rename_no_replace: a test can simulate a concurrent
	// recoverer settling the claim first (restoring its entry
	// and reporting .Not_Exist) without racing other passes.
	remove_claim_entry: proc(path: string) -> os.Error,
	unsupported_warned: bool,
}

stranded_claim_index_init :: proc(index: ^Stranded_Claim_Index) {
	index.scanned_dirs = make(map[string]Claim_Dir_Scan)
	index.probed_dirs = make(map[string]bool)
	index.claims = make([dynamic]Stranded_Claim)
	index.claims_by_destination = make(map[string][dynamic]int)
	index.unattributable_claims = make(map[string]bool)
}

stranded_claim_index_destroy :: proc(index: ^Stranded_Claim_Index) {
	for claim in index.claims {
		delete(claim.dir)
		delete(claim.claim_path)
		delete(claim.meta_path)
		delete(claim.base)
	}
	delete(index.claims)
	for key in index.unattributable_claims {
		delete(key)
	}
	delete(index.unattributable_claims)
	for key, indices in index.claims_by_destination {
		delete(key)
		delete(indices)
	}
	delete(index.claims_by_destination)
	for dir in index.scanned_dirs {
		delete(dir)
	}
	delete(index.scanned_dirs)
	for dir in index.probed_dirs {
		delete(dir)
	}
	delete(index.probed_dirs)
}

// Claim-sequence coordination: a claim's publication, judgement
// and restoration/deletion are one sequence, and a recovery
// completion decision for the same destination directory is
// another. Without coordination, a cleanup pass could scan
// PREFIX/bin, a competing cleanup then claim bin/tool (whose
// target points into the first pass's keg), and the first pass
// reach the now-absent destination with its cached scan missing
// the new claim, report complete and delete its keg; the
// competitor then restores the claimed link, leaving it dangling
// with no recovery marker. Holding a per-directory lock across
// each claim sequence and each recovery decision serializes
// them: recovery either runs first (destination still present,
// judged on its contents) or waits for the claim sequence to
// settle and then re-judges the destination the claimer left
// behind. A claim published after a recovery decision cannot
// hide an owned link either: the destination was absent or
// proven foreign at the decision, and recreating a link into
// the keg being deleted requires that formula's install lock,
// which the deleter holds. The lock is an fcntl advisory lock
// (per-process, released on death) on a file under
// UBREW_ROOT/db/locks keyed by destination directory, plus a
// process-global mutex, since fcntl locks do not serialize
// threads of one process and closing any descriptor would drop
// another thread's lock. Claim sequences never nest (callers run
// claim and recovery as sequential leaf operations), so the
// mutex cannot self-deadlock.
@(private)
claim_sequence_mu: sync.Mutex

// claim_dir_identity returns the one canonical identity of a
// destination directory for claim coordination: the claim lock
// name and the claim registry directory both derive from it, so
// two commands spelling the same directory differently (a
// symlinked UBREW_PREFIX alias, `.`/`..` segments, a relative
// spelling) still exclude each other and find each other's
// registry records instead of keying on the raw spelling. A
// directory that does not exist yet canonicalizes through its
// longest existing ancestor, with the absent tail appended
// lexically, so an absent destination keeps a defined identity
// (and the same one its alias spellings produce) and still
// takes the recovery path it took before. The ancestor walk
// runs on the original spelling, never a lexically cleaned
// one: cleaning first collapses `..` after a symlinked
// component to the wrong directory (`/p/alias/..` with alias ->
// real/sub is /p/real, not /p), splitting the lock and
// registry identities of two spellings of one directory.
// Temp-allocated.
@(private)
claim_dir_identity :: proc(dir: string) -> string {
	suffix := ""
	cur := dir
	for {
		if canon_c := canonical_realpath(cur); canon_c != nil {
			joined := fmt.tprintf("%s%s", string(canon_c), suffix)
			posix.free(canon_c)
			identity, _ := filepath.clean(joined, context.temp_allocator)
			return identity
		}
		parent, base := claim_destination_dir(cur)
		if len(base) == 0 || parent == cur {
			break
		}
		suffix = fmt.tprintf("/%s%s", base, suffix)
		cur = parent
	}
	cleaned, _ := filepath.clean(dir, context.temp_allocator)
	if !filepath.is_abs(cleaned) {
		if absolute, aerr := filepath.abs(cleaned, context.temp_allocator); aerr == nil {
			cleaned = absolute
		}
	}
	return cleaned
}

@(private)
acquire_claim_dir_lock :: proc(dir: string) -> (posix.FD, bool) {
	locks_dir := fmt.tprintf("%s/db/locks", UBREW_ROOT)
	_ = os.make_directory_all(locks_dir, os.perm(0o755))
	lock_path := fmt.tprintf("%s/claim-%s.lock", locks_dir, lock_key_encode(claim_dir_identity(dir), 240))
	fd := posix.open(strings.clone_to_cstring(lock_path, context.temp_allocator), {.RDWR, .CREAT}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd == -1 {
		return -1, false
	}
	fl := posix.flock {
		l_start  = 0,
		l_len    = 0,
		l_pid    = 0,
		l_type   = posix.Lock_Type.WRLCK,
		l_whence = c.short(0), // SEEK_SET
	}
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLKW, &fl) != 0 {
		if posix.errno() != .EINTR {
			posix.close(fd)
			return -1, false
		}
	}
	return fd, true
}

// claim_dir_lock_guard acquires the claim-sequence coordination
// for path's destination directory. The caller must call
// release_claim_dir_lock with the returned fd (or -1) exactly
// once. ok=false means the cross-process lock could not be
// taken; the caller must not proceed uncoordinated.
@(private)
claim_dir_lock_guard :: proc(path: string) -> (fd: posix.FD, ok: bool) {
	sync.mutex_lock(&claim_sequence_mu)
	dir, _ := claim_destination_dir(path)
	fd, ok = acquire_claim_dir_lock(dir)
	if !ok {
		sync.mutex_unlock(&claim_sequence_mu)
		return -1, false
	}
	return fd, true
}

@(private)
release_claim_dir_lock :: proc(fd: posix.FD) {
	if fd != -1 {
		posix.close(fd)
	}
	sync.mutex_unlock(&claim_sequence_mu)
}

// Claim registry: before a claim is published, its claimer
// records it under UBREW_ROOT/db/claims/<dir key>/<claim name>
// with the destination basename as content, and removes the
// record when the claim settles. A recovery decision consults
// the registry for its directory, present destination or not:
// a record naming that destination whose claim this pass's
// index does not know means a claim was published after the
// cached directory scan (its claimer may have died
// mid-sequence), so the directory is rescanned and merged.
// Without a record, the cached scan stands — the pass's own
// claim sequences create and remove their records as they
// settle, so ordinary link/unlink walks keep the
// scan-once-per-directory index instead of rescanning on every
// absent destination. Records are advisory discovery hints:
// the claim entry beside the destination remains the authority,
// and a stale record only costs one rescan.
@(private)
claim_registry_dir :: proc(dir: string) -> string {
	return fmt.tprintf("%s/db/claims/%s", UBREW_ROOT, lock_key_encode(claim_dir_identity(dir), 240))
}

@(private)
claim_registry_path :: proc(dir, claim_name: string) -> string {
	return fmt.tprintf("%s/%s", claim_registry_dir(dir), claim_name)
}

@(private)
register_claim_publication :: proc(dir, claim_name, base: string) -> bool {
	_ = os.make_directory_all(claim_registry_dir(dir), os.perm(0o755))
	return os.write_entire_file(claim_registry_path(dir, claim_name), transmute([]byte)base) == nil
}

@(private)
unregister_claim_publication :: proc(claim_path: string) {
	dir, base := claim_destination_dir(claim_path)
	_ = os.remove(claim_registry_path(dir, base))
}

// registry_unknown_claim_for reports whether the registry holds
// a claim for dir/base that index does not already track
// unsettled. conclusive is false when the registry cannot be
// read, in which case the caller falls back to the directory
// mtime to decide whether the cached scan is stale.
@(private)
registry_unknown_claim_for :: proc(index: ^Stranded_Claim_Index, dir, base: string) -> (found, conclusive: bool) {
	allocator := context.allocator
	infos, err := os.read_directory_by_path(claim_registry_dir(dir), -1, allocator)
	if err != nil {
		return false, err == .Not_Exist
	}
	defer os.file_info_slice_delete(infos, allocator)
	for info in infos {
		content, rerr := os.read_entire_file(fmt.tprintf("%s/%s", claim_registry_dir(dir), info.name), context.temp_allocator)
		if rerr != nil {
			// Only confirmed absence is safe to skip (the
			// record settled between listing and reading).
			// Any other read failure may hide a claim
			// published after the cached scan: report
			// inconclusive so recovery refreshes the scan
			// instead of reusing it and reporting complete
			// cleanup while the claim still holds an owned
			// link.
			if rerr == .Not_Exist {
				continue
			}
			return false, false
		}
		defer delete(content, context.temp_allocator)
		if string(content) != base {
			continue
		}
		known := false
		for claim in index.claims {
			// Directory identity, not raw spelling: a claim
			// indexed under an alias of dir is the same claim
			// the registry record names.
			if !claim.settled && claim_dir_identity(claim.dir) == claim_dir_identity(dir) && claim_basename(claim.claim_path) == info.name {
				known = true
				break
			}
		}
		if !known {
			return true, true
		}
	}
	return false, true
}

// claim_rename runs the index's atomic no-replace rename primitive.
claim_rename :: proc(index: ^Stranded_Claim_Index, src, dst: string) -> platform.Rename_No_Replace_Result {
	if index.rename_no_replace != nil {
		return index.rename_no_replace(src, dst)
	}
	return platform.rename_no_replace(src, dst)
}

// remove_stranded_claim_entry deletes a deletable stranded claim
// through the index's remove primitive (os.remove unless a test
// substituted its own; see remove_claim_entry).
remove_stranded_claim_entry :: proc(index: ^Stranded_Claim_Index, path: string) -> os.Error {
	if index.remove_claim_entry != nil {
		return index.remove_claim_entry(path)
	}
	return os.remove(path)
}

// claim_fallback_allowed reports whether a failed atomic claim may
// fall back to ownership-verified plain unlink. Only Unsupported
// qualifies: the platform layer maps ENOSYS/EINVAL/EOPNOTSUPP
// (ENOTSUP on Darwin) — old kernel or a filesystem without
// no-replace rename — to Unsupported, while permission, ownership
// and other failures stay Failed and must never be bypassed. A
// claim sibling lives in the destination's own directory, so EXDEV
// cannot arise for the claim rename itself.
claim_fallback_allowed :: proc(result: platform.Rename_No_Replace_Result) -> bool {
	return result == .Unsupported
}

// warn_rename_no_replace_unsupported tells the user once per pass
// that atomic claiming is unavailable and the weaker fallback is
// in use, instead of repeating it for every link.
warn_rename_no_replace_unsupported :: proc(index: ^Stranded_Claim_Index) {
	if index.unsupported_warned {
		return
	}
	index.unsupported_warned = true
	fmt.eprintf("Warning: this filesystem does not support atomic no-replace rename; link removal falls back to ownership-verified unlink (ownership is rechecked immediately before each unlink, but a competitor replacing a link in that instant cannot be excluded)\n")
}

// warn_if_rename_no_replace_unsupported probes dir before a pass
// mutates anything, so an unsupported prefix filesystem is known
// (and warned about) before any partial cleanup rather than
// discovered entry by entry. The fallback still gives a supported
// removal path, so this never blocks the pass; an inconclusive
// probe (missing or unwritable dir) stays silent and the first
// actual Unsupported claim warns instead.
warn_if_rename_no_replace_unsupported :: proc(index: ^Stranded_Claim_Index, dir: string) {
	if index.unsupported_warned || len(dir) == 0 || dir in index.probed_dirs {
		return
	}
	index.probed_dirs[strings.clone(dir)] = true
	if supported, conclusive := rename_no_replace_supported(dir); conclusive && !supported {
		warn_rename_no_replace_unsupported(index)
	}
}

// restore_claim renames a claimed entry back to its destination
// without replacing anything recreated there. Where the filesystem
// cannot rename no-replace, it plain-renames only into a
// destination confirmed absent immediately beforehand; the race
// window that reopens (a competitor creating the destination
// between the check and the rename, whose entry the rename would
// replace) exists only on such filesystems, where refusing would
// strand the claimed entry beside its destination forever.
restore_claim :: proc(index: ^Stranded_Claim_Index, claim_path, dst_path: string) -> bool {
	switch claim_rename(index, claim_path, dst_path) {
	case .Ok:
		return true
	case .Unsupported:
		warn_rename_no_replace_unsupported(index)
		if _, ferr := os.lstat(dst_path, context.temp_allocator); ferr == .Not_Exist {
			return os.rename(claim_path, dst_path) == nil
		}
		return false
	case .Exists, .Failed:
		return false
	}
	return false
}

// Claim_Destination_Result is the outcome of claim_destination.
Claim_Destination_Result :: enum {
	Claimed,     // entry moved to claim_path; caller judges and settles it
	Unsupported, // no atomic claim on this filesystem; caller falls back
	Failed,      // claim could not complete; caller re-inspects the destination
	Exhausted,   // every claim name tried was taken
}

// claim_destination atomically claims the entry at path under a
// unique sibling name (see claim_entry_name), for both owned
// removal (.ubrew-remove-) and replacement (.ubrew-repair-). A
// long basename's bounded claim name cannot carry the original
// basename, so its metadata sibling is persisted durably first
// (write_claim_metadata) and only then is the entry moved: a
// crash after the move leaves claim and record together for the
// recovery scanner, and a metadata failure moves nothing. On
// Claimed the caller owns meta_path ("" for encoded claims): it
// removes the record once the claimed entry is settled, and
// keeps it when the entry is retained at claim_path so recovery
// can still attribute it. Every other outcome removes any
// metadata written here, since nothing was displaced.
claim_destination :: proc(index: ^Stranded_Claim_Index, prefix, path: string) -> (claim_path, meta_path: string, result: Claim_Destination_Result) {
	dir, base := claim_destination_dir(path)
	for _ in 0 ..< 16 {
		seq := intrinsics.atomic_add(&remove_owned_link_claim_counter, i64(1))
		claim_name, encoded := claim_entry_name(prefix, path, seq)
		switch dir {
		case ".":
			claim_path = claim_name
		case "/":
			claim_path = fmt.tprintf("/%s", claim_name)
		case:
			claim_path = fmt.tprintf("%s/%s", dir, claim_name)
		}
		meta_path = ""
		if !encoded {
			meta_path = fmt.tprintf("%s%s", claim_path, CLAIM_METADATA_SUFFIX)
			if merr := write_claim_metadata(meta_path, dir, base); merr != nil {
				if merr == .Exist {
					continue // claim name taken; try the next sequence
				}
				fmt.eprintf("Warning: could not persist claim metadata %s for %s: %v\n", meta_path, path, merr)
				return "", "", .Failed
			}
		}
		if !register_claim_publication(dir, claim_name, base) {
			_ = remove_claim_metadata(meta_path)
			fmt.eprintf("Warning: could not register claim %s for %s; retaining for retry\n", claim_path, path)
			return "", "", .Failed
		}
		switch claim_rename(index, path, claim_path) {
		case .Ok:
			if len(meta_path) > 0 {
				// Best effort: the metadata record is already
				// durable, so recovery can attribute the claim
				// even if this directory sync fails; the entry
				// is moved either way and must be judged.
				_ = sync_claim_dir(dir)
			}
			return claim_path, meta_path, .Claimed
		case .Exists:
			unregister_claim_publication(claim_path)
			_ = remove_claim_metadata(meta_path)
			continue // claim name taken; try the next sequence
		case .Unsupported:
			unregister_claim_publication(claim_path)
			_ = remove_claim_metadata(meta_path)
			return "", "", .Unsupported
		case .Failed:
			unregister_claim_publication(claim_path)
			_ = remove_claim_metadata(meta_path)
			return "", "", .Failed
		}
	}
	return "", "", .Exhausted
}

// settle_stranded_claim marks a stranded claim settled once its
// metadata record (if any) is removed. A metadata removal
// failure leaves the claim unsettled so repeat consultation
// retries the cleanup, and reports false so the pass stays
// incomplete meanwhile.
settle_stranded_claim :: proc(claim: ^Stranded_Claim) -> bool {
	if !remove_claim_metadata(claim.meta_path) {
		return false
	}
	claim.settled = true
	note_claim_operation_complete(claim.claim_path, claim.meta_path)
	return true
}

// index_stranded_claim records one claim in the index under its
// destination directory, prefix and basename. active marks a
// live claimer's claim, tracked for the completion decision only
// and never recovered or mutated.
index_stranded_claim :: proc(index: ^Stranded_Claim_Index, dir, claim_name, meta_name, prefix, base: string, active: bool) {
	// A rescan may rediscover a claim already indexed: refresh
	// its active state (the claimer may have died since the
	// first scan) instead of indexing it twice.
	claim_path := fmt.tprintf("%s/%s", dir, claim_name)
	for &existing in index.claims {
		if existing.claim_path == claim_path && !existing.settled {
			existing.active = active
			if len(existing.meta_path) == 0 && len(meta_name) > 0 {
				existing.meta_path = strings.clone(fmt.tprintf("%s/%s", dir, meta_name))
			}
			return
		}
	}
	append(&index.claims, Stranded_Claim{
		dir = strings.clone(dir),
		claim_path = strings.clone(fmt.tprintf("%s/%s", dir, claim_name)),
		meta_path = strings.clone(fmt.tprintf("%s/%s", dir, meta_name)) if len(meta_name) > 0 else "",
		prefix = prefix,
		base = strings.clone(base),
		active = active,
	})
	key := fmt.tprintf("%s\x00%s%s", dir, prefix, base)
	indices, indexed := index.claims_by_destination[key]
	append(&indices, len(index.claims) - 1)
	if indexed {
		index.claims_by_destination[key] = indices
	} else {
		index.claims_by_destination[strings.clone(key)] = indices
	}
}

// note_unattributable_claim records that dir holds a bounded
// claim under prefix whose original basename cannot be
// recovered, warning once per directory and prefix: recovery
// there must report incomplete (see unattributable_claims)
// instead of complete with the displaced entry hidden beside
// its destination, whether the claimer is dead or still active
// and may yet restore it.
note_unattributable_claim :: proc(index: ^Stranded_Claim_Index, dir, prefix, claim_name: string) {
	key := fmt.tprintf("%s\x00%s", dir, prefix)
	if key in index.unattributable_claims {
		return
	}
	index.unattributable_claims[strings.clone(key)] = true
	fmt.eprintf("Warning: claim %s/%s has no readable claim metadata; its original destination cannot be recovered automatically\n", dir, claim_name)
}

// ensure_stranded_claims_scanned enumerates dir once per pass and
// indexes every claim in it (both prefixes): an encoded claim by
// the basename in its name, a bounded long-basename claim by the
// basename in its metadata sibling (indexed even when the claim
// entry itself is already gone, so recovery removes the orphan
// record — or, for a live claimer, so the destination the
// metadata names is not judged complete while the claim is still
// being made). A live claimer's claim is indexed as active:
// tracked for the completion decision, never recovered or
// mutated. A bounded claim whose metadata is missing or
// unreadable cannot be attributed to a destination and is noted
// as unattributable, active or not. It returns false
// when enumeration was inconclusive: recovery for paths in dir
// is then unknown and reported incomplete, and the directory is
// not rescanned within the pass — a retry pass gets a fresh
// index. Confirmed absence is conclusive: no claim can be
// stranded in a directory that does not exist.
ensure_stranded_claims_scanned :: proc(index: ^Stranded_Claim_Index, dir: string, fresh_if_changed := false, force_rescan := false) -> bool {
	if scan, scanned := index.scanned_dirs[dir]; scanned {
		if !scan.conclusive || (!fresh_if_changed && !force_rescan) {
			return scan.conclusive
		}
		if force_rescan {
			// The claim registry names a claim for this
			// directory that the cached scan predates:
			// rescan and merge regardless of mtime.
		} else {
		// A recovery decision for an absent destination must
		// not rely on a scan taken before a competing claim
		// was published into this directory (the claimer may
		// also have died mid-sequence, stranding it). The
		// directory mtime changes on every claim publication,
		// restoration and deletion, so an unchanged mtime
		// proves the cached scan still describes the claims
		// present; a changed (or unstatable) directory is
		// rescanned and merged. Callers hold the claim-dir
		// lock, so no claim sequence can interleave between
		// this check and the decision it feeds.
		if fi, ferr := os.lstat(dir, context.temp_allocator); ferr == nil {
			mtime := fi.modification_time
			os.file_info_delete(fi, context.temp_allocator)
			if scan.mtime_ok && mtime == scan.mtime {
				return true
			}
		} else if ferr == .Not_Exist {
			return true // confirmed absence: nothing stranded
		}
		}
	}
	index.dir_scans += 1
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		conclusive := err == .Not_Exist
		if _, scanned := index.scanned_dirs[dir]; !scanned {
			index.scanned_dirs[strings.clone(dir)] = Claim_Dir_Scan{conclusive = conclusive}
		} else {
			scan := index.scanned_dirs[dir]
			scan.conclusive = conclusive
			index.scanned_dirs[dir] = scan
		}
		return conclusive
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	scan := Claim_Dir_Scan{conclusive = true}
	if fi, ferr := os.lstat(dir, context.temp_allocator); ferr == nil {
		scan.mtime = fi.modification_time
		scan.mtime_ok = true
		os.file_info_delete(fi, context.temp_allocator)
	}
	if _, scanned := index.scanned_dirs[dir]; !scanned {
		index.scanned_dirs[strings.clone(dir)] = scan
	} else {
		index.scanned_dirs[dir] = scan
	}
	// Presence set for rejoining bounded claims with their
	// metadata siblings, whichever the scan reaches first.
	present := make(map[string]bool, context.temp_allocator)
	defer delete(present)
	for info in infos {
		present[info.name] = true
	}
	prefixes := [2]string{".ubrew-remove-", ".ubrew-repair-"}
	for info in infos {
		for prefix in prefixes {
			// A live claimer's claim (including this process's
			// own, possibly active on another thread) is indexed
			// as active, so recovery can judge its contents
			// read-only for the completion decision without ever
			// touching it: excluding it entirely would let
			// cleanup delete a keg whose link the claimer will
			// restore.
			if strings.has_suffix(info.name, CLAIM_METADATA_SUFFIX) {
				stem := info.name[:len(info.name) - len(CLAIM_METADATA_SUFFIX)]
				if pid, stem_ok := parse_claim_stem_name(prefix, stem); stem_ok {
					active := !claim_recoverable_pid(pid, stem)
					base, meta_ok := read_claim_metadata(fmt.tprintf("%s/%s", dir, info.name))
					if meta_ok {
						index_stranded_claim(index, dir, stem, info.name, prefix, base, active)
					} else if stem in present {
						// A displaced entry whose record cannot be
						// read: unattributable. Without the claim
						// entry it is only a partial record from a
						// crash (or a live claimer) before the move,
						// and nothing is hidden yet, so it is left
						// alone.
						note_unattributable_claim(index, dir, prefix, stem)
					}
					continue
				}
				// An encoded claim's partial-removal metadata
				// (v2): the stem parses as an encoded claim and
				// that claim entry is present beside it. Without
				// the stem entry this name is instead an encoded
				// claim for a basename ending in the metadata
				// suffix, judged by the encoded parse below.
				if pid, claim_base, encoded_ok := parse_claim_entry_name(prefix, stem); encoded_ok {
					meta_path := fmt.tprintf("%s/%s", dir, info.name)
					partial_base, _, _, partial_ok := read_partial_claim_metadata(meta_path)
					if stem in present || (partial_ok && partial_base == claim_base) {
						active := !claim_recoverable_pid(pid, stem)
						base := claim_base
						if meta_base, meta_ok := read_claim_metadata(meta_path); meta_ok {
							base = meta_base
						}
						index_stranded_claim(index, dir, stem, info.name, prefix, base, active)
						continue
					}
				}
			}
			if pid, claim_base, ok := parse_claim_entry_name(prefix, info.name); ok {
				active := !claim_recoverable_pid(pid, info.name)
				index_stranded_claim(index, dir, info.name, "", prefix, claim_base, active)
				continue
			}
			if _, stem_ok := parse_claim_stem_name(prefix, info.name); stem_ok {
				if fmt.tprintf("%s%s", info.name, CLAIM_METADATA_SUFFIX) in present {
					continue // indexed (or noted) via its metadata
				}
				// A displaced entry with no metadata record:
				// unattributable whether its claimer is dead or
				// still active and may yet restore it.
				note_unattributable_claim(index, dir, prefix, info.name)
			}
		}
	}
	return true
}

// vanished_claim_destination reclassifies path after a stranded
// claim for it vanished mid-recovery. Vanishing does not prove the
// entry was deleted: another formula's recovery, judging the same
// claim foreign to itself, may have restored it to path between
// this pass reading the claim and removing it, and accepting the
// vanished claim as settled would report cleanup complete with an
// owned link back at the destination — the caller could then
// delete the keg and leave that link dangling. So the destination
// is judged afresh under this pass's mode: confirmed absence is
// settled; a present entry is restored, and is complete only when
// it is proven not this pass's to delete (a foreign or
// non-replaceable link, or a non-symlink), which a replacement
// caller reports as preserved rather than failed. A present
// owned/replaceable link, an uninspectable symlink, or an
// uninspectable destination keeps cleanup incomplete for retry.
@(private)
vanished_claim_destination :: proc(
	path: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool) {
	if target, lerr := os.read_link(path, context.temp_allocator); lerr == nil {
		deletable := false
		switch mode {
		case .Owned_Remove:
			deletable = link_target_owned(path, target, owner_dir, canon_dir, exact_keg)
		case .Replaceable:
			abs := resolve_link_absolute(path, target)
			_, deletable = link_target_replaceable(abs, owner_dir, canon_dir, repair_failed_dir, repair_canon)
		}
		return !deletable, true
	}
	if fi, ferr := os.lstat(path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		// A non-symlink entry is external state to preserve; a
		// symlink whose target cannot be read may still be this
		// pass's owned link.
		return !is_symlink, true
	} else if ferr == .Not_Exist {
		return true, false
	}
	return false, false
}

// settle_vanished_stranded_claim settles a claim that vanished
// mid-recovery only once vanished_claim_destination proves the
// destination settled or preserved. When an entry this pass must
// still settle remains at the destination, the claim (and its
// metadata record, if any) is left unsettled so a repeat
// consultation in the same pass reclassifies the destination
// instead of reporting complete over the restored owned link, and
// the next pass judges that link at its destination.
@(private)
settle_vanished_stranded_claim :: proc(
	claim: ^Stranded_Claim,
	path: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool) {
	complete, restored = vanished_claim_destination(
		path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
	if !complete {
		fmt.eprintf("Warning: stranded claim for %s vanished but the destination could not be proven settled; retaining for retry\n", path)
		return false, restored
	}
	if !settle_stranded_claim(claim) {
		return false, restored
	}
	return true, restored
}

// active_claim_complete judges a live claimer's claim for path
// read-only: the claim and its metadata record are never deleted,
// restored or settled here, but the claimer may still restore the
// entry it holds, so cleanup is complete only when that entry is
// proven not this pass's concern. For owned removal that is a
// proven foreign link or non-symlink: restoring it cannot leave
// a dangling link into the keg being deleted. An owned link, an
// uninspectable symlink, or contents that cannot be inspected at
// all keep cleanup incomplete, retaining the keg for retry. For
// replacement any entry still held beside the destination keeps
// cleanup incomplete, foreign or not: linking, walking or
// preserving over it would commit the selection with the held
// entry hidden beside it, and the claimer's restoration would
// then fail against the recreated destination. A claim entry
// already gone — settled by its claimer since the scan, or a
// metadata record written before the entry was moved — proves
// nothing by itself, so the destination is reclassified exactly
// as for a vanished stranded claim (vanished_claim_destination),
// without settling the active claim or its record.
@(private)
active_claim_complete :: proc(
	claim: ^Stranded_Claim,
	path: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool) {
	if target, lerr := os.read_link(claim.claim_path, context.temp_allocator); lerr == nil {
		if mode == .Replaceable {
			return false, false
		}
		return !link_target_owned(path, target, owner_dir, canon_dir, exact_keg), false
	}
	if fi, ferr := os.lstat(claim.claim_path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if mode == .Replaceable {
			return false, false
		}
		// A non-symlink entry is external state the claimer will
		// restore; a symlink whose target cannot be read may
		// still be this pass's owned link.
		return !is_symlink, false
	} else if ferr == .Not_Exist {
		return vanished_claim_destination(
			path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
	}
	return false, false
}

// recover_stranded_claims finishes claims for path that a dead
// process left behind (interrupted before restoration, or
// restoration refused because the destination was recreated):
// the claim name (or, for a bounded long-basename claim, its
// metadata sibling) records the original basename and claiming
// pid, so a claim whose pid is provably dead can be judged
// exactly as its claimer would have — a deletable entry is
// removed, any other entry is renamed back no-replace, and the
// metadata record is removed once the claim settles. A live
// claimer's active claim for path is never recovered or mutated,
// but is judged read-only (active_claim_complete): cleanup is
// incomplete while it holds an entry this pass must still settle,
// since the claimer may yet restore it. An unattributable
// bounded claim in the same directory and prefix also reports
// incomplete: it hides some destination there, and this path
// cannot be proven not to be it. Claims come from the per-pass
// index (one scan per destination directory), and settled claims
// are marked so repeat consultation for the same path in the same
// pass is a no-op. A claim that vanishes mid-recovery is not
// accepted as settled on that evidence alone: a concurrent
// recoverer may have restored its entry to path instead of
// deleting it, so the destination is reclassified first
// (settle_vanished_stranded_claim). Returns complete=false when
// a stranded entry could not be settled and remains beside path,
// an active claim still holds such an entry, or a vanished
// claim's entry remains at path still owned by this pass,
// restored=true when an entry was put back at path, and the count
// of stranded entries deleted as deletable.
recover_stranded_claims :: proc(
	index: ^Stranded_Claim_Index,
	path, prefix: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool, removed: int) {
	// Serialize with competing claim sequences for this
	// directory (see claim_dir_lock_guard): the completion
	// decision below, and the destination recheck after it,
	// must not interleave with a claim publication/restoration
	// that could restore an owned link after this pass reports
	// complete and its caller deletes the keg.
	lock_fd, lock_ok := claim_dir_lock_guard(path)
	if !lock_ok {
		fmt.eprintf("Warning: could not acquire claim lock for %s; retaining for retry\n", path)
		return false, false, 0
	}
	defer release_claim_dir_lock(lock_fd)
	complete, restored, removed = recover_stranded_claims_locked(
		index, path, prefix, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
	// Re-judge the destination itself under the lock: a claim
	// sequence that settled before this decision may have
	// restored an entry the cached scan never saw (published
	// and restored between the scan and this consultation).
	// For owned removal, a present owned or uninspectable
	// symlink keeps cleanup incomplete so the keg is retained
	// for a retry that removes it at its destination; a proven
	// foreign link or non-symlink is preserved. For
	// replacement, any present entry counts as restored, so a
	// cleared destination that was refilled is preserved, not
	// linked over.
	if target, lerr := os.read_link(path, context.temp_allocator); lerr == nil {
		switch mode {
		case .Owned_Remove:
			if link_target_owned(path, target, owner_dir, canon_dir, exact_keg) {
				complete = false
				restored = true
			}
		case .Replaceable:
			restored = true
		}
	} else if fi, ferr := os.lstat(path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if is_symlink {
			// Uninspectable symlink: may be this pass's link.
			if mode == .Owned_Remove {
				complete = false
			}
			restored = true
		} else if mode == .Replaceable {
			restored = true
		}
	}
	return complete, restored, removed
}

@(private)
recover_stranded_claims_locked :: proc(
	index: ^Stranded_Claim_Index,
	path, prefix: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool, removed: int) {
	dir, base := claim_destination_dir(path)
	// A claim published after the cached scan can hide behind
	// a present destination too: a competing claim sequence
	// may have moved this pass's link into its claim name and
	// a third party then recreated the destination, so the
	// destination reads present (and foreign) while the claim
	// still holds the owned link. Consult the registry
	// regardless of destination presence, refreshing the scan
	// when it names an unknown claim or cannot be read.
	fresh_if_changed := false
	force_rescan := false
	if unknown, conclusive := registry_unknown_claim_for(index, dir, base); unknown {
		force_rescan = true
	} else if !conclusive {
		fresh_if_changed = true
	}
	if !ensure_stranded_claims_scanned(index, dir, fresh_if_changed, force_rescan) {
		return false, false, 0
	}
	complete = fmt.tprintf("%s\x00%s", dir, prefix) not_in index.unattributable_claims
	indices := index.claims_by_destination[fmt.tprintf("%s\x00%s%s", dir, prefix, base)]
	for claim_index in indices {
		claim := &index.claims[claim_index]
		if claim.active {
			// A live claimer's claim: never delete, restore or
			// settle it, but do not report cleanup complete
			// while it may still restore an entry this pass
			// must settle. Rejudged on repeat consultation, as
			// the claimer may settle it meanwhile.
			active_complete, active_restored := active_claim_complete(
				claim, path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
			if !active_complete {
				fmt.eprintf("Warning: active claim %s for %s may still restore its entry; retaining for retry\n", claim.claim_path, path)
				complete = false
			}
			restored = restored || active_restored
			continue
		}
		if claim.settled {
			continue
		}
		claim_path := claim.claim_path
		// A v2 partial-removal claim is a copied artifact's
		// remainder, owned by copied-artifact recovery: its
		// metadata is the only record tying the remainder to
		// the manifest digest. Settling it here as a foreign
		// symlink claim would restore the remainder and delete
		// that metadata, so the next manifest pass would judge
		// the remainder foreign and drop the receipt with owned
		// files still on disk. Leave it pending (incomplete)
		// for recover_copied_artifact_claims. A vanished claim
		// entry falls through to the orphan handling below.
		if partial_base, _, _, partial_ok := read_partial_claim_metadata(claim.meta_path);
		   partial_ok && partial_base == claim.base {
			if _, ferr := os.lstat(claim_path, context.temp_allocator); ferr == nil {
				complete = false
				continue
			}
		}
		target, lerr := os.read_link(claim_path, context.temp_allocator)
		if lerr == nil {
			deletable := false
			switch mode {
			case .Owned_Remove:
				deletable = link_target_owned(path, target, owner_dir, canon_dir, exact_keg)
			case .Replaceable:
				abs := resolve_link_absolute(path, target)
				_, deletable = link_target_replaceable(abs, owner_dir, canon_dir, repair_failed_dir, repair_canon)
			}
			if deletable {
				if rerr := remove_stranded_claim_entry(index, claim_path); rerr == nil {
					if !settle_stranded_claim(claim) {
						complete = false
					}
					removed += 1
				} else if rerr == .Not_Exist {
					// A concurrent recoverer settled it first —
					// but it may have restored the entry to path
					// (judging it foreign to itself) instead of
					// deleting it, so reclassify the destination
					// before accepting the claim as settled.
					vanished_complete, vanished_restored := settle_vanished_stranded_claim(
						claim, path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
					if !vanished_complete {
						complete = false
					}
					restored = restored || vanished_restored
				} else {
					fmt.eprintf("Warning: could not remove stranded claim %s for %s: %v\n", claim_path, path, rerr)
					complete = false
				}
				continue
			}
		}
		// Not proven deletable: restore it, unless it already
		// vanished (a concurrent recoverer settled it) — then
		// the destination is reclassified before the claim is
		// accepted as settled, as for every vanished claim.
		uninspectable := false
		if lerr != nil {
			if fi, ferr := os.lstat(claim_path, context.temp_allocator); ferr == nil {
				uninspectable = fi.type == .Symlink
				os.file_info_delete(fi, context.temp_allocator)
			} else if ferr == .Not_Exist {
				// Already vanished (a concurrent recoverer, or
				// orphan metadata whose claim never landed or
				// was settled before a crash): vanishing alone
				// does not prove the entry was deleted rather
				// than restored to path, so reclassify the
				// destination; only then does removing the
				// metadata record settle it.
				vanished_complete, vanished_restored := settle_vanished_stranded_claim(
					claim, path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
				if !vanished_complete {
					complete = false
				}
				restored = restored || vanished_restored
				continue
			} else {
				uninspectable = true
			}
		}
		if restore_claim(index, claim_path, path) {
			if !settle_stranded_claim(claim) {
				complete = false
			}
			restored = true
			if uninspectable {
				complete = false
			}
		} else if _, ferr := os.lstat(claim_path, context.temp_allocator); ferr == .Not_Exist {
			// Restoration failed because the claim vanished: a
			// concurrent recoverer may have restored its entry
			// to path, so reclassify the destination before
			// accepting the claim as settled.
			vanished_complete, vanished_restored := settle_vanished_stranded_claim(
				claim, path, mode, owner_dir, canon_dir, exact_keg, repair_failed_dir, repair_canon)
			if !vanished_complete {
				complete = false
			}
			restored = restored || vanished_restored
		} else {
			fmt.eprintf("Warning: stranded claim for %s retained at %s\n", path, claim_path)
			complete = false
		}
	}
	return complete, restored, removed
}

// recover_unlink_stranded_claims settles stranded claims for an
// unlink destination under both claim prefixes, judged by unlink
// ownership: an owned link may be stranded under .ubrew-repair-
// (claimed for replacement by a process that died before
// deleting or restoring it) just as under .ubrew-remove-, and
// checking only the removal prefix would report cleanup complete
// with the owned link hidden beside its destination. A stranded
// entry owned by the unlink scope is deleted, any other entry
// is restored, and complete is false when either prefix holds an
// entry that could not be settled.
recover_unlink_stranded_claims :: proc(
	index: ^Stranded_Claim_Index,
	path, owner_dir, canon_dir: string,
	exact_keg: bool,
) -> (complete, restored: bool, removed: int) {
	prefixes := [2]string{".ubrew-remove-", ".ubrew-repair-"}
	complete = true
	for prefix in prefixes {
		recovered, prefix_restored, stranded_removed := recover_stranded_claims(
			index, path, prefix, .Owned_Remove, owner_dir, canon_dir, exact_keg, "", "")
		complete = complete && recovered
		restored = restored || prefix_restored
		removed += stranded_removed
	}
	return complete, restored, removed
}

// recover_link_stranded_claims settles stranded claims for a
// link destination under both claim prefixes, judged by
// replacement ownership: a displaced entry may be stranded
// under .ubrew-remove- (claimed for owned removal by a process
// that died before restoring a competitor's replacement) just
// as under .ubrew-repair-, and checking only the repair prefix
// would link over its destination with the entry still hidden
// beside it, after which recovery can no longer restore it.
// A stranded replaceable entry is deleted, any other entry is
// restored, and complete is false when either prefix holds an
// entry that could not be settled (including an active claim,
// which blocks linking while it may still restore its entry).
recover_link_stranded_claims :: proc(
	index: ^Stranded_Claim_Index,
	path, formula_dir, canon, repair_failed_dir, repair_canon: string,
) -> (complete, restored: bool, removed: int) {
	prefixes := [2]string{".ubrew-repair-", ".ubrew-remove-"}
	complete = true
	for prefix in prefixes {
		recovered, prefix_restored, stranded_removed := recover_stranded_claims(
			index, path, prefix, .Replaceable, formula_dir, canon, false, repair_failed_dir, repair_canon)
		complete = complete && recovered
		restored = restored || prefix_restored
		removed += stranded_removed
	}
	return complete, restored, removed
}

// recover_absent_destination recovers stranded claims for path
// only when the destination is confirmed absent. A dead process
// may have moved a competitor's entry into a claim and died
// before restoring it; skipping an absent destination without
// recovery would report the pass complete with that entry hidden
// beside it. A present or uninspectable destination is left to
// the caller's destination-state branches, which recover after
// removing or preserving the entry actually there. Returns
// complete=false when a stranded entry could not be settled; the
// caller must then fail the entry rather than link, walk or skip
// over the hidden entry. Both modes settle both claim prefixes
// under their ownership (see recover_unlink_stranded_claims and
// recover_link_stranded_claims), not only the prefix passed.
recover_absent_destination :: proc(
	index: ^Stranded_Claim_Index,
	path, prefix: string,
	mode: Claim_Recovery_Mode,
	owner_dir, canon_dir: string,
	exact_keg: bool,
	repair_failed_dir, repair_canon: string,
) -> (complete: bool, removed: int) {
	if fi, ferr := os.lstat(path, context.temp_allocator); ferr == nil {
		os.file_info_delete(fi, context.temp_allocator)
		return true, 0
	} else if ferr != .Not_Exist {
		return true, 0
	}
	if mode == .Owned_Remove {
		recovered, _, stranded_removed := recover_unlink_stranded_claims(
			index, path, owner_dir, canon_dir, exact_keg)
		return recovered, stranded_removed
	}
	recovered, _, stranded_removed := recover_link_stranded_claims(
		index, path, owner_dir, canon_dir, repair_failed_dir, repair_canon)
	return recovered, stranded_removed
}

// recover_link_destination settles stranded claims for a link
// destination being preserved, conflicted or overwritten, under
// both claim prefixes (see recover_link_stranded_claims), so a
// hidden competitor entry beside it is restored or reported
// incomplete instead of silently left behind.
recover_link_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string) -> (complete, restored: bool, removed: int) {
	return recover_link_stranded_claims(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
}

// recover_absent_link_destination is recover_absent_destination
// for a replacement (link) destination.
recover_absent_link_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string) -> (complete: bool, removed: int) {
	return recover_absent_destination(index, dst_path, ".ubrew-repair-", .Replaceable, formula_dir, canon, false, repair_failed_dir, repair_canon)
}

// recover_unlink_destination settles stranded claims for an
// unlink destination being preserved, under both claim prefixes
// judged by unlink ownership (see recover_unlink_stranded_claims).
recover_unlink_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon: string) -> (complete, restored: bool, removed: int) {
	return recover_unlink_stranded_claims(index, dst_path, formula_dir, canon, false)
}

// recover_absent_unlink_destination is recover_absent_destination
// for an unlink destination.
recover_absent_unlink_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon: string) -> (complete: bool, removed: int) {
	return recover_absent_destination(index, dst_path, ".ubrew-remove-", .Owned_Remove, formula_dir, canon, false, "", "")
}

// recover_preserved_link_destination settles stranded claims
// (both prefixes) beside a link destination the pass is preserving or
// reporting as a conflict: stranded replaceable entries count as
// deleted, and an unsettled stranded entry counts as a fatal
// failure beyond any conflict already counted — a hidden
// competitor entry must not let the selection commit as a mere
// conflict warning.
recover_preserved_link_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, deleted, failed: ^int) {
	complete, _, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
	deleted^ += removed
	if !complete {
		failed^ += 1
	}
}

// recover_overwritten_link_destination settles stranded claims
// (both prefixes) after an overwrite removal freed the destination: a
// restored entry is removed too, since overwrite explicitly
// replaces whatever belongs at the destination, and an unsettled
// stranded entry fails the entry instead of being left hidden
// behind the new link or directory. Returns false when the
// caller must not proceed to link or walk the destination.
recover_overwritten_link_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, deleted, failed: ^int) -> bool {
	complete, restored, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
	deleted^ += removed
	if restored {
		if rerr := os.remove(dst_path); rerr != nil {
			fmt.printf("ubrew: failed to remove restored stranded entry %s: %v\n", dst_path, rerr)
			failed^ += 1
			return false
		}
		deleted^ += 1
	}
	if !complete {
		failed^ += 1
		return false
	}
	return true
}

// recover_preserved_unlink_destination settles stranded removal
// claims beside an unlink destination the pass is preserving:
// stranded owned entries count as unlinked, and an unsettled
// stranded entry counts as failed (incomplete cleanup) rather
// than letting the retry report complete with it hidden.
recover_preserved_unlink_destination :: proc(index: ^Stranded_Claim_Index, dst_path, formula_dir, canon: string, unlinked, failed: ^int) {
	complete, _, removed := recover_unlink_destination(index, dst_path, formula_dir, canon)
	unlinked^ += removed
	if !complete {
		failed^ += 1
	}
}

// remove_owned_link_matching removes the owned link at link_path
// and settles any dead claimer's stranded claim for the same path
// under either claim prefix (an owned link stranded under
// .ubrew-repair- is judged by the same unlink ownership),
// consulting the per-pass index instead of rescanning the
// destination directory. stranded_removed counts stranded entries
// deleted as owned, for the caller's unlink counters.
remove_owned_link_matching :: proc(link_path, owner_dir, canon_dir: string, exact_keg: bool, index: ^Stranded_Claim_Index) -> (complete: bool, stranded_removed: int) {
	removed := remove_owned_link_claimed(link_path, owner_dir, canon_dir, exact_keg, index)
	// Settle any dead claimer's stranded claim for this path too:
	// removing the current entry first frees the destination a
	// stranded foreign entry needs for restoration.
	recovered, _, stranded := recover_unlink_stranded_claims(
		index, link_path, owner_dir, canon_dir, exact_keg)
	return removed && recovered, stranded
}

// remove_owned_link_unsupported_fallback is the supported removal
// path where the filesystem cannot claim atomically
// (claim_fallback_allowed): ownership is rechecked immediately
// before a plain unlink, so the ownership check is never bypassed
// — only the atomicity is weaker, in the instant between the
// recheck and the unlink, and only where the filesystem offers no
// atomic primitive. Without it uninstall on such a prefix could
// never satisfy its prerequisite and every retry would retain the
// keg. A foreign or absent entry completes; anything
// uninspectable retains the keg for retry.
remove_owned_link_unsupported_fallback :: proc(link_path, owner_dir, canon_dir: string, exact_keg: bool, index: ^Stranded_Claim_Index) -> bool {
	warn_rename_no_replace_unsupported(index)
	target, lerr := os.read_link(link_path, context.temp_allocator)
	if lerr == nil {
		if !link_target_owned(link_path, target, owner_dir, canon_dir, exact_keg) {
			return true // foreign link: preserved
		}
		if rerr := os.remove(link_path); rerr != nil && rerr != .Not_Exist {
			fmt.eprintf("Warning: could not remove link %s: %v; retaining keg for retry\n", link_path, rerr)
			return false
		}
		return true
	}
	if fi, ferr := os.lstat(link_path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if !is_symlink {
			return true // non-symlink entry: external state
		}
		fmt.eprintf("Warning: could not read link %s: %v; retaining keg for retry\n", link_path, lerr)
		return false
	} else if ferr == .Not_Exist {
		return true // confirmed missing: nothing to remove
	}
	fmt.eprintf("Warning: could not inspect link %s: %v; retaining keg for retry\n", link_path, lerr)
	return false
}

remove_owned_link_claimed :: proc(link_path, owner_dir, canon_dir: string, exact_keg: bool, index: ^Stranded_Claim_Index) -> bool {
	// Claim publication, judgement and restoration/deletion
	// are one coordinated sequence (see claim_dir_lock_guard).
	lock_fd, lock_ok := claim_dir_lock_guard(link_path)
	if !lock_ok {
		fmt.eprintf("Warning: could not acquire claim lock for %s; retaining keg for retry\n", link_path)
		return false
	}
	defer release_claim_dir_lock(lock_fd)
	return remove_owned_link_claimed_locked(link_path, owner_dir, canon_dir, exact_keg, index)
}

@(private)
remove_owned_link_claimed_locked :: proc(link_path, owner_dir, canon_dir: string, exact_keg: bool, index: ^Stranded_Claim_Index) -> bool {
	target, lerr := os.read_link(link_path, context.temp_allocator)
	if lerr != nil {
		if fi, ferr := os.lstat(link_path, context.temp_allocator); ferr == nil {
			is_symlink := fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
			if !is_symlink {
				return true // non-symlink entry: external state
			}
			fmt.eprintf("Warning: could not read link %s: %v; retaining keg for retry\n", link_path, lerr)
			return false
		} else if ferr == .Not_Exist {
			return true // confirmed missing: nothing to remove
		} else {
			fmt.eprintf("Warning: could not inspect link %s: %v; retaining keg for retry\n", link_path, ferr)
			return false
		}
	}
	// Judge ownership from the target just read: re-reading it through
	// link_points_to_keg could fail transiently, and that helper's false
	// would be indistinguishable from foreign ownership, returning true
	// with this keg's link still in place. A foreign link needs no
	// claim: nothing is removed, so a racing replacement is safe.
	if !link_target_owned(link_path, target, owner_dir, canon_dir, exact_keg) {
		return true
	}
	claim_path, meta_path, claim_result := claim_destination(index, ".ubrew-remove-", link_path)
	switch claim_result {
	case .Claimed:
	case .Unsupported:
		return remove_owned_link_unsupported_fallback(link_path, owner_dir, canon_dir, exact_keg, index)
	case .Failed:
		// No atomic claim: a plain remove could delete a
		// competitor's replacement. Re-inspect: confirmed
		// absence or foreign ownership is complete, anything
		// else retains the keg for retry.
		if current, cerr := os.read_link(link_path, context.temp_allocator); cerr == nil {
			if !link_target_owned(link_path, current, owner_dir, canon_dir, exact_keg) {
				return true
			}
		} else if _, ferr := os.lstat(link_path, context.temp_allocator); ferr == .Not_Exist {
			return true
		}
		fmt.eprintf("Warning: could not claim link %s for owned removal; retaining keg for retry\n", link_path)
		return false
	case .Exhausted:
		fmt.eprintf("Warning: could not claim link %s for owned removal; retaining keg for retry\n", link_path)
		return false
	}
	// Function-scope defer (a case-scoped one would run at the
	// switch): register the claim as abandoned iff this
	// operation completes with it retained.
	defer note_claim_operation_complete(claim_path, meta_path)
	claimed_target, claimed_err := os.read_link(claim_path, context.temp_allocator)
	if claimed_err == nil &&
	   link_target_owned(link_path, claimed_target, owner_dir, canon_dir, exact_keg) {
		if rerr := os.remove(claim_path); rerr != nil {
			fmt.eprintf("Warning: could not remove link %s (claimed at %s): %v\n", link_path, claim_path, rerr)
			// Restore the owned link to link_path so the retry
			// judges it at its destination; if restoration also
			// fails, the claim (and its metadata record, for a
			// long basename) is retained for stranded recovery.
			if restore_claim(index, claim_path, link_path) {
				_ = remove_claim_metadata(meta_path)
			} else {
				fmt.eprintf("Warning: claimed link retained at %s\n", claim_path)
			}
			return false
		}
		return remove_claim_metadata(meta_path)
	}
	// The entry actually claimed is foreign, a non-symlink, or
	// uninspectable: it was never proven this keg's to delete. Put it
	// back without replacing anything recreated at the destination.
	// Only a proven non-symlink or proven foreign target completes
	// cleanup; an uninspectable claimed symlink may still be this
	// keg's link, so restoring it reports incomplete and the keg is
	// retained for retry instead of deleted beneath it.
	uninspectable := false
	if claimed_err != nil {
		if fi, ferr := os.lstat(claim_path, context.temp_allocator); ferr == nil {
			uninspectable = fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
		} else {
			uninspectable = true
		}
	}
	if restore_claim(index, claim_path, link_path) {
		return !uninspectable && remove_claim_metadata(meta_path)
	}
	// Retained at the claim name: keep the metadata record so
	// stranded recovery can still attribute the entry.
	fmt.eprintf("Warning: link %s changed during owned removal; displaced entry retained at %s\n", link_path, claim_path)
	return false
}

// Claim_Replaceable_Link_Result is the outcome of claiming a link
// destination for replacement (see claim_replaceable_link).
Claim_Replaceable_Link_Result :: enum {
	Cleared,   // destination is absent; caller may link/walk it
	Preserved, // destination holds an entry that is not replaceable; skip it
	Failed,    // destination state unknown or claim could not complete; retry
}

// claim_replaceable_link clears dst_path for replacement only when
// the entry actually there at claim time is still replaceable
// (link_target_replaceable: same formula, and in repair mode only
// the failed keg). The caller judged replaceability from an earlier
// read, but the destination is not coordinated by this formula's
// lock: a concurrent install/link of another formula shipping the
// same name can replace dst_path between that read and a plain
// remove, and the remove would delete the competitor's fresh link
// (in repair, overwriting the selection repair exists to preserve).
// So the destination is claimed atomically first (no-replace rename
// to a unique sibling, moving whatever entry is actually there),
// replaceability is re-judged on the claimed entry, and only a
// still-replaceable entry is deleted. A claimed foreign,
// other-version, or non-symlink entry is renamed back no-replace
// and reported Preserved; if the destination was recreated
// meanwhile, the claimed entry is retained beside it and the result
// is Failed rather than deleting or clobbering either entry. An
// uninspectable claimed symlink is likewise restored and reported
// Failed: it may still be the replaceable link, so neither deleting
// it nor skipping it as foreign is proven safe. Where the
// filesystem cannot claim atomically, replacement falls back to
// rechecking replaceability immediately before a plain unlink
// (see claim_replaceable_link_unsupported_fallback).
claim_replaceable_link_claimed :: proc(dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, index: ^Stranded_Claim_Index) -> Claim_Replaceable_Link_Result {
	lock_fd, lock_ok := claim_dir_lock_guard(dst_path)
	if !lock_ok {
		fmt.eprintf("Warning: could not acquire claim lock for %s; retaining for retry\n", dst_path)
		return .Failed
	}
	defer release_claim_dir_lock(lock_fd)
	return claim_replaceable_link_claimed_locked(dst_path, formula_dir, canon, repair_failed_dir, repair_canon, index)
}

@(private)
claim_replaceable_link_claimed_locked :: proc(dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, index: ^Stranded_Claim_Index) -> Claim_Replaceable_Link_Result {
	claim_path, meta_path, claim_result := claim_destination(index, ".ubrew-repair-", dst_path)
	switch claim_result {
	case .Claimed:
	case .Unsupported:
		return claim_replaceable_link_unsupported_fallback(dst_path, formula_dir, canon, repair_failed_dir, repair_canon, index)
	case .Failed:
		// No atomic claim: a plain remove could delete a
		// competitor's replacement. Re-inspect: confirmed
		// absence is cleared, a proven non-replaceable link
		// is preserved, anything else fails for retry.
		if current, cerr := os.read_link(dst_path, context.temp_allocator); cerr == nil {
			_, replaceable := link_target_replaceable(resolve_link_absolute(dst_path, current), formula_dir, canon, repair_failed_dir, repair_canon)
			if !replaceable {
				return .Preserved
			}
		} else if _, ferr := os.lstat(dst_path, context.temp_allocator); ferr == .Not_Exist {
			return .Cleared
		}
		fmt.eprintf("Warning: could not claim link %s for replacement; retaining for retry\n", dst_path)
		return .Failed
	case .Exhausted:
		fmt.eprintf("Warning: could not claim link %s for replacement; retaining for retry\n", dst_path)
		return .Failed
	}
	// Function-scope defer (a case-scoped one would run at the
	// switch): register the claim as abandoned iff this
	// operation completes with it retained.
	defer note_claim_operation_complete(claim_path, meta_path)
	claimed_target, claimed_err := os.read_link(claim_path, context.temp_allocator)
	if claimed_err == nil {
		_, replaceable := link_target_replaceable(resolve_link_absolute(dst_path, claimed_target), formula_dir, canon, repair_failed_dir, repair_canon)
		if replaceable {
			if rerr := os.remove(claim_path); rerr != nil {
				fmt.eprintf("Warning: could not remove link %s (claimed at %s): %v\n", dst_path, claim_path, rerr)
				if restore_claim(index, claim_path, dst_path) {
					_ = remove_claim_metadata(meta_path)
				} else {
					// Retained at the claim name, with its
					// metadata record, for stranded recovery.
					fmt.eprintf("Warning: claimed link retained at %s\n", claim_path)
				}
				return .Failed
			}
			return .Cleared if remove_claim_metadata(meta_path) else .Failed
		}
	}
	// The entry actually claimed is not proven replaceable: put it
	// back without replacing anything recreated at the destination.
	uninspectable := false
	if claimed_err != nil {
		if fi, ferr := os.lstat(claim_path, context.temp_allocator); ferr == nil {
			uninspectable = fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
		} else {
			uninspectable = true
		}
	}
	if restore_claim(index, claim_path, dst_path) {
		if uninspectable || !remove_claim_metadata(meta_path) {
			return .Failed
		}
		return .Preserved
	}
	// Retained at the claim name: keep the metadata record so
	// stranded recovery can still attribute the entry.
	fmt.eprintf("Warning: link %s changed during replacement claim; displaced entry retained at %s\n", dst_path, claim_path)
	return .Failed
}

// claim_replaceable_link_unsupported_fallback is the supported
// replacement path where the filesystem cannot claim atomically
// (claim_fallback_allowed): replaceability is rechecked
// immediately before a plain unlink, so the ownership check is
// never bypassed — only the atomicity is weaker, in the instant
// between the recheck and the unlink, and only where the
// filesystem offers no atomic primitive. Without it a replacement
// install on such a prefix could never clear its own links.
claim_replaceable_link_unsupported_fallback :: proc(dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, index: ^Stranded_Claim_Index) -> Claim_Replaceable_Link_Result {
	warn_rename_no_replace_unsupported(index)
	target, lerr := os.read_link(dst_path, context.temp_allocator)
	if lerr == nil {
		_, replaceable := link_target_replaceable(resolve_link_absolute(dst_path, target), formula_dir, canon, repair_failed_dir, repair_canon)
		if !replaceable {
			return .Preserved
		}
		if rerr := os.remove(dst_path); rerr != nil && rerr != .Not_Exist {
			fmt.eprintf("Warning: could not remove link %s: %v; retaining for retry\n", dst_path, rerr)
			return .Failed
		}
		return .Cleared
	}
	if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if !is_symlink {
			return .Preserved // non-symlink entry: never deleted here
		}
		fmt.eprintf("Warning: could not read link %s: %v; retaining for retry\n", dst_path, lerr)
		return .Failed
	} else if ferr == .Not_Exist {
		return .Cleared
	}
	fmt.eprintf("Warning: could not inspect link %s: %v; retaining for retry\n", dst_path, lerr)
	return .Failed
}

// claim_replaceable_link claims dst_path for replacement and
// settles any dead claimer's stranded claim for the same
// destination, consulting the per-pass index instead of
// rescanning the destination directory. stranded_removed counts
// stranded entries deleted as replaceable, for the caller's
// deleted counter.
claim_replaceable_link :: proc(dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, index: ^Stranded_Claim_Index) -> (result: Claim_Replaceable_Link_Result, stranded_removed: int) {
	result = claim_replaceable_link_claimed(dst_path, formula_dir, canon, repair_failed_dir, repair_canon, index)
	// Settle any dead claimer's stranded claim for this
	// destination: a restored foreign entry means the
	// destination is preserved, not cleared, and an unsettled
	// stranded entry fails for retry.
	recovered, restored, stranded := recover_link_stranded_claims(
		index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
	stranded_removed = stranded
	if !recovered {
		return .Failed, stranded_removed
	}
	if restored && result == .Cleared {
		return .Preserved, stranded_removed
	}
	return result, stranded_removed
}

// unlink_keg_bin_links removes staging bin symlinks that point at
// keg_dir. complete is false when any owned link could not be removed
// or inspected, or the keg bin dir could not be enumerated for a
// reason other than absence.
unlink_keg_bin_links :: proc(keg_dir, bin_dir: string, index: ^Stranded_Claim_Index = nil) -> (removed: int, complete: bool) {
	// One index for the whole bin directory: stranded-claim
	// recovery consults it by basename instead of rescanning
	// bin_dir for every staged link. A caller running a larger
	// cleanup pass passes its index so the scan is shared.
	own_index: Stranded_Claim_Index
	idx := index
	if idx == nil {
		stranded_claim_index_init(&own_index)
		idx = &own_index
	}
	// Function-scope defer: a defer inside the if above would
	// destroy the index when that block ends, before the pass.
	defer if idx == &own_index {
		stranded_claim_index_destroy(&own_index)
	}
	warn_if_rename_no_replace_unsupported(idx, bin_dir)
	keg_bin := fmt.tprintf("%s/bin", keg_dir)
	infos, err := os.read_directory_by_path(keg_bin, -1, context.allocator)
	if err != nil {
		if err == .Not_Exist {
			return 0, true // library-only keg: nothing staged
		}
		fmt.eprintf("Warning: could not enumerate %s for link cleanup: %v\n", keg_bin, err)
		return 0, false
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	complete = true
	for info in infos {
		if info.type != .Regular && info.type != .Symlink {
			continue
		}
		dst := fmt.tprintf("%s/%s", bin_dir, info.name)
		was_owned := link_points_to_keg(dst, keg_dir)
		link_complete, stranded_removed := remove_owned_link_matching(dst, keg_dir, "", true, idx)
		removed += stranded_removed
		if !link_complete {
			complete = false
		} else if was_owned {
			removed += 1
		}
	}
	return removed, complete
}

// cleanup_failed_keg_links removes only the links created from a failed keg
// attempt: staging bins, shared-prefix file links, opt links, and the
// linked-keg record, each guarded by an exact target check against keg_dir.
// The failed keg directory must still exist for the file-list walk.
// Returns false when any owned link could not be removed or inspected:
// callers must then retain the keg and its ownership evidence instead
// of deleting it under a surviving dangling link.
cleanup_failed_keg_links :: proc(keg_dir, name, version: string) -> bool {
	if len(keg_dir) == 0 || len(name) == 0 {
		return false
	}
	// One stranded-claim index for the whole cleanup pass, and
	// the no-replace compatibility probe up front, before any
	// partial cleanup: an unsupported prefix filesystem falls
	// back to ownership-verified unlink for every entry below
	// rather than leaving the keg retained forever.
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	warn_if_rename_no_replace_unsupported(&index, PREFIX)
	warn_if_rename_no_replace_unsupported(&index, HOMEBREW_PREFIX)
	complete := true
	if _, bin_complete := unlink_keg_bin_links(keg_dir, fmt.tprintf("%s/bin", PREFIX), &index); !bin_complete {
		complete = false
	}

	keg_prefix := fmt.tprintf("%s/", keg_dir)
	if fi, serr := os.stat(keg_dir, context.temp_allocator); serr == nil {
		is_dir := fi.type == .Directory
		os.file_info_delete(fi, context.temp_allocator)
		if is_dir {
			unlinked, failed := 0, 0
			unlink_keg_files(keg_dir, HOMEBREW_PREFIX, keg_prefix, false, &unlinked, &failed, &index)
			if PREFIX != HOMEBREW_PREFIX {
				unlink_keg_files(keg_dir, PREFIX, keg_prefix, false, &unlinked, &failed, &index)
			}
			if failed > 0 {
				complete = false
			}
		} else {
			complete = false
		}
	} else {
		// Without the keg's file list the prefix links cannot be
		// enumerated; absence here is not proof they are gone.
		fmt.eprintf("Warning: could not inspect keg %s for link cleanup: %v\n", keg_dir, serr)
		complete = false
	}

	opt_dirs := [2]string{
		fmt.tprintf("%s/opt", PREFIX),
		fmt.tprintf("%s/opt", HOMEBREW_PREFIX),
	}
	for opt_dir in opt_dirs {
		if opt_complete, _ := remove_owned_link_matching(fmt.tprintf("%s/%s", opt_dir, name), keg_dir, "", true, &index); !opt_complete {
			complete = false
		}
	}

	record_path := fmt.tprintf("%s/var/homebrew/linked/%s", HOMEBREW_PREFIX, name)
	if record_complete, _ := remove_owned_link_matching(record_path, keg_dir, "", true, &index); !record_complete {
		complete = false
	}
	return complete
}

// ensure_recovery_marker writes the kernel ownership marker for a
// retained incomplete keg when none exists, so deferred recovery can
// prove ownership and retry cleanup instead of the next install's
// already-installed check accepting the keg.
ensure_recovery_marker :: proc(name, version: string) {
	if len(version) == 0 || strings.contains(name, "/") {
		return
	}
	marker := fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, target_marker_name(version))
	if !os.exists(marker) {
		marker_text := target_marker_text(fmt.tprintf("%d", os.get_pid()), version)
		if werr := os.write_entire_file(marker, transmute([]u8)marker_text); werr != nil {
			fmt.eprintf("Warning: failed to write recovery marker %s: %v\n", marker, werr)
		}
	}
}

// remove_failed_keg removes a failed attempt's keg. When removal
// fails, the incomplete keg must not lose its recovery evidence: the
// kernel's ownership marker (.ubrew_target_<version>.active, same
// process) is retained — created here when the kernel did not write
// one — so the kernel cleanup retry and deferred recovery can still
// prove ownership and remove the keg instead of the next install's
// already-installed check accepting it. Returns true when the keg is
// gone.
remove_failed_keg :: proc(keg_dir, name, version: string) -> bool {
	if err := os.remove_all(keg_dir); err != nil {
		fmt.eprintf("Warning: failed to remove incomplete keg %s: %v\n", keg_dir, err)
		ensure_recovery_marker(name, version)
		return false
	}
	return true
}

// should_skip_top_level reports whether a top-level keg entry should be
// excluded from link/unlink passes. Brew never links keg-root metadata
// (INSTALL_RECEIPT.json, TAB_FORMULA.json, sbom.spdx.json, CHANGES.md…)
// nor the .brew/metadata directories. Centralizing the predicate keeps
// link_keg_files and unlink_keg_files in sync.
should_skip_top_level :: proc(name: string, type: os.File_Type) -> bool {
	if type == .Directory && (name == ".brew" || name == "metadata") {
		return true
	}
	if type != .Directory {
		return true // all top-level non-directories are metadata
	}
	return false
}

// count_symlink_exist re-inspects a destination whose symlink
// creation returned Exist: a competing entry appeared between
// link_one's inspection and creation. A proven foreign conflict
// (foreign link or non-symlink, without overwrite) counts in both
// failed and conflicts and is preserved, exactly as if it had
// been present at inspection, so link_selection_committable
// treats it as the permitted warning it is. An exact link to
// src_path or, in repair, a link to another version of this
// formula is likewise preserved without counters, mirroring
// inspection. Everything else — an unreadable symlink, an
// inspection error (including the entry vanishing again), a
// replaceable own-formula entry, or any entry under overwrite,
// which inspection would have removed — stays a fatal
// (failed-only) failure.
@(private)
count_symlink_exist :: proc(src_path, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, overwrite: bool, failed, conflicts: ^int, index: ^Stranded_Claim_Index) {
	// Settle stranded repair claims beside the competing entry
	// first: an unsettled hidden entry is a fatal failure beyond
	// whatever classification the competing entry itself gets.
	if complete, _, _ := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon); !complete {
		failed^ += 1
	}
	if target, lerr := os.read_link(dst_path, context.temp_allocator); lerr == nil {
		abs := resolve_link_absolute(dst_path, target)
		if abs == src_path {
			return // already linked to the exact keg file
		}
		same_formula, replaceable := link_target_replaceable(abs, formula_dir, canon, repair_failed_dir, repair_canon)
		if same_formula && !replaceable && !overwrite {
			return // repair: preserve a link to another version of this formula
		}
		if !same_formula && !overwrite {
			fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
			failed^ += 1
			if conflicts != nil { conflicts^ += 1 }
			return
		}
		fmt.printf("ubrew: failed to symlink %s -> %s: Exist\n", dst_path, src_path)
		failed^ += 1
		return
	} else if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if is_symlink {
			// Existing symlink whose target cannot be read:
			// unknown ownership, preserve and fail, as at
			// inspection.
			fmt.printf("ubrew: could not read symlink %s: %v\n", dst_path, lerr)
			failed^ += 1
			return
		}
		if !overwrite {
			fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
			failed^ += 1
			if conflicts != nil { conflicts^ += 1 }
			return
		}
		fmt.printf("ubrew: failed to symlink %s -> %s: Exist\n", dst_path, src_path)
		failed^ += 1
		return
	} else {
		fmt.printf("ubrew: could not inspect %s: %v\n", dst_path, ferr)
		failed^ += 1
		return
	}
}

// link_keg_files symlinks every regular file and symlink under keg_root
// into prefix, mirroring `brew link`'s file pass. Directories are created
// in the prefix; only files are linked. Links that already point at one of
// this formula's own kegs (formula_dir) are replaced — that is the
// upgrade/reinstall path. Foreign conflicts are replaced only when
// overwrite is set, otherwise they are reported via failed.
// repair_failed_dir, when non-empty, narrows same-formula replacement to
// links resolving inside that keg (the failed attempt's): links to other
// versions of the same formula are preserved as external selections
// instead of being rewritten. Used by post-failure repair, which must not
// clobber a concurrent `brew link`/install that already re-selected a
// different version.
// Must be called after relocate_keg_placeholders; canon_formula_dir
// invariant (trailing "/") is handled internally.
link_keg_files :: proc(keg_root, prefix, formula_dir: string, overwrite, dry_run: bool, linked, deleted, failed: ^int, repair_failed_dir := "", conflicts: ^int = nil) {
	canon := ""
	canon_owned := false
	if canon_c := canonical_realpath(formula_dir); canon_c != nil {
		defer posix.free(canon_c)
		// Clone out of temp allocator: walk() recurses and reuses temp
		// arena via fmt.tprintf/filepath.clean, which would otherwise
		// overwrite the canon buffer mid-traversal.
		canon = strings.clone(fmt.tprintf("%s/", string(canon_c)), context.allocator)
		canon_owned = true
	}
	defer if canon_owned { delete(canon) }

	repair_canon := ""
	repair_canon_owned := false
	if len(repair_failed_dir) > 0 {
		if canon_c := canonical_realpath(repair_failed_dir); canon_c != nil {
			defer posix.free(canon_c)
			repair_canon = strings.clone(fmt.tprintf("%s/", string(canon_c)), context.allocator)
			repair_canon_owned = true
		}
	}
	defer if repair_canon_owned { delete(repair_canon) }

	// One stranded-claim index for the whole pass: each
	// destination directory is scanned at most once, however
	// many links it holds. The no-replace probe runs before any
	// mutation so an unsupported prefix filesystem is known up
	// front; dry runs neither probe nor recover.
	index: Stranded_Claim_Index
	stranded_claim_index_init(&index)
	defer stranded_claim_index_destroy(&index)
	if !dry_run {
		warn_if_rename_no_replace_unsupported(&index, prefix)
	}

	link_one :: proc(src_path, dst_path, formula_dir, canon, repair_failed_dir, repair_canon: string, overwrite, dry_run: bool, linked, deleted, failed, conflicts: ^int, index: ^Stranded_Claim_Index) {
		if !dry_run {
			// An absent destination may hide a dead claimer's
			// stranded entry: recover it before linking over
			// the spot, then judge whatever was restored by
			// the destination-state branches below.
			complete, removed := recover_absent_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
			deleted^ += removed
			if !complete {
				failed^ += 1
				return
			}
		}
		if target, lerr := os.read_link(dst_path, context.temp_allocator); lerr == nil {
			abs := resolve_link_absolute(dst_path, target)
			if abs == src_path {
				if !dry_run {
					recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
				}
				return // already linked to the exact keg file
			}
			same_formula, replaceable := link_target_replaceable(abs, formula_dir, canon, repair_failed_dir, repair_canon)
			if same_formula && !replaceable && !overwrite {
				if !dry_run {
					recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
				}
				return // repair: preserve a link to another version of this formula
			}
			if replaceable || overwrite {
				if dry_run {
					fmt.printf("Would delete: %s\n", dst_path)
					deleted^ += 1
				} else if replaceable && !overwrite {
					// Claim and recheck: the entry now at dst_path
					// may be a competitor's replacement, not the
					// replaceable link just read (see
					// claim_replaceable_link). Overwrite keeps
					// the plain remove: replacing whatever is
					// there is what was explicitly asked for.
					result, stranded_removed := claim_replaceable_link(dst_path, formula_dir, canon, repair_failed_dir, repair_canon, index)
					deleted^ += stranded_removed
					switch result {
					case .Cleared:
						deleted^ += 1
					case .Preserved:
						if len(repair_failed_dir) == 0 {
							// Count it as the foreign conflict it is (as if
							// present at inspection), not a fatal failure:
							// appearing between inspection and claiming
							// must not fail the install.
							failed^ += 1 // competitor's link won; not linked
							if conflicts != nil { conflicts^ += 1 }
						}
						return // repair: preserve the replacement
					case .Failed:
						failed^ += 1
						return
					}
				} else if err := os.remove(dst_path); err != nil {
					fmt.printf("ubrew: failed to remove %s: %v\n", dst_path, err)
					failed^ += 1
					return
				} else {
					deleted^ += 1
					if !recover_overwritten_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed) {
						return
					}
				}
			} else {
				fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
				failed^ += 1
				if conflicts != nil { conflicts^ += 1 }
				if !dry_run {
					recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
				}
				return
			}
		} else if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
			is_symlink := fi.type == .Symlink
			os.file_info_delete(fi, context.temp_allocator)
			if is_symlink {
				// read_link failed on an existing symlink: its target
				// is unknown, so preserve it and count a real (non-
				// conflict) failure, as unlink_keg_files does, so
				// post-failure repair keeps recovery pending instead
				// of treating the destination as a foreign conflict
				// (or removing it under overwrite).
				fmt.printf("ubrew: could not read symlink %s: %v\n", dst_path, lerr)
				failed^ += 1
				if !dry_run {
					_, _, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
					deleted^ += removed
				}
				return
			}
			if !overwrite {
				fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
				failed^ += 1
				if conflicts != nil { conflicts^ += 1 }
				if !dry_run {
					recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
				}
				return
			}
			if dry_run {
				fmt.printf("Would delete: %s\n", dst_path)
				deleted^ += 1
			} else if err := os.remove(dst_path); err != nil {
				fmt.printf("ubrew: failed to remove %s: %v\n", dst_path, err)
				failed^ += 1
				return
			} else {
				deleted^ += 1
				if !recover_overwritten_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed) {
					return
				}
			}
		} else if ferr != .Not_Exist {
			// Destination state unknown: do not link over it.
			fmt.printf("ubrew: could not inspect %s: %v\n", dst_path, ferr)
			failed^ += 1
			if !dry_run {
				_, _, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
				deleted^ += removed
			}
			return
		}

		if dry_run {
			fmt.printf("Would link: %s -> %s\n", dst_path, src_path)
			linked^ += 1
			return
		}
		if serr := os.symlink(src_path, dst_path); serr != nil {
			if serr == .Exist {
				// A competing entry appeared after inspection:
				// classify it as inspection would have (foreign
				// conflict vs fatal) instead of failing the
				// install for a permitted conflict.
				count_symlink_exist(src_path, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, overwrite, failed, conflicts, index)
				return
			}
			fmt.printf("ubrew: failed to symlink %s -> %s: %v\n", dst_path, src_path, serr)
			failed^ += 1
			return
		}
		linked^ += 1
	}

	walk :: proc(src_dir, dst_dir, formula_dir, canon, repair_failed_dir, repair_canon: string, top_level: bool, overwrite, dry_run: bool, linked, deleted, failed, conflicts: ^int, index: ^Stranded_Claim_Index) {
		infos, err := os.read_directory_by_path(src_dir, -1, context.allocator)
		if err != nil {
			// An unreadable subtree (e.g. lib/ or share/) was not
			// relinked: count it as a real failure, not a deliberate
			// foreign-file conflict, so repair retains recovery.
			failed^ += 1
			return
		}
		defer os.file_info_slice_delete(infos, context.allocator)

		for info in infos {
			if top_level && should_skip_top_level(info.name, info.type) {
				continue
			}

			src_path := info.fullpath
			dst_path := fmt.tprintf("%s/%s", dst_dir, info.name)

			if info.type == .Directory {
				if !dry_run {
					// As in link_one: an absent directory
					// destination may hide a dead claimer's
					// stranded entry; recover it before
					// make_directory_all walks over the spot,
					// then judge whatever was restored below.
					complete, removed := recover_absent_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
					deleted^ += removed
					if !complete {
						failed^ += 1
						continue
					}
				}
				if target, lerr := os.read_link(dst_path, context.temp_allocator); lerr == nil {
					abs := resolve_link_absolute(dst_path, target)
					same_formula, replaceable := link_target_replaceable(abs, formula_dir, canon, repair_failed_dir, repair_canon)
					if same_formula && !replaceable && !overwrite {
						if !dry_run {
							recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
						}
						continue // repair: preserve a dir link to another version
					}
					if replaceable || overwrite {
						if dry_run {
							fmt.printf("Would delete: %s\n", dst_path)
							deleted^ += 1
						} else if replaceable && !overwrite {
							// Claim and recheck, as in link_one: the
							// dir link now at dst_path may be a
							// competitor's replacement.
							result, stranded_removed := claim_replaceable_link(dst_path, formula_dir, canon, repair_failed_dir, repair_canon, index)
							deleted^ += stranded_removed
							switch result {
							case .Cleared:
								deleted^ += 1
							case .Preserved:
								if len(repair_failed_dir) == 0 {
									// As in link_one: preserved competitor entry
									// is a foreign conflict, not a fatal failure.
									failed^ += 1 // competitor's link won; not linked
									if conflicts != nil { conflicts^ += 1 }
								}
								continue // repair: preserve the replacement
							case .Failed:
								failed^ += 1
								continue
							}
						} else if err := os.remove(dst_path); err != nil {
							fmt.printf("ubrew: failed to remove %s: %v\n", dst_path, err)
							failed^ += 1
							continue
						} else {
							deleted^ += 1
							if !recover_overwritten_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed) {
								continue
							}
						}
					} else {
						fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
						failed^ += 1
						if conflicts != nil { conflicts^ += 1 }
						if !dry_run {
							recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
						}
						continue
					}
				} else if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
					is_directory := fi.type == .Directory
					is_symlink := fi.type == .Symlink
					os.file_info_delete(fi, context.temp_allocator)
					if is_directory {
						// Confirmed real directory: walk it below.
						// A stranded claim beside it cannot be
						// restored over it, so an unsettled one
						// counts failed while children still link.
						if !dry_run {
							recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
						}
					} else {
						if is_symlink {
							// read_link failed on an existing symlink: never
							// walk through it (children would resolve into
							// its unknown target, possibly another keg).
							// Preserve it and count a real (non-conflict)
							// failure, as unlink_keg_files does, so repair
							// keeps recovery pending. Only a destination
							// lstat confirms is a real directory (or absent)
							// is walked below.
							fmt.printf("ubrew: could not read symlink %s: %v\n", dst_path, lerr)
							failed^ += 1
							if !dry_run {
								_, _, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
								deleted^ += removed
							}
							continue
						}
						if !overwrite {
							fmt.printf("ubrew: conflict! File already exists in prefix: %s\n", dst_path)
							failed^ += 1
							if conflicts != nil { conflicts^ += 1 }
							if !dry_run {
								recover_preserved_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed)
							}
							continue
						}
						if dry_run {
							fmt.printf("Would delete: %s\n", dst_path)
							deleted^ += 1
						} else if err := os.remove(dst_path); err != nil {
							fmt.printf("ubrew: failed to remove %s: %v\n", dst_path, err)
							failed^ += 1
							continue
						} else {
							deleted^ += 1
							if !recover_overwritten_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, deleted, failed) {
								continue
							}
						}
					}
				} else if ferr != .Not_Exist {
					// Destination state unknown: do not walk into it.
					fmt.printf("ubrew: could not inspect %s: %v\n", dst_path, ferr)
					failed^ += 1
					if !dry_run {
						_, _, removed := recover_link_destination(index, dst_path, formula_dir, canon, repair_failed_dir, repair_canon)
						deleted^ += removed
					}
					continue
				}

				if !dry_run {
					_ = os.make_directory_all(dst_path, os.perm(0o755))
				}
				walk(src_path, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, false, overwrite, dry_run, linked, deleted, failed, conflicts, index)
			} else if info.type == .Regular || info.type == .Symlink {
				link_one(src_path, dst_path, formula_dir, canon, repair_failed_dir, repair_canon, overwrite, dry_run, linked, deleted, failed, conflicts, index)
			}
		}
	}

	walk(keg_root, prefix, formula_dir, canon, repair_failed_dir, repair_canon, true, overwrite, dry_run, linked, deleted, failed, conflicts, &index)
}

// unlink_keg_files removes prefix symlinks that point at one of name's
// kegs, using the keg's own file list as the source of truth (the same
// relative paths `brew unlink` would remove). File and directory
// symlinks alike go through ownership-claimed removal
// (remove_owned_formula_link), so a destination replaced by a
// competitor between the ownership check and removal is preserved;
// claim/removal failure counts as failed (incomplete cleanup).
// Absent destinations are checked for a dead claimer's stranded
// claim before being skipped, and preserved destinations settle
// theirs, so a hidden competitor entry is restored or reported
// incomplete instead of the pass reporting complete over it.
unlink_keg_files :: proc(keg_root, prefix, formula_dir: string, dry_run: bool, unlinked, failed: ^int, index: ^Stranded_Claim_Index = nil) {
	canon := ""
	canon_owned := false
	if canon_c := canonical_realpath(formula_dir); canon_c != nil {
		defer posix.free(canon_c)
		canon = strings.clone(fmt.tprintf("%s/", string(canon_c)), context.allocator)
		canon_owned = true
	}
	defer if canon_owned { delete(canon) }

	// One stranded-claim index for the whole pass (shared with a
	// larger cleanup pass when the caller passes one): each
	// destination directory is scanned at most once, however many
	// links it holds. The no-replace probe runs before any
	// mutation; dry runs neither probe nor recover.
	own_index: Stranded_Claim_Index
	idx := index
	if idx == nil {
		stranded_claim_index_init(&own_index)
		idx = &own_index
	}
	// Function-scope defer: a defer inside the if above would
	// destroy the index when that block ends, before the pass.
	defer if idx == &own_index {
		stranded_claim_index_destroy(&own_index)
	}
	if !dry_run {
		warn_if_rename_no_replace_unsupported(idx, prefix)
	}

	walk :: proc(src_dir, dst_dir, formula_dir, canon: string, top_level: bool, dry_run: bool, unlinked, failed: ^int, index: ^Stranded_Claim_Index) {
		infos, err := os.read_directory_by_path(src_dir, -1, context.allocator)
		if err != nil {
			if err != .Not_Exist {
				failed^ += 1
			}
			return
		}
		defer os.file_info_slice_delete(infos, context.allocator)

		for info in infos {
			if top_level && should_skip_top_level(info.name, info.type) {
				continue
			}

			src_path := info.fullpath
			dst_path := fmt.tprintf("%s/%s", dst_dir, info.name)

			if info.type == .Directory {
				if !dry_run {
					// An absent directory destination may hide a
					// dead claimer's stranded entry: recover it
					// before the destination-state branches skip
					// or walk the absent spot, then judge
					// whatever was restored below. An unsettled
					// stranded entry is incomplete cleanup, not
					// a completed unlink.
					complete, removed := recover_absent_unlink_destination(index, dst_path, formula_dir, canon)
					unlinked^ += removed
					if !complete {
						failed^ += 1
						continue
					}
				}
				if target, lerr := os.read_link(dst_path, context.temp_allocator); lerr == nil {
					abs := resolve_link_absolute(dst_path, target)
					if link_targets_formula(abs, formula_dir, canon) {
						if dry_run {
							fmt.printf("Would unlink: %s\n", dst_path)
							unlinked^ += 1
						} else if complete, stranded_removed := remove_owned_formula_link_indexed(dst_path, formula_dir, canon, index); !complete {
							// Ownership-claimed removal: a plain remove
							// after the target check above could delete
							// a competitor's replacement link (different
							// formula lock). Claim failure is incomplete
							// cleanup, reported via failed.
							unlinked^ += stranded_removed
							failed^ += 1
						} else {
							unlinked^ += 1 + stranded_removed
						}
						continue
					}
					if !dry_run {
						recover_preserved_unlink_destination(index, dst_path, formula_dir, canon, unlinked, failed)
					}
					continue
				}
				// dst is not a readable symlink. A confirmed real
				// directory (or absence) is walked; an unreadable
				// symlink must not be walked through (children would
				// resolve into its target) and its ownership is
				// unknown, so count it failed. Other inspection
				// errors are likewise unknown, except absence.
				if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
					is_symlink := fi.type == .Symlink
					is_dir := fi.type == .Directory
					os.file_info_delete(fi, context.temp_allocator)
					if is_symlink {
						failed^ += 1
						if !dry_run {
							_, _, removed := recover_unlink_destination(index, dst_path, formula_dir, canon)
							unlinked^ += removed
						}
						continue
					}
					if !is_dir {
						// Confirmed non-directory (e.g. a foreign regular
						// file where the keg has a directory): nothing of
						// this keg's can live under it, so skip instead of
						// walking into it and failing every child
						// inspection with ENOTDIR. A stranded claim
						// beside it is still settled or reported.
						if !dry_run {
							recover_preserved_unlink_destination(index, dst_path, formula_dir, canon, unlinked, failed)
						}
						continue
					}
				} else if ferr != .Not_Exist {
					failed^ += 1
					if !dry_run {
						_, _, removed := recover_unlink_destination(index, dst_path, formula_dir, canon)
						unlinked^ += removed
					}
					continue
				}
				walk(src_path, dst_path, formula_dir, canon, false, dry_run, unlinked, failed, index)
				if !top_level && !dry_run && os.is_dir(dst_path) {
					if _, lerr := os.read_link(dst_path, context.temp_allocator); lerr != nil {
						_ = os.remove(dst_path)
					}
				}
				if !dry_run {
					// Settle a stranded claim for the directory
					// itself after children and pruning: pruning
					// may have freed the destination a stranded
					// foreign entry needs, and one still beside
					// a surviving directory is incomplete.
					recover_preserved_unlink_destination(index, dst_path, formula_dir, canon, unlinked, failed)
				}
			} else if info.type == .Regular || info.type == .Symlink {
				if !dry_run {
					// As in the directory branch: recover a dead
					// claimer's stranded entry before an absent
					// destination is skipped as nothing to
					// unlink, then judge whatever was restored.
					complete, removed := recover_absent_unlink_destination(index, dst_path, formula_dir, canon)
					unlinked^ += removed
					if !complete {
						failed^ += 1
						continue
					}
				}
				target, lerr := os.read_link(dst_path, context.temp_allocator)
				if lerr != nil {
					// Absent or a foreign regular file is nothing to
					// unlink; an unreadable symlink may be this keg's
					// link, and other inspection errors are unknown.
					if fi, ferr := os.lstat(dst_path, context.temp_allocator); ferr == nil {
						is_symlink := fi.type == .Symlink
						os.file_info_delete(fi, context.temp_allocator)
						if is_symlink {
							failed^ += 1
							if !dry_run {
								_, _, removed := recover_unlink_destination(index, dst_path, formula_dir, canon)
								unlinked^ += removed
							}
						} else if !dry_run {
							recover_preserved_unlink_destination(index, dst_path, formula_dir, canon, unlinked, failed)
						}
					} else if ferr != .Not_Exist {
						failed^ += 1
						if !dry_run {
							_, _, removed := recover_unlink_destination(index, dst_path, formula_dir, canon)
							unlinked^ += removed
						}
					}
					continue
				}
				abs := resolve_link_absolute(dst_path, target)
				if !link_targets_formula(abs, formula_dir, canon) {
					if !dry_run {
						recover_preserved_unlink_destination(index, dst_path, formula_dir, canon, unlinked, failed)
					}
					continue
				}
				if dry_run {
					fmt.printf("Would unlink: %s\n", dst_path)
					unlinked^ += 1
				} else if complete, stranded_removed := remove_owned_formula_link_indexed(dst_path, formula_dir, canon, index); !complete {
					// Ownership-claimed removal, as in the directory
					// symlink branch: never plain-remove a destination
					// a competitor may have replaced since the check.
					unlinked^ += stranded_removed
					failed^ += 1
				} else {
					unlinked^ += 1 + stranded_removed
				}
			}
		}
	}

	walk(keg_root, prefix, formula_dir, canon, true, dry_run, unlinked, failed, idx)
}

// link_keg_bin stages a keg's bin/ binaries into ubrew's own prefix bin.
link_keg_bin :: proc(keg_dir, bin_dir: string) -> bool {
	keg_bin := fmt.tprintf("%s/bin", keg_dir)
	if !os.is_dir(keg_bin) {
		return true
	}
	infos, err := os.read_directory_by_path(keg_bin, -1, context.allocator)
	if err != nil {
		fmt.println("Error reading binary directory.")
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)

	for info in infos {
		if info.type == .Regular || info.type == .Symlink {
			src_file := info.fullpath
			dst_file := fmt.tprintf("%s/%s", bin_dir, info.name)
			os.remove(dst_file)
			sym_err := os.symlink(src_file, dst_file)
			if sym_err != nil {
				fmt.printf("Error linking binary %s: %v\n", info.name, sym_err)
				return false
			}
		}
	}
	return true
}

// write_linked_keg_record writes brew's "linked keg" record at
// $HOMEBREW_PREFIX/var/homebrew/linked/<name>, using brew's own relative
// target so both tools resolve it the same way. This is the record brew's
// upgrade / list / uninstall commands rely on.
write_linked_keg_record :: proc(name, version: string) -> bool {
	linked_dir := fmt.tprintf("%s/var/homebrew/linked", HOMEBREW_PREFIX)
	if !ensure_dir(linked_dir) {
		return false
	}
	link_path := fmt.tprintf("%s/%s", linked_dir, name)
	_ = os.remove(link_path)
	target := fmt.tprintf("../../../Cellar/%s/%s", name, version)
	expected_cellar := fmt.tprintf("%s/Cellar", HOMEBREW_PREFIX)
	if CELLAR_DIR != expected_cellar {
		if rel, err := filepath.rel(linked_dir, fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, version), context.temp_allocator); err == nil {
			target = rel
		} else {
			target = fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, version)
		}
	}
	if err := os.symlink(target, link_path); err != nil {
		fmt.printf("Error: failed to create linked-keg record %s: %v\n", link_path, err)
		return false
	}
	return true
}

// remove_linked_keg_record drops brew's linked-keg record for name.
// Returns false when an existing record could not be removed.
remove_linked_keg_record :: proc(name: string) -> bool {
	link_path := fmt.tprintf("%s/var/homebrew/linked/%s", HOMEBREW_PREFIX, name)
	// lstat, not exists: the record is a symlink that may dangle. Only a
	// confirmed absence skips removal; other stat errors still attempt it.
	fi, lerr := os.lstat(link_path, context.temp_allocator)
	if lerr == nil {
		os.file_info_delete(fi, context.temp_allocator)
	} else if lerr == .Not_Exist {
		return true
	}
	return os.remove(link_path) == nil
}

// remove_linked_keg_record_if_version drops brew's linked-keg
// record for name only when it still points at the exact keg
// name/version, through the claimed owned-link removal: checking
// the version and then removing unconditionally races an
// external replacement (Homebrew does not honor the formula
// lock) and would delete a newer selection's record while its
// keg remains installed. A foreign replacement, a non-symlink
// entry, or confirmed absence completes (preserved); a removal
// or inspection failure returns false so recovery is retained.
remove_linked_keg_record_if_version :: proc(name, version: string) -> bool {
	link_path := fmt.tprintf("%s/var/homebrew/linked/%s", HOMEBREW_PREFIX, name)
	keg_dir := fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, version)
	return remove_owned_link(link_path, keg_dir)
}

// Linked_Keg_Record_State classifies brew's linked-keg record:
// Absent (confirmed missing), Symlink (readable, version known),
// External (a non-symlink entry someone else placed there), or
// Unknown (inspection failed). Repair must not fold Unknown or
// External into "absent": doing so deletes or replaces state it does
// not own, including a selection made after its snapshot.
Linked_Keg_Record_State :: enum {
	Absent,
	Symlink,
	External,
	Unknown,
}

linked_keg_record_state_at :: proc(link_path: string) -> (version: string, state: Linked_Keg_Record_State) {
	fi, lerr := os.lstat(link_path, context.temp_allocator)
	if lerr != nil {
		return "", lerr == .Not_Exist ? .Absent : .Unknown
	}
	is_symlink := fi.type == .Symlink
	os.file_info_delete(fi, context.temp_allocator)
	if !is_symlink {
		return "", .External
	}
	target, err := os.read_link(link_path, context.temp_allocator)
	if err != nil {
		return "", .Unknown
	}
	idx := strings.last_index(target, "/")
	return idx < 0 ? target : target[idx + 1:], .Symlink
}

linked_keg_record_state :: proc(name: string) -> (string, Linked_Keg_Record_State) {
	return linked_keg_record_state_at(fmt.tprintf("%s/var/homebrew/linked/%s", HOMEBREW_PREFIX, name))
}

// linked_keg_record_version returns the version component of the keg
// brew's linked-keg record for name points at, or "" when there is no
// readable record. It works even when the record is dangling — which
// is exactly when callers need to know which keg it used to reference.
// Callers that mutate based on absence must use
// linked_keg_record_state instead: "" alone cannot distinguish a
// missing record from an unreadable or non-symlink one.
linked_keg_record_version :: proc(name: string) -> string {
	version, _ := linked_keg_record_state(name)
	return version
}

// write_opt_links points opt/<name> at the keg in both ubrew's own prefix
// and the Homebrew prefix (Homebrew bottles bake RUNPATHs for
// $HOMEBREW_PREFIX/opt/<name>/..., so the link must exist there for the
// keg's binaries to resolve their dependencies in a shared-Cellar install).
write_opt_links :: proc(name, version: string) -> bool {
	opt_target := fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, version)
	opt_dirs := [2]string{
		fmt.tprintf("%s/opt", PREFIX),
		fmt.tprintf("%s/opt", HOMEBREW_PREFIX),
	}
	for opt_dir in opt_dirs {
		// Linux make_directory_all returns .Exist when the dir already
		// exists (the common case on reinstall); treat that as success.
		if err := os.make_directory_all(opt_dir, os.perm(0o755)); err != nil {
			if err != .Exist {
				fmt.printf("Error: failed to create opt dir %s: %v\n", opt_dir, err)
				return false
			}
		}
		link_path := fmt.tprintf("%s/%s", opt_dir, name)
		_ = os.remove(link_path)
		if err := os.symlink(opt_target, link_path); err != nil {
			fmt.printf("Error: failed to create opt link %s: %v\n", link_path, err)
			return false
		}
	}
	return true
}

// link_selection_committable reports whether a link_keg_files pass
// may commit the new selection (linked-keg record + opt links):
// deliberate foreign conflicts (counted in both failed and
// conflicts) are warnings, but any other failure — a replacement
// claim that could not complete, an uninspectable destination, a
// failed symlink — means shared-prefix links may still target the
// old version, so writing the new selection would report a switch
// that did not happen.
@(private)
link_selection_committable :: proc(failed, conflicts: int) -> bool {
	return failed <= conflicts
}

// link_formula_keg is the single post-install link step for a formula keg:
// ubrew's own staging bin, then brew-parity file linking into the shared
// prefix plus the linked-keg record and opt links. Called by every install
// path (bottle, source, COW materialization, reinstall).
// For keg_only formulae, the shared HOMEBREW_PREFIX pass and linked-keg
// record are skipped (matching `brew install` for keg-only), while staging
// links and opt links are still created.
link_formula_keg :: proc(name, version: string, keg_only: bool = false) -> bool {
	keg_root := fmt.tprintf("%s/%s/%s", CELLAR_DIR, name, version)
	formula_dir := fmt.tprintf("%s/%s/", CELLAR_DIR, name)

	// ubrew's own staging bin
	if !ensure_dir(fmt.tprintf("%s/bin", PREFIX)) {
		return false
	}
	if !link_keg_bin(keg_root, fmt.tprintf("%s/bin", PREFIX)) {
		return false
	}

	if keg_only {
		remove_linked_keg_record(name)
		return write_opt_links(name, version)
	}

	// brew-parity file pass into the shared prefix; deliberate
	// foreign conflicts are warnings, not failures — the install
	// itself succeeded. Any other failure (e.g. a replacement
	// claim the filesystem could not perform) aborts before the
	// linked-keg record and opt links commit a selection the
	// shared-prefix links do not reflect.
	linked, deleted, failed, conflicts := 0, 0, 0, 0
	link_keg_files(keg_root, HOMEBREW_PREFIX, formula_dir, false, false, &linked, &deleted, &failed, "", &conflicts)
	if failed > 0 {
		fmt.printf("==> Warning: %d file(s) could not be linked into %s\n", failed, HOMEBREW_PREFIX)
	}
	if !link_selection_committable(failed, conflicts) {
		fmt.printf("Error: %d file(s) could not be relinked into %s; not recording %s %s as linked\n", failed - conflicts, HOMEBREW_PREFIX, name, version)
		return false
	}
	if deleted > 0 {
		fmt.printf("==> Removed %d stale link(s) from %s\n", deleted, HOMEBREW_PREFIX)
	}
	if linked > 0 {
		fmt.printf("==> Linked %s %s into %s (%d file(s))\n", name, version, HOMEBREW_PREFIX, linked)
	}

	if !write_linked_keg_record(name, version) {
		return false
	}
	return write_opt_links(name, version)
}

// recovery_version_key bounds the version component of a
// recovery filename to max_key bytes: a version that fits is
// used verbatim (the historical spelling every reader
// derives), a longer one is keyed by a truncated head plus a
// hash of the whole version, so distinct long versions still
// get distinct names within NAME_MAX. The full version is
// preserved in the marker content (recovery_marker_text) for
// readers that must recover it from the name alone.
recovery_version_key :: proc(version: string, max_key: int) -> string {
	if len(version) <= max_key {
		return version
	}
	digest := hash.hash_bytes(hash.Algorithm.SHA256, transmute([]u8)version, context.temp_allocator)
	encoded, _ := hex.encode(digest[:8], context.temp_allocator)
	suffix := strings.concatenate({"-", string(encoded)}, context.temp_allocator)
	head := max_key - len(suffix)
	if head < 0 {
		head = 0
	}
	return strings.concatenate({version[:head], suffix}, context.temp_allocator)
}

// Target ownership marker basename: `.ubrew_target_<key>.active`
// stays within NAME_MAX (255) for any version that fits a keg
// directory itself — a 235-byte version previously overflowed
// the marker name (256 bytes) and aborted the install before
// mutation. Every constructor and reader derives the name
// here so they cannot disagree.
target_marker_name :: proc(version: string) -> string {
	return fmt.tprintf(".ubrew_target_%s.active", recovery_version_key(version, 255 - len(".ubrew_target_.active")))
}

// Parked-backup directory and marker basenames, bounded the
// same way: the marker (`.ubrew_bak_<key>.active`) is the
// binding constraint, so both share its key and a reader
// deriving one from the other stays in sync. A 238-byte
// installed version previously overflowed the backup marker
// and aborted a forced switch to a short replacement.
backup_dir_name :: proc(version: string) -> string {
	return fmt.tprintf(".ubrew_bak_%s", recovery_version_key(version, 255 - len(".ubrew_bak_.active")))
}

backup_marker_name :: proc(version: string) -> string {
	return fmt.tprintf("%s.active", backup_dir_name(version))
}

// recovery_marker_text is the ownership marker content: the
// owner PID on the first line, plus the full version on a
// second line when the filename key truncated it, so a reader
// scanning the rack can recover the original version the
// bounded name no longer spells. Ownership checks compare the
// first line only.
recovery_marker_text :: proc(pid, version: string, key: string) -> string {
	if key == version {
		return fmt.tprintf("%s\n", pid)
	}
	return fmt.tprintf("%s\n%s\n", pid, version)
}

target_marker_text :: proc(pid, version: string) -> string {
	return recovery_marker_text(pid, version,
		recovery_version_key(version, 255 - len(".ubrew_target_.active")))
}

backup_marker_text :: proc(pid, version: string) -> string {
	return recovery_marker_text(pid, version,
		recovery_version_key(version, 255 - len(".ubrew_bak_.active")))
}

// marker_owner_pid returns the first line of marker content
// (the owner PID), tolerating the version line
// recovery_marker_text adds for truncated keys.
marker_owner_pid :: proc(content: string) -> string {
	trimmed := strings.trim_space(content)
	if idx := strings.index_byte(trimmed, '\n'); idx >= 0 {
		return strings.trim_space(trimmed[:idx])
	}
	return trimmed
}

DISCARD_MARKER_LINE :: "discard"
DISCARD_OWNED_LINE  :: "owned"

discard_backup_marker_text :: proc(pid, version: string, ubrew_owned := false) -> string {
	key := recovery_version_key(version, 255 - len(".ubrew_bak_.active"))
	if key == version {
		if ubrew_owned {
			return fmt.tprintf("%s\n%s\n%s\n", pid, DISCARD_MARKER_LINE, DISCARD_OWNED_LINE)
		}
		return fmt.tprintf("%s\n%s\n", pid, DISCARD_MARKER_LINE)
	}
	if ubrew_owned {
		return fmt.tprintf("%s\n%s\n%s\n%s\n", pid, version, DISCARD_MARKER_LINE, DISCARD_OWNED_LINE)
	}
	return fmt.tprintf("%s\n%s\n%s\n", pid, version, DISCARD_MARKER_LINE)
}

marker_is_discard :: proc(content: string) -> bool {
	for line in strings.split_lines(content, context.temp_allocator) {
		if strings.trim_space(line) == DISCARD_MARKER_LINE {
			return true
		}
	}
	return false
}

marker_is_discard_owned :: proc(content: string) -> bool {
	for line in strings.split_lines(content, context.temp_allocator) {
		if strings.trim_space(line) == DISCARD_OWNED_LINE {
			return true
		}
	}
	return false
}

// marker_recorded_version returns the full version a marker
// recorded on its second line, or "" when it recorded none
// (the filename key spells the version in full).
marker_recorded_version :: proc(content: string) -> string {
	trimmed := strings.trim_space(content)
	idx := strings.index_byte(trimmed, '\n')
	if idx < 0 {
		return ""
	}
	rest := trimmed[idx + 1:]
	if next := strings.index_byte(rest, '\n'); next >= 0 {
		rest = rest[:next]
	}
	second := strings.trim_space(rest)
	if second == DISCARD_MARKER_LINE {
		return ""
	}
	return second
}

// bottle_stage_prefix names an extraction stage directory inside the
// formula rack. The full basename adds a 10-digit timestamp after this
// prefix and must stay within NAME_MAX (255) even for a version that
// nearly fills it on its own: a long version is keyed by a truncated
// head plus a hash of the whole version, so distinct long versions
// still stage (and clean up) under distinct names. Short versions keep
// their readable form. cleanup_bottle_stages derives the same prefix,
// so attempt stages match either way.
@(private)
bottle_stage_prefix :: proc(version, pid: string, fallback: bool) -> string {
	// Fixed overhead: ".ubrew_stage_" + "_" + "fallback_" (worst
	// case) + pid + "_" + 10-digit timestamp.
	overhead := len(".ubrew_stage_") + 1 + len("fallback_") + len(pid) + 1 + 10
	max_key := 255 - overhead
	key := version
	if len(key) > max_key {
		digest := hash.hash_bytes(hash.Algorithm.SHA256, transmute([]u8)version, context.temp_allocator)
		encoded, _ := hex.encode(digest[:8], context.temp_allocator)
		suffix := strings.concatenate({"-", string(encoded)}, context.temp_allocator)
		head := max_key - len(suffix)
		if head < 0 {
			head = 0
		}
		if head > len(version) {
			head = len(version)
		}
		key = strings.concatenate({version[:head], suffix}, context.temp_allocator)
	}
	return fmt.tprintf(".ubrew_stage_%s_%s%s_", key, "fallback_" if fallback else "", pid)
}

// Remove extraction stages left by this attempt, including a partially
// unpacked archive. Match the whole name so other attempts and kegs survive.
// The name carries only version+PID, so callers must hold the
// formula lock (or be the attempt itself): an active extractor
// reusing the PID for the same version holds that lock, and
// cleaning by name without it could delete its live stage.
// Returns false when cleanup is incomplete — the rack could not be
// enumerated (other than confirmed absence, when no stage can
// remain) or a stage removal failed — so callers retain recovery
// with the original version and PID and a later pass retries this
// exact stage instead of stranding it under a dead attempt's name.
cleanup_bottle_stages :: proc(rack, version, pid: string) -> bool {
	if len(version) == 0 || len(pid) == 0 do return true
	infos, err := os.read_directory_by_path(rack, -1, context.allocator)
	if err != nil {
		if err == .Not_Exist {
			return true
		}
		fmt.eprintf("Warning: could not enumerate %s for extraction stage cleanup: %v\n", rack, err)
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	complete := true
	prefixes := [2]string{bottle_stage_prefix(version, pid, false), bottle_stage_prefix(version, pid, true)}
	for info in infos {
		if info.type != .Directory do continue
		for prefix in prefixes {
			if !strings.has_prefix(info.name, prefix) || len(info.name) == len(prefix) do continue
			timestamp := info.name[len(prefix):]
			digits_only := true
			for ch in timestamp {
				if ch < '0' || ch > '9' {
					digits_only = false
					break
				}
			}
			if !digits_only do continue
			if rem_err := os.remove_all(info.fullpath); rem_err != nil {
				fmt.eprintf("Warning: failed to remove extraction stage %s: %v\n", info.fullpath, rem_err)
				complete = false
			}
			break
		}
	}
	return complete
}

// note_bottle_stage_cleanup removes an extraction stage and
// records failure in complete (when given) instead of discarding
// it: a successful install whose stage removal failed must
// retain a cleanup obligation (see the caller in main.odin),
// or the stage strands with no retry. Confirmed absence (the
// stage was promoted as the keg root) is complete.
@(private)
note_bottle_stage_cleanup :: proc(dir: string, complete: ^bool) {
	if err := os.remove_all(dir); err != nil && err != .Not_Exist {
		fmt.eprintf("Warning: failed to remove extraction stage %s: %v\n", dir, err)
		if complete != nil {
			complete^ = false
		}
	}
}

install_bottle :: proc(f: formula.Formula, prefix: string, on_request: bool, stage_cleanup_complete: ^bool = nil) -> bool {
	fmt.printf("==> Installing bottle: %s %s\n", f.name, f.version)

	if len(f.bottle_url) == 0 {
		fmt.println("Error: No bottle URL available for this platform.")
		return false
	}

	if !ensure_dir(CACHE_DIR) || !ensure_dir(CELLAR_DIR) || !ensure_dir(fmt.tprintf("%s/bin", PREFIX)) {
		fmt.println("Error: run `sudo ubrew init`, then ensure /opt/ubrew and the Cellar are writable by your user.")
		return false
	}

	sha := strings.to_lower(strings.trim_space(f.bottle_sha256), context.temp_allocator)
	cellar_dir := CELLAR_DIR
	keg_dir := fmt.tprintf("%s/%s/%s", cellar_dir, f.name, f.version)

	materialized := false
	if store.store_has_relocated_entry(sha, HOMEBREW_PREFIX) {
		fmt.printf("==> Found cached store entry for %s, materializing via COW...\n", sha[:12])
		_ = store.store_ensure_dir()
		if store.store_materialize_from_relocated(sha, f.name, f.version, HOMEBREW_PREFIX) {
			fmt.printf("==> Materialized %s from store via COW\n", f.name)
			materialized = true
		} else {
			fmt.println("==> COW materialization failed, falling back to full install")
		}
	}

	if !materialized {
		dl_path := fmt.tprintf("%s/%s-%s.bottle.tar.gz", CACHE_DIR, f.name, f.version)
		already_downloaded := os.is_file(dl_path) && sha256_matches(dl_path, f.bottle_sha256)

		if !already_downloaded {
			if f.bottle_size > 0 {
				fmt.printf("==> Downloading bottle (%s): %s\n", formula.format_bytes_human(f.bottle_size), f.bottle_url)
			} else {
				fmt.printf("==> Downloading: %s\n", f.bottle_url)
			}

			if !strings.has_prefix(f.bottle_url, "http://") && !strings.has_prefix(f.bottle_url, "https://") {
				fmt.println("Error: Invalid bottle URL scheme.")
				return false
			}

			if !http.fetch_to_file(f.bottle_url, dl_path, []string{"Authorization: Bearer QQ=="}, show_progress = true, accept_encoding = false) {
				fmt.println("Error: Download failed.")
				return false
			}
		} else {
			fmt.printf("==> Already downloaded: %s\n", dl_path)
		}
		defer os.remove(dl_path)

		if !sha256_matches(dl_path, f.bottle_sha256) {
			fmt.println("Error: SHA256 verification failed for bottle.")
			return false
		}

		if !os.is_dir(prefix) {
			fmt.printf("==> Creating prefix: %s\n", prefix)
		}
		if !ensure_dir(prefix) {
			return false
		}

		formula_cellar_dir := fmt.tprintf("%s/%s", cellar_dir, f.name)
		// Only remove the exact version keg we are about to install, not the
		// entire formula directory — the Cellar is shared with Homebrew and
		// other version kegs must be preserved.
		keg_dir := fmt.tprintf("%s/%s", formula_cellar_dir, f.version)
		stage_pid := fmt.tprintf("%d", os.get_pid())
		stage_dir := fmt.tprintf("%s/%s%d", formula_cellar_dir, bottle_stage_prefix(f.version, stage_pid, false), u32(time.time_to_unix(time.now())))
		_ = os.remove_all(stage_dir)
		defer note_bottle_stage_cleanup(stage_dir, stage_cleanup_complete)
		fmt.printf("==> Unpacking to: %s\n", cellar_dir)
		stage_ok := false
		if ensure_dir(stage_dir) {
			ex_args := []string{"tar", "-xzf", dl_path, "-C", stage_dir}
			if platform.exec_cmd("tar", ex_args) {
				stage_ok = promote_staged_bottle_keg(stage_dir, f.name, f.version, keg_dir)
			}
		}
		if !stage_ok {
			fallback_dir := fmt.tprintf("%s/%s%d", formula_cellar_dir, bottle_stage_prefix(f.version, stage_pid, true), u32(time.time_to_unix(time.now())))
			_ = os.remove_all(fallback_dir)
			defer note_bottle_stage_cleanup(fallback_dir, stage_cleanup_complete)
			if ensure_dir(fallback_dir) && platform.exec_cmd("tar", []string{"tar", "-xzf", dl_path, "--strip-components=2", "-C", fallback_dir}) {
				stage_ok = promote_staged_bottle_keg(fallback_dir, f.name, f.version, keg_dir, already_stripped = true)
			}
			if !stage_ok {
				fmt.println("Error: Extraction failed.")
				return false
			}
		}

	}

	marker_path := fmt.tprintf("%s/.ubrew_relocated", keg_dir)
	already_relocated := os.is_file(marker_path)

	if !already_relocated {
		relocated_bin_count := 0
		if !relocate_keg_binaries(keg_dir, &relocated_bin_count) {
			fmt.println("Error: Keg ELF relocation failed.")
			_ = remove_failed_keg(keg_dir, f.name, f.version)
			return false
		}
		if relocated_bin_count > 0 {
			fmt.printf("==> Relocated %d binary interpreter(s)!\n", relocated_bin_count)
		}
		if !relocate_keg_placeholders(keg_dir) {
			fmt.println("Error: Keg relocation failed.")
			_ = remove_failed_keg(keg_dir, f.name, f.version)
			return false
		}
		if h, err := os.open(marker_path, os.O_CREATE | os.O_WRONLY, os.Permissions_Default_File); err == nil {
			os.close(h)
		}
	}

	// Write install receipt before linking so `autoremove` can
	// distinguish requested installs from dep-only installs, and so a
	// linked keg always carries receipt evidence: recovery treats
	// linked record + opt links + receipt as committed, and a kill
	// between linking and a later receipt write would strand a
	// receipt-less keg autoremove cannot see dependency edges for.
	// A failed receipt write fails the install.
	receipt := Install_Receipt{
		name                = strings.clone(f.name, context.allocator),
		version             = strings.clone(f.version, context.allocator),
		installed_on_request = on_request,
		poured_from_bottle   = true,
		tap                  = strings.clone(f.tap, context.allocator),
		keg_only             = f.keg_only,
		runtime_dependencies = nil,
	}
	defer destroy_install_receipt(receipt)
	if len(f.dependencies) > 0 {
		deps := make([dynamic]string, context.allocator)
		for d in f.dependencies {
			append(&deps, strings.clone(d, context.allocator))
		}
		receipt.runtime_dependencies = deps[:]
	}
	if !write_install_receipt(keg_dir, receipt) {
		fmt.printf("Error: failed to write install receipt for %s %s\n", f.name, f.version)
		_ = remove_failed_keg(keg_dir, f.name, f.version)
		return false
	}
	_ = write_homebrew_tab(keg_dir, f, true, on_request)

	if !link_formula_keg(f.name, f.version, f.keg_only) {
		if cleanup_failed_keg_links(keg_dir, f.name, f.version) {
			_ = remove_failed_keg(keg_dir, f.name, f.version)
		} else {
			// Owned links survive: deleting the keg would leave them
			// dangling with no recovery evidence. Retain keg and
			// marker; kernel/deferred recovery retries cleanup
			// before any parked backup is restored.
			fmt.eprintf("Warning: link cleanup incomplete for %s %s; retaining keg for recovery\n", f.name, f.version)
			ensure_recovery_marker(f.name, f.version)
		}
		return false
	}

	if !materialized && store.is_valid_sha256(sha) {
		_ = store.store_ensure_dir()
		if !os.is_file(marker_path) {
			if h, err := os.open(marker_path, os.O_CREATE | os.O_WRONLY, os.Permissions_Default_File); err == nil {
				os.close(h)
			}
		}
		if store.store_save_relocated_entry(sha, f.name, f.version, HOMEBREW_PREFIX) {
			fmt.printf("==> Saved store entry %s via COW\n", sha[:12])
		}
	}

	fmt.printf("==> Successful installation of %s into %s!\n", f.name, keg_dir)
	return true
}

Build_System :: enum {
	CMake,
	Autotools,
	Meson,
	Make,
	Unknown,
}

detect_build_system :: proc(dir: string) -> Build_System {
	cmake_lists := fmt.tprintf("%s/CMakeLists.txt", dir)
	if os.is_file(cmake_lists) {
		return .CMake
	}
	configure := fmt.tprintf("%s/configure", dir)
	if os.is_file(configure) {
		return .Autotools
	}
	meson_build := fmt.tprintf("%s/meson.build", dir)
	if os.is_file(meson_build) {
		return .Meson
	}
	makefile := fmt.tprintf("%s/Makefile", dir)
	if os.is_file(makefile) {
		return .Make
	}
	makefile_lower := fmt.tprintf("%s/makefile", dir)
	if os.is_file(makefile_lower) {
		return .Make
	}
	return .Unknown
}

find_source_root :: proc(build_dir: string) -> string {
	infos, read_err := os.read_directory_by_path(build_dir, -1, context.temp_allocator)
	if read_err != nil {
		return build_dir
	}

	dir_count := 0
	total_count := 0
	first_dir := ""

	for info in infos {
		total_count += 1
		if os.is_dir(info.fullpath) {
			dir_count += 1
			first_dir = info.fullpath
		}
	}

	if total_count == 1 && dir_count == 1 {
		return first_dir
	}
	return build_dir
}

install_source :: proc(f: formula.Formula, prefix: string, on_request: bool) -> bool {
	fmt.printf("==> Installing %s %s from source\n", f.name, f.version)

	if len(f.source_url) == 0 {
		fmt.println("Error: No source URL available for this formula.")
		return false
	}

	if !ensure_dir(CACHE_DIR) || !ensure_dir(CELLAR_DIR) || !ensure_dir(fmt.tprintf("%s/bin", PREFIX)) {
		fmt.println("Error: run `sudo ubrew init`, then ensure /opt/ubrew and the Cellar are writable by your user.")
		return false
	}

	// Detect archive extension from source URL
	ext := ".tar.gz"
	url := f.source_url
	is_archive := true
	if strings.has_suffix(url, ".zip") {
		ext = ".zip"
	} else if strings.has_suffix(url, ".tar.gz") || strings.has_suffix(url, ".tgz") {
		ext = ".tar.gz"
	} else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
		ext = ".tar.bz2"
	} else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
		ext = ".tar.xz"
	} else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
		ext = ".tar.zst"
	} else {
		is_archive = false
		last_dot := strings.last_index_byte(url, '.')
		last_slash := strings.last_index_byte(url, '/')
		if last_dot > last_slash {
			ext = url[last_dot:]
		} else {
			ext = ""
		}
	}

	dl_path := fmt.tprintf("%s/%s-%s-source%s", CACHE_DIR, f.name, f.version, ext)
	fmt.printf("==> Downloading source: %s\n", f.source_url)

	if !download_or_cache(f.source_url, f.source_sha256, dl_path) {
		return false
	}

	build_dir := fmt.tprintf("%s/%s-%s-build", CACHE_DIR, f.name, f.version)
	_ = os.remove_all(build_dir)
	_ = os.make_directory_all(build_dir, os.perm(0o755))

	fmt.printf("==> Extracting source to: %s\n", build_dir)
	if !is_archive {
		filename := url
		last_slash := strings.last_index_byte(url, '/')
		if last_slash >= 0 {
			filename = url[last_slash + 1:]
		}
		dest := fmt.tprintf("%s/%s", build_dir, filename)
		cp_args := []string{"cp", dl_path, dest}
		if !platform.exec_cmd("cp", cp_args) {
			fmt.println("Error: Failed to copy single source file to build directory.")
			return false
		}
	} else if ext == ".zip" {
		if !platform.exec_cmd("unzip", []string{"unzip", "-q", dl_path, "-d", build_dir}) {
			fmt.println("Error: unzip failed.")
			return false
		}
	} else if ext == ".tar.gz" {
		if !platform.exec_cmd("tar", []string{"tar", "-xzf", dl_path, "-C", build_dir}) {
			fmt.println("Error: tar extraction failed.")
			return false
		}
	} else if ext == ".tar.bz2" {
		if !platform.exec_cmd("tar", []string{"tar", "-xjf", dl_path, "-C", build_dir}) {
			fmt.println("Error: tar extraction failed.")
			return false
		}
	} else if ext == ".tar.xz" {
		if !platform.exec_cmd("tar", []string{"tar", "-xJf", dl_path, "-C", build_dir}) {
			fmt.println("Error: tar extraction failed.")
			return false
		}
	} else if ext == ".tar.zst" {
		if !platform.exec_cmd("tar", []string{"tar", "--use-compress-program=unzstd", "-xf", dl_path, "-C", build_dir}) {
			if !platform.exec_cmd("tar", []string{"tar", "-xf", dl_path, "-C", build_dir}) {
				fmt.println("Error: zstd tar extraction failed.")
				return false
			}
		}
	}

	src_root := find_source_root(build_dir)
	build_sys := detect_build_system(src_root)
	fmt.printf("==> Detected build system: %v\n", build_sys)

	cellar_dir := CELLAR_DIR
	keg_dir := fmt.tprintf("%s/%s/%s", cellar_dir, f.name, f.version)
	_ = os.remove_all(keg_dir)
	_ = os.make_directory_all(keg_dir, os.perm(0o755))

	build_ok := false

	#partial switch build_sys {
	case .CMake:
		if platform.exec_cmd_in_dir(src_root, "cmake", []string{"cmake", "-B", "build", fmt.tprintf("-DCMAKE_INSTALL_PREFIX=%s", keg_dir)}) &&
		   platform.exec_cmd_in_dir(src_root, "cmake", []string{"cmake", "--build", "build", "-j", "4"}) &&
		   platform.exec_cmd_in_dir(src_root, "cmake", []string{"cmake", "--install", "build"}) {
			build_ok = true
		}

	case .Autotools:
		if platform.exec_cmd_in_dir(src_root, "./configure", []string{"./configure", fmt.tprintf("--prefix=%s", keg_dir)}) &&
		   platform.exec_cmd_in_dir(src_root, "make", []string{"make", "-j", "4"}) &&
		   platform.exec_cmd_in_dir(src_root, "make", []string{"make", "install"}) {
			build_ok = true
		}

	case .Meson:
		if platform.exec_cmd_in_dir(src_root, "meson", []string{"meson", "setup", "build", fmt.tprintf("--prefix=%s", keg_dir)}) &&
		   platform.exec_cmd_in_dir(src_root, "meson", []string{"meson", "compile", "-C", "build"}) &&
		   platform.exec_cmd_in_dir(src_root, "meson", []string{"meson", "install", "-C", "build"}) {
			build_ok = true
		}

	case .Make:
		if platform.exec_cmd_in_dir(src_root, "make", []string{"make", fmt.tprintf("PREFIX=%s", keg_dir), "-j", "4"}) &&
		   platform.exec_cmd_in_dir(src_root, "make", []string{"make", fmt.tprintf("PREFIX=%s", keg_dir), "install"}) {
			build_ok = true
		}

	case .Unknown:
		if platform.exec_cmd("cp", []string{"cp", "-R", src_root, keg_dir}) {
			build_ok = true
		}
		// Materialise the bin/ directory requested by bin.install without
		// shell interpolation: walk keg natively and move the first match.
		if build_ok && len(f.binaries) > 0 {
			keg_bin := fmt.tprintf("%s/bin", keg_dir)
			_ = os.make_directory_all(keg_bin, os.perm(0o755))
			for b in f.binaries {
				if !is_safe_binary_name(b) {
					fmt.eprintf("Warning: skipping binary %q (unsafe name)\n", b)
					continue
				}
				if found := find_first_matching_file(keg_dir, keg_bin, b, context.temp_allocator); found != "" {
					dst := fmt.tprintf("%s/%s", keg_bin, b)
					if os.rename(found, dst) == nil {
						_ = os.chmod(dst, os.perm(0o755))
					}
				}
			}
		}
	}

	_ = os.remove_all(build_dir)

	if !build_ok {
		fmt.printf("Error: Build failed for %s from source.\n", f.name)
		_ = remove_failed_keg(keg_dir, f.name, f.version)
		return false
	}

	// Relocate patched binary if patchelf exists
	binary_path := fmt.tprintf("%s/bin/%s", keg_dir, f.name)
	if os.is_file(binary_path) && elf_has_interp(binary_path) {
		chmod_args := []string{"chmod", "+w", binary_path}
		platform.exec_cmd("chmod", chmod_args)

		patch_args := []string{"patchelf", "--set-interpreter", INTERPRETER, binary_path}
		platform.exec_cmd("patchelf", patch_args)
	}

	if !relocate_keg_placeholders(keg_dir) {
		fmt.println("Error: Keg relocation failed.")
		_ = remove_failed_keg(keg_dir, f.name, f.version)
		return false
	}

	// Write install receipt before linking so `autoremove` can
	// distinguish requested installs from dep-only installs, and so a
	// linked keg always carries receipt evidence: recovery treats
	// linked record + opt links + receipt as committed, and a kill
	// between linking and a later receipt write would strand a
	// receipt-less keg autoremove cannot see dependency edges for.
	// A failed receipt write fails the install.
	receipt := Install_Receipt{
		name                = strings.clone(f.name, context.allocator),
		version             = strings.clone(f.version, context.allocator),
		installed_on_request = on_request,
		poured_from_bottle   = false,
		tap                  = strings.clone(f.tap, context.allocator),
		keg_only             = f.keg_only,
		runtime_dependencies = nil,
	}
	defer destroy_install_receipt(receipt)
	if len(f.dependencies) > 0 {
		deps := make([dynamic]string, context.allocator)
		for d in f.dependencies {
			append(&deps, strings.clone(d, context.allocator))
		}
		receipt.runtime_dependencies = deps[:]
	}
	if !write_install_receipt(keg_dir, receipt) {
		fmt.printf("Error: failed to write install receipt for %s %s\n", f.name, f.version)
		_ = remove_failed_keg(keg_dir, f.name, f.version)
		return false
	}
	_ = write_homebrew_tab(keg_dir, f, false, on_request)

	if !link_formula_keg(f.name, f.version, f.keg_only) {
		if cleanup_failed_keg_links(keg_dir, f.name, f.version) {
			_ = remove_failed_keg(keg_dir, f.name, f.version)
		} else {
			// Owned links survive: deleting the keg would leave them
			// dangling with no recovery evidence. Retain keg and
			// marker; kernel/deferred recovery retries cleanup
			// before any parked backup is restored.
			fmt.eprintf("Warning: link cleanup incomplete for %s %s; retaining keg for recovery\n", f.name, f.version)
			ensure_recovery_marker(f.name, f.version)
		}
		return false
	}

	fmt.printf("==> Successful installation of %s into %s!\n", f.name, keg_dir)
	return true
}

flatten_token :: proc(token: string) -> string {
    out, _ := strings.replace_all(token, "/", "-", context.temp_allocator)
    return out
}

// cask_token_safe rejects tokens that would escape the Caskroom or
// resolve to the Caskroom root itself when joined into a directory
// path: any empty, "." or ".." slash-separated component (so "/",
// "a/", "/a", "a//b", "./a" and "a/../b" are all unsafe), or anything
// containing "..". Valid qualified forms (user/tap/name) stay safe.
cask_token_safe :: proc(token: string) -> bool {
	if len(token) == 0 {
		return false
	}
	if strings.contains(token, "..") {
		return false
	}
	rest := token
	for {
		component := rest
		last := true
		if idx := strings.index_byte(rest, '/'); idx >= 0 {
			component = rest[:idx]
			rest = rest[idx + 1:]
			last = false
		}
		if len(component) == 0 || component == "." || component == ".." {
			return false
		}
		if last {
			break
		}
	}
	return true
}

find_first_matching_file :: proc(keg_dir, keg_bin, name: string, allocator := context.allocator) -> string {
	best: string = ""
	best_score := 10
	walk :: proc(dir, keg_bin, name: string, depth: int, best: ^string, best_score: ^int) {
		if depth > 3 { return }
		alloc := context.allocator
		infos, err := os.read_directory_by_path(dir, -1, alloc)
		if err != nil { return }
		defer os.file_info_slice_delete(infos, alloc)
		for info in infos {
			if info.fullpath == keg_bin { continue }
			if strings.has_prefix(info.fullpath, fmt.tprintf("%s/", keg_bin)) { continue }
			if info.type == .Directory {
				walk(info.fullpath, keg_bin, name, depth+1, best, best_score)
			} else if info.type == .Regular {
				score := 10
				if info.name == name { score = 0 } else if strings.has_prefix(info.name, name) { score = 1 } else if strings.contains(info.name, name) { score = 2 } else { continue }
				if score < best_score^ {
					best^ = strings.clone(info.fullpath, context.temp_allocator)
					best_score^ = score
				}
			}
		}
	}
	walk(keg_dir, keg_bin, name, 0, &best, &best_score)
	if best == "" { return "" }
	return strings.clone(best, allocator)
}

resolve_arch_placeholders :: proc(s: string, allocator := context.temp_allocator) -> string {
	arch_str := "x64"
	when ODIN_ARCH == .arm64 {
		arch_str = "arm64"
	}
	out, _ := strings.replace_all(s, "{arch}", arch_str, allocator)
	return out
}

cask_download_path :: proc(c: cask.Cask) -> string {
	flat := flatten_token(c.token)
	ver := c.version
	if ver == "" {
		ver = "latest"
	}
	ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

	is_font := false
	is_wallpaper := false
	if len(c.artifacts) > 0 {
		for art in c.artifacts {
			#partial switch _ in art {
			case cask.Font_Artifact:
				is_font = true
			case cask.Wallpaper_Artifact:
				is_wallpaper = true
			}
		}
	}

	is_appimage := strings.contains(strings.to_lower(c.url), "appimage")

	if is_appimage {
		return fmt.tprintf("%s/%s-%s.AppImage", CACHE_DIR, flat, ver_flat)
	}

	ext := ""
	url := c.url

	if is_font {
		// Font defaults to .zip
		ext = ".zip"
		if strings.has_suffix(url, ".tar.gz") || strings.has_suffix(url, ".tgz") {
			ext = ".tar.gz"
		} else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
			ext = ".tar.bz2"
		} else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
			ext = ".tar.xz"
		} else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
			ext = ".tar.zst"
		} else if strings.has_suffix(url, ".ttf") {
			ext = ".ttf"
		} else if strings.has_suffix(url, ".otf") {
			ext = ".otf"
		} else if strings.has_suffix(url, ".ttc") {
			ext = ".ttc"
		}
	} else if is_wallpaper {
		// Wallpaper defaults to .tar.gz
		ext = ".tar.gz"
		if strings.has_suffix(url, ".zip") {
			ext = ".zip"
		} else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
			ext = ".tar.bz2"
		} else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
			ext = ".tar.xz"
		} else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
			ext = ".tar.zst"
		}
	} else {
		// Binary cask: no default extension if not matched
		if strings.has_suffix(url, ".zip") {
			ext = ".zip"
		} else if strings.has_suffix(url, ".tar.gz") || strings.has_suffix(url, ".tgz") {
			ext = ".tar.gz"
		} else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
			ext = ".tar.bz2"
		} else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
			ext = ".tar.xz"
		} else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
			ext = ".tar.zst"
		}
	}

	return fmt.tprintf("%s/%s-%s%s", CACHE_DIR, flat, ver_flat, ext)
}

url_basename :: proc(url: string) -> string {
    // Strip query string if present
    base := url
    if q := strings.index_byte(url, '?'); q >= 0 {
        base = url[:q]
    }
    if idx := strings.last_index_byte(base, '/'); idx >= 0 {
        return base[idx+1:]
    }
    return base
}

sha256_matches :: proc(path: string, expected_sha256: string) -> bool {
	expected := strings.to_lower(strings.trim_space(expected_sha256), context.temp_allocator)
	if expected == "" || expected == "no_check" {
		return true
	}

	mf, ok := kernel.mapped_file_open(path)
	if !ok {
		return false
	}
	defer kernel.mapped_file_close(&mf)

	data := kernel.mapped_file_bytes(&mf)
	digest := hash.hash_bytes(hash.Algorithm.SHA256, data, context.allocator)
	defer delete(digest)

	encoded, enc_err := hex.encode(digest, context.allocator)
	if enc_err != nil {
		return false
	}
	defer delete(encoded)

	got := string(encoded)
	return strings.to_lower(got, context.temp_allocator) == expected
}

find_file_by_basename :: proc(root_dir, base: string) -> (path: string, ok: bool) {
    w := os.walker_create(root_dir)
    defer os.walker_destroy(&w)

    for info in os.walker_walk(&w) {
        if info.type != .Regular {
            continue
        }
        if info.name == base {
            return strings.clone(info.fullpath, context.temp_allocator), true
        }
    }

    return "", false
}

// cask_sha256_unresolved reports a declared-but-unresolved cask
// checksum: the cask body declared sha256 but no valid value
// (and no explicit no_check) resolved for this host. Such a
// download must stop before it starts; sha256_matches treating
// an empty value as a silent skip is only for casks that never
// declared a checksum and for formulae.
@(private)
cask_sha256_unresolved :: proc(c: cask.Cask) -> bool {
	if !c.sha256_declared {
		return false
	}
	expected := strings.to_lower(strings.trim_space(c.sha256), context.temp_allocator)
	return expected != "no_check" && !store.is_valid_sha256(expected)
}

// download_cask_archive is download_or_cache with the
// declared-checksum gate applied before any download.
@(private)
download_cask_archive :: proc(c: cask.Cask, dl_path: string) -> bool {
	if cask_sha256_unresolved(c) {
		fmt.printf("Error: cask %s declares a sha256 checksum that could not be resolved for this host; refusing to download without verification.\n", c.token)
		return false
	}
	return download_or_cache(c.url, c.sha256, dl_path)
}

download_or_cache :: proc(url: string, sha256: string, dl_path: string) -> bool {
	if store.is_valid_sha256(sha256) && store.blob_has(sha256) {
		buf: [512]u8
		cached := store.blob_path(sha256, buf[:])
		if os.is_file(cached) {
			cp_args := []string{"cp", cached, dl_path}
			if platform.exec_cmd("cp", cp_args) {
				fmt.printf("==> Using cached blob for %s\n", sha256[:12])
				return true
			}
		}
	}

	if os.is_file(dl_path) && sha256_matches(dl_path, sha256) {
		fmt.printf("==> Already downloaded: %s\n", dl_path)
		if store.is_valid_sha256(sha256) {
			_ = store.blob_ensure_dir()
			buf: [512]u8
			cached := store.blob_path(sha256, buf[:])
			if !os.is_file(cached) {
				cp_args := []string{"cp", dl_path, cached}
				if platform.exec_cmd("cp", cp_args) {
					fmt.printf("==> Cached blob %s\n", sha256[:12])
				}
			}
		}
		return true
	}

	fmt.printf("==> Downloading: %s\n", url)
	if !http.fetch_to_file(url, dl_path, accept_encoding = false) {
		fmt.println("Error: Download failed.")
		return false
	}

	if !sha256_matches(dl_path, sha256) {
		fmt.println("Error: SHA256 verification failed.")
		return false
	}

	if store.is_valid_sha256(sha256) {
		_ = store.blob_ensure_dir()
		buf: [512]u8
		cached := store.blob_path(sha256, buf[:])
		cp_args := []string{"cp", dl_path, cached}
		if platform.exec_cmd("cp", cp_args) {
			fmt.printf("==> Cached blob %s\n", sha256[:12])
		}
	}

	return true
}

// cask_host_supported checks whether the cask targets a format compatible
// with the current host (Linux). macOS-specific download formats (.dmg,
// .pkg) are rejected before any download or artifact processing happens,
// avoiding wasted bandwidth and failed installation.
cask_host_supported :: proc(c: cask.Cask) -> bool {
	when ODIN_OS == .Linux {
		url_lower := strings.to_lower(c.url, context.temp_allocator)
		if strings.has_suffix(url_lower, ".dmg") || strings.has_suffix(url_lower, ".pkg") {
			fmt.eprintf("Error: Cask '%s' downloads a macOS-only format (%s) which is not supported on Linux.\n",
				c.token, c.url[strings.last_index_byte(c.url, '.'):])
			return false
		}

		has_supported_artifact := false
		has_mac_app := false
		for art in c.artifacts {
			#partial switch a in art {
			case cask.Font_Artifact, cask.Wallpaper_Artifact, cask.AppImage_Artifact, cask.Binary_Artifact, cask.Generic_Artifact:
				has_supported_artifact = true
			case cask.App_Artifact:
				has_mac_app = true
			}
		}

		if !has_supported_artifact {
			if has_mac_app {
				fmt.eprintf("Error: Cask '%s' targets macOS (.app bundle) and is not supported on Linux.\n", c.token)
			} else {
				fmt.eprintf("Error: Cask '%s' contains no supported Linux artifacts (requires binary, font, wallpaper, or AppImage).\n", c.token)
			}
			return false
		}
	}
	return true
}

// Dir_Entries_State classifies a directory snapshot: Empty
// (confirmed absent or holding no entries), Has_Entries, or Unknown
// (enumeration failed). Font-install rollback must not fold Unknown
// into Empty: doing so would delete a previous install's fonts when
// the snapshot merely failed to see them.
Dir_Entries_State :: enum {
	Empty,
	Has_Entries,
	Unknown,
}

dir_entries_state :: proc(dir: string) -> Dir_Entries_State {
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		return err == .Not_Exist ? .Empty : .Unknown
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	return len(infos) > 0 ? .Has_Entries : .Empty
}

// cask_metadata_caskfile_exists reports whether Homebrew metadata for
// a cask contains a caskfile (.metadata/<version>/<timestamp>/Casks/
// <flat>.json or the Ruby form Casks/<flat>.rb), mirroring main's
// cask_metadata_has_caskfile installed check.
cask_metadata_caskfile_exists :: proc(cask_dir, flat: string) -> bool {
	meta_dir := fmt.tprintf("%s/.metadata", cask_dir)
	if !os.is_dir(meta_dir) {
		return false
	}
	w := os.walker_create(meta_dir)
	defer os.walker_destroy(&w)
	target_json := fmt.tprintf("Casks/%s.json", flat)
	target_rb := fmt.tprintf("Casks/%s.rb", flat)
	for info in os.walker_walk(&w) {
		if info.type == .Regular &&
		   (strings.has_suffix(info.fullpath, target_json) ||
			   strings.has_suffix(info.fullpath, target_rb)) {
			return true
		}
	}
	return false
}

// lock_key_encode maps an arbitrary formula/cask name to a lock-file
// key that is unambiguous (distinct names never share a key: every
// byte outside [A-Za-z0-9.-] becomes _XX hex, so `org/repo_a/b` and
// `org/repo/a_b` differ, unlike a plain `/` -> `_` flattening) and
// bounded: an encoding longer than max_len is truncated and suffixed
// with `~h` + the SHA-256 of the full name. `~` never appears in a
// plain encoding (it encodes as _7e), so a truncated key cannot
// collide with any name's plain encoding. Temp-allocated.
lock_key_encode :: proc(name: string, max_len: int) -> string {
	builder := strings.builder_make(context.temp_allocator)
	hex_digits := "0123456789abcdef"
	for i in 0 ..< len(name) {
		b := name[i]
		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') ||
		   (b >= '0' && b <= '9') || b == '.' || b == '-' {
			strings.write_byte(&builder, b)
		} else {
			strings.write_byte(&builder, '_')
			strings.write_byte(&builder, hex_digits[b >> 4])
			strings.write_byte(&builder, hex_digits[b & 0xf])
		}
	}
	encoded := strings.to_string(builder)
	if len(encoded) <= max_len {
		return encoded
	}
	digest := hash.hash_bytes(hash.Algorithm.SHA256, transmute([]u8)name, context.temp_allocator)
	encoded_digest, enc_err := hex.encode(digest, context.temp_allocator)
	if enc_err != nil {
		// Allocation failure only; a truncated key is still bounded.
		return encoded[:max_len]
	}
	// 2 ("~h") + 64 hex chars of digest.
	keep := max_len - 66
	if keep < 0 {
		keep = 0
	}
	return fmt.tprintf("%s~h%s", encoded[:keep], string(encoded_digest))
}

// cask_lock_key is the bounded, collision-resistant lock key for a
// flattened cask token: `cask-<key>.lock` stays within the 255-byte
// NAME_MAX even for a 246-byte token, which a plain interpolation
// overflowed (256 bytes, ENAMETOOLONG on install and removal alike).
// Install and removal both key through acquire_cask_lock_at, so they
// always take the same lock for the same flattened token.
cask_lock_key :: proc(flat: string) -> string {
	// 255 - len("cask-") - len(".lock") = 245.
	return lock_key_encode(flat, 245)
}

// acquire_cask_lock blocks until this process holds the per-cask
// install lock for flat (the Caskroom directory name), serializing
// install/remove of the same cask across processes. Without it, two
// concurrent same-token font installs race: one snapshots an empty
// fonts directory, fails its metadata write, and its rollback
// deletes the directory after the other copied its fonts in but
// before it wrote metadata — the second then reports success with
// its fonts missing. The lock is held across the snapshot,
// installation, metadata write, and rollback (the whole
// install_cask/remove_cask body). fcntl locks are per-process and
// released by the kernel on process death, so there is no stale
// state; closing the returned fd releases it. ok=false means the
// lock could not be taken at all; the caller must not proceed
// unlocked. `brew` does not honor this lock.
acquire_cask_lock :: proc(flat: string) -> (posix.FD, bool) {
	return acquire_cask_lock_at(UBREW_ROOT, flat)
}

// acquire_cask_lock_at is acquire_cask_lock against an explicit
// root, so tests need not mutate the UBREW_ROOT global while
// package tests run in parallel.
acquire_cask_lock_at :: proc(root, flat: string) -> (posix.FD, bool) {
	dir := fmt.tprintf("%s/db/locks", root)
	_ = os.make_directory_all(dir, os.perm(0o755))
	lock_path := fmt.tprintf("%s/cask-%s.lock", dir, cask_lock_key(flat))
	fd := posix.open(strings.clone_to_cstring(lock_path, context.temp_allocator), {.RDWR, .CREAT}, {.IRUSR, .IWUSR, .IRGRP, .IROTH})
	if fd == -1 {
		return -1, false
	}
	fl := posix.flock {
		l_start  = 0,
		l_len    = 0,
		l_pid    = 0,
		l_type   = posix.Lock_Type.WRLCK,
		l_whence = c.short(0), // SEEK_SET
	}
	for posix.fcntl(fd, posix.FCNTL_Cmd.SETLKW, &fl) != 0 {
		if posix.errno() != .EINTR {
			posix.close(fd)
			return -1, false
		}
	}
	return fd, true
}

// prefetch_cask_archive downloads and checksum-verifies the
// cask's archive into the cache exactly as the install paths
// will (same URL, sha256, and cache path, so install reuses
// it). Upgrade calls it under the cask locks before removing
// the installed cask, so a failed download or checksum leaves
// the working installation intact instead of removed.
prefetch_cask_archive :: proc(c: cask.Cask) -> bool {
	if len(c.url) == 0 {
		fmt.println("Error: Cask has no download URL.")
		return false
	}
	_ = os.make_directory_all(CACHE_DIR, os.perm(0o755))
	return download_cask_archive(c, cask_download_path(c))
}

// validate_cask_replacement stages the prefetched replacement
// archive in a throwaway directory and verifies extraction and
// declared-artifact availability before upgrade removes the
// working installation: prefetch alone proves only download
// and checksum, so an archive missing its declared binary
// otherwise removed the prior cask and then failed with
// nothing installed and no rollback. Binary/generic artifacts
// must all be present (basename fallback and ASAR icon
// extraction as in install_binary_cask); fonts need at least
// one declared artifact present (as install_font_cask copies
// only those), wallpaper at least one matching file; an
// AppImage archive is itself the artifact. Unsupported
// artifact sets fail here, before
// removal, instead of after it.
validate_cask_replacement :: proc(c: cask.Cask, installed_name := "") -> bool {
	return validate_cask_replacement_at(c, cask_download_path(c), CACHE_DIR, installed_name)
}

@(private)
shell_single_quote :: proc(s: string) -> string {
	quoted, _ := strings.replace_all(s, "'", "'\\''", context.temp_allocator)
	return fmt.tprintf("'%s'", quoted)
}

@(private)
appimage_find_binary_src :: proc(squashfs_dir, src_rel: string) -> (string, bool) {
	src := fmt.tprintf("%s/%s", squashfs_dir, src_rel)
	if os.is_file(src) {
		return src, true
	}
	return find_file_by_basename(squashfs_dir, os.base(src_rel))
}

@(private)
first_appimage_standalone_target :: proc(c: cask.Cask) -> (string, bool) {
	for art in c.artifacts {
		if ai, ok := art.(cask.AppImage_Artifact); ok {
			target := resolve_arch_placeholders(ai.target)
			if target == "" {
				target = resolve_arch_placeholders(ai.source)
			}
			target_base := os.base(target)
			if len(target_base) > 0 && target_base != "." && target_base != "/" {
				return target_base, true
			}
		}
	}
	return "", false
}

@(private)
appimage_stage_has_binary :: proc(c: cask.Cask, squashfs_dir: string) -> bool {
	for art in c.artifacts {
		#partial switch a in art {
		case cask.AppImage_Artifact:
			src_rel := resolve_arch_placeholders(a.source)
			if _, ok := appimage_find_binary_src(squashfs_dir, src_rel); ok {
				return true
			}
		case cask.Binary_Artifact:
			if a.source == "" {
				continue
			}
			src_rel := resolve_arch_placeholders(a.source)
			if os.is_file(fmt.tprintf("%s/%s", squashfs_dir, src_rel)) {
				return true
			}
		}
	}
	return false
}

@(private)
validate_cask_replacement_at :: proc(c: cask.Cask, dl_path, stage_parent: string, installed_name := "") -> bool {
	kind := ""
	for art in c.artifacts {
		if _, ok := art.(cask.Font_Artifact); ok {
			kind = "font"
			break
		}
	}
	if kind == "" {
		for art in c.artifacts {
			if _, ok := art.(cask.Wallpaper_Artifact); ok {
				kind = "wallpaper"
				break
			}
		}
	}
	if kind == "" {
		for art in c.artifacts {
			if _, ok := art.(cask.AppImage_Artifact); ok {
				kind = "appimage"
				break
			}
		}
	}
	if kind == "" {
		for art in c.artifacts {
			if _, ok := art.(cask.Binary_Artifact); ok {
				kind = "binary"
				break
			}
			if _, ok := art.(cask.Generic_Artifact); ok {
				kind = "binary"
				break
			}
		}
	}
	if kind == "" {
		fmt.printf("Error: replacement cask %s declares no supported artifacts\n", c.token)
		return false
	}
	_ = os.make_directory_all(stage_parent, os.perm(0o755))
	stage_dir, stage_err := os.make_directory_temp(stage_parent, "ubrew-validate-*", context.temp_allocator)
	if stage_err != nil {
		fmt.printf("Error: could not stage replacement cask %s for validation\n", c.token)
		return false
	}
	defer os.remove_all(stage_dir)
	if kind == "appimage" {
		if !os.is_file(dl_path) {
			fmt.printf("Error: replacement AppImage %s is missing\n", c.token)
			return false
		}
		stage_app := fmt.tprintf("%s/app.AppImage", stage_dir)
		if err := os.copy_file(stage_app, dl_path); err != nil {
			fmt.printf("Error: could not stage replacement AppImage %s: %v\n", c.token, err)
			return false
		}
		_ = os.chmod(stage_app, os.perm(0o755))
		cmd := fmt.tprintf("cd %s && %s --appimage-extract >/dev/null 2>&1", shell_single_quote(stage_dir), shell_single_quote(stage_app))
		squashfs_dir := fmt.tprintf("%s/squashfs-root", stage_dir)
		if platform.exec_cmd("sh", []string{"sh", "-c", cmd}) && os.is_dir(squashfs_dir) {
			if !appimage_stage_has_binary(c, squashfs_dir) {
				fmt.printf("Error: replacement AppImage %s extracted no declared binary\n", c.token)
				return false
			}
			return true
		}
		if _, ok := first_appimage_standalone_target(c); !ok {
			fmt.printf("Error: replacement AppImage %s declares no standalone fallback target\n", c.token)
			return false
		}
		return true
	}
	format := detect_package_format(dl_path)
	if format == .Unknown {
		stage_dst := fmt.tprintf("%s/%s", stage_dir, url_basename(c.url))
		if err := os.copy_file(stage_dst, dl_path); err != nil {
			fmt.printf("Error: could not stage replacement cask %s: %v\n", c.token, err)
			return false
		}
	} else if !extract_package(dl_path, stage_dir, format) {
		fmt.printf("Error: replacement cask %s archive does not extract\n", c.token)
		return false
	}
	if !materialize_preflight_files(stage_dir, c.preflight_files) {
		fmt.printf("Error: replacement cask %s preflight files do not materialize\n", c.token)
		return false
	}
	present :: proc(stage_dir, src_rel: string, dir_ok: bool) -> bool {
		src := fmt.tprintf("%s/%s", stage_dir, src_rel)
		if os.is_file(src) || (dir_ok && os.is_dir(src)) {
			return true
		}
		_, found := find_file_by_basename(stage_dir, os.base(src_rel))
		return found
	}
	switch kind {
	case "binary":
		declared := 0
		manifest_flat := installed_name if len(installed_name) > 0 else flatten_token(c.token)
		prior_records, prior_state := read_cask_artifact_manifest(fmt.tprintf("%s/%s", CASKROOM_DIR, manifest_flat))
		for art in c.artifacts {
			if ba, ok := art.(cask.Binary_Artifact); ok {
				declared += 1
				src_rel := resolve_arch_placeholders(ba.source)
				if src_rel == "" {
					src_rel = resolve_arch_placeholders(ba.target)
				}
				if src_rel == "" {
					src_rel = url_basename(c.url)
				}
				if !present(stage_dir, src_rel, false) {
					fmt.printf("Error: replacement cask %s archive is missing binary artifact %s\n", c.token, src_rel)
					return false
				}
			}
			if ga, ok := art.(cask.Generic_Artifact); ok {
				declared += 1
				src_rel := resolve_arch_placeholders(ga.source)
				src_is_dir := os.is_dir(fmt.tprintf("%s/%s", stage_dir, src_rel))
				if !src_is_dir && !os.is_file(fmt.tprintf("%s/%s", stage_dir, src_rel)) {
					if p, found := find_file_by_basename(stage_dir, os.base(src_rel)); found {
						src_is_dir = os.is_dir(p)
					} else if strings.has_suffix(strings.to_lower(src_rel, context.temp_allocator), ".png") {
						if find_and_extract_asar_icon(stage_dir, src_rel) {
							continue
						}
						fmt.printf("Error: replacement cask %s archive is missing artifact %s\n", c.token, src_rel)
						return false
					} else {
						fmt.printf("Error: replacement cask %s archive is missing artifact %s\n", c.token, src_rel)
						return false
					}
				}
				if src_is_dir {
					if prior_state == .Malformed {
						fmt.printf("Error: replacement cask %s installed manifest is malformed; leaving existing installation in place\n", c.token)
						return false
					}
					target_path := resolve_arch_placeholders(ga.target)
					if target_path == "" {
						target_path = fmt.tprintf("~/%s", os.base(src_rel))
					}
					resolved_target := expand_home(target_path, context.temp_allocator)
					if !prior_manifest_removes_target(resolved_target, prior_records) {
						if action, allowed := generic_dir_destination_check(resolved_target, prior_records, nil); !allowed {
							_ = action
							fmt.printf("Error: replacement cask %s generic directory destination %s cannot be replaced safely; leaving existing installation in place\n", c.token, resolved_target)
							return false
						}
					}
				}
			}
		}
		return declared > 0
	case "font":
		// Match install_font_cask's selection exactly: it copies
		// only declared font artifacts (skipping suspicious
		// paths) and fails when none were installed, so an
		// archive holding only undeclared fonts must not
		// validate — upgrade would remove the working cask and
		// then fail to install the replacement.
		for art in c.artifacts {
			if fa, ok := art.(cask.Font_Artifact); ok {
				if strings.has_prefix(fa.name, "/") || strings.contains(fa.name, "..") {
					continue
				}
				if present(stage_dir, fa.name, false) {
					return true
				}
			}
		}
		fmt.printf("Error: replacement cask %s archive contains no declared fonts\n", c.token)
		return false
	case "wallpaper":
		globs := make([dynamic]string, context.temp_allocator)
		for art in c.artifacts {
			if wa, ok := art.(cask.Wallpaper_Artifact); ok {
				append(&globs, wa.glob)
			}
		}
		w := os.walker_create(stage_dir)
		defer os.walker_destroy(&w)
		for info in os.walker_walk(&w) {
			if info.type != .Regular || !is_image_file(info.name) {
				continue
			}
			if len(globs) == 0 {
				return true
			}
			for g in globs {
				if glob_matches(info.name, g) {
					return true
				}
			}
		}
		fmt.printf("Error: replacement cask %s archive contains no matching wallpapers\n", c.token)
		return false
	}
	return false
}

// install_cask serializes same-cask installs/removals on the
// per-cask lock (see acquire_cask_lock) for the whole install,
// including the font snapshot/metadata/rollback sequence.
install_cask :: proc(c: cask.Cask) -> bool {
	flat := flatten_token(c.token)
	if !cask_token_safe(c.token) || !cask_token_safe(flat) {
		fmt.printf("ubrew: refusing to install cask with unsafe token: %s\n", c.token)
		return false
	}
	lock_fd, lock_ok := acquire_cask_lock(flat)
	if !lock_ok {
		fmt.eprintf("Error: could not acquire install lock for cask %s\n", c.token)
		return false
	}
	defer posix.close(lock_fd)
	return install_cask_locked(c)
}

// Cask_Artifact_Record is one external path a cask install
// actually created (a BIN_DIR symlink, a copied generic/desktop
// file, the fonts tree, a wallpaper file), persisted in the
// install receipt as ubrew_artifacts. Removal must not rely on
// the currently fetched cask's artifact list alone: that list
// describes the current version, so an upgrade/uninstall after
// the artifact set changed (v1 installed tool-old, v2 declares
// tool-new) removed only the new names and left the installed
// version's artifacts behind, pointing into the deleted Caskroom
// directory. The manifest records what this installation made;
// the owned-link sweep in remove_cask_locked additionally covers
// installs that predate the manifest.
Cask_Artifact_Record :: struct {
	path: string `json:"path"`,
	tree: bool   `json:"tree,omitempty"`,
	// symlink: the artifact was created as a symlink into this
	// cask's Caskroom directory (binary/AppImage links), so
	// removal must prove current ownership before deleting:
	// another cask may have replaced the link since. Absent in
	// older receipts; removal then judges the current entry
	// type instead (see remove_cask_artifact_records).
	symlink: bool `json:"symlink,omitempty"`,
	// digest: SHA-256 identity of a copied (non-symlink)
	// artifact's content at install time (for a tree, of its
	// sorted entry list and contents). Removal deletes the
	// destination only while it still matches: another cask
	// may have copied its own file over the recorded path
	// since, and that replacement must survive. Absent in
	// older receipts; removal then preserves the destination
	// (the safe fallback: without an identity, ownership of
	// the current entry cannot be proven).
	digest: string `json:"digest,omitempty"`,
}

// cask_artifact_file_digest streams a regular file through
// SHA-256 in fixed chunks: reading each tree entry whole into
// the temp allocator retained every file's buffer for the whole
// digest, so a 500MiB tree held ~500MiB of payload beside the
// entry index during install recording and manifest removal.
@(private)
cask_artifact_file_digest :: proc(path: string) -> (string, bool) {
	digest, herr := hash.hash_file_by_name(hash.Algorithm.SHA256, path, false, context.temp_allocator)
	if herr != nil {
		return "", false
	}
	encoded, enc_err := hex.encode(digest, context.temp_allocator)
	if enc_err != nil {
		return "", false
	}
	return strings.to_lower(string(encoded), context.temp_allocator), true
}

// cask_artifact_digest computes the content identity recorded
// for a copied artifact: a regular file's SHA-256, or for a
// tree the SHA-256 of its sorted entries (relative path, type,
// and per-file digest or link target). Temp-allocated.
@(private)
cask_artifact_digest :: proc(path: string, tree: bool) -> (string, bool) {
	fi, ferr := os.lstat(path, context.temp_allocator)
	if ferr != nil {
		return "", false
	}
	type := fi.type
	os.file_info_delete(fi, context.temp_allocator)
	if !tree {
		if type != .Regular {
			return "", false
		}
		return cask_artifact_file_digest(path)
	}
	if type != .Directory {
		return "", false
	}
	walk_root := normalize_cask_artifact_path(path)
	if len(walk_root) == 0 {
		walk_root = path
	}
	entries := make([dynamic]string, context.temp_allocator)
	w := os.walker_create(walk_root)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		rel := strings.trim_prefix(info.fullpath, walk_root)
		rel = strings.trim_prefix(rel, "/")
		if rel == "" {
			continue
		}
		#partial switch info.type {
		case .Regular:
			file_digest, digest_ok := cask_artifact_file_digest(info.fullpath)
			if !digest_ok {
				return "", false
			}
			append(&entries, fmt.tprintf("%s\x00file\x00%s", rel, file_digest))
		case .Symlink:
			target, lerr := os.read_link(info.fullpath, context.temp_allocator)
			if lerr != nil {
				return "", false
			}
			append(&entries, fmt.tprintf("%s\x00link\x00%s", rel, target))
		case .Directory:
			append(&entries, fmt.tprintf("%s\x00dir", rel))
		case:
			append(&entries, fmt.tprintf("%s\x00other", rel))
		}
	}
	if _, walk_err := os.walker_error(&w); walk_err != nil {
		return "", false // incomplete walk: no partial digest
	}
	slice.sort(entries[:])
	joined := strings.join(entries[:], "\n", context.temp_allocator)
	digest := hash.hash_bytes(hash.Algorithm.SHA256, transmute([]u8)joined, context.temp_allocator)
	encoded, enc_err := hex.encode(digest, context.temp_allocator)
	if enc_err != nil {
		return "", false
	}
	return strings.to_lower(string(encoded), context.temp_allocator), true
}

// normalize_cask_artifact_path returns path as a clean absolute
// path (temp-allocated), or "" when it cannot be made one.
// Recorded paths are built by joining configured directories
// (UBREW_BIN=/tmp/ubrew-bin/ records /tmp/ubrew-bin//tool), and
// the manifest reader must be able to trust what the producer
// wrote: persisting the unclean join made every uninstall
// reject its own receipt as malformed. The parent directory
// resolves physically (claim_dir_identity) before the leaf is
// appended: with UBREW_BIN=/p/alias/../bin and alias ->
// real/sub, the install wrote /p/real/bin/tool, and a lexically
// collapsed /p/bin/tool record would make uninstall delete an
// unrelated file there and leave the installed one behind. The
// leaf itself never resolves, so a symlink artifact records
// the link's own path and ownership checks still judge it.
@(private)
normalize_cask_artifact_path :: proc(path: string) -> string {
	trimmed := strings.trim_right(path, "/")
	if len(trimmed) == 0 {
		return "" // never record the filesystem root
	}
	parent, leaf := claim_destination_dir(trimmed)
	if len(leaf) == 0 {
		return ""
	}
	joined := fmt.tprintf("%s/%s", claim_dir_identity(parent), leaf)
	cleaned, _ := filepath.clean(joined, context.temp_allocator)
	if len(cleaned) <= 1 || !filepath.is_abs(cleaned) {
		return ""
	}
	return cleaned
}

@(private)
cask_artifact_bytes_digest :: proc(data: []u8) -> (string, bool) {
	digest := hash.hash_bytes(hash.Algorithm.SHA256, data, context.temp_allocator)
	encoded, enc_err := hex.encode(digest, context.temp_allocator)
	if enc_err != nil {
		return "", false
	}
	return strings.to_lower(string(encoded), context.temp_allocator), true
}

@(private)
record_cask_artifact :: proc(records: ^[dynamic]Cask_Artifact_Record, path: string, tree := false, symlink := false, expected_digest := "") {
	if records == nil || len(path) == 0 {
		return
	}
	normalized := normalize_cask_artifact_path(path)
	if len(normalized) == 0 {
		return
	}
	digest := ""
	if !symlink {
		if len(expected_digest) > 0 {
			digest = expected_digest
		} else if computed, digest_ok := cask_artifact_digest(normalized, tree); digest_ok {
			digest = computed
		}
	}
	for &existing in records {
		if existing.path == normalized && existing.tree == tree && existing.symlink == symlink {
			if digest != "" {
				existing.digest = digest
			}
			return
		}
	}
	append(records, Cask_Artifact_Record{
		path = normalized,
		tree = tree,
		symlink = symlink,
		digest = digest,
	})
}

// finalize_cask_artifact_digests recomputes every copied
// artifact's digest from its final installed contents. A cask
// can copy a generic directory and then copy another artifact
// inside it (or a post-install hook can modify a recorded
// file): the digest recorded at copy time then describes a
// tree that no longer exists, and manifest cleanup preserves
// the completed installation as changed foreign content
// instead of removing it. Called before the receipt is
// written, after all copies and modifications finish. A
// digest that cannot be computed clears the record's
// identity, so removal preserves rather than guesses.
@(private)
finalize_cask_artifact_digests :: proc(records: []Cask_Artifact_Record) {
	for &record in records {
		// Only directory trees are re-digested (a later artifact copy may
		// land inside an already-recorded tree). Regular files retain the
		// digest of the content this install wrote so a concurrent writer
		// to a shared path (e.g. a .desktop file) cannot donate its digest.
		if record.symlink || !record.tree {
			continue
		}
		if digest, digest_ok := cask_artifact_digest(record.path, record.tree); digest_ok {
			record.digest = digest
		} else {
			record.digest = ""
		}
	}
}

Cask_Artifact_Manifest_State :: enum {
	Absent,    // no receipt / no ubrew_artifacts: legacy install
	Present,
	Malformed, // present but unusable: removal must not guess
}

// read_cask_artifact_manifest reads the persisted artifact
// manifest from cask_dir's install receipt. Records are
// validated before any deletion is based on them: absolute,
// free of ".." traversal (redundant separators from an unclean
// configured directory are normalized, see below), never the
// cask directory or an ancestor of
// it, never a protected root, and tree records must pass the
// same safe-directory test generic artifacts use.
read_cask_artifact_manifest :: proc(cask_dir: string) -> ([]Cask_Artifact_Record, Cask_Artifact_Manifest_State) {
	receipt_path := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", cask_dir)
	data, err := os.read_entire_file(receipt_path, context.temp_allocator)
	if err != nil {
		return nil, .Absent if err == .Not_Exist else .Malformed
	}
	defer delete(data, context.temp_allocator)
	val, perr := json.parse(data, allocator = context.temp_allocator)
	if perr != nil {
		return nil, .Malformed
	}
	root, is_obj := val.(json.Object)
	if !is_obj {
		return nil, .Malformed
	}
	raw, present := root["ubrew_artifacts"]
	if !present {
		return nil, .Absent
	}
	items, is_array := raw.(json.Array)
	if !is_array {
		return nil, .Malformed
	}
	records := make([dynamic]Cask_Artifact_Record, 0, len(items), context.temp_allocator)
	for item in items {
		obj, obj_ok := item.(json.Object)
		if !obj_ok {
			return nil, .Malformed
		}
		path_val, has_path := obj["path"]
		path, path_ok := path_val.(json.String)
		if !has_path || !path_ok || len(path) <= 1 || path[0] != '/' {
			return nil, .Malformed
		}
		// Accept records this producer already wrote unclean
		// (a trailing-slash UBREW_BIN recorded //tool) when
		// normalization is purely lexical tidying — redundant
		// separators, "." segments, a trailing slash. A ".."
		// segment is traversal and stays malformed however it
		// cleans, as does anything cleaning to the root.
		for segment in strings.split(string(path), "/", context.temp_allocator) {
			if segment == ".." {
				return nil, .Malformed
			}
		}
		cleaned, _ := filepath.clean(string(path), context.temp_allocator)
		if len(cleaned) <= 1 || !filepath.is_abs(cleaned) {
			return nil, .Malformed
		}
		tree := false
		if tree_val, has_tree := obj["tree"]; has_tree {
			tree_bool, tree_ok := tree_val.(json.Boolean)
			if !tree_ok {
				return nil, .Malformed
			}
			tree = bool(tree_bool)
		}
		symlink := false
		if symlink_val, has_symlink := obj["symlink"]; has_symlink {
			symlink_bool, symlink_ok := symlink_val.(json.Boolean)
			if !symlink_ok {
				return nil, .Malformed
			}
			symlink = bool(symlink_bool)
		}
		digest := ""
		if digest_val, has_digest := obj["digest"]; has_digest {
			digest_str, digest_ok := digest_val.(json.String)
			if !digest_ok || !store.is_valid_sha256(string(digest_str)) {
				return nil, .Malformed
			}
			digest = strings.to_lower(string(digest_str), context.temp_allocator)
		}
		clean_cask_dir, _ := filepath.clean(cask_dir, context.temp_allocator)
		if cleaned == clean_cask_dir || strings.has_prefix(clean_cask_dir, fmt.tprintf("%s/", cleaned)) {
			return nil, .Malformed
		}
		if tree && !is_safe_to_remove_dir(cleaned) {
			return nil, .Malformed
		}
		append(&records, Cask_Artifact_Record{path = cleaned, tree = tree, symlink = symlink, digest = digest})
	}
	return records[:], .Present
}

// cask_artifact_type_mismatch reports whether the entry at path
// is proven to be a different kind than the record describes
// (a recorded file replaced by a directory, a recorded tree by
// a regular file, either by a special file): a foreign
// replacement to preserve, completing the record, rather than
// an inspection failure to retry forever. Absence and
// uninspectable entries are not mismatches.
@(private)
cask_artifact_type_mismatch :: proc(path: string, tree: bool) -> bool {
	fi, ferr := os.lstat(path, context.temp_allocator)
	if ferr != nil {
		return false
	}
	type := fi.type
	os.file_info_delete(fi, context.temp_allocator)
	return type != (.Directory if tree else .Regular)
}

// remove_copied_cask_artifact_claimed deletes a copied artifact
// whose digest matched the record, claiming it first: the
// per-cask lock does not exclude another cask's install copying
// a new file to the same generic target between the digest
// check and a plain delete, which removed the other cask's
// file while its receipt still listed it. The destination is
// renamed no-replace to a claim sibling, the claimed entry is
// re-digested, and only an exact match is deleted; a changed
// or type-replaced entry is restored and completes the record
// (it is no longer ours), an uninspectable one is restored and
// stays incomplete, and a destination recreated meanwhile is
// never clobbered. Where the filesystem cannot claim
// atomically, the digest is rechecked immediately before a
// plain remove, as for owned links.
@(private)
remove_copied_cask_artifact_claimed :: proc(record: Cask_Artifact_Record, index: ^Stranded_Claim_Index) -> bool {
	lock_fd, lock_ok := claim_dir_lock_guard(record.path)
	if !lock_ok {
		fmt.printf("ubrew: could not acquire claim lock for %s; leaving it in place\n", record.path)
		return false
	}
	defer release_claim_dir_lock(lock_fd)
	claim_path, meta_path, claim_result := claim_destination(index, ".ubrew-remove-", record.path)
	switch claim_result {
	case .Claimed:
	case .Unsupported:
		warn_rename_no_replace_unsupported(index)
		current_digest, digest_ok := cask_artifact_digest(record.path, record.tree)
		if !digest_ok {
			if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == .Not_Exist ||
			   cask_artifact_type_mismatch(record.path, record.tree) {
				return true
			}
			return false
		}
		if current_digest != record.digest {
			return true // replacement preserved
		}
		// Reserve the partial-removal obligation BEFORE the
		// destructive removal, with an empty remainder digest:
		// a partial removal whose marker write then fails
		// otherwise leaves a remainder whose changed digest
		// reads as a foreign replacement next pass, completing
		// the record with owned files left behind. If the
		// reservation cannot be written, delete nothing and
		// stay retryable. The empty remainder keeps the
		// obligation binding even if the post-removal update
		// below fails.
		if !write_partial_remove_marker(record.path, record.digest, "") {
			fmt.printf("ubrew: could not record partial-removal obligation for %s; leaving it in place\n", record.path)
			return false
		}
		if remove_cask_artifact(record.path, record.tree) {
			return remove_partial_remove_marker(record.path)
		}
		remaining_digest, _ := cask_artifact_digest(record.path, record.tree)
		_ = write_partial_remove_marker(record.path, record.digest, remaining_digest)
		return false
	case .Failed, .Exhausted:
		// No atomic claim: a plain remove could delete a
		// competitor's replacement. Confirmed absence, a
		// type replacement, or changed content completes;
		// anything else stays incomplete for retry.
		current_digest, digest_ok := cask_artifact_digest(record.path, record.tree)
		if !digest_ok {
			if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == .Not_Exist ||
			   cask_artifact_type_mismatch(record.path, record.tree) {
				return true
			}
			fmt.printf("ubrew: could not claim copied artifact %s for removal; leaving it in place\n", record.path)
			return false
		}
		if current_digest != record.digest {
			return true
		}
		fmt.printf("ubrew: could not claim copied artifact %s for removal; leaving it in place\n", record.path)
		return false
	}
	defer note_claim_operation_complete(claim_path, meta_path)
	claimed_digest, digest_ok := cask_artifact_digest(claim_path, record.tree)
	if digest_ok && claimed_digest == record.digest {
		// Reserve the partial-removal obligation (v2
		// metadata, empty remainder digest) BEFORE deleting:
		// a partial removal whose metadata write then fails
		// otherwise restores a remainder whose changed digest
		// the next pass judges a foreign replacement,
		// completing the record over owned files left behind.
		// If the reservation cannot be written, restore the
		// untouched claim and stay retryable. The empty
		// remainder keeps the obligation binding even if the
		// post-removal update below fails.
		_, base := claim_destination_dir(record.path)
		partial_meta_path, meta_ok := write_partial_claim_metadata(claim_path, base, record.digest, "")
		if !meta_ok {
			if restore_claim(index, claim_path, record.path) {
				if len(meta_path) > 0 {
					_ = remove_claim_metadata(meta_path)
				}
			} else {
				fmt.printf("ubrew: claimed copied artifact retained at %s\n", claim_path)
			}
			return false
		}
		if !remove_cask_artifact(claim_path, record.tree) {
			remaining_digest, _ := cask_artifact_digest(claim_path, record.tree)
			_, _ = write_partial_claim_metadata(claim_path, base, record.digest, remaining_digest)
			fmt.printf("ubrew: partial removal of %s retained at %s for retry\n", record.path, claim_path)
			return false
		}
		return remove_claim_metadata(partial_meta_path) && remove_claim_metadata(meta_path)
	}
	// The entry actually claimed changed since the check (or
	// could not be verified): restore it without replacing
	// anything recreated at the destination. A proven change
	// or type replacement completes the record; an
	// uninspectable entry of the recorded type may still be
	// ours, so it stays incomplete for retry.
	proven_foreign := (digest_ok && claimed_digest != record.digest) ||
		cask_artifact_type_mismatch(claim_path, record.tree)
	if restore_claim(index, claim_path, record.path) {
		if proven_foreign {
			fmt.printf("ubrew: preserving %s: content changed since install\n", record.path)
		}
		return proven_foreign && remove_claim_metadata(meta_path)
	}
	fmt.printf("ubrew: copied artifact %s changed during removal; displaced entry retained at %s\n", record.path, claim_path)
	return false
}


// recover_copied_artifact_claims settles copied-artifact claims
// stranded beside record.path before the destination is judged
// (present or absent): a
// process that exited while digesting a claimed tree leaves the
// original path absent and the tree hidden under .ubrew-remove-*,
// possibly outside BIN_DIR where the owned-link sweep never looks,
// so accepting absence would delete the receipt and report
// success with the hidden tree remaining permanently. A claim
// whose digest matches the record is the recorded artifact and
// is deleted; a proven-different claim is restored to the
// destination (a foreign replacement to preserve); an active
// claim, an unattributable claim in the directory, or an
// uninspectable claim keeps removal incomplete for retry. A
// legacy record without a digest cannot prove ownership, so its
// claim is restored and preserved like the destination itself.
@(private)
recover_copied_artifact_claims :: proc(index: ^Stranded_Claim_Index, record: Cask_Artifact_Record) -> bool {
	lock_fd, lock_ok := claim_dir_lock_guard(record.path)
	if !lock_ok {
		fmt.printf("ubrew: could not acquire claim lock for %s; leaving it in place\n", record.path)
		return false
	}
	defer release_claim_dir_lock(lock_fd)
	dir, base := claim_destination_dir(record.path)
	fresh_if_changed := false
	force_rescan := false
	if unknown, conclusive := registry_unknown_claim_for(index, dir, base); unknown {
		force_rescan = true
	} else if !conclusive {
		fresh_if_changed = true
	}
	if !ensure_stranded_claims_scanned(index, dir, fresh_if_changed, force_rescan) {
		return false
	}
	complete := fmt.tprintf("%s\x00%s", dir, ".ubrew-remove-") not_in index.unattributable_claims
	indices := index.claims_by_destination[fmt.tprintf("%s\x00%s%s", dir, ".ubrew-remove-", base)]
	for claim_index in indices {
		claim := &index.claims[claim_index]
		if claim.settled {
			continue
		}
		if claim.active {
			// A live claimer may still delete or restore the
			// entry it holds; absence is not proven settled.
			if _, ferr := os.lstat(claim.claim_path, context.temp_allocator); ferr == nil {
				complete = false
			}
			continue
		}
		if _, ferr := os.lstat(claim.claim_path, context.temp_allocator); ferr == .Not_Exist {
			// Orphan metadata: the claimed entry already
			// settled (or never landed); removing the record
			// settles the claim.
			if !settle_stranded_claim(claim) {
				complete = false
			}
			continue
		}
		// A partial-removal obligation (v2 metadata) records a
		// failed removal, but only a digest matching the
		// original record or the recorded remainder proves the
		// claim is still that owned remainder: an empty
		// remainder digest (reserved before deletion, then
		// interrupted) cannot distinguish a partial remainder
		// from a replacement populated after the original was
		// deleted, so that ambiguous claim stays pending,
		// preserved with its metadata. A remainder matching
		// neither recorded digest (with a recorded remainder)
		// was changed by someone else and is preserved as
		// foreign below.
		if partial_base, partial_record_digest, partial_remaining, partial_ok := read_partial_claim_metadata(claim.meta_path); partial_ok && partial_base == claim.base {
			claimed_digest, digest_ok := cask_artifact_digest(claim.claim_path, record.tree)
			owned_remainder := digest_ok &&
				(claimed_digest == partial_record_digest ||
					(len(partial_remaining) > 0 && claimed_digest == partial_remaining))
			foreign_change := digest_ok && len(partial_remaining) > 0 && !owned_remainder
			if !owned_remainder && !foreign_change &&
			   !cask_artifact_type_mismatch(claim.claim_path, record.tree) {
				complete = false // ambiguous or uninspectable: keep pending
				continue
			}
			if owned_remainder {
				// Refresh the obligation to an empty
				// remainder before deleting, so a further
				// partial removal whose update write fails
				// stays retryable instead of reading as a
				// foreign change next pass.
				if _, meta_ok := write_partial_claim_metadata(claim.claim_path, claim.base, partial_record_digest, ""); !meta_ok {
					complete = false
					continue
				}
				if remove_cask_artifact(claim.claim_path, record.tree) {
					if !settle_stranded_claim(claim) {
						complete = false
					}
				} else {
					remaining_digest, _ := cask_artifact_digest(claim.claim_path, record.tree)
					_, _ = write_partial_claim_metadata(claim.claim_path, claim.base, partial_record_digest, remaining_digest)
					complete = false
				}
				continue
			}
		}
		claimed_digest, digest_ok := cask_artifact_digest(claim.claim_path, record.tree)
		if digest_ok && len(record.digest) > 0 && claimed_digest == record.digest {
			// Reserve the partial-removal obligation before
			// deleting (empty remainder), as in
			// remove_copied_cask_artifact_claimed: a partial
			// removal whose metadata write then fails must
			// stay retryable, not read as foreign next pass.
			partial_meta_path, meta_ok := write_partial_claim_metadata(claim.claim_path, claim.base, record.digest, "")
			if !meta_ok {
				complete = false
				continue
			}
			if !remove_cask_artifact(claim.claim_path, record.tree) {
				remaining_digest, _ := cask_artifact_digest(claim.claim_path, record.tree)
				_, _ = write_partial_claim_metadata(claim.claim_path, claim.base, record.digest, remaining_digest)
				complete = false
				continue
			}
			if !remove_claim_metadata(partial_meta_path) || !settle_stranded_claim(claim) {
				complete = false
			}
			continue
		}
		proven_foreign := len(record.digest) == 0 ||
			(digest_ok && claimed_digest != record.digest) ||
			cask_artifact_type_mismatch(claim.claim_path, record.tree)
		if !proven_foreign {
			fmt.printf("ubrew: could not verify claimed copied artifact %s; leaving it in place\n", claim.claim_path)
			complete = false
			continue
		}
		if restore_claim(index, claim.claim_path, record.path) {
			if !settle_stranded_claim(claim) {
				complete = false
			}
		} else if _, ferr := os.lstat(claim.claim_path, context.temp_allocator); ferr == .Not_Exist {
			if !settle_stranded_claim(claim) {
				complete = false
			}
		} else {
			fmt.printf("ubrew: claimed copied artifact retained at %s\n", claim.claim_path)
			complete = false
		}
	}
	return complete
}

// remove_cask_artifact_records removes every manifest record,
// reporting whether all removals succeeded and whether a
// .desktop record was among them (mime defaults cleared here,
// desktop database refresh left to the caller). Symlink records
// — and any record whose current entry is a symlink, which
// covers receipts written before the symlink field existed —
// are removed only through ownership-claimed cleanup scoped to
// cask_dir: the manifest records a destination, not permanent
// ownership of it, and another cask's replacement link at that
// destination must survive. Copied artifacts keep the plain
// removal path. index is the caller's per-pass stranded-claim
// index, shared with the owned-link sweep. A .desktop record's
// MIME defaults clear only once its entry is confirmed gone:
// when the ownership check preserves another cask's replacement
// link at that destination, its associations are that cask's to
// keep. mime_dirs injects the MIME directories for tests (see
// clear_desktop_mime_defaults).
remove_cask_artifact_records :: proc(records: []Cask_Artifact_Record, cask_dir: string, index: ^Stranded_Claim_Index = nil, mime_dirs: []string = nil) -> (ok: bool, removed_desktop: bool) {
	own_index: Stranded_Claim_Index
	idx := index
	if idx == nil {
		stranded_claim_index_init(&own_index)
		idx = &own_index
	}
	defer if idx == &own_index {
		stranded_claim_index_destroy(&own_index)
	}
	ok = true
	for record in records {
		is_desktop := strings.has_suffix(record.path, ".desktop")
		// clear_desktop_if_gone clears the record's MIME
		// defaults once no entry remains at its path (removed
		// here, or already absent). A preserved foreign link
		// or a failed removal leaves both the entry and its
		// associations in place.
		clear_desktop_if_gone :: proc(record_path: string, is_desktop: bool, mime_dirs: []string, removed_desktop: ^bool) {
			if !is_desktop {
				return
			}
			if fi, ferr := os.lstat(record_path, context.temp_allocator); ferr == nil {
				os.file_info_delete(fi, context.temp_allocator)
				return
			} else if ferr != .Not_Exist && !artifact_path_confirmed_absent(record_path) {
				return
			}
			removed_desktop^ = true
			clear_desktop_mime_defaults(os.base(record_path), mime_dirs)
		}
		// A confirmed non-directory ancestor (e.g. BIN_DIR
		// replaced by a regular file) proves no recorded
		// artifact can exist beneath it: the record is
		// complete and the replacement ancestor preserved,
		// like remove_cask_artifact's absence handling.
		// Without this, symlink-record removal fails ENOTDIR
		// on every retry and uninstall retains the Caskroom
		// entry forever. Permission or unknown inspection
		// failures are not absence
		// (artifact_path_confirmed_absent rejects them), and
		// the general owned-link path keeps its stricter
		// uninspectable-is-incomplete policy.
		// Confirmed ancestor absence is judged before claim
		// recovery: a non-directory or missing ancestor (e.g.
		// bin replaced by a regular file) proves neither the
		// artifact nor any claim sibling under that ancestor
		// can exist, while recovery cannot even enumerate the
		// directory and would fail every retry, retaining the
		// Caskroom entry forever. Only the artifact itself
		// missing (parent present) is not confirmed absence,
		// so stranded-claim recovery below still runs then:
		// the claimed entry may be the recorded artifact
		// hidden under its claim name. A restored foreign
		// entry falls through to the ordinary judging below.
		// Symlink records recover claims through the
		// owned-link path instead.
		if artifact_path_confirmed_absent(record.path) {
			clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
			continue
		}
		if !record.symlink {
			// Recovery runs even when the destination exists:
			// a replacement recreated after the claim was
			// stranded must not hide the hidden claim. A
			// matching claim is deleted, the replacement is
			// preserved by the judging below, and a claim
			// that cannot be settled (e.g. a foreign claim
			// whose restore the replacement blocks) keeps
			// removal incomplete so the receipt is retained.
			if !recover_copied_artifact_claims(idx, record) {
				ok = false
				continue
			}
			// A partial-removal marker (unsupported-claim
			// filesystem) keeps the cleanup obligation for a
			// remainder whose digest no longer matches the
			// record: retry deleting it until gone instead of
			// judging it a foreign replacement. A remainder
			// matching neither recorded digest was changed by
			// someone else: drop the marker and judge it
			// ordinarily below.
			if marker_record_digest, marker_remaining, marker_ok := read_partial_remove_marker(record.path); marker_ok {
				if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == .Not_Exist {
					if !remove_partial_remove_marker(record.path) {
						ok = false
					}
					clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
					continue
				}
				current_digest, digest_ok := cask_artifact_digest(record.path, record.tree)
				// Only a match against the original or recorded
				// remainder digest proves ownership. An empty
				// remainder (reserved before deletion, then
				// interrupted before the marker cleared) cannot
				// distinguish a partial remainder from a
				// replacement installed after the original was
				// deleted: preserve it and keep cleanup pending
				// rather than authorizing deletion on a guess.
				owned_remainder := digest_ok &&
					(current_digest == marker_record_digest ||
						(len(marker_remaining) > 0 && current_digest == marker_remaining))
				foreign_change := digest_ok && len(marker_remaining) > 0 && !owned_remainder
				if !owned_remainder && !foreign_change {
					ok = false
					clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
					continue
				}
				if owned_remainder {
					effective := record
					effective.digest = current_digest
					if remove_copied_cask_artifact_claimed(effective, idx) {
						if !remove_partial_remove_marker(record.path) {
							ok = false
						}
					} else {
						// Refresh the obligation with the
						// original record digest and the new
						// remainder, unless the remainder was
						// claimed (its v2 metadata now carries
						// the obligation and the destination is
						// absent; the marker is retired by the
						// absent branch once recovery settles).
						if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == nil {
							remaining_digest, _ := cask_artifact_digest(record.path, record.tree)
							_ = write_partial_remove_marker(record.path, marker_record_digest, remaining_digest)
						}
						ok = false
					}
					clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
					continue
				}
				_ = remove_partial_remove_marker(record.path)
			}
		}
		is_symlink := record.symlink
		if !is_symlink {
			if fi, ferr := os.lstat(record.path, context.temp_allocator); ferr == nil {
				is_symlink = fi.type == .Symlink
				os.file_info_delete(fi, context.temp_allocator)
			}
		}
		if is_symlink {
			complete, _ := remove_owned_link_matching(record.path, cask_dir, "", true, idx)
			ok = complete && ok
			clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
			continue
		}
		if record.tree && os.is_dir(record.path) && !is_safe_to_remove_dir(record.path) {
			fmt.printf("ubrew: refusing to remove protected artifact directory %s\n", record.path)
			ok = false
			continue
		}
		// Copied-artifact ownership: delete only the exact
		// content this installation recorded. A changed
		// destination is another cask's replacement and is
		// preserved (complete: it is no longer ours to
		// remove); a legacy record without a digest cannot
		// prove ownership either, so it is preserved too
		// rather than deleting on a guess. An uninspectable
		// destination stays incomplete for retry.
		if record.digest == "" {
			if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == nil {
				fmt.printf("ubrew: preserving %s: no recorded identity to prove ownership\n", record.path)
			}
			clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
			continue
		}
		current_digest, digest_ok := cask_artifact_digest(record.path, record.tree)
		if !digest_ok {
			if _, ferr := os.lstat(record.path, context.temp_allocator); ferr == .Not_Exist {
				clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
				continue
			}
			// A proven type replacement (recorded file now a
			// directory, recorded tree now a file) is a
			// foreign entry to preserve, completing the
			// record like changed content; only a genuine
			// inspection failure of the recorded type stays
			// incomplete, or every retry fails on the same
			// replacement and retains the Caskroom entry.
			if cask_artifact_type_mismatch(record.path, record.tree) {
				fmt.printf("ubrew: preserving %s: replaced since install\n", record.path)
				clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
				continue
			}
			fmt.printf("ubrew: could not verify copied artifact %s; leaving it in place\n", record.path)
			ok = false
			continue
		}
		if current_digest != record.digest {
			fmt.printf("ubrew: preserving %s: content changed since install\n", record.path)
			clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
			continue
		}
		ok = remove_copied_cask_artifact_claimed(record, idx) && ok
		clear_desktop_if_gone(record.path, is_desktop, mime_dirs, &removed_desktop)
	}
	return ok, removed_desktop
}

// remove_owned_cask_links sweeps bin_dir for symlinks proven to
// point into cask_dir (any installed version) and removes only
// those: the stale-artifact cover for installs predating the
// manifest, and for links whose names the current artifact list
// no longer declares. Foreign links and regular files are
// preserved by the claim-and-rejudge removal. One
// Stranded_Claim_Index serves the whole sweep (the caller's,
// shared with manifest removal, or a local one): a fresh index
// per link rescanned the destination directory for stranded
// claims every time, quadratic in the bin directory's size —
// including font removals with no owned bin links at all.
remove_owned_cask_links :: proc(bin_dir, cask_dir: string, index: ^Stranded_Claim_Index = nil) -> bool {
	infos, err := os.read_directory_by_path(bin_dir, -1, context.allocator)
	if err != nil {
		// Absent bin dir, a non-directory ancestor, or bin_dir
		// itself replaced by a regular file / dangling symlink
		// (artifact_path_confirmed_absent judges ancestors
		// only, so bin_dir itself needs its own check): no
		// owned link can exist beneath it, the replacement is
		// preserved, and uninstall must not retain the
		// Caskroom entry on every retry. Permission or unknown
		// failures still report incomplete.
		return err == .Not_Exist || artifact_path_confirmed_absent(bin_dir) ||
			artifact_dir_confirmed_absent(bin_dir)
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	own_index: Stranded_Claim_Index
	idx := index
	if idx == nil {
		stranded_claim_index_init(&own_index)
		idx = &own_index
	}
	defer if idx == &own_index {
		stranded_claim_index_destroy(&own_index)
	}
	ok := true
	// Resolve claim entries to their original destinations
	// first: an interrupted sweep can leave a competitor's
	// link hidden under a claim name with the original
	// destination absent, so sweeping only the entries present
	// judged the claim name itself (foreign, preserved) and
	// reported success with the destination still missing.
	// Recovering through the original destination restores a
	// foreign claim, removes an owned one, and keeps active
	// or unattributable claims incomplete.
	claim_destinations := make([dynamic]string, context.temp_allocator)
	for info in infos {
		original := ""
		unattributable := false
		claim_prefixes := []string{".ubrew-remove-", ".ubrew-repair-"}
		for prefix in claim_prefixes {
			if _, base, parsed := parse_claim_entry_name(prefix, info.name); parsed {
				original = base
				break
			}
			if _, is_stem := parse_claim_stem_name(prefix, info.name); is_stem {
				meta_path := fmt.tprintf("%s/%s%s", bin_dir, info.name, CLAIM_METADATA_SUFFIX)
				if base, meta_ok := read_claim_metadata(meta_path); meta_ok {
					original = base
				} else {
					unattributable = true
				}
				break
			}
		}
		if unattributable {
			ok = false
			continue
		}
		if original == "" {
			continue
		}
		destination := fmt.tprintf("%s/%s", bin_dir, original)
		seen := false
		for existing in claim_destinations {
			if existing == destination {
				seen = true
				break
			}
		}
		if !seen {
			append(&claim_destinations, destination)
		}
	}
	for destination in claim_destinations {
		cleaned, _ := filepath.clean(destination, context.temp_allocator)
		complete, _ := remove_owned_link_matching(cleaned, cask_dir, "", true, idx)
		ok = complete && ok
	}
	for info in infos {
		if info.type != .Symlink {
			continue
		}
		// Claim entries were settled through their original
		// destinations above; judging the claim name itself
		// would only re-preserve a foreign entry.
		is_claim := false
		claim_prefixes := []string{".ubrew-remove-", ".ubrew-repair-"}
		for prefix in claim_prefixes {
			if _, _, parsed := parse_claim_entry_name(prefix, info.name); parsed {
				is_claim = true
				break
			}
			if _, is_stem := parse_claim_stem_name(prefix, info.name); is_stem {
				is_claim = true
				break
			}
		}
		if is_claim {
			continue
		}
		cleaned, _ := filepath.clean(info.fullpath, context.temp_allocator)
		complete, _ := remove_owned_link_matching(cleaned, cask_dir, "", true, idx)
		ok = complete && ok
	}
	return ok
}

install_cask_locked :: proc(c: cask.Cask) -> bool {
	if !cask_host_supported(c) {
		return false
	}
	// External artifacts this installation actually creates,
	// persisted in the receipt for removal (see
	// Cask_Artifact_Record).
	records := make([dynamic]Cask_Artifact_Record, 0, 8, context.temp_allocator)

	for art in c.artifacts {
		if _, ok := art.(cask.Font_Artifact); ok {
			// Snapshot whether this cask's fonts directory already
			// held fonts (a previous install) before installing, so
			// a metadata failure below can roll back a fresh partial
			// install without deleting a previous install's fonts.
			// Only a conclusively empty snapshot authorizes removing
			// the whole directory; an uninspectable one may hide
			// pre-existing fonts, so it disables that rollback.
			flat := flatten_token(c.token)
			fonts_dir := ""
			fonts_state := Dir_Entries_State.Unknown
			if home_dir := os.get_env("HOME", context.temp_allocator); home_dir != "" {
				fonts_dir = fmt.tprintf("%s/.local/share/fonts/ubrew/%s", home_dir, flat)
				fonts_state = dir_entries_state(fonts_dir)
			}
			if !install_font_cask(c, &records) {
				return false
			}
			if write_cask_metadata(c, "unknown", records[:]) {
				return true
			}
			// Metadata write failed. When no metadata caskfile
			// landed, a version name outside the installed-dir
			// whitelist (e.g. "rolling") leaves the staged extract
			// directory invisible to cask_dir_is_installed:
			// uninstall reports "not installed" (and --force
			// succeeds) while staged files and fonts stay behind.
			// Remove the partial install instead. When a caskfile
			// did land (only the receipt failed), the install is
			// detectable and uninstallable, so keep it intact.
			cask_dir := fmt.tprintf("%s/%s", CASKROOM_DIR, flat)
			if !cask_metadata_caskfile_exists(cask_dir, flat) {
				ver := c.version
				if ver == "" {
					ver = "unknown"
				}
				ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)
				extract_dir := fmt.tprintf("%s/%s", cask_dir, ver_flat)
				if err := os.remove_all(extract_dir); err != nil {
					fmt.printf("Warning: failed to remove partial font cask staging %s: %v\n", extract_dir, err)
				}
				if fonts_state == .Empty && fonts_dir != "" {
					if err := os.remove_all(fonts_dir); err != nil {
						fmt.printf("Warning: failed to remove partial font install %s: %v\n", fonts_dir, err)
					} else {
						platform.exec_cmd("fc-cache", []string{"fc-cache", "-f"})
					}
				} else if fonts_state == .Unknown && fonts_dir != "" {
					fmt.printf("Warning: could not inspect %s before installing; leaving its fonts in place rather than risk deleting a previous install's fonts\n", fonts_dir)
				}
			}
			return false
		}
	}
	for art in c.artifacts {
		if _, ok := art.(cask.Wallpaper_Artifact); ok {
			if !install_wallpaper_cask(c, &records) {
				return false
			}
			return write_cask_metadata(c, "latest", records[:])
		}
	}
	for art in c.artifacts {
		if _, ok := art.(cask.AppImage_Artifact); ok {
			if !install_appimage_cask(c, &records) {
				return false
			}
			return write_cask_metadata(c, "latest", records[:])
		}
	}
	for art in c.artifacts {
		if _, ok := art.(cask.Binary_Artifact); ok {
			if !install_binary_cask(c, &records) {
				return false
			}
			return write_cask_metadata(c, "latest", records[:])
		}
		if _, ok := art.(cask.Generic_Artifact); ok {
			if !install_binary_cask(c, &records) {
				return false
			}
			return write_cask_metadata(c, "latest", records[:])
		}
	}

	fmt.println("Error: Only font, wallpaper, AppImage, binary, and generic artifact casks are currently supported by ubrew.")
	return false
}

@(private)
cask_receipt_tmp_counter: i64

// write_cask_metadata records a successful cask install in the
// Homebrew-compatible Caskroom metadata layout:
// `<Caskroom>/<token>/.metadata/<version>/<timestamp>/Casks/<token>.json`
// plus an INSTALL_RECEIPT.json tab at the .metadata root. Homebrew only
// treats a cask as installed when the metadata caskfile exists, so this
// must run on every successful install or the cask stays invisible to
// brew-driven tooling.
write_cask_metadata :: proc(c: cask.Cask, version_fallback: string, records: []Cask_Artifact_Record = nil) -> bool {
	flat := flatten_token(c.token)
	ver := c.version
	if ver == "" {
		ver = version_fallback
	}
	ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

	dtime, ok := time.time_to_datetime(time.now())
	if !ok {
		fmt.println("Error: failed to compute install timestamp for cask metadata")
		return false
	}
	timestamp := fmt.tprintf(
		"%04d%02d%02d%02d%02d%02d.%03d",
		dtime.year, dtime.month, dtime.day,
		dtime.hour, dtime.minute, dtime.second,
		dtime.nano / 1_000_000,
	)

	casks_dir := fmt.tprintf("%s/%s/.metadata/%s/%s/Casks", CASKROOM_DIR, flat, ver_flat, timestamp)
	if os.make_directory_all(casks_dir, os.perm(0o755)) != nil {
		fmt.printf("Error: failed to create cask metadata dir %s\n", casks_dir)
		return false
	}
	caskfile := fmt.tprintf("%s/%s.json", casks_dir, flat)
	if os.write_entire_file_from_string(caskfile, "{}\n") != nil {
		fmt.printf("Error: failed to write cask metadata file %s\n", caskfile)
		return false
	}

	arch := "x86_64"
	when ODIN_ARCH == .arm64 {
		arch = "arm64"
	}
	receipt_path := fmt.tprintf("%s/%s/.metadata/INSTALL_RECEIPT.json", CASKROOM_DIR, flat)

	// Use json.marshal, not fmt.tprintf with %q, so externally sourced
	// version strings receive RFC 8259 JSON escaping.
	Cask_Receipt_Empty :: struct {}
	Cask_Receipt_Source :: struct {
		tap:     string `json:"tap,omitempty"`,
		// token: the cask's original token as fetched (bare for tap
		// and Homebrew casks, user/name for registry casks). The
		// flattened directory name alone is ambiguous — alice-app
		// can be alice/tools' bare-token cask alice-app or the
		// registry form of alice/tools/app — and the tap alone
		// cannot separate those, so bundle matching compares the
		// recorded token as well. Absent in older receipts.
		token:   string `json:"token,omitempty"`,
		version: string `json:"version"`,
	}
	Cask_Receipt :: struct {
		homebrew_version:         string              `json:"homebrew_version"`,
		loaded_from_api:          bool                `json:"loaded_from_api"`,
		loaded_from_internal_api: bool                `json:"loaded_from_internal_api"`,
		uninstall_flight_blocks:  bool                `json:"uninstall_flight_blocks"`,
		installed_as_dependency:  bool                `json:"installed_as_dependency"`,
		installed_on_request:     bool                `json:"installed_on_request"`,
		time:                     i64                 `json:"time"`,
		runtime_dependencies:     Cask_Receipt_Empty  `json:"runtime_dependencies"`,
		source:                   Cask_Receipt_Source `json:"source"`,
		arch:                     string              `json:"arch"`,
		uninstall_artifacts:      []string            `json:"uninstall_artifacts"`,
		ubrew_artifacts:          []Cask_Artifact_Record `json:"ubrew_artifacts,omitempty"`,
	}
	finalize_cask_artifact_digests(records)
	receipt := Cask_Receipt{
		homebrew_version         = UBREW_HOMEBREW_VERSION,
		loaded_from_api          = true,
		loaded_from_internal_api = false,
		uninstall_flight_blocks  = false,
		installed_as_dependency  = false,
		installed_on_request     = true,
		time                     = time.time_to_unix(time.now()),
		runtime_dependencies     = Cask_Receipt_Empty{},
		// Record fetch provenance: tap casks install under their
		// bare token, so the receipt tap distinguishes same-named
		// casks from different taps when bundle check/install match
		// a qualified entry, and the recorded token separates a
		// bare token that merely flattens like a qualified entry
		// (alice/tools' alice-app vs alice/tools/app).
		source                   = Cask_Receipt_Source{tap = c.tap, token = c.token, version = ver},
		arch                     = arch,
		uninstall_artifacts      = []string{},
		ubrew_artifacts          = records,
	}
	payload, merr := json.marshal(receipt)
	if merr != nil {
		fmt.printf("Warning: failed to marshal cask install receipt for %s: %v\n", c.token, merr)
		return false
	}
	defer delete(payload)
	// Publish the receipt atomically (temp file in the same
	// directory + rename): an in-place truncating write that
	// fails after opening leaves an empty/truncated receipt,
	// which uninstall reads as a malformed manifest and can
	// never clear (the guard is fail-closed by design). A
	// failed write here leaves the receipt either complete
	// (the previous one) or absent, and an absent receipt
	// takes the legacy removal path. The temp name is unique
	// per process and write; a killed writer leaves at most a
	// stale temp sibling in .metadata.
	metadata_dir := fmt.tprintf("%s/%s/.metadata", CASKROOM_DIR, flat)
	tmp_path := fmt.tprintf("%s/.INSTALL_RECEIPT.json.tmp-%d-%d", metadata_dir, os.get_pid(),
		intrinsics.atomic_add(&cask_receipt_tmp_counter, i64(1)))
	if os.write_entire_file(tmp_path, payload) != nil {
		_ = os.remove(tmp_path)
		fmt.printf("Error: failed to write cask install receipt %s\n", receipt_path)
		return false
	}
	if os.rename(tmp_path, receipt_path) != nil {
		_ = os.remove(tmp_path)
		fmt.printf("Error: failed to write cask install receipt %s\n", receipt_path)
		return false
	}

	fmt.printf("==> Wrote Caskroom metadata for %s\n", c.token)
	return true
}

path_contains_symlink :: proc(root, rel_path: string) -> bool {
	parts := strings.split(rel_path, "/", context.temp_allocator)
	defer delete(parts, context.temp_allocator)
	curr := strings.clone(root, context.temp_allocator)
	for part in parts {
		if len(part) == 0 || part == "." {
			continue
		}
		curr = fmt.tprintf("%s/%s", curr, part)
		if fi, err := os.lstat(curr, context.temp_allocator); err == nil {
			defer os.file_info_delete(fi, context.temp_allocator)
			if fi.type == .Symlink {
				return true
			}
		}
	}
	return false
}

materialize_preflight_file :: proc(extract_dir: string, pf: cask.Preflight_File) -> bool {
	if strings.has_prefix(pf.path, "/") || strings.contains(pf.path, "..") {
		return false
	}
	if path_contains_symlink(extract_dir, pf.path) {
		fmt.printf("Warning: rejecting preflight file traversing symlink: %s\n", pf.path)
		return false
	}
	target_file := fmt.tprintf("%s/%s", extract_dir, pf.path)
	if fi, lstat_err := os.lstat(target_file, context.temp_allocator); lstat_err == nil {
		defer os.file_info_delete(fi, context.temp_allocator)
		if fi.type == .Symlink {
			fmt.printf("Warning: rejecting preflight file over symlink: %s\n", pf.path)
			return false
		}
	}

	parent := dir_name(target_file)
	_ = os.make_directory_all(parent, os.perm(0o755))

	flags := os.O_WRONLY | os.O_CREATE | (pf.no_overwrite ? os.O_EXCL : os.O_TRUNC)
	fd, open_err := os.open(target_file, flags, os.Permissions_Default_File)
	if open_err != nil {
		if pf.no_overwrite && os.exists(target_file) {
			fmt.printf("==> Skipping existing preflight file (overwrite: false): %s\n", pf.path)
			return true
		}
		fmt.printf("Warning: failed writing preflight file %s: %v\n", pf.path, open_err)
		return false
	}
	_, write_err := os.write(fd, transmute([]u8)pf.content)
	os.close(fd)
	if write_err != nil {
		fmt.printf("Warning: failed writing preflight file %s: %v\n", pf.path, write_err)
		return false
	}
	fmt.printf("==> Staged preflight file: %s\n", pf.path)
	return true
}

materialize_preflight_files :: proc(extract_dir: string, preflight_files: []cask.Preflight_File) -> bool {
	for pf in preflight_files {
		if !materialize_preflight_file(extract_dir, pf) {
			return false
		}
	}
	return true
}

// generic_dir_destination_prepare makes a generic directory
// artifact's destination safe to copy onto and later record
// as owned. cp -R into an existing populated directory merges
// the source inside it, and recording the whole destination
// then made uninstall delete the user's pre-existing files
// with the copied tree. An absent destination is ready; an
// empty directory is removed so the copy lands at the target
// itself; a populated destination is cleared only when a
// prior manifest record (the installed receipt's, or one
// recorded earlier in this install) proves this cask owns
// its exact current content — a reinstall of its own tree.
// Anything else refuses, preserving the user's files.
Generic_Dir_Action :: enum {
	Proceed,
	Remove_Empty,
	Remove_Tree,
}

// prior_manifest_removes_target reports whether uninstalling the
// currently installed cask manifest will verify and safely remove
// the existing entry at dest (exact file/tree match or an unchanged
// recorded ancestor tree), leaving dest absent for the replacement.
@(private)
prior_manifest_removes_target :: proc(dest: string, prior_records: []Cask_Artifact_Record) -> bool {
	normalized := normalize_cask_artifact_path(dest)
	if len(normalized) == 0 {
		return false
	}
	for record in prior_records {
		is_exact := record.path == normalized
		is_ancestor := record.tree && strings.has_prefix(normalized, fmt.tprintf("%s/", record.path))
		if !is_exact && !is_ancestor {
			continue
		}
		if record.symlink {
			continue
		}
		if len(record.digest) == 0 {
			continue
		}
		if record.tree && os.is_dir(record.path) && !is_safe_to_remove_dir(record.path) {
			continue
		}
		current_digest, digest_ok := cask_artifact_digest(record.path, record.tree)
		if digest_ok && current_digest == record.digest {
			return true
		}
	}
	return false
}

// generic_dir_destination_check enforces the destination safety
// rules for generic directory artifacts without modifying disk so
// replacement validation and install_cask_locked share one policy.
@(private)
generic_dir_destination_check :: proc(dest: string, prior_records: []Cask_Artifact_Record, current_records: ^[dynamic]Cask_Artifact_Record = nil) -> (action: Generic_Dir_Action, allowed: bool) {
	normalized := normalize_cask_artifact_path(dest)
	if len(normalized) == 0 || !is_safe_to_remove_dir(normalized) {
		return .Proceed, false
	}
	fi, ferr := os.lstat(dest, context.temp_allocator)
	if ferr != nil {
		return .Proceed, ferr == .Not_Exist
	}
	type := fi.type
	os.file_info_delete(fi, context.temp_allocator)
	if type != .Directory {
		return .Proceed, false
	}
	infos, rerr := os.read_directory_by_path(dest, -1, context.allocator)
	if rerr != nil {
		return .Proceed, false
	}
	empty := len(infos) == 0
	os.file_info_slice_delete(infos, context.allocator)
	if empty {
		return .Remove_Empty, true
	}
	if !is_safe_to_remove_dir(dest) {
		return .Proceed, false
	}
	proven_ours :: proc(records: []Cask_Artifact_Record, normalized, dest: string) -> bool {
		for record in records {
			if record.path == normalized && record.tree && len(record.digest) > 0 {
				current_digest, digest_ok := cask_artifact_digest(dest, true)
				return digest_ok && current_digest == record.digest
			}
		}
		return false
	}
	if proven_ours(prior_records, normalized, dest) ||
	   (current_records != nil && proven_ours(current_records[:], normalized, dest)) {
		return .Remove_Tree, true
	}
	return .Proceed, false
}

@(private)
find_matching_tree_record :: proc(records: []Cask_Artifact_Record, normalized, target_path: string) -> (Cask_Artifact_Record, bool) {
	if len(records) == 0 {
		return {}, false
	}
	current_digest, digest_ok := cask_artifact_digest(target_path, true)
	if !digest_ok {
		return {}, false
	}
	for record in records {
		if record.path == normalized && record.tree && !record.symlink && len(record.digest) > 0 && current_digest == record.digest {
			return record, true
		}
	}
	return {}, false
}

@(private)
recover_generic_dir_claims :: proc(index: ^Stranded_Claim_Index, normalized: string, prior_records: []Cask_Artifact_Record, current_records: ^[dynamic]Cask_Artifact_Record) -> bool {
	seen := make([dynamic]string, context.temp_allocator)
	recover_from := proc(index: ^Stranded_Claim_Index, normalized: string, records: []Cask_Artifact_Record, seen: ^[dynamic]string) -> bool {
		for record in records {
			if record.path != normalized || !record.tree || record.symlink || len(record.digest) == 0 {
				continue
			}
			duplicate := false
			for d in seen^ {
				if d == record.digest {
					duplicate = true
					break
				}
			}
			if duplicate {
				continue
			}
			append(seen, record.digest)
			if !recover_copied_artifact_claims(index, record) {
				return false
			}
		}
		return true
	}
	if !recover_from(index, normalized, prior_records, &seen) {
		return false
	}
	if current_records != nil && !recover_from(index, normalized, current_records[:], &seen) {
		return false
	}
	return true
}

@(private)
generic_dir_destination_prepare :: proc(dest: string, prior_records: []Cask_Artifact_Record, current_records: ^[dynamic]Cask_Artifact_Record = nil) -> bool {
	normalized := normalize_cask_artifact_path(dest)
	if len(normalized) == 0 || !is_safe_to_remove_dir(normalized) {
		return false
	}
	claim_index: Stranded_Claim_Index
	stranded_claim_index_init(&claim_index)
	defer stranded_claim_index_destroy(&claim_index)
	// Settle any stranded .ubrew-remove- claim before accepting an absent
	// destination or inspecting a present one (recover_copied_artifact_claims
	// acquires the destination lock itself).
	if !recover_generic_dir_claims(&claim_index, normalized, prior_records, current_records) {
		return false
	}
	if marker_record_digest, marker_remaining, marker_ok := read_partial_remove_marker(normalized); marker_ok {
		lock_fd, lock_ok := claim_dir_lock_guard(normalized)
		if !lock_ok {
			return false
		}
		defer release_claim_dir_lock(lock_fd)
		if marker_record_digest, marker_remaining, marker_ok = read_partial_remove_marker(normalized); marker_ok {
			if _, ferr := os.lstat(normalized, context.temp_allocator); ferr == .Not_Exist {
				if !remove_partial_remove_marker(normalized) {
					return false
				}
			} else if ferr != nil {
				return false
			} else {
				current_digest, digest_ok := cask_artifact_digest(normalized, true)
				owned_remainder := digest_ok &&
					(current_digest == marker_record_digest ||
						(len(marker_remaining) > 0 && current_digest == marker_remaining))
				if !owned_remainder {
					return false
				}
				if !write_partial_remove_marker(normalized, marker_record_digest, "") {
					return false
				}
				if !remove_cask_artifact(normalized, true) {
					remaining_digest, _ := cask_artifact_digest(normalized, true)
					_ = write_partial_remove_marker(normalized, marker_record_digest, remaining_digest)
					return false
				}
				if !remove_partial_remove_marker(normalized) {
					return false
				}
			}
		}
	}
	action, allowed := generic_dir_destination_check(normalized, prior_records, current_records)
	if !allowed {
		return false
	}
	switch action {
	case .Proceed:
		return true
	case .Remove_Empty:
		return os.remove(normalized) == nil
	case .Remove_Tree:
		lock_fd, lock_ok := claim_dir_lock_guard(normalized)
		if !lock_ok {
			return false
		}
		defer release_claim_dir_lock(lock_fd)
		// Re-check under the destination lock, then claim the tree under the
		// shared .ubrew-remove- infrastructure and re-verify its digest before
		// deleting so content added after the initial check is restored and
		// interrupted deletions remain recoverable.
		recheck_action, recheck_allowed := generic_dir_destination_check(normalized, prior_records, current_records)
		if !recheck_allowed {
			return false
		}
		switch recheck_action {
		case .Proceed:
			return true
		case .Remove_Empty:
			return os.remove(normalized) == nil
		case .Remove_Tree:
		}
		claim_path, meta_path, claim_result := claim_destination(&claim_index, ".ubrew-remove-", normalized)
		switch claim_result {
		case .Claimed:
		case .Unsupported:
			warn_rename_no_replace_unsupported(&claim_index)
			matched_record, matched_ok := find_matching_tree_record(prior_records, normalized, normalized)
			if !matched_ok && current_records != nil {
				matched_record, matched_ok = find_matching_tree_record(current_records[:], normalized, normalized)
			}
			if !matched_ok {
				return false
			}
			if !write_partial_remove_marker(normalized, matched_record.digest, "") {
				return false
			}
			if remove_cask_artifact(normalized, true) {
				return remove_partial_remove_marker(normalized)
			}
			remaining_digest, _ := cask_artifact_digest(normalized, true)
			_ = write_partial_remove_marker(normalized, matched_record.digest, remaining_digest)
			return false
		case .Failed, .Exhausted:
			return false
		}
		defer note_claim_operation_complete(claim_path, meta_path)
		matched_record, matched_ok := find_matching_tree_record(prior_records, normalized, claim_path)
		if !matched_ok && current_records != nil {
			matched_record, matched_ok = find_matching_tree_record(current_records[:], normalized, claim_path)
		}
		if !matched_ok {
			if restore_claim(&claim_index, claim_path, normalized) {
				_ = remove_claim_metadata(meta_path)
			} else {
				fmt.eprintf("Warning: destination %s changed during replacement; claimed tree retained at %s\n", normalized, claim_path)
			}
			return false
		}
		_, base := claim_destination_dir(normalized)
		partial_meta_path, meta_ok := write_partial_claim_metadata(claim_path, base, matched_record.digest, "")
		if !meta_ok {
			if restore_claim(&claim_index, claim_path, normalized) {
				_ = remove_claim_metadata(meta_path)
			} else {
				fmt.eprintf("Warning: could not persist partial-removal metadata for %s; claimed tree retained at %s\n", normalized, claim_path)
			}
			return false
		}
		if !remove_cask_artifact(claim_path, true) {
			remaining_digest, _ := cask_artifact_digest(claim_path, true)
			_, _ = write_partial_claim_metadata(claim_path, base, matched_record.digest, remaining_digest)
			fmt.eprintf("Warning: partial removal of %s retained at %s for retry\n", normalized, claim_path)
			return false
		}
		return remove_claim_metadata(partial_meta_path) && remove_claim_metadata(meta_path)
	}
	return false
}

install_binary_cask :: proc(c: cask.Cask, records: ^[dynamic]Cask_Artifact_Record = nil) -> bool {
	if len(c.url) == 0 {
		fmt.println("Error: Cask has no download URL.")
		return false
	}

	home_dir := os.get_env("HOME", context.temp_allocator)
	if home_dir == "" {
		fmt.println("Error: $HOME is not set.")
		return false
	}

	bin_dir := BIN_DIR
	_ = os.make_directory_all(bin_dir, os.perm(0o755))

	cache_dir := CACHE_DIR
	_ = os.make_directory_all(cache_dir, os.perm(0o755))

	flat := flatten_token(c.token)
	ver := c.version
	if ver == "" {
		ver = "latest"
	}
	ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

	dl_path := cask_download_path(c)
	fmt.printf("==> Downloading binary cask: %s\n", c.token)

	if !download_cask_archive(c, dl_path) {
		return false
	}

	extract_root := CASKROOM_DIR
	_ = os.make_directory_all(extract_root, os.perm(0o755))

	extract_dir := fmt.tprintf("%s/%s/%s", extract_root, flat, ver_flat)
	_ = os.remove_all(extract_dir)
	_ = os.make_directory_all(extract_dir, os.perm(0o755))

	format := detect_package_format(dl_path)
	if format == .Unknown {
		// Single standalone binary stage
		stage_dst := fmt.tprintf("%s/%s", extract_dir, url_basename(c.url))
		if err := os.copy_file(stage_dst, dl_path); err != nil {
			fmt.printf("Error: failed staging binary to Caskroom: %v\n", err)
			return false
		}
	} else {
		fmt.printf("==> Extracting to: %s\n", extract_dir)
		if !extract_package(dl_path, extract_dir, format) {
			fmt.printf("Error: Extraction failed for package format (%v).\n", format)
			return false
		}
	}

	// 1. Materialize preflight generated files into extract_dir before artifact linking
	if !materialize_preflight_files(extract_dir, c.preflight_files) {
		fmt.println("Error: Failed to materialize preflight files.")
		return false
	}

	// Copy binary artifacts to target
	installed := 0
	for art in c.artifacts {
		if ba, ok := art.(cask.Binary_Artifact); ok {
			src_rel := resolve_arch_placeholders(ba.source)
			if src_rel == "" {
				src_rel = resolve_arch_placeholders(ba.target)
			}
			if src_rel == "" {
				src_rel = url_basename(c.url)
			}
			target_name := resolve_arch_placeholders(ba.target)
			if target_name == "" {
				target_name = os.base(src_rel)
			}

			src := fmt.tprintf("%s/%s", extract_dir, src_rel)
			if !os.is_file(src) {
				// Try finding by basename in extract_dir
				base := os.base(src_rel)
				if p, ok := find_file_by_basename(extract_dir, base); ok {
					src = p
				} else {
					fmt.printf("==> Missing binary artifact: %s\n", src_rel)
					continue
				}
			}

			dst := fmt.tprintf("%s/%s", bin_dir, target_name)
			_ = os.remove(dst)

			chmod_src := fmt.tprintf("chmod +x \"%s\"", src)
			chmod_src_cstr := strings.clone_to_cstring(chmod_src, context.temp_allocator)
			_ = libc.system(chmod_src_cstr)

			if err := os.symlink(src, dst); err != nil {
				fmt.printf("Error: failed symlinking binary to %s: %v\n", dst, err)
				return false
			}
			record_cask_artifact(records, dst, symlink = true)
			installed += 1
		}
	}

	// 2. Disable Electron built-in auto-update manifests (Homebrew parity)
	if update_yml, ok := find_file_by_basename(extract_dir, "app-update.yml"); ok {
		_ = os.remove(update_yml)
		fmt.println("==> Removed Electron app-update.yml (package manager manages updates)")
	}

	// 3. Fallback ASAR icon extraction: if any generic artifact expects an icon
	// that isn't loose in extract_dir, extract it from app.asar
	for art in c.artifacts {
		if ga, ok := art.(cask.Generic_Artifact); ok {
			src_rel := resolve_arch_placeholders(ga.source)
			if strings.has_suffix(strings.to_lower(src_rel, context.temp_allocator), ".png") {
				src_path := fmt.tprintf("%s/%s", extract_dir, src_rel)
				if !os.is_file(src_path) {
					// Attempt ASAR extraction before generic basename search to prevent
					// unrelated same-named files in subdirectories from suppressing extraction.
					_ = find_and_extract_asar_icon(extract_dir, src_rel)
				}
			}
		}
	}

	// Track installed .desktop files for desktop database and MIME registration
	installed_desktop_files := make([dynamic]string, context.temp_allocator)

	// Prior manifest, for proving a populated generic
	// directory destination is this cask's own earlier tree
	// before clearing it (see generic_dir_destination_prepare).
	prior_records, prior_state := read_cask_artifact_manifest(fmt.tprintf("%s/%s", CASKROOM_DIR, flat))
	if prior_state != .Present {
		prior_records = nil
	}

	// Copy generic artifacts to target
	for art in c.artifacts {
		if ga, ok := art.(cask.Generic_Artifact); ok {
			src_rel := resolve_arch_placeholders(ga.source)
			target_path := resolve_arch_placeholders(ga.target)

			resolved_target := expand_home(target_path, context.temp_allocator)

			src := fmt.tprintf("%s/%s", extract_dir, src_rel)
			if !os.is_file(src) && !os.is_dir(src) {
				// Try finding by basename in extract_dir
				base := os.base(src_rel)
				if p, ok := find_file_by_basename(extract_dir, base); ok {
					src = p
				} else {
					fmt.printf("==> Missing generic artifact: %s\n", src_rel)
					continue
				}
			}

			// Ensure parent directory of resolved_target exists
			generic_is_dir := os.is_dir(src)
			parent_dir := dir_name(resolved_target)
			_ = os.make_directory_all(parent_dir, os.perm(0o755))

			if os.is_dir(src) {
				if !generic_dir_destination_prepare(resolved_target, prior_records, records) {
					fmt.printf("Error: refusing to copy generic directory artifact over existing destination %s (not empty and not proven to be this cask's own tree); leaving it in place\n", resolved_target)
					return false
				}
				// Copy directory recursively
				if !platform.cp_fallback(src, resolved_target) {
					fmt.printf("Error: failed copying generic directory artifact to %s\n", resolved_target)
					return false
				}
			} else {
				if err := os.copy_file(resolved_target, src); err != nil {
					fmt.printf("Error: failed copying generic artifact file to %s: %v\n", resolved_target, err)
					return false
				}
			}

			// Apply post-copy adjustments for 1Password compatibility
			if strings.has_suffix(resolved_target, ".desktop") {
				append(&installed_desktop_files, strings.clone(resolved_target, context.temp_allocator))
				if contents, err := os.read_entire_file_from_path(resolved_target, context.temp_allocator); err == nil {
					text := string(contents)
					bin_path := fmt.tprintf("%s/1password", bin_dir)
					new_text, _ := strings.replace_all(text, "/opt/1Password/1password", bin_path, context.temp_allocator)
					_ = os.write_entire_file_from_string(resolved_target, new_text)
				}
			}
			if strings.has_suffix(resolved_target, "custom_allowed_browsers") {
				if contents, err := os.read_entire_file_from_path(resolved_target, context.temp_allocator); err == nil {
					text := string(contents)
					new_text := fmt.tprintf("%s\nflatpak-session-helper\n", text)
					_ = os.write_entire_file_from_string(resolved_target, new_text)
				}
			}
			// Record after every post-copy adjustment: recording
			// before the custom_allowed_browsers append made
			// manifest cleanup treat the installer's own change
			// as a foreign replacement and leave the file behind.
			record_cask_artifact(records, resolved_target, generic_is_dir)

			installed += 1
		}
	}

	// VS Code-specific post-install hooks
	if strings.contains(c.token, "visual-studio-code") {
		// 1. Disable built-in auto-update by neutralizing updateUrl in product.json
		product_json, pj_ok := find_file_by_basename(extract_dir, "product.json")
		if pj_ok {
			if pj_data, pj_err := os.read_entire_file_from_path(product_json, context.temp_allocator); pj_err == nil {
				pj_text := string(pj_data)
				if strings.contains(pj_text, "\"updateUrl\"") {
					new_pj, _ := strings.replace_all(pj_text, "\"updateUrl\"", "\"_updateUrl\"", context.temp_allocator)
					_ = os.write_entire_file_from_string(product_json, new_pj)
					fmt.println("==> Disabled VS Code built-in auto-update (updateUrl neutralized)")
				}
			}
		}

		// 2. Generate .desktop files dynamically
		apps_dir := fmt.tprintf("%s/.local/share/applications", home_dir)
		_ = os.make_directory_all(apps_dir, os.perm(0o755))

		// Detect VS Code icon path inside the extracted archive
		icon_path := fmt.tprintf("%s/code", bin_dir) // fallback
		// Walk extract_dir to find code.png under resources/app/resources/linux/
		icon_w := os.walker_create(extract_dir)
		for icon_info in os.walker_walk(&icon_w) {
			if icon_info.type == .Regular && icon_info.name == "code.png" && strings.contains(icon_info.fullpath, "resources/linux") {
				icon_path = strings.clone(icon_info.fullpath, context.temp_allocator)
				break
			}
		}
		os.walker_destroy(&icon_w)

		code_bin := fmt.tprintf("%s/code", bin_dir)

		// code.desktop
		desktop_content := fmt.tprintf(
			"[Desktop Entry]\nName=Visual Studio Code\nComment=Code Editing. Redefined.\nGenericName=Text Editor\nExec=%s --unity-launch %%F\nIcon=%s\nType=Application\nStartupNotify=false\nStartupWMClass=Code\nCategories=TextEditor;Development;IDE;\nMimeType=application/x-code-workspace;\nActions=new-empty-window;\nKeywords=vscode;\n\n[Desktop Action new-empty-window]\nName=New Empty Window\nExec=%s --new-window %%F\nIcon=%s\n",
			code_bin, icon_path, code_bin, icon_path,
		)
		desktop_path := fmt.tprintf("%s/code.desktop", apps_dir)
		if os.write_entire_file_from_string(desktop_path, desktop_content) == nil {
			desktop_digest, _ := cask_artifact_bytes_digest(transmute([]u8)desktop_content)
			record_cask_artifact(records, desktop_path, expected_digest = desktop_digest)
		}
		append(&installed_desktop_files, desktop_path)

		// code-url-handler.desktop
		url_handler_content := fmt.tprintf(
			"[Desktop Entry]\nName=Visual Studio Code - URL Handler\nComment=Code Editing. Redefined.\nGenericName=Text Editor\nExec=%s --open-url %%U\nIcon=%s\nType=Application\nNoDisplay=true\nStartupNotify=true\nCategories=Utility;TextEditor;Development;IDE;\nMimeType=x-scheme-handler/vscode;\nKeywords=vscode;\n",
			code_bin, icon_path,
		)
		url_handler_path := fmt.tprintf("%s/code-url-handler.desktop", apps_dir)
		if os.write_entire_file_from_string(url_handler_path, url_handler_content) == nil {
			url_handler_digest, _ := cask_artifact_bytes_digest(transmute([]u8)url_handler_content)
			record_cask_artifact(records, url_handler_path, expected_digest = url_handler_digest)
		}
		append(&installed_desktop_files, url_handler_path)

		fmt.println("==> Generated VS Code desktop shortcuts")
		installed += 2
	}

	// Linux Desktop & MIME integration
	if len(installed_desktop_files) > 0 {
		apps_dir := fmt.tprintf("%s/.local/share/applications", home_dir)
		_ = platform.exec_cmd("update-desktop-database", []string{"update-desktop-database", apps_dir})

		for df_path in installed_desktop_files {
			df_base := os.base(df_path)
			if contents, err := os.read_entire_file_from_path(df_path, context.temp_allocator); err == nil {
				text := string(contents)
				lines := strings.split(text, "\n", context.temp_allocator)
				for line in lines {
					trimmed := strings.trim_space(line)
					if strings.has_prefix(trimmed, "MimeType=") {
						mimes_str := trimmed[len("MimeType="):]
						mimes := strings.split(mimes_str, ";", context.temp_allocator)
						for mime in mimes {
							m_trimmed := strings.trim_space(mime)
							// Only claim URL scheme handlers; never take over
							// the user's default app for generic MIME types.
							if len(m_trimmed) > 0 && strings.has_prefix(m_trimmed, "x-scheme-handler/") {
								_ = platform.exec_cmd("xdg-mime", []string{"xdg-mime", "default", df_base, m_trimmed})
							}
						}
					}
				}
			}
		}
		fmt.println("==> Updated desktop database and registered MIME scheme handlers")
	}

	if installed == 0 {
		fmt.println("Error: No artifacts were installed.")
		return false
	}

	fmt.printf("==> Installed %d artifact(s)\n", installed)
	return true
}

install_font_cask :: proc(c: cask.Cask, records: ^[dynamic]Cask_Artifact_Record = nil) -> bool {
    if len(c.url) == 0 {
        fmt.println("Error: Cask has no download URL.")
        return false
    }

    home_dir := os.get_env("HOME", context.temp_allocator)
    if home_dir == "" {
        fmt.println("Error: $HOME is not set.")
        return false
    }

    cache_dir := CACHE_DIR
    _ = os.make_directory_all(cache_dir, os.perm(0o755))

    flat := flatten_token(c.token)
    fonts_dir := fmt.tprintf("%s/.local/share/fonts/ubrew/%s", home_dir, flat)
    _ = os.make_directory_all(fonts_dir, os.perm(0o755))
    ver := c.version
    if ver == "" {
        ver = "unknown"
    }
    ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

    ext := ".zip"
    url := c.url
    if strings.has_suffix(url, ".tar.gz") || strings.has_suffix(url, ".tgz") {
        ext = ".tar.gz"
    } else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
        ext = ".tar.bz2"
    } else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
        ext = ".tar.xz"
    } else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
        ext = ".tar.zst"
    } else if strings.has_suffix(url, ".ttf") {
        ext = ".ttf"
    } else if strings.has_suffix(url, ".otf") {
        ext = ".otf"
    } else if strings.has_suffix(url, ".ttc") {
        ext = ".ttc"
    }

	dl_path := cask_download_path(c)
	fmt.printf("==> Downloading cask: %s\n", c.token)

	if !download_cask_archive(c, dl_path) {
		return false
	}

    extract_root := CASKROOM_DIR
    _ = os.make_directory_all(extract_root, os.perm(0o755))

    extract_dir := fmt.tprintf("%s/%s/%s", extract_root, flat, ver_flat)
    _ = os.remove_all(extract_dir)
    _ = os.make_directory_all(extract_dir, os.perm(0o755))

    fmt.printf("==> Staging into: %s\n", extract_dir)

    if ext == ".zip" {
        cmd_ex := fmt.tprintf("unzip -q \"%s\" -d \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: unzip failed.")
            return false
        }
    } else if ext == ".tar.gz" {
        cmd_ex := fmt.tprintf("tar -xzf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.bz2" {
        cmd_ex := fmt.tprintf("tar -xjf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.xz" {
        cmd_ex := fmt.tprintf("tar -xJf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.zst" {
        cmd_ex := fmt.tprintf("tar --use-compress-program=unzstd -xf \"%s\" -C \"%s\" 2>/dev/null", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            // CDNs may decompress .zstd in transit — fall back to plain tar
            cmd_ex_plain := fmt.tprintf("tar -xf \"%s\" -C \"%s\"", dl_path, extract_dir)
            cmd_ex_plain_cstr := strings.clone_to_cstring(cmd_ex_plain, context.temp_allocator)
            if libc.system(cmd_ex_plain_cstr) != 0 {
                fmt.println("Error: zstd tar extraction failed.")
                return false
            }
        }
    } else {
        // Direct font file download (.ttf/.otf/.ttc)
        base := url_basename(c.url)
        dst := fmt.tprintf("%s/%s", extract_dir, base)
        if err := os.copy_file(dst, dl_path); err != nil {
            fmt.println("Error: failed staging downloaded font file.")
            return false
        }
    }

    installed := 0

    for art in c.artifacts {
        #partial switch a in art {
        case cask.Font_Artifact:
            rel := a.name
            if strings.has_prefix(rel, "/") || strings.contains(rel, "..") {
                fmt.printf("==> Skipping suspicious font path: %s\n", rel)
                continue
            }

            src := fmt.tprintf("%s/%s", extract_dir, rel)
            if !os.is_file(src) {
                base := os.base(rel)
                if p, ok := find_file_by_basename(extract_dir, base); ok {
                    src = p
                } else {
                    fmt.printf("==> Missing font artifact: %s\n", rel)
                    continue
                }
            }

            dst := fmt.tprintf("%s/%s", fonts_dir, os.base(src))
            if err := os.copy_file(dst, src); err != nil {
                fmt.printf("Error: failed copying font %s\n", rel)
                return false
            }
            installed += 1
	case cask.App_Artifact:
	case cask.Binary_Artifact:
	case cask.Wallpaper_Artifact:
	case cask.AppImage_Artifact:
	}
}

if installed == 0 {
	fmt.println("Error: No fonts were installed (no font artifacts found).")
	return false
}

    record_cask_artifact(records, fonts_dir, true)
    // Refresh font cache if available
    platform.exec_cmd("fc-cache", []string{"fc-cache", "-f"})

    fmt.printf("==> Installed %d font file(s) to %s\n", installed, fonts_dir)
    return true
}

glob_matches :: proc(name: string, glob: string) -> bool {
    // Simple glob: "*.ext" matches if name ends with ".ext"
    if strings.has_prefix(glob, "*.") {
        ext := glob[1:]  // e.g. ".png"
        return strings.has_suffix(strings.to_lower(name, context.temp_allocator), strings.to_lower(ext, context.temp_allocator))
    }
    // "*" matches everything
    if glob == "*" {
        return true
    }
    // Exact match fallback
    return name == glob
}

IMAGE_EXTENSIONS :: []string{".png", ".jpg", ".jpeg", ".webp", ".svg", ".heic", ".heif", ".avif", ".bmp", ".tif", ".tiff", ".jxl"}

is_image_file :: proc(name: string) -> bool {
    lower := strings.to_lower(name, context.temp_allocator)
    for ext in IMAGE_EXTENSIONS {
        if strings.has_suffix(lower, ext) {
            return true
        }
    }
    return false
}

install_wallpaper_cask :: proc(c: cask.Cask, records: ^[dynamic]Cask_Artifact_Record = nil) -> bool {
	if len(c.url) == 0 {
		fmt.println("Error: Cask has no download URL.")
		return false
	}

	home_dir := os.get_env("HOME", context.temp_allocator)
	if home_dir == "" {
		fmt.println("Error: $HOME is not set.")
		return false
	}

	de := detect_desktop()
	flat := flatten_token(c.token)
	product := wallpaper_product_name(c.token)
	wallpaper_dir := wallpaper_install_dir(home_dir, product, de)
	_ = os.make_directory_all(wallpaper_dir, os.perm(0o755))

	fmt.printf("==> Detected desktop: %s\n", de)

    cache_dir := CACHE_DIR
    _ = os.make_directory_all(cache_dir, os.perm(0o755))

    ver := c.version
    if ver == "" {
        ver = "latest"
    }
    ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

    // Detect archive extension from URL
    ext := ".tar.gz"
    url := c.url
    if strings.has_suffix(url, ".zip") {
        ext = ".zip"
    } else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
        ext = ".tar.bz2"
    } else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
        ext = ".tar.xz"
    } else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
        ext = ".tar.zst"
    }

	dl_path := cask_download_path(c)
	fmt.printf("==> Downloading wallpaper cask: %s\n", c.token)

	if !download_cask_archive(c, dl_path) {
		return false
	}
    extract_root := CASKROOM_DIR
    _ = os.make_directory_all(extract_root, os.perm(0o755))

    extract_dir := fmt.tprintf("%s/%s/%s", extract_root, flat, ver_flat)
    _ = os.remove_all(extract_dir)
    _ = os.make_directory_all(extract_dir, os.perm(0o755))

    fmt.printf("==> Staging into: %s\n", extract_dir)

    if ext == ".zip" {
        cmd_ex := fmt.tprintf("unzip -q \"%s\" -d \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: unzip failed.")
            return false
        }
    } else if ext == ".tar.gz" {
        cmd_ex := fmt.tprintf("tar -xzf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.bz2" {
        cmd_ex := fmt.tprintf("tar -xjf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.xz" {
        cmd_ex := fmt.tprintf("tar -xJf \"%s\" -C \"%s\"", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            fmt.println("Error: tar extraction failed.")
            return false
        }
    } else if ext == ".tar.zst" {
        cmd_ex := fmt.tprintf("tar --use-compress-program=unzstd -xf \"%s\" -C \"%s\" 2>/dev/null", dl_path, extract_dir)
        cmd_ex_cstr := strings.clone_to_cstring(cmd_ex, context.temp_allocator)
        if libc.system(cmd_ex_cstr) != 0 {
            // CDNs may decompress .zstd in transit — fall back to plain tar
            cmd_ex_plain := fmt.tprintf("tar -xf \"%s\" -C \"%s\"", dl_path, extract_dir)
            cmd_ex_plain_cstr := strings.clone_to_cstring(cmd_ex_plain, context.temp_allocator)
            if libc.system(cmd_ex_plain_cstr) != 0 {
                fmt.println("Error: zstd tar extraction failed.")
                return false
            }
        }
    }

    // Collect globs from wallpaper artifacts
    globs := make([dynamic]string, context.temp_allocator)
    for art in c.artifacts {
        if wa, ok := art.(cask.Wallpaper_Artifact); ok {
            append(&globs, wa.glob)
        }
    }

    // Walk the extracted tree and copy matching image files
    installed := 0
    w := os.walker_create(extract_dir)
    defer os.walker_destroy(&w)

    gnome_properties_dir := fmt.tprintf("%s/.local/share/gnome-background-properties", home_dir)

    for info in os.walker_walk(&w) {
        if info.type != .Regular {
            continue
        }

        // Handle GNOME XML properties
        if de == .GNOME && strings.has_suffix(strings.to_lower(info.name, context.temp_allocator), ".xml") {
            data, read_err := os.read_entire_file(info.fullpath, context.temp_allocator)
            if read_err == nil {
                contents := string(data)
                // Replace both "~" and old hardcoded path with home_dir
                new_contents, _ := strings.replace_all(contents, "~", home_dir, context.temp_allocator)
                
                _ = os.make_directory_all(gnome_properties_dir, os.perm(0o755))
                dst_xml := fmt.tprintf("%s/%s", gnome_properties_dir, info.name)
                if os.write_entire_file(dst_xml, transmute([]byte)new_contents) == nil {
                    record_cask_artifact(records, dst_xml)
                    installed += 1
                } else {
                    fmt.printf("Error: failed writing GNOME background property XML to %s\n", dst_xml)
                }
            }
            continue
        }

        if !is_image_file(info.name) {
            continue
        }

        matched := false
        if len(globs) == 0 {
            // No explicit globs — copy all image files
            matched = true
        } else {
            for g in globs {
                if glob_matches(info.name, g) {
                    matched = true
                    break
                }
            }
        }

        if !matched {
            continue
        }

        // Preserve relative path of files from extract_dir to support structured themes (especially for KDE)
        pattern := fmt.tprintf("%s/%s/", flat, ver_flat)
        idx := strings.index(info.fullpath, pattern)
        rel_path: string
        if idx != -1 {
            rel_path = info.fullpath[idx + len(pattern):]
        } else {
            rel_path = info.fullpath[len(extract_dir):]
            if len(rel_path) > 0 && rel_path[0] == '/' {
                rel_path = rel_path[1:]
            }
        }
        dst := fmt.tprintf("%s/%s", wallpaper_dir, rel_path)
        
        // Ensure destination parent directory exists
        dst_parent := os.dir(dst)
        _ = os.make_directory_all(dst_parent, os.perm(0o755))

        if err := os.copy_file(dst, info.fullpath); err != nil {
            fmt.printf("Error: failed copying wallpaper %s to %s: %v\n", info.name, dst, err)
            continue
        }
        record_cask_artifact(records, dst)
        installed += 1
    }

    if installed == 0 {
        fmt.println("Error: No wallpaper images were installed.")
        return false
    }

	fmt.printf("==> Installed %d wallpaper(s) to %s\n", installed, wallpaper_dir)
	return true
}

install_appimage_cask :: proc(c: cask.Cask, records: ^[dynamic]Cask_Artifact_Record = nil) -> bool {
	if len(c.url) == 0 {
		fmt.println("Error: Cask has no download URL.")
		return false
	}

	home_dir := os.get_env("HOME", context.temp_allocator)
	if home_dir == "" {
		fmt.println("Error: $HOME is not set.")
		return false
	}

	appimage_dir := BIN_DIR
	_ = os.make_directory_all(appimage_dir, os.perm(0o755))

	cache_dir := CACHE_DIR
	_ = os.make_directory_all(cache_dir, os.perm(0o755))

	flat := flatten_token(c.token)
	ver := c.version
	if ver == "" {
		ver = "latest"
	}
	ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

	dl_path := cask_download_path(c)
	fmt.printf("==> Downloading AppImage cask: %s\n", c.token)

	if !download_cask_archive(c, dl_path) {
		return false
	}

	extract_root := CASKROOM_DIR
	_ = os.make_directory_all(extract_root, os.perm(0o755))

	extract_dir := fmt.tprintf("%s/%s/%s", extract_root, flat, ver_flat)
	_ = os.remove_all(extract_dir)
	_ = os.make_directory_all(extract_dir, os.perm(0o755))

	chmod_cmd := fmt.tprintf("chmod +x \"%s\"", dl_path)
	chmod_cstr := strings.clone_to_cstring(chmod_cmd, context.temp_allocator)
	_ = libc.system(chmod_cstr)

	fmt.printf("==> Extracting AppImage to: %s\n", extract_dir)
	extract_cmd := fmt.tprintf("cd \"%s\" && \"%s\" --appimage-extract 2>/dev/null", extract_dir, dl_path)
	extract_cstr := strings.clone_to_cstring(extract_cmd, context.temp_allocator)
	extract_ok := libc.system(extract_cstr)

	squashfs_dir := fmt.tprintf("%s/squashfs-root", extract_dir)
	if extract_ok != 0 || !os.is_dir(squashfs_dir) {
		fmt.println("==> AppImage extraction failed, installing as standalone binary")
		if target_base, ok := first_appimage_standalone_target(c); ok {
			dst := fmt.tprintf("%s/%s", appimage_dir, target_base)
			if err := os.copy_file(dst, dl_path); err != nil {
				fmt.printf("Error: failed copying AppImage to %s\n", dst)
				return false
			}
			record_cask_artifact(records, dst)
			_ = os.chmod(dst, os.perm(0o755))
			fmt.printf("==> Installed AppImage: %s\n", dst)
			return true
		}
		fmt.println("Error: No AppImage artifact target found.")
		return false
	}

	installed := 0
	for art in c.artifacts {
		#partial switch a in art {
		case cask.AppImage_Artifact:
			src_rel := resolve_arch_placeholders(a.source)
			target_name := resolve_arch_placeholders(a.target)
			if target_name == "" {
				target_name = os.base(src_rel)
			}

			src, ok := appimage_find_binary_src(squashfs_dir, src_rel)
			if !ok {
				fmt.printf("==> Missing AppImage artifact: %s\n", src_rel)
				continue
			}

			dst := fmt.tprintf("%s/%s", appimage_dir, target_name)
			_ = os.remove(dst)

			chmod_src := fmt.tprintf("chmod +x \"%s\"", src)
			chmod_src_cstr := strings.clone_to_cstring(chmod_src, context.temp_allocator)
			_ = libc.system(chmod_src_cstr)

			if err := os.symlink(src, dst); err != nil {
				fmt.printf("Error: failed symlinking AppImage artifact %s: %v\n", dst, err)
				return false
			}
			record_cask_artifact(records, dst, symlink = true)
			installed += 1
		case cask.App_Artifact:
			name_resolved := resolve_arch_placeholders(a.name)
			if name_resolved == "" {
				continue
			}
			src := fmt.tprintf("%s/%s", squashfs_dir, name_resolved)
			if !os.is_file(src) {
				continue
			}
			dst := fmt.tprintf("%s/.local/share/applications/%s", home_dir, os.base(name_resolved))
			_ = os.make_directory_all(fmt.tprintf("%s/.local/share/applications", home_dir), os.perm(0o755))
			if err := os.copy_file(dst, src); err != nil {
				fmt.printf("==> Warning: failed copying desktop file %s\n", name_resolved)
			} else {
				record_cask_artifact(records, dst)
			}
		case cask.Binary_Artifact:
			if a.source == "" {
				continue
			}
			src_rel := resolve_arch_placeholders(a.source)
			src := fmt.tprintf("%s/%s", squashfs_dir, src_rel)
			if !os.is_file(src) {
				continue
			}
			target_name := resolve_arch_placeholders(a.target)
			if target_name == "" {
				target_name = os.base(src_rel)
			}
			dst := fmt.tprintf("%s/%s", appimage_dir, target_name)
			_ = os.remove(dst)

			chmod_src := fmt.tprintf("chmod +x \"%s\"", src)
			chmod_src_cstr := strings.clone_to_cstring(chmod_src, context.temp_allocator)
			_ = libc.system(chmod_src_cstr)

			if err := os.symlink(src, dst); err != nil {
				fmt.printf("==> Warning: failed symlinking binary %s: %v\n", a.source, err)
			} else {
				record_cask_artifact(records, dst, symlink = true)
				installed += 1
			}
		case cask.Font_Artifact:
		case cask.Wallpaper_Artifact:
		}
	}

	if installed == 0 {
		fmt.println("Error: No AppImage binaries were installed.")
		return false
	}

	fmt.printf("==> Installed %d binary(s) from AppImage to %s\n", installed, appimage_dir)
	return true
}

// clear_desktop_mime_defaults removes desktop_filename from
// the mimeapps.list files under the user's XDG config/data
// directories. mime_dirs, when non-nil, replaces those
// environment-derived directories outright: tests inject
// disposable roots instead of rebinding HOME/XDG process-wide
// (which races parallel test workers and could rewrite the
// developer's real associations).
clear_desktop_mime_defaults :: proc(desktop_filename: string, mime_dirs: []string = nil) {
	if len(desktop_filename) == 0 {
		return
	}

	dirs := make([dynamic]string, context.temp_allocator)
	if mime_dirs != nil {
		for dir in mime_dirs {
			append(&dirs, dir)
		}
	} else {
		home_dir := os.get_env("HOME", context.temp_allocator)
		xdg_config := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
		xdg_data := os.get_env("XDG_DATA_HOME", context.temp_allocator)

		add_dir :: proc(dirs: ^[dynamic]string, dir: string) {
			if len(dir) == 0 {
				return
			}
			for d in dirs {
				if d == dir {
					return
				}
			}
			append(dirs, dir)
		}

		if len(xdg_config) > 0 {
			add_dir(&dirs, xdg_config)
		} else if len(home_dir) > 0 {
			add_dir(&dirs, fmt.tprintf("%s/.config", home_dir))
		}

		if len(xdg_data) > 0 {
			add_dir(&dirs, fmt.tprintf("%s/applications", xdg_data))
			add_dir(&dirs, xdg_data)
		} else if len(home_dir) > 0 {
			add_dir(&dirs, fmt.tprintf("%s/.local/share/applications", home_dir))
		}
	}

	if len(dirs) == 0 {
		return
	}

	candidates := make([dynamic]string, context.temp_allocator)

	add_candidate :: proc(candidates: ^[dynamic]string, path: string) {
		if len(path) == 0 || !os.is_file(path) {
			return
		}
		for c in candidates {
			if c == path {
				return
			}
		}
		append(candidates, path)
	}

	for dir in dirs {
		if !os.is_dir(dir) {
			continue
		}
		add_candidate(&candidates, fmt.tprintf("%s/mimeapps.list", dir))

		if infos, read_err := os.read_directory_by_path(dir, -1, context.allocator); read_err == nil {
			defer os.file_info_slice_delete(infos, context.allocator)
			for info in infos {
				if info.type == .Regular || info.type == .Symlink {
					if info.name == "mimeapps.list" || strings.has_suffix(info.name, "-mimeapps.list") {
						add_candidate(&candidates, strings.clone(info.fullpath, context.temp_allocator))
					}
				}
			}
		}
	}

	for path in candidates {
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		if err != nil {
			continue
		}
		text := string(data)
		if !strings.contains(text, desktop_filename) {
			continue
		}
		lines := strings.split(text, "\n", context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		defer strings.builder_destroy(&b)

		modified := false
		for line, i in lines {
			trimmed := strings.trim_space(line)
			if strings.has_prefix(trimmed, "[") {
				strings.write_string(&b, line)
				strings.write_byte(&b, '\n')
				continue
			}
			eq := strings.index_byte(trimmed, '=')
			if eq < 0 {
				if i == len(lines) - 1 && len(line) == 0 {
					continue
				}
				strings.write_string(&b, line)
				strings.write_byte(&b, '\n')
				continue
			}
			key := strings.trim_space(trimmed[:eq])
			val := strings.trim_space(trimmed[eq + 1:])

			items := strings.split(val, ";", context.temp_allocator)
			has_match := false
			new_items := make([dynamic]string, context.temp_allocator)
			for item in items {
				it := strings.trim_space(item)
				if it == desktop_filename {
					has_match = true
				} else if len(it) > 0 {
					append(&new_items, it)
				}
			}

			if !has_match {
				strings.write_string(&b, line)
				strings.write_byte(&b, '\n')
				continue
			}

			modified = true
			if len(new_items) > 0 {
				strings.write_string(&b, key)
				strings.write_byte(&b, '=')
				for it in new_items {
					strings.write_string(&b, it)
					strings.write_byte(&b, ';')
				}
				strings.write_byte(&b, '\n')
			}
		}
		if modified {
			_ = os.write_entire_file_from_string(path, strings.to_string(b))
		}
	}
}

// installed_name, when set, is the actual Caskroom directory basename
// selected by the caller (basename vs flattened form depends on fetch
// path); artifact/metadata removal must target that directory, not a
// re-derived flattening of the metadata token.
// remove_cask_artifact removes one artifact path (a tree when all is
// set), reporting success. Confirmed absence is success — an artifact
// already gone must not block uninstall — but any other failure is
// reported so remove_cask can refuse to proceed: deleting the
// Caskroom entry anyway would leave e.g. a dangling BIN_DIR symlink
// and let a conflicting replacement start over it.
// artifact_path_confirmed_absent reports whether path provably
// cannot exist because an ancestor is a confirmed non-directory
// (or a dangling symlink, or a missing intermediate under an
// existing directory). Removal through such an ancestor fails with
// ENOTDIR, which the Odin error mapping does not fold into
// .Not_Exist, yet the artifact is just as absent. Permission and
// other inspection failures are not absence: an existing immediate
// parent directory (removal failed for another reason) or an
// uninspectable ancestor returns false. The replacement ancestor
// itself is never touched.
// artifact_dir_confirmed_absent reports whether path itself is
// confirmed not a directory that could hold entries: a regular
// file or other non-directory, or a symlink to one (or dangling).
// A directory, a symlink to one, a missing path, and any
// permission/unknown inspection failure return false — only the
// confirmed non-directory proves absence beneath it.
@(private)
artifact_dir_confirmed_absent :: proc(path: string) -> bool {
	fi, err := os.lstat(path, context.temp_allocator)
	if err != nil {
		return false
	}
	type := fi.type
	os.file_info_delete(fi, context.temp_allocator)
	#partial switch type {
	case .Directory:
		return false
	case .Symlink:
		target_fi, target_err := os.stat(path, context.temp_allocator)
		if target_err == nil {
			target_type := target_fi.type
			os.file_info_delete(target_fi, context.temp_allocator)
			return target_type != .Directory
		}
		return target_err == .Not_Exist
	case:
		return true
	}
}

@(private)
artifact_path_confirmed_absent :: proc(path: string) -> bool {
	trimmed := strings.trim_right(path, "/")
	if len(trimmed) == 0 {
		return false
	}
	skipped_missing := false
	ancestor := trimmed
	for {
		idx := strings.last_index_byte(ancestor, '/')
		if idx < 0 {
			return false
		}
		ancestor = ancestor[:idx] if idx > 0 else "/"
		fi, err := os.lstat(ancestor, context.temp_allocator)
		if err == nil {
			type := fi.type
			os.file_info_delete(fi, context.temp_allocator)
			#partial switch type {
			case .Directory:
				// An existing immediate parent means removal
				// failed for another reason; a directory above
				// a confirmed-missing intermediate proves the
				// artifact absent.
				return skipped_missing
			case .Symlink:
				target_fi, target_err := os.stat(ancestor, context.temp_allocator)
				if target_err == nil {
					target_type := target_fi.type
					os.file_info_delete(target_fi, context.temp_allocator)
					return target_type != .Directory || skipped_missing
				}
				// Dangling symlink ancestor: nothing can exist
				// through it. Other stat failures are unknown.
				return target_err == .Not_Exist
			case:
				return true // regular file or other non-directory
			}
		}
		if err != .Not_Exist {
			// ENOTDIR here means a higher ancestor is the
			// non-directory; keep walking to confirm it.
			// Permission errors likewise only resolve by
			// finding a confirmed non-directory above.
			if ancestor == "/" {
				return false
			}
			continue
		}
		skipped_missing = true
		if ancestor == "/" {
			return false
		}
	}
}

remove_cask_artifact :: proc(path: string, all := false) -> bool {
	if len(path) == 0 {
		return true // no artifact path recorded: nothing to remove
	}
	err := os.remove_all(path) if all else os.remove(path)
	if err == nil || err == .Not_Exist || artifact_path_confirmed_absent(path) {
		return true
	}
	fmt.printf("ubrew: failed to remove cask artifact %s: %v\n", path, err)
	return false
}

// remove_cask takes the same per-cask lock as install_cask (keyed
// on the Caskroom directory actually being removed), so an
// uninstall cannot interleave with a concurrent install's
// snapshot/rollback for the same cask.
remove_cask :: proc(c: cask.Cask, installed_name := "") -> bool {
	flat := installed_name if len(installed_name) > 0 else flatten_token(c.token)
	if !cask_token_safe(c.token) || !cask_token_safe(flat) {
		// remove_cask_locked refuses unsafe tokens; do not create
		// a lock file from an unsafe name first.
		return remove_cask_locked(c, installed_name)
	}
	lock_fd, lock_ok := acquire_cask_lock(flat)
	if !lock_ok {
		fmt.eprintf("Error: could not acquire install lock for cask %s\n", c.token)
		return false
	}
	defer posix.close(lock_fd)
	return remove_cask_locked(c, installed_name)
}

remove_cask_locked :: proc(c: cask.Cask, installed_name := "") -> bool {
	home_dir := os.get_env("HOME", context.temp_allocator)
	if home_dir == "" {
		fmt.println("Error: $HOME is not set.")
		return false
	}

	flat := installed_name if len(installed_name) > 0 else flatten_token(c.token)
	if !cask_token_safe(c.token) || !cask_token_safe(flat) {
		fmt.printf("ubrew: refusing to uninstall cask with unsafe token: %s\n", c.token)
		return false
	}
	ver := c.version
	if ver == "" {
		ver = "latest"
	}
	ver_flat, _ := strings.replace_all(ver, "/", "-", context.temp_allocator)

	fmt.printf("==> Uninstalling cask: %s\n", c.token)
	artifacts_ok := true

	// Determine cask type and perform specific cleanup
	is_font := false
	is_wallpaper := false
	is_appimage := false
	is_binary := false

	for art in c.artifacts {
		#partial switch a in art {
		case cask.Font_Artifact:
			is_font = true
		case cask.Wallpaper_Artifact:
			is_wallpaper = true
		case cask.AppImage_Artifact:
			is_appimage = true
		case cask.Binary_Artifact:
			is_binary = true
		}
	}

	// The installed manifest's state, read before any artifact
	// removal: every definition-based deletion below (fonts,
	// wallpaper, AppImage, binary, generic, generated desktop)
	// is a legacy (pre-manifest) cover only. With a manifest
	// present, its digest/ownership-checked cleanup owns those
	// artifacts — a modified tree it preserves (user-added
	// files) must not be deleted recursively by the fetched
	// definition first — and a malformed manifest must not
	// guess either: removal fails below with nothing deleted.
	_, early_manifest_state := read_cask_artifact_manifest(fmt.tprintf("%s/%s", CASKROOM_DIR, flat))
	fonts_dir := fmt.tprintf("%s/.local/share/fonts/ubrew/%s", home_dir, flat)
	had_fonts := os.is_dir(fonts_dir)

	if is_font {
		if early_manifest_state == .Absent {
			artifacts_ok = remove_cask_artifact(fonts_dir, true) && artifacts_ok
		}
		// Font cache refresh is deferred until after manifest
		// cleanup below: with a manifest, the fonts still exist
		// here, and refreshing now would rebuild the cache over
		// them with no later refresh for font casks.
	}

	if is_wallpaper && early_manifest_state == .Absent {
		de := detect_desktop()
		product := wallpaper_product_name(c.token)
		wallpaper_dir := wallpaper_install_dir(home_dir, product, de)
		artifacts_ok = remove_cask_artifact(wallpaper_dir, true) && artifacts_ok

		// If GNOME, also remove matching XML files from ~/.local/share/gnome-background-properties/
		if de == .GNOME {
			gnome_properties_dir := fmt.tprintf("%s/.local/share/gnome-background-properties", home_dir)
			extract_dir := fmt.tprintf("%s/%s/%s", CASKROOM_DIR, flat, ver_flat)
			w := os.walker_create(extract_dir)
			defer os.walker_destroy(&w)
			for info in os.walker_walk(&w) {
				if info.type == .Regular && strings.has_suffix(strings.to_lower(info.name, context.temp_allocator), ".xml") {
					dst_xml := fmt.tprintf("%s/%s", gnome_properties_dir, info.name)
					artifacts_ok = remove_cask_artifact(dst_xml) && artifacts_ok
				}
			}
		}
	}

	if is_appimage && early_manifest_state == .Absent {
		appimage_dir := BIN_DIR
		for art in c.artifacts {
			#partial switch a in art {
			case cask.AppImage_Artifact:
				target_name := resolve_arch_placeholders(a.target)
				src_rel := resolve_arch_placeholders(a.source)
				if target_name == "" {
					target_name = os.base(src_rel)
				}
				dst := fmt.tprintf("%s/%s", appimage_dir, target_name)
				artifacts_ok = remove_cask_artifact(dst) && artifacts_ok
			case cask.Binary_Artifact:
				target_name := resolve_arch_placeholders(a.target)
				src_rel := resolve_arch_placeholders(a.source)
				if target_name == "" {
					target_name = os.base(src_rel)
				}
				dst := fmt.tprintf("%s/%s", appimage_dir, target_name)
				artifacts_ok = remove_cask_artifact(dst) && artifacts_ok
			case cask.App_Artifact:
				name_resolved := resolve_arch_placeholders(a.name)
				if name_resolved != "" {
					dst := fmt.tprintf("%s/.local/share/applications/%s", home_dir, os.base(name_resolved))
					artifacts_ok = remove_cask_artifact(dst) && artifacts_ok
				}
			}
		}
	}

	if is_binary && early_manifest_state == .Absent {
		bin_dir := BIN_DIR
		for art in c.artifacts {
			if ba, ok := art.(cask.Binary_Artifact); ok {
				target_name := resolve_arch_placeholders(ba.target)
				if target_name == "" {
					src_rel := resolve_arch_placeholders(ba.source)
					if src_rel == "" {
						src_rel = url_basename(c.url)
					}
					target_name = os.base(src_rel)
				}
				dst := fmt.tprintf("%s/%s", bin_dir, target_name)
				artifacts_ok = remove_cask_artifact(dst) && artifacts_ok
			}
		}
	}

	// Clean up generic artifacts target paths (legacy only:
	// manifest-backed generic artifacts are digest-checked
	// below, and deleting the declared target first would
	// destroy user-added files the manifest would preserve).
	removed_desktop := false
	for art in c.artifacts {
		if ga, ok := art.(cask.Generic_Artifact); ok && early_manifest_state == .Absent {
			target_resolved := resolve_arch_placeholders(ga.target)
			resolved_target := expand_home(target_resolved, context.temp_allocator)
			if strings.has_suffix(resolved_target, ".desktop") {
				removed_desktop = true
				clear_desktop_mime_defaults(os.base(resolved_target))
			}
			if os.is_dir(resolved_target) {
				if is_safe_to_remove_dir(resolved_target) {
					artifacts_ok = remove_cask_artifact(resolved_target, true) && artifacts_ok
				} else {
					// Refusing to delete a protected directory
					// leaves the artifact in place: report the
					// removal as incomplete rather than claim
					// the cask is gone.
					fmt.printf("ubrew: refusing to remove protected artifact directory %s\n", resolved_target)
					artifacts_ok = false
				}
			} else {
				artifacts_ok = remove_cask_artifact(resolved_target) && artifacts_ok
			}
		}
	}

	// Clean up VS Code dynamically generated desktop files
	// (legacy only; manifest records own them otherwise).
	if strings.contains(c.token, "visual-studio-code") && early_manifest_state == .Absent {
		apps_dir := fmt.tprintf("%s/.local/share/applications", home_dir)
		artifacts_ok = remove_cask_artifact(fmt.tprintf("%s/code.desktop", apps_dir)) && artifacts_ok
		artifacts_ok = remove_cask_artifact(fmt.tprintf("%s/code-url-handler.desktop", apps_dir)) && artifacts_ok
		removed_desktop = true
		clear_desktop_mime_defaults("code.desktop")
		clear_desktop_mime_defaults("code-url-handler.desktop")
	}

	// Installed-version artifacts: the fetched list above
	// describes the current version, which may declare different
	// names than the version actually installed. Remove what
	// the installation recorded creating, sweep BIN_DIR for
	// links proven to point into this Caskroom directory (the
	// pre-manifest cover), and clear the ubrew-namespaced fonts
	// tree even when the current version is no longer a font
	// cask. A malformed manifest fails the removal rather than
	// guessing: the Caskroom entry stays for a retry.
	caskroom_cask_dir := fmt.tprintf("%s/%s", CASKROOM_DIR, flat)
	// One stranded-claim index for manifest symlink records and
	// the owned-link sweep alike (see remove_owned_cask_links).
	claim_index: Stranded_Claim_Index
	stranded_claim_index_init(&claim_index)
	defer stranded_claim_index_destroy(&claim_index)
	manifest, manifest_state := read_cask_artifact_manifest(caskroom_cask_dir)
	switch manifest_state {
	case .Present:
		manifest_ok, manifest_desktop := remove_cask_artifact_records(manifest, caskroom_cask_dir, &claim_index)
		artifacts_ok = manifest_ok && artifacts_ok
		removed_desktop = removed_desktop || manifest_desktop
	case .Malformed:
		fmt.printf("ubrew: installed artifact manifest for %s is malformed; leaving it in place\n", c.token)
		artifacts_ok = false
	case .Absent:
	}
	artifacts_ok = remove_owned_cask_links(BIN_DIR, caskroom_cask_dir, &claim_index) && artifacts_ok
	if is_wallpaper && manifest_state == .Present {
		// Manifest records own the wallpaper files; the
		// install directory itself is unrecorded. Remove it
		// only when now empty (os.remove refuses a non-empty
		// directory, preserving anything user-added).
		wallpaper_dir := wallpaper_install_dir(home_dir, wallpaper_product_name(c.token), detect_desktop())
		if fi, ferr := os.lstat(wallpaper_dir, context.temp_allocator); ferr == nil {
			is_dir := fi.type == .Directory
			os.file_info_delete(fi, context.temp_allocator)
			if is_dir {
				_ = os.remove(wallpaper_dir)
			}
		}
	}
	if !is_font && manifest_state == .Absent {
		// Legacy cover only (see early_manifest_state): with a
		// manifest, cleanup above already judged this tree by
		// digest, and deleting what it preserved or could not
		// inspect would destroy user-added font files.
		artifacts_ok = remove_cask_artifact(fonts_dir, true) && artifacts_ok
	}
	if is_font || had_fonts {
		platform.exec_cmd("fc-cache", []string{"fc-cache", "-f"})
	}

	if removed_desktop {
		apps_dir := fmt.tprintf("%s/.local/share/applications", home_dir)
		_ = platform.exec_cmd("update-desktop-database", []string{"update-desktop-database", apps_dir})
	}

	if !artifacts_ok {
		// Leave the Caskroom entry in place: the caller (e.g. a
		// conflicting-cask replacement) must not proceed over
		// artifacts that could not be removed, and a retry needs
		// the entry to resolve the same artifact list again.
		fmt.printf("ubrew: cask %s not fully uninstalled; artifact removal failed\n", c.token)
		return false
	}

	// Remove the whole Caskroom entry (version dirs, .metadata, and any
	// leftover empty dirs) so uninstall leaves no trace behind.
	if !remove_cask_artifact(caskroom_cask_dir, true) {
		return false
	}

	fmt.printf("==> Uninstalled cask: %s\n", c.token)
	return true
}

// Install_Receipt records the intent and the resolved runtime dependencies at
// the moment a formula was installed. It is written to
// `<keg>/INSTALL_RECEIPT.json` and consumed by `autoremove` to distinguish
// user-requested installs from dep-only installs.
Install_Receipt :: struct {
	name:                string,
	version:             string,
	installed_on_request: bool,
	poured_from_bottle:   bool,
	tap:                 string,
	keg_only:            bool,
	runtime_dependencies: []string,
}

destroy_install_receipt :: proc(r: Install_Receipt) {
	delete(r.name)
	delete(r.version)
	delete(r.tap)
	for d in r.runtime_dependencies {
		delete(d)
	}
	delete(r.runtime_dependencies)
}

// Homebrew_Tab_Receipt is a Homebrew-compatible tab structure that
// ubrew writes to TAB_FORMULA.json in each keg directory.
// This allows `brew list`, `brew info`, and `brew autoremove` to
// see ubrew-installed packages as first-class citizens.
Homebrew_Tab_Receipt :: struct {
	homebrew_version:     string `json:"homebrew_version"`,
	tabfile:              string `json:"tabfile"`,
	name:                 string `json:"name"`,
	version:              string `json:"version"`,
	homebrew_prefix:      string `json:"homebrew_prefix"`,
	homebrew_cellar:      string `json:"homebrew_cellar"`,
	installed_on_request: bool   `json:"installed_on_request"`,
	poured_from_bottle:   bool   `json:"poured_from_bottle"`,
	built_as_bottle:      bool   `json:"built_as_bottle"`,
	tap:                  string `json:"tap"`,
	billing_tap:          string `json:"billing_tap"`,
	pins:                 []string `json:"pins"`,
	time:                 int `json:"time"`,
	runtime_dependencies: []Homebrew_Tab_Dep `json:"runtime_dependencies"`,
	source:               Homebrew_Tab_Source `json:"source"`,
	link_overwrite:       bool `json:"link_overwrite"`,
	link_keg:             bool `json:"link_keg"`,
	head:                 bool `json:"head"`,
	oldname:              string `json:"oldname"`,
	aliases:              []string `json:"aliases"`,
	installed_as_dependency: bool `json:"installed_as_dependency"`,
	installed_on_request_explicit: bool `json:"installed_on_request_explicit"`,
	changed_options:      []string `json:"changed_options"`,
	desc:                 string `json:"desc"`,
	license:              string `json:"license"`,
	homepage:             string `json:"homepage"`,
	keg_only:             bool `json:"keg_only"`,
	keg_only_reason:      string `json:"keg_only_reason"`,
	bottle:               Homebrew_Tab_Bottle `json:"bottle"`,
	language:             map[string]string `json:"language"`,
	compilation_deps:     []Homebrew_Tab_Dep `json:"compilation_deps"`,
	tests_deps:           []Homebrew_Tab_Dep `json:"tests_deps"`,
	optional_deps:        []Homebrew_Tab_Dep `json:"optional_deps"`,
	recommended_deps:     []Homebrew_Tab_Dep `json:"recommended_deps"`,
}

Homebrew_Tab_Dep :: struct {
	full_name: string `json:"full_name"`,
	version:   string `json:"version"`,
	revision:  int    `json:"revision"`,
	pkg_version: string `json:"pkg_version"`,
	declared_directly: bool `json:"declared_directly"`,
	paths: []string `json:"paths"`,
}

Homebrew_Tab_Source :: struct {
	path: string `json:"path"`,
	tap:  string `json:"tap"`,
	spec: string `json:"spec"`,
	versions: map[string]string `json:"versions"`,
}

Homebrew_Tab_Bottle :: struct {
	stable: Homebrew_Tab_Bottle_Stable `json:"stable"`,
}

Homebrew_Tab_Bottle_Stable :: struct {
	rebuild: int `json:"rebuild"`,
	cellar:  string `json:"cellar"`,
	root_url: string `json:"root_url"`,
	files: map[string]Homebrew_Tab_Bottle_File `json:"files"`,
}

Homebrew_Tab_Bottle_File :: struct {
	cellar:  string `json:"cellar"`,
	url:     string `json:"url"`,
	sha256:  string `json:"sha256"`,
}

// UBREW_HOMEBREW_VERSION is the single source of truth for the version
// string written into both TAB_FORMULA.json and INSTALL_RECEIPT.json, so
// the two receipts always agree. It must be a bare, Homebrew-compatible
// version value ("0.1.0"): Homebrew receipt readers parse this field as a
// version number, so a "ubrew"-prefixed "ubrew 0.1.0" would be misread.
// UBREW_HOMEBREW_VERSION is the version recorded in Homebrew install receipts.
// It reads the same build define as the main binary's banner/version command
// (set by the release pipeline from the calendar-SemVer tag, e.g. 2026.8.1),
// falling back to the default for local/dev builds.
UBREW_HOMEBREW_VERSION :: #config(UBREW_VERSION, "0.2.0")

build_tab_receipt :: proc(f: formula.Formula, keg_dir: string, brewed_from_bottle: bool, on_request: bool) -> Homebrew_Tab_Receipt {
	tab := Homebrew_Tab_Receipt {
		homebrew_version = UBREW_HOMEBREW_VERSION,
		tabfile            = fmt.tprintf("%s/TAB_FORMULA.json", keg_dir),
		name               = strings.clone(f.name, context.allocator),
		version            = strings.clone(f.version, context.allocator),
		homebrew_prefix    = strings.clone(platform.get_homebrew_prefix(), context.allocator),
		homebrew_cellar    = strings.clone(CELLAR_DIR, context.allocator),
		installed_on_request = on_request,
		poured_from_bottle   = brewed_from_bottle,
		built_as_bottle    = brewed_from_bottle,
		tap                = strings.clone(f.tap, context.allocator),
		billing_tap        = "",
		pins               = nil,
		time               = int(time.time_to_unix(time.now())),
		link_overwrite     = false,
		link_keg           = false,
		head               = false,
		oldname            = strings.clone("", context.allocator),
		aliases            = nil,
		installed_as_dependency = !on_request,
		installed_on_request_explicit = on_request,
		changed_options      = nil,
		desc               = strings.clone(f.desc, context.allocator),
		license            = "",
		homepage           = strings.clone(f.homepage, context.allocator),
		keg_only           = f.keg_only,
		keg_only_reason    = "",
		language           = nil,
		runtime_dependencies = nil,
		compilation_deps     = nil,
		tests_deps           = nil,
		optional_deps        = nil,
		recommended_deps     = nil,
	}
	// runtime dependencies
	if len(f.dependencies) > 0 {
		deps := make([dynamic]Homebrew_Tab_Dep, context.allocator)
		for d in f.dependencies {
			append(&deps, Homebrew_Tab_Dep {
				full_name = strings.clone(d, context.allocator),
				version   = strings.clone("", context.allocator),
				revision  = 0,
				pkg_version = strings.clone("", context.allocator),
				declared_directly = true,
				paths = nil,
			})
		}
		tab.runtime_dependencies = deps[:]
	}
	return tab
}

destroy_homebrew_tab_receipt :: proc(t: Homebrew_Tab_Receipt) {
	delete(t.name)
	delete(t.version)
	delete(t.homebrew_prefix)
	delete(t.homebrew_cellar)
	delete(t.tap)
	delete(t.desc)
	delete(t.homepage)
	delete(t.oldname)
	for a in t.aliases {
		delete(a)
	}
	delete(t.aliases)
	for d in t.runtime_dependencies {
		delete(d.full_name)
		delete(d.version)
		delete(d.pkg_version)
	}
	delete(t.runtime_dependencies)
	for d in t.compilation_deps {
		delete(d.full_name)
		delete(d.version)
		delete(d.pkg_version)
	}
	delete(t.compilation_deps)
	for d in t.tests_deps {
		delete(d.full_name)
		delete(d.version)
		delete(d.pkg_version)
	}
	delete(t.tests_deps)
	for d in t.optional_deps {
		delete(d.full_name)
		delete(d.version)
		delete(d.pkg_version)
	}
	delete(t.optional_deps)
	for d in t.recommended_deps {
		delete(d.full_name)
		delete(d.version)
		delete(d.pkg_version)
	}
	delete(t.recommended_deps)
	delete(t.pins)
	delete(t.language)
	for _, &v in t.bottle.stable.files {
		delete(v.cellar)
		delete(v.url)
		delete(v.sha256)
	}
	delete(t.bottle.stable.files)
}

write_homebrew_tab :: proc(keg_dir: string, f: formula.Formula, brewed_from_bottle: bool, on_request: bool) -> bool {
	t := build_tab_receipt(f, keg_dir, brewed_from_bottle, on_request)
	defer destroy_homebrew_tab_receipt(t)
	payload, merr := json.marshal(t)
	if merr != nil {
		fmt.printf("Warning: failed to marshal Homebrew tab for %s: %v\n", f.name, merr)
		return false
	}
	defer delete(payload)
	// Homebrew reads INSTALL_RECEIPT.json (the Tab class filename).
	// We also write TAB_FORMULA.json as a secondary copy for tooling
	// that looks for that name, but brew itself uses INSTALL_RECEIPT.json.
	// The enhanced fields below are merged into INSTALL_RECEIPT via
	// write_install_receipt; this secondary file is the full tab shape.
	tab_path := fmt.tprintf("%s/TAB_FORMULA.json", keg_dir)
	werr := os.write_entire_file(tab_path, payload)
	if werr != nil {
		fmt.printf("Warning: failed to write Homebrew tab to %s: %v\n", tab_path, werr)
		return false
	}
	return true
}

write_install_receipt :: proc(keg_dir: string, r: Install_Receipt) -> bool {
	// Use the Odin core json marshaller. Field names in the struct match
	// the desired JSON keys; `json.marshal` produces RFC8259-compliant
	// output with proper string escaping (unlike `fmt.tprintf("%q", ...)`
	// which emits Odin string-literal syntax).
	//
	// Homebrew also uses INSTALL_RECEIPT.json as its Tab filename. We
	// emit a superset that includes ubrew fields plus the Homebrew Tab
	// keys that brew list/info/autoremove expect.
	Brew_Compat_Receipt :: struct {
		// ubrew fields
		name:                 string,
		version:              string,
		installed_on_request: bool,
		poured_from_bottle:   bool,
		tap:                  string,
		keg_only:             bool,
		runtime_dependencies: []string,
		// Homebrew Tab fields
		homebrew_version:       string,
		built_as_bottle:        bool,
		installed_as_dependency: bool,
		loaded_from_api:        bool,
		time:                   i64,
		used_options:           []string,
		unused_options:         []string,
		compiler:               string,
		source:                 struct {
			path: string,
			tap:  string,
			spec: string,
			versions: struct {
				stable: string,
			},
		},
	}
	compat := Brew_Compat_Receipt{
		name                 = r.name,
		version              = r.version,
		installed_on_request = r.installed_on_request,
		poured_from_bottle   = r.poured_from_bottle,
		tap                  = r.tap,
		keg_only             = r.keg_only,
		runtime_dependencies = r.runtime_dependencies,
		homebrew_version     = UBREW_HOMEBREW_VERSION,
		built_as_bottle      = r.poured_from_bottle,
		installed_as_dependency = !r.installed_on_request,
		loaded_from_api      = false,
		time                 = time.time_to_unix(time.now()),
		used_options         = nil,
		unused_options       = nil,
		compiler             = r.poured_from_bottle ? "" : "clang",
		source = {
			path = "",
			tap  = r.tap != "" ? r.tap : "homebrew/core",
			spec = "stable",
			versions = {
				stable = r.version,
			},
		},
	}
	payload, merr := json.marshal(compat)
	if merr != nil {
		fmt.printf("Warning: failed to marshal install receipt for %s: %v\n", r.name, merr)
		return false
	}
	defer delete(payload)
	receipt_path := fmt.tprintf("%s/INSTALL_RECEIPT.json", keg_dir)
	werr := os.write_entire_file(receipt_path, payload)
	if werr != nil {
		fmt.printf("Warning: failed to write install receipt to %s: %v\n", receipt_path, werr)
		return false
	}
	return true
}

// read_install_receipt returns the receipt for the given keg directory.
// ok=false if no receipt is on disk (legacy install). When a receipt is
// missing, the caller should treat the formula as `installed_on_request=true`
// to be safe (autoremove will skip it).
read_install_receipt :: proc(keg_dir: string, allocator := context.allocator) -> (r: Install_Receipt, ok: bool) {
	path := fmt.tprintf("%s/INSTALL_RECEIPT.json", keg_dir)
	data, rerr := os.read_entire_file(path, allocator)
	if rerr != nil {
		return r, false
	}
	defer delete(data)
	val, perr := json.parse(data)
	if perr != nil {
		return r, false
	}
	defer json.destroy_value(val)
	root, is_obj := val.(json.Object)
	if !is_obj {
		return r, false
	}
	if name_val, present := root["name"]; present {
		if s, is_str := name_val.(json.String); is_str {
			r.name = strings.clone(s, allocator)
		}
	}
	if ver_val, present := root["version"]; present {
		if s, is_str := ver_val.(json.String); is_str {
			r.version = strings.clone(s, allocator)
		}
	}
	if ior_val, present := root["installed_on_request"]; present {
		if b, is_bool := ior_val.(json.Boolean); is_bool {
			r.installed_on_request = bool(b)
		}
	}
	if pfb_val, present := root["poured_from_bottle"]; present {
		if b, is_bool := pfb_val.(json.Boolean); is_bool {
			r.poured_from_bottle = bool(b)
		}
	}
	if keg_only_val, present := root["keg_only"]; present {
		if b, is_bool := keg_only_val.(json.Boolean); is_bool {
			r.keg_only = bool(b)
		}
	}
	if tap_val, present := root["tap"]; present {
		if s, is_str := tap_val.(json.String); is_str {
			r.tap = strings.clone(s, allocator)
		}
	}
	if deps_val, present := root["runtime_dependencies"]; present {
		if arr, is_arr := deps_val.(json.Array); is_arr {
			deps := make([dynamic]string, allocator)
			for d in arr {
				#partial switch v in d {
				case json.String:
					// ubrew-written receipts use plain strings.
					append(&deps, strings.clone(v, allocator))
				case json.Object:
					// Homebrew's receipts use objects with a
					// "full_name" key (keg-only name like
					// "openssl@3"). Fall back to "name" or
					// "package_name" if full_name is absent.
					if fn, has_fn := v["full_name"]; has_fn {
						if s, is_s := fn.(json.String); is_s {
							append(&deps, strings.clone(s, allocator))
							continue
						}
					}
					if n, has_n := v["name"]; has_n {
						if s, is_s := n.(json.String); is_s {
							append(&deps, strings.clone(s, allocator))
							continue
						}
					}
					if pn, has_pn := v["package_name"]; has_pn {
						if s, is_s := pn.(json.String); is_s {
							append(&deps, strings.clone(s, allocator))
							continue
						}
					}
				}
			}
			r.runtime_dependencies = deps[:]
		}
	}
	return r, true
}

download_bottles_parallel :: proc(urls, paths: []string) -> bool {
	if len(urls) != len(paths) do return false
	if len(urls) == 0 do return true

	// Create cache directory if needed
	_ = os.make_directory_all(CACHE_DIR, os.perm(0o755))

	fmt.printf("==> Downloading %d bottle(s)...\n", len(urls))
	if len(urls) == 1 {
		return http.fetch_to_file(urls[0], paths[0], []string{"Authorization: Bearer QQ=="}, show_progress = true, accept_encoding = false)
	}
	return http.fetch_parallel(urls, paths, []string{"Authorization: Bearer QQ=="}, accept_encoding = false)
}

download_casks_parallel :: proc(urls, paths: []string) -> bool {
	if len(urls) != len(paths) do return false
	if len(urls) == 0 do return true

	// Create cache directory if needed
	_ = os.make_directory_all(CACHE_DIR, os.perm(0o755))

	fmt.printf("==> Downloading %d cask/source archive(s)...\n", len(urls))
	if len(urls) == 1 {
		return http.fetch_to_file(urls[0], paths[0], show_progress = true, accept_encoding = false)
	}
	return http.fetch_parallel(urls, paths, accept_encoding = false)
}
