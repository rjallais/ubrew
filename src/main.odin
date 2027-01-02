package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:encoding/json"
import "core:text/regex"
import "core:c/libc"
import "core:sys/posix"
import "api"
import "cask"
import "formula"
import "history"
import "installer"
import "platform"
import "store"
import "tap"
import "http"

// The release pipeline tags calendar-SemVer releases (mise-style, e.g.
// v2026.8.1) and bakes the version in at build time with
// `-define:UBREW_VERSION="YYYY.M.PATCH"`. Local/dev builds (no define) fall
// back to the default below.
UBREW_VERSION :: #config(UBREW_VERSION, "0.2.0")

print_usage :: proc() {
    fmt.printf("\x1b[1mubrew\x1b[0m \x1b[90mv%s\x1b[0m — The Odin Package Manager Experiment\n", UBREW_VERSION)
    fmt.println("\n  Faster than zerobrew. Faster than homebrew. Written in Odin.")
    fmt.println("  Native compiled binary + perfect JSON parsing + curl driver.")
	fmt.println("  Works on Linux.")
	fmt.println("\nUSAGE:")
	fmt.println("  ubrew <command> [arguments]")
	fmt.println("\nCOMMANDS:")
    fmt.println("  init                       Create /opt/ubrew directory tree")
	fmt.println("  search <query>             Search for formulae and casks (includes local 3rd-party registry)")
	fmt.println("  info <formula>             Show formula metadata")
    fmt.println("  info --cask <token>        Show cask metadata (supports 3rd-party tap tokens)")
    fmt.println("  install <formula>          Install standard Homebrew CLI formula (bottle)")
    fmt.println("  install --cask <token>     Install a cask (font, wallpaper, or AppImage)")
    fmt.println("  reinstall <formula>        Remove and install a formula again")
    fmt.println("  list, ls                   List installed formulae and casks")
    fmt.println("  remove, uninstall, rm      Remove an installed formula")
    fmt.println("  where <pattern>            Show installed files matching a pattern")
    fmt.println("  doctor                     Check ubrew installation health")
    fmt.println("  bundle dump                Dump installed formulae as a Brewfile")
    fmt.println("  deps [--tree] <formula>    Show formula dependencies")
    fmt.println("  migrate                    Migrate formulae from a foreign Cellar")
    fmt.println("  mirror                     Manage offline mirrors (delegates to stout)")
    fmt.println("  tap [add|remove] <repo> [url]  Manage 3rd-party tap repositories")
    fmt.println("  untap <repo>                    Untap a 3rd-party repository")
    fmt.println("  trust [tap] [--json=v1]         Trust a 3rd-party tap repository")
    fmt.println("  untrust <tap>                   Untrust a 3rd-party tap repository")
    fmt.println("  cleanup [--dry-run]        Remove stale cache files and broken bin links")
	fmt.println("  nuke [--yes|-y]            Completely uninstall ubrew and all packages")
	fmt.println("  version, --version         Show version")
	fmt.println("  help, --help, -h           Show this help banner")
	fmt.println("\nEXAMPLES:")
    fmt.println("  ubrew init")
	fmt.println("  ubrew search bluefin")
	fmt.println("  ubrew info tree")
    fmt.println("  ubrew install tree")
    fmt.println("  ubrew reinstall tree")
    fmt.println("  ubrew list")
    fmt.println("  ubrew remove tree")
    fmt.println("  ubrew where tree")
    fmt.println("  ubrew doctor")
    fmt.println("  ubrew mirror --help")
    fmt.println("  ubrew trust user/repo")
    fmt.println("  ubrew cleanup --dry-run")
	fmt.println("  ubrew info --cask font-jetbrains-mono")
	fmt.println("  ubrew install --cask font-jetbrains-mono")
	fmt.println("  ubrew nuke --yes")
}

ensure_ubrew_dirs :: proc() -> bool {
    dirs := []string{
        installer.UBREW_ROOT,
        fmt.tprintf("%s/store", installer.UBREW_ROOT),
        fmt.tprintf("%s/cache", installer.UBREW_ROOT),
        fmt.tprintf("%s/cache/blobs", installer.UBREW_ROOT),
        fmt.tprintf("%s/cache/tmp", installer.UBREW_ROOT),
        installer.PREFIX,
        installer.CELLAR_DIR,
        installer.CASKROOM_DIR,
        fmt.tprintf("%s/bin", installer.PREFIX),
        fmt.tprintf("%s/opt", installer.PREFIX),
        fmt.tprintf("%s/lib", installer.PREFIX),
        fmt.tprintf("%s/include", installer.PREFIX),
        fmt.tprintf("%s/share", installer.PREFIX),
        fmt.tprintf("%s/db", installer.UBREW_ROOT),
        fmt.tprintf("%s/locks", installer.UBREW_ROOT),
    }

    for dir in dirs {
        if err := os.make_directory_all(dir, os.perm(0o755)); err != nil {
            if os.is_dir(dir) {
                continue
            }
            fmt.printf("ubrew: failed to create %s: %v\n", dir, err)
            fmt.println("ubrew: try running `sudo ubrew init`, then chown /opt/ubrew to your user")
            return false
        }
    }
    return true
}




run_init :: proc() {
    if !ensure_ubrew_dirs() {
        os.exit(1)
    }

    sudo_user := os.get_env("SUDO_USER", context.temp_allocator)
    if sudo_user != "" && package_name_safe(sudo_user) && !strings.contains(sudo_user, "/") {
        // Use arg-array exec to avoid shell quoting/injection; UBREW_ROOT
        // is a trusted constant but sudo_user is env-controlled.
        _ = platform.exec_cmd("chown", []string{"chown", "-R", sudo_user, installer.UBREW_ROOT})
    }

    fmt.printf("ubrew initialized at %s\n", installer.UBREW_ROOT)
    fmt.println("\n==> Shell Configuration:")
    fmt.println("For Bash/Zsh:")
    fmt.printf("  export PATH=\"%s/bin:$PATH\"\n\n", installer.PREFIX)
    fmt.println("For Nushell (config.nu):")
    fmt.println("  def --env ensure_ubrew_path [] {")
    fmt.printf("      if ('%s/bin' | path exists) {{\n", installer.PREFIX)
    fmt.printf("          path add '%s/bin'\n", installer.PREFIX)
    fmt.println("      }")
    fmt.println("  }")
    fmt.println("  ensure_ubrew_path")
    fmt.println("  # To persist through 'mise activate nu' rewriting PATH, add to hooks:")
    fmt.println("  $env.config.hooks.pre_prompt = ($env.config.hooks.pre_prompt? | default [] | append { code: { ensure_ubrew_path } })")
}

package_name_safe :: proc(name: string) -> bool {
    if len(name) == 0 || len(name) > 256 {
        return false
    }
    if name[0] == '/' || strings.contains(name, "..") {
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
    return true
}

print_keg_paths :: proc(path: string) {
	walk :: proc(dir: string) {
		infos, err := os.read_directory_by_path(dir, -1, context.allocator)
		if err != nil do return
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			if os.is_dir(info.fullpath) {
				walk(info.fullpath)
			} else {
				fmt.println(info.fullpath)
			}
		}
	}
	walk(path)
}

get_all_versions :: proc(name: string, cellar: string) -> []string {
	list: [dynamic]string
	dir := fmt.tprintf("%s/%s", cellar, name)
	if infos, err := os.read_directory_by_path(dir, -1, context.temp_allocator); err == nil {
		for info in infos {
			// Internal parked/staging directories (.ubrew_bak_*,
			// .ubrew_stage_*) are recovery state, not installed
			// versions: listing one would report a false version
			// while a forced switch is in flight (or after it
			// stops before recovery). Same exclusion as linking
			// (keg_selection_candidate).
			if os.is_dir(info.fullpath) && keg_selection_candidate(info.name) {
				append(&list, strings.clone(info.name, context.allocator))
			}
		}
	}
	sort_version_strings(list[:])
	return list[:]
}

get_latest_version :: proc(name: string, cellar: string) -> string {
	vers := get_all_versions(name, cellar)
	if len(vers) == 0 do return ""
	return vers[len(vers)-1]
}

get_all_versions_cask :: proc(name: string, caskroom: string) -> []string {
	list: [dynamic]string
	dir := fmt.tprintf("%s/%s", caskroom, name)
	if infos, err := os.read_directory_by_path(dir, -1, context.allocator); err == nil {
		defer os.file_info_slice_delete(infos, context.allocator)
		for info in infos {
			// Skip the .metadata dir Homebrew keeps alongside version dirs.
			// Keep only candidates that count as installed versions on
			// their own (the cask_dir_is_installed per-directory rule):
			// a numeric version dir, or a populated named-version dir
			// (nightly/stable/unknown). An empty named dir or a stray
			// directory beside a real install must not be selectable
			// as the latest version — compare_versions ranks names like
			// "unknown" last, so an empty unknown/ beside a populated
			// stable/ would otherwise read as the installed version.
			if os.is_dir(info.fullpath) && !strings.has_prefix(info.name, ".") &&
			   (is_version_dir(info.name) ||
				   (is_named_cask_version_dir(info.name) && dir_has_entries(info.fullpath))) {
				append(&list, strings.clone(info.name, context.allocator))
			}
		}
	}
	has_version_dir := false
	for v in list {
		if is_version_dir(v) {
			has_version_dir = true
			break
		}
	}
	if !has_version_dir {
		// Metadata-only install: cask_dir_is_installed counts a valid
		// .metadata caskfile even without a visible version dir, so
		// version resolution must agree or bundle/upgrade treat the
		// cask as uninstalled. A stray non-version directory must not
		// block that fallback (it would read as the installed
		// version). Only metadata versions holding this cask's own
		// caskfile count; empty shells do not. When no metadata
		// version exists, keep the visible list so nonnumeric
		// installs (nightly/stable) stay visible.
		meta_versions := make([dynamic]string, context.allocator)
		meta_dir := fmt.tprintf("%s/.metadata", dir)
		if infos, err := os.read_directory_by_path(meta_dir, -1, context.allocator); err == nil {
			defer os.file_info_slice_delete(infos, context.allocator)
			for info in infos {
				if os.is_dir(info.fullpath) && !strings.has_prefix(info.name, ".") &&
				   cask_metadata_dir_has_caskfile(info.fullpath, name) {
					append(&meta_versions, strings.clone(info.name, context.allocator))
				}
			}
		}
		if len(meta_versions) > 0 {
			for v in list {
				delete(v, context.allocator)
			}
			delete(list)
			list = meta_versions
		} else {
			delete(meta_versions)
		}
	}
	sort_version_strings(list[:])
	return list[:]
}

get_latest_version_cask :: proc(name: string, caskroom: string) -> string {
	vers := get_all_versions_cask(name, caskroom)
	if len(vers) == 0 do return ""
	return vers[len(vers)-1]
}

run_list :: proc(args: []string) {
	opt_formula := false
	opt_cask := false
	opt_full_name := false
	opt_versions := false
	opt_json := false
	opt_multiple := false
	opt_pinned := false
	opt_installed_on_request := false
	opt_poured_from_bottle := false
	opt_built_from_source := false
	opt_1 := false
	opt_l := false
	opt_r := false
	opt_t := false

	targets: [dynamic]string
	defer delete(targets)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--formula" || arg == "--formulae" {
			opt_formula = true
		} else if arg == "--cask" || arg == "--casks" {
			opt_cask = true
		} else if arg == "--full-name" {
			opt_full_name = true
		} else if arg == "--versions" {
			opt_versions = true
		} else if arg == "--json" {
			opt_json = true
		} else if arg == "--multiple" {
			opt_multiple = true
			opt_versions = true
		} else if arg == "--pinned" {
			opt_pinned = true
		} else if arg == "--installed-on-request" {
			opt_installed_on_request = true
		} else if arg == "--poured-from-bottle" {
			opt_poured_from_bottle = true
		} else if arg == "--built-from-source" {
			opt_built_from_source = true
		} else if arg == "-1" {
			opt_1 = true
		} else if arg == "-l" {
			opt_l = true
		} else if arg == "-r" {
			opt_r = true
		} else if arg == "-t" {
			opt_t = true
		} else if strings.has_prefix(arg, "-") {
			fmt.eprintf("Error: Unknown option: %s\n", arg)
			os.exit(1)
		} else {
			append(&targets, arg)
		}
	}

	if opt_json {
		if !opt_versions || len(targets) > 0 {
			fmt.eprintln("Error: --json requires --versions and no named arguments.")
			os.exit(1)
		}
	}

	if len(targets) > 0 {
		pins := read_pins()
		defer destroy_pins(pins)

		for target in targets {
			short_name := target
			if idx := strings.last_index(target, "/"); idx >= 0 {
				short_name = target[idx+1:]
			}

			is_cask := opt_cask
			if !opt_cask && !opt_formula {
				caskroom_path := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, short_name)
				if os.is_dir(caskroom_path) {
					is_cask = true
				} else {
					is_cask = false
				}
			}

			if is_cask {
				if opt_pinned {
					continue
				}
				caskroom_path := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, short_name)
				if !os.is_dir(caskroom_path) {
					fmt.eprintf("Error: No such cask: %s\n", target)
					os.exit(1)
				}
				c, err := api.fetch_cask(short_name)
				if err == nil {
					if len(c.artifacts) > 0 {
						for art in c.artifacts {
							switch a in art {
							case cask.App_Artifact:
								fmt.printf(" [App] %s\n", a.name)
							case cask.Font_Artifact:
								fmt.printf(" [Font] %s\n", a.name)
							case cask.Binary_Artifact:
								fmt.printf(" [Bin] %s -> %s\n", a.source, a.target)
							case cask.Wallpaper_Artifact:
								fmt.printf(" [Wallpaper] %s\n", a.glob)
							case cask.AppImage_Artifact:
								fmt.printf(" [AppImage] %s -> %s\n", a.source, a.target)
							case cask.Generic_Artifact:
								fmt.printf(" [Artifact] %s -> %s\n", a.source, a.target)
							}
						}
					}
					api.destroy_cask(c)
				} else {
					fmt.eprintf("Error: Failed to fetch cask metadata for %s: %v\n", target, err)
					os.exit(1)
				}
			} else {
				if opt_pinned && !is_pinned(pins, short_name) {
					continue
				}
				cellar_path := fmt.tprintf("%s/%s", installer.CELLAR_DIR, short_name)
				if !os.is_dir(cellar_path) {
					fmt.eprintf("Error: No such keg: %s\n", cellar_path)
					os.exit(1)
				}
				
				latest_version := ""
				if f_infos, err := os.read_directory_by_path(cellar_path, -1, context.temp_allocator); err == nil {
					for info in f_infos {
						if os.is_dir(info.fullpath) && info.name > latest_version {
							latest_version = info.name
						}
					}
				}
				
				if latest_version != "" {
					keg_dir := fmt.tprintf("%s/%s", cellar_path, latest_version)
					print_keg_paths(keg_dir)
				} else {
					fmt.eprintf("Error: No versions found for formula: %s\n", target)
					os.exit(1)
				}
			}
		}
		return
	}

	delegate_to_ls := !opt_full_name && !opt_versions && !opt_pinned &&
	                  !opt_installed_on_request && !opt_poured_from_bottle && !opt_built_from_source &&
	                  (opt_1 || opt_l || opt_r || opt_t)

	if delegate_to_ls {
		dirs := make([dynamic]string, context.temp_allocator)
		is_formula_mode := opt_formula || (!opt_formula && !opt_cask)
		is_cask_mode := opt_cask || (!opt_formula && !opt_cask)

		if is_formula_mode {
			cellar := installer.CELLAR_DIR
			if os.is_dir(cellar) do append(&dirs, cellar)
		}
		if is_cask_mode {
			caskroom := installer.CASKROOM_DIR
			if os.is_dir(caskroom) do append(&dirs, caskroom)
		}

		if len(dirs) > 0 {
			ls_args := make([dynamic]string, context.temp_allocator)
			append(&ls_args, "ls")
			if opt_1 do append(&ls_args, "-1")
			if opt_l do append(&ls_args, "-l")
			if opt_r do append(&ls_args, "-r")
			if opt_t do append(&ls_args, "-t")
			for d in dirs {
				append(&ls_args, d)
			}

			argv := make([]cstring, len(ls_args) + 1, context.temp_allocator)
			for arg, idx in ls_args {
				argv[idx] = strings.clone_to_cstring(arg, context.temp_allocator)
			}
			argv[len(ls_args)] = nil

			bin_cstr := strings.clone_to_cstring("ls", context.temp_allocator)
			// Ignored dispositions survive exec: restore SIGPIPE
			// so delegated ls dies quietly on a closed pipe
			// instead of reporting a broken-pipe write error.
			platform.restore_sigpipe_default()
			posix.execvp(bin_cstr, &argv[0])
			os.exit(1)
		}
		return
	}

	is_formula_mode := opt_formula || (!opt_formula && !opt_cask)
	is_cask_mode := opt_cask || (!opt_formula && !opt_cask)

	is_simple_list := !opt_full_name && !opt_versions && !opt_json && !opt_multiple && !opt_pinned &&
	                  !opt_installed_on_request && !opt_poured_from_bottle && !opt_built_from_source &&
	                  !opt_t

	if is_simple_list {
		names := make([dynamic]string, context.temp_allocator)
		formula_seen := make(map[string]bool, context.temp_allocator)
		cask_seen := make(map[string]bool, context.temp_allocator)

		read_simple_dir_names :: proc(dir: string, names: ^[dynamic]string, seen: ^map[string]bool) {
			cdir := strings.clone_to_cstring(dir, context.temp_allocator)
			dirp := posix.opendir(cdir)
			if dirp == nil do return
			defer posix.closedir(dirp)

			for {
				ent := posix.readdir(dirp)
				if ent == nil do break
				cname := cstring(&ent.d_name[0])
				name := string(cname)
				if name == "." || name == ".." || strings.has_prefix(name, ".") {
					continue
				}
				if ent.d_type == .DIR || ent.d_type == .UNKNOWN {
					if ent.d_type == .UNKNOWN {
						subpath := fmt.tprintf("%s/%s", dir, name)
						if !os.is_dir(subpath) do continue
					}
					if !seen[name] {
						seen[name] = true
						append(names, strings.clone(name, context.temp_allocator))
					}
				}
			}
		}

		if is_formula_mode && os.is_dir(installer.CELLAR_DIR) {
			read_simple_dir_names(installer.CELLAR_DIR, &names, &formula_seen)
		}
		if is_cask_mode && os.is_dir(installer.CASKROOM_DIR) {
			read_simple_dir_names(installer.CASKROOM_DIR, &names, &cask_seen)
		}

		if len(names) == 0 {
			fmt.println("No packages installed.")
			return
		}

		slice.sort(names[:])
		if opt_r {
			slice.reverse(names[:])
		}

		for name in names {
			fmt.println(name)
		}
		return
	}

	pins := read_pins()
	defer destroy_pins(pins)

	List_Item :: struct {
		name:                 string,
		full_name:            string,
		versions:             []string,
		is_cask:              bool,
		mtime:                time.Time,
		pinned:               bool,
		pinned_version:       string,
		installed_on_request: bool,
		poured_from_bottle:   bool,
	}

	items := make([dynamic]List_Item, context.temp_allocator)

	cellar := installer.CELLAR_DIR
	if is_formula_mode && os.is_dir(cellar) {
		infos, err := os.read_directory_by_path(cellar, -1, context.temp_allocator)
		if err == nil {
			for info in infos {
				if os.is_dir(info.fullpath) {
					name := info.name
					f_vers := get_all_versions(name, cellar)
					if len(f_vers) == 0 do continue
					
					latest_version := f_vers[len(f_vers)-1]
					keg_dir := fmt.tprintf("%s/%s", info.fullpath, latest_version)
					
					receipt, has_receipt := installer.read_install_receipt(keg_dir, context.temp_allocator)
					pinned := is_pinned(pins, name)
					pinned_ver := pinned ? latest_version : ""
					
					ior := has_receipt ? receipt.installed_on_request : true
					pfb := has_receipt ? receipt.poured_from_bottle : true
					
					full_name := name
					if has_receipt && receipt.tap != "" && receipt.tap != "homebrew/core" {
						full_name = fmt.tprintf("%s/%s", receipt.tap, name)
					}
					
					mtime := info.modification_time
					if keg_info, k_err := os.stat(keg_dir, context.temp_allocator); k_err == nil {
						mtime = keg_info.modification_time
					}
					
					append(&items, List_Item{
						name = strings.clone(name, context.temp_allocator),
						full_name = strings.clone(full_name, context.temp_allocator),
						versions = f_vers,
						is_cask = false,
						mtime = mtime,
						pinned = pinned,
						pinned_version = strings.clone(pinned_ver, context.temp_allocator),
						installed_on_request = ior,
						poured_from_bottle = pfb,
					})
				}
			}
		}
	}

	caskroom := installer.CASKROOM_DIR
	if is_cask_mode && os.is_dir(caskroom) {
		if infos, err := os.read_directory_by_path(caskroom, -1, context.temp_allocator); err == nil {
			for info in infos {
				if os.is_dir(info.fullpath) {
					name := info.name
					c_vers := get_all_versions_cask(name, caskroom)
					if len(c_vers) == 0 do continue
					latest_version := c_vers[len(c_vers)-1]
					
					mtime := info.modification_time
					keg_dir := fmt.tprintf("%s/%s", info.fullpath, latest_version)
					if keg_info, k_err := os.stat(keg_dir, context.temp_allocator); k_err == nil {
						mtime = keg_info.modification_time
					}
					
					append(&items, List_Item{
						name = strings.clone(name, context.temp_allocator),
						full_name = strings.clone(name, context.temp_allocator),
						versions = c_vers,
						is_cask = true,
						mtime = mtime,
						pinned = false,
						pinned_version = "",
						installed_on_request = true,
						poured_from_bottle = true,
					})
				}
			}
		}
	}

	filtered := make([dynamic]List_Item, context.temp_allocator)
	for item in items {
		if opt_pinned && !item.pinned do continue
		if opt_multiple && len(item.versions) <= 1 do continue
		if opt_installed_on_request && !item.installed_on_request do continue
		if opt_poured_from_bottle && !item.poured_from_bottle do continue
		if opt_built_from_source && item.poured_from_bottle do continue
		append(&filtered, item)
	}

	for i := 1; i < len(filtered); i += 1 {
		j := i
		for j > 0 {
			cmp := false
			if opt_t {
				t1 := time.time_to_unix(filtered[j].mtime)
				t2 := time.time_to_unix(filtered[j-1].mtime)
				if opt_r {
					cmp = t1 < t2
				} else {
					cmp = t1 > t2
				}
			} else {
				s1 := filtered[j].full_name
				s2 := filtered[j-1].full_name
				if opt_r {
					cmp = s1 > s2
				} else {
					cmp = s1 < s2
				}
			}
			
			if cmp {
				filtered[j], filtered[j-1] = filtered[j-1], filtered[j]
				j -= 1
			} else {
				break
			}
		}
	}

	if opt_json {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "{\n  \"formulae\": [\n")
		f_count := 0
		for item in filtered {
			if item.is_cask do continue
			if f_count > 0 do strings.write_string(&b, ",\n")
			pinned_str := item.pinned ? "true" : "false"
			pinned_ver_str := item.pinned ? fmt.tprintf("\"%s\"", item.pinned_version) : "null"
			
			linked_ver_str := "null"
			opt_linked_ver_str := "null"
			opt_link := fmt.tprintf("%s/opt/%s", installer.PREFIX, item.name)
			if target, err := os.read_link(opt_link, context.temp_allocator); err == nil {
				idx := strings.last_index(target, "/")
				ver := idx < 0 ? target : target[idx+1:]
				linked_ver_str = fmt.tprintf("\"%s\"", ver)
				opt_linked_ver_str = fmt.tprintf("\"%s\"", ver)
			}
			
			fmt.sbprintf(&b, "    {{\n      \"name\": \"%s\",\n      \"versions\": [", item.name)
			for ver, v_idx in item.versions {
				if v_idx > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "\"%s\"", ver)
			}
			fmt.sbprintf(&b, "],\n      \"pinned\": %s,\n      \"pinned_version\": %s,\n      \"linked_version\": %s,\n      \"opt_linked_version\": %s\n    }}",
				pinned_str, pinned_ver_str, linked_ver_str, opt_linked_ver_str)
			f_count += 1
		}
		strings.write_string(&b, "\n  ],\n  \"casks\": [\n")
		c_count := 0
		for item in filtered {
			if !item.is_cask do continue
			if c_count > 0 do strings.write_string(&b, ",\n")
			latest_ver := item.versions[len(item.versions)-1]
			fmt.sbprintf(&b, "    {{\n      \"name\": \"%s\",\n      \"versions\": [\"%s\"]\n    }}", item.name, latest_ver)
			c_count += 1
		}
		strings.write_string(&b, "\n  ]\n}\n")
		fmt.print(strings.to_string(b))
		return
	}

	if len(filtered) == 0 {
		if !opt_pinned && !opt_multiple && !opt_installed_on_request && !opt_poured_from_bottle && !opt_built_from_source {
			fmt.println("No packages installed.")
		}
		return
	}

	for item in filtered {
		name_to_print := opt_full_name ? item.full_name : item.name
		if opt_versions {
			fmt.printf("%s", name_to_print)
			for ver in item.versions {
				fmt.printf(" %s", ver)
			}
			fmt.println()
		} else {
			fmt.println(name_to_print)
		}
	}
}

Brewfile_Entry :: struct {
	kind: string, // "brew", "cask", "tap", "mas"
	name: string,
	url:  string, // Only for tap
	trusted: bool,
}

extract_quoted_strings :: proc(line: string, allocator := context.temp_allocator) -> []string {
	res := make([dynamic]string, allocator)
	rest := line
	for {
		q1 := strings.index(rest, "\"")
		if q1 < 0 do break
		q2 := strings.index(rest[q1+1:], "\"")
		if q2 < 0 do break
		val := rest[q1+1 : q1+1+q2]
		append(&res, val)
		rest = rest[q1+1+q2+1:]
	}
	return res[:]
}

parse_brewfile :: proc(filepath: string, allocator := context.allocator) -> (entries: []Brewfile_Entry, ok: bool) {
	data, err := os.read_entire_file_from_path(filepath, allocator)
	if err != nil {
		return nil, false
	}
	defer delete(data, allocator)

	content := string(data)
	lines := strings.split(content, "\n", allocator)
	defer delete(lines, allocator)

	list := make([dynamic]Brewfile_Entry, allocator)

	for line in lines {
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 || strings.has_prefix(trimmed, "#") {
			continue
		}

		// Split command and arguments
		first_space := strings.index_any(trimmed, " \t")
		if first_space < 0 {
			continue
		}

		cmd := trimmed[:first_space]
		rest := strings.trim_space(trimmed[first_space:])

		if cmd == "brew" || cmd == "cask" || cmd == "tap" || cmd == "mas" || cmd == "vscode" || cmd == "go" || cmd == "cargo" || cmd == "uv" || cmd == "flatpak" || cmd == "winget" || cmd == "krew" || cmd == "npm" {
			quotes := extract_quoted_strings(rest, context.temp_allocator)
			if len(quotes) >= 1 {
				name := quotes[0]
				url := ""
				if cmd == "tap" && len(quotes) >= 2 {
					url = quotes[1]
				}
				trusted := false
				if cmd == "tap" && strings.contains(rest, "trusted: true") {
					trusted = true
				}
				append(&list, Brewfile_Entry{
					kind = strings.clone(cmd, allocator),
					name = strings.clone(name, allocator),
					url  = strings.clone(url, allocator),
					trusted = trusted,
				})
			}
		}
	}

	return list[:], true
}

get_brewfile_path :: proc(file_opt: string, global_opt: bool) -> string {
	if global_opt {
		home := os.get_env("HOME", context.temp_allocator)
		return fmt.tprintf("%s/.Brewfile", home)
	}
	if file_opt != "" {
		return file_opt
	}
	return "Brewfile"
}

print_bundle_usage :: proc() {
	fmt.println("Usage: ubrew bundle [subcommand] [options]")
	fmt.println()
	fmt.println("Manage Homebrew dependencies via a Brewfile.")
	fmt.println()
	fmt.println("Subcommands:")
	fmt.println("  install                    Install or upgrade dependencies from Brewfile (default)")
	fmt.println("  upgrade                    Upgrade dependencies from Brewfile")
	fmt.println("  dump                       Write currently installed packages to a Brewfile")
	fmt.println("  cleanup                    Uninstall packages not listed in Brewfile")
	fmt.println("  check                      Check if all dependencies in Brewfile are installed")
	fmt.println("  list                       List all dependencies specified in Brewfile")
	fmt.println("  sh                         Run shell in a brew bundle exec environment")
	fmt.println("  remove <name...>           Remove entries matching name(s) from Brewfile")
	fmt.println("  exec <command> [args...]   Run an external command in isolated build environment")
	fmt.println("  env                        Print environment variables set in exec environment")
	fmt.println("  edit                       Edit Brewfile in editor")
	fmt.println("  add <name...>              Add entries to Brewfile")
	fmt.println()
	fmt.println("Options:")
	fmt.println("  --file <path>              Specify Brewfile path")
	fmt.println("  -g, --global               Use ~/.Brewfile")
	fmt.println("  --describe                 Include descriptions in dump/add output")
	fmt.println("  --no-describe              Do not include descriptions")
	fmt.println("  -f, --force                Force overwrite/cleanup")
	fmt.println("  --dry-run                  Show what would be cleaned up")
	fmt.println("  --no-upgrade               Do not run upgrade during install")
	fmt.println("  --upgrade                  Run upgrade even if disabled")
	fmt.println("  --check                    Check dependencies before starting shell/exec/env")
	fmt.println("  --install                  Install dependencies before starting shell/exec/env/edit/add/remove")
	fmt.println("  --no-secrets               Remove secrets from environment")
	fmt.println("  --all                      (list/remove/add) Apply to all dependency types")
	fmt.println("  --formula                  (list/remove/add) Apply to formulae")
	fmt.println("  --cask                     (list/remove/add) Apply to casks")
	fmt.println("  --tap                      (list/remove/add) Apply to taps")
}

// cask_entry_matches_installed reports whether an installed Caskroom
// directory name satisfies a Brewfile cask entry. Entries keep their
// qualified token (e.g. "projectbluefin/chairlift", needed for tap
// lookup), but installed directories are basenames whose form depends on
// the fetch path: tap installs land in "chairlift", registry installs in
// flattened "projectbluefin-chairlift". Accept both; a bare entry only
// matches its exact name (suffix matching would cross taps). This is
// name-form matching only: a basename match for a qualified entry must
// additionally pass cask_basename_provenance_matches, or a same-named
// cask from another tap would satisfy the entry.
cask_entry_matches_installed :: proc(entry_name, installed_name: string) -> bool {
	if entry_name == installed_name {
		return true
	}
	if idx := strings.last_index_byte(entry_name, '/'); idx >= 0 {
		if installed_name == entry_name[idx + 1:] {
			return true
		}
		if installed_name == installer.flatten_token(entry_name) {
			return true
		}
		// user/tap/name also matches registry form user-name.
		if first := strings.index_byte(entry_name, '/'); first >= 0 && first < idx {
			user_name := fmt.tprintf("%s/%s", entry_name[:first], entry_name[idx + 1:])
			return installed_name == installer.flatten_token(user_name)
		}
	}
	return false
}

// Cask_Receipt_State distinguishes why a cask receipt carries no
// provenance. Absent (no receipt file) and Legacy (a valid receipt
// recording neither tap nor token, as older ubrew wrote) keep the
// historical unknown-provenance compatibility: a qualified entry
// may still match the directory. Unreadable (the receipt exists
// but cannot be read or parsed, or its provenance fields are
// malformed) must not: the directory may hold another tap's
// same-named cask whose provenance is merely hidden, so qualified
// selection and any replacement refuse it instead of treating it
// as legacy. Recorded means at least one of tap/token is present.
Cask_Receipt_State :: enum {
	Absent,
	Legacy,
	Recorded,
	Unreadable,
}

// cask_receipt_source returns the source tap and original token
// recorded in a cask's install receipt
// (.metadata/INSTALL_RECEIPT.json source.tap / source.token) and
// the receipt state (see Cask_Receipt_State). write_cask_metadata
// records fetch provenance there; Homebrew receipts carry the tap
// too. Legacy ubrew receipts recorded neither.
cask_receipt_source :: proc(cask_dir: string) -> (tap, token: string, state: Cask_Receipt_State) {
	path := fmt.tprintf("%s/.metadata/INSTALL_RECEIPT.json", cask_dir)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	fd := posix.open(cpath, {.NONBLOCK, .NOFOLLOW})
	if fd < 0 {
		if posix.errno() == .ENOENT {
			return "", "", .Absent
		}
		return "", "", .Unreadable
	}
	f := os.new_file(uintptr(fd), path)
	defer os.close(f)
	fi, fi_err := os.fstat(f, context.temp_allocator)
	if fi_err != nil {
		return "", "", .Unreadable
	}
	is_regular := fi.type == .Regular
	os.file_info_delete(fi, context.temp_allocator)
	if !is_regular {
		return "", "", .Unreadable
	}
	data, rerr := os.read_entire_file(f, context.temp_allocator)
	if rerr != nil {
		return "", "", .Unreadable
	}
	defer delete(data, context.temp_allocator)
	val, jerr := json.parse(data)
	if jerr != nil {
		return "", "", .Unreadable
	}
	defer json.destroy_value(val)
	obj, ok := val.(json.Object)
	if !ok {
		return "", "", .Unreadable
	}
	source_val, has_source := obj["source"]
	if !has_source {
		return "", "", .Legacy
	}
	source, is_obj := source_val.(json.Object)
	if !is_obj {
		return "", "", .Unreadable
	}
	if tap_val, has_tap := source["tap"]; has_tap {
		tap_str, is_str := tap_val.(json.String)
		if !is_str {
			return "", "", .Unreadable
		}
		tap = strings.clone(string(tap_str), context.temp_allocator)
	}
	if token_val, has_token := source["token"]; has_token {
		token_str, is_str := token_val.(json.String)
		if !is_str {
			return "", "", .Unreadable
		}
		token = strings.clone(string(token_str), context.temp_allocator)
	}
	if tap == "" && token == "" {
		return "", "", .Legacy
	}
	return tap, token, .Recorded
}

// cask_entry_token_matches reports whether the original token
// recorded in a receipt can be the cask a Brewfile entry names. The
// flattened directory forms are ambiguous: Caskroom/alice-app with
// receipt tap alice/tools can be that tap's bare-token cask
// alice-app, not alice/tools/app, and the tap matches either way —
// only the recorded token separates them. An empty recorded token
// (legacy receipt) matches, preserving pre-token compatibility. A
// bare recorded token must be the entry's basename; a qualified one
// (registry user/name, or a fully qualified token) must be the entry
// itself or its user/name registry form.
cask_entry_token_matches :: proc(entry_name, recorded_token: string) -> bool {
	if recorded_token == "" {
		return true
	}
	entry_base := entry_name
	if idx := strings.last_index_byte(entry_base, '/'); idx >= 0 {
		entry_base = entry_base[idx + 1:]
	}
	token_base := recorded_token
	if idx := strings.last_index_byte(token_base, '/'); idx >= 0 {
		token_base = token_base[idx + 1:]
	}
	if !strings.equal_fold(token_base, entry_base) {
		return false
	}
	if !strings.contains(recorded_token, "/") {
		return true
	}
	if strings.equal_fold(recorded_token, entry_name) {
		return true
	}
	first := strings.index_byte(entry_name, '/')
	last := strings.last_index_byte(entry_name, '/')
	if first >= 0 && first < last {
		user_name := fmt.tprintf("%s/%s", entry_name[:first], entry_name[last + 1:])
		return strings.equal_fold(recorded_token, user_name)
	}
	return false
}

// cask_entry_tap_matches reports whether a recorded receipt tap
// satisfies a qualified Brewfile cask entry. An empty recorded tap
// (legacy install, provenance unknown) matches: rejecting it would
// strand every pre-provenance basename install as permanently
// unsatisfied. A known tap must be the entry's own source: for
// user/repo/name exactly user/repo; for user/name the registry owner
// user or any tap under that owner (user/tap installs the basename,
// user/name is itself a tap whose cask is named name). Anything else
// — another tap, homebrew/cask — is a different cask that happens to
// share the basename.
// cask_registry_provenance splits registry provenance
// ("registry:user/tap", recorded for registry casks so it cannot
// collide with Ruby tap provenance) into its owner prefix.
@(private)
cask_registry_provenance :: proc(tap: string) -> (prefix: string, is_registry: bool) {
	if len(tap) > len("registry:") && strings.equal_fold(tap[:len("registry:")], "registry:") {
		return tap[len("registry:"):], true
	}
	return tap, false
}

cask_entry_tap_matches :: proc(entry_name, recorded_tap: string) -> bool {
	if recorded_tap == "" {
		return true
	}
	recorded_tap, _ := cask_registry_provenance(recorded_tap)
	first := strings.index_byte(entry_name, '/')
	if first < 0 {
		return true // bare entry: exact-name match needs no provenance
	}
	last := strings.last_index_byte(entry_name, '/')
	if last > first {
		return strings.equal_fold(recorded_tap, entry_name[:last])
	}
	owner := entry_name[:first]
	if strings.equal_fold(recorded_tap, owner) {
		return true
	}
	owner_prefix := fmt.tprintf("%s/", owner)
	return len(recorded_tap) > len(owner_prefix) &&
		strings.equal_fold(recorded_tap[:len(owner_prefix)], owner_prefix)
}

// cask_basename_provenance_matches reports whether the basename
// Caskroom directory at dir may satisfy qualified entry_name, based
// on its receipt tap (see cask_entry_tap_matches).
cask_basename_provenance_matches :: proc(entry_name, dir: string) -> bool {
	recorded_tap, recorded_token, receipt_state := cask_receipt_source(dir)
	if receipt_state == .Unreadable {
		return false
	}
	return cask_entry_token_matches(entry_name, recorded_token) &&
		cask_entry_tap_matches(entry_name, recorded_tap)
}

// cask_installed_form_provenance_matches reports whether the
// Caskroom directory installed_name at dir may satisfy entry_name.
// Flattened names do not uniquely identify their source either:
// alice-app can be the bare token of a cask from bob/tools, not the
// registry form of alice/tools/app, so every form — basename,
// flattened, and user-name — is checked against its receipt.
// Unknown provenance (absent or legacy receipt) still matches; an
// unreadable receipt does not, since it may hide another tap's
// provenance (see Cask_Receipt_State). The user-name
// form of a three-part entry additionally accepts the registry
// owner alone (alice for alice/tools/app, the alice/app install)
// alongside the entry's own tap. A bare entry naming the exact
// installed directory always matches: bundle dump emits the
// flattened name (alice-app for the alice/app registry install,
// whose receipt token is alice/app), and rejecting it would strand
// that install as "not installed" for upgrade and Brewfiles alike.
cask_installed_form_provenance_matches :: proc(entry_name, installed_name, dir: string) -> bool {
	if !strings.contains(entry_name, "/") && installed_name == entry_name {
		return true
	}
	recorded_tap, recorded_token, receipt_state := cask_receipt_source(dir)
	if receipt_state == .Unreadable {
		return false
	}
	// The recorded token is checked even when the tap is unknown:
	// a known token naming a different cask (alice-app for
	// alice/tools/app) rejects the candidate outright.
	if !cask_entry_token_matches(entry_name, recorded_token) {
		return false
	}
	if recorded_tap == "" {
		return true
	}
	if cask_entry_tap_matches(entry_name, recorded_tap) {
		return true
	}
	first := strings.index_byte(entry_name, '/')
	last := strings.last_index_byte(entry_name, '/')
	if first >= 0 && first < last {
		user_name := fmt.tprintf("%s/%s", entry_name[:first], entry_name[last + 1:])
		if installed_name == installer.flatten_token(user_name) {
			owner, _ := cask_registry_provenance(recorded_tap)
			return strings.equal_fold(owner, entry_name[:first])
		}
	}
	return false
}

// add_cask_keep_forms records every installed-directory name form of a
// Brewfile cask entry in kept, mirroring cask_entry_matches_installed:
// qualified token, basename, flattened token, and user-name form
// (user/tap/name -> user-name). Bundle cleanup must keep all of them or
// it uninstalls a listed cask installed under the user-name form. Each
// form is kept only when the installed directory's receipt provenance
// does not identify a different cask (legacy unknown provenance still
// matches): a same-named or same-flattened cask from another tap does
// not satisfy the entry, so cleanup must not preserve it on the
// entry's behalf. An unreadable receipt is the exception: the
// directory is unidentifiable rather than identified as another
// cask, and cleanup must preserve what it cannot identify instead
// of uninstalling it on a guess.
add_cask_keep_forms :: proc(kept: ^map[string]bool, entry_name, caskroom_dir: string) {
	kept[entry_name] = true
	if idx := strings.last_index_byte(entry_name, '/'); idx >= 0 {
		// Every form is kept only when the installed directory's
		// known provenance does not identify a different cask: a
		// flattened alice-app from bob/tools is not alice/tools/app
		// and cleanup must not preserve it on the entry's behalf.
		// A form with no installed directory has unknown provenance
		// and is kept, so a later install under it is preserved.
		forms := make([dynamic]string, context.temp_allocator)
		append(&forms, entry_name[idx + 1:])
		append(&forms, installer.flatten_token(entry_name))
		if first := strings.index_byte(entry_name, '/'); first >= 0 && first < idx {
			user_name := fmt.tprintf("%s/%s", entry_name[:first], entry_name[idx + 1:])
			append(&forms, installer.flatten_token(user_name))
		}
		for form in forms {
			form_dir := fmt.tprintf("%s/%s", caskroom_dir, form)
			if _, _, receipt_state := cask_receipt_source(form_dir); receipt_state == .Unreadable {
				kept[form] = true
			} else if cask_installed_form_provenance_matches(entry_name, form, form_dir) {
				kept[form] = true
			}
		}
	}
}

// cask_entry_candidate_forms returns the Caskroom directory names a
// cask entry may be installed under, most specific first.
cask_entry_candidate_forms :: proc(entry_name: string) -> [4]string {
	candidates := [4]string{entry_name, "", "", ""}
	if idx := strings.last_index_byte(entry_name, '/'); idx >= 0 {
		// Probe qualified forms before the ambiguous basename: with both
		// Caskroom/foo and Caskroom/alice-foo installed, "alice/foo" must
		// resolve to alice-foo, not foo.
		candidates[1] = installer.flatten_token(entry_name)
		if first := strings.index_byte(entry_name, '/'); first >= 0 && first < idx {
			user_name := fmt.tprintf("%s/%s", entry_name[:first], entry_name[idx + 1:])
			candidates[2] = installer.flatten_token(user_name)
		}
		candidates[3] = entry_name[idx + 1:]
	}
	return candidates
}

// cask_entry_unreadable_candidate returns the installed candidate
// directory for a qualified entry whose receipt is unreadable, or
// "". Selection refuses such a directory (it may be another tap's
// cask), but callers that would otherwise report "not installed"
// use this to name the real problem instead.
cask_entry_unreadable_candidate :: proc(caskroom_dir, entry_name: string) -> string {
	if !strings.contains(entry_name, "/") {
		return ""
	}
	for cand in cask_entry_candidate_forms(entry_name) {
		if !installer.cask_token_safe(cand) do continue
		dir := fmt.tprintf("%s/%s", caskroom_dir, cand)
		if !cask_dir_is_installed(dir, cand) {
			continue
		}
		if _, _, receipt_state := cask_receipt_source(dir); receipt_state == .Unreadable {
			return dir
		}
	}
	return ""
}

// cask_entry_installed_dir returns the existing Caskroom directory for a
// Brewfile cask entry under any of its installed name forms, or "".
cask_entry_installed_dir :: proc(caskroom_dir, entry_name: string) -> string {
	candidates := cask_entry_candidate_forms(entry_name)
	for cand in candidates {
		// Never select the Caskroom root (or a path escaping it): a
		// path-only entry such as "/" would otherwise resolve to the
		// root, whose digit-prefixed cask dirs look like version dirs.
		if !installer.cask_token_safe(cand) do continue
		dir := fmt.tprintf("%s/%s", caskroom_dir, cand)
		// An empty leftover directory from an interrupted install is not
		// an installed cask; require real contents (version dir or
		// metadata caskfile), matching bundle check's listing.
		if !cask_dir_is_installed(dir, cand) {
			continue
		}
		// No candidate form carries trustworthy provenance in its
		// name alone: alice-app can be bob/tools' bare-token cask,
		// not alice/tools/app's registry form. A candidate whose
		// receipt identifies a different cask must not satisfy
		// this entry (upgrade would otherwise remove it).
		if !cask_installed_form_provenance_matches(entry_name, cand, dir) {
			continue
		}
		return dir
	}
	return ""
}

// cask_entry_installed_versions returns installed versions for a possibly
// qualified cask entry, resolving basename/flattened Caskroom forms.
cask_entry_installed_versions :: proc(caskroom_dir, entry_name: string) -> []string {
	dir := cask_entry_installed_dir(caskroom_dir, entry_name)
	if len(dir) == 0 {
		return nil
	}
	base := dir
	if idx := strings.last_index_byte(dir, '/'); idx >= 0 {
		base = dir[idx + 1:]
	}
	return get_all_versions_cask(base, caskroom_dir)
}

// cask_dir_current_version reads the installed version from one
// selected Caskroom directory, by the same rule list_installed_
// casks_in applies per directory: the newest numeric version dir,
// else the metadata/named-version fallback. Temp-allocated;
// "" when the directory carries no version.
cask_dir_current_version :: proc(caskroom_dir, installed_name: string) -> string {
	versions := get_all_versions_cask(installed_name, caskroom_dir)
	defer {
		for v in versions {
			delete(v, context.allocator)
		}
		delete(versions, context.allocator)
	}
	latest := ""
	for v in versions {
		if is_version_dir(v) && (latest == "" || is_newer(v, latest)) {
			latest = v
		}
	}
	if latest == "" && len(versions) > 0 {
		latest = versions[len(versions) - 1]
	}
	return strings.clone(latest, context.temp_allocator)
}

// cask_upgrade_selection captures the installed cask an upgrade
// selected: its metadata lookup identity, its exact Caskroom
// directory name, its current version, and a fingerprint of its
// receipt provenance and top-level entries — all from one
// consistent selection. Version and fingerprint must describe
// the same install: reading the version first and fingerprinting
// afterwards pairs an old current_version with a concurrent
// replacement's fingerprint, the removal revalidation then
// passes, and an already-current cask is removed and
// reinstalled. So the directory is selected first, the version
// read from it, and the fingerprint (and selected directory)
// revalidated afterwards; a change retries the whole capture a
// bounded number of times. consistent is false when no stable
// selection could be captured (installed_name still names the
// last directory seen, "" when not installed at all), and also
// when the selected directory's receipt is unreadable: an upgrade
// is a replacement, and an unidentifiable install must not be
// replaced on a guessed identity. Callers skip or refuse that
// target rather than act on a torn pair.
// The upgrade record carries the capture through the
// confirmation prompt; removal revalidates the fingerprint (see
// remove_cask_installed) so a concurrent replacement of the
// directory is not removed and then replaced by the originally
// selected cask. Temp-allocated.
cask_upgrade_selection :: proc(caskroom_dir, entry_name: string) -> (lookup_name, installed_name, fingerprint, current_version: string, consistent: bool) {
	for _ in 0 ..< 3 {
		dir := cask_entry_installed_dir(caskroom_dir, entry_name)
		if len(dir) == 0 {
			return entry_name, "", "", "", false
		}
		installed_name = dir
		if idx := strings.last_index_byte(dir, '/'); idx >= 0 {
			installed_name = dir[idx + 1:]
		}
		fingerprint = cask_installed_fingerprint(dir)
		current_version = cask_dir_current_version(caskroom_dir, installed_name)
		recorded_tap, recorded_name, receipt_state := cask_receipt_source(dir)
		lookup_name, _, _ = cask_installed_removal_metadata(entry_name, recorded_tap, recorded_name)
		if receipt_state != .Unreadable &&
		   len(current_version) > 0 &&
		   cask_installed_fingerprint(dir) == fingerprint &&
		   cask_entry_installed_dir(caskroom_dir, entry_name) == dir {
			return lookup_name, installed_name, fingerprint, current_version, true
		}
	}
	return lookup_name, installed_name, fingerprint, current_version, false
}

// cask_upgrade_lookup_token resolves the metadata identity of the
// cask actually installed for entry_name, from its receipt
// provenance. A supported installed form need not be fetchable under
// the requested name: alice/tools/app can be satisfied by
// Caskroom/alice-app with receipt tap alice, token alice/app, and
// when the alice/tools tap is unavailable only alice/app resolves
// in the registry (qualified tokens match exactly). The requested
// name stays the display name; this token is for metadata lookup
// and reinstall. Unknown provenance keeps the requested name.
// Temp-allocated.
cask_upgrade_lookup_token :: proc(caskroom_dir, entry_name: string) -> string {
	lookup_name, _, _, _, _ := cask_upgrade_selection(caskroom_dir, entry_name)
	return lookup_name
}

// cask_entry_latest_installed_version returns the newest installed
// version for a Brewfile cask entry ("" when not installed), resolving
// metadata-only installs so the Brewfile lock records their actual
// version instead of "latest". Selection reuses
// cask_dir_current_version's numeric-first rule (the listing/upgrade
// rule): a populated named dir (stable) beside a numeric version
// must not outrank it in the lock, while metadata-only and
// named-only installs keep their fallback version.
cask_entry_latest_installed_version :: proc(caskroom_dir, entry_name: string) -> string {
	dir := cask_entry_installed_dir(caskroom_dir, entry_name)
	if len(dir) == 0 {
		return ""
	}
	installed_name := dir
	if idx := strings.last_index_byte(dir, '/'); idx >= 0 {
		installed_name = dir[idx + 1:]
	}
	return cask_dir_current_version(caskroom_dir, installed_name)
}

bundle_check_entries :: proc(entries: []Brewfile_Entry) -> bool {
	satisfied := true

	installed_formulae := list_installed_formulae()
	defer {
		for f in installed_formulae {
			delete(f.name)
			delete(f.version)
		}
		delete(installed_formulae)
	}

	installed_casks := list_installed_casks()
	defer {
		for c in installed_casks {
			delete(c.name)
			delete(c.version)
		}
		delete(installed_casks)
	}

	taps := tap.read_taps()
	defer {
		for t in taps {
			tap.destroy_read_tap_entry(t)
		}
		delete(taps)
	}

	for e in entries {
		if e.kind == "tap" {
			found := false
			for t in taps {
				if t.name == e.name {
					found = true
					break
				}
			}
			if !found {
				fmt.printf("tap \"%s\" needs to be installed.\n", e.name)
				satisfied = false
			}
		} else if e.kind == "brew" {
			found := false
			for f in installed_formulae {
				if f.name == e.name {
					found = true
					break
				}
			}
			if !found {
				fmt.printf("brew \"%s\" needs to be installed.\n", e.name)
				satisfied = false
			}
		} else if e.kind == "cask" {
			found := false
			for c in installed_casks {
				if !cask_entry_matches_installed(e.name, c.name) {
					continue
				}
				// Any installed form (basename, flattened, or
				// user-name) whose receipt identifies a different
				// cask does not satisfy a qualified entry (bundle
				// install applies the same rule via
				// cask_entry_installed_dir).
				if strings.contains(e.name, "/") {
					dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, c.name)
					if !cask_installed_form_provenance_matches(e.name, c.name, dir) {
						continue
					}
				}
				found = true
				break
			}
			if !found {
				fmt.printf("cask \"%s\" needs to be installed.\n", e.name)
				satisfied = false
			}
		}
	}
	return satisfied
}

// Upgrade_Request is one named upgrade target. typed requests (from
// Brewfile entries) carry the entry's package kind: a brew entry must
// never select a same-named cask the Brewfile does not list, and a
// cask entry (including qualified alice/tools/app) must select its
// cask even when a same-named formula is installed. Untyped requests
// (bare CLI names) select both kinds, subject to --formula/--cask.
Upgrade_Request :: struct {
	name:    string,
	is_cask: bool,
	typed:   bool,
}

@(private)
upgrade_request_kinds :: proc(req: Upgrade_Request, formula_only, cask_only: bool) -> (formula, cask: bool) {
	if req.typed {
		return !req.is_cask && !cask_only, req.is_cask && !formula_only
	}
	return !cask_only, !formula_only
}

// bundle_formula_usable reports whether name has a usable
// installed keg bundle may skip: a rack holding only parked
// recovery state (.ubrew_bak_* from a forced switch that stopped
// mid-way) is not installed, and pending deferred recovery must
// route through the install kernel (as the batch path does)
// instead of reporting "Using" over an unusable rack and writing
// the Brewfile lock while bundle check reports it missing.
@(private)
bundle_formula_usable :: proc(name: string) -> bool {
	versions := get_all_versions(name, installer.CELLAR_DIR)
	defer {
		for v in versions {
			delete(v, context.allocator)
		}
		delete(versions)
	}
	return len(versions) > 0 && !has_pending_deferred_recovery(name)
}

// bundle_install_entries installs Brewfile entries, reporting
// whether every tap/formula/cask installation succeeded: a
// failure (e.g. the per-cask lock directory uncreatable) must
// fail the bundle command instead of writing its lockfile and
// exiting successfully over a missing entry.
bundle_install_entries :: proc(entries: []Brewfile_Entry, upgrade_active: bool) -> bool {
	ok := true
	pkgs_to_upgrade := make([dynamic]Upgrade_Request, context.temp_allocator)
	for e in entries {
		if e.kind == "tap" {
			taps := tap.read_taps()
			already_tapped := false
			for t in taps {
				if t.name == e.name {
					already_tapped = true
					break
				}
			}
			for t in taps {
				tap.destroy_read_tap_entry(t)
			}
			delete(taps)

			if !already_tapped {
				fmt.printf("Tapping %s...\n", e.name)
				if !tap.tap_add(e.name, e.url) {
					fmt.printf("Error: Failed to tap %s\n", e.name)
					ok = false
				}
			}
			if e.trusted {
				tap.tap_trust(e.name)
			}
		} else if e.kind == "brew" {
			if !bundle_formula_usable(e.name) {
				fmt.printf("Installing %s...\n", e.name)
				if !install_formula_by_name(e.name, false) {
					fmt.printf("Error: Failed to install formula %s\n", e.name)
					ok = false
				}
			} else {
				fmt.printf("Using %s\n", e.name)
				if upgrade_active {
					append(&pkgs_to_upgrade, Upgrade_Request{name = e.name, is_cask = false, typed = true})
				}
			}
		} else if e.kind == "cask" {
			if cask_entry_installed_dir(installer.CASKROOM_DIR, e.name) == "" {
				fmt.printf("Installing cask %s...\n", e.name)
				if !install_cask_by_token(e.name) {
					fmt.printf("Error: Failed to install cask %s\n", e.name)
					ok = false
				}
			} else {
				fmt.printf("Using %s\n", e.name)
				if upgrade_active {
					append(&pkgs_to_upgrade, Upgrade_Request{name = e.name, is_cask = true, typed = true})
				}
			}
		} else if e.kind == "mas" || e.kind == "vscode" || e.kind == "go" || e.kind == "cargo" || e.kind == "uv" || e.kind == "flatpak" || e.kind == "winget" || e.kind == "krew" || e.kind == "npm" {
			fmt.printf("Skipping %s %s (not supported)\n", e.kind, e.name)
		}
	}
	if len(pkgs_to_upgrade) > 0 {
		run_upgrade_internal(nil, pkgs_to_upgrade[:])
	}
	return ok
}

write_brewfile_lock :: proc(brewfile_path: string, entries: []Brewfile_Entry) {
	if brewfile_path == "-" || brewfile_path == "" do return
	lock_path := fmt.tprintf("%s.lock.json", brewfile_path)

	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "{\n  \"entries\": {\n")

	kinds := []string{"brew", "cask", "tap"}
	for k, k_idx in kinds {
		strings.write_string(&b, fmt.tprintf("    \"%s\": {{\n", k))
		first := true
		for e in entries {
			if e.kind != k do continue
			if !first do strings.write_string(&b, ",\n")
			first = false

			ver := "latest"
			if e.kind == "brew" {
				keg_dir := fmt.tprintf("%s/%s", platform.get_cellar_dir(), e.name)
				allocator := context.allocator
				if infos, err := os.read_directory_by_path(keg_dir, -1, allocator); err == nil {
					defer os.file_info_slice_delete(infos, allocator)
					latest := ""
					for info in infos {
						if info.type == .Directory && is_version_dir(info.name) {
							if latest == "" || is_newer(info.name, latest) {
								latest = info.name
							}
						}
					}
					if latest != "" do ver = latest
				}
			} else if e.kind == "cask" {
				if latest := cask_entry_latest_installed_version(platform.get_caskroom_dir(), e.name); latest != "" {
					ver = latest
				}
			}
			strings.write_string(&b, fmt.tprintf("      \"%s\": {{\n        \"version\": \"%s\"\n      }}", e.name, ver))
		}
		strings.write_string(&b, "\n    }")
		if k_idx < len(kinds) - 1 do strings.write_string(&b, ",")
		strings.write_string(&b, "\n")
	}
	strings.write_string(&b, "  }\n}\n")

	content := strings.to_string(b)
	_ = os.write_entire_file_from_string(lock_path, content)
}

run_bundle :: proc(args: []string) {
	subcommand := "install"
	file_opt := ""
	global_opt := false
	describe_opt := false
	force_opt := false
	dry_run_opt := false
	verbose_opt := false
	no_upgrade_opt := false
	check_opt := false
	no_secrets_opt := false
	install_opt := false
	upgrade_opt := false
	no_describe_opt := false
	force_cleanup_opt := false
	zap_opt := false

	// list options
	list_all := false
	list_formula := false
	list_cask := false
	list_tap := false
	list_mas := false
	list_vscode := false
	list_go := false
	list_cargo := false
	list_uv := false
	list_flatpak := false
	list_winget := false
	list_krew := false
	list_npm := false

	pkg_args := make([dynamic]string, context.temp_allocator)

	i := 0
	for i < len(args) {
		arg := args[i]
		if strings.has_prefix(arg, "-") {
			if strings.has_prefix(arg, "--file=") {
				file_opt = arg[len("--file="):]
			} else if arg == "--file" {
				if i + 1 < len(args) {
					file_opt = args[i+1]
					i += 1
				} else {
					fmt.println("Error: --file requires an argument")
					os.exit(1)
				}
			} else if arg == "--global" || arg == "-g" {
				global_opt = true
			} else if arg == "--describe" {
				describe_opt = true
			} else if arg == "--force" || arg == "-f" {
				force_opt = true
			} else if arg == "--dry-run" {
				dry_run_opt = true
			} else if arg == "--verbose" || arg == "-v" {
				verbose_opt = true
			} else if arg == "--no-upgrade" {
				no_upgrade_opt = true
			} else if arg == "--all" {
				list_all = true
			} else if arg == "--formula" || arg == "--formulae" {
				list_formula = true
			} else if arg == "--cask" || arg == "--casks" {
				list_cask = true
			} else if arg == "--tap" || arg == "--taps" {
				list_tap = true
			} else if arg == "--mas" {
				list_mas = true
			} else if arg == "--vscode" {
				list_vscode = true
			} else if arg == "--go" {
				list_go = true
			} else if arg == "--cargo" {
				list_cargo = true
			} else if arg == "--uv" {
				list_uv = true
			} else if arg == "--flatpak" {
				list_flatpak = true
			} else if arg == "--winget" {
				list_winget = true
			} else if arg == "--krew" {
				list_krew = true
			} else if arg == "--npm" {
				list_npm = true
			} else if arg == "--check" {
				check_opt = true
			} else if arg == "--no-secrets" {
				no_secrets_opt = true
			} else if arg == "--install" {
				install_opt = true
			} else if arg == "--upgrade" {
				upgrade_opt = true
			} else if arg == "--no-describe" {
				no_describe_opt = true
			} else if arg == "--no-formula" || arg == "--no-dump-brew" || arg == "--no-cleanup-brew" {
				// Accept and ignore
			} else if arg == "--no-cask" || arg == "--no-dump-cask" || arg == "--no-cleanup-cask" {
				// Accept and ignore
			} else if arg == "--no-tap" || arg == "--no-dump-tap" || arg == "--no-cleanup-tap" {
				// Accept and ignore
			} else if arg == "--no-mas" || arg == "--no-dump-mas" || arg == "--no-cleanup-mas" {
				// Accept and ignore
			} else if arg == "--no-vscode" || arg == "--no-dump-vscode" || arg == "--no-cleanup-vscode" {
				// Accept and ignore
			} else if arg == "--no-go" || arg == "--no-dump-go" || arg == "--no-cleanup-go" {
				// Accept and ignore
			} else if arg == "--no-cargo" || arg == "--no-dump-cargo" || arg == "--no-cleanup-cargo" {
				// Accept and ignore
			} else if arg == "--no-uv" || arg == "--no-dump-uv" || arg == "--no-cleanup-uv" {
				// Accept and ignore
			} else if arg == "--no-flatpak" || arg == "--no-dump-flatpak" || arg == "--no-cleanup-flatpak" {
				// Accept and ignore
			} else if arg == "--no-winget" || arg == "--no-dump-winget" || arg == "--no-cleanup-winget" {
				// Accept and ignore
			} else if arg == "--no-krew" || arg == "--no-dump-krew" || arg == "--no-cleanup-krew" {
				// Accept and ignore
			} else if arg == "--no-npm" || arg == "--no-dump-npm" || arg == "--no-cleanup-npm" {
				// Accept and ignore
			} else if arg == "--sandbox" || arg == "--upgrade-formulae" {
				// Accept and ignore (boolean flags; never consume the next arg)
			} else if strings.has_prefix(arg, "--jobs=") || strings.has_prefix(arg, "--appdir=") ||
			          strings.has_prefix(arg, "--appimagedir=") || strings.has_prefix(arg, "--fontdir=") ||
			          strings.has_prefix(arg, "--language=") || strings.has_prefix(arg, "--upgrade-formulae=") {
				// Accept and ignore (--flag=value forms)
			} else if arg == "--jobs" || arg == "--appdir" || arg == "--appimagedir" ||
			          arg == "--fontdir" || arg == "--language" {
				if i + 1 < len(args) {
					i += 1
				}
			} else if arg == "--deny-network" || arg == "--services" {
				// Accept and ignore
			} else if arg == "--force-cleanup" {
				force_cleanup_opt = true
			} else if arg == "--zap" {
				zap_opt = true
			} else if arg == "--help" || arg == "-h" {
				print_bundle_usage()
				return
			} else {
				fmt.printf("ubrew: unknown bundle flag '%s'\n", arg)
				os.exit(1)
			}
		} else {
			append(&pkg_args, arg)
		}
		i += 1
	}

	if len(pkg_args) >= 1 {
		subcommand = pkg_args[0]
	}

	if subcommand == "upgrade" {
		subcommand = "install"
		upgrade_opt = true
	}

	// Validate subcommand
	if subcommand != "install" && subcommand != "dump" && subcommand != "cleanup" && subcommand != "check" && subcommand != "list" &&
	   subcommand != "sh" && subcommand != "remove" && subcommand != "exec" && subcommand != "env" && subcommand != "edit" && subcommand != "add" {
		fmt.printf("ubrew: unsupported bundle subcommand '%s'\n", subcommand)
		print_bundle_usage()
		os.exit(1)
	}

	brewfile_path := get_brewfile_path(file_opt, global_opt)

	if subcommand == "dump" {
		if !force_opt && brewfile_path != "-" {
			if _, stat_err := os.stat(brewfile_path, context.temp_allocator); stat_err == nil {
				fmt.printf("Error: %s already exists. Use --force to overwrite it.\n", brewfile_path)
				os.exit(1)
			}
		}

		// Group and sort
		// 1. Taps
		taps := tap.read_taps()
		defer {
			for t in taps {
				tap.destroy_read_tap_entry(t)
			}
			delete(taps)
		}
		tap_lines := make([dynamic]string, context.temp_allocator)
		for t in taps {
			line := ""
			trusted_suffix := ", trusted: true" if tap.tap_is_trusted(t.name) && !strings.has_prefix(t.name, "homebrew/") else ""
			if t.url != "" {
				line = fmt.tprintf("tap \"%s\", \"%s\"%s", t.name, t.url, trusted_suffix)
			} else {
				line = fmt.tprintf("tap \"%s\"%s", t.name, trusted_suffix)
			}
			append(&tap_lines, line)
		}
		slice.sort(tap_lines[:])

		// 2. Formulae
		installed_formulae := list_installed_formulae()
		defer {
			for f in installed_formulae {
				delete(f.name)
				delete(f.version)
			}
			delete(installed_formulae)
		}
		formula_lines := make([dynamic]string, context.temp_allocator)
		for f in installed_formulae {
			append(&formula_lines, f.name)
		}
		slice.sort(formula_lines[:])

		// 3. Casks
		installed_casks := list_installed_casks()
		defer {
			for c in installed_casks {
				delete(c.name)
				delete(c.version)
			}
			delete(installed_casks)
		}
		cask_lines := make([dynamic]string, context.temp_allocator)
		for c in installed_casks {
			append(&cask_lines, c.name)
		}
		slice.sort(cask_lines[:])

		// Build content
		builder := strings.builder_make(context.temp_allocator)

		for line in tap_lines {
			strings.write_string(&builder, line)
			strings.write_string(&builder, "\n")
		}
		if len(tap_lines) > 0 && (len(formula_lines) > 0 || len(cask_lines) > 0) {
			strings.write_string(&builder, "\n")
		}

		for name in formula_lines {
			if describe_opt {
				f, err := api.fetch_formula(name)
				if err == nil {
					if f.desc != "" {
						strings.write_string(&builder, fmt.tprintf("# %s\n", f.desc))
					}
					api.destroy_formula(f)
				}
			}
			strings.write_string(&builder, fmt.tprintf("brew \"%s\"\n", name))
		}
		if len(formula_lines) > 0 && len(cask_lines) > 0 {
			strings.write_string(&builder, "\n")
		}

		for name in cask_lines {
			if describe_opt {
				c, err := api.fetch_cask(name)
				if err == nil {
					if c.desc != "" {
						strings.write_string(&builder, fmt.tprintf("# %s\n", c.desc))
					}
					api.destroy_cask(c)
				}
			}
			strings.write_string(&builder, fmt.tprintf("cask \"%s\"\n", name))
		}

		content := strings.to_string(builder)
		if brewfile_path == "-" {
			fmt.print(content)
		} else {
			write_err := os.write_entire_file(brewfile_path, transmute([]u8)content)
			if write_err != nil {
				fmt.printf("Error: Failed to write to %s\n", brewfile_path)
				os.exit(1)
			}
		}
		return
	}

	// Read and parse Brewfile for other subcommands
	entries, parse_ok := parse_brewfile(brewfile_path, context.temp_allocator)
	if !parse_ok {
		fmt.printf("Error: Brewfile not found or could not be read: %s\n", brewfile_path)
		os.exit(1)
	}

	if subcommand == "list" {
		show_all := list_all
		show_formula := list_formula
		show_cask := list_cask
		show_tap := list_tap
		show_mas := list_mas
		show_vscode := list_vscode
		show_go := list_go
		show_cargo := list_cargo
		show_uv := list_uv
		show_flatpak := list_flatpak
		show_winget := list_winget
		show_krew := list_krew
		show_npm := list_npm

		if !show_all && !show_formula && !show_cask && !show_tap && !show_mas && !show_vscode && !show_go && !show_cargo && !show_uv && !show_flatpak && !show_winget && !show_krew && !show_npm {
			show_formula = true
		}

		for e in entries {
			if show_all {
				fmt.printf("%s \"%s\"\n", e.kind, e.name)
			} else {
				if show_formula && e.kind == "brew" {
					fmt.println(e.name)
				} else if show_cask && e.kind == "cask" {
					fmt.println(e.name)
				} else if show_tap && e.kind == "tap" {
					fmt.println(e.name)
				} else if show_mas && e.kind == "mas" {
					fmt.println(e.name)
				} else if show_vscode && e.kind == "vscode" {
					fmt.println(e.name)
				} else if show_go && e.kind == "go" {
					fmt.println(e.name)
				} else if show_cargo && e.kind == "cargo" {
					fmt.println(e.name)
				} else if show_uv && e.kind == "uv" {
					fmt.println(e.name)
				} else if show_flatpak && e.kind == "flatpak" {
					fmt.println(e.name)
				} else if show_winget && e.kind == "winget" {
					fmt.println(e.name)
				} else if show_krew && e.kind == "krew" {
					fmt.println(e.name)
				} else if show_npm && e.kind == "npm" {
					fmt.println(e.name)
				}
			}
		}
		return
	}

	if subcommand == "check" {
		satisfied := bundle_check_entries(entries)
		if satisfied {
			fmt.println("The Brewfile's dependencies are satisfied.")
			return
		} else {
			os.exit(1)
		}
	}

	if subcommand == "cleanup" {
		kept_taps := make(map[string]bool, context.temp_allocator)
		kept_formulae := make(map[string]bool, context.temp_allocator)
		kept_casks := make(map[string]bool, context.temp_allocator)

		for e in entries {
			if e.kind == "tap" {
				kept_taps[e.name] = true
			} else if e.kind == "brew" {
				kept_formulae[e.name] = true
			} else if e.kind == "cask" {
				// Installed dirs are basenames/flattened/user-name forms
				// of the qualified entry; keep every form so cleanup
				// never uninstalls a listed cask.
				add_cask_keep_forms(&kept_casks, e.name, installer.CASKROOM_DIR)
			}
		}

		installed_formulae := list_installed_formulae()
		defer {
			for f in installed_formulae {
				delete(f.name)
				delete(f.version)
			}
			delete(installed_formulae)
		}

		installed_casks := list_installed_casks()
		defer {
			for c in installed_casks {
				delete(c.name)
				delete(c.version)
			}
			delete(installed_casks)
		}

		taps := tap.read_taps()
		defer {
			for t in taps {
				tap.destroy_read_tap_entry(t)
			}
			delete(taps)
		}

		uninstalled_any := false
		removal_failed := false

		// 1. Casks
		for c in installed_casks {
			if !(c.name in kept_casks) {
				if force_opt && !dry_run_opt {
					fmt.printf("Uninstalling cask %s...\n", c.name)
					if !remove_cask_by_token(c.name, true) {
						removal_failed = true
					}
				} else {
					fmt.printf("Would uninstall cask %s\n", c.name)
				}
				uninstalled_any = true
			}
		}

		// 2. Formulae
		for f in installed_formulae {
			if !(f.name in kept_formulae) {
				if force_opt && !dry_run_opt {
					fmt.printf("Uninstalling formula %s...\n", f.name)
					// A refused removal (e.g. deferred recovery
					// could not complete) must not exit
					// successfully while retaining a formula
					// selected for removal.
					if !remove_formula(f.name, true) {
						removal_failed = true
					}
				} else {
					fmt.printf("Would uninstall formula %s\n", f.name)
				}
				uninstalled_any = true
			}
		}

		// 3. Taps
		for t in taps {
			if !(t.name in kept_taps) {
				if force_opt && !dry_run_opt {
					fmt.printf("Untapping %s...\n", t.name)
					if !tap.tap_remove(t.name) {
						removal_failed = true
					}
				} else {
					fmt.printf("Would untap %s\n", t.name)
				}
				uninstalled_any = true
			}
		}
		if removal_failed {
			os.exit(1)
		}
		return
	}

	// Run install before other operations if requested
	if install_opt && subcommand != "install" {
		no_upgrade_env := os.get_env("HOMEBREW_BUNDLE_NO_UPGRADE", context.temp_allocator)
		upgrade_active := true
		if len(no_upgrade_env) > 0 {
			upgrade_active = false
		}
		if no_upgrade_opt {
			upgrade_active = false
		}
		if upgrade_opt {
			upgrade_active = true
		}
		if !bundle_install_entries(entries, upgrade_active) {
			os.exit(1)
		}
	}

	if subcommand == "install" {
		no_upgrade_env := os.get_env("HOMEBREW_BUNDLE_NO_UPGRADE", context.temp_allocator)
		upgrade_active := true
		if len(no_upgrade_env) > 0 {
			upgrade_active = false
		}
		if no_upgrade_opt {
			upgrade_active = false
		}
		if upgrade_opt {
			upgrade_active = true
		}
		if !bundle_install_entries(entries, upgrade_active) {
			os.exit(1)
		}
		write_brewfile_lock(brewfile_path, entries)
		return
	}

	if subcommand == "sh" {
		if check_opt || len(os.get_env("HOMEBREW_BUNDLE_CHECK", context.temp_allocator)) > 0 {
			if !bundle_check_entries(entries) {
				os.exit(1)
			}
		}

		brew_names := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if e.kind == "brew" {
				append(&brew_names, e.name)
			}
		}
		path_entries := exec_collect_path_entries(brew_names[:])
		new_path := strings.join(path_entries[:], ":")
		orig_path, has_path := os.lookup_env_alloc("PATH", context.temp_allocator)
		if has_path {
			if new_path != "" {
				new_path = strings.concatenate({new_path, ":", orig_path}, context.allocator)
			} else {
				new_path = orig_path
			}
		}
		os.set_env("PATH", new_path)

		if no_secrets_opt {
			os.set_env("GITHUB_TOKEN", "")
			os.set_env("HOMEBREW_GITHUB_API_TOKEN", "")
			os.set_env("AWS_ACCESS_KEY_ID", "")
			os.set_env("AWS_SECRET_ACCESS_KEY", "")
		}

		shell := os.get_env("SHELL", context.temp_allocator)
		if shell == "" {
			shell = "/bin/bash"
		}
		shell_args := []string{shell}
		shell_cstr := strings.clone_to_cstring(shell, context.allocator)
		argv := make([]cstring, 2, context.allocator)
		argv[0] = shell_cstr
		argv[1] = nil

		platform.restore_sigxfsz_default()
		platform.restore_sigpipe_default()
		posix.execve(shell_cstr, &argv[0], posix.environ)
		fmt.eprintf("Error: execve(%s) failed: %s\n", shell, posix.strerror(posix.errno()))
		os.exit(127)
	}

	if subcommand == "exec" {
		if len(pkg_args) < 2 {
			fmt.println("Error: exec requires a command to run")
			os.exit(1)
		}
		cmd_args := pkg_args[1:]
		cmd_name := cmd_args[0]

		if check_opt || len(os.get_env("HOMEBREW_BUNDLE_CHECK", context.temp_allocator)) > 0 {
			if !bundle_check_entries(entries) {
				os.exit(1)
			}
		}

		brew_names := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if e.kind == "brew" {
				append(&brew_names, e.name)
			}
		}
		path_entries := exec_collect_path_entries(brew_names[:])
		new_path := strings.join(path_entries[:], ":")
		orig_path, has_path := os.lookup_env_alloc("PATH", context.temp_allocator)
		if has_path {
			if new_path != "" {
				new_path = strings.concatenate({new_path, ":", orig_path}, context.allocator)
			} else {
				new_path = orig_path
			}
		}
		os.set_env("PATH", new_path)

		if no_secrets_opt {
			os.set_env("GITHUB_TOKEN", "")
			os.set_env("HOMEBREW_GITHUB_API_TOKEN", "")
			os.set_env("AWS_ACCESS_KEY_ID", "")
			os.set_env("AWS_SECRET_ACCESS_KEY", "")
		}

		exe_path, ok := exec_resolve_command_path(cmd_name, brew_names[:])
		if !ok {
			exe_path = cmd_name
		}

		argv := make([]cstring, len(cmd_args) + 1, context.allocator)
		for j in 0..<len(cmd_args) {
			argv[j] = strings.clone_to_cstring(cmd_args[j], context.allocator)
		}
		argv[len(cmd_args)] = nil

		exe_cstr := strings.clone_to_cstring(exe_path, context.allocator)
		platform.restore_sigxfsz_default()
		platform.restore_sigpipe_default()
		posix.execve(exe_cstr, &argv[0], posix.environ)
		fmt.eprintf("Error: execve(%s) failed: %s\n", exe_path, posix.strerror(posix.errno()))
		os.exit(127)
	}

	if subcommand == "env" {
		if check_opt || len(os.get_env("HOMEBREW_BUNDLE_CHECK", context.temp_allocator)) > 0 {
			if !bundle_check_entries(entries) {
				os.exit(1)
			}
		}

		brew_names := make([dynamic]string, context.temp_allocator)
		for e in entries {
			if e.kind == "brew" {
				append(&brew_names, e.name)
			}
		}
		path_entries := exec_collect_path_entries(brew_names[:])
		new_path := strings.join(path_entries[:], ":")
		orig_path, has_path := os.lookup_env_alloc("PATH", context.temp_allocator)
		if has_path {
			if new_path != "" {
				new_path = strings.concatenate({new_path, ":", orig_path}, context.allocator)
			} else {
				new_path = orig_path
			}
		}
		fmt.printf("export PATH=\"%s\"\n", new_path)
		return
	}

	if subcommand == "edit" {
		editor := os.get_env("VISUAL", context.temp_allocator)
		if editor == "" {
			editor = os.get_env("EDITOR", context.temp_allocator)
		}
		if editor == "" {
			editor = "vi"
		}

		editor_cstr := strings.clone_to_cstring(editor, context.allocator)
		brewfile_cstr := strings.clone_to_cstring(brewfile_path, context.allocator)
		argv := make([]cstring, 3, context.allocator)
		argv[0] = editor_cstr
		argv[1] = brewfile_cstr
		argv[2] = nil

		platform.restore_sigxfsz_default()
		platform.restore_sigpipe_default()
		posix.execve(editor_cstr, &argv[0], posix.environ)
		fmt.eprintf("Error: execve(%s) failed: %s\n", editor, posix.strerror(posix.errno()))
		os.exit(127)
	}

	if subcommand == "add" {
		if len(pkg_args) < 2 {
			fmt.println("Error: add requires at least one dependency name")
			os.exit(1)
		}
		targets_to_add := pkg_args[1:]

		kind := "brew"
		if list_cask { kind = "cask" }
		else if list_tap { kind = "tap" }
		else if list_mas { kind = "mas" }
		else if list_vscode { kind = "vscode" }
		else if list_go { kind = "go" }
		else if list_cargo { kind = "cargo" }
		else if list_uv { kind = "uv" }
		else if list_flatpak { kind = "flatpak" }
		else if list_krew { kind = "krew" }
		else if list_npm { kind = "npm" }

		describe_active := !no_describe_opt
		no_describe_env := os.get_env("HOMEBREW_BUNDLE_NO_DESCRIBE", context.temp_allocator)
		if len(no_describe_env) > 0 {
			describe_active = false
		}

		fd, err := os.open(brewfile_path, os.O_WRONLY | os.O_CREATE | os.O_APPEND, os.Permissions_Default_File)
		if err != nil {
			fmt.printf("Error: Failed to open %s for appending\n", brewfile_path)
			os.exit(1)
		}
		defer os.close(fd)

		for name in targets_to_add {
			if describe_active {
				if kind == "brew" {
					f, f_err := api.fetch_formula(name)
					if f_err == nil {
						if f.desc != "" {
							desc_line := fmt.tprintf("# %s\n", f.desc)
							os.write(fd, transmute([]u8)desc_line)
						}
						api.destroy_formula(f)
					}
				} else if kind == "cask" {
					c, c_err := api.fetch_cask(name)
					if c_err == nil {
						if c.desc != "" {
							desc_line := fmt.tprintf("# %s\n", c.desc)
							os.write(fd, transmute([]u8)desc_line)
						}
						api.destroy_cask(c)
					}
				}
			}
			entry_line := fmt.tprintf("%s \"%s\"\n", kind, name)
			os.write(fd, transmute([]u8)entry_line)
			fmt.printf("Added %s \"%s\"\n", kind, name)
		}
		return
	}

	if subcommand == "remove" {
		if len(pkg_args) < 2 {
			fmt.println("Error: remove requires at least one dependency name")
			os.exit(1)
		}
		targets_to_remove := pkg_args[1:]

		data, read_err := os.read_entire_file_from_path(brewfile_path, context.temp_allocator)
		if read_err != nil {
			fmt.printf("Error: Brewfile not found or could not be read: %s\n", brewfile_path)
			os.exit(1)
		}
		content := string(data)
		lines := strings.split(content, "\n", context.temp_allocator)

		has_type_filter := list_formula || list_cask || list_tap || list_mas || list_vscode || list_go || list_cargo || list_uv || list_flatpak || list_winget || list_krew || list_npm

		kept_lines := make([dynamic]string, context.temp_allocator)
		i := 0
		for i < len(lines) {
			line := lines[i]
			trimmed := strings.trim_space(line)
			if len(trimmed) == 0 {
				append(&kept_lines, line)
				i += 1
				continue
			}
			if strings.has_prefix(trimmed, "#") {
				lookahead_idx := i + 1
				skip_comment := false
				for lookahead_idx < len(lines) {
					next_line := lines[lookahead_idx]
					next_trimmed := strings.trim_space(next_line)
					if len(next_trimmed) == 0 {
						lookahead_idx += 1
						continue
					}
					if strings.has_prefix(next_trimmed, "#") {
						break
					}
					first_space := strings.index_any(next_trimmed, " \t")
					if first_space >= 0 {
						cmd := next_trimmed[:first_space]
						rest := strings.trim_space(next_trimmed[first_space:])
						if cmd == "brew" || cmd == "cask" || cmd == "tap" || cmd == "mas" || cmd == "vscode" || cmd == "go" || cmd == "cargo" || cmd == "uv" || cmd == "flatpak" || cmd == "winget" || cmd == "krew" || cmd == "npm" {
							quotes := extract_quoted_strings(rest, context.temp_allocator)
							if len(quotes) >= 1 {
								name := quotes[0]
								matches_type := !has_type_filter ||
									(list_formula && cmd == "brew") ||
									(list_cask && cmd == "cask") ||
									(list_tap && cmd == "tap") ||
									(list_mas && cmd == "mas") ||
									(list_vscode && cmd == "vscode") ||
									(list_go && cmd == "go") ||
									(list_cargo && cmd == "cargo") ||
									(list_uv && cmd == "uv") ||
									(list_flatpak && cmd == "flatpak") ||
									(list_winget && cmd == "winget") ||
									(list_krew && cmd == "krew") ||
									(list_npm && cmd == "npm")

								matches_name := false
								for rname in targets_to_remove {
									if rname == name {
										matches_name = true
										break
									}
								}
								if matches_type && matches_name {
									skip_comment = true
								}
							}
						}
					}
					break
				}
				if skip_comment {
					i += 1
					continue
				} else {
					append(&kept_lines, line)
					i += 1
					continue
				}
			}

			first_space := strings.index_any(trimmed, " \t")
			if first_space < 0 {
				append(&kept_lines, line)
				i += 1
				continue
			}
			cmd := trimmed[:first_space]
			rest := strings.trim_space(trimmed[first_space:])
			if cmd == "brew" || cmd == "cask" || cmd == "tap" || cmd == "mas" || cmd == "vscode" || cmd == "go" || cmd == "cargo" || cmd == "uv" || cmd == "flatpak" || cmd == "winget" || cmd == "krew" || cmd == "npm" {
				quotes := extract_quoted_strings(rest, context.temp_allocator)
				if len(quotes) >= 1 {
					name := quotes[0]
					matches_type := !has_type_filter ||
						(list_formula && cmd == "brew") ||
						(list_cask && cmd == "cask") ||
						(list_tap && cmd == "tap") ||
						(list_mas && cmd == "mas") ||
						(list_vscode && cmd == "vscode") ||
						(list_go && cmd == "go") ||
						(list_cargo && cmd == "cargo") ||
						(list_uv && cmd == "uv") ||
						(list_flatpak && cmd == "flatpak") ||
						(list_winget && cmd == "winget") ||
						(list_krew && cmd == "krew") ||
						(list_npm && cmd == "npm")

					matches_name := false
					for rname in targets_to_remove {
						if rname == name {
							matches_name = true
							break
						}
					}
					if matches_type && matches_name {
						fmt.printf("Removed %s \"%s\"\n", cmd, name)
						i += 1
						continue
					}
				}
			}
			append(&kept_lines, line)
			i += 1
		}

		new_content := strings.join(kept_lines[:], "\n")
		write_err := os.write_entire_file(brewfile_path, transmute([]u8)new_content)
		if write_err != nil {
			fmt.printf("Error: Failed to write back to %s\n", brewfile_path)
			os.exit(1)
		}
		return
	}
}

run_migrate :: proc() {
    // Migrate legacy installs from the old PREFIX-based Cellar/Caskroom
    // layout (/opt/ubrew/prefix/Cellar, /opt/ubrew/prefix/Caskroom) into
    // the canonical installer.CELLAR_DIR / installer.CASKROOM_DIR paths.
    // Also reports any formulae/casks already under the new path so the
    // user can audit what was migrated.

    formulae := 0
    casks := 0

    old_cellar := fmt.tprintf("%s/Cellar", installer.PREFIX)
    old_caskroom := fmt.tprintf("%s/Caskroom", installer.PREFIX)

    // --- Helper: move one directory tree across filesystems ---
    move_tree :: proc(src, dst: string) -> bool {
        // Fast path: same filesystem, atomic rename
        if rerr := os.rename(src, dst); rerr == nil {
            return true
        }
        // Fallback: CoW copy + remove source
        _ = os.make_directory_all(dst, os.perm(0o755))
        if !platform.cow_copy(src, dst) {
            return false
        }
        _ = os.remove_all(src)
        return true
    }

    // --- Migrate formulae from old Cellar ---
    if os.is_dir(old_cellar) {
        if entries, err := os.read_directory_by_path(old_cellar, -1, context.temp_allocator); err == nil {
            for entry in entries {
                if !os.is_dir(entry.fullpath) {
                    continue
                }
                src := fmt.tprintf("%s/%s", old_cellar, entry.name)
                dst := fmt.tprintf("%s/%s", installer.CELLAR_DIR, entry.name)
                // If destination already exists, keep whichever has more versions
                if os.is_dir(dst) {
                    fmt.printf("  Skipping %s (already exists in new Cellar)\n", entry.name)
                    continue
                }
                fmt.printf("  Migrating formula: %s\n", entry.name)
                if move_tree(src, dst) {
                    formulae += 1
                } else {
                    fmt.printf("  Warning: failed to migrate %s\n", entry.name)
                }
            }
        }
    }

    // --- Migrate casks from old Caskroom ---
    if os.is_dir(old_caskroom) {
        if entries, err := os.read_directory_by_path(old_caskroom, -1, context.temp_allocator); err == nil {
            for entry in entries {
                if !os.is_dir(entry.fullpath) {
                    continue
                }
                src := fmt.tprintf("%s/%s", old_caskroom, entry.name)
                dst := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, entry.name)
                if os.is_dir(dst) {
                    fmt.printf("  Skipping %s (already exists in new Caskroom)\n", entry.name)
                    continue
                }
                fmt.printf("  Migrating cask: %s\n", entry.name)
                if move_tree(src, dst) {
                    casks += 1
                } else {
                    fmt.printf("  Warning: failed to migrate %s\n", entry.name)
                }
            }
        }
    }

    // --- Count existing formulae/casks already under the new path ---
    existing_formulae := 0
    existing_casks := 0
    cellar := installer.CELLAR_DIR
    if infos, err := os.read_directory_by_path(cellar, -1, context.temp_allocator); err == nil {
        for info in infos {
            if os.is_dir(info.fullpath) {
                existing_formulae += 1
            }
        }
    }
    caskroom := installer.CASKROOM_DIR
    if infos, err := os.read_directory_by_path(caskroom, -1, context.temp_allocator); err == nil {
        for info in infos {
            if os.is_dir(info.fullpath) {
                existing_casks += 1
            }
        }
    }

    fmt.println("==> Scanning for legacy and foreign Cellar contents...")
    if formulae == 0 && casks == 0 {
        fmt.println("==> No legacy installation detected; nothing to migrate.")
    } else {
        fmt.printf("==> Migrated %d formulae and %d casks from old layout\n", formulae, casks)
    }
    fmt.printf("==> Found %d formulae and %d casks already in prefix\n", existing_formulae, existing_casks)
    fmt.printf("Migrated: %d formulae, %d casks\n", formulae, casks)
}

run_deps :: proc(args: []string) {
    flags := Deps_Flags{
        skip_recommended = false,
    }
    pkg_names := make([dynamic]string, context.temp_allocator)

    i := 0
    for i < len(args) {
        arg := args[i]
        if arg == "-h" || arg == "--help" {
            fmt.println("Usage: ubrew deps [options] <formula|cask ...>")
            fmt.println("")
            fmt.println("Show dependencies for formula. When given multiple formula arguments,")
            fmt.println("show the intersection of dependencies for each formula.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  -n, --topological      Sort dependencies in topological order.")
            fmt.println("  -1, --direct           Show only the direct dependencies declared in the formula.")
            fmt.println("  --union                Show the union of dependencies for multiple formula.")
            fmt.println("  --full-name            List dependencies by their full name.")
            fmt.println("  --include-implicit     Include implicit dependencies.")
            fmt.println("  --include-build        Include :build dependencies.")
            fmt.println("  --include-optional     Include :optional dependencies.")
            fmt.println("  --include-test         Include :test dependencies.")
            fmt.println("  --skip-recommended     Skip :recommended dependencies.")
            fmt.println("  --include-requirements Include requirements in addition to dependencies.")
            fmt.println("  --tree                 Show dependencies as a tree.")
            fmt.println("  --prune                Prune parts of tree already seen.")
            fmt.println("  --graph                Show dependencies as a directed graph.")
            fmt.println("  --dot                  Show text-based graph description in DOT format.")
            fmt.println("  --annotate             Mark dependency types in the output.")
            fmt.println("  --installed            List dependencies for formulae that are currently installed.")
            fmt.println("  --missing              Show only missing dependencies.")
            fmt.println("  --for-each             List dependencies for each provided formula, one per line.")
            fmt.println("  --HEAD                 Show dependencies for HEAD version.")
            fmt.println("  --formula              Treat all named arguments as formulae.")
            fmt.println("  --cask                 Treat all named arguments as casks.")
            os.exit(0)
        } else if arg == "-n" || arg == "--topological" {
            flags.topological = true
        } else if arg == "-1" || arg == "--direct" {
            flags.direct = true
        } else if arg == "--union" {
            flags.union_mode = true
        } else if arg == "--full-name" {
            flags.full_name = true
        } else if arg == "--include-implicit" {
            flags.include_implicit = true
        } else if arg == "--include-build" {
            flags.include_build = true
        } else if arg == "--include-optional" {
            flags.include_optional = true
        } else if arg == "--include-test" {
            flags.include_test = true
        } else if arg == "--skip-recommended" {
            flags.skip_recommended = true
        } else if arg == "--include-requirements" {
            flags.include_requirements = true
        } else if arg == "--tree" {
            flags.tree_mode = true
        } else if arg == "--prune" {
            flags.prune_mode = true
        } else if arg == "--graph" {
            flags.graph_mode = true
        } else if arg == "--dot" {
            flags.dot_mode = true
        } else if arg == "--annotate" {
            flags.annotate = true
        } else if arg == "--installed" {
            flags.installed = true
        } else if arg == "--missing" {
            flags.missing = true
        } else if arg == "--for-each" {
            flags.for_each = true
        } else if arg == "--HEAD" {
            flags.head = true
        } else if arg == "--os" {
            if i + 1 < len(args) {
                flags.os_str = args[i+1]
                i += 1
            }
        } else if arg == "--arch" {
            if i + 1 < len(args) {
                flags.arch_str = args[i+1]
                i += 1
            }
        } else if arg == "--formula" {
            flags.formula_only = true
        } else if arg == "--cask" {
            flags.cask_only = true
        } else if strings.has_prefix(arg, "-") {
            fmt.printf("ubrew: unknown deps flag '%s'\n", arg)
            os.exit(1)
        } else {
            append(&pkg_names, arg)
        }
        i += 1
    }

    if flags.cask_only {
        fmt.println("ubrew deps: cask dependency collection is not supported")
        os.exit(1)
    }

    if len(pkg_names) == 0 && flags.installed {
        installed_formulae := list_installed_formulae()
        defer {
            for f in installed_formulae {
                delete(f.name)
                delete(f.version)
            }
            delete(installed_formulae)
        }
        for f in installed_formulae {
            append(&pkg_names, strings.clone(f.name, context.temp_allocator))
        }

        if len(pkg_names) == 0 {
            // No packages are currently installed. Exit gracefully with 0.
            os.exit(0)
        }
    }

    if len(pkg_names) == 0 {
        fmt.println("Usage: ubrew deps [options] <formula|cask ...>")
        os.exit(1)
    }

    // Define all nested helper types and procs inside run_deps
    Dep_Type :: enum {
        Required,
        Recommended,
        Build,
        Optional,
        Test,
        Requirement,
        Implicit,
    }

    Dep_Item :: struct {
        name: string,
        type: Dep_Type,
    }

    Deps_Flags :: struct {
        topological:          bool,
        direct:               bool,
        union_mode:           bool,
        full_name:            bool,
        include_implicit:     bool,
        include_build:        bool,
        include_optional:     bool,
        include_test:         bool,
        skip_recommended:     bool,
        include_requirements: bool,
        tree_mode:            bool,
        prune_mode:           bool,
        graph_mode:           bool,
        dot_mode:             bool,
        annotate:             bool,
        installed:            bool,
        missing:              bool,
        for_each:             bool,
        head:                 bool,
        os_str:               string,
        arch_str:             string,
        formula_only:         bool,
        cask_only:            bool,
    }

    is_installed_pkg :: proc(name: string) -> bool {
        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
        if os.is_dir(cellar_dir) {
            return true
        }
        flat := installer.flatten_token(name)
        caskroom_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat)
        if os.is_dir(caskroom_dir) {
            return true
        }
        return false
    }

    get_runtime_deps :: proc(name: string) -> ([]string, bool) {
        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
        if !os.is_dir(cellar_dir) {
            return nil, false
        }
        if v_infos, v_err := os.read_directory_by_path(cellar_dir, -1, context.temp_allocator); v_err == nil {
            latest_keg := ""
            for v_info in v_infos {
                if v_info.type == .Directory && is_version_dir(v_info.name) {
                    if latest_keg == "" || is_newer(v_info.name, latest_keg) {
                        latest_keg = v_info.name
                    }
                }
            }
            if latest_keg != "" {
                keg_dir := fmt.tprintf("%s/%s", cellar_dir, latest_keg)
                if receipt, ok := installer.read_install_receipt(keg_dir, context.temp_allocator); ok {
                    // Homebrew's INSTALL_RECEIPT.json uses an array of objects
                    // for runtime_dependencies, but ubrew's parser only reads
                    // strings — so a Homebrew receipt yields an empty list.
                    // Treat an empty list as "not found" so the caller falls
                    // back to the formula API.
                    if len(receipt.runtime_dependencies) == 0 {
                        return nil, false
                    }
                    res := make([]string, len(receipt.runtime_dependencies), context.temp_allocator)
                    for d, idx in receipt.runtime_dependencies {
                        res[idx] = strings.clone(d, context.temp_allocator)
                    }
                    return res, true
                }
            }
        }
        return nil, false
    }

    get_direct_deps :: proc(f: formula.Formula, flags: Deps_Flags) -> []Dep_Item {
        deps := make([dynamic]Dep_Item, context.temp_allocator)

        for d in f.dependencies {
            append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Required})
        }

        if !flags.skip_recommended {
            for d in f.recommended_dependencies {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Recommended})
            }
        }

        if flags.include_build {
            for d in f.build_dependencies {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Build})
            }
        }

        if flags.include_optional {
            for d in f.optional_dependencies {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Optional})
            }
        }

        if flags.include_test {
            for d in f.test_dependencies {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Test})
            }
        }

        if flags.include_requirements {
            for d in f.requirements {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Requirement})
            }
        }

        if flags.include_implicit {
            for d in f.uses_from_macos {
                append(&deps, Dep_Item{name = strings.clone(d, context.temp_allocator), type = .Implicit})
            }
        }

        return deps[:]
    }

    append_unique_dep :: proc(arr: ^[dynamic]Dep_Item, item: Dep_Item) {
        for existing in arr^ {
            if existing.name == item.name {
                return
            }
        }
        append(arr, item)
    }

    collect_recursive_deps :: proc(name: string, flags: Deps_Flags, visited: ^map[string]bool, result: ^[dynamic]Dep_Item) {
        if name in visited^ {
            return
        }
        visited[name] = true

        used_runtime := false
        if !flags.topological && !flags.direct && !flags.tree_mode && !flags.graph_mode && !flags.dot_mode {
            if rdeps, ok := get_runtime_deps(name); ok {
                used_runtime = true
                for d in rdeps {
                    append_unique_dep(result, Dep_Item{name = d, type = .Required})
                    collect_recursive_deps(d, flags, visited, result)
                }
            }
        }

        if !used_runtime {
            if f, err := api.fetch_formula(name); err == nil {
                defer api.destroy_formula(f)
                direct := get_direct_deps(f, flags)
                for d in direct {
                    append_unique_dep(result, d)
                    if d.type == .Test && !flags.tree_mode && !flags.graph_mode && !flags.dot_mode {
                        continue
                    }
                    collect_recursive_deps(d.name, flags, visited, result)
                }
            }
        }
    }

    topological_sort :: proc(start_nodes: []string, flags: Deps_Flags, sorted: ^[dynamic]string, visited, temp: ^map[string]bool) {
        for node in start_nodes {
            topological_visit(node, flags, sorted, visited, temp)
        }
    }

    topological_visit :: proc(node: string, flags: Deps_Flags, sorted: ^[dynamic]string, visited, temp: ^map[string]bool) {
        if node in temp^ {
            return
        }
        if node in visited^ {
            return
        }
        temp[node] = true

        used_runtime := false
        if !flags.direct && !flags.tree_mode && !flags.graph_mode && !flags.dot_mode {
            if rdeps, ok := get_runtime_deps(node); ok {
                used_runtime = true
                for d in rdeps {
                    topological_visit(d, flags, sorted, visited, temp)
                }
            }
        }

        if !used_runtime {
            if f, err := api.fetch_formula(node); err == nil {
                defer api.destroy_formula(f)
                direct := get_direct_deps(f, flags)
                for d in direct {
                    topological_visit(d.name, flags, sorted, visited, temp)
                }
            }
        }

        delete_key(temp, node)
        visited[node] = true
        append(sorted, strings.clone(node, context.temp_allocator))
    }

    print_tree :: proc(name: string, type: Dep_Type, depth: int, flags: Deps_Flags, printed: ^map[string]bool) {
        indent := strings.repeat("  ", depth, context.temp_allocator)

        is_installed := is_installed_pkg(name)
        if flags.installed && !is_installed {
            return
        }
        if flags.missing && is_installed {
            return
        }

        annotation := ""
        if flags.annotate {
            switch type {
            case .Required: // none
            case .Recommended: annotation = " [recommended]"
            case .Build:       annotation = " [build]"
            case .Optional:    annotation = " [optional]"
            case .Test:        annotation = " [test]"
            case .Requirement: annotation = " [requirement]"
            case .Implicit:    annotation = " [implicit]"
            }
        }

        if flags.prune_mode && name in printed^ {
            fmt.printf("%s%s (already shown)%s\n", indent, name, annotation)
            return
        }
        printed[name] = true

        fmt.printf("%s%s%s\n", indent, name, annotation)

        used_runtime := false
        if !flags.topological {
            if rdeps, ok := get_runtime_deps(name); ok {
                used_runtime = true
                for d in rdeps {
                    print_tree(d, .Required, depth + 1, flags, printed)
                }
            }
        }

        if !used_runtime {
            if f, err := api.fetch_formula(name); err == nil {
                defer api.destroy_formula(f)
                direct := get_direct_deps(f, flags)
                for d in direct {
                    if d.type == .Test && !flags.tree_mode && !flags.graph_mode && !flags.dot_mode {
                        continue
                    }
                    print_tree(d.name, d.type, depth + 1, flags, printed)
                }
            }
        }
    }

    Edge :: struct {
        from: string,
        to:   string,
    }

    collect_edges :: proc(name: string, flags: Deps_Flags, edges: ^[dynamic]Edge, visited: ^map[string]bool) {
        if name in visited^ {
            return
        }
        visited[name] = true

        used_runtime := false
        if !flags.topological && !flags.direct && !flags.tree_mode && !flags.graph_mode && !flags.dot_mode {
            if rdeps, ok := get_runtime_deps(name); ok {
                used_runtime = true
                for d in rdeps {
                    append_edge(edges, Edge{from = name, to = d})
                    collect_edges(d, flags, edges, visited)
                }
            }
        }

        if !used_runtime {
            if f, err := api.fetch_formula(name); err == nil {
                defer api.destroy_formula(f)
                direct := get_direct_deps(f, flags)
                for d in direct {
                    append_edge(edges, Edge{from = name, to = d.name})
                    collect_edges(d.name, flags, edges, visited)
                }
            }
        }
    }

    append_edge :: proc(edges: ^[dynamic]Edge, edge: Edge) {
        for e in edges^ {
            if e.from == edge.from && e.to == edge.to {
                return
            }
        }
        append(edges, edge)
    }

    // Now, handle the execution based on flags!
    if flags.for_each {
        for name in pkg_names {
            dep_set := make([dynamic]Dep_Item, context.temp_allocator)
            visited := make(map[string]bool, context.temp_allocator)

            if flags.direct {
                used_runtime := false
                if !flags.topological {
                    if rdeps, ok := get_runtime_deps(name); ok {
                        used_runtime = true
                        for d in rdeps {
                            append_unique_dep(&dep_set, Dep_Item{name = d, type = .Required})
                        }
                    }
                }
                if !used_runtime {
                    if f, err := api.fetch_formula(name); err == nil {
                        defer api.destroy_formula(f)
                        direct := get_direct_deps(f, flags)
                        for d in direct {
                            append_unique_dep(&dep_set, d)
                        }
                    }
                }
            } else {
                collect_recursive_deps(name, flags, &visited, &dep_set)
            }

            slice.sort_by(dep_set[:], proc(i, j: Dep_Item) -> bool {
                return i.name < j.name
            })

            if flags.topological {
                topo_sorted := make([dynamic]string, context.temp_allocator)
                visited_topo := make(map[string]bool, context.temp_allocator)
                temp_topo := make(map[string]bool, context.temp_allocator)
                pkg_arr := []string{name}
                topological_sort(pkg_arr, flags, &topo_sorted, &visited_topo, &temp_topo)

                topo_deps := make([dynamic]Dep_Item, context.temp_allocator)
                for topo_name in topo_sorted {
                    for item in dep_set {
                        if item.name == topo_name {
                            append(&topo_deps, item)
                            break
                        }
                    }
                }
                dep_set = topo_deps
            }

            fmt.printf("%s:", name)
            for item in dep_set {
                is_installed := is_installed_pkg(item.name)
                if flags.installed && !is_installed {
                    continue
                }
                if flags.missing && is_installed {
                    continue
                }

                annotation := ""
                if flags.annotate {
                    switch item.type {
                    case .Required: // none
                    case .Recommended: annotation = " [recommended]"
                    case .Build:       annotation = " [build]"
                    case .Optional:    annotation = " [optional]"
                    case .Test:        annotation = " [test]"
                    case .Requirement: annotation = " [requirement]"
                    case .Implicit:    annotation = " [implicit]"
                    }
                }
                fmt.printf(" %s%s", item.name, annotation)
            }
            fmt.println()
        }
        return
    }

    if flags.tree_mode {
        for name in pkg_names {
            printed := make(map[string]bool, context.temp_allocator)
            print_tree(name, .Required, 0, flags, &printed)
        }
        return
    }

    if flags.graph_mode || flags.dot_mode {
        edges := make([dynamic]Edge, context.temp_allocator)
        for name in pkg_names {
            visited := make(map[string]bool, context.temp_allocator)
            collect_edges(name, flags, &edges, &visited)
        }

        fmt.println("digraph G {")
        for edge in edges {
            if flags.installed {
                if !is_installed_pkg(edge.from) || !is_installed_pkg(edge.to) {
                    continue
                }
            }
            if flags.missing {
                if is_installed_pkg(edge.to) {
                    continue
                }
            }
            fmt.printf("  \"%s\" -> \"%s\";\n", edge.from, edge.to)
        }
        fmt.println("}")
        return
    }

    // Default list (intersection or union)
    all_dep_sets := make([dynamic][dynamic]Dep_Item, context.temp_allocator)
    for name in pkg_names {
        dep_set := make([dynamic]Dep_Item, context.temp_allocator)
        visited := make(map[string]bool, context.temp_allocator)

        if flags.direct {
            used_runtime := false
            if !flags.topological {
                if rdeps, ok := get_runtime_deps(name); ok {
                    used_runtime = true
                    for d in rdeps {
                        append_unique_dep(&dep_set, Dep_Item{name = d, type = .Required})
                    }
                }
            }
            if !used_runtime {
                if f, err := api.fetch_formula(name); err == nil {
                    defer api.destroy_formula(f)
                    direct := get_direct_deps(f, flags)
                    for d in direct {
                        append_unique_dep(&dep_set, d)
                    }
                }
            }
        } else {
            collect_recursive_deps(name, flags, &visited, &dep_set)
        }
        append(&all_dep_sets, dep_set)
    }

    final_deps := make([dynamic]Dep_Item, context.temp_allocator)
    if len(all_dep_sets) > 0 {
        if flags.union_mode || len(all_dep_sets) == 1 {
            for set in all_dep_sets {
                for item in set {
                    append_unique_dep(&final_deps, item)
                }
            }
        } else {
            first_set := all_dep_sets[0]
            for item in first_set {
                in_all := true
                for other_idx in 1..<len(all_dep_sets) {
                    other_set := all_dep_sets[other_idx]
                    found := false
                    for other_item in other_set {
                        if other_item.name == item.name {
                            found = true
                            break
                        }
                    }
                    if !found {
                        in_all = false
                        break
                    }
                }
                if in_all {
                    append_unique_dep(&final_deps, item)
                }
            }
        }
    }

    slice.sort_by(final_deps[:], proc(i, j: Dep_Item) -> bool {
        return i.name < j.name
    })

    if flags.topological {
        topo_sorted := make([dynamic]string, context.temp_allocator)
        visited := make(map[string]bool, context.temp_allocator)
        temp := make(map[string]bool, context.temp_allocator)

        topological_sort(pkg_names[:], flags, &topo_sorted, &visited, &temp)

        topo_deps := make([dynamic]Dep_Item, context.temp_allocator)
        for name in topo_sorted {
            for item in final_deps {
                if item.name == name {
                    append(&topo_deps, item)
                    break
                }
            }
        }
        final_deps = topo_deps
    }

    filtered_deps := make([dynamic]Dep_Item, context.temp_allocator)
    for item in final_deps {
        is_installed := is_installed_pkg(item.name)
        if flags.installed && !is_installed {
            continue
        }
        if flags.missing && is_installed {
            continue
        }
        append(&filtered_deps, item)
    }
    final_deps = filtered_deps

    for item in final_deps {
        annotation := ""
        if flags.annotate {
            switch item.type {
            case .Required: // none
            case .Recommended: annotation = " [recommended]"
            case .Build:       annotation = " [build]"
            case .Optional:    annotation = " [optional]"
            case .Test:        annotation = " [test]"
            case .Requirement: annotation = " [requirement]"
            case .Implicit:    annotation = " [implicit]"
            }
        }
        fmt.printf("%s%s\n", item.name, annotation)
    }
}

// unlink_formula_bins removes staging-bin links belonging to
// name through ownership-claimed removal (a plain remove could
// delete a competitor's replacement link, and a claim the
// filesystem cannot perform must not be reported as removed).
// complete is false when the bin directory cannot be enumerated
// (other than confirmed absence) or an owned link could not be
// removed: the caller must retain the keg for retry instead of
// deleting it beneath a surviving link.
unlink_formula_bins :: proc(name: string) -> (removed: int, complete: bool) {
    bin_dir := fmt.tprintf("%s/bin", installer.PREFIX)
    formula_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
    infos, err := os.read_directory_by_path(bin_dir, -1, context.allocator)
    if err != nil {
        return 0, err == .Not_Exist
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    formula_marker := fmt.tprintf("%s/", formula_dir)
    canon := ""
    if canon_c := installer.canonical_realpath(formula_dir); canon_c != nil {
        defer posix.free(canon_c)
        canon = fmt.tprintf("%s/", string(canon_c))
    }
    complete = true
    // One stranded-claim index for the whole pass: a fresh index
    // per link re-enumerated the bin directory each time
    // (O(owned x entries)).
    index: installer.Stranded_Claim_Index
    installer.stranded_claim_index_init(&index)
    defer installer.stranded_claim_index_destroy(&index)
    for info in infos {
        path := fmt.tprintf("%s/%s", bin_dir, info.name)
        // The check is spelling-agnostic: read_directory_by_path resolves
        // fullpaths through /proc/self/fd, which may spell a symlinked
        // prefix (e.g. /home -> var/home) differently from CELLAR_DIR.
        if installer.link_belongs_to_formula(path, formula_dir) {
            if link_complete, _ := installer.remove_owned_formula_link_indexed(path, formula_marker, canon, &index); !link_complete {
                complete = false
            } else if _, lerr := os.lstat(path, context.temp_allocator); lerr == .Not_Exist {
                removed += 1
            }
        }
    }
    return removed, complete
}

// unlink_formula_opt_links removes the opt symlinks for name from both
// ${PREFIX}/opt and ${HOMEBREW_PREFIX}/opt, but only when they point at the
// formula's own Cellar keg (i.e. they were created by ubrew, not Homebrew).
// Homebrew-created opt links pointing elsewhere are left untouched so the
// shared Cellar keeps working. Removal is ownership-claimed, and
// complete is false when an owned opt link could not be removed
// or inspected: the caller must not delete the keg beneath it or
// report a clean unlink.
unlink_formula_opt_links :: proc(name: string) -> bool {
	formula_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
	formula_marker := fmt.tprintf("%s/", formula_dir)
	canon := ""
	if canon_c := installer.canonical_realpath(formula_dir); canon_c != nil {
		defer posix.free(canon_c)
		canon = fmt.tprintf("%s/", string(canon_c))
	}
	opt_dirs := [2]string{
		fmt.tprintf("%s/opt", installer.PREFIX),
		fmt.tprintf("%s/opt", installer.HOMEBREW_PREFIX),
	}
	complete := true
	for opt_dir in opt_dirs {
		link_path := fmt.tprintf("%s/%s", opt_dir, name)
		if !installer.remove_owned_formula_link(link_path, formula_marker, canon) {
			complete = false
		}
	}
	return complete
}

run_remove :: proc(args: []string) {
	force := false
	zap := false
	ignore_dependencies := false
	formula_only := false
	cask_only := false
	targets := make([dynamic]string, context.temp_allocator)

	dry_run := false
	verbose := false
	quiet := false

	for a in args {
		if strings.has_prefix(a, "-") {
			if a == "-f" || a == "--force" {
				force = true
			} else if a == "--zap" {
				zap = true
			} else if a == "--ignore-dependencies" {
				ignore_dependencies = true
			} else if a == "--formula" || a == "--formulae" {
				formula_only = true
			} else if a == "--cask" || a == "--casks" {
				cask_only = true
			} else if a == "-n" || a == "--dry-run" {
				dry_run = true
			} else if a == "-v" || a == "--verbose" {
				verbose = true
			} else if a == "-q" || a == "--quiet" {
				quiet = true
			} else {
				fmt.printf("ubrew: unknown uninstall flag '%s'\n", a)
				os.exit(1)
			}
		} else {
			append(&targets, a)
		}
	}

	if len(targets) == 0 {
		fmt.println("Usage: ubrew uninstall [options] <formula|cask> ...")
		os.exit(1)
	}

	if dry_run {
		for t in targets {
			fmt.printf("==> Would remove %s\n", t)
		}
		return
	}

	// 1. Dependency check
	formulae_being_uninstalled := make(map[string]bool, context.temp_allocator)
	if !cask_only {
		for t in targets {
			is_formula := false
			if formula_only {
				is_formula = true
			} else {
				resolved_token := strings.clone(t, context.temp_allocator)
				if c, cerr := api.fetch_cask(t); cerr == nil {
					resolved_token = strings.clone(c.token, context.temp_allocator)
					api.destroy_cask(c)
				}
				formula_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, t)
				flat_name := installer.flatten_token(resolved_token)
				cask_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat_name)
				if !os.is_dir(cask_dir) || os.is_dir(formula_dir) {
					is_formula = true
				}
			}
			if is_formula {
				formulae_being_uninstalled[t] = true
			}
		}
	}

	if !ignore_dependencies && len(formulae_being_uninstalled) > 0 {
		installed := list_installed_formulae()
		defer {
			for f in installed {
				delete(f.name)
				delete(f.version)
			}
			delete(installed)
		}
		deps_of := build_dependents_map(installed[:])
		defer destroy_dependents_map(deps_of)

		failed := false
		for f_name in formulae_being_uninstalled {
			if dependents, ok := deps_of[f_name]; ok {
				active_dependents := make([dynamic]string, context.temp_allocator)
				for dep in dependents {
					if _, being_removed := formulae_being_uninstalled[dep]; !being_removed {
						append(&active_dependents, dep)
					}
				}
				if len(active_dependents) > 0 {
					fmt.printf("Error: Refusing to uninstall %s because it is required by ", f_name)
					for dep, d_idx in active_dependents {
						if d_idx > 0 do fmt.print(", ")
						fmt.print(dep)
					}
					fmt.println(", which is currently installed.")
					failed = true
				}
			}
		}
		if failed {
			os.exit(1)
		}
	}

	// 2. Perform uninstall target by target
	failed := false
	for t in targets {
		resolved_token := strings.clone(t, context.temp_allocator)
		if c, cerr := api.fetch_cask(t); cerr == nil {
			resolved_token = strings.clone(c.token, context.temp_allocator)
			api.destroy_cask(c)
		}

		formula_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, t)
		flat_name := installer.flatten_token(resolved_token)
		cask_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat_name)

		is_cask := false
		if cask_only {
			is_cask = true
		} else if formula_only {
			is_cask = false
		} else {
			if os.is_dir(cask_dir) && !os.is_dir(formula_dir) {
				is_cask = true
			}
		}

		if is_cask {
			// Pass the original request when qualified (a qualified
			// request must only remove a cask whose receipt matches
			// it); for a bare registry request, pass the resolved
			// identity so e.g. `app` removes installed `alice/app`.
			target_token := t if strings.contains(t, "/") else resolved_token
			if !remove_cask_by_token(target_token, force) {
				failed = true
			}
		} else {
			if !remove_formula(t, force) {
				failed = true
			}
		}
	}

	if failed {
		os.exit(1)
	}
}

// cask_removal_metadata_token qualifies a cask basename with the tap
// recorded in its install receipt, so removal fetches the installed
// cask's own metadata (and artifact list) rather than a same-named
// cask from another source. Homebrew casks are fetched by bare token
// (fetch_cask records their tap as homebrew/cask); a registry owner
// recorded without a slash yields the registry's user/name token.
cask_removal_metadata_token :: proc(recorded_tap, basename: string) -> string {
	if recorded_tap == "" || strings.equal_fold(recorded_tap, "homebrew/cask") {
		return basename
	}
	owner, _ := cask_registry_provenance(recorded_tap)
	return fmt.tprintf("%s/%s", owner, basename)
}

// cask_removal_metadata_matches reports whether fetched metadata is
// established to describe the installed cask: its provenance must be
// the recorded tap (unknown provenance establishes nothing), and its
// token must name the same cask, in basename or flattened form. A
// bare-token fetch can otherwise resolve to a different tap's or the
// registry's same-named cask, whose artifacts are not the installed
// ones.
cask_removal_metadata_matches :: proc(recorded_tap, recorded_token, fetched_tap, fetched_token, basename, installed_name: string) -> bool {
	if recorded_tap == "" {
		return false
	}
	// Registry provenance is distinct from Ruby tap provenance
	// (registry:user/tap vs user/tap): metadata from one never
	// establishes cleanup for an install from the other. A
	// legacy registry receipt recorded the bare owner prefix as
	// its tap with the qualified token; only that shape (a
	// qualified recorded token whose prefix is the recorded
	// tap) may match new registry metadata, and Ruby metadata
	// (bare token, same tap name) never matches it.
	recorded_owner, recorded_registry := cask_registry_provenance(recorded_tap)
	fetched_owner, fetched_registry := cask_registry_provenance(fetched_tap)
	legacy_registry := false
	if !recorded_registry {
		if idx := strings.last_index_byte(recorded_token, '/'); idx > 0 &&
		   strings.equal_fold(recorded_token[:idx], recorded_tap) {
			legacy_registry = true
		}
	}
	switch {
	case recorded_registry || fetched_registry:
		if !fetched_registry || !strings.equal_fold(fetched_owner, recorded_owner) {
			return false
		}
		if !recorded_registry && !legacy_registry {
			return false
		}
	case legacy_registry:
		// Bare-token fetched metadata is a Ruby tap cask, not
		// the registry record this receipt came from.
		if !strings.contains(fetched_token, "/") ||
		   !strings.equal_fold(fetched_tap, recorded_tap) {
			return false
		}
	case:
		if !strings.equal_fold(fetched_tap, recorded_tap) {
			return false
		}
	}
	fetched_basename := fetched_token
	if idx := strings.last_index_byte(fetched_basename, '/'); idx >= 0 {
		fetched_basename = fetched_basename[idx + 1:]
	}
	return strings.equal_fold(fetched_basename, basename) ||
		strings.equal_fold(installer.flatten_token(fetched_token), installed_name)
}

// cask_installed_removal_metadata plans metadata resolution for
// removing an installed cask directory from its recorded receipt
// provenance, rather than the requested token: a forced upgrade of
// alice/tools/app can select Caskroom/alice-app whose receipt says
// tap alice, token alice/app, and fetching alice/tools/app would
// remove that different cask's artifacts while deleting the
// registry install's directory. The recorded token names the
// installed cask (qualified registry/tap tokens fetch as-is; a bare
// token is qualified by the recorded tap); with no recorded token
// the requested basename is qualified by the recorded tap instead.
// known reports a recorded tap: artifact cleanup must then be
// established by cask_removal_metadata_matches. When that metadata
// cannot be fetched at all, a plain uninstall may still recover by
// deleting the Caskroom directory alone (see
// cask_metadata_unavailable_action); a replacement may not, since
// it would proceed over the old cask's orphaned artifacts.
cask_installed_removal_metadata :: proc(requested_token, recorded_tap, recorded_token: string) -> (metadata_token, basename: string, known: bool) {
	basename = recorded_token
	if basename == "" {
		basename = requested_token
	}
	if idx := strings.last_index_byte(basename, '/'); idx >= 0 {
		basename = basename[idx + 1:]
	}
	if recorded_tap == "" && recorded_token == "" {
		return requested_token, basename, false
	}
	if strings.contains(recorded_token, "/") {
		return recorded_token, basename, recorded_tap != ""
	}
	if recorded_tap != "" {
		return cask_removal_metadata_token(recorded_tap, basename), basename, true
	}
	// Recorded bare token, unknown tap: fetch the recorded token,
	// but provenance cannot be established, so cleanup is not
	// gated and directory-only recovery stays available.
	return recorded_token, basename, false
}

// cask_installed_fingerprint identifies the installed cask a removal
// plan was made for: recorded receipt provenance and receipt state,
// the sorted top-level entry names (version dirs, .metadata), and
// the validated metadata version entries (.metadata/<version>
// holding this cask's own caskfile, the same validation
// get_all_versions_cask applies). The metadata versions matter for
// metadata-only installs: replacing .metadata/1.0/... with
// .metadata/2.0/... leaves the top level (just .metadata) and the
// receipt provenance unchanged, so without them a concurrent
// version replacement is invisible and the old version's removal
// plan deletes the new install. The receipt state likewise keeps
// a receipt that became unreadable (or appeared) from fingerprinting
// as the legacy/absent state the plan was made against. Removal
// metadata is fetched before the per-cask lock is taken, so a
// concurrent replacement of the same token could otherwise make
// the fetched artifact list delete the replacement's links and
// Caskroom entry; the fingerprint is re-read under the lock and
// removal aborts on mismatch. Temp-allocated.
cask_installed_fingerprint :: proc(cask_dir: string) -> string {
	tap, token, receipt_state := cask_receipt_source(cask_dir)
	allocator := context.allocator
	names := make([dynamic]string, context.temp_allocator)
	if infos, err := os.read_directory_by_path(cask_dir, -1, allocator); err == nil {
		defer os.file_info_slice_delete(infos, allocator)
		for info in infos {
			append(&names, strings.clone(info.name, context.temp_allocator))
		}
	}
	slice.sort(names[:])
	flat := strings.trim_suffix(cask_dir, "/")
	if idx := strings.last_index_byte(flat, '/'); idx >= 0 {
		flat = flat[idx + 1:]
	}
	meta_versions := make([dynamic]string, context.temp_allocator)
	meta_dir := fmt.tprintf("%s/.metadata", cask_dir)
	if infos, err := os.read_directory_by_path(meta_dir, -1, allocator); err == nil {
		defer os.file_info_slice_delete(infos, allocator)
		for info in infos {
			if os.is_dir(info.fullpath) && !strings.has_prefix(info.name, ".") &&
			   cask_metadata_dir_has_caskfile(info.fullpath, flat) {
				append(&meta_versions, strings.clone(info.name, context.temp_allocator))
			}
		}
	}
	slice.sort(meta_versions[:])
	return fmt.tprintf("%s\x00%s\x00%v\x00%s\x00.metadata\x00%s", tap, token, receipt_state, strings.join(names[:], "\x00", context.temp_allocator), strings.join(meta_versions[:], "\x00", context.temp_allocator))
}

// Cask_Metadata_Unavailable_Action decides what a failed metadata
// fetch means for a removal. The install receipt records no usable
// artifact list (write_cask_metadata always writes an empty
// uninstall_artifacts and an empty caskfile), so without the source
// metadata the external artifacts (binaries, fonts, desktop files)
// cannot be enumerated. A plain uninstall (allow_recovery) still
// removes the Caskroom directory and warns that external artifacts
// may remain — otherwise a cask whose tap/registry source vanished
// could never be uninstalled at all, exactly the stranding the
// unknown-provenance offline fallback already avoids. A removal
// that exists to make room for a replacement (conflicting-cask
// replacement, forced reinstall, upgrade) must refuse instead:
// deleting the directory alone would orphan the old cask's extra
// artifacts under the new install. A fetch that succeeds but
// resolves to a different cask is not this case at all: the match
// check in remove_cask_installed refuses it regardless.
Cask_Metadata_Unavailable_Action :: enum {
	Refuse,
	Remove_Directory_Only,
}

cask_metadata_unavailable_action :: proc(require_artifact_cleanup, allow_recovery: bool) -> Cask_Metadata_Unavailable_Action {
	if require_artifact_cleanup && !allow_recovery {
		return .Refuse
	}
	return .Remove_Directory_Only
}

remove_cask_by_token :: proc(cask_token: string, force: bool) -> bool {
	// Plain uninstall: directory-only recovery is allowed when the
	// installed cask's source metadata is unavailable (see
	// cask_metadata_unavailable_action).
	return remove_cask_installed(cask_token, "", "", force, false, allow_unavailable_metadata_recovery = true)
}

// cask_expected_provenance_matches reports whether a directory's
// current receipt provenance is still the provenance the caller
// recorded when it selected the directory (and from which removal
// metadata is fetched). The caller reads that provenance before
// remove_cask_installed captures its fingerprint baseline, so a
// replacement landing in between would otherwise make the baseline
// describe the new install while the fetched artifact list belongs
// to the old one. A recorded token must match exactly; with only a
// recorded tap, the metadata plan assumes the basename token, so a
// current token naming a different basename is a different cask,
// while an absent token (the state the caller saw) or the assumed
// basename in qualified form still matches. No expectation (both
// empty) always matches.
cask_expected_provenance_matches :: proc(expected_tap, expected_token, metadata_basename, current_tap, current_token: string) -> bool {
	if expected_tap == "" && expected_token == "" {
		return true
	}
	if expected_tap != "" && !strings.equal_fold(current_tap, expected_tap) {
		return false
	}
	if expected_token != "" {
		return strings.equal_fold(current_token, expected_token)
	}
	if current_token == "" {
		return true
	}
	current_basename := current_token
	if idx := strings.last_index_byte(current_basename, '/'); idx >= 0 {
		current_basename = current_basename[idx + 1:]
	}
	return strings.equal_fold(current_basename, metadata_basename)
}

// cask_dir_expected_provenance_matches is
// cask_expected_provenance_matches against the receipt currently in
// cask_dir. A receipt that has become unreadable never matches a
// recorded expectation: the directory can no longer be shown to
// hold the cask the metadata plan was made for. With no
// expectation it still matches here; remove_cask_installed gates
// the unreadable state itself before fetching metadata.
cask_dir_expected_provenance_matches :: proc(cask_dir, expected_tap, expected_token, metadata_basename: string) -> bool {
	if expected_tap == "" && expected_token == "" {
		return true
	}
	current_tap, current_token, receipt_state := cask_receipt_source(cask_dir)
	if receipt_state == .Unreadable {
		return false
	}
	return cask_expected_provenance_matches(expected_tap, expected_token, metadata_basename, current_tap, current_token)
}

// remove_conflicting_cask removes the installed cask occupying
// installed_name (the exact Caskroom directory the caller selected)
// so a same-named cask from another tap can replace it. Metadata is
// resolved from recorded_tap, the receipt provenance of that
// directory, and cleanup targets installed_name itself: re-deriving
// either from the bare token could fetch another cask's artifacts or
// select a different (flattened) directory. recorded_tap and
// recorded_token are also the expected provenance: removal
// revalidates them against the directory's current receipt before
// fetching metadata and again under the removal lock, so a
// concurrent replacement of the directory is left in place instead
// of being deleted with the previous cask's artifact list. When the
// installed cask's artifact cleanup cannot be established —
// metadata unresolvable or resolving to a different source — it
// removes nothing and returns false, stopping the replacement
// instead of deleting the Caskroom directory and orphaning the old
// artifacts.
remove_conflicting_cask :: proc(installed_name, basename, recorded_tap, recorded_token: string, lock_held := false) -> bool {
	return remove_cask_installed(basename, installed_name, recorded_tap, true, true, "", recorded_tap, recorded_token, lock_held)
}

// remove_cask_directory_only is the metadata-unavailable
// recovery: remove exactly the selected Caskroom directory and
// nothing else, warning that external artifacts may remain (the
// receipt records no artifact list to clean them up with). The
// directory must still look like a genuine cask install (version
// directory or metadata caskfile, the same evidence selection
// required — a metadata-only install with no version directory
// must recover too), and its fingerprint and any expected
// provenance are revalidated under the per-cask lock, so a
// concurrent replacement is left in place rather than deleted
// on the selected cask's behalf. lock_held: the caller already
// holds that lock; acquiring again would take a second
// descriptor whose close releases the caller's fcntl lock.
remove_cask_directory_only :: proc(caskroom_cask_dir, cleanup_name, cask_token, installed_fingerprint, expected_fingerprint, expected_recorded_tap, expected_recorded_token, removal_basename: string, lock_held: bool) -> bool {
	if !cask_dir_is_installed(caskroom_cask_dir, cleanup_name) {
		fmt.printf("ubrew: '%s' does not appear to be a ubrew-managed cask; skipping fallback removal\n", cask_token)
		return false
	}
	lock_fd: posix.FD = -1
	defer if lock_fd != -1 {
		posix.close(lock_fd)
	}
	if !lock_held {
		fd, lock_ok := installer.acquire_cask_lock(cleanup_name)
		if !lock_ok {
			fmt.printf("ubrew: could not acquire install lock for cask %s; leaving it in place\n", cask_token)
			return false
		}
		lock_fd = fd
	}
	if !cask_dir_expected_provenance_matches(caskroom_cask_dir, expected_recorded_tap, expected_recorded_token, removal_basename) {
		fmt.printf("ubrew: installed cask %s changed during removal; leaving it in place\n", cleanup_name)
		return false
	}
	current_fingerprint := cask_installed_fingerprint(caskroom_cask_dir)
	if current_fingerprint != installed_fingerprint ||
	   (expected_fingerprint != "" && current_fingerprint != expected_fingerprint) {
		fmt.printf("ubrew: installed cask %s changed during removal; leaving it in place\n", cleanup_name)
		return false
	}
	if rerr := os.remove_all(caskroom_cask_dir); rerr != nil {
		fmt.printf("ubrew: failed to remove Caskroom directory %s: %v\n", caskroom_cask_dir, rerr)
		return false
	}
	fmt.printf("Warning: metadata for %s was unavailable, so only its Caskroom directory was removed; external artifacts (binaries, fonts, desktop files) may remain\n", cask_token)
	fmt.printf("==> Removed %s from Caskroom (metadata-unavailable recovery)\n", cask_token)
	return true
}

// remove_cask_installed is remove_cask_by_token's core. With
// require_artifact_cleanup, cask_token is the installed cask's
// basename, installed_name its exact Caskroom directory, and
// recorded_tap its receipt provenance; directory-only recovery
// (delete the directory without artifact cleanup) is then
// disabled unless the caller is a plain uninstall that opted in
// via allow_unavailable_metadata_recovery.
// expected_fingerprint, when given, is the selected directory's
// fingerprint from selection time (cask_upgrade_selection): the
// removal aborts if the directory's receipt provenance or entries
// no longer match it, checked before metadata resolution and
// again under the removal lock. expected_recorded_tap/token, when
// given, are the receipt provenance the caller recorded before
// this call (remove_conflicting_cask): the fingerprint baseline
// below is captured after that read, so it cannot by itself prove
// the directory still holds the cask the metadata plan was made
// for; the current receipt is compared against the expected
// provenance before metadata resolution and again under the
// removal lock. lock_held: the caller already holds the per-cask
// lock for the cleanup directory (install_fetched_cask and cask
// upgrade hold it across removal and reinstall); acquiring again
// would take a second descriptor whose close releases the
// caller's fcntl lock, reopening the race the held lock closes.
// allow_unavailable_metadata_recovery: plain uninstall only (see
// cask_metadata_unavailable_action); replacement removals leave
// it false so an unresolvable source stops the replacement with
// the installed cask intact.
remove_cask_installed :: proc(cask_token, installed_name, recorded_tap: string, force, require_artifact_cleanup: bool, expected_fingerprint := "", expected_recorded_tap := "", expected_recorded_token := "", lock_held := false, allow_unavailable_metadata_recovery := false) -> bool {
	if !installer.cask_token_safe(cask_token) ||
	   (installed_name != "" && !installer.cask_token_safe(installed_name)) {
		fmt.printf("ubrew: refusing to uninstall cask with unsafe token: %s\n", cask_token)
		return false
	}
	metadata_token := cask_token
	if require_artifact_cleanup {
		metadata_token = cask_removal_metadata_token(recorded_tap, cask_token)
		if !installer.cask_token_safe(metadata_token) {
			fmt.printf("ubrew: refusing to uninstall cask with unsafe recorded tap: %s\n", recorded_tap)
			return false
		}
	}
	// Installed dir may be basename or flattened form of a qualified
	// token. A caller-selected directory is retained as-is, never
	// re-derived from the metadata token.
	removal_basename := cask_token
	// Provenance discovered from the selected directory below can
	// upgrade a by-token removal to require established artifact
	// cleanup; parameters are immutable, so shadow them.
	installed_name := installed_name
	recorded_tap := recorded_tap
	recorded_token := expected_recorded_token
	require_artifact_cleanup := require_artifact_cleanup
	expected_recorded_tap := expected_recorded_tap
	expected_recorded_token := expected_recorded_token
	caskroom_cask_dir: string
	if installed_name != "" {
		caskroom_cask_dir = fmt.tprintf("%s/%s", installer.CASKROOM_DIR, installed_name)
		if !cask_dir_is_installed(caskroom_cask_dir, installed_name) {
			fmt.printf("ubrew: '%s' is not installed\n", installed_name)
			return false
		}
	} else {
		caskroom_cask_dir = cask_entry_installed_dir(installer.CASKROOM_DIR, cask_token)
		if len(caskroom_cask_dir) == 0 {
			// A qualified candidate with an unreadable receipt is
			// refused selection, not absent: reporting "not
			// installed" (or success under --force) would hide an
			// unidentifiable directory that may be another tap's
			// cask. Name it and refuse; uninstalling the bare
			// directory name remains available.
			if unreadable_dir := cask_entry_unreadable_candidate(installer.CASKROOM_DIR, cask_token); unreadable_dir != "" {
				fmt.printf("ubrew: cannot identify installed cask at %s: its install receipt is unreadable; leaving it in place (uninstall the bare directory name to remove it)\n", unreadable_dir)
				return false
			}
			if !force {
				fmt.printf("ubrew: '%s' is not installed\n", cask_token)
				return false
			}
			return true
		}
	}

	// Fingerprint baseline before the receipt capture below:
	// a replacement landing between the receipt read and a
	// later baseline would supply both, passing every
	// under-lock check against itself. Captured first, the
	// receipt read then either matches the baseline's
	// directory or the recheck after the capture refuses.
	installed_fingerprint := cask_installed_fingerprint(caskroom_cask_dir)

	// Qualified plain uninstall: selection checked the
	// directory's provenance against the requested token, but
	// returned only a path. A successor from another source
	// landing after selection and before fingerprinting would
	// otherwise supply both the fingerprint baseline and the
	// removal metadata, and pass every under-lock check
	// against itself. Capture the selected identity now:
	// known provenance must still match the requested token,
	// and it becomes the expected provenance revalidated
	// before metadata resolution and again under the lock.
	if installed_name == "" && strings.contains(cask_token, "/") &&
	   expected_recorded_tap == "" && expected_recorded_token == "" {
		sel_tap, sel_token, sel_state := cask_receipt_source(caskroom_cask_dir)
		if sel_state == .Recorded && (sel_tap != "" || sel_token != "") {
			sel_name := caskroom_cask_dir
			if idx := strings.last_index_byte(sel_name, '/'); idx >= 0 {
				sel_name = sel_name[idx + 1:]
			}
			if !cask_installed_form_provenance_matches(cask_token, sel_name, caskroom_cask_dir) {
				fmt.printf("ubrew: installed cask %s changed since it was selected; leaving it in place\n", cask_token)
				return false
			}
			expected_recorded_tap = sel_tap
			expected_recorded_token = sel_token
		}
	}

	if cask_installed_fingerprint(caskroom_cask_dir) != installed_fingerprint {
		fmt.printf("ubrew: installed cask %s changed since it was selected; leaving it in place\n", cask_token)
		return false
	}
	if expected_fingerprint != "" && installed_fingerprint != expected_fingerprint {
		fmt.printf("ubrew: installed cask %s changed since it was selected; leaving it in place\n", cask_token)
		return false
	}
	// The caller's recorded provenance predates the fingerprint
	// baseline above: a replacement that landed between the
	// caller's receipt read and this baseline is invisible to the
	// fingerprint comparison under the lock, so compare the
	// current receipt against the provenance the metadata plan
	// below is made from before fetching anything.
	if !cask_dir_expected_provenance_matches(caskroom_cask_dir, expected_recorded_tap, expected_recorded_token, removal_basename) {
		fmt.printf("ubrew: installed cask %s changed since its provenance was recorded; leaving it in place\n", cask_token)
		return false
	}

	// An unreadable receipt makes the installed cask
	// unidentifiable: fetching metadata by the requested token
	// could remove a different cask's artifacts. A replacement
	// (conflicting-cask removal, forced reinstall, upgrade)
	// refuses and leaves it in place, --force included. A plain
	// uninstall of the exact directory may still recover by
	// removing that directory alone, with the usual warning that
	// external artifacts may remain, so a corrupt receipt does
	// not strand the install forever.
	if _, _, receipt_state := cask_receipt_source(caskroom_cask_dir); receipt_state == .Unreadable {
		if !allow_unavailable_metadata_recovery {
			fmt.printf("ubrew: cannot identify installed cask %s: its install receipt is unreadable; leaving it in place\n", caskroom_cask_dir)
			return false
		}
		cleanup_name := installed_name
		if cleanup_name == "" {
			cleanup_name = caskroom_cask_dir
			if idx := strings.last_index_byte(cleanup_name, '/'); idx >= 0 {
				cleanup_name = cleanup_name[idx + 1:]
			}
		}
		fmt.printf("Warning: install receipt for %s is unreadable; removing its Caskroom directory only\n", cask_token)
		return remove_cask_directory_only(caskroom_cask_dir, cleanup_name, cask_token, installed_fingerprint, expected_fingerprint, expected_recorded_tap, expected_recorded_token, removal_basename, lock_held)
	}

	if !require_artifact_cleanup {
		// Resolve metadata from the selected directory's recorded
		// provenance, not the requested token (see
		// cask_installed_removal_metadata): the requested qualified
		// token can name a different cask than the one installed in
		// the selected directory. Known provenance requires
		// established artifact cleanup when metadata resolves,
		// exactly like a conflicting-cask replacement; only a
		// plain uninstall may fall back to directory-only
		// recovery when it cannot be fetched at all. Unknown
		// provenance keeps the requested token and that fallback.
		receipt_tap, receipt_token, _ := cask_receipt_source(caskroom_cask_dir)
		planned_token, planned_basename, known := cask_installed_removal_metadata(cask_token, receipt_tap, receipt_token)
		if !installer.cask_token_safe(planned_token) {
			fmt.printf("ubrew: refusing to uninstall cask with unsafe recorded provenance: %s\n", planned_token)
			return false
		}
		metadata_token = planned_token
		removal_basename = planned_basename
		if known {
			recorded_tap = receipt_tap
			recorded_token = receipt_token
			require_artifact_cleanup = true
			if installed_name == "" {
				installed_name = caskroom_cask_dir
				if idx := strings.last_index_byte(installed_name, '/'); idx >= 0 {
					installed_name = installed_name[idx + 1:]
				}
			}
		}
	}

	// The removal lock descriptor lives at function scope: a defer
	// inside the `if !lock_held` acquisition blocks below would run
	// when that block ends, releasing the lock before the
	// fingerprint/provenance revalidation and the removal itself,
	// so a concurrent install could replace the directory in
	// between. -1 means this call acquired nothing (lock_held: the
	// caller's descriptor stays open and untouched).
	removal_lock_fd: posix.FD = -1
	defer if removal_lock_fd != -1 {
		posix.close(removal_lock_fd)
	}

	fmt.printf("==> Resolving cask metadata for: %s\n", metadata_token)
	// Registry provenance resolves from the registry directly:
	// fetch_cask prefers a trusted Ruby tap for a three-part
	// token, whose artifact list is not the installed cask's.
	_, recorded_registry := cask_registry_provenance(recorded_tap)
	legacy_registry := false
	if !recorded_registry {
		if idx := strings.last_index_byte(recorded_token, '/'); idx > 0 &&
		   strings.equal_fold(recorded_token[:idx], recorded_tap) {
			legacy_registry = true
		}
	}
	c: cask.Cask
	err: json.Error
	if recorded_registry || legacy_registry {
		c, err = api.fetch_cask_registry(metadata_token)
	} else {
		c, err = api.fetch_cask(metadata_token)
	}
	if err != nil {
		if cask_metadata_unavailable_action(require_artifact_cleanup, allow_unavailable_metadata_recovery) == .Refuse {
			fmt.printf("ubrew: could not resolve metadata for installed cask %s from %s; leaving it in place\n", installed_name, recorded_tap)
			return false
		}
		// Metadata-unavailable recovery (plain uninstall, or
		// unknown provenance): remove the Caskroom directory
		// alone, with a warning. Never another cask's artifact
		// list: this branch runs only when no metadata could
		// be fetched, not when fetched metadata mismatches
		// (refused below).
		cleanup_name := installed_name
		if cleanup_name == "" {
			cleanup_name = caskroom_cask_dir
			if idx := strings.last_index_byte(cleanup_name, '/'); idx >= 0 {
				cleanup_name = cleanup_name[idx + 1:]
			}
		}
		return remove_cask_directory_only(caskroom_cask_dir, cleanup_name, cask_token, installed_fingerprint, expected_fingerprint, expected_recorded_tap, expected_recorded_token, removal_basename, lock_held)
	}
	defer api.destroy_cask(c)
	if require_artifact_cleanup &&
	   !cask_removal_metadata_matches(recorded_tap, recorded_token, c.tap, c.token, removal_basename, installed_name) {
		fmt.printf("ubrew: metadata for %s resolved to %s from %s, not the installed cask from %s; leaving it in place\n", metadata_token, c.token, c.tap, recorded_tap)
		return false
	}
	cleanup_name := installed_name
	if cleanup_name == "" {
		cleanup_name = caskroom_cask_dir
		if idx := strings.last_index_byte(cleanup_name, '/'); idx >= 0 {
			cleanup_name = cleanup_name[idx + 1:]
		}
	}
	// The artifact list above was fetched before the cask lock: a
	// concurrent replacement of the same token must not be removed
	// with the previous install's artifacts. Revalidate the
	// installed receipt/entries under the lock, then remove through
	// the locked entry point — installer.remove_cask would take and
	// close its own descriptor, and closing any descriptor for the
	// lock file releases this process's fcntl lock.
	if !lock_held {
		lock_fd, lock_ok := installer.acquire_cask_lock(cleanup_name)
		if !lock_ok {
			fmt.printf("ubrew: could not acquire install lock for cask %s; leaving it in place\n", c.token)
			return false
		}
		removal_lock_fd = lock_fd
	}
	// Revalidate the caller's recorded provenance under the lock
	// as well as the fingerprint: the artifact list was fetched
	// for that provenance, so a directory whose receipt no longer
	// matches it must not be removed with that list.
	if !cask_dir_expected_provenance_matches(caskroom_cask_dir, expected_recorded_tap, expected_recorded_token, removal_basename) {
		fmt.printf("ubrew: installed cask %s changed during removal; leaving it in place\n", cleanup_name)
		return false
	}
	current_fingerprint := cask_installed_fingerprint(caskroom_cask_dir)
	if current_fingerprint != installed_fingerprint ||
	   (expected_fingerprint != "" && current_fingerprint != expected_fingerprint) {
		fmt.printf("ubrew: installed cask %s changed during removal; leaving it in place\n", cleanup_name)
		return false
	}
	return installer.remove_cask_locked(c, cleanup_name)
}

// deferred_payload_history_only reports whether a deferred
// payload owes nothing but history: the attempt's keg work is
// complete (not mutated, no retained target) and only its
// Install/Uninstall event(s) are unsettled.
@(private)
deferred_payload_history_only :: proc(payload: Deferred_Recovery_Payload) -> bool {
    return !payload.attempt_mutated && !payload.target_retained &&
        !payload.removal_in_progress &&
        (payload.history_install_pending || payload.history_uninstall_pending)
}

// deferred_history_only reports whether every deferred record for
// name is a history-only obligation with no surviving attempt
// markers, so a consume failure can only be the pending history
// not settling (history file un-lockable/unreadable/unwritable, or
// the retained report unreadable) — keg recovery itself is
// complete and nothing would repair links or restore a keg over
// a removal. Any doubt (unreadable payload, mutated/retained
// attempt, surviving marker, scan failure, no records at all)
// returns false and the caller keeps refusing removal. Caller
// must hold the formula lock.
@(private)
deferred_history_only :: proc(name: string) -> bool {
    if len(name) == 0 {
        return false
    }
    candidate_paths, scan_ok := deferred_recovery_candidate_paths(installer.UBREW_ROOT, name)
    if !scan_ok {
        return false
    }
    supplement_paths, _, supplement_scan_ok := deferred_supplement_paths(installer.UBREW_ROOT, name)
    if !supplement_scan_ok {
        return false
    }
    // Records proven to belong to the colliding other formula
    // (legacy flattened key) are not this formula's obligations:
    // skip them; at least one own record must remain.
    own_records := 0
    for path in candidate_paths {
        payload, ok, _, foreign_record := load_deferred_recovery_ex(path, name)
        if foreign_record {
            continue
        }
        if !ok {
            return false
        }
        own_records += 1
        history_only := deferred_payload_history_only(payload)
        pid := posix.pid_t(payload.pid)
        destroy_deferred_recovery_payload(&payload)
        if !history_only {
            return false
        }
        if owned, unknown := deferred_recovery_markers_owned(name, pid); owned || unknown {
            return false
        }
    }
    for path in supplement_paths {
        payload, ok, _, foreign_record := load_deferred_recovery_ex(path, name)
        if foreign_record {
            continue
        }
        if !ok {
            return false
        }
        own_records += 1
        history_only := deferred_payload_history_only(payload)
        pid := posix.pid_t(payload.pid)
        destroy_deferred_recovery_payload(&payload)
        if !history_only {
            return false
        }
        if owned, unknown := deferred_recovery_markers_owned(name, pid); owned || unknown {
            return false
        }
    }
    return own_records > 0
}

// queue_removal_history_obligation durably queues this removal's
// Uninstall behind an earlier attempt's unsettled Install: the
// supplement record is consumed only after the main payloads, so
// the Install settles first and history stays in operation order
// even though the keg is removed while history is unwritable.
// It is published BEFORE the keg deletion, marked removal_pending:
// publishing after deletion meant a publication failure or a
// process stop in between left replay able to record the earlier
// Install with no Uninstall, and the deleted keg could no longer
// supply the version/ownership to reconstruct it. Returns the
// record path (context.allocator-owned) so the caller can clear
// removal_pending once deletion completes.
@(private)
queue_removal_history_obligation :: proc(name, version: string) -> (string, bool) {
    return persist_deferred_supplement_path(installer.UBREW_ROOT, Deferred_Recovery_Payload{
        pid = i64(os.get_pid()),
        name = name,
        version = version,
        attempt_mutated = false,
        history_uninstall_pending = true,
        removed_version = version,
        removed_ubrew_owned = true,
        standalone_history_obligation = true,
        removal_pending = true,
        history_event_id = new_history_event_id(name),
    })
}

// pending_removal_obligation finds an earlier removal attempt's
// still-unfinished obligation for name/version (published before
// a deletion that then failed or was interrupted), so a retry
// reuses that record instead of queueing a second Uninstall for
// the same removal. An empty version matches any: the keg facts
// are already gone, so no new obligation could be queued anyway.
// Caller must hold the formula lock. Path is
// context.allocator-owned.
@(private)
pending_removal_obligation :: proc(name, version: string) -> (string, bool) {
    supplements, read_failed := load_deferred_supplements(installer.UBREW_ROOT, name, 0)
    defer destroy_deferred_supplements(&supplements)
    if read_failed {
        return "", false
    }
    for supplement in supplements {
        payload := supplement.payload
        if payload.removal_pending && deferred_supplement_standalone_obligation(payload) &&
           (len(version) == 0 || payload.version == version) {
            return strings.clone(supplement.path, context.allocator), true
        }
    }
    return "", false
}

// complete_removal_obligation clears removal_pending on the
// record at path after its keg deletion completed, marking the
// history as owed for a finished removal. Best-effort: consume
// also treats confirmed absence of the formula directory as
// completion, so a failed clear does not strand the obligation.
@(private)
complete_removal_obligation :: proc(path, name: string) {
    payload, ok, _ := load_deferred_recovery(path, name)
    if !ok {
        return
    }
    defer destroy_deferred_recovery_payload(&payload)
    payload.removal_pending = false
    _ = persist_payload_to_path(path, payload)
}

// remove_formula removes a formula under its install lock, first
// consuming any deferred recovery / pending-history obligation for
// it. A supervised install that completed while its parent had
// not yet recorded history (batch still running, or supervisor
// dead) leaves that obligation in the child's payload; recording
// the Install/Upgrade (and any forced-removal Uninstall) here,
// before this removal's own Uninstall, keeps history in operation
// order — otherwise the parent's later batch-end append would
// land after this Uninstall and display as the newest event for
// a keg that is already gone. Consume failure refuses the
// removal when keg recovery is incomplete, but a history-only
// failure (keg recovery complete, the previous install's history
// merely unwritable) must not keep software the operator wants
// gone in service: the keg is removed and this removal's
// Uninstall is queued behind the pending Install instead of
// being recorded around it. Holding the lock also serializes
// removal against a still-running install child, which
// previously raced it lock-free. Callers already holding the
// lock (the install kernel) use remove_formula_locked directly.
remove_formula :: proc(name: string, missing_ok: bool, record_history := true) -> bool {
    if !package_name_safe(name) {
        fmt.printf("ubrew: refusing to remove unsafe formula name: %s\n", name)
        return false
    }
    lock_fd, lock_ok := acquire_formula_lock(name)
    if !lock_ok {
        fmt.eprintf("Error: could not acquire install lock for %s; leaving it in place\n", name)
        return false
    }
    defer posix.close(lock_fd)
    if !consume_deferred_recovery(name) {
        // Judge history-only on the state consume left behind,
        // not a pre-consumption snapshot: consume may have
        // finished keg recovery and retained the payload as
        // history-only, in which case removal proceeds and the
        // durable queue settles history behind it.
        if !deferred_history_only(name) {
            fmt.eprintf("Error: deferred recovery for %s could not complete; leaving it in place\n", name)
            return false
        }
        fmt.eprintf("Warning: pending install history for %s could not be recorded yet; removing the keg and queueing its Uninstall behind it\n", name)
        // Capture the removal facts remove_formula_locked would
        // record, under the lock, before the keg disappears.
        ver := ""
        ubrew_owned := false
        if keg_path, ok := exec_formula_latest_keg(name); ok {
            ubrew_owned = is_ubrew_owned(keg_path)
            if idx := strings.last_index(keg_path, "/"); idx >= 0 {
                ver = strings.clone(keg_path[idx+1:], context.temp_allocator)
            }
        }
        // Publish the Uninstall obligation before deleting the
        // keg (see queue_removal_history_obligation), reusing an
        // interrupted earlier attempt's record when one exists.
        // If publication fails, refuse the deletion: removing
        // first would destroy the facts needed to reconstruct
        // the obligation, and replay could then record the
        // pending Install with no matching Uninstall.
        obligation_path := ""
        if record_history && ubrew_owned && len(ver) > 0 {
            if existing, found := pending_removal_obligation(name, ver); found {
                obligation_path = existing
            } else if path, queued := queue_removal_history_obligation(name, ver); queued {
                obligation_path = path
            } else {
                fmt.eprintf("Error: could not queue removal history for %s %s; leaving it in place\n", name, ver)
                return false
            }
        } else if record_history {
            // No facts to queue a new obligation from, but an
            // interrupted attempt's record may still be owed its
            // completion clear below.
            if existing, found := pending_removal_obligation(name, ver); found {
                obligation_path = existing
            }
        }
        defer if len(obligation_path) > 0 {
            delete(obligation_path, context.allocator)
        }
        if !remove_formula_locked(name, missing_ok, false) {
            // Deletion unfinished: the obligation stays
            // removal_pending, so consume will not settle its
            // Uninstall while the keg remains, and a retry
            // reuses the same record.
            return false
        }
        if len(obligation_path) > 0 {
            complete_removal_obligation(obligation_path, name)
        }
        return true
    }
    return remove_formula_locked(name, missing_ok, record_history)
}

@(private)
remove_formula_locked :: proc(name: string, missing_ok: bool, record_history := true) -> bool {
    if !package_name_safe(name) {
        fmt.printf("ubrew: refusing to remove unsafe formula name: %s\n", name)
        return false
    }

    formula_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
    if !os.is_dir(formula_dir) {
        if !missing_ok {
            fmt.printf("ubrew: '%s' is not installed\n", name)
        }
        return missing_ok
    }

    // Cellar is shared with Homebrew, so we don't gate on ubrew history —
    // any keg (ubrew or Homebrew) is fair game. We still record the
    // uninstall to ubrew history below IF the package was previously
    // tracked by ubrew.
    ubrew_owns := false

    ver := "unknown"
    if keg_path, ok := exec_formula_latest_keg(name); ok {
        ubrew_owns = is_ubrew_owned(keg_path)
        if idx := strings.last_index(keg_path, "/"); idx >= 0 {
            ver = strings.clone(keg_path[idx+1:], context.temp_allocator)
        }
    }

    fmt.printf("Uninstalling %s\n", name)

    removed_links, bins_complete := unlink_formula_bins(name)
    // brew-parity: drop the shared prefix's links and the linked-keg
    // record so brew's state stays consistent with the removed keg.
    // Iterate every version dir — not just the latest — so no stale
    // links leak if the rack has multiple versions.
    // Incomplete link cleanup (an owned link the claimed-removal
    // helper refused or could not remove, an unenumerable rack)
    // retains the keg and reports failure: deleting the keg
    // beneath a surviving owned link would leave it dangling
    // with no retry evidence, and reporting success would hide
    // that. A retry after access is restored finishes the job.
    link_cleanup_complete := bins_complete
    formula_marker := fmt.tprintf("%s/%s/", installer.CELLAR_DIR, name)
    if v_infos, v_err := os.read_directory_by_path(formula_dir, -1, context.allocator); v_err == nil {
        defer os.file_info_slice_delete(v_infos, context.allocator)
        for v_info in v_infos {
            if v_info.type == .Directory && is_version_dir(v_info.name) {
                unlinked, unlink_failed := 0, 0
                installer.unlink_keg_files(v_info.fullpath, installer.HOMEBREW_PREFIX, formula_marker, false, &unlinked, &unlink_failed)
                removed_links += unlinked
                if unlink_failed > 0 {
                    fmt.printf("ubrew: warning: %d file(s) failed to unlink for %s/%s in shared prefix\n", unlink_failed, name, v_info.name)
                    link_cleanup_complete = false
                }
                if installer.PREFIX != installer.HOMEBREW_PREFIX {
                    unlinked, unlink_failed = 0, 0
                    installer.unlink_keg_files(v_info.fullpath, installer.PREFIX, formula_marker, false, &unlinked, &unlink_failed)
                    removed_links += unlinked
                    if unlink_failed > 0 {
                        fmt.printf("ubrew: warning: %d file(s) failed to unlink for %s/%s in ubrew prefix\n", unlink_failed, name, v_info.name)
                        link_cleanup_complete = false
                    }
                }
            }
        }
    } else if v_err != .Not_Exist {
        fmt.printf("ubrew: warning: could not enumerate %s for link cleanup: %v\n", formula_dir, v_err)
        link_cleanup_complete = false
    }
    if !link_cleanup_complete {
        fmt.eprintf("Error: link cleanup for %s incomplete; leaving the keg in place for retry\n", name)
        return false
    }
    if !unlink_formula_opt_links(name) {
        fmt.eprintf("Error: opt link cleanup for %s incomplete; leaving the keg in place for retry\n", name)
        return false
    }
    installer.remove_linked_keg_record(name)
    if err := os.remove_all(formula_dir); err != nil {
        fmt.printf("ubrew: failed to remove %s: %v\n", name, err)
        return false
    }

    if ubrew_owns && record_history {
        writer: History_Writer
        if !history_writer_submit(&writer, History_Op{kind = .Uninstall, name = name, version = ver}) {
            // Removal completed; name the lost event instead of
            // discarding the failure. The return value still
            // reports the removal, which kernel callers rely on.
            fmt.eprintf("Warning: history event not recorded for %s %s; the removal itself completed\n", name, ver)
        }
    }

    fmt.printf("==> Removed %s", name)
    if removed_links > 0 {
        fmt.printf(" (%d link(s))", removed_links)
    }
    fmt.println()
    return true
}

Install_Kernel_Result :: enum {
	Success,
	NoOp,
	Failed,
}

// Install a formula without re-fetching metadata or recording history.
// Returns Success on actual install, NoOp if already installed (no --force),
// Failed on error.  Callers should only record history on Success.
strip_revision :: proc(v: string) -> string {
    if idx := strings.last_index(v, "_"); idx >= 0 {
        suffix := v[idx+1:]
        is_num := len(suffix) > 0
        for c in suffix { if c < '0' || c > '9' { is_num = false; break } }
        if is_num { return v[:idx] }
    }
    return v
}

is_compatible_version_installed :: proc(name, version: string) -> bool {
    // If a specific revision is requested (e.g. 1.11.1_4), require an exact match.
    // Only unrevisioned requests (e.g. 1.11.1) accept installed revision kegs (e.g. 1.11.1_4).
    if strip_revision(version) != version {
        return false
    }
    cellar := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
    infos, err := os.read_directory_by_path(cellar, -1, context.allocator)
    if err != nil { return false }
    defer os.file_info_slice_delete(infos, context.allocator)
    for info in infos {
        if info.type != .Directory || !is_version_dir(info.name) { continue }
        if strip_revision(info.name) == version { return true }
    }
    return false
}

// Kernel_Marker_Ownership is the error-bearing result of inspecting an
// ownership marker: only .Foreign (readable, another attempt's PID) and
// .Absent (confirmed Not_Exist) prove the marker is not this attempt's.
// .Unknown (marker exists but cannot be read) must never fold into
// "not owned": skipping cleanup on it while reporting completion lets
// the caller drop the marker and recovery evidence, and a retained
// incomplete keg then passes the next already-installed check.
@(private)
Kernel_Marker_Ownership :: enum {
    Owned,
    Foreign,
    Absent,
    Unknown,
}

@(private)
kernel_marker_ownership :: proc(marker_path, expected_pid: string) -> Kernel_Marker_Ownership {
    data, rerr := os.read_entire_file(marker_path, context.allocator)
    if rerr != nil {
        if rerr == .Not_Exist {
            return .Absent
        }
        return .Unknown
    }
    defer delete(data, context.allocator)
    if installer.marker_owner_pid(string(data)) == expected_pid {
        return .Owned
    }
    return .Foreign
}

// persist_standalone_recovery queues deferred recovery for this
// process's own attempt (standalone callers have no parent supervisor):
// an unrestored parked backup or pending marker cleanup must survive
// process exit so the next install's consume_deferred_recovery retries
// it under the formula lock with this PID as marker owner.
//
// result_file is the supervised child's report reference, carried
// from the pre-mutation payload on: if the child writes its commit
// report and dies before removing the payload, and the parent
// cannot take the formula lock to merge its stronger evidence
// (no-replace queueing preserves this payload), the later consumer
// re-reads the report from this reference instead of deleting a
// completed fresh keg on target_committed=false. target_committed
// is set only by the successful-commit update below; pre-mutation
// and failed-attempt payloads keep it false.
@(private)
persist_standalone_recovery :: proc(name, version, old_version: string, force: bool, snap: Keg_Repair_Snapshots, target_committed := false, result_file := "", target_retained := false, history_install_pending := false, history_uninstall_pending := false, attempt_mutated := true, removed_version := "", removed_ubrew_owned := false, history_event_id := "", removal_in_progress := false, removed_prior := false) -> bool {
    return persist_deferred_recovery(installer.UBREW_ROOT, Deferred_Recovery_Payload{
        pid = i64(os.get_pid()),
        name = name,
        version = version,
        old_version = old_version,
        force = force,
        attempt_mutated = attempt_mutated,
        snapshot_name = snap.name,
        snapshot_failed_version = snap.failed_version,
        snapshot_old_linked_version = snap.old_linked_version,
        snapshot_old_prefix_opt = snap.old_prefix_opt_target,
        snapshot_old_hb_opt = snap.old_hb_opt_target,
        snapshot_old_version = snap.old_version,
        target_committed = target_committed,
        target_retained = target_retained,
        removal_in_progress = removal_in_progress,
        snapshot_inspection_failed = snap.inspection_failed,
        snapshot_selection_generation = snap.selection_generation,
        result_file = result_file,
        history_install_pending = history_install_pending,
        history_uninstall_pending = history_uninstall_pending,
        removed_version = removed_version,
        removed_ubrew_owned = removed_ubrew_owned,
        removed_prior = removed_prior,
        history_event_id = history_event_id,
        // The report temp file belongs to the supervising parent,
        // which has not read it yet when this payload is written:
        // a competing recovery consumer must not delete it.
        report_parent_pending = len(result_file) > 0,
    })
}

// retire_standalone_recovery ends a clean attempt's payload.
// Attempts whose history nobody else records (no caller report)
// delete it. Every other attempt — a supervised child
// (--no-history, parent records at batch end) and an in-process
// caller that records after the kernel returns (standalone /
// parallel DAG) — rewrites it as a history-only obligation:
// attempt_mutated=false so consume does not replay the repair
// snapshot over a later selection change, pending flags and
// removal facts carried durably, retained until the recorder
// acknowledges by consuming under the formula lock or a later
// consume/uninstall settles it. Retaining it for in-process
// callers too is what preserves history order across the
// formula-lock boundary: the kernel suppresses its own removal
// history write, so without an obligation a competing install
// could take the lock, record its Install, and only then would
// this attempt's earlier Uninstall land after it. With the
// obligation, whoever takes the lock next drains this attempt's
// events first. It also keeps a supervised completion
// discoverable for replay when the supervisor dies (SIGKILL)
// before its batch-end history loop. If the rewrite fails, the
// earlier both-pending payload stays (rep.history_obligation_
// retained already set by that persist): submit_pending_
// deferred_history gates Install on commitment evidence, so
// retaining it cannot record a spurious Install.
// surface_history_failure is set by in-process recorders, whose
// caller must learn the obligation could not be retained;
// supervised children leave it false because the parent ack /
// replay still settles from the surviving payload and report.
@(private)
retire_standalone_recovery :: proc(name, version, old_version: string, force: bool, snap: Keg_Repair_Snapshots, rep: ^Install_Kernel_Report, retain_obligation, target_committed, install_pending: bool, surface_history_failure := false, parked_cleanup_pending := false) -> bool {
    // parked_cleanup_pending retains the payload even when no
    // history obligation is owed: a parked old keg whose removal
    // (or restoration) failed after the new keg committed must
    // stay reachable by consume_deferred_recovery, which retries
    // it from the surviving marker, instead of stranding hidden
    // once the recorder acknowledges the history. It invents no
    // history flags of its own.
    if !retain_obligation && !parked_cleanup_pending {
        remove_deferred_recovery_file(installer.UBREW_ROOT, name, posix.pid_t(os.get_pid()))
        return true
    }
    removed_version := rep.removed_version if rep.removed_existing else ""
    if persist_standalone_recovery(name, version, old_version, force, snap,
        target_committed = target_committed, result_file = rep.result_file, history_event_id = rep.history_event_id,
        history_install_pending = install_pending, history_uninstall_pending = retain_obligation,
        attempt_mutated = false, removed_version = removed_version,
        removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
        rep.history_obligation_retained = true
        return true
    }
    fmt.eprintf("Warning: could not persist pending-history obligation for %s; retaining recovery payload for replay\n", name)
    if surface_history_failure && !rep.history_obligation_retained {
        rep.history_failed = true
    }
    return false
}

// ack_kernel_history_obligation settles the pending-history
// obligation the kernel retained for an in-process caller:
// consume under the formula lock records this attempt's
// Uninstall/Install exactly once and retires the payload, in
// operation order against any competitor that took the lock
// first (that competitor's own consume already drained it, and
// this ack is then a no-op). handled is false when no obligation
// was retained (payload persist failed): the caller falls back
// to direct submission. Qualified names drain like bare ones.
// settled is false when the obligation could not settle (lock
// or history failure); the payload is retained for the next
// lock holder to drain, and the caller must not submit around
// it or the events would land out of order / twice.
@(private)
ack_kernel_history_obligation :: proc(name: string, rep: ^Install_Kernel_Report) -> (handled, settled: bool) {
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

// cleanup_kernel_failed_attempt removes a failed attempt's target keg.
// It deliberately does NOT repair prefix links: when the target is
// retained, the caller must first persist target_retained evidence,
// and only then restore the previous selection — repair onto a
// retained same-version keg restores its linked record and opt links,
// and if the payload write afterwards failed, the surviving
// pre-mutation payload (target_retained=false) would let recovery
// accept the failed keg as committed. If that evidence cannot be
// persisted, the caller skips repair entirely (fail-closed).
// complete is false when the target keg could not be removed: the
// caller must persist deferred recovery before the ownership marker
// is dropped, and retain the marker while target_retained so the next
// install's consume_deferred_recovery can prove ownership, retry the
// removal, and block the already-installed check meanwhile. Dropping
// the marker after a failed removal would strand an incomplete keg
// that the next non-forced install accepts as completed.
@(private)
cleanup_kernel_failed_attempt :: proc(
    f: formula.Formula,
    target_marker, expected_pid: string,
) -> (bool, bool) {
    complete := true
    target_retained := false
    if len(target_marker) > 0 {
        // Error-bearing inspections throughout: an unreadable marker or
        // an uninspectable target is inconclusive, not absence. Only
        // confirmed foreign ownership, a confirmed-absent marker, or a
        // confirmed-absent target may skip removal successfully;
        // anything else retains the keg and marker and reports
        // incomplete so the caller persists deferred recovery instead
        // of dropping the evidence (a retained incomplete keg would
        // otherwise pass the next already-installed check).
        switch kernel_marker_ownership(target_marker, expected_pid) {
        case .Owned:
            target_path := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, f.version)
            switch inspect_dir(target_path) {
            case .Directory:
                if !installer.cleanup_failed_keg_links(target_path, f.name, f.version) {
                    // Owned links survive: retain keg and marker so
                    // deferred recovery retries cleanup; deleting the keg
                    // would strand dangling links and let the parked
                    // backup restore under a broken selection.
                    fmt.eprintf("Warning: link cleanup incomplete for %s %s; retaining keg for recovery\n", f.name, f.version)
                    complete = false
                    target_retained = true
                } else if err := os.remove_all(target_path); err != nil {
                    fmt.eprintf("Warning: failed to remove incomplete keg %s: %v\n", target_path, err)
                    complete = false
                    target_retained = true
                }
            case .Absent:
                // Confirmed gone; nothing to remove.
            case .Unknown:
                fmt.eprintf("Warning: could not inspect incomplete keg %s; retaining keg and marker for recovery\n", target_path)
                complete = false
                target_retained = true
            }
        case .Unknown:
            fmt.eprintf("Warning: could not read ownership marker %s; retaining keg and marker for recovery\n", target_marker)
            complete = false
            target_retained = true
        case .Foreign, .Absent:
            // Confirmed not this attempt's keg; skip removal.
        }
    }
    if f.version != "" && !strings.contains(f.name, "/") {
        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
        if !installer.cleanup_bottle_stages(cellar_dir, f.version, expected_pid) {
            // Stage cleanup incomplete: report incomplete so
            // the caller persists deferred recovery carrying
            // this version and PID, and consume retries the
            // stage removal (recover_marker_owned_kegs) instead
            // of a clean rollback retiring the only record of
            // the stranded stage. The target keg itself is not
            // retained by this alone.
            complete = false
        }
    }
    return complete, target_retained
}

// cleanup_source_old_kegs removes every other version keg in the rack after a
// successful forced source install, unlinking everything that still points at
// those old kegs first. Returns the version-specific removal evidence for
// history: the prior version when it was among those removed (it decides
// Install vs Upgrade), else the first old keg removed, plus that keg's
// pre-deletion ownership. ("", false) when nothing was removed — in
// particular when the prior keg's cleanup failed and it was retained while
// an older keg was removed, the returned version is the older one, never
// the retained prior.
@(private)
cleanup_source_old_kegs :: proc(name, keep_version, prior_version: string) -> (removed_version: string, removed_owned: bool) {
    cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, name)
    infos, rerr := os.read_directory_by_path(cellar_dir, -1, context.allocator)
    if rerr != nil {
        return "", false
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    for info in infos {
        if info.type != .Directory || !is_version_dir(info.name) || info.name == keep_version {
            continue
        }
        // Construct the cleanup path from the configured Cellar spelling:
        // info.fullpath may carry the canonical spelling (symlinked
        // Cellar prefix), and an old-only link targeting the configured
        // spelling would then fail unlink_keg_files' target comparison
        // and dangle after deletion. link_targets_keg also matches the
        // canonical spelling, so both link forms are removed. Deletion
        // below keeps info.fullpath.
        if !installer.cleanup_failed_keg_links(fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, name, info.name), name, info.name) {
            // Owned links survive: keep the old keg they point at
            // rather than leaving them dangling; a later forced
            // install retries the cleanup.
            fmt.eprintf("Warning: link cleanup incomplete for old keg %s %s; retaining it\n", name, info.name)
            continue
        }
        owned := is_ubrew_owned(info.fullpath)
        if err := os.remove_all(info.fullpath); err != nil {
            fmt.eprintf("Warning: failed to remove old keg %s: %v\n", info.fullpath, err)
        } else if len(removed_version) == 0 ||
           (info.name == prior_version && removed_version != prior_version) {
            removed_version = strings.clone(info.name, context.temp_allocator)
            removed_owned = owned
        }
    }
    return removed_version, removed_owned
}

// Preserved_Tool is a relocation tool copied out of a keg that is
// about to be parked, with its directory prepended to PATH so
// execvp("patchelf") keeps resolving while the keg is parked.
Preserved_Tool :: struct {
    dir:        string,
    saved_path: string,
    had_path:   bool,
    active:     bool,
}

// preserve_patchelf_tool copies bin/patchelf from a keg in
// cellar_dir (not an internal backup/staging dir) into a fresh temp
// directory and prepends that directory to PATH. A forced patchelf
// version switch parks the old keg before install_bottle relocates
// the new one; when PATH resolves patchelf only through that keg
// (PREFIX/bin/patchelf dangling while parked, no relocated store
// entry), relocation's required patchelf probe would fail and the
// switch could never complete. Same-version replacement removes the
// keg outright before reinstalling (run_reinstall, the forced
// exact-target path), so those callers pass include_target=true to
// preserve the target version being replaced — it is the only keg
// that may hold a usable tool, and the replacement is not linked
// until after relocation. The copy keeps a usable tool available
// until relocation finishes; rollback semantics are unchanged (the
// parked keg is still restored on failure). ok=false only when a
// preservable tool exists but could not be preserved: the caller
// must abort before parking/removal rather than strand relocation
// without a tool. No preservable tool is ok (nothing to preserve; a
// system patchelf, if any, stays in charge).
preserve_patchelf_tool :: proc(cellar_dir, target_version, tmp_parent: string, include_target := false) -> (tool: Preserved_Tool, ok: bool) {
    infos, rerr := os.read_directory_by_path(cellar_dir, -1, context.allocator)
    if rerr != nil {
        return tool, true
    }
    defer os.file_info_slice_delete(infos, context.allocator)
    src := ""
    // Prefer the keg the caller is about to park/remove: the target
    // itself when replacing it, otherwise a non-target old keg. Any
    // other preservable keg is a fallback.
    for pass in 0..<2 {
        for info in infos {
            if info.type != .Directory ||
                strings.has_prefix(info.name, ".ubrew_bak_") ||
                strings.has_prefix(info.name, ".ubrew_stage_") {
                continue
            }
            preferred := (info.name == target_version) == include_target
            if pass == 0 && !preferred {
                continue
            }
            if pass == 1 && info.name == target_version && !include_target {
                continue
            }
            candidate := fmt.tprintf("%s/%s/bin/patchelf", cellar_dir, info.name)
            if os.is_file(candidate) {
                src = candidate
                break
            }
        }
        if len(src) > 0 {
            break
        }
    }
    if len(src) == 0 {
        return tool, true
    }
    data, derr := os.read_entire_file(src, context.allocator)
    if derr != nil {
        return tool, false
    }
    defer delete(data, context.allocator)
    // The copy must execute, so the caller places it under
    // UBREW_ROOT/cache/tmp (where the installed prefix binaries
    // already run from), not the system temp directory, which may
    // be mounted noexec. cache/tmp is outside the Cellar, so the
    // parking loop never moves it.
    if os.make_directory_all(tmp_parent, os.perm(0o755)) != nil && !os.is_dir(tmp_parent) {
        return tool, false
    }
    dir, merr := os.make_directory_temp(tmp_parent, "ubrew-patchelf-*", context.allocator)
    if merr != nil {
        return tool, false
    }
    dst := fmt.tprintf("%s/patchelf", dir)
    if werr := os.write_entire_file(dst, data); werr != nil {
        _ = os.remove_all(dir)
        delete(dir, context.allocator)
        return tool, false
    }
    _ = os.chmod(dst, os.perm(0o755))
    saved_path, had_path := os.lookup_env_alloc("PATH", context.allocator)
    new_path: string
    if had_path {
        // Preserve every element, including an explicitly empty
        // PATH's current-directory element (trailing colon).
        new_path = fmt.tprintf("%s:%s", dir, saved_path)
    } else {
        // Absent PATH means execvp's default search path; keep it
        // behind the preserved tool instead of dropping it.
        new_path = fmt.tprintf("%s:/bin:/usr/bin", dir)
    }
    if os.set_env("PATH", new_path) != nil {
        _ = os.remove_all(dir)
        delete(dir, context.allocator)
        if had_path {
            delete(saved_path, context.allocator)
        }
        return tool, false
    }
    return Preserved_Tool{dir = dir, saved_path = saved_path, had_path = had_path, active = true}, true
}

// restore_preserved_tool undoes preserve_patchelf_tool: PATH back to
// its saved value (or unset) and the temp copy removed.
restore_preserved_tool :: proc(tool: ^Preserved_Tool) {
    if !tool.active {
        return
    }
    if tool.had_path {
        _ = os.set_env("PATH", tool.saved_path)
        delete(tool.saved_path, context.allocator)
    } else {
        _ = os.unset_env("PATH")
    }
    _ = os.remove_all(tool.dir)
    delete(tool.dir, context.allocator)
    tool^ = {}
}

install_formula_kernel :: proc(f: formula.Formula, build_from_source: bool, force: bool, on_request: bool, record_history := true, report: ^Install_Kernel_Report = nil) -> Install_Kernel_Result {
    caller_report := report
    local_report: Install_Kernel_Report
    rep := report
    if rep == nil {
        rep = &local_report
    }
    // history_obligation: someone records this attempt's history
    // after the kernel releases the formula lock — the supervising
    // parent (--no-history) or the in-process caller that passed a
    // report (standalone / parallel DAG). The kernel suppresses
    // its own removal-history write for both, so both must leave
    // a durable pending-history obligation behind; otherwise a
    // competing install taking the lock next records its Install
    // before this attempt's earlier Uninstall is submitted.
    history_obligation := !record_history || caller_report != nil
    // Every obligated attempt carries a stable history identity:
    // an in-process attempt mints a unique one, a supervised
    // attempt derives the same identity its parent and any
    // deferred consumer derive from the result report. Persist
    // it on every payload write below, so the ack (and any later
    // retry) settles under it — never an empty ID, which
    // history.record cannot deduplicate — while the next
    // attempt for the same formula records distinct events.
    if history_obligation && len(rep.history_event_id) == 0 {
        if len(rep.result_file) > 0 {
            rep.history_event_id = deferred_history_event_id(f.name, posix.pid_t(os.get_pid()), rep.result_file)
        } else {
            rep.history_event_id = new_history_event_id(f.name)
        }
    }

    has_install_url := (!build_from_source && len(f.bottle_url) > 0) || len(f.source_url) > 0

    // Serialize installs of this formula across processes before taking any
    // snapshot: marker/backup/link ownership proofs below are only sound
    // while no other process can mutate the same rack concurrently.
    lock_fd, lock_ok := acquire_formula_lock(f.name)
    if !lock_ok {
        fmt.eprintf("Error: could not acquire install lock for %s\n", f.name)
        return .Failed
    }
    defer posix.close(lock_fd)

    // Consume any deferred recovery persisted by an earlier process
    // whose parent recovery was blocked on this lock, before taking
    // snapshots or the already-installed check: an incomplete target
    // keg left by that attempt must not read as a completed install,
    // and a parked backup must be restored before old_version is read.
    if !consume_deferred_recovery(f.name) {
        fmt.eprintf("Error: deferred recovery for %s could not remove an incomplete keg; refusing to install over it\n", f.name)
        return .Failed
    }

    old_version := snapshot_old_version(f.name, context.allocator)
    defer if len(old_version) > 0 {
        delete(old_version, context.allocator)
    }
    // History facts must describe the rack state protected by the lock:
    // a competitor may complete a keg while this process waits for it,
    // so any pre-lock snapshot the caller took can be stale by now.
    rep.prior_version = strings.clone(old_version, context.temp_allocator) if len(old_version) > 0 else ""
    rep.removed_ubrew_owned = len(old_version) > 0 &&
        is_ubrew_owned(fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, old_version))
    keg_snap, keg_snap_complete := snapshot_keg_repair(f.name, f.version, old_version, context.allocator)
    defer destroy_keg_repair_snapshots(&keg_snap, context.allocator)
    if force && !keg_snap_complete {
        // A forced install mutates links/record (removal, parking,
        // relinking); without a complete rollback snapshot a later
        // failure could discard a selection repair cannot restore.
        // Stop before any mutation. Non-forced installs gate below,
        // after the already-installed NoOp checks.
        fmt.eprintf("Error: could not inspect current link selection for %s; refusing forced install without a complete rollback snapshot\n", f.name)
        return .Failed
    }

    owner_pid := fmt.aprintf("%d", os.get_pid(), allocator = context.allocator)
    defer delete(owner_pid, context.allocator)

    // Set when recovery evidence was persisted before mutation
    // (forced removal/parking, or the target-marker write below);
    // removed again after a successful replacement or clean
    // rollback.
    recovery_persisted_before_mutation := false

    // A forced patchelf replacement removes or parks the keg PATH may
    // resolve the relocation tool through; preserve a copy first (see
    // preserve_patchelf_tool). Restored when the kernel returns, so
    // every early-return path below keeps PATH/temp state clean.
    preserved_tool: Preserved_Tool
    defer restore_preserved_tool(&preserved_tool)

    if f.version != "" && !strings.contains(f.name, "/") {
        // Exact match fast path
        keg_dir := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, f.version)
        if os.is_dir(keg_dir) {
            if force {
                if !has_install_url {
                    fmt.println("Error: No bottle or source URL available for this formula.")
                    return .Failed
                }
                // Persist recovery evidence before the removal starts:
                // a kill during/after it (before mark_removed_existing)
                // otherwise leaves no payload for the next install to
                // repair links/record from. Abort before mutating if
                // the evidence cannot be persisted. The payload is
                // marked removal_in_progress until the first persist
                // after the removal completes: a removal that fails
                // partway (staging links already removed, shared-
                // prefix cleanup failing) leaves the original keg
                // looking committed (receipt/record/opt intact), and
                // recovery must repair its links instead of reading
                // that unchanged selection as a superseding
                // replacement and discarding the payload.
                if !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removal_in_progress = true, removed_prior = rep.removed_prior) {
                    fmt.eprintf("Error: could not persist recovery evidence before removing %s; aborting before removal\n", f.name)
                    return .Failed
                }
                recovery_persisted_before_mutation = true
                rep.history_obligation_retained = rep.history_obligation_retained || history_obligation
                // Same-version replacement removes the whole rack
                // before reinstalling; if that rack holds the only
                // patchelf PATH resolves, relocation of the
                // replacement (not linked until afterwards) would
                // fail its required probe and lose the tool.
                // Preserve the target keg's copy before removal.
                when ODIN_OS == .Linux {
                    if f.name == "patchelf" {
                        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
                        tool, tool_ok := preserve_patchelf_tool(cellar_dir, f.version, fmt.tprintf("%s/cache/tmp", installer.UBREW_ROOT), true)
                        if !tool_ok {
                            fmt.eprintf("Error: could not preserve patchelf from the installed keg before removing it; aborting reinstall\n")
                            return .Failed
                        }
                        preserved_tool = tool
                    }
                }
                if !remove_formula_locked(f.name, true, record_history && caller_report == nil) {
                    fmt.eprintf("Error: failed to remove existing %s before reinstall\n", f.name)
                    return .Failed
                }
                // remove_formula removes the whole rack, prior version
                // included; name it (its ownership was captured above).
                removed_ver := old_version if len(old_version) > 0 else f.version
                mark_ok := mark_removed_version(rep, removed_ver, rep.removed_ubrew_owned)
                if history_obligation {
                    // Carry the completed removal in the pending-
                    // history payload itself, still under the lock:
                    // an in-process caller has no result report for
                    // a later drain to read the removal facts from,
                    // and the pre-removal payload names no removed
                    // keg, so without this update the drain would
                    // settle the Uninstall as not owed. A failed
                    // update leaves that payload in place; surface
                    // the possible lost event to an in-process
                    // recorder instead of letting it vanish.
                    if !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version, removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                        fmt.eprintf("Warning: could not persist removal history obligation for %s; retaining recovery payload for replay\n", f.name)
                        if record_history {
                            rep.history_failed = true
                        }
                    }
                }
                if !mark_ok {
                    // The removal is done but its evidence could not be
                    // persisted; abort before the long install so a
                    // supervision kill cannot leave the parent treating
                    // this as no removal. The removal-aware exit code /
                    // final report carries the completed Uninstall.
                    fmt.eprintf("Error: removed existing %s but could not persist the removal report; aborting before reinstall\n", f.name)
                    return .Failed
                }
            } else {
                fmt.printf("==> %s %s is already installed\n", f.name, f.version)
                return .NoOp
            }
        }
        // Revision-compatible check: 1.11.1_4 satisfies 1.11.1 dep
        if !force && is_compatible_version_installed(f.name, f.version) {
            fmt.printf("==> %s %s is already installed (compatible revision present)\n", f.name, f.version)
            return .NoOp
        }
    }

    if !has_install_url {
        fmt.println("Error: No bottle or source URL available for this formula.")
        return .Failed
    }
    if !keg_snap_complete {
        // Same gate as the forced path above, for non-forced installs
        // that got past the already-installed checks and are about to
        // mutate links: an incomplete snapshot cannot roll back.
        fmt.eprintf("Error: could not inspect current link selection for %s; refusing to install without a complete rollback snapshot\n", f.name)
        return .Failed
    }

    // For forced bottle version switches (e.g. foo/1 -> foo/2 or foo/1.2_1 -> foo/1.2),
    // temporarily park older kegs aside so bottle extraction cannot collide
    // with a revisioned directory, restoring them intact on failure.
    // Source builds keep their existing kegs live during compilation (e.g. `make`).
    is_bottle_install := !build_from_source && len(f.bottle_url) > 0
    Old_Keg_Backup :: struct {
        orig_path:   string,
        // canon_orig_path: orig_path resolved through symlinks,
        // captured before parking. Prefix links may target either
        // spelling (a symlinked Cellar component makes the
        // canonical spelling the one read_directory_by_path
        // produced); after parking, neither spelling resolves, so
        // cleanup must match both explicitly or canonical-spelled
        // old-only links dangle. "" when resolution failed.
        canon_orig_path: string,
        bak_path:    string,
        marker_path: string,
    }
    old_backups := make([dynamic]Old_Keg_Backup, context.allocator)
    defer {
        for b in old_backups {
            delete(b.orig_path, context.allocator)
            if len(b.canon_orig_path) > 0 {
                delete(b.canon_orig_path, context.allocator)
            }
            delete(b.bak_path, context.allocator)
            delete(b.marker_path, context.allocator)
        }
        delete(old_backups)
    }
    // Returns (restored, incomplete): incomplete when any owned backup
    // remains parked (.Failed/.Occupied) or its marker cleanup is
    // pending, so callers persist deferred recovery instead of leaving
    // the old keg hidden with no retry.
    restore_old_kegs :: proc(backups: []Old_Keg_Backup, expected_owner_pid: string) -> (bool, bool) {
        restored := false
        incomplete := false
        for b in backups {
            // Only restore backups owned by this process, and only when
            // nobody replaced the destination while the keg was parked;
            // restore_parked_keg retains both kegs on a conflict.
            switch restore_parked_keg(b.bak_path, b.orig_path, b.marker_path, expected_owner_pid) {
            case .Restored:
                restored = true
            case .Restored_Marker_Pending:
                restored = true
                incomplete = true
            case .Failed, .Occupied:
                incomplete = true
            case .Not_Owned, .Stale_Cleaned, .Discarded:
            }
        }
        return restored, incomplete
    }
    // A forced patchelf version switch parks the keg PATH may
    // resolve the relocation tool through; preserve a copy first
    // (see preserve_patchelf_tool), unless the same-version removal
    // above already preserved one.
    if force && is_bottle_install && f.version != "" && !strings.contains(f.name, "/") {
        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
        when ODIN_OS == .Linux {
            if f.name == "patchelf" && !preserved_tool.active {
                tool, tool_ok := preserve_patchelf_tool(cellar_dir, f.version, fmt.tprintf("%s/cache/tmp", installer.UBREW_ROOT))
                if !tool_ok {
                    fmt.eprintf("Error: could not preserve patchelf from the installed keg before parking it; aborting version switch\n")
                    return .Failed
                }
                preserved_tool = tool
            }
        }
        if infos, rerr := os.read_directory_by_path(cellar_dir, 0, context.allocator); rerr == nil {
            defer os.file_info_slice_delete(infos, context.allocator)
            // Persist recovery evidence before the first parking
            // rename (still under the formula lock): the exact-target
            // persistence above does not cover a version switch to an
            // absent target, and a kill during the download/extraction
            // that follows would otherwise leave the old keg parked at
            // .ubrew_bak_<version> with dangling links and no payload
            // for consume_deferred_recovery to restore it from. Abort
            // before parking anything if the evidence cannot be
            // persisted. Kegs whose backup/marker already exist are
            // left unparked below, so they need no payload.
            parkable := false
            for info in infos {
                if info.type != .Directory || info.name == f.version || strings.has_prefix(info.name, ".ubrew_bak_") ||
                    strings.has_prefix(info.name, ".ubrew_stage_") {
                    continue
                }
                bak := fmt.tprintf("%s/%s", cellar_dir, installer.backup_dir_name(info.name))
                if !os.exists(bak) && !os.exists(fmt.tprintf("%s.active", bak)) {
                    parkable = true
                    break
                }
            }
            if parkable {
                // Parking uses ordinary rename; restoring a
                // parked keg requires atomic no-replace rename.
                // Where the filesystem supports the first but
                // not the second, a failed replacement would
                // leave the working keg parked hidden with no
                // retry able to restore it. Probe first and
                // stop without changing the working keg.
                if supported, conclusive := installer.rename_no_replace_supported(cellar_dir); conclusive && !supported {
                    fmt.eprintf("Error: cannot safely park old kegs of %s: %s does not support atomic no-replace rename needed to restore them; aborting before parking\n", f.name, cellar_dir)
                    return .Failed
                }
            }
            if !recovery_persisted_before_mutation {
                if parkable {
                    if !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                        fmt.eprintf("Error: could not persist recovery evidence before parking old kegs of %s; aborting before parking\n", f.name)
                        return .Failed
                    }
                    recovery_persisted_before_mutation = true
                    rep.history_obligation_retained = rep.history_obligation_retained || history_obligation
                }
            }
            for info in infos {
                if info.type != .Directory || info.name == f.version || strings.has_prefix(info.name, ".ubrew_bak_") ||
                    strings.has_prefix(info.name, ".ubrew_stage_") {
                    continue
                }
                orig := fmt.aprintf("%s/%s", cellar_dir, info.name, allocator = context.allocator)
                bak := fmt.aprintf("%s/%s", cellar_dir, installer.backup_dir_name(info.name), allocator = context.allocator)
                marker := fmt.aprintf("%s/%s", cellar_dir, installer.backup_marker_name(info.name), allocator = context.allocator)
                // Marker before rename (under the formula lock): a kill
                // between rename and marker write would leave a parked
                // keg recovery cannot prove ownership of. A kill after
                // the marker but before the rename leaves a stale
                // marker, which restore_parked_keg cleans up. An
                // existing backup/marker is another attempt's evidence:
                // never overwrite it, just leave this keg unparked.
                if os.exists(bak) || os.exists(marker) {
                    delete(orig, context.allocator)
                    delete(bak, context.allocator)
                    delete(marker, context.allocator)
                    continue
                }
                marker_text := installer.backup_marker_text(owner_pid, info.name)
                if werr := os.write_entire_file(marker, transmute([]u8)marker_text); werr != nil {
                    fmt.eprintf("Error: failed to write backup marker %s: %v\n", marker, werr)
                    delete(orig, context.allocator)
                    delete(bak, context.allocator)
                    delete(marker, context.allocator)
                    restored, incomplete := restore_old_kegs(old_backups[:], owner_pid)
                    if restored {
                        rep.rollback = true
                    }
                    if incomplete && !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                        fmt.eprintf("Warning: could not persist deferred recovery for %s; parked keg retained for manual recovery\n", f.name)
                    }
                    return .Failed
                }
                canon_orig := ""
                if canon_c := installer.canonical_realpath(orig); canon_c != nil {
                    canon_orig = strings.clone(string(canon_c), context.allocator)
                    posix.free(canon_c)
                }
                if os.rename(orig, bak) == nil {
                    append(&old_backups, Old_Keg_Backup{orig_path = orig, canon_orig_path = canon_orig, bak_path = bak, marker_path = marker})
                } else {
                    if len(canon_orig) > 0 {
                        delete(canon_orig, context.allocator)
                    }
                    _ = os.remove(marker)
                    delete(orig, context.allocator)
                    delete(bak, context.allocator)
                    delete(marker, context.allocator)
                }
            }
        }
    }

    target_marker := ""
    retain_target_marker := false
    created_cellar_dir := false
    target_rack_dir := ""
    defer {
        if len(target_marker) > 0 {
            // Remove the marker only while it still belongs to this attempt;
            // a concurrent install may have re-created it. A retained
            // marker stays: failed-install cleanup was incomplete and
            // deferred recovery needs it to prove ownership of the
            // surviving incomplete keg.
            if !retain_target_marker {
                if tdata, terr := os.read_entire_file(target_marker, context.allocator); terr == nil {
                    owned := installer.marker_owner_pid(string(tdata)) == owner_pid
                    delete(tdata, context.allocator)
                    if owned {
                        _ = os.remove(target_marker)
                    }
                }
            }
            delete(target_marker, context.allocator)
        }
        if created_cellar_dir && len(target_rack_dir) > 0 {
            // os.remove on a directory calls rmdir(2), which only removes it
            // when empty — safe for racks containing existing kegs.
            _ = os.remove(target_rack_dir)
        }
        if len(target_rack_dir) > 0 {
            delete(target_rack_dir, context.allocator)
        }
    }
    if f.version != "" && !strings.contains(f.name, "/") {
        cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
        target_path := fmt.tprintf("%s/%s", cellar_dir, f.version)
        if !os.is_dir(target_path) {
            had_cellar := os.is_dir(cellar_dir)
            if merr := os.make_directory_all(cellar_dir, os.perm(0o755)); merr != nil && !os.is_dir(cellar_dir) {
                fmt.eprintf("Error: failed to create formula directory %s: %v\n", cellar_dir, merr)
                restored, incomplete := restore_old_kegs(old_backups[:], owner_pid)
                if restored {
                    rep.rollback = true
                }
                if incomplete && !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                    fmt.eprintf("Warning: could not persist deferred recovery for %s; parked keg retained for manual recovery\n", f.name)
                }
                return .Failed
            }
            if !had_cellar {
                created_cellar_dir = true
                target_rack_dir = strings.clone(cellar_dir, context.allocator)
            }
            if !recovery_persisted_before_mutation {
                // Persist the complete lock-time snapshot before the
                // target marker and any mutation, for non-forced
                // attempts too (forced removal/parking persisted
                // above): a killed non-forced child otherwise leaves
                // no payload, and parent recovery falls back to its
                // pre-batch snapshot, which can restore a selection
                // this child already observed superseded under the
                // lock. Abort before mutating if it cannot persist.
                // Removed again on success / clean rollback below.
                if !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                    fmt.eprintf("Error: could not persist recovery evidence before installing %s; aborting before mutation\n", f.name)
                    restored, incomplete := restore_old_kegs(old_backups[:], owner_pid)
                    if restored {
                        rep.rollback = true
                    }
                    if incomplete {
                        fmt.eprintf("Warning: parked kegs of %s retained for manual recovery\n", f.name)
                    }
                    return .Failed
                }
                recovery_persisted_before_mutation = true
                rep.history_obligation_retained = rep.history_obligation_retained || history_obligation
            }
            marker := fmt.aprintf("%s/%s", cellar_dir, installer.target_marker_name(f.version), allocator = context.allocator)
            marker_text := installer.target_marker_text(owner_pid, f.version)
            if werr := os.write_entire_file(marker, transmute([]u8)marker_text); werr != nil {
                fmt.eprintf("Error: failed to write target marker %s: %v\n", marker, werr)
                delete(marker, context.allocator)
                restored, incomplete := restore_old_kegs(old_backups[:], owner_pid)
                if restored {
                    rep.rollback = true
                }
                if incomplete && !persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                    fmt.eprintf("Warning: could not persist deferred recovery for %s; parked keg retained for manual recovery\n", f.name)
                } else if incomplete {
                    if history_obligation {
                        rep.history_obligation_retained = true
                    }
                } else if !incomplete {
                    // Nothing mutated and backups are restored: the
                    // pre-mutation payload must not replay later
                    // (history obligation only).
                    retire_standalone_recovery(f.name, f.version, old_version, force, keg_snap, rep, history_obligation, false, false, record_history)
                }
                return .Failed
            }
            target_marker = marker
        }
    }

    install_ok := false
    stage_cleanup_complete := true
    if is_bottle_install {
        install_ok = installer.install_bottle(f, installer.PREFIX, on_request, &stage_cleanup_complete)
    } else if len(f.source_url) > 0 {
        install_ok = installer.install_source(f, installer.PREFIX, on_request)
    } else {
        fmt.println("Error: No bottle or source URL available for this formula.")
    }

    if !install_ok {
        restored, restore_incomplete := restore_old_kegs(old_backups[:], owner_pid)
        if restored {
            rep.rollback = true
        }
        // Adopt an ownership marker the installer retained when its own
        // failed-keg removal failed and the kernel had not written one
        // (target directory pre-existed): cleanup, persistence and the
        // defer above must all see the same marker.
        if len(target_marker) == 0 && f.version != "" && !strings.contains(f.name, "/") {
            candidate := fmt.aprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, installer.target_marker_name(f.version), allocator = context.allocator)
            // Adopt on .Unknown too: a marker that exists but cannot be
            // read may be this attempt's, and cleanup must treat it as
            // inconclusive (retain + persist) rather than never seeing
            // it and reporting completion while it strands on disk.
            ownership := kernel_marker_ownership(candidate, owner_pid)
            if ownership == .Owned || ownership == .Unknown {
                target_marker = candidate
            } else {
                delete(candidate, context.allocator)
            }
        }
        cleanup_complete, target_retained := cleanup_kernel_failed_attempt(f, target_marker, owner_pid)
        // Persist retained-target evidence BEFORE restoring the
        // previous selection: repair onto a retained same-version
        // keg restores its linked record and opt links, satisfying
        // every signal-based committed check, so the evidence must
        // already be durable if the later payload write fails (the
        // atomic writer would preserve the pre-mutation payload with
        // target_retained=false). If the evidence cannot be
        // persisted, skip repair: leaving the selection unrestored
        // keeps recovery fail-closed, and the retained marker plus
        // the surviving payload retry cleanup on the next install.
        retained_evidence_persisted := false
        if target_retained {
            retained_evidence_persisted = persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, target_retained = true, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior)
            if !retained_evidence_persisted {
                fmt.eprintf("Warning: could not persist retained-target evidence for %s; leaving link selection unrestored for recovery\n", f.name)
                cleanup_complete = false
            }
        }
        if !target_retained || retained_evidence_persisted {
            if !repair_prefix_links_after_failure(keg_snap) {
                cleanup_complete = false
            }
        }
        // Report a clean rollback: cleanup repaired links from
        // this lock-time snapshot, so the parent must not replay
        // its stale pre-batch snapshot over a selection change
        // (e.g. an unlink) that landed before this child took
        // the lock.
        rep.repair_complete = cleanup_complete && !restore_incomplete
        if !cleanup_complete || restore_incomplete {
            // Persist pending recovery before the marker is dropped,
            // and retain the marker while the incomplete keg survives:
            // standalone callers have no parent to queue recovery, so
            // without the payload consume_deferred_recovery would never
            // retry, and without the marker it could not prove the
            // surviving keg is this attempt's to remove. Retained
            // evidence persisted above already carries the same
            // payload, so a second write is only needed when it did
            // not land.
            retain_target_marker = target_retained && len(target_marker) > 0
            persisted := retained_evidence_persisted ||
                persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, result_file = rep.result_file, history_event_id = rep.history_event_id, target_retained = target_retained, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior)
            if !persisted {
                fmt.eprintf("Warning: could not persist deferred recovery for %s; retaining recovery marker for retry\n", f.name)
                retain_target_marker = len(target_marker) > 0
            } else if history_obligation {
                rep.history_obligation_retained = true
            }
        } else {
            // Clean rollback: retire the pre-mutation payload so
            // the next install cannot replay this snapshot as
            // deferred recovery, reversing any selection change
            // (e.g. an unlink) made meanwhile, retaining only
            // the history obligation (a proven forced removal's
            // Uninstall) for the recorder to ack. Unconditional:
            // an attempt that persisted nothing before mutation
            // (slash name, empty version) still owes that
            // obligation, and retire creates it.
            retire_standalone_recovery(f.name, f.version, old_version, force, keg_snap, rep, history_obligation, false, false, record_history)
        }
        return .Failed
    }

    // Replacement succeeded: unlink symlinks scoped to each old keg (trailing
    // slash enforces a directory boundary so 1.2 never matches 1.20), then
    // delete the parked backup directories.
    parked_cleanup_pending := false
    commitment_persisted := !recovery_persisted_before_mutation
    removed_facts_dirty := false
    for b in old_backups {
        unlinked, failed := 0, 0
        // Trailing slash on each spelling enforces the directory
        // boundary (1.2 never matches 1.20). The parked keg no
        // longer resolves under either spelling, so both the
        // configured and the pre-parking canonical spelling are
        // matched explicitly in both prefixes.
        orig_dir := fmt.tprintf("%s/", b.orig_path)
        installer.unlink_keg_files(b.bak_path, installer.PREFIX, orig_dir, false, &unlinked, &failed)
        if installer.HOMEBREW_PREFIX != installer.PREFIX {
            installer.unlink_keg_files(b.bak_path, installer.HOMEBREW_PREFIX, orig_dir, false, &unlinked, &failed)
        }
        if len(b.canon_orig_path) > 0 && b.canon_orig_path != b.orig_path {
            canon_dir := fmt.tprintf("%s/", b.canon_orig_path)
            installer.unlink_keg_files(b.bak_path, installer.PREFIX, canon_dir, false, &unlinked, &failed)
            if installer.HOMEBREW_PREFIX != installer.PREFIX {
                installer.unlink_keg_files(b.bak_path, installer.HOMEBREW_PREFIX, canon_dir, false, &unlinked, &failed)
            }
        }
        if failed > 0 {
            // Old-only prefix links could not be removed; deleting the
            // parked keg would leave them dangling at a removed
            // version. Restore the old keg to its original path (the
            // surviving links resolve again) instead. A later forced
            // install retries the cleanup. If the restoration
            // itself cannot finish, the payload is retained
            // below so consume_deferred_recovery retries it
            // from the surviving marker instead of stranding
            // the hidden backup once history is acknowledged.
            fmt.eprintf("Warning: could not remove all links for old keg %s; restoring it instead of deleting\n", b.orig_path)
            switch restore_parked_keg(b.bak_path, b.orig_path, b.marker_path, owner_pid) {
            case .Restored, .Stale_Cleaned, .Discarded:
            case .Restored_Marker_Pending, .Occupied, .Failed, .Not_Owned:
                parked_cleanup_pending = true
                fmt.eprintf("Warning: old keg retained at %s with marker %s for recovery\n", b.bak_path, b.marker_path)
            }
            continue
        }
        // Persist durable commitment before marking/deleting any backup so
        // recovery finishes deleting a partially removed backup instead of
        // restoring it over the committed install.
        if !commitment_persisted {
            if persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, target_committed = true, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
                commitment_persisted = true
                removed_facts_dirty = false
            } else {
                parked_cleanup_pending = true
                fmt.eprintf("Warning: could not persist committed evidence for %s before deleting parked keg %s; retaining backup for recovery\n", f.name, b.bak_path)
                continue
            }
        }
        bak_version := b.orig_path
        if idx := strings.last_index_byte(bak_version, '/'); idx >= 0 {
            bak_version = bak_version[idx + 1:]
        }
        bak_owned := is_ubrew_owned(b.bak_path)
        if !installer.write_file_atomic_sync(b.marker_path, installer.discard_backup_marker_text(owner_pid, bak_version, bak_owned)) {
            parked_cleanup_pending = true
            fmt.eprintf("Warning: could not persist discard state for parked keg %s; retaining backup for recovery\n", b.bak_path)
            continue
        }
        if rerr := os.remove_all(b.bak_path); rerr != nil {
            // Keep the discard marker so recovery finishes deleting the
            // backup instead of restoring partial contents.
            parked_cleanup_pending = true
            fmt.eprintf("Warning: failed to remove parked keg %s: %v; marker retained for recovery\n", b.bak_path, rerr)
        } else {
            // Install already completed: preserve the outcome even if the
            // early report write fails; the final write/exit code carries
            // the removal fact (rep.report_write_failed records it).
            _ = mark_removed_version(rep, bak_version, bak_owned)
            removed_facts_dirty = true
            if merr := os.remove(b.marker_path); merr != nil && merr != .Not_Exist {
                parked_cleanup_pending = true
            }
        }
    }

    // Forced source installs into a version whose target directory did not
    // previously exist leave older kegs behind unless cleaned up explicitly.
    if force && !is_bottle_install && f.version != "" && !strings.contains(f.name, "/") {
        if removed_ver, removed_owned := cleanup_source_old_kegs(f.name, f.version, old_version); len(removed_ver) > 0 {
            // As above: completed install, outcome preserved on report
            // write failure. The evidence names the keg actually
            // removed, which may be an older keg while the prior
            // version was retained.
            _ = mark_removed_version(rep, removed_ver, removed_owned)
            removed_facts_dirty = true
        }
    }

    binary_path := fmt.tprintf("%s/bin/%s", installer.PREFIX, f.name)
    if os.is_file(binary_path) {
        fmt.printf("==> Verification: Staged binary found at %s\n", binary_path)
    }

    // Persist committed evidence before returning: the deferred target
    // marker removal runs on return, and a kill after it but before the
    // child's version report must not erase proof of the replacement.
    // On a result-write failure the version report is persisted early
    // and the write retried (persist_committed_evidence), so a fresh
    // install still leaves commit evidence. Outcome is preserved on
    // write failure (final report/exit code carries it), matching
    // mark_removed_existing after completion.
    if !commitment_persisted || (recovery_persisted_before_mutation && removed_facts_dirty) {
        // Durable commitment evidence in the payload itself,
        // standalone installs included, before the payload is
        // cleared below: persist_committed_evidence alone updates
        // only the in-memory report when there is no result file,
        // so a kill after commit but before payload removal left
        // a pre-mutation payload with target_committed=false and
        // no report reference, and recovery deleted the completed
        // fresh keg. Also refresh the payload when backup deletion
        // or old-keg cleanup updated removed_version after the
        // early commitment write, so a failed retire below cannot
        // leave an empty removed_version that drops Uninstall.
        if persist_standalone_recovery(f.name, f.version, old_version, force, keg_snap, target_committed = true, result_file = rep.result_file, history_event_id = rep.history_event_id, history_install_pending = history_obligation, history_uninstall_pending = history_obligation, removed_version = rep.removed_version if rep.removed_existing else "", removed_ubrew_owned = rep.removed_ubrew_owned, removed_prior = rep.removed_prior) {
            commitment_persisted = true
            removed_facts_dirty = false
        } else {
            fmt.eprintf("Warning: could not persist committed evidence for %s in deferred recovery payload\n", f.name)
        }
    }
    _ = persist_committed_evidence(rep, f.version)
    // A failed extraction-stage removal in install_bottle
    // likewise retains the payload (passed as
    // parked_cleanup_pending below): consume retries the stage
    // cleanup for this version/PID before discarding it, so a
    // successful install does not strand the stage with no
    // retry record.
    // Replacement committed; retire the pre-mutation payload into
    // the durable pending-history obligation the recorder
    // acknowledges under the formula lock (see
    // retire_standalone_recovery). Unconditional: an attempt that
    // persisted nothing before mutation still owes the obligation.
    retire_ok := retire_standalone_recovery(f.name, f.version, old_version, force, keg_snap, rep, history_obligation, true, history_obligation, record_history, parked_cleanup_pending || !stage_cleanup_complete)
    if record_history && history_obligation && !retire_ok && removed_facts_dirty &&
       rep.removed_existing && rep.removed_ubrew_owned && len(rep.removed_version) > 0 {
        // The early commitment write preceded backup deletion, so the
        // surviving payload still carries stale/empty removal facts.
        rep.history_failed = true
    }
    if record_history && history_obligation && !commitment_persisted && !retire_ok {
        // Both final payload writes failed: the surviving
        // pre-mutation payload still reads target_committed=false
        // with no result report, so a competing consumer taking
        // the lock before this attempt's acknowledgement would
        // settle the pending Install as not owed (healthy keg, no
        // commitment evidence) and delete it. Retain attempt-owned
        // marker evidence instead: marker-owned recovery proves
        // commitment from receipt/record/opt, persists it before
        // dropping the marker, and records the Install whoever
        // consumes first. A parked backup excludes retention --
        // marker-owned recovery would treat the target as
        // uncommitted and restore the old keg over the completed
        // install -- so those (and any marker that cannot be
        // retained) fall back to acknowledgement-time verification
        // via history_commitment_unpersisted.
        rep.history_commitment_unpersisted = true
        if rep.removed_existing && rep.removed_ubrew_owned && len(rep.removed_version) > 0 {
            // The completed removal's facts exist only in
            // this report: neither final write carried them
            // into the surviving payload, whose pending
            // Uninstall a competing consumer can therefore
            // settle as not owed. history_failed must stay
            // set (the earlier retained obligation kept
            // retire_standalone_recovery from setting it) so
            // reconciliation decides from persisted Uninstall
            // evidence instead of reporting plain success
            // over a lost Uninstall.
            rep.history_failed = true
        }
        if !parked_cleanup_pending && f.version != "" && !strings.contains(f.name, "/") {
            if len(target_marker) == 0 {
                candidate := fmt.aprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, installer.target_marker_name(f.version), allocator = context.allocator)
                switch kernel_marker_ownership(candidate, owner_pid) {
                case .Owned:
                    target_marker = candidate
                    retain_target_marker = true
                case .Absent:
                    marker_text := installer.target_marker_text(owner_pid, f.version)
                    if os.write_entire_file(candidate, transmute([]u8)marker_text) == nil {
                        target_marker = candidate
                        retain_target_marker = true
                    } else {
                        delete(candidate, context.allocator)
                    }
                case .Foreign, .Unknown:
                    // Never overwrite another attempt's evidence.
                    delete(candidate, context.allocator)
                }
            } else {
                switch kernel_marker_ownership(target_marker, owner_pid) {
                case .Owned:
                    retain_target_marker = true
                case .Absent:
                    marker_text := installer.target_marker_text(owner_pid, f.version)
                    if os.write_entire_file(target_marker, transmute([]u8)marker_text) == nil {
                        retain_target_marker = true
                    }
                case .Foreign, .Unknown:
                }
            }
        }
    }
    return .Success
}

install_formula_by_name :: proc(formula_name: string, build_from_source: bool, force: bool = false, on_request: bool = true) -> bool {
    // Thin wrapper preserving the historical bool contract (NoOp counts as
    // success). A history event that could not be persisted fails the
    // command even though the installation completed, matching the
    // batch path, instead of vanishing behind a success. The full
    // kernel result is available from install_formula_one
    // (install_one.odin), which also backs the hidden `__install-one`
    // child-process entrypoint.
    report: Install_Kernel_Report
    outcome := install_formula_one(formula_name, build_from_source, force, on_request, report = &report)
    return standalone_install_ok(outcome, report.history_failed)
}

// Cask_Install_Conflict classifies an installed Caskroom directory
// occupying the requested cask's flattened name. Replace: known
// receipt provenance identifies a different cask and names its tap,
// so verified removal can replace it — but only under explicit
// --force authorization (see install_fetched_cask): removal and
// install are not atomic, and a failed install does not restore
// the displaced cask, so a plain qualified install must not
// silently delete another tap's cask. Unverifiable: the recorded
// token alone identifies a different cask but no tap is recorded, so
// artifact cleanup cannot be established — claiming "already
// installed" would leave the requested cask permanently
// unsatisfied, and deleting without cleanup would orphan the old
// cask's artifacts. Unreadable: the receipt exists but cannot be
// read or parsed, so the occupant is unidentifiable and a
// qualified request must refuse rather than treat it as legacy.
// None: provenance matches, or both fields are unknown (absent or
// legacy receipt, compatibility preserved). A bare request names
// the exact directory and never conflicts here; its forced
// removal is gated on the receipt state in remove_cask_installed.
Cask_Install_Conflict :: enum {
    None,
    Replace,
    Unverifiable,
    Unreadable,
}

cask_install_conflict :: proc(requested, flat, flat_dir, recorded_tap, recorded_name: string, receipt_state: Cask_Receipt_State = .Recorded) -> Cask_Install_Conflict {
    if !strings.contains(requested, "/") {
        return .None
    }
    if receipt_state == .Unreadable {
        return .Unreadable
    }
    if cask_installed_form_provenance_matches(requested, flat, flat_dir) {
        return .None
    }
    if recorded_tap == "" {
        // A known recorded name with no tap (both unknown matches
        // above): conflict proven, removal unverifiable.
        return .Unverifiable if recorded_name != "" else .None
    }
    return .Replace
}

// cask_replacement_needs_host_check reports whether this install
// may remove the installed cask before installing the requested
// one (a cross-tap replacement, or a forced reinstall of the same
// cask). Those branches must check host compatibility first:
// install_cask rejects an incompatible format only after the
// working installation would already be removed. The check also
// runs before a conflict is refused for lack of --force, so the
// user learns the replacement cannot install on this host at all
// rather than being told to re-run with --force. An
// already-installed cask that is left in place, and an
// unverifiable or unreadable occupant that is refused, remove
// nothing and need no check.
cask_replacement_needs_host_check :: proc(conflict: Cask_Install_Conflict, force: bool) -> bool {
    return conflict == .Replace || (conflict == .None && force)
}

install_cask_by_token :: proc(cask_token: string, force: bool = false) -> bool {
    fmt.printf("==> Resolving cask metadata for: %s\n", cask_token)
    c, err := api.fetch_cask(cask_token)
    if err != nil {
        fmt.printf("Error: Failed to fetch cask metadata: %v\n", err)
        return false
    }
    defer api.destroy_cask(c)
    return install_fetched_cask(c, cask_token, force)
}

// install_fetched_cask installs an already-fetched cask object:
// the single provenance-aware replacement path shared by
// install-by-token, batch install (including --force), and
// reinstall, so no caller hands the requested cask to the
// low-level remover keyed only by flattened name. requested_token
// is the token the user asked for (it can differ from c.token for
// qualified/registry forms) and drives conflict classification
// against the installed receipt; force removes the installed
// cask first, but always by its recorded provenance, and a
// provenance-conflict replacement (another tap's cask occupying
// the directory) requires that explicit force: removal deletes
// the old cask's external artifacts before the new install runs,
// so a failed or interrupted install cannot restore it, and a
// plain qualified install must not authorize that loss silently.
// An occupant whose receipt is unreadable is refused outright,
// force included. A
// same-directory cask from another source is removed with its
// own artifact list (or the replacement is refused when that
// cleanup cannot be established), never silently overwritten
// with its extra artifacts orphaned. The caller retains
// ownership of c.
install_fetched_cask :: proc(c: cask.Cask, requested_token: string, force: bool) -> bool {
    flat := installer.flatten_token(c.token)
    if !installer.cask_token_safe(c.token) || !installer.cask_token_safe(flat) {
        fmt.printf("ubrew: refusing to install cask with unsafe token: %s\n", c.token)
        return false
    }
    // Hold the per-cask lock across the installed check, any
    // conflict/force removal, and the install itself: releasing
    // it between removal and install let a concurrent
    // same-token install complete in the gap and then be
    // overwritten by this one (both reporting success), and
    // handing the requested cask to the low-level remover
    // without comparing the installed receipt let a same-dir
    // cask from another source lose its Caskroom entry while
    // its extra artifacts remained. Removal therefore goes
    // through the provenance-checked paths below (conflicting
    // cask by its recorded provenance; forced removal resolving
    // metadata from the installed receipt, match-checked, with
    // no directory-only recovery), and removal and install run
    // through their locked entry points under this one lock,
    // which must not take/close a second descriptor.
    lock_fd, lock_ok := installer.acquire_cask_lock(flat)
    if !lock_ok {
        fmt.eprintf("Error: could not acquire install lock for cask %s\n", c.token)
        return false
    }
    defer posix.close(lock_fd)
    if cask_is_installed(flat) {
        // A qualified request whose basename directory holds a
        // same-named cask from a different tap (known receipt
        // provenance) is not "already installed": bundle check
        // rejects that basename, so claiming success here would
        // leave the requested cask permanently unsatisfied. It
        // is also not silently replaced: removing the occupant
        // and installing the requested cask are not atomic, and
        // a failed install would not restore the displaced
        // cask, so replacement requires explicit --force.
        flat_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat)
        recorded_tap, recorded_token, receipt_state := cask_receipt_source(flat_dir)
        // Provenance includes the recorded token: alice-app from
        // alice/tools (token alice-app) is not alice/app or
        // alice/tools/app even though its tap matches both.
        conflict := cask_install_conflict(requested_token, flat, flat_dir, recorded_tap, recorded_token, receipt_state)
        if conflict == .Unreadable {
            fmt.printf("Error: cannot identify installed cask %s: its install receipt is unreadable; leaving it in place (repair the receipt or uninstall %s first)\n", flat, flat)
            return false
        }
        if conflict == .Unverifiable {
            fmt.printf("Error: %s conflicts with installed cask %s (recorded token %s, no recorded tap); cannot verify its removal, leaving it in place\n", requested_token, flat, recorded_token)
            return false
        }
        if cask_replacement_needs_host_check(conflict, force) && !installer.cask_host_supported(c) {
            // Reject before either removal branch below (and
            // before the --force refusal, so the user is not
            // told to force a replacement that cannot install
            // on this host): the installed cask stays in place.
            fmt.printf("Error: %s is not supported on this host; leaving installed cask %s in place\n", requested_token, flat)
            return false
        }
        if conflict == .Replace && !force {
            fmt.printf("Error: %s conflicts with installed cask %s from %s; refusing to remove it without --force (replacement is not atomic: if the install then fails, the removed cask is not restored). Re-run with --force to replace it\n", requested_token, flat, recorded_tap)
            return false
        }
        if (conflict == .Replace || force) && !installer.prefetch_cask_archive(c) {
            // Fetch and checksum-verify the replacement under
            // the held lock before either removal branch: a
            // declared-but-unresolved checksum (or a failed
            // download) otherwise surfaced only in
            // install_cask_locked, after the working
            // installation was already removed with no
            // rollback. The upgrade path orders it the same
            // way.
            fmt.printf("Error: Failed to download replacement for cask %s; leaving installed cask %s in place\n", requested_token, flat)
            return false
        }
        if (conflict == .Replace || force) && !installer.validate_cask_replacement(c, flat) {
            fmt.printf("Error: Replacement validation failed for cask %s; leaving installed cask %s in place\n", requested_token, flat)
            return false
        }
        if conflict == .Replace {
            fmt.printf("==> %s conflicts with installed cask %s from %s; replacing it (--force)\n", requested_token, flat, recorded_tap)
            // Remove the old cask by its recorded provenance, not
            // the requested token: bare-token metadata (or the
            // offline fallback) would miss the old tap's artifacts
            // and orphan them while the replacement proceeds. The
            // recorded token names the installed cask (alice-app),
            // which can differ from the requested basename (app).
            basename := recorded_token
            if basename == "" {
                basename = c.token
            }
            if idx := strings.last_index_byte(basename, '/'); idx >= 0 {
                basename = basename[idx + 1:]
            }
            if !remove_conflicting_cask(flat, basename, recorded_tap, recorded_token, lock_held = true) {
                fmt.printf("Error: could not remove conflicting cask %s from %s\n", flat, recorded_tap)
                return false
            }
        } else if force {
            // A failed removal deliberately preserved the installed
            // cask (artifact cleanup incomplete): installing over it
            // would mutate that preserved installation and could
            // report success while leaving the failed artifact.
            // Remove the exact directory checked above, under
            // the held lock (see lock acquisition).
            // remove_cask_installed resolves removal metadata
            // from that directory's recorded receipt provenance
            // (match-checked), not from the requested cask: a
            // bare-token force install over another source's
            // same-directory cask removes that cask with its own
            // artifact list, and refuses — leaving it in place —
            // when its source metadata is unavailable or
            // mismatches, instead of orphaning its artifacts.
            if !remove_cask_installed(requested_token, flat, "", true, false, lock_held = true) {
                fmt.printf("Error: could not remove installed cask %s; not replacing it\n", requested_token)
                return false
            }
        } else {
            fmt.printf("==> %s is already installed\n", requested_token)
            return true
        }
    }

    return installer.install_cask_locked(c)
}

// cask_is_installed reports whether a cask has a real install in the shared
// Caskroom: Homebrew metadata holding a caskfile, or a version directory.
// Empty leftover dirs and stray .metadata shells from failed installs do not
// count as installed.
cask_is_installed :: proc(flat: string) -> bool {
	return cask_dir_is_installed(fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat), flat)
}

// is_named_cask_version_dir reports whether name is a supported
// non-numeric cask version directory: nightly/stable channel
// versions, or the font installer's "unknown" fallback when the
// cask carries no version. Cask-scoped on purpose: is_version_dir
// also gates formula keg pruning, where these names are not kegs.
is_named_cask_version_dir :: proc(name: string) -> bool {
	return name == "nightly" || name == "stable" || name == "unknown"
}

// dir_has_entries reports whether dir contains at least one entry.
// An unreadable directory is not evidence of an install.
dir_has_entries :: proc(dir: string) -> bool {
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	return len(infos) > 0
}

// cask_dir_is_installed is cask_is_installed against an explicit Caskroom
// entry directory, so bundle candidate probing can validate each name form.
cask_dir_is_installed :: proc(dir, flat: string) -> bool {
	if !os.is_dir(dir) {
		return false
	}
	infos, err := os.read_directory_by_path(dir, -1, context.allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	has_metadata := false
	has_version := false
	for info in infos {
		if info.type != .Directory {
			continue
		}
		if info.name == ".metadata" {
			has_metadata = true
		} else if is_version_dir(info.name) {
			has_version = true
		} else if is_named_cask_version_dir(info.name) && dir_has_entries(info.fullpath) {
			// Named-version casks (nightly/stable, and the font
			// installer's "unknown" fallback) extract into a
			// non-numeric visible directory. When metadata
			// writing then fails, that directory is the only
			// installation evidence: rejecting it makes
			// uninstall report "not installed" and strand the
			// installed artifacts. Require contents so an
			// empty stray directory still does not count.
			has_version = true
		}
	}
	// Either signal counts: a version directory (matching bundle check's
	// listing) or a valid metadata caskfile. An incomplete .metadata
	// beside a real version dir must not mask the install, or uninstall
	// reports "not installed" and --force succeeds without removing it.
	// Empty dirs and empty metadata alone still do not count.
	if has_version {
		return true
	}
	if has_metadata {
		return cask_metadata_has_caskfile(dir, flat)
	}
	return false
}

// cask_metadata_has_caskfile reports whether Homebrew metadata for a cask
// contains a caskfile (`.metadata/<version>/<timestamp>/Casks/<flat>.json`
// or the Ruby form `Casks/<flat>.rb`; Homebrew supports both), which is
// what brew uses to consider a cask installed. An empty `.metadata`
// directory holds neither and does not count.
cask_metadata_has_caskfile :: proc(cask_dir, flat: string) -> bool {
	return cask_metadata_dir_has_caskfile(fmt.tprintf("%s/.metadata", cask_dir), flat)
}

// cask_metadata_dir_has_caskfile is cask_metadata_has_caskfile scoped to
// one metadata directory (the whole .metadata tree, or a single
// .metadata/<version> subtree when resolving metadata-only versions).
cask_metadata_dir_has_caskfile :: proc(meta_dir, flat: string) -> bool {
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

Target_Type :: enum {
	Unknown,
	Formula,
	Cask,
}

is_valid_formula_cache :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false
	text := string(data)
	return strings.contains(text, "\"name\"")
}

is_valid_cask_cache :: proc(path: string) -> bool {
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil || len(data) == 0 do return false
	text := string(data)
	return strings.contains(text, "\"token\"")
}

print_install_usage :: proc() {
	fmt.println("Usage: ubrew install [options] <formula|cask> […]")
	fmt.println("")
	fmt.println("Install a formula or cask.")
	fmt.println("")
	fmt.println("Options:")
	fmt.println("  --formula, --formulae      Treat subsequent arguments as formulae")
	fmt.println("  --cask, --casks            Treat subsequent arguments as casks")
	fmt.println("  --build-from-source, -s    Compile a formula from source (ignored for casks)")
	fmt.println("  --force, -f                Force reinstall even if already installed")
	fmt.println("  --help, -h                 Show this message")
}

run_install :: proc(args: []string) {
	if len(args) < 1 {
		print_install_usage()
		os.exit(1)
	}

	// Homebrew parity: refresh taps/API before installing (freshness-gated).
	// Skipped for --help/--version style invocations.
	has_help := false
	for a in args {
		if a == "-h" || a == "--help" {
			has_help = true
			break
		}
	}
	if !has_help {
		if !maybe_auto_update() {
			fmt.eprintln("Error: auto-update could not establish a complete metadata snapshot; refusing to install against indeterminate API state. Retry once the network is up (or set HOMEBREW_NO_AUTO_UPDATE=1 to install against the current cache).")
			os.exit(1)
		}
	}

	mode := Target_Type.Unknown
	build_from_source := false
	force := false

	Install_Target :: struct {
		name: string,
		type: Target_Type,
	}

	targets := make([dynamic]Install_Target, context.temp_allocator)
	defer delete(targets)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--formula" || arg == "--formulae" {
			mode = Target_Type.Formula
		} else if arg == "--cask" || arg == "--casks" {
			mode = Target_Type.Cask
		} else if arg == "--build-from-source" || arg == "-s" {
			build_from_source = true
		} else if arg == "--force" || arg == "-f" {
			force = true
		} else if arg == "--help" || arg == "-h" {
			print_install_usage()
			return
		} else if strings.has_prefix(arg, "-") {
			fmt.printf("ubrew: unknown install flag '%s'\n", arg)
			os.exit(1)
		} else {
			append(&targets, Install_Target{name = arg, type = mode})
		}
	}

	if len(targets) == 0 {
		print_install_usage()
		os.exit(1)
	}

	// 1. Initial local/TSV classification
	formulae_to_warm := make([dynamic]string, context.temp_allocator)
	casks_to_warm := make([dynamic]string, context.temp_allocator)
	defer {
		delete(formulae_to_warm)
		delete(casks_to_warm)
	}

	for t in targets {
		if t.type == Target_Type.Formula {
			append(&formulae_to_warm, t.name)
		} else if t.type == Target_Type.Cask {
			append(&casks_to_warm, t.name)
		} else {
			// Auto-detect targets: check local cache files first before SQLite lookup
			f_cache := fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, t.name)
			c_cache := fmt.tprintf("%s/cask-%s.json", api.API_CACHE_DIR, t.name)
			if os.is_file(f_cache) {
				append(&formulae_to_warm, t.name)
			} else if os.is_file(c_cache) {
				append(&casks_to_warm, t.name)
			} else if api.is_core_formula(t.name) {
				append(&formulae_to_warm, t.name)
			} else if api.is_core_cask(t.name) {
				append(&casks_to_warm, t.name)
			} else if strings.contains(t.name, "/") {
				// For tap tokens, try to check if they are formula or cask locally.
				// Since they are tap tokens, we check tap cache files.
				tap_name, name := api.parse_tap_token(t.name)
				defer {
					delete(tap_name)
					delete(name)
				}
				if len(tap_name) > 0 {
					t_obj := tap.Tap{name = tap_name}
					f_path := tap.tap_cache_path(t_obj, name)
					c_path := tap.tap_cask_cache_path(t_obj, name)
					if os.is_file(f_path) {
						append(&formulae_to_warm, t.name)
					} else if os.is_file(c_path) {
						append(&casks_to_warm, t.name)
					} else {
						// Fallback: warm both
						append(&formulae_to_warm, t.name)
						append(&casks_to_warm, t.name)
					}
				} else {
					append(&formulae_to_warm, t.name)
					append(&casks_to_warm, t.name)
				}
			} else {
				// Completely unknown (could be core alias/nonexistent): warm both
				append(&formulae_to_warm, t.name)
				append(&casks_to_warm, t.name)
			}
		}
	}

	// 2. Parallel API lists/per-formula warmup
	if len(formulae_to_warm) > 0 || len(casks_to_warm) > 0 {
		_ = api.warm_mixed_cache_parallel(formulae_to_warm[:], casks_to_warm[:])
	}

	// 3. Final classification
	for &t in targets {
		if t.type == Target_Type.Unknown {
			// Check warmed cache files or local taps
			c_path := fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, t.name)
			ck_path := fmt.tprintf("%s/cask-%s.json", api.API_CACHE_DIR, t.name)

			if is_valid_formula_cache(c_path) {
				t.type = Target_Type.Formula
			} else if is_valid_cask_cache(ck_path) {
				t.type = Target_Type.Cask
			} else if strings.contains(t.name, "/") {
				// Local check for tap formula or registry cask
				if _, _, ok := api.fetch_formula_tap(t.name); ok {
					t.type = Target_Type.Formula
				} else if c, err := api.fetch_cask_registry(t.name); err == nil {
					api.destroy_cask(c)
					t.type = Target_Type.Cask
				}
			}
		}
	}

	// Separate formula and cask targets
	formula_targets := make([dynamic]string, context.temp_allocator)
	cask_targets := make([dynamic]string, context.temp_allocator)
	defer {
		delete(formula_targets)
		delete(cask_targets)
	}
	failed := false

	for t in targets {
		if t.type == Target_Type.Formula {
			append(&formula_targets, t.name)
		} else if t.type == Target_Type.Cask {
			append(&cask_targets, t.name)
		} else {
			// Report error for completely unresolved targets immediately
			fmt.printf("Error: No formula or cask found for: %s\n", t.name)
			failed = true
		}
	}

	// 4. Resolve the entire formula dependency tree, prefetching metadata in parallel rounds
	resolved_formulae := make(map[string]formula.Formula, context.allocator)
	defer {
		for name, f in resolved_formulae {
			delete(name)
			api.destroy_formula(f)
		}
		delete(resolved_formulae)
	}

	pending := make([dynamic]string, context.temp_allocator)
	visited := make(map[string]bool, context.temp_allocator)
	defer {
		delete(pending)
		delete(visited)
	}
	for name in formula_targets {
		append(&pending, name)
		visited[name] = true
	}

	for len(pending) > 0 {
		to_warm := make([dynamic]string, context.temp_allocator)
		defer delete(to_warm)
		for name in pending {
			if strings.contains(name, "/") do continue
			cache_path := fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, name)
			if !os.is_file(cache_path) {
				append(&to_warm, name)
			}
		}
		if len(to_warm) > 0 {
			api.warm_mixed_cache_parallel(to_warm[:], nil)
		}

		next_pending := make([dynamic]string, context.temp_allocator)
		for name in pending {
			f, err := api.fetch_formula(name)
			if err != nil {
				fmt.printf("Error: Failed to fetch formula metadata for: %s\n", name)
				failed = true
				continue
			}
			canonical := f.name
			visited[canonical] = true
			if _, exists := resolved_formulae[canonical]; !exists {
				resolved_formulae[strings.clone(canonical, context.allocator)] = f
			} else {
				api.destroy_formula(f)
			}

			stored_f := resolved_formulae[canonical]
			for dep in stored_f.dependencies {
				if !visited[dep] {
					visited[dep] = true
					append(&next_pending, dep)
				}
			}
			when ODIN_OS == .Linux {
				for dep in stored_f.uses_from_macos {
					if !visited[dep] {
						visited[dep] = true
						append(&next_pending, dep)
					}
				}
			}
		}
		delete(pending)
		pending = next_pending
	}

	// 5. Determine topological order for formulae
	install_order := make([dynamic]string, context.temp_allocator)
	temp_visited := make(map[string]bool, context.temp_allocator)
	perm_visited := make(map[string]bool, context.temp_allocator)
	defer {
		delete(install_order)
		delete(temp_visited)
		delete(perm_visited)
	}

	visit :: proc(name: string, resolved_formulae: ^map[string]formula.Formula, temp_visited, perm_visited: ^map[string]bool, install_order: ^[dynamic]string) {
		canonical := name
		for k, v in resolved_formulae^ {
			if k == name {
				canonical = k
				break
			}
			for alias in v.aliases {
				if alias == name {
					canonical = k
					break
				}
			}
		}
		// Key visited by canonical name: requesting an alias and its
		// canonical name must schedule one job, not two workers for
		// the same formula (whose per-process fcntl lock one worker
		// closing would drop for both).
		if canonical in perm_visited^ do return
		if canonical in temp_visited^ do return
		temp_visited[canonical] = true

		if f, ok := resolved_formulae[canonical]; ok {
			for dep in f.dependencies {
				visit(dep, resolved_formulae, temp_visited, perm_visited, install_order)
			}
			when ODIN_OS == .Linux {
				for dep in f.uses_from_macos {
					visit(dep, resolved_formulae, temp_visited, perm_visited, install_order)
				}
			}
		}
		temp_visited[canonical] = false
		perm_visited[canonical] = true
		append(install_order, canonical)
	}

	for name in formula_targets {
		visit(name, &resolved_formulae, &temp_visited, &perm_visited, &install_order)
	}

	// 6. Build the list of actual formula jobs to install
	alias_matches :: proc(f: formula.Formula, name: string) -> bool {
		if f.name == name do return true
		for alias in f.aliases {
			if alias == name do return true
		}
		return false
	}

	Install_Formula_Job :: struct {
		f: formula.Formula,
		force: bool,
		on_request: bool,
	}
	formula_jobs := make([dynamic]Install_Formula_Job, context.temp_allocator)
	defer delete(formula_jobs)

	for name in install_order {
		f, ok := resolved_formulae[name]
		if !ok do continue

		is_installed := false
		if f.version != "" && !strings.contains(f.name, "/") {
			keg_dir := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, f.name, f.version)
			if os.is_dir(keg_dir) {
				is_installed = true
			} else if is_compatible_version_installed(f.name, f.version) {
				is_installed = true
			}
		}

		is_target := false
		for target_name in formula_targets {
			if target_name == name || alias_matches(f, target_name) {
				is_target = true
				break
			}
		}

		job := Install_Formula_Job {
			f = f,
			force = is_target && force,
			on_request = is_target,
		}

		if is_installed && !job.force && !has_pending_deferred_recovery(f.name) {
			continue
		}
		// Belt-and-braces canonical dedupe (visit already keys by
		// canonical name): merge force/on_request into the first job
		// so one formula never gets two concurrent workers.
		duplicate := false
		for &existing in formula_jobs {
			if existing.f.name == job.f.name {
				existing.force = existing.force || job.force
				existing.on_request = existing.on_request || job.on_request
				duplicate = true
				break
			}
		}
		if !duplicate {
			append(&formula_jobs, job)
		}
	}

	// 7. Build the list of actual cask jobs to install
	Install_Cask_Job :: struct {
		c: cask.Cask,
		// requested_token is the token as requested, retained
		// for conflict classification against the installed
		// receipt at install time (see install_fetched_cask).
		requested_token: string,
		force: bool,
	}
	cask_jobs := make([dynamic]Install_Cask_Job, context.temp_allocator)
	defer {
		for job in cask_jobs {
			api.destroy_cask(job.c)
		}
		delete(cask_jobs)
	}

	for token in cask_targets {
		fmt.printf("==> Resolving cask metadata for: %s\n", token)
		c, err := api.fetch_cask(token)
		if err != nil {
			fmt.printf("Error: Failed to fetch cask metadata for: %s\n", token)
			failed = true
			continue
		}

		if !installer.cask_host_supported(c) {
			fmt.printf("Error: Cask %s is not supported on this host\n", c.token)
			api.destroy_cask(c)
			failed = true
			continue
		}

		flat := installer.flatten_token(c.token)
		is_installed := cask_is_installed(flat)

		job := Install_Cask_Job {
			c = c,
			requested_token = token,
			force = force,
		}

		if is_installed && !job.force {
			// A same-directory cask from another source does not
			// satisfy this request (see cask_install_conflict):
			// skipping it as "already installed" would leave the
			// requested cask permanently unsatisfied, so only a
			// provenance-matching occupant skips the job. A
			// conflicting occupant goes through
			// install_fetched_cask, which refuses to replace it
			// without --force (and refuses an unreadable or
			// unverifiable occupant outright) instead of
			// silently removing another tap's cask.
			// Classification is repeated under the lock at
			// install time; this check only decides whether a
			// job exists at all.
			flat_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat)
			recorded_tap, recorded_token, receipt_state := cask_receipt_source(flat_dir)
			if cask_install_conflict(token, flat, flat_dir, recorded_tap, recorded_token, receipt_state) == .None {
				api.destroy_cask(c)
				continue
			}
		}
		append(&cask_jobs, job)
	}

	// Developer Ask mode check
	developer_active := (developer_state() == .On || developer_env_set())
	if developer_active && (len(formula_jobs) > 0 || len(cask_jobs) > 0) {
		fmt.println("==> Installation Plan")
		deps := make([dynamic]string, context.temp_allocator)
		reqs := make([dynamic]string, context.temp_allocator)
		for job in formula_jobs {
			if job.on_request {
				append(&reqs, job.f.name)
			} else {
				append(&deps, job.f.name)
			}
		}
		if len(deps) > 0 {
			fmt.print("  Dependencies to install: ")
			for d, idx in deps {
				if idx > 0 do fmt.print(", ")
				fmt.print(d)
			}
			fmt.println()
		}
		if len(reqs) > 0 {
			fmt.print("  Formulae to install explicitly: ")
			for r, idx in reqs {
				if idx > 0 do fmt.print(", ")
				fmt.print(r)
			}
			fmt.println()
		}
		if len(cask_jobs) > 0 {
			fmt.print("  Casks to install: ")
			for job, idx in cask_jobs {
				if idx > 0 do fmt.print(", ")
				fmt.print(job.c.token)
			}
			fmt.println()
		}
		
		if !prompt_user_yes_no("Do you want to proceed?") {
			fmt.println("Aborted.")
			os.exit(1)
		}
	}

	// 8. Collect URLs and paths for parallel downloading
	bottle_urls := make([dynamic]string, context.temp_allocator)
	bottle_paths := make([dynamic]string, context.temp_allocator)
	cask_urls := make([dynamic]string, context.temp_allocator)
	cask_paths := make([dynamic]string, context.temp_allocator)
	defer {
		delete(bottle_urls)
		delete(bottle_paths)
		delete(cask_urls)
		delete(cask_paths)
	}

	for job in formula_jobs {
		f := job.f
		if !build_from_source && len(f.bottle_url) > 0 {
			sha := strings.to_lower(strings.trim_space(f.bottle_sha256), context.temp_allocator)
			if store.store_has_relocated_entry(sha, installer.HOMEBREW_PREFIX) {
				continue // COW cache hit
			}
			dl_path := fmt.tprintf("%s/%s-%s.bottle.tar.gz", installer.CACHE_DIR, f.name, f.version)
			if os.is_file(dl_path) && installer.sha256_matches(dl_path, f.bottle_sha256) {
				continue // already fully downloaded
			}
			append(&bottle_urls, f.bottle_url)
			append(&bottle_paths, dl_path)
		} else if len(f.source_url) > 0 {
			if store.is_valid_sha256(f.source_sha256) && store.blob_has(f.source_sha256) {
				continue
			}
			// Determine ext
			ext := ".tar.gz"
			url := f.source_url
			if strings.has_suffix(url, ".zip") {
				ext = ".zip"
			} else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
				ext = ".tar.bz2"
			} else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
				ext = ".tar.xz"
			} else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
				ext = ".tar.zst"
			}
			dl_path := fmt.tprintf("%s/%s-%s-source%s", installer.CACHE_DIR, f.name, f.version, ext)
			if os.is_file(dl_path) && installer.sha256_matches(dl_path, f.source_sha256) {
				continue
			}
			append(&cask_urls, f.source_url)
			append(&cask_paths, dl_path)
		}
	}

	for job in cask_jobs {
		c := job.c
		if store.is_valid_sha256(c.sha256) && store.blob_has(c.sha256) {
			continue
		}
		dl_path := installer.cask_download_path(c)
		if os.is_file(dl_path) && installer.sha256_matches(dl_path, c.sha256) {
			continue
		}
		append(&cask_urls, c.url)
		append(&cask_paths, dl_path)
	}

	// 9. Execute downloads in parallel using HTTP/2 multiplexing where possible
	if len(bottle_urls) > 0 {
		if !installer.download_bottles_parallel(bottle_urls[:], bottle_paths[:]) {
			fmt.println("Error: Failed to download some bottles.")
			failed = true
		}
	}
	if len(cask_urls) > 0 {
		if !installer.download_casks_parallel(cask_urls[:], cask_paths[:]) {
			fmt.println("Error: Failed to download some cask/source archives.")
			failed = true
		}
	}

	// 10. Perform installations
	//
	// Use the DAG-aware parallel worker pool for formulae (respecting
	// the topological dependency order from the resolver).  Casks have
	// no cross-dependencies and run serially afterwards.
	{
		if len(formula_jobs) > 0 {
			// Build flat slices for the DAG: formulas, force, on_request.
			n_f := len(formula_jobs)
			formulas := make([]formula.Formula, n_f, context.temp_allocator)
			force_flags := make([]bool, n_f, context.temp_allocator)
			on_request_flags := make([]bool, n_f, context.temp_allocator)

			// Name → index map so we can resolve dep strings to indices.
			name_to_idx := make(map[string]int, n_f, context.temp_allocator)
			for i in 0 ..< n_f {
				job := &formula_jobs[i]
				formulas[i] = job.f
				force_flags[i] = job.force
				on_request_flags[i] = job.on_request
				name_to_idx[job.f.name] = i
				for alias in job.f.aliases {
					if _, exists := name_to_idx[alias]; !exists {
						name_to_idx[alias] = i
					}
				}
			}

			dep_indices := make([][]int, n_f, context.temp_allocator)
			for i in 0 ..< n_f {
				f := &formulas[i]
				// Collect only the deps that are *also in this batch*
				// (deps already installed are absent from formula_jobs).
				deps := make([dynamic]int, context.temp_allocator)
				for dep_name in f.dependencies {
					if idx, ok := name_to_idx[dep_name]; ok {
						append(&deps, idx)
					}
				}
				when ODIN_OS == .Linux {
					for dep_name in f.uses_from_macos {
						if idx, ok := name_to_idx[dep_name]; ok {
							append(&deps, idx)
						}
					}
				}
				dep_indices[i] = deps[:]
			}

			ok := run_parallel_formula_install(
				formulas[:],
				force_flags[:],
				on_request_flags[:],
				dep_indices[:],
				build_from_source,
			)
			if !ok {
				failed = true
			}
		}
	}

	for job in cask_jobs {
		// One provenance-aware path for plain and forced batch
		// installs alike, holding the per-cask lock across any
		// removal and the install: a forced job must not hand
		// the requested cask to the low-level remover keyed by
		// flattened name, or a same-directory cask from
		// another source loses its Caskroom entry while its
		// extra artifacts remain (see install_fetched_cask).
		if !install_fetched_cask(job.c, job.requested_token, job.force) {
			failed = true
		}
	}

	if failed {
		os.exit(1)
	}
}

run_reinstall :: proc(args: []string) {
    targets := make([dynamic]string, context.temp_allocator)
    dry_run := false

    for a in args {
        if strings.has_prefix(a, "-") {
            if a == "-n" || a == "--dry-run" {
                dry_run = true
            } else {
                fmt.printf("ubrew: unknown reinstall flag '%s'\n", a)
                os.exit(1)
            }
        } else {
            append(&targets, a)
        }
    }

    if len(targets) == 0 {
        fmt.println("Usage: ubrew reinstall [options] <formula> ...")
        os.exit(1)
    }

    if dry_run {
        for t in targets {
            fmt.printf("==> Would reinstall %s\n", t)
        }
        return
    }

    failed := false
    for name in targets {
        if f, err := api.fetch_formula(name); err == nil {
            resolved_name := name
            cloned := false
            if f.name != name {
                resolved_name = strings.clone(f.name)
                cloned = true
            }
            target_version := strings.clone(f.version, context.temp_allocator)
            api.destroy_formula(f)
            // Reinstall removes the keg before installing its
            // replacement, which is not linked until after
            // relocation: preserve patchelf's own tool first (the
            // target version included), or a PATH that resolves it
            // only through the removed keg strands relocation and
            // loses the previously usable tool.
            preserved_tool: Preserved_Tool
            when ODIN_OS == .Linux {
                if resolved_name == "patchelf" {
                    cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, resolved_name)
                    tool, tool_ok := preserve_patchelf_tool(cellar_dir, target_version, fmt.tprintf("%s/cache/tmp", installer.UBREW_ROOT), true)
                    if !tool_ok {
                        fmt.eprintf("Error: could not preserve patchelf from the installed keg before removing it; aborting reinstall\n")
                        failed = true
                        if cloned { delete(resolved_name) }
                        continue
                    }
                    preserved_tool = tool
                }
            }
            if !remove_formula(resolved_name, true) {
                failed = true
                restore_preserved_tool(&preserved_tool)
                if cloned { delete(resolved_name) }
                continue
            }
            if !install_formula_by_name(name, false) {
                failed = true
            }
            restore_preserved_tool(&preserved_tool)
            if cloned { delete(resolved_name) }
        } else if c, cerr := api.fetch_cask(name); cerr == nil {
            if !installer.cask_host_supported(c) {
                // Reject before removal, as in
                // install_cask_by_token: reinstalling an
                // incompatible cask must not delete the working
                // installation first.
                fmt.printf("Error: Cask %s is not supported on this host; leaving it in place\n", name)
                failed = true
            } else if !install_fetched_cask(c, name, true) {
                // Provenance-aware forced replacement under one
                // lock (see install_fetched_cask): a removal that
                // preserved the installed cask — its source
                // metadata unavailable or mismatching — does not
                // install over it.
                failed = true
            }
            api.destroy_cask(c)
        } else {
            fmt.printf("Error: No formula or cask found for: %s\n", name)
            failed = true
        }
    }
    if failed {
        os.exit(1)
    }
}

run_where :: proc(args: []string) {
    if len(args) < 1 {
        fmt.println("Usage: ubrew where <pattern>")
        os.exit(1)
    }

    pattern := strings.to_lower(args[0], context.temp_allocator)
    matches := 0

    // The Cellar and Caskroom are shared with Homebrew and can contain
    // hundreds of unrelated packages. Walking them with os.walker_walk
    // would traverse every file of every package — extremely slow.
    // Instead, list the top-level package directories and only descend
    // into those whose name matches the user's pattern.
    shared_roots := []string{installer.CELLAR_DIR, installer.CASKROOM_DIR}
    for root in shared_roots {
        if !os.is_dir(root) {
            continue
        }
        entries, derr := os.read_directory_by_path(root, -1, context.temp_allocator)
        if derr != nil {
            continue
        }
        for entry in entries {
            if !os.is_dir(entry.fullpath) {
                continue
            }
            pkg_name_lower := strings.to_lower(entry.name, context.temp_allocator)
            if !strings.contains(pkg_name_lower, pattern) {
                continue
            }
            // Match the package directory itself, plus its contents.
            pkg_dir := fmt.tprintf("%s/%s", root, entry.name)
            fmt.println(pkg_dir)
            matches += 1
            w := os.walker_create(pkg_dir)
            defer os.walker_destroy(&w)
            for info in os.walker_walk(&w) {
                hay := strings.to_lower(info.fullpath, context.temp_allocator)
                if strings.contains(hay, pattern) {
                    fmt.println(info.fullpath)
                    matches += 1
                }
            }
        }
    }

    // The prefix bin directory is small and flat — walk it directly.
    bin_root := fmt.tprintf("%s/bin", installer.PREFIX)
    if os.is_dir(bin_root) {
        w := os.walker_create(bin_root)
        defer os.walker_destroy(&w)
        for info in os.walker_walk(&w) {
            hay := strings.to_lower(info.fullpath, context.temp_allocator)
            if strings.contains(hay, pattern) {
                fmt.println(info.fullpath)
                matches += 1
            }
        }
    }

    if matches == 0 {
        fmt.printf("No installed files match '%s'.\n", args[0])
    }
}

command_exists :: proc(tool: string) -> bool {
    cmd := fmt.tprintf("command -v %s >/dev/null 2>&1", tool)
    cmd_cstr := strings.clone_to_cstring(cmd, context.temp_allocator)
    return libc.system(cmd_cstr) == 0
}

check_directories :: proc(warnings: ^[dynamic]string) {
	dirs := []string{
		installer.UBREW_ROOT,
		fmt.tprintf("%s/cache", installer.UBREW_ROOT),
		fmt.tprintf("%s/store", installer.UBREW_ROOT),
		installer.PREFIX,
		installer.CELLAR_DIR,
		installer.CASKROOM_DIR,
		fmt.tprintf("%s/bin", installer.PREFIX),
	}
	for dir in dirs {
		if !os.is_dir(dir) {
			append(warnings, fmt.aprintf("Missing directory: %s", dir))
		}
	}
}

check_tools :: proc(warnings: ^[dynamic]string) {
	tools := []string{"curl", "tar", "unzip", "patchelf"}
	for tool in tools {
		if !command_exists(tool) {
			append(warnings, fmt.aprintf("%s not found in PATH", tool))
		}
	}
}

check_symlinks :: proc(warnings: ^[dynamic]string) {
	check_bin_dir :: proc(bin_dir: string, warnings: ^[dynamic]string) {
		if !os.is_dir(bin_dir) do return
		if infos, err := os.read_directory_by_path(bin_dir, -1, context.allocator); err == nil {
			defer os.file_info_slice_delete(infos, context.allocator)
			for info in infos {
				path := fmt.tprintf("%s/%s", bin_dir, info.name)
				target, link_err := os.read_link(path, context.allocator)
				if link_err != nil {
					continue
				}
				defer delete(target)
				abs := installer.resolve_link_absolute(path, target)
				if !os.exists(abs) {
					append(warnings, fmt.aprintf("Broken symlink: %s -> %s", path, target))
				}
			}
		}
	}

	check_bin_dir(fmt.tprintf("%s/bin", installer.PREFIX), warnings)
	if installer.HOMEBREW_PREFIX != installer.PREFIX {
		check_bin_dir(fmt.tprintf("%s/bin", installer.HOMEBREW_PREFIX), warnings)
	}
}

check_path :: proc(warnings: ^[dynamic]string) {
	path_env := os.get_env("PATH", context.temp_allocator)
	prefix_bin := fmt.tprintf("%s/bin", installer.PREFIX)
	if !strings.contains(path_env, prefix_bin) {
		append(warnings, fmt.aprintf("%s is not in PATH", prefix_bin))
	}
}

run_doctor :: proc(args: []string) {
	list_checks := false
	audit_debug := false
	selected_checks: [dynamic]string
	defer delete(selected_checks)

	for arg in args {
		if arg == "--help" || arg == "-h" {
			fmt.println("Usage: ubrew doctor, dr [--list-checks] [--audit-debug] [diagnostic_check …]\n")
			fmt.println("Check your system for potential problems. Will exit with a non-zero status if any potential problems are found.\n")
			fmt.println("Please note that these warnings are just used to help the Homebrew maintainers with debugging if you file an issue. If everything you use Homebrew for is working fine: please don’t worry or file an issue; just ignore this.\n")
			fmt.println("Options:")
			fmt.println("      --list-checks   List all audit methods, which can be run individually if provided as arguments.")
			fmt.println("  -D, --audit-debug   Enable debugging and profiling of audit methods.")
			os.exit(0)
		} else if arg == "--list-checks" {
			list_checks = true
		} else if arg == "--audit-debug" || arg == "-D" {
			audit_debug = true
		} else if strings.has_prefix(arg, "-") {
			fmt.eprintf("Error: Unknown flag: %s\n", arg)
			os.exit(1)
		} else {
			append(&selected_checks, arg)
		}
	}

	available_checks := []string{
		"check_directories",
		"check_tools",
		"check_symlinks",
		"check_path",
	}

	if list_checks {
		for c in available_checks {
			fmt.println(c)
		}
		os.exit(0)
	}

	// Validate selected checks
	for sel in selected_checks {
		found := false
		for c in available_checks {
			if sel == c {
				found = true
				break
			}
		}
		if !found {
			fmt.eprintf("Error: Unknown diagnostic check: %s\n", sel)
			os.exit(1)
		}
	}

	fmt.println("==> Checking ubrew installation...")

	warnings: [dynamic]string
	defer {
		for w in warnings {
			delete(w)
		}
		delete(warnings)
	}

	run_check :: proc(name: string, audit_debug: bool, warnings: ^[dynamic]string) {
		start := time.now()
		if audit_debug {
			fmt.printf("Debug: Running %s\n", name)
		}

		switch name {
		case "check_directories":
			check_directories(warnings)
		case "check_tools":
			check_tools(warnings)
		case "check_symlinks":
			check_symlinks(warnings)
		case "check_path":
			check_path(warnings)
		}

		if audit_debug {
			elapsed := time.diff(start, time.now())
			secs := f64(elapsed) / f64(time.Second)
			fmt.printf("Debug: %s completed in %.4fs\n", name, secs)
		}
	}

	for c in available_checks {
		should_run := len(selected_checks) == 0
		if !should_run {
			for sel in selected_checks {
				if sel == c {
					should_run = true
					break
				}
			}
		}
		if should_run {
			run_check(c, audit_debug, &warnings)
		}
	}

	if len(warnings) == 0 {
		fmt.println("Your system is ready to brew.")
		os.exit(0)
	} else {
		fmt.println("Please note that these warnings are just used to help the Homebrew maintainers with debugging if you file an issue. If everything you use Homebrew for is working fine: please don’t worry or file an issue; just ignore this.\n")
		for w in warnings {
			fmt.printf("Warning: %s\n", w)
		}
		os.exit(1)
	}
}

print_cleanup_usage :: proc() {
    fmt.println("Usage: ubrew cleanup [options] [formula|cask ...]")
    fmt.println()
    fmt.println("Remove stale lock files and outdated downloads, and remove old versions of installed formulae.")
    fmt.println()
    fmt.println("Options:")
    fmt.println("  --prune <days>             Remove all cache files older than specified days. Use --prune=all to remove everything.")
    fmt.println("  -n, --dry-run              Show what would be removed, but do not actually remove anything.")
    fmt.println("  -s, --scrub                Scrub the cache, including downloads for even the latest versions.")
    fmt.println("  --prune-prefix             Only prune the symlinks and directories from the prefix and remove no other files.")
}

print_cleanup_summary :: proc(dry_run: bool, removed, failed: int) {
    if dry_run {
        fmt.printf("==> Would remove %d item(s).\n", removed)
    } else {
        fmt.printf("==> Removed %d item(s).\n", removed)
    }

    if failed > 0 {
        fmt.printf("==> Failed to remove %d item(s).\n", failed)
        os.exit(1)
    }
}

cleanup_broken_bin_links_and_dirs :: proc(dry_run: bool, removed, failed: ^int) {
    cleanup_broken_links_in_dir :: proc(dir: string, dry_run: bool, removed, failed: ^int) {
        if !os.is_dir(dir) do return
        infos, err := os.read_directory_by_path(dir, -1, context.allocator)
        if err != nil do return
        defer os.file_info_slice_delete(infos, context.allocator)

        for info in infos {
            if info.type == .Directory {
                cleanup_broken_links_in_dir(info.fullpath, dry_run, removed, failed)
                
                // If directory is now empty, remove it (unless it is a root directory)
                if info.fullpath != fmt.tprintf("%s/bin", installer.PREFIX) && info.fullpath != fmt.tprintf("%s/lib", installer.PREFIX) && info.fullpath != fmt.tprintf("%s/include", installer.PREFIX) && info.fullpath != fmt.tprintf("%s/share", installer.PREFIX) &&
                   info.fullpath != fmt.tprintf("%s/bin", installer.HOMEBREW_PREFIX) && info.fullpath != fmt.tprintf("%s/lib", installer.HOMEBREW_PREFIX) && info.fullpath != fmt.tprintf("%s/include", installer.HOMEBREW_PREFIX) && info.fullpath != fmt.tprintf("%s/share", installer.HOMEBREW_PREFIX) {
                    dir_infos, dir_err := os.read_directory_by_path(info.fullpath, -1, context.allocator)
                    if dir_err == nil {
                        defer os.file_info_slice_delete(dir_infos, context.allocator)
                        if len(dir_infos) == 0 {
                            if dry_run {
                                fmt.printf("Would remove empty directory %s\n", info.fullpath)
                                removed^ += 1
                            } else {
                                if r_err := os.remove(info.fullpath); r_err == nil {
                                    fmt.printf("Removed empty directory %s\n", info.fullpath)
                                    removed^ += 1
                                } else {
                                    fmt.printf("Failed to remove empty directory %s: %v\n", info.fullpath, r_err)
                                    failed^ += 1
                                }
                            }
                        }
                    }
                }
            } else {
                target, link_err := os.read_link(info.fullpath, context.allocator)
                if link_err == nil {
                    defer delete(target)
                    abs := installer.resolve_link_absolute(info.fullpath, target)
                    if !os.exists(abs) {
                        if dry_run {
                            fmt.printf("Would remove %s\n", info.fullpath)
                            removed^ += 1
                        } else {
                            if r_err := os.remove(info.fullpath); r_err == nil {
                                fmt.printf("Removed %s\n", info.fullpath)
                                removed^ += 1
                            } else {
                                fmt.printf("Failed to remove %s: %v\n", info.fullpath, r_err)
                                failed^ += 1
                            }
                        }
                    }
                }
            }
        }
    }

    cleanup_broken_links_in_dir(fmt.tprintf("%s/bin", installer.PREFIX), dry_run, removed, failed)
    cleanup_broken_links_in_dir(fmt.tprintf("%s/lib", installer.PREFIX), dry_run, removed, failed)
    cleanup_broken_links_in_dir(fmt.tprintf("%s/include", installer.PREFIX), dry_run, removed, failed)
    cleanup_broken_links_in_dir(fmt.tprintf("%s/share", installer.PREFIX), dry_run, removed, failed)

    if installer.HOMEBREW_PREFIX != installer.PREFIX {
        cleanup_broken_links_in_dir(fmt.tprintf("%s/bin", installer.HOMEBREW_PREFIX), dry_run, removed, failed)
        cleanup_broken_links_in_dir(fmt.tprintf("%s/lib", installer.HOMEBREW_PREFIX), dry_run, removed, failed)
        cleanup_broken_links_in_dir(fmt.tprintf("%s/include", installer.HOMEBREW_PREFIX), dry_run, removed, failed)
        cleanup_broken_links_in_dir(fmt.tprintf("%s/share", installer.HOMEBREW_PREFIX), dry_run, removed, failed)
    }
}

run_cleanup :: proc(args: []string) {
    dry_run := false
    scrub := false
    prune_prefix := false
    prune_days := 120
    prune_all := false
    has_prune_opt := false

    pkg_names := make([dynamic]string, context.temp_allocator)

    i := 0
    for i < len(args) {
        arg := args[i]
        if strings.has_prefix(arg, "-") {
            if arg == "-n" || arg == "--dry-run" {
                dry_run = true
            } else if arg == "-s" || arg == "--scrub" {
                scrub = true
            } else if arg == "--prune-prefix" {
                prune_prefix = true
            } else if strings.has_prefix(arg, "--prune=") {
                val := arg[len("--prune="):]
                has_prune_opt = true
                if val == "all" {
                    prune_all = true
                } else {
                    days, ok := strconv.parse_int(val)
                    if ok {
                        prune_days = days
                    } else {
                        fmt.printf("ubrew cleanup: invalid prune value '%s'\n", val)
                        os.exit(1)
                    }
                }
            } else if arg == "--prune" {
                if i + 1 < len(args) {
                    val := args[i+1]
                    has_prune_opt = true
                    if val == "all" {
                        prune_all = true
                        i += 1
                    } else {
                        days, ok := strconv.parse_int(val)
                        if ok {
                            prune_days = days
                            i += 1
                        } else {
                            fmt.printf("ubrew cleanup: --prune requires an argument\n")
                            os.exit(1)
                        }
                    }
                } else {
                    fmt.printf("ubrew cleanup: --prune requires an argument\n")
                    os.exit(1)
                }
            } else if arg == "-h" || arg == "--help" {
                print_cleanup_usage()
                return
            } else {
                fmt.printf("ubrew: unknown cleanup flag '%s'\n", arg)
                os.exit(1)
            }
        } else {
            append(&pkg_names, arg)
        }
        i += 1
    }

    max_age_env := os.get_env("HOMEBREW_CLEANUP_MAX_AGE_DAYS", context.temp_allocator)
    if !has_prune_opt && max_age_env != "" {
        if val, ok := strconv.parse_int(max_age_env); ok {
            prune_days = val
        }
    }

    removed := 0
    failed := 0

    if prune_prefix {
        cleanup_broken_bin_links_and_dirs(dry_run, &removed, &failed)
        print_cleanup_summary(dry_run, removed, failed)
        return
    }

    pins := read_pins()
    defer destroy_pins(pins)

    get_filename :: proc(path: string) -> string {
        idx := strings.last_index(path, "/")
        if idx < 0 do return path
        return path[idx+1:]
    }

    preserved_shas := make(map[string]bool, context.temp_allocator)
    preserved_filenames := make(map[string]bool, context.temp_allocator)

    installed_formulae := list_installed_formulae()
    defer {
        for f in installed_formulae {
            delete(f.name)
            delete(f.version)
        }
        delete(installed_formulae)
    }
    for f in installed_formulae {
        // Installed version filenames
        // Bottle
        bottle_name := fmt.tprintf("%s-%s.bottle.tar.gz", f.name, f.version)
        preserved_filenames[strings.clone(get_filename(bottle_name), context.temp_allocator)] = true

        // Source extensions
        exts := []string{".tar.gz", ".zip", ".tar.bz2", ".tbz2", ".tar.xz", ".txz", ".tar.zst", ".tar.zstd"}
        for ext in exts {
            src_name := fmt.tprintf("%s-%s-source%s", f.name, f.version, ext)
            preserved_filenames[strings.clone(get_filename(src_name), context.temp_allocator)] = true
        }

        if form, err := api.fetch_formula(f.name); err == nil {
            if form.bottle_sha256 != "" {
                preserved_shas[strings.clone(form.bottle_sha256, context.temp_allocator)] = true
                
                b_name := fmt.tprintf("%s-%s.bottle.tar.gz", form.name, form.version)
                preserved_filenames[strings.clone(get_filename(b_name), context.temp_allocator)] = true
            }
            if form.source_sha256 != "" {
                preserved_shas[strings.clone(form.source_sha256, context.temp_allocator)] = true

                ext := ".tar.gz"
                url := form.source_url
                if strings.has_suffix(url, ".zip") {
                    ext = ".zip"
                } else if strings.has_suffix(url, ".tar.bz2") || strings.has_suffix(url, ".tbz2") {
                    ext = ".tar.bz2"
                } else if strings.has_suffix(url, ".tar.xz") || strings.has_suffix(url, ".txz") {
                    ext = ".tar.xz"
                } else if strings.has_suffix(url, ".tar.zst") || strings.has_suffix(url, ".tar.zstd") {
                    ext = ".tar.zst"
                }
                s_name := fmt.tprintf("%s-%s-source%s", form.name, form.version, ext)
                preserved_filenames[strings.clone(get_filename(s_name), context.temp_allocator)] = true
            }
            api.destroy_formula(form)
        }
    }

    installed_casks := list_installed_casks()
    defer {
        for c in installed_casks {
            delete(c.name)
            delete(c.version)
        }
        delete(installed_casks)
    }
    for c in installed_casks {
        if csk, err := api.fetch_cask(c.name); err == nil {
            if csk.sha256 != "" {
                preserved_shas[strings.clone(csk.sha256, context.temp_allocator)] = true
            }

            // Latest version cask path
            dl_path := installer.cask_download_path(csk)
            dl_name := get_filename(dl_path)
            preserved_filenames[strings.clone(dl_name, context.temp_allocator)] = true

            // Installed version cask path
            orig_version := csk.version
            csk.version = c.version
            inst_dl_path := installer.cask_download_path(csk)
            inst_dl_name := get_filename(inst_dl_path)
            preserved_filenames[strings.clone(inst_dl_name, context.temp_allocator)] = true
            csk.version = orig_version

            api.destroy_cask(csk)
        }
    }

    target_shas := make(map[string]bool, context.temp_allocator)
    target_prefixes := make([dynamic]string, context.temp_allocator)
    if len(pkg_names) > 0 {
        for name in pkg_names {
            append(&target_prefixes, fmt.tprintf("%s-", name))
            append(&target_prefixes, fmt.tprintf("%s_", name))

            if form, err := api.fetch_formula(name); err == nil {
                if form.bottle_sha256 != "" {
                    target_shas[strings.clone(form.bottle_sha256, context.temp_allocator)] = true
                }
                if form.source_sha256 != "" {
                    target_shas[strings.clone(form.source_sha256, context.temp_allocator)] = true
                }
                api.destroy_formula(form)
            }
            if csk, err := api.fetch_cask(name); err == nil {
                if csk.sha256 != "" {
                    target_shas[strings.clone(csk.sha256, context.temp_allocator)] = true
                }
                api.destroy_cask(csk)
            }
        }
    }

    cleanup_file :: proc(path: string, dry_run: bool, removed, failed: ^int) {
        if dry_run {
            fmt.printf("Would remove %s\n", path)
            removed^ += 1
            return
        }
        if err := os.remove(path); err != nil {
            fmt.printf("Failed to remove %s: %v\n", path, err)
            failed^ += 1
            return
        }
        fmt.printf("Removed %s\n", path)
        removed^ += 1
    }

    cleanup_cache_tree :: proc(root: string, dry_run, scrub, prune_all: bool, prune_days: int, preserved_shas, preserved_filenames, target_shas: map[string]bool, target_prefixes: []string, pkg_names: []string, removed, failed: ^int) {
        if !os.is_dir(root) {
            return
        }
        w := os.walker_create(root)
        defer os.walker_destroy(&w)

        now_secs := time.time_to_unix(time.now())
        limit_secs := i64(prune_days) * 24 * 60 * 60

        for info in os.walker_walk(&w) {
            if info.type == .Regular {
                file_secs := time.time_to_unix(info.modification_time)
                is_old := prune_all || (now_secs - file_secs > limit_secs)

                if len(pkg_names) > 0 {
                    is_target := false
                    for pref in target_prefixes {
                        if strings.has_prefix(info.name, pref) {
                            is_target = true
                            break
                        }
                    }
                    if !is_target && info.name in target_shas {
                        is_target = true
                    }
                    if !is_target {
                        continue
                    }
                }

                is_preserved := !prune_all && ((info.name in preserved_shas) || (info.name in preserved_filenames))
                if is_preserved {
                    continue
                }

                should_remove := false
                if scrub {
                    should_remove = true
                } else {
                    should_remove = is_old
                }

                if should_remove {
                    cleanup_file(info.fullpath, dry_run, removed, failed)
                }
            }
        }
    }

    locks_dir := fmt.tprintf("%s/locks", installer.UBREW_ROOT)
    if os.is_dir(locks_dir) {
        if l_infos, l_err := os.read_directory_by_path(locks_dir, -1, context.temp_allocator); l_err == nil {
            for info in l_infos {
                if info.type != .Directory {
                    if len(pkg_names) > 0 {
                        matched := false
                        for name in pkg_names {
                            if strings.has_prefix(info.name, name) {
                                matched = true
                                break
                            }
                        }
                        if !matched do continue
                    }
                    cleanup_file(info.fullpath, dry_run, &removed, &failed)
                }
            }
        }
    }

    cleanup_cache_tree(fmt.tprintf("%s/cache", installer.UBREW_ROOT), dry_run, scrub, prune_all, prune_days, preserved_shas, preserved_filenames, target_shas, target_prefixes[:], pkg_names[:], &removed, &failed)

    _, h_entries := history.load(context.temp_allocator)

    cellar := installer.CELLAR_DIR
    if os.is_dir(cellar) {
        if cellar_infos, cellar_err := os.read_directory_by_path(cellar, -1, context.temp_allocator); cellar_err == nil {
            for info in cellar_infos {
                if info.type != .Directory do continue
                formula_name := info.name

                // Cellar is shared with Homebrew. Ubrew only prunes old
                // versions of formulae it has a history record for — we
                // never delete versions maintained by Homebrew on its
                // own. The latest-version and pinned-version guards
                // already prevent us from breaking anything either
                // tool cares about; this gate is purely "don't touch a
                // package Homebrew is managing alone."
                if !(formula_name in h_entries) do continue

                if len(pkg_names) > 0 {
                    matched := false
                    for name in pkg_names {
                        if name == formula_name {
                            matched = true
                            break
                        }
                    }
                    if !matched do continue
                }

                formula_dir := fmt.tprintf("%s/%s", cellar, formula_name)
                if v_infos, v_err := os.read_directory_by_path(formula_dir, -1, context.temp_allocator); v_err == nil {
                    versions := make([dynamic]string, context.temp_allocator)
                    for v_info in v_infos {
                        if v_info.type == .Directory && is_version_dir(v_info.name) {
                            append(&versions, strings.clone(v_info.name, context.temp_allocator))
                        }
                    }

                    if len(versions) > 1 {
                        latest_version := ""
                        for ver in versions {
                            if latest_version == "" {
                                latest_version = ver
                            } else {
                                if compare_versions(ver, latest_version) == .GT {
                                    latest_version = ver
                                }
                            }
                        }

                        pinned_ver := ""
                        if pins != nil && is_pinned(pins, formula_name) {
                            opt_link := fmt.tprintf("%s/opt/%s", installer.PREFIX, formula_name)
                            if target, err := os.read_link(opt_link, context.temp_allocator); err == nil {
                                idx := strings.last_index(target, "/")
                                pinned_ver = idx < 0 ? target : target[idx+1:]
                            } else {
                                pinned_ver = latest_version
                            }
                        }

						// brew parity: `brew cleanup` never removes the
						// currently linked keg. The Cellar is shared, so
						// Homebrew's linked-keg record may point at any keg
						// here; deleting it would leave a dangling record
						// that aborts every later `brew upgrade`.
						linked_ver := installer.linked_keg_record_version(formula_name)

						for ver in versions {
							if ver == latest_version do continue
							if ver == pinned_ver do continue
							if ver == linked_ver {
								fmt.printf("Skipping %s/%s (currently linked keg)\n", formula_name, ver)
								continue
							}

                            old_ver_dir := fmt.tprintf("%s/%s", formula_dir, ver)
                            if dry_run {
                                fmt.printf("Would remove %s\n", old_ver_dir)
                                removed += 1
                            } else {
                                if r_err := os.remove_all(old_ver_dir); r_err == nil {
                                    fmt.printf("Removed %s\n", old_ver_dir)
                                    removed += 1
                                } else {
                                    fmt.printf("Failed to remove %s: %v\n", old_ver_dir, r_err)
                                    failed += 1
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    print_cleanup_summary(dry_run, removed, failed)
}

run_nuke :: proc(args: []string) {
    force := false
    for arg in args {
        if arg == "--yes" || arg == "-y" {
            force = true
        }
    }

    fmt.println("\n\x1b[31;1m  WARNING: This will completely remove ubrew and all installed packages.\x1b[0m\n")
    fmt.println("  The following will be deleted:")
	fmt.println(" - /opt/ubrew (all packages, cache, and staged binaries)")
	fmt.println(" - ~/.local/bin/ubrew (ubrew binary, if exists)")
	fmt.printf(" - %s (formulae installed by ubrew)\n", installer.CELLAR_DIR)
	fmt.printf(" - %s (casks installed by ubrew)\n\n", installer.CASKROOM_DIR)
	fmt.println("  \x1b[33;1mNote: Cellar and Caskroom are shared with Homebrew. Removing them\n  will also remove any Homebrew-managed packages.\x1b[0m\n")

    if !force {
        fmt.print("  Type \x1b[1myes\x1b[0m to confirm: ")
        
        buf: [64]u8
        n, read_err := os.read(os.stdin, buf[:])
        if read_err != nil {
            fmt.println("\nubrew: failed to read input")
            os.exit(1)
        }
        
        input := strings.trim_space(string(buf[:n]))
        if input != "yes" {
            fmt.println("\n  Aborted.")
            return
        }
    }

    fmt.println("\n==> Removing ubrew...")

	// 1. Remove /opt/ubrew
	fmt.println(" Removing /opt/ubrew...")
	cmd_rm_prefix := "rm -rf /opt/ubrew"
	cmd_rm_prefix_cstr := strings.clone_to_cstring(cmd_rm_prefix, context.temp_allocator)
	if libc.system(cmd_rm_prefix_cstr) != 0 {
		fmt.println("ubrew: failed to remove /opt/ubrew")
	}

    // 2. Remove ~/.local/bin/ubrew
    fmt.println("  Removing ~/.local/bin/ubrew...")
    home_dir := os.get_env("HOME", context.temp_allocator)
    if home_dir != "" {
        ubrew_bin_path := fmt.tprintf("%s/.local/bin/ubrew", home_dir)
        if os.is_file(ubrew_bin_path) {
            os.remove(ubrew_bin_path)
        }
    }

    // 3. Remove Cellar and Caskroom (shared with Homebrew — require extra confirmation)
    remove_shared := false
    if !force {
        fmt.printf("  The Cellar (%s) and Caskroom (%s) are shared with Homebrew.\n", installer.CELLAR_DIR, installer.CASKROOM_DIR)
        fmt.print("  Remove them too? This will destroy ALL Homebrew packages. Type \x1b[1myes\x1b[0m to confirm: ")
        buf2: [64]u8
        n2, _ := os.read(os.stdin, buf2[:])
        input2 := strings.trim_space(string(buf2[:n2]))
        remove_shared = input2 == "yes"
    }
    if remove_shared {
        fmt.printf("  Removing %s...\n", installer.CELLAR_DIR)
        cmd_rm_cellar := fmt.tprintf("rm -rf %s", installer.CELLAR_DIR)
        cmd_rm_cellar_cstr := strings.clone_to_cstring(cmd_rm_cellar, context.temp_allocator)
        if libc.system(cmd_rm_cellar_cstr) != 0 {
            fmt.println("  Warning: failed to remove Cellar")
        }
        fmt.printf("  Removing %s...\n", installer.CASKROOM_DIR)
        cmd_rm_caskroom := fmt.tprintf("rm -rf %s", installer.CASKROOM_DIR)
        cmd_rm_caskroom_cstr := strings.clone_to_cstring(cmd_rm_caskroom, context.temp_allocator)
        if libc.system(cmd_rm_caskroom_cstr) != 0 {
            fmt.println("  Warning: failed to remove Caskroom")
        }
    } else {
        fmt.printf("  Skipped (formulae/casks remain in %s and %s)\n", installer.CELLAR_DIR, installer.CASKROOM_DIR)
    }

    fmt.println("\n\x1b[32;1m  ubrew has been removed.\x1b[0m\n")
}

run_tap :: proc(args: []string) {
	if len(args) == 0 {
		taps := tap.read_taps()
		defer {
			for t in taps {
				tap.destroy_read_tap_entry(t)
			}
			delete(taps)
		}
		if len(taps) == 0 {
			fmt.println("No tapped repositories.")
		} else {
			for t in taps {
				trusted_str := " (trusted)" if tap.tap_is_trusted(t.name) else " (untrusted)"
				if len(t.url) > 0 {
					fmt.printf("%s\t%s%s\n", t.name, t.url, trusted_str)
				} else {
					fmt.printf("%s%s\n", t.name, trusted_str)
				}
			}
		}
		return
	}

	tap_name := args[0]
	if tap_name == "add" {
		if len(args) < 2 {
			fmt.println("Usage: ubrew tap add <user/repo> [url]")
			os.exit(1)
		}
		url := ""
		if len(args) >= 3 {
			url = args[2]
		}
		if !tap.tap_add(args[1], url) {
			os.exit(1)
		}
		return
	}

	if tap_name == "remove" {
		if len(args) < 2 {
			fmt.println("Usage: ubrew tap remove <user/repo>")
			os.exit(1)
		}
		if !tap.tap_remove(args[1]) {
			os.exit(1)
		}
		return
	}

	if tap_name == "trust" {
		if len(args) < 2 {
			fmt.println("Usage: ubrew tap trust <user/repo>")
			os.exit(1)
		}
		run_trust(args[1:])
		return
	}

	if tap_name == "untrust" {
		if len(args) < 2 {
			fmt.println("Usage: ubrew tap untrust <user/repo>")
			os.exit(1)
		}
		run_untrust(args[1:])
		return
	}

	if tap_name == "migrate" {
		run_tap_migrate(args[1:])
		return
	}

	// Backward-compat: `ubrew tap user/repo [url]` (no subcommand)
	url := ""
	if len(args) >= 2 {
		url = args[1]
	}
	if !tap.tap_add(tap_name, url) {
		os.exit(1)
	}
}

run_untap :: proc(args: []string) {
	if len(args) < 1 {
		fmt.println("Usage: ubrew untap <user/repo>")
		os.exit(1)
	}

	tap_name := args[0]
	if tap_name == "remove" {
		if len(args) < 2 {
			fmt.println("Usage: ubrew untap remove <user/repo>")
			os.exit(1)
		}
		if !tap.tap_remove(args[1]) {
			os.exit(1)
		}
		return
	}

	if !tap.tap_remove(tap_name) {
		os.exit(1)
	}
}

// ── ubrew tap migrate (TAP-INTEROP-MIGRATION.md Phase 4) ──

// run_tap_migrate converts ubrew's fetch-based tap state into shared
// Library/Taps git clones: it ensures a clone exists for every non-homebrew/*
// tap, removes now-stale Contents-API probe files, repairs trusted_taps.txt
// (dropping entries that are not valid user/repo names), and with --brewfile
// reconciles the tap set against the repo Brewfile. -n / --dry-run prints
// the plan without writing anything.
run_tap_migrate :: proc(args: []string) {
	dry_run := false
	use_brewfile := false
	for a in args {
		if a == "-n" || a == "--dry-run" {
			dry_run = true
		} else if a == "--brewfile" {
			use_brewfile = true
		} else {
			fmt.printf("Error: unknown option '%s'\n", a)
			fmt.println("Usage: ubrew tap migrate [-n|--dry-run] [--brewfile]")
			os.exit(1)
		}
	}

	if tap.mode() != .Shared {
		fmt.println("Nothing to migrate: no Homebrew install with a Library/Taps directory was found (standalone mode).")
		fmt.println("Taps stay in ubrew's fetch-based cache at $UBREW_ROOT/cache/taps.")
		return
	}

	// Rows only, not the merged view: migration must see pre-shared state
	// recorded in taps.txt even when the clone does not exist yet (the
	// merged read_taps view filters those out in shared mode).
	taps := tap.read_taps_rows()
	defer {
		for t in taps {
			tap.destroy_read_tap_entry(t)
		}
		delete(taps)
	}

	would_clone := 0
	cloned := 0
	failed := 0
	removed_files := 0

	// Serialize the destructive clone/re-clone mutations below against
	// concurrent tap add/remove/git-pull from other ubrew processes (the
	// same advisory lock run_update and tap_add/tap_remove use; fcntl locks
	// are per-process so tap_add/remove re-locking inside --brewfile is safe).
	mig_lock_fd, mig_lock_ok := tap.shared_tap_lock()
	if !mig_lock_ok {
		fmt.println("Error: Could not lock the shared taps directory for migration.")
		return
	}
	defer posix.close(mig_lock_fd)

	// 1. Ensure a clone exists for every non-homebrew/* tap.
	fmt.println("==> Checking shared Library/Taps clones")
	for entry in taps {
		if strings.has_prefix(entry.name, "homebrew/") do continue
		dest := tap.shared_tap_dir(entry.name)
		if os.is_dir(fmt.tprintf("%s/.git", dest)) {
			fmt.printf("  [ok] %s -> %s\n", entry.name, dest)
			continue
		}
		if dry_run {
			fmt.printf("  [would clone] %s -> %s\n", entry.name, dest)
			would_clone += 1
			continue
		}
		if tap.ensure_shared_clone(entry.name, entry.url) {
			fmt.printf("  [cloned] %s -> %s\n", entry.name, dest)
			cloned += 1
		} else {
			fmt.printf("  [failed] %s (see warning above)\n", entry.name)
			failed += 1
		}
	}

	// 2. Remove stale Contents-API probe state for taps that now live as
	//    clones (Formula_listing.json + .hit sidecar). The Formula/ mirror
	//    dir is kept: clone reads write through to it on demand.
	fmt.println("==> Removing stale probe caches")
	// Merged view so taps just added in step 1 / step 4 (clones without
	// taps.txt rows) are covered too.
	taps_now := tap.read_taps()
	defer {
		for t in taps_now {
			tap.destroy_read_tap_entry(t)
		}
		delete(taps_now)
	}
	for entry in taps_now {
		if strings.has_prefix(entry.name, "homebrew/") do continue
		dest := tap.shared_tap_dir(entry.name)
		if !os.is_dir(fmt.tprintf("%s/.git", dest)) do continue
		cache_dir := fmt.tprintf("%s/%s", tap.TAPS_CACHE_DIR, entry.name)
		if !os.is_dir(cache_dir) do continue

		listing := fmt.tprintf("%s/Formula_listing.json", cache_dir)
		hit := fmt.tprintf("%s/Formula_listing.hit", cache_dir)
		paths := []string{listing, hit}
		for path in paths {
			if !os.is_file(path) do continue
			if dry_run {
				fmt.printf("  [would remove] %s\n", path)
			} else {
				_ = os.remove(path)
				fmt.printf("  [removed] %s\n", path)
			}
			removed_files += 1
		}
	}

	// 3. Repair trusted_taps.txt: drop entries that are not valid user/repo
	//    tap names (e.g. the corrupted "https:/..." line).
	trusted := tap.trusted_taps_load()
	defer {
		for n in trusted {
			delete(n)
		}
		delete(trusted)
	}
	bad := make([dynamic]string, context.temp_allocator)
	defer delete(bad)
	for n in trusted {
		if !tap.is_valid_tap_name(n) {
			append(&bad, n)
		}
	}
	if len(bad) > 0 {
		fmt.println("==> Repairing trusted_taps.txt")
		if dry_run {
			for n in bad {
				fmt.printf("  [would drop] %q\n", n)
			}
		} else {
			clean := make([dynamic]string, context.allocator)
			defer {
				for n in clean {
					delete(n)
				}
				delete(clean)
			}
			for n in trusted {
				if tap.is_valid_tap_name(n) {
					append(&clean, strings.clone(n, context.allocator))
				}
			}
			tap.trusted_taps_save(clean)
			for n in bad {
				fmt.printf("  [dropped] %q\n", n)
			}
		}
	}

	// 4. Reconcile against the repo Brewfile (desired tap set).
	if use_brewfile {
		bf_path := get_brewfile_path("", false)
		entries, ok := parse_brewfile(bf_path)
		if !ok {
			fmt.printf("Error: could not read Brewfile at %s\n", bf_path)
			os.exit(1)
		}
		defer {
			for e in entries {
				delete(e.kind)
				delete(e.name)
				delete(e.url)
			}
			delete(entries)
		}

		desired := make([dynamic]Brewfile_Entry, context.temp_allocator)
		defer delete(desired)
		for e in entries {
			if e.kind == "tap" {
				append(&desired, e)
			}
		}

		fmt.println("==> Reconciling with Brewfile")
		for d in desired {
			in_set := false
			for t in taps_now {
				if t.name == d.name {
					in_set = true
					break
				}
			}
			if in_set do continue
			if dry_run {
				fmt.printf("  [would tap] %s (from Brewfile)\n", d.name)
				would_clone += 1
				continue
			}
			if tap.tap_add(d.name, "") {
				// Trust a tap only when the Brewfile entry explicitly marks
				// it trusted; third-party taps stay untrusted otherwise.
				if d.trusted {
					tap.tap_trust(d.name)
				}
				if os.is_dir(fmt.tprintf("%s/.git", tap.shared_tap_dir(d.name))) {
					fmt.printf("  [tapped] %s (from Brewfile)\n", d.name)
					cloned += 1
				} else {
					fmt.printf("  [tapped, no clone] %s (from Brewfile)\n", d.name)
					failed += 1
				}
			} else {
				fmt.printf("  [failed] %s (from Brewfile)\n", d.name)
				failed += 1
			}
		}

		// Extras: taps present but not listed in the Brewfile (informational).
		for t in taps_now {
			if strings.has_prefix(t.name, "homebrew/") do continue
			in_desired := false
			for d in desired {
				if d.name == t.name {
					in_desired = true
					break
				}
			}
			if !in_desired {
				fmt.printf("  [extra] %s (tapped but not in Brewfile)\n", t.name)
			}
		}
	}

	if dry_run {
		fmt.printf("Dry run: would clone %d tap(s), remove %d stale cache file(s). No changes made.\n", would_clone, removed_files)
	} else {
		fmt.printf("Migrated: %d tap(s) cloned, %d failed, %d stale cache file(s) removed.\n", cloned, failed, removed_files)
	}
}

get_dir_size :: proc(root: string) -> (files_count: int, total_size: i64) {
	if !os.is_dir(root) {
		return 0, 0
	}
	w := os.walker_create(root)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type == .Regular {
			files_count += 1
			total_size += info.size
		}
	}
	return
}

format_bytes :: proc(bytes: i64, allocator := context.temp_allocator) -> string {
	if bytes < 1024 {
		return fmt.aprintf("%dB", bytes, allocator = allocator)
	} else if bytes < 1024 * 1024 {
		return fmt.aprintf("%.1fKB", f64(bytes) / 1024, allocator = allocator)
	} else if bytes < 1024 * 1024 * 1024 {
		return fmt.aprintf("%.1fMB", f64(bytes) / (1024 * 1024), allocator = allocator)
	} else {
		return fmt.aprintf("%.1fGB", f64(bytes) / (1024 * 1024 * 1024), allocator = allocator)
	}
}

format_commas :: proc(num: int, allocator := context.temp_allocator) -> string {
	s := fmt.aprintf("%d", num, allocator = allocator)
	if len(s) <= 3 {
		return s
	}
	runes := make([dynamic]byte, allocator)
	for i := 0; i < len(s); i += 1 {
		if i > 0 && (len(s) - i) % 3 == 0 {
			append(&runes, ',')
		}
		append(&runes, s[i])
	}
	return string(runes[:])
}

parse_comma_int :: proc(s: string) -> int {
	cleaned, _ := strings.replace_all(s, ",", "", context.temp_allocator)
	val, _ := strconv.parse_int(cleaned)
	return val
}

open_url_in_browser :: proc(url: string) {
	fmt.printf("Opening %s\n", url)
	if command_exists("xdg-open") {
		platform.exec_cmd("xdg-open", []string{"xdg-open", url})
	} else if command_exists("open") {
		platform.exec_cmd("open", []string{"open", url})
	}
}

open_github_page :: proc(name: string, is_cask: bool) {
	url: string
	parts := strings.split(name, "/", context.temp_allocator)
	if len(parts) == 3 {
		user := parts[0]
		repo := parts[1]
		pkg_name := parts[2]
		if is_cask {
			url = fmt.tprintf("https://github.com/%s/homebrew-%s/blob/master/Casks/%s.rb", user, repo, pkg_name)
		} else {
			url = fmt.tprintf("https://github.com/%s/homebrew-%s/blob/master/Formula/%s.rb", user, repo, pkg_name)
		}
	} else {
		first_char := ""
		if len(name) > 0 {
			first_char = name[0:1]
		}
		if is_cask {
			url = fmt.tprintf("https://github.com/Homebrew/homebrew-cask/blob/master/Casks/%s/%s.rb", first_char, name)
		} else {
			url = fmt.tprintf("https://github.com/Homebrew/homebrew-core/blob/master/Formula/%s/%s.rb", first_char, name)
		}
	}
	open_url_in_browser(url)
}

print_target_analytics :: proc(name: string, is_cask: bool) {
	if is_cask {
		c, err := api.fetch_cask(name)
		if err != nil {
			fmt.eprintf("Error: Failed to fetch cask metadata for %s: %v\n", name, err)
			os.exit(1)
		}
		api.destroy_cask(c)
	} else {
		f, err := api.fetch_formula(name)
		if err != nil {
			fmt.eprintf("Error: Failed to fetch formula metadata for %s: %v\n", name, err)
			os.exit(1)
		}
		api.destroy_formula(f)
	}

	cache_path: string
	if is_cask {
		cache_path = fmt.tprintf("%s/cask-%s.json", api.API_CACHE_DIR, name)
	} else {
		cache_path = fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, name)
	}

	data, read_err := os.read_entire_file(cache_path, context.temp_allocator)
	if read_err != nil {
		fmt.printf("No analytics data available for %s.\n", name)
		return
	}

	val, json_err := json.parse(data)
	if json_err != nil {
		fmt.printf("No analytics data available for %s.\n", name)
		return
	}
	defer json.destroy_value(val)

	obj, ok := val.(json.Object)
	if !ok {
		fmt.printf("No analytics data available for %s.\n", name)
		return
	}

	analytics_val, has_analytics := obj["analytics"]
	if !has_analytics {
		fmt.printf("No analytics data available for %s.\n", name)
		return
	}

	analytics_obj, is_obj := analytics_val.(json.Object)
	if !is_obj {
		fmt.printf("No analytics data available for %s.\n", name)
		return
	}

	get_count :: proc(analytics_obj: json.Object, cat: string, days: string, name: string) -> int {
		cat_val, ok1 := analytics_obj[cat]
		if !ok1 do return 0
		cat_obj, ok2 := cat_val.(json.Object)
		if !ok2 do return 0
		days_val, ok3 := cat_obj[days]
		if !ok3 do return 0
		days_obj, ok4 := days_val.(json.Object)
		if !ok4 do return 0

		total := 0
		for k, v in days_obj {
			if k == name || strings.has_prefix(k, fmt.tprintf("%s ", name)) {
				if val, ok5 := v.(json.Integer); ok5 {
					total += int(val)
				} else if val_f, ok6 := v.(json.Float); ok6 {
					total += int(val_f)
				}
			}
		}
		return total
	}

	installs_30d  := get_count(analytics_obj, "install", "30d", name)
	installs_90d  := get_count(analytics_obj, "install", "90d", name)
	installs_365d := get_count(analytics_obj, "install", "365d", name)

	req_30d  := get_count(analytics_obj, "install_on_request", "30d", name)
	req_90d  := get_count(analytics_obj, "install_on_request", "90d", name)
	req_365d := get_count(analytics_obj, "install_on_request", "365d", name)

	err_30d  := get_count(analytics_obj, "build_error", "30d", name)
	err_90d  := get_count(analytics_obj, "build_error", "90d", name)
	err_365d := get_count(analytics_obj, "build_error", "365d", name)

	fmt.printf("%s: %s installs (30 days), %s installs (90 days), %s installs (365 days)\n",
		name, format_commas(installs_30d), format_commas(installs_90d), format_commas(installs_365d))
	fmt.printf("  30-day: %s (%s on-request), %d build errors\n",
		format_commas(installs_30d), format_commas(req_30d), err_30d)
	fmt.printf("  90-day: %s (%s on-request), %d build errors\n",
		format_commas(installs_90d), format_commas(req_90d), err_90d)
	fmt.printf("  365-day: %s (%s on-request), %d build errors\n",
		format_commas(installs_365d), format_commas(req_365d), err_365d)
}

print_cask :: proc(c: cask.Cask) {
	fmt.println("========================================")
	fmt.printf("Token:    %s\n", c.token)
	fmt.printf("Name:     %s\n", c.name)
	fmt.printf("Version:  %s\n", c.version)
	fmt.printf("URL:      %s\n", c.url)
	fmt.printf("SHA256:   %s\n", c.sha256)
	fmt.printf("Homepage: %s\n", c.homepage)
	fmt.println("========================================")

	if len(c.artifacts) > 0 {
		fmt.println("Artifacts:")
		for art in c.artifacts {
			switch a in art {
			case cask.App_Artifact:
				fmt.printf(" [App] %s\n", a.name)
			case cask.Font_Artifact:
				fmt.printf(" [Font] %s\n", a.name)
			case cask.Binary_Artifact:
				fmt.printf(" [Bin] %s -> %s\n", a.source, a.target)
			case cask.Wallpaper_Artifact:
				fmt.printf(" [Wallpaper] %s\n", a.glob)
			case cask.AppImage_Artifact:
				fmt.printf(" [AppImage] %s -> %s\n", a.source, a.target)
			case cask.Generic_Artifact:
				fmt.printf(" [Artifact] %s -> %s\n", a.source, a.target)
			}
		}
	}

	caskroom_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, c.token)
	if os.is_dir(caskroom_dir) {
		if f_infos, err := os.read_directory_by_path(caskroom_dir, -1, context.temp_allocator); err == nil {
			latest_version := ""
			for info in f_infos {
				if os.is_dir(info.fullpath) && info.name > latest_version {
					latest_version = info.name
				}
			}
			if latest_version != "" {
				version_path := fmt.tprintf("%s/%s", caskroom_dir, latest_version)
				files_count, total_size := get_dir_size(version_path)
				fmt.printf("Installed: %s (%s files, %s)\n",
					version_path, format_commas(files_count), format_bytes(total_size))
			}
		}
	}
}

print_formula :: proc(f: formula.Formula) {
	fmt.println("========================================")
	fmt.printf("Name:     %s\n", f.name)
	fmt.printf("Desc:     %s\n", f.desc)
	fmt.printf("Version:  %s\n", f.version)
	if len(f.bottle_url) > 0 {
		fmt.printf("Bottle:   %s\n", f.bottle_url)
	}
	if f.bottle_size > 0 {
		fmt.printf("Download Size: %s\n", api.format_bytes_human(f.bottle_size))
	}
	if f.installed_size > 0 {
		fmt.printf("Installed Size: %s\n", api.format_bytes_human(f.installed_size))
	}
	if len(f.bottle_sha256) > 0 {
		fmt.printf("Bottle SHA256: %s\n", f.bottle_sha256)
	}
	if len(f.source_url) > 0 {
		fmt.printf("URL:      %s\n", f.source_url)
	}
	if len(f.source_sha256) > 0 {
		fmt.printf("SHA256:   %s\n", f.source_sha256)
	}
	if f.keg_only {
		reason := f.keg_only_reason != "" ? f.keg_only_reason : "provided by OS / conflicting"
		fmt.printf("Keg-only: yes (%s)\n", reason)
	}
	fmt.println("========================================")

	cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f.name)
	if os.is_dir(cellar_dir) {
		if f_infos, err := os.read_directory_by_path(cellar_dir, -1, context.temp_allocator); err == nil {
			latest_version := ""
			for info in f_infos {
				if os.is_dir(info.fullpath) && info.name > latest_version {
					latest_version = info.name
				}
			}
			if latest_version != "" {
				version_path := fmt.tprintf("%s/%s", cellar_dir, latest_version)
				files_count, total_size := get_dir_size(version_path)
				fmt.printf("Installed: %s (%s files, %s)\n",
					version_path, format_commas(files_count), format_bytes(total_size))
			}
		}
	}
}


// ── upgrade helpers ──

Upgrade_Item :: struct {
 	name: string, // requested/display name
 	lookup_name: string, // resolved metadata identity (casks: see cask_upgrade_lookup_token)
 	old_version: string,
 	new_version: string,
 	is_cask: bool,
 	// Casks only: the exact Caskroom directory selected for
 	// upgrade and its selection-time fingerprint, revalidated
 	// at removal so a concurrent replacement is not deleted.
 	cask_installed_name: string,
 	cask_fingerprint: string,
 }
 
 Order :: enum {
 	LT,
 	EQ,
 	GT,
 }
 
 next_version_segment :: proc(s: string, pos: ^int) -> (string, bool) {
 	if pos^ >= len(s) {
 		return "", false
 	}
 	start := pos^
 	for pos^ < len(s) {
 		c := s[pos^]
 		if c == '.' || c == '_' {
 			seg := s[start:pos^]
 			pos^ += 1 // skip delimiter
 			return seg, true
 		}
 		pos^ += 1
 	}
 	return s[start:pos^], true
 }
 
// version_segment_split separates a version segment into its leading
// digit run and the remaining suffix, so "1a" compares as (1, "a"):
// numeric prefixes order numerically before suffixes are considered.
version_segment_split :: proc(seg: string) -> (num, suffix: string) {
	i := 0
	for i < len(seg) && seg[i] >= '0' && seg[i] <= '9' {
		i += 1
	}
	return seg[:i], seg[i:]
}

// compare_version_numbers orders two digit strings numerically without
// parsing, so arbitrarily long runs cannot overflow. Empty means 0.
compare_version_numbers :: proc(a, b: string) -> Order {
	ia, ib := 0, 0
	for ia < len(a) && a[ia] == '0' { ia += 1 }
	for ib < len(b) && b[ib] == '0' { ib += 1 }
	ta, tb := a[ia:], b[ib:]
	if len(ta) != len(tb) {
		if len(ta) < len(tb) { return .LT }
		return .GT
	}
	if ta == tb { return .EQ }
	if ta < tb { return .LT }
	return .GT
}

// compare_version_segments orders single segments by (numeric prefix,
// suffix): "1" < "1a" < "2" < "10", and "1.1.1a" lands between "1.1.1"
// and "1.1.2". This is a total order, so version sorting stays a strict
// weak ordering.
compare_version_segments :: proc(a, b: string) -> Order {
	anum, asuf := version_segment_split(a)
	bnum, bsuf := version_segment_split(b)
	if ord := compare_version_numbers(anum, bnum); ord != .EQ {
		return ord
	}
	if asuf == bsuf { return .EQ }
	if asuf < bsuf { return .LT }
	return .GT
}

 // sort_version_strings orders version strings numerically segment by
// segment; plain lexicographic sort puts "2.0" after "10.0".
sort_version_strings :: proc(list: []string) {
	slice.sort_by(list, proc(a, b: string) -> bool {
		return compare_versions(a, b) == .LT
	})
}

// strip_version_prefix removes a leading v/V when it prefixes a digit
// ("v2.0" is version 2.0, as is_version_dir accepts); a bare letter
// start ("version1") is left alone.
strip_version_prefix :: proc(v: string) -> string {
	if len(v) > 1 && (v[0] == 'v' || v[0] == 'V') && v[1] >= '0' && v[1] <= '9' {
		return v[1:]
	}
	return v
}

// is_head_version reports whether a version names a HEAD keg
// (`HEAD` / `HEAD-<rev>`), as is_version_dir accepts.
is_head_version :: proc(v: string) -> bool {
	return v == "HEAD" || strings.has_prefix(v, "HEAD-")
}

compare_versions :: proc(a_in, b_in: string) -> Order {
	a := strip_version_prefix(a_in)
	b := strip_version_prefix(b_in)
	if a == b { return .EQ }
	// A HEAD keg is built from the tip of upstream, newer than any
	// stable release: ranking it below a numeric version (its
	// segment has no numeric prefix) hides an explicitly requested
	// HEAD keg behind an older dependency keg in latest-keg
	// selection, and autoremove then deletes the whole rack.
	// Two HEAD kegs order lexically by revision.
	if is_head_version(a) || is_head_version(b) {
		if is_head_version(a) && is_head_version(b) {
			return .LT if a < b else .GT
		}
		return .GT if is_head_version(a) else .LT
	}
 
 	pos_a := 0
 	pos_b := 0
 
 	for {
 		seg_a, ok_a := next_version_segment(a, &pos_a)
 		seg_b, ok_b := next_version_segment(b, &pos_b)
 
 		if !ok_a && !ok_b {
 			return .EQ
 		}
 
 		sa := seg_a if ok_a else ""
 		sb := seg_b if ok_b else ""
 
 		if !ok_a {
 			// An empty segment ("1.") counts as zero, like an
 			// explicit trailing ".0"; a non-numeric segment
 			// still ranks above the exhausted side.
 			if len(sb) == 0 {
 				continue
 			}
 			// Only a bare digit run can be a trailing zero:
 			// parse_u64 would also accept 0x0/0o0/0b0 as zero,
 			// making 1.0 == 1.0.0x0 while the segment comparator
 			// ranks 1.0.0 < 1.0.0x0 (non-transitive ordering).
 			num_b, suffix_b := version_segment_split(sb)
 			if suffix_b != "" || compare_version_numbers(num_b, "") == .GT {
 				return .LT
 			}
 			continue
 		}
 
 		if !ok_b {
 			if len(sa) == 0 {
 				continue
 			}
 			num_a, suffix_a := version_segment_split(sa)
 			if suffix_a != "" || compare_version_numbers(num_a, "") == .GT {
 				return .GT
 			}
 			continue
 		}
 
 		if ord := compare_version_segments(sa, sb); ord != .EQ {
 			return ord
 		}
 	}
 }
 
 is_newer :: proc(a, b: string) -> bool {
 	return compare_versions(a, b) == .GT
 }
 
 normalize_version :: proc(v: string) -> string {
 	trimmed := strings.trim_space(v)
 	if len(trimmed) > 0 && (trimmed[0] == 'v' || trimmed[0] == 'V') {
 		return trimmed[1:]
 	}
 	return trimmed
 }

 // is_version_dir returns true if the directory name looks like a version
 // string (starts with a digit, or with 'v'/'V' followed by a digit).
 // This prevents non-version directories (e.g. package-name subdirectories
 // inside Cellar/<pkg>/) from being treated as version entries in the
 // cleanup version-pruning logic.
 is_version_dir :: proc(name: string) -> bool {
 	if len(name) == 0 do return false
 	if name[0] >= '0' && name[0] <= '9' do return true
 	if (name[0] == 'v' || name[0] == 'V') && len(name) > 1 && name[1] >= '0' && name[1] <= '9' {
 		return true
 	}
 	// Casks with `version :latest` install into `<token>/latest`.
 	if name == "latest" do return true
 	// HEAD kegs install into `<name>/HEAD-<rev>`.
 	if strings.has_prefix(name, "HEAD") do return true
 	return false
 }
 
 is_update_available :: proc(current, latest: string) -> bool {
 	cur_norm := normalize_version(current)
 	lat_norm := normalize_version(latest)
 	if len(cur_norm) == 0 || len(lat_norm) == 0 {
 		return false
 	}
 	return is_newer(lat_norm, cur_norm)
 }
 
 Installed_Pkg :: struct {
 	name: string,
 	version: string,
 	is_cask: bool,
 }
 
 list_installed_formulae :: proc() -> [dynamic]Installed_Pkg {
	pkgs := make([dynamic]Installed_Pkg, context.allocator)
	cellar := installer.CELLAR_DIR
	ccellar := strings.clone_to_cstring(cellar, context.temp_allocator)
	dirp := posix.opendir(ccellar)
	if dirp == nil do return pkgs
	defer posix.closedir(dirp)

	for {
		ent := posix.readdir(dirp)
		if ent == nil do break
		cname := cstring(&ent.d_name[0])
		pkg_name_base := strings.clone(string(cname), context.temp_allocator)
		if pkg_name_base == "." || pkg_name_base == ".." || strings.has_prefix(pkg_name_base, ".") {
			continue
		}
		if ent.d_type != .DIR && ent.d_type != .UNKNOWN {
			continue
		}
		v_dir := fmt.tprintf("%s/%s", cellar, pkg_name_base)
		if ent.d_type == .UNKNOWN && !os.is_dir(v_dir) {
			continue
		}

		cv_dir := strings.clone_to_cstring(v_dir, context.temp_allocator)
		v_dirp := posix.opendir(cv_dir)
		if v_dirp == nil do continue

		latest_ver := ""
		for {
			v_ent := posix.readdir(v_dirp)
			if v_ent == nil do break
			vcname := cstring(&v_ent.d_name[0])
			ver_name := string(vcname)
			if ver_name == "." || ver_name == ".." || strings.has_prefix(ver_name, ".") {
				continue
			}
			if (v_ent.d_type == .DIR || v_ent.d_type == .UNKNOWN) && is_version_dir(ver_name) {
				if v_ent.d_type == .UNKNOWN {
					ver_path := fmt.tprintf("%s/%s", v_dir, ver_name)
					if !os.is_dir(ver_path) do continue
				}
				if latest_ver == "" || is_newer(ver_name, latest_ver) {
					latest_ver = strings.clone(ver_name, context.temp_allocator)
				}
			}
		}
		posix.closedir(v_dirp)

		if latest_ver != "" {
			keg_dir := fmt.tprintf("%s/%s", v_dir, latest_ver)
			pkg_name := pkg_name_base
			if receipt, ok := installer.read_install_receipt(keg_dir, context.temp_allocator); ok {
				if len(receipt.tap) > 0 && receipt.tap != "homebrew/core" {
					pkg_name = fmt.tprintf("%s/%s", receipt.tap, pkg_name_base)
				}
			}
			append(&pkgs, Installed_Pkg{
				name = strings.clone(pkg_name, context.allocator),
				version = strings.clone(latest_ver, context.allocator),
				is_cask = false,
			})
		}
	}
	return pkgs
}

list_installed_casks :: proc() -> [dynamic]Installed_Pkg {
	return list_installed_casks_in(installer.CASKROOM_DIR)
}

// list_installed_casks_in is list_installed_casks against an explicit
// Caskroom. Metadata-only installs (valid .metadata caskfile, no
// visible version dir) count, matching cask_dir_is_installed /
// cask_entry_installed_dir: bundle install/check must agree on them.
list_installed_casks_in :: proc(caskroom: string) -> [dynamic]Installed_Pkg {
	pkgs := make([dynamic]Installed_Pkg, context.allocator)
	ccaskroom := strings.clone_to_cstring(caskroom, context.temp_allocator)
	dirp := posix.opendir(ccaskroom)
	if dirp == nil do return pkgs
	defer posix.closedir(dirp)

	for {
		ent := posix.readdir(dirp)
		if ent == nil do break
		cname := cstring(&ent.d_name[0])
		pkg_name_base := strings.clone(string(cname), context.temp_allocator)
		if pkg_name_base == "." || pkg_name_base == ".." || strings.has_prefix(pkg_name_base, ".") {
			continue
		}
		if ent.d_type != .DIR && ent.d_type != .UNKNOWN {
			continue
		}
		v_dir := fmt.tprintf("%s/%s", caskroom, pkg_name_base)
		if ent.d_type == .UNKNOWN && !os.is_dir(v_dir) {
			continue
		}

		cv_dir := strings.clone_to_cstring(v_dir, context.temp_allocator)
		v_dirp := posix.opendir(cv_dir)
		if v_dirp == nil do continue

		latest_ver := ""
		for {
			v_ent := posix.readdir(v_dirp)
			if v_ent == nil do break
			vcname := cstring(&v_ent.d_name[0])
			ver_name := string(vcname)
			if ver_name == "." || ver_name == ".." || strings.has_prefix(ver_name, ".") {
				continue
			}
			if (v_ent.d_type == .DIR || v_ent.d_type == .UNKNOWN) && is_version_dir(ver_name) {
				if v_ent.d_type == .UNKNOWN {
					ver_path := fmt.tprintf("%s/%s", v_dir, ver_name)
					if !os.is_dir(ver_path) do continue
				}
				if latest_ver == "" || is_newer(ver_name, latest_ver) {
					latest_ver = strings.clone(ver_name, context.temp_allocator)
				}
			}
		}
		posix.closedir(v_dirp)

		if latest_ver == "" {
			meta_vers := get_all_versions_cask(pkg_name_base, caskroom)
			// get_all_versions_cask returns only per-directory-valid
			// candidates (numeric, populated named, or metadata
			// versions); the cask_dir_is_installed gate keeps a stray
			// directory from listing as installed regardless.
			if len(meta_vers) > 0 && cask_dir_is_installed(v_dir, pkg_name_base) {
				latest_ver = strings.clone(meta_vers[len(meta_vers) - 1], context.temp_allocator)
			}
			for v in meta_vers {
				delete(v, context.allocator)
			}
			delete(meta_vers)
		}
		if latest_ver != "" {
			append(&pkgs, Installed_Pkg{
				name = strings.clone(pkg_name_base, context.allocator),
				version = strings.clone(latest_ver, context.allocator),
				is_cask = true,
			})
		}
	}
	return pkgs
}
 
 

// ── run_outdated (Phase 1: warm cache) ──

Outdated_Item :: struct {
	name:               string,
	installed_versions: []string,
	current_version:    string,
	is_cask:            bool,
	pinned:             bool,
	pinned_version:     string,
}

get_installed_versions :: proc(parent_dir, name: string) -> []string {
	versions := make([dynamic]string, context.allocator)
	v_dir := fmt.tprintf("%s/%s", parent_dir, name)
	if fd, err := os.open(v_dir); err == nil {
		defer os.close(fd)
		if infos, rerr := os.read_directory_by_path(v_dir, -1, context.temp_allocator); rerr == nil {
			for info in infos {
				if info.type == .Directory {
					append(&versions, strings.clone(info.name, context.allocator))
				}
			}
		}
	}
	return versions[:]
}

matches_target :: proc(pkg_name: string, targets: []string) -> bool {
	if len(targets) == 0 do return true
	for t in targets {
		if t == pkg_name do return true
		suffix := fmt.tprintf("/%s", pkg_name)
		if strings.has_suffix(t, suffix) do return true
	}
	return false
}

run_outdated :: proc(args: []string) {
	formula_only := false
	cask_only := false
	quiet := false
	verbose := false
	json_version := 0 // 0 = no JSON, 1 = v1, 2 = v2
	min_version := ""
	opt_greedy := false
	opt_greedy_latest := false
	opt_greedy_auto_updates := false
	targets := make([dynamic]string, context.temp_allocator)

	i := 0
	for i < len(args) {
		arg := args[i]
		if strings.has_prefix(arg, "-") {
			if arg == "--formula" || arg == "--formulae" {
				formula_only = true
			} else if arg == "--cask" || arg == "--casks" {
				cask_only = true
			} else if arg == "-q" || arg == "--quiet" {
				quiet = true
			} else if arg == "-v" || arg == "--verbose" {
				verbose = true
			} else if arg == "--json" {
				json_version = 1
			} else if arg == "--json=v1" {
				json_version = 1
			} else if arg == "--json=v2" {
				json_version = 2
			} else if arg == "--minimum-version" {
				if i + 1 < len(args) {
					min_version = args[i+1]
					i += 1
				} else {
					fmt.println("Error: --minimum-version requires an argument")
					os.exit(1)
				}
			} else if arg == "-g" || arg == "--greedy" {
				opt_greedy = true
			} else if arg == "--greedy-latest" {
				opt_greedy_latest = true
			} else if arg == "--greedy-auto-updates" {
				opt_greedy_auto_updates = true
			} else if arg == "--fetch-HEAD" {
				// accepted but ignored
			} else {
				fmt.printf("ubrew: unknown outdated flag '%s'\n", arg)
				os.exit(1)
			}
		} else {
			append(&targets, arg)
		}
		i += 1
	}

	greedy_env := os.get_env("HOMEBREW_UPGRADE_GREEDY", context.temp_allocator)
	greedy_default := len(greedy_env) > 0
	greedy_latest := opt_greedy || opt_greedy_latest || greedy_default
	greedy_auto_updates := opt_greedy || opt_greedy_auto_updates || greedy_default

	installed_formulae := list_installed_formulae()
	defer {
		for f in installed_formulae {
			delete(f.name)
			delete(f.version)
		}
		delete(installed_formulae)
	}

	installed_casks := list_installed_casks()
	defer {
		for c in installed_casks {
			delete(c.name)
			delete(c.version)
		}
		delete(installed_casks)
	}

	pins := read_pins()
	defer destroy_pins(pins)

	outdated_items := make([dynamic]Outdated_Item, context.temp_allocator)

	// Quick catalog version pre-check from SQLite search-index.db (instant, zero network)
	formula_names_to_query := make([dynamic]string, context.temp_allocator)
	cask_tokens_to_query := make([dynamic]string, context.temp_allocator)
	if !cask_only {
		for pkg in installed_formulae {
			if matches_target(pkg.name, targets[:]) && !strings.contains(pkg.name, "/") {
				append(&formula_names_to_query, pkg.name)
			}
		}
	}
	if !formula_only {
		for pkg in installed_casks {
			if matches_target(pkg.name, targets[:]) && !strings.contains(pkg.name, "/") {
				append(&cask_tokens_to_query, pkg.name)
			}
		}
	}

	cat_formula_versions := api.search_db_lookup_formula_versions(formula_names_to_query[:], context.temp_allocator)
	cat_cask_versions := api.search_db_lookup_cask_versions(cask_tokens_to_query[:], context.temp_allocator)

	cellar_dir := installer.CELLAR_DIR
	caskroom_dir := installer.CASKROOM_DIR

	if !cask_only {
		for pkg in installed_formulae {
			if !matches_target(pkg.name, targets[:]) do continue

			is_outdated := false
			latest_ver := ""
			if min_version != "" {
				latest_ver = strings.clone(min_version, context.temp_allocator)
				is_outdated = is_update_available(pkg.version, min_version)
			} else if cat_ver, found := cat_formula_versions[pkg.name]; found {
				latest_ver = cat_ver
				is_outdated = is_update_available(pkg.version, cat_ver)
			} else {
				f, err := api.fetch_formula(pkg.name)
				if err == nil {
					latest_ver = strings.clone(f.version, context.temp_allocator)
					is_outdated = is_update_available(pkg.version, f.version)
					api.destroy_formula(f)
				}
			}

			if is_outdated {
				p_ver := get_installed_versions(cellar_dir, pkg.name)
				if len(p_ver) == 0 {
					p_ver = []string{pkg.version}
				}
				pinned := is_pinned(pins, pkg.name)
				pinned_version := pinned ? pkg.version : ""
				append(&outdated_items, Outdated_Item{
					name = strings.clone(pkg.name, context.temp_allocator),
					installed_versions = p_ver,
					current_version = latest_ver,
					is_cask = false,
					pinned = pinned,
					pinned_version = strings.clone(pinned_version, context.temp_allocator),
				})
			}
		}
	}

	if !formula_only {
		for pkg in installed_casks {
			if !matches_target(pkg.name, targets[:]) do continue

			is_outdated := false
			latest_ver := ""
			cat_ver, in_cat := cat_cask_versions[pkg.name]

			if min_version != "" {
				latest_ver = strings.clone(min_version, context.temp_allocator)
				is_outdated = is_update_available(pkg.version, min_version)
			} else if in_cat && cat_ver != "latest" && !greedy_auto_updates && !greedy_latest &&
			          !is_update_available(pkg.version, cat_ver) {
				// Catalog confirms the installed version is current; safe
				// to skip the network fetch regardless of auto_updates.
				latest_ver = cat_ver
				is_outdated = false
			} else {
				c, err := api.fetch_cask(pkg.name)
				if err == nil {
					latest_ver = strings.clone(c.version, context.temp_allocator)
					if c.version == "latest" {
						if greedy_latest {
							is_outdated = true
						}
					} else if c.auto_updates {
						if greedy_auto_updates {
							is_outdated = is_update_available(pkg.version, c.version)
						}
					} else {
						is_outdated = is_update_available(pkg.version, c.version)
					}
					api.destroy_cask(c)
				}
			}

			if is_outdated {
				p_ver := get_installed_versions(caskroom_dir, pkg.name)
				if len(p_ver) == 0 {
					p_ver = []string{pkg.version}
				}
				pinned := is_pinned(pins, pkg.name)
				pinned_version := pinned ? pkg.version : ""
				append(&outdated_items, Outdated_Item{
					name = strings.clone(pkg.name, context.temp_allocator),
					installed_versions = p_ver,
					current_version = latest_ver,
					is_cask = true,
					pinned = pinned,
					pinned_version = strings.clone(pinned_version, context.temp_allocator),
				})
			}
		}
	}

	if json_version == 1 {
		fmt.println("[")
		for item, idx in outdated_items {
			comma := idx < len(outdated_items) - 1 ? "," : ""
			fmt.printf("  \"%s\"%s\n", item.name, comma)
		}
		fmt.println("]")
	} else if json_version == 2 {
		fmt.println("{")
		fmt.println("  \"formulae\": [")
		first_formula := true
		for item in outdated_items {
			if item.is_cask do continue
			if !first_formula do fmt.println(",")
			first_formula = false
			
			fmt.println("    {")
			fmt.printf("      \"name\": \"%s\",\n", item.name)
			fmt.print("      \"installed_versions\": [")
			for ver, v_idx in item.installed_versions {
				if v_idx > 0 do fmt.print(", ")
				fmt.printf("\"%s\"", ver)
			}
			fmt.println("],")
			fmt.printf("      \"current_version\": \"%s\",\n", item.current_version)
			pinned_str := item.pinned ? "true" : "false"
			fmt.printf("      \"pinned\": %s,\n", pinned_str)
			if item.pinned {
				fmt.printf("      \"pinned_version\": \"%s\"\n", item.pinned_version)
			} else {
				fmt.println("      \"pinned_version\": null")
			}
			fmt.print("    }")
		}
		if !first_formula do fmt.println("")
		fmt.println("  ],")
		fmt.println("  \"casks\": [")
		first_cask := true
		for item in outdated_items {
			if !item.is_cask do continue
			if !first_cask do fmt.println(",")
			first_cask = false
			
			fmt.println("    {")
			fmt.printf("      \"name\": \"%s\",\n", item.name)
			fmt.print("      \"installed_versions\": [")
			for ver, v_idx in item.installed_versions {
				if v_idx > 0 do fmt.print(", ")
				fmt.printf("\"%s\"", ver)
			}
			fmt.println("],")
			fmt.printf("      \"current_version\": \"%s\"\n", item.current_version)
			fmt.print("    }")
		}
		if !first_cask do fmt.println("")
		fmt.println("  ]")
		fmt.println("}")
	} else {
		print_version_info := verbose || (!quiet && os.is_tty(os.stdout))
		if print_version_info && len(outdated_items) > 0 {

			// Section headers (Homebrew parity) — TTY/verbose only
			f_count := 0
			c_count := 0
			for item in outdated_items {
				if item.is_cask { c_count += 1 } else { f_count += 1 }
			}

			if f_count > 0 {
				fmt.println("==> Outdated Formulae")
				for item in outdated_items {
					if item.is_cask do continue
					joined_versions := strings.join(item.installed_versions, ", ", context.temp_allocator)
					fmt.printf("%s (%s) < %s\n", item.name, joined_versions, item.current_version)
				}
			}

			if c_count > 0 {
				if f_count > 0 do fmt.println("")
				fmt.println("==> Outdated Casks")
				for item in outdated_items {
					if !item.is_cask do continue
					joined_versions := strings.join(item.installed_versions, ", ", context.temp_allocator)
					fmt.printf("%s (%s) < %s (cask)\n", item.name, joined_versions, item.current_version)
				}
			}

			// Summary trailer (Homebrew parity)
			fmt.println("")
			if f_count > 0 {
				word := f_count == 1 ? "formula" : "formulae"
				fmt.printf("You have %d outdated %s installed.\n", f_count, word)
			}
			if c_count > 0 {
				word := c_count == 1 ? "cask" : "casks"
				fmt.printf("You have %d outdated %s installed.\n", c_count, word)
			}
			fmt.println("You can upgrade them with ubrew upgrade")
			fmt.println("or list them with ubrew outdated.")

		} else {

			// Bare names for non-verbose / piped output (script-friendly)
			for item in outdated_items {
				fmt.println(item.name)
			}
		}
	}
}
// ── run_update (Phase 1: HTTP/2 parallel) ──

// maybe_auto_update runs a quiet, freshness-gated `update --auto-update`
// before install/upgrade commands, mirroring Homebrew's auto-update. It is a
// no-op when HOMEBREW_NO_AUTO_UPDATE is set or when running in a
// non-interactive CI environment (no TTY). run_update's own freshness gate
// (default 24h, HOMEBREW_AUTO_UPDATE_SECS) decides whether anything is
// actually downloaded, so this is cheap in the common case.
maybe_auto_update :: proc() -> bool {
	// Homebrew semantics: setting HOMEBREW_NO_AUTO_UPDATE to ANY non-empty
	// value disables auto-update.
	if no_auto := os.get_env("HOMEBREW_NO_AUTO_UPDATE", context.temp_allocator); len(no_auto) > 0 {
		return true
	}
	// Non-interactive CI: skip to avoid surprising network traffic
	if ci := os.get_env("CI", context.temp_allocator); ci != "" && !os.is_tty(os.stdout) {
		return true
	}

	db_path := fmt.tprintf("%s/db/upstream.json", installer.UBREW_ROOT)
	if fi, err := os.stat(db_path, context.temp_allocator); err == nil {
		now_sec := time.time_to_unix(time.now())
		mod_sec := time.time_to_unix(fi.modification_time)
		fresh_secs: i64 = 86400
		if aus := os.get_env("HOMEBREW_AUTO_UPDATE_SECS", context.temp_allocator); aus != "" {
			if parsed, ok := strconv.parse_i64(aus); ok {
				fresh_secs = parsed
			}
		}
		if now_sec - mod_sec < fresh_secs {
			return true
		}
	}

	// Returns false when the freshness-gated refresh could not establish a
	// complete metadata snapshot (see run_update's W8 atomicity rule); the
	// caller must refuse to continue rather than run against indeterminate
	// API state.
	return run_update([]string{"--auto-update"})
}

// ── run_update (Phase 1: HTTP/2 parallel) ──

// git_head_short returns the short HEAD SHA of a repo directory, or "" when
// the repo is missing/unreadable. Used to detect whether a `git pull`
// actually advanced the clone (Homebrew only lists taps with new commits as
// "Updated").
git_head_short :: proc(dir: string) -> string {
	buf := make([]u8, 64, context.temp_allocator)
	out, _ := platform.exec_cmd_capture("git", []string{"git", "-C", dir, "rev-parse", "--short", "HEAD"}, buf)
	return strings.trim_space(out)
}

// git_pull_ff_only runs `git pull --ff-only --quiet` inside a shared-mode tap
// clone. Returns true when the pull succeeded (including "already up to date").
git_pull_ff_only :: proc(dir: string) -> bool {
	// Tap remotes are public and this runs non-interactively (before
	// install/upgrade and during shared-mode updates). Keep the pull from
	// blocking forever: abort the transfer once it stops making progress,
	// cap the connect phase, and never fall back to an interactive
	// credential prompt — the `true` ask-pass helper reports no
	// credentials instead of hanging on the terminal.
	// Single-job legacy pull: same non-interactive ssh transport and
	// cancellation forwarding as the batch backends.
	jobs := []Pull_Job{{name = dir, dest = dir}}
	results := run_tap_pulls_legacy(jobs, 1, context.temp_allocator)
	return len(results) == 1 && results[0]
}

run_update :: proc(args: []string) -> bool {
	auto_update := false
	force := false
	verbose := false
	debug := false

	for a in args {
		if a == "--auto-update" {
			auto_update = true
		} else if a == "-f" || a == "--force" {
			force = true
		} else if a == "-v" || a == "--verbose" {
			verbose = true
		} else if a == "-d" || a == "--debug" {
			debug = true
		} else {
			fmt.printf("ubrew: unknown update flag '%s'\n", a)
			os.exit(1)
		}
	}

	platform.GLOBAL_DEBUG = debug

	// W8 atomicity: false means the API lists snapshot was NOT established
	// (partial or failed refresh). Callers that auto-update (install/upgrade)
	// must refuse to continue in that case. Starts true: a no-op refresh
	// (freshness gate) or pure-tap refresh is not a snapshot failure.
	snapshot_complete := true

	fmt.println("==> Updating ubrew...")

	skip_git := auto_update && !force
	ubrew_git_dir := installer.UBREW_ROOT
	if !skip_git && os.is_dir(fmt.tprintf("%s/.git", ubrew_git_dir)) {
		if verbose {
			fmt.println("Checking directory: .git")
			fmt.println("Performing git operations...")
		}
		branch_bytes, berr := os.read_entire_file(fmt.tprintf("%s/.git/HEAD", ubrew_git_dir), context.temp_allocator)
		has_upstream := false
		if berr == nil {
			s := strings.trim_space(string(branch_bytes))
			if strings.has_prefix(s, "ref: refs/heads/") {
				name := s[len("ref: refs/heads/"):]
				prefixes := []string{fmt.tprintf("%s/.git/refs/remotes/origin/", ubrew_git_dir), fmt.tprintf("%s/.git/refs/remotes/upstream/", ubrew_git_dir)}
				for prefix in prefixes {
					if os.is_file(fmt.tprintf("%s%s", prefix, name)) {
						has_upstream = true
						break
					}
				}
			}
		}
		if has_upstream {
			fmt.println("==> Updating git repository...")
			sha_buf: [64]u8
			rev_args := []string{"git", "-C", ubrew_git_dir, "rev-parse", "--short", "HEAD"}
			old_sha, _ := platform.exec_cmd_capture("git", rev_args, sha_buf[:])
			old_sha = strings.trim_space(old_sha)
			cmd := []string{"git", "-C", ubrew_git_dir, "pull"}
			_ = platform.exec_cmd("git", cmd)
			new_sha_buf: [64]u8
			new_sha, _ := platform.exec_cmd_capture("git", rev_args, new_sha_buf[:])
			new_sha = strings.trim_space(new_sha)
			if old_sha != "" && new_sha != "" && old_sha != new_sha {
				fmt.printf("==> Updated ubrew from %s to %s.\n", old_sha, new_sha)
			}
		}
	}

	skip_api := false
	if auto_update && !force {
		db_path := fmt.tprintf("%s/db/upstream.json", installer.UBREW_ROOT)
		if fi, err := os.stat(db_path, context.temp_allocator); err == nil {
			now_sec := time.time_to_unix(time.now())
			mod_sec := time.time_to_unix(fi.modification_time)
			// Freshness window: default 24h, overridable via
			// HOMEBREW_AUTO_UPDATE_SECS (seconds), matching Homebrew.
			fresh_secs: i64 = 86400
			if aus := os.get_env("HOMEBREW_AUTO_UPDATE_SECS", context.temp_allocator); aus != "" {
				if parsed, ok := strconv.parse_i64(aus); ok {
					fresh_secs = parsed
				}
			}
			if now_sec - mod_sec < fresh_secs {
				skip_api = true
			}
		}
	}

	if skip_api {
		if verbose {
			fmt.println("API lists and upstream registry are fresh; skipping download.")
		}
	} else {
		taps := tap.read_taps()
		defer {
			for t in taps {
				tap.destroy_read_tap_entry(t)
			}
			delete(taps)
		}

		temp_file_formula := ""
		temp_file_cask := ""
		temp_file_upstream := ""
		rebuild_index := false

		if verbose {
			fmt.printf("Checking directory: %s/db\n", installer.UBREW_ROOT)
		}
		fmt.println("==> Refreshing Homebrew API lists and taps...")

		urls := make([dynamic]string, context.temp_allocator)
		out_files := make([dynamic]string, context.temp_allocator)
		// url_tap_indices[i] is the job_taps index urls[i] probes, so
		// per-transfer outcomes can be attributed to their tap.
		url_tap_indices := make([dynamic]int, context.temp_allocator)
		defer {
			delete(urls)
			delete(out_files)
			delete(url_tap_indices)
		}

		token := platform.get_gh_token()
		headers := make([dynamic]string, context.temp_allocator)
		defer delete(headers)
		if token != "" {
			append(&headers, fmt.tprintf("Authorization: Bearer %s", token))
		}

		// 1. Download formula.json + cask.json with ETag in a single curl
		//    process using --next, saving one fork/exec per call.
		_ = os.make_directory_all(api.API_CACHE_DIR, os.perm(0o755))
		etag_file_f := fmt.tprintf("%s.etag", api.FORMULA_LIST_CACHE)
		etag_file_c := fmt.tprintf("%s.etag", api.CASK_LIST_CACHE)

		temp_f1, err1 := os.create_temp_file(api.API_CACHE_DIR, "ubrew_formula_list_*.json")
		if err1 == nil {
			temp_file_formula = strings.clone(os.name(temp_f1), context.allocator)
			os.close(temp_f1)
		}
		temp_f2, err2 := os.create_temp_file(api.API_CACHE_DIR, "ubrew_cask_list_*.json")
		if err2 == nil {
			temp_file_cask = strings.clone(os.name(temp_f2), context.allocator)
			os.close(temp_f2)
		}

		// W8: record per-list transfer outcomes for the atomicity gate
		// below. A zero-byte staging file is only a genuine 304 "no-op" when
		// the transfer that produced it finished cleanly (curl exit 0); a
		// failed transfer leaves that list indeterminate and must abort the
		// snapshot commit.
		formula_transfer_ok := false
		cask_transfer_ok := false

		if temp_file_formula != "" && temp_file_cask != "" {
			_, batch_written, batch_cmd_ok := api.fetch_etag_batch(
				[]string{api.formula_list_url(), api.cask_list_url()},
				[]string{temp_file_formula, temp_file_cask},
				[]string{etag_file_f, etag_file_c},
				headers[:])
			// curl --next runs both transfers inside one process, so a single
			// exit code gates both staging files. --fail-early (inside
			// fetch_etag_batch) makes that exit code truthful: the process
			// dies on the FIRST failed transfer instead of reporting the
			// last URL's status, so a failed formula list can never be
			// masked by a successful cask list.
			formula_transfer_ok = batch_cmd_ok
			cask_transfer_ok = batch_cmd_ok
			delete(batch_written)
		} else {
			// Fallback: sequential if temp file creation failed, keeping the
			// same per-list transfer accounting.
			if temp_file_formula != "" {
				if f_written, f_ok := api.fetch_single_with_etag(api.formula_list_url(), temp_file_formula, etag_file_f, headers[:]); f_ok {
					formula_transfer_ok = true
					if f_written {
						rebuild_index = true
					}
				}
			}
			if temp_file_cask != "" {
				if c_written, c_ok := api.fetch_single_with_etag(api.cask_list_url(), temp_file_cask, etag_file_c, headers[:]); c_ok {
					cask_transfer_ok = true
					if c_written {
						rebuild_index = true
					}
				}
			}
		}

		// Unwrap the JWS envelopes in place so the temp files contain the raw
		// JSON arrays — but ONLY when the JWS endpoints are actually active
		// (UBREW_NO_VERIFY_JWS override). The default unsigned endpoints
		// already return plain arrays, so the unwrap step is skipped and the
		// cache is never fed marked-up JWS data.
		//
		// Track extraction success per list: if unwrapping fails we remove
		// the ETag sidecar (forcing a fresh download next time) and skip the
		// diff and cache-promotion steps for that list so we don't operate
		// on corrupt or envelope data.
		jws_mode := api.jws_override_active()
		if jws_mode {
			fmt.println("Warning: UBREW_NO_VERIFY_JWS is set — metadata is being fetched from the signed JWS endpoints WITHOUT signature verification.")
		}
		formula_payload_ok := temp_file_formula == ""
		cask_payload_ok := temp_file_cask == ""
		if temp_file_formula != "" {
			if fi, fi_err := os.stat(temp_file_formula, context.temp_allocator); fi_err == nil && fi.size > 0 {
				if jws_mode {
					formula_payload_ok = api.extract_jws_in_place(temp_file_formula)
				} else {
					formula_payload_ok = true // unsigned endpoint: plain array, no unwrap needed
				}
				if !formula_payload_ok {
					_ = os.remove(etag_file_f)
					fmt.println("Warning: failed to unwrap formula.jws.json payload")
				}
			} else {
				formula_payload_ok = true // 304: nothing to unwrap
			}
		}
		if temp_file_cask != "" {
			if fi, fi_err := os.stat(temp_file_cask, context.temp_allocator); fi_err == nil && fi.size > 0 {
				if jws_mode {
					cask_payload_ok = api.extract_jws_in_place(temp_file_cask)
				} else {
					cask_payload_ok = true // unsigned endpoint: plain array, no unwrap needed
				}
				if !cask_payload_ok {
					_ = os.remove(etag_file_c)
					fmt.println("Warning: failed to unwrap cask.jws.json payload")
				}
			} else {
				cask_payload_ok = true // 304: nothing to unwrap
			}
		}

		// 3. Download upstream.json sequentially (separate from tap probes
		//    because -z / --time-cond would apply globally in --parallel mode
		//    and cause GitHub API probes to return 304 Not Modified).
		_ = os.make_directory_all(fmt.tprintf("%s/db", installer.UBREW_ROOT), os.perm(0o755))
		db_path := fmt.tprintf("%s/db/upstream.json", installer.UBREW_ROOT)
		temp_f3, terr3 := os.create_temp_file(fmt.tprintf("%s/db", installer.UBREW_ROOT), "ubrew_upstream_*.json")
		if terr3 == nil {
			temp_file_upstream = strings.clone(os.name(temp_f3), context.allocator)
			os.close(temp_f3)
			upstream_url := "https://raw.githubusercontent.com/rjallais/ubrew/main/registry/upstream.json"
			z_files := []string{}
			if os.is_file(db_path) {
				z_files = make([]string, 1, context.temp_allocator)
				z_files[0] = db_path
			}
			tmp_urls := make([]string, 1, context.temp_allocator)
			tmp_out := make([]string, 1, context.temp_allocator)
			tmp_urls[0] = upstream_url
			tmp_out[0] = temp_file_upstream
			if !http.fetch_parallel(tmp_urls, tmp_out, nil, z_files) {
				_ = os.remove(temp_file_upstream)
				delete(temp_file_upstream)
				temp_file_upstream = ""
			}
		}

		// 4. Add tap Formula_listing.json requests
		job_taps := make([dynamic]^tap.Tap, context.allocator)
		defer {
			for t in job_taps {
				tap.destroy_tap(t^)
				free(t)
			}
			delete(job_taps)
		}
		suffixes := []string{"/contents/Formula", "/contents"}
		TAP_LISTING_MAX_AGE :: 3600 // 1 hour, matches fetch_tap_listing_cached

		// Tap-update accounting. Declared before the loop so the shared-mode
		// git-pull branch above can populate them; the standalone probe
		// pipeline fills them during promotion.
		updated_tap_names := make([dynamic]string, 0, len(taps), context.temp_allocator)
		failed_tap_names := make([dynamic]string, 0, len(taps), context.temp_allocator)

		// Serialize git pulls against concurrent tap add/remove from other
		// ubrew processes (advisory lock; brew itself does not honor it).
		tap_lock_fd: posix.FD
		have_tap_lock := false
		if tap.mode() == .Shared {
			if fd, ok := tap.shared_tap_lock(); ok {
				tap_lock_fd = fd
				have_tap_lock = true
			}
		}
		defer {
			if have_tap_lock {
				posix.close(tap_lock_fd)
			}
		}

		if tap.mode() == .Shared {
			// Shared mode: taps are git clones inside brew's Library/Taps.
			// Pull every trusted clone CONCURRENTLY with a bounded fan-out —
			// a sequential loop of `git pull --ff-only` costs one full remote
			// fetch per tap (~1-2 s each), easily 10-15 s for a dozen taps.
			// homebrew/core & homebrew/cask are API-only and never cloned.
			Shared_Pull_Job :: struct {
				name:   string,
				dest:   string,
				before: string, // pre-pull HEAD short sha
			}
			pulls := make([dynamic]Shared_Pull_Job, 0, len(taps), context.temp_allocator)
			for entry in taps {
				if strings.has_prefix(entry.name, "homebrew/") {
					if verbose {
						fmt.printf("  [skip] tap %s is API-based, skipping\n", entry.name)
					}
					continue
				}
				if !tap.tap_is_trusted(entry.name) {
					if verbose {
						fmt.printf("  [skip] tap %s is untrusted, skipping pull\n", entry.name)
					}
					continue
				}
				dest := tap.shared_tap_dir(entry.name)
				if !os.is_dir(fmt.tprintf("%s/.git", dest)) {
					if verbose {
						fmt.printf("  [skip] tap %s has no local clone, skipping pull\n", entry.name)
					}
					continue
				}
				// Skip redundant git pull + rev-parse when a prior ubrew pull
				// succeeded recently (< 5 min). Uses a dedicated stamp file so
				// a failed pull or unrelated `git fetch` never suppresses retry.
				TAP_PULL_MAX_AGE :: 300
				if fi, ferr := os.stat(fmt.tprintf("%s/.git/ubrew_last_pull", dest), context.temp_allocator); ferr == nil {
					mod_sec := time.time_to_unix(fi.modification_time)
					age := time.time_to_unix(time.now()) - mod_sec
					if age >= 0 && age < TAP_PULL_MAX_AGE && !force {
						if verbose {
							fmt.printf("  [cache] tap %s was pulled recently, skipping pull\n", entry.name)
						}
						continue
					}
				}
				already_queued := false
				for p in pulls {
					if p.dest == dest {
						already_queued = true
						break
					}
				}
				if already_queued do continue

				append(&pulls, Shared_Pull_Job{
					name   = entry.name,
					dest   = dest,
					before = git_head_short(dest),
				})
			}

			// Fan out the pulls with bounded concurrency. Two backends:
			// TINA-supervised (default; non-blocking spawn + WNOHANG reap
			// under an isolate, see tap_pull.odin) or the legacy windowed
			// fork/wait loop (UBREW_TINA_PULLS=0). Both saturate the
			// (mostly network-bound) git fetches the same way: hosts with
			// fewer cores still work fine since the children sleep in
			// network I/O, and GitHub throttles concurrent fetches to a
			// handful anyway.
			pull_concurrency := 16
			// Conservative freshness stamp: a tap that finishes early
			// must not gain a fresh timestamp only after a slow sibling
			// drains the batch (up to the ten-minute deadline), or the
			// next update would skip it past the 300 s window. Stamp
			// successes with the batch start instead.
			pull_batch_start := time.now()
			pull_ok := make([]bool, len(pulls), context.temp_allocator)
			if tina_pulls_enabled() && len(pulls) > 0 {
				pull_jobs := make([]Pull_Job, len(pulls), context.temp_allocator)
				for job, i in pulls {
					pull_jobs[i] = Pull_Job{name = job.name, dest = job.dest}
				}
				tina_pull_results, tina_active := run_tap_pulls_tina(pull_jobs, pull_concurrency, context.temp_allocator)
				if !tina_active {
					// TINA event loop acquisition fell back; use legacy fork/wait for all pulls.
					pull_jobs := make([]Pull_Job, len(pulls), context.temp_allocator)
					for job, i in pulls {
						pull_jobs[i] = Pull_Job{name = job.name, dest = job.dest}
					}
					legacy_results := run_tap_pulls_legacy(pull_jobs, pull_concurrency, context.temp_allocator)
					for ok, i in legacy_results {
						pull_ok[i] = ok
					}
				} else {
					// Allocator must match the make() inside run_tap_pulls_tina:
					// plain delete() would free temp-arena memory via the heap.
					defer delete(tina_pull_results, context.temp_allocator)
					for ok, i in tina_pull_results {
						pull_ok[i] = ok
					}
				}
			} else {
				pull_jobs := make([]Pull_Job, len(pulls), context.temp_allocator)
				for job, i in pulls {
					pull_jobs[i] = Pull_Job{name = job.name, dest = job.dest}
				}
				legacy_results := run_tap_pulls_legacy(pull_jobs, pull_concurrency, context.temp_allocator)
				for ok, i in legacy_results {
					pull_ok[i] = ok
				}
			}

			for job, i in pulls {
				if pull_ok[i] {
					stamp_path := fmt.tprintf("%s/.git/ubrew_last_pull", job.dest)
					_ = os.write_entire_file(stamp_path, nil)
					_ = os.chtimes(stamp_path, pull_batch_start, pull_batch_start)
					after := git_head_short(job.dest)
					if len(job.before) > 0 && job.before != after {
						append(&updated_tap_names, strings.clone(job.name, context.temp_allocator))
						if verbose {
							fmt.printf("==> Updated tap %s successfully.\n", job.name)
						}
					} else if verbose {
						fmt.printf("  [up-to-date] tap %s\n", job.name)
					}
				} else {
					append(&failed_tap_names, strings.clone(job.name, context.temp_allocator))
					if verbose {
						fmt.printf("Error: Failed to update tap %s.\n", job.name)
					}
				}
			}
		}

		for entry in taps {
			// Shared mode: taps are git clones in brew's Library/Taps and
			// were already pulled concurrently by the fan-out above. Never
			// re-pull or probe them sequentially — just stay out of the
			// Contents-API cache/probe path for Shared-mode setups.
			if tap.mode() == .Shared {
				continue
			}

			cache_dir := fmt.tprintf("%s/cache/taps/%s", installer.UBREW_ROOT, entry.name)
			cache_path := fmt.tprintf("%s/Formula_listing.json", cache_dir)

			// Skip network probe if cache is fresh (< 1 hour old)
			if fi, err := os.stat(cache_path, context.temp_allocator); err == nil {
				mod_sec := time.time_to_unix(fi.modification_time)
				if time.time_to_unix(time.now()) - mod_sec < TAP_LISTING_MAX_AGE {
					if verbose {
						fmt.printf("  [cache] tap %s listing is fresh, skipping probe\n", entry.name)
					}
					continue
				}
			}

			// Skip untrusted taps — no trusted listing to probe
			if !tap.tap_is_trusted(entry.name) {
				if verbose {
					fmt.printf("  [skip] tap %s is untrusted, skipping probe\n", entry.name)
				}
				continue
			}

			// Derive branch only for taps that need probing
			branch_url := entry.url
			if len(branch_url) == 0 {
				branch_url = fmt.tprintf("https://github.com/%s", entry.name)
			}
			branch, branch_confirmed, branch_repo := tap.derive_branch_from_url(branch_url)
			t_ptr := new(tap.Tap)
			t_ptr^ = tap.Tap{
				name             = strings.clone(entry.name, context.allocator),
				url              = strings.clone(branch_url, context.allocator),
				branch           = strings.clone(branch, context.allocator),
				branch_confirmed = branch_confirmed,
				branch_repo      = strings.clone(branch_repo, context.allocator),
			}
			delete(branch)
			delete(branch_repo)
			append(&job_taps, t_ptr)
			t := t_ptr^
			cache_dir = fmt.tprintf("%s/cache/taps/%s", installer.UBREW_ROOT, t.name)
			_ = os.make_directory_all(cache_dir, os.perm(0o755))
			cache_path = fmt.tprintf("%s/Formula_listing.json", cache_dir)

			// Do NOT pass z_val (If-Modified-Since) to tap probe URLs.
			// The cache file's mtime is always newer than GitHub's
			// Last-Modified header, which causes every probe to return
			// 304 Not Modified and curl to skip writing the temp file.
			// The -z flag is only useful for upstream.json (raw content).
			candidates := api.tap_primary_candidates(t, context.temp_allocator)
			// Check for cached hit sidecar to skip 404 probes
			hit_path := fmt.tprintf("%s/Formula_listing.hit", cache_dir)
			hit_c_idx := -1
			hit_s_idx := -1
			if hit_data, hit_err := os.read_entire_file(hit_path, context.temp_allocator); hit_err == nil {
				hit_str := strings.trim_space(string(hit_data))
				parts := strings.split(hit_str, ",", context.temp_allocator)
				if len(parts) == 2 {
					if ci, ci_ok := strconv.parse_int(parts[0]); ci_ok {
						if si, si_ok := strconv.parse_int(parts[1]); si_ok {
							if ci >= 0 && ci < len(candidates) && si >= 0 && si < len(suffixes) {
								hit_c_idx = ci
								hit_s_idx = si
							}
						}
					}
				}
			}
			if hit_c_idx >= 0 && hit_s_idx >= 0 {
				// Use cached hit: only probe the known-good URL
				tmp_path := fmt.tprintf("%s.tmp.%d.%d", cache_path, hit_c_idx, hit_s_idx)
				_ = os.remove(tmp_path)
				append(&urls, api.tap_api_url(t, candidates[hit_c_idx], suffixes[hit_s_idx]))
				append(&out_files, strings.clone(tmp_path, context.temp_allocator))
				append(&url_tap_indices, len(job_taps) - 1)
			} else {
				// No cached hit: probe all candidates
				for c, c_idx in candidates {
					for suffix, s_idx in suffixes {
						tmp_path := fmt.tprintf("%s.tmp.%d.%d", cache_path, c_idx, s_idx)
						_ = os.remove(tmp_path)
						append(&urls, api.tap_api_url(t, c, suffix))
						append(&out_files, strings.clone(tmp_path, context.temp_allocator))
						append(&url_tap_indices, len(job_taps) - 1)
					}
				}
			}
		}



		// Execute the parallel HTTP/2 download, keeping per-transfer
		// outcomes: a completed 404 candidate miss must not block
		// stale-cache reuse the way a transport failure does.
		probe_outcomes := make([]http.Fetch_Parallel_Outcome, len(urls), context.temp_allocator)
		if len(urls) > 0 {
			_ = api.fetch_urls_parallel_http2_outcomes(urls[:], out_files[:], headers[:], probe_outcomes)
		}

		// Compute New Formulae / New Casks diffs (Homebrew parity) BEFORE the
		// cache files are overwritten below, comparing the fresh downloads
		// against the previous cached dumps. Skipped on first run (no prior
		// cache) so we don't list every formula/cask as "new".
		new_formulae := make([dynamic]api.New_List_Entry, 0, 32, context.temp_allocator)
		new_casks := make([dynamic]api.New_List_Entry, 0, 32, context.temp_allocator)
		// A 0-byte staging file is a pure 304 no-op: the payload did not
		// change, so skip re-parsing the 30+ MB cached dumps entirely.
		formula_dirty := false
		cask_dirty := false
		if fi, fi_err := os.stat(temp_file_formula, context.temp_allocator); fi_err == nil && fi.size > 0 {
			formula_dirty = true
		}
		if fi, fi_err := os.stat(temp_file_cask, context.temp_allocator); fi_err == nil && fi.size > 0 {
			cask_dirty = true
		}
		if formula_payload_ok && formula_dirty && os.is_file(api.FORMULA_LIST_CACHE) {
			old_f := api.load_api_name_map(api.FORMULA_LIST_CACHE, false)
			new_formulae = api.diff_api_list_new_entries(old_f, temp_file_formula, context.temp_allocator, false)
			api.destroy_api_name_map(old_f)
		}
		if cask_payload_ok && cask_dirty && os.is_file(api.CASK_LIST_CACHE) {
			old_c := api.load_api_name_map(api.CASK_LIST_CACHE, true)
			new_casks = api.diff_api_list_new_entries(old_c, temp_file_cask, context.temp_allocator, true)
			api.destroy_api_name_map(old_c)
		}

		// Post-process Homebrew API lists — W8 atomicity rule: the formula
		// and cask lists are committed as a SINGLE all-or-none snapshot.
		// Both lists must stage — a fresh payload (200) or a genuine 304
		// no-op after a clean transfer — before EITHER cache file is
		// renamed; if a transfer failed, a list is missing, empty, or failed
		// to unwrap, the previous generation stays live and consistent and
		// the caller (maybe_auto_update) is told the update did not complete
		// so a dependent install/upgrade refuses to run against
		// indeterminate data.
		formula_fetch_ok := temp_file_formula != ""
		cask_fetch_ok := temp_file_cask != ""
		formula_staged := false
		cask_staged := false

		// Track whether any fresh bytes arrived, so a total network failure
		// is reported as a warning ("using previous snapshot") while a partial
		// snapshot failure aborts the dependent command.
		formula_had_data := false
		cask_had_data := false

		if formula_fetch_ok && formula_payload_ok {
			if fi, fi_err := os.stat(temp_file_formula, context.temp_allocator); fi_err == nil && fi.size > 0 {
				formula_staged = true
				formula_had_data = true
			} else if formula_transfer_ok {
				// Genuine no-op: the transfer completed and upstream replied
				// 304, so the cache already holds the current generation.
				formula_staged = true
			}
		}
		if cask_fetch_ok && cask_payload_ok {
			if fi, fi_err := os.stat(temp_file_cask, context.temp_allocator); fi_err == nil && fi.size > 0 {
				cask_staged = true
				cask_had_data = true
			} else if cask_transfer_ok {
				// Genuine 304 no-op, as above for formulas.
				cask_staged = true
			}
		}

		// W8 all-or-none commit: whatever happens below, the two cache files
		// are renamed as a single snapshot or not at all. Only when BOTH
		// lists staged (fresh payload, or a clean 304 no-op) is any temp file
		// promoted — a partial commit would leave one new-generation file
		// alongside one stale, the exact mixed state this rule forbids.
		if formula_staged && cask_staged {
			snapshot_complete = true
			if formula_had_data {
				if os.rename(temp_file_formula, api.FORMULA_LIST_CACHE) != nil {
					snapshot_complete = false
					fmt.eprintf("Error: failed to promote formula cache file; previous generation kept.\n")
				} else {
					rebuild_index = true
				}
			}
			if cask_had_data {
				if os.rename(temp_file_cask, api.CASK_LIST_CACHE) != nil {
					snapshot_complete = false
					fmt.eprintf("Error: failed to promote cask cache file; previous generation kept.\n")
				} else {
					rebuild_index = true
				}
			}
		} else {
			snapshot_complete = false
			if formula_had_data || cask_had_data {
				fmt.eprintf("Error: metadata snapshot incomplete (formulas or casks could not be committed); previous generation kept.\n")
			} else {
				fmt.println("Warning: metadata refresh failed (network); using previous snapshot.")
			}
		}

		// Clean up staging files (no-ops when a list was renamed into the
		// cache). The strings were allocated with context.allocator and must
		// be freed here rather than leaked on the partial/error paths above.
		if temp_file_formula != "" {
			defer {
				os.remove(temp_file_formula)
				delete(temp_file_formula)
			}
		}
		if temp_file_cask != "" {
			defer {
				os.remove(temp_file_cask)
				delete(temp_file_cask)
			}
		}
		if temp_file_upstream != "" {
			defer {
				os.remove(temp_file_upstream)
				delete(temp_file_upstream)
			}
			fi, fi_err := os.stat(temp_file_upstream, context.temp_allocator)
			if fi_err == nil && fi.size > 0 {
				if data, rerr := os.read_entire_file(temp_file_upstream, context.temp_allocator); rerr == nil && len(data) > 0 {
					if val, json_err := json.parse(data); json_err == nil {
						json.destroy_value(val)
						// Freshness marker: advance only when the snapshot
						// committed cleanly. A failed/partial commit leaves
						// a mixed generation on disk (e.g. new formula.json
						// alongside the previous cask.json); if upstream.json
						// were updated anyway, the next auto-update would
						// skip the retry for the whole freshness window and
						// trust the mixed state.
						if snapshot_complete && os.rename(temp_file_upstream, db_path) == nil {
							rebuild_index = true
						}
					}
				}
			} else if os.is_file(db_path) {
				// 304 no-op: curl -z got a fresh-enough response and wrote
				// nothing (0-byte temp). The snapshot is still consistent
				// (snapshot_complete guards the staging of the API lists),
				// so advance the freshness marker anyway. Without this the
				// old logic only ever refreshed upstream.json on a real
				// change, making the 24h `skip_api` gate dead: every
				// no-change update re-ran the whole network + tap-pull path.
				if snapshot_complete {
					now_time := time.now()
					os.chtimes(db_path, now_time, now_time)
				}
			}
		}
		if rebuild_index {
			f_ok, c_ok := api.build_search_index()
			if !f_ok || !c_ok {
				fmt.println("Warning: failed to build search index (formula.json or cask.json may be missing)")
			}
		}

		// Post-process Formula listings for each tap
		ok_count := 0
		for t_ptr, tap_idx in job_taps {
			t := t_ptr^
			cache_dir := fmt.tprintf("%s/cache/taps/%s", installer.UBREW_ROOT, t.name)
			cache_path := fmt.tprintf("%s/Formula_listing.json", cache_dir)
			hit_path := fmt.tprintf("%s/Formula_listing.hit", cache_dir)
			promoted := false
			candidates := api.tap_primary_candidates(t, context.temp_allocator)
			outer: for s_idx in 0..<2 {
				for c_idx in 0..<len(candidates) {
					tmp_path := fmt.tprintf("%s.tmp.%d.%d", cache_path, c_idx, s_idx)
					if os.is_file(tmp_path) {
						if data, rerr := os.read_entire_file(tmp_path, context.temp_allocator); rerr == nil {
							char_idx := 0
							for char_idx < len(data) && (data[char_idx] == ' ' || data[char_idx] == '\t' || data[char_idx] == '\n' || data[char_idx] == '\r') {
								char_idx += 1
							}
							if char_idx < len(data) && data[char_idx] == '[' {
								_ = os.write_entire_file(cache_path, data)
								// Write the winning (c_idx, s_idx) to hit sidecar
								_ = os.write_entire_file(hit_path, transmute([]u8)fmt.tprintf("%d,%d", c_idx, s_idx))
								promoted = true
								break outer
							}
						}
					}
				}
			}
			// Stale-cache reuse is allowed when every probe for this
			// tap completed (success or a 404 candidate miss) but none
			// promoted a listing; a transport/other failure keeps the
			// tap failed so the fallback below can retry. The cached
			// listing itself must still validate.
			probes_completed := false
			for outcome, url_idx in probe_outcomes {
				if url_tap_indices[url_idx] != tap_idx {
					continue
				}
				if outcome == .Failed {
					probes_completed = false
					break
				}
				probes_completed = true
			}
			if !promoted && probes_completed && api.verify_tap_cache(t) {
				// Keep old cache, infer .hit if missing so future runs skip probes
				if !os.is_file(hit_path) {
					if data, rerr := os.read_entire_file(cache_path, context.temp_allocator); rerr == nil {
						if hi, si, hok := api.Infer_Hit_From_Cache(data, candidates, suffixes); hok {
							_ = os.write_entire_file(hit_path, transmute([]u8)fmt.tprintf("%d,%d", hi, si))
						}
					}
				}
				promoted = true
			}
			for c_idx in 0..<len(candidates) {
				for s_idx in 0..<2 {
					tmp_path := fmt.tprintf("%s.tmp.%d.%d", cache_path, c_idx, s_idx)
					_ = os.remove(tmp_path)
				}
			}
			if promoted {
				ok_count += 1
				append(&updated_tap_names, t.name)
				if verbose {
					fmt.printf("==> Updated tap %s successfully.\n", t.name)
				}
			} else {
				append(&failed_tap_names, t.name)
			}
		}

		// Sequential fallback for taps whose Formula_listing fetch didn't work
		for t_ptr in job_taps {
			t := t_ptr^
			if !api.verify_tap_cache(t) {
				if _, ok := api.fetch_tap_listing_cached(t); ok {
					// Moves from failed list to updated list
					for fname, fi in failed_tap_names {
						if fname == t.name {
							ordered_remove(&failed_tap_names, fi)
							break
						}
					}
					append(&updated_tap_names, t.name)
					ok_count += 1
					if verbose {
						fmt.printf("==> Updated tap %s successfully (fallback).\n", t.name)
					}
				}
			}
		}

		// Aggregate tap-update summary (Homebrew parity: "Updated N taps (...)")
		if len(updated_tap_names) > 0 {
			if len(updated_tap_names) == 1 {
				fmt.printf("Updated 1 tap (%s).\n", updated_tap_names[0])
			} else if len(updated_tap_names) == 2 {
				fmt.printf("Updated 2 taps (%s and %s).\n", updated_tap_names[0], updated_tap_names[1])
			} else {
				b := strings.builder_make(context.temp_allocator)
				strings.write_string(&b, updated_tap_names[0])
				for i in 1..<len(updated_tap_names) - 1 {
					strings.write_string(&b, ", ")
					strings.write_string(&b, updated_tap_names[i])
				}
				strings.write_string(&b, " and ")
				strings.write_string(&b, updated_tap_names[len(updated_tap_names) - 1])
				fmt.printf("Updated %d taps (%s).\n", len(updated_tap_names), strings.to_string(b))
			}
		} else if len(failed_tap_names) == 0 && len(taps) > 0 {
			if verbose {
				fmt.println("Taps already up-to-date.")
			}
		}
		for fname in failed_tap_names {
			fmt.printf("Error: Failed to update tap %s.\n", fname)
		}

		// New Formulae / New Casks sections (Homebrew parity). The diff
		// listings are capped at ~50 entries (Homebrew truncates similarly)
		// and are suppressed during --auto-update unless stdout is a TTY, so
		// an auto-update never spams piped/scripted output.
		NEW_LISTING_CAP :: 50
		show_listings := !auto_update || os.is_tty(os.stdout)
		if show_listings && len(new_formulae) > 0 {
			fmt.println("==> New Formulae")
			shown := 0
			for e in new_formulae {
				if shown >= NEW_LISTING_CAP {
					fmt.printf("  ... and %d more\n", len(new_formulae) - shown)
					break
				}
				if len(e.desc) > 0 {
					fmt.printf("%s: %s\n", e.name, e.desc)
				} else {
					fmt.printf("%s\n", e.name)
				}
				shown += 1
			}
		}
		if show_listings && len(new_casks) > 0 {
			if len(new_formulae) > 0 do fmt.println("")
			fmt.println("==> New Casks")
			shown := 0
			for e in new_casks {
				if shown >= NEW_LISTING_CAP {
					fmt.printf("  ... and %d more\n", len(new_casks) - shown)
					break
				}
				if len(e.desc) > 0 {
					fmt.printf("%s: %s\n", e.name, e.desc)
				} else {
					fmt.printf("%s\n", e.name)
				}
				shown += 1
			}
		}

	}

	// Print batch untrusted-tap warning after refresh (Homebrew parity).
	// Skipped during --auto-update to avoid repeating the warning on every
	// install/upgrade; it still shows on explicit `ubrew update`.
	if !auto_update {
		tap.print_untrusted_taps_warning_once()
	}

	if snapshot_complete {
		fmt.println("==> ubrew is up-to-date.")
	}
	return snapshot_complete
}

// ── run_upgrade (Phase 1: warm cache) ──

// upgrade_selection_version_allowed reports whether a linked/opt
// selection version is one this upgrade may finalize over: absent,
// the old version (an install path that skipped relinking, leaving
// the shared records at old_version), or the new version (the
// normal linked result, and the keg-only result for opt links).
// Any third version is a selection made after this upgrade's
// install released the formula lock and must not be overwritten.
upgrade_selection_version_allowed :: proc(version, old_version, new_version: string) -> bool {
	return version == "" || version == old_version || version == new_version
}

// finalize_formula_upgrade completes a formula upgrade after
// install_formula_by_name returns: repoint brew's shared records
// (linked-keg record, opt links) at new_version, then unlink and
// delete the old keg. The install kernel released the formula lock
// before returning, so a concurrent forced install could have
// removed new_version (or selected a third version) in between;
// writing the records unlocked would point them at an absent keg
// or overwrite that selection and still report success. The whole
// finalize therefore runs under the formula lock, revalidating
// that the target keg is still installed and the current
// selection is still one this upgrade owns before writing
// anything, and holding the lock through the old keg's removal so
// no competing install can remove the target mid-write. The
// caller must not already hold the formula lock.
finalize_formula_upgrade :: proc(name, old_version, new_version: string) -> bool {
	if old_version == "" || new_version == "" || old_version == new_version ||
	   !keg_selection_candidate(old_version) || !keg_selection_candidate(new_version) ||
	   strings.contains(old_version, "/") || strings.contains(new_version, "/") {
		fmt.printf("Error: cannot finalize upgrade of %s from %s to %s\n", name, old_version, new_version)
		return false
	}
	// The keg and the shared records live under the canonical
	// (bare) name even for a qualified request (alice/tools/foo
	// installs Cellar/foo): every path and record below uses
	// lock_name, as the lock already does; `name` stays only in
	// messages. Building Cellar/alice/tools/foo instead found no
	// keg and failed the upgrade after the new version installed.
	lock_name := exec_formula_name(name)
	lock_fd, lock_ok := acquire_formula_lock(lock_name)
	if !lock_ok {
		fmt.eprintf("Error: could not acquire install lock for %s; not finalizing upgrade to %s\n", name, new_version)
		return false
	}
	defer posix.close(lock_fd)

	// A competing install that ran after ours may have left
	// deferred recovery that would restore an older selection or
	// remove the target keg; settle it under the lock (as link
	// and remove do) before judging the current state.
	if !consume_deferred_recovery(lock_name) {
		fmt.eprintf("Error: deferred recovery for %s is incomplete; not finalizing upgrade to %s\n", name, new_version)
		return false
	}
	new_keg_dir := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, lock_name, new_version)
	if !os.is_dir(new_keg_dir) {
		fmt.printf("Error: %s %s is no longer installed; not pointing link records at it\n", name, new_version)
		return false
	}
	linked_version, linked_state := installer.linked_keg_record_state(lock_name)
	switch linked_state {
	case .Absent:
		// Keg-only installs and skipped relinking leave no
		// record; the write below establishes it.
	case .Symlink:
		if linked_version == "" ||
		   !upgrade_selection_version_allowed(linked_version, old_version, new_version) {
			fmt.printf("Error: %s selection changed to %s during upgrade; leaving it in place\n", name, linked_version)
			return false
		}
	case .External, .Unknown:
		fmt.printf("Error: could not verify %s link selection during upgrade; leaving it in place\n", name)
		return false
	}
	opt_prefixes := [2]string{installer.PREFIX, installer.HOMEBREW_PREFIX}
	for prefix, i in opt_prefixes {
		if i == 1 && prefix == opt_prefixes[0] {
			continue
		}
		opt_link := fmt.tprintf("%s/opt/%s", prefix, lock_name)
		fi, lerr := os.lstat(opt_link, context.temp_allocator)
		if lerr != nil {
			if lerr == .Not_Exist {
				continue
			}
			fmt.printf("Error: could not verify %s opt selection during upgrade; leaving it in place\n", name)
			return false
		}
		is_symlink := fi.type == .Symlink
		os.file_info_delete(fi, context.temp_allocator)
		if !is_symlink {
			fmt.printf("Error: %s opt entry is not a link; leaving it in place\n", name)
			return false
		}
		target, terr := os.read_link(opt_link, context.temp_allocator)
		if terr != nil {
			fmt.printf("Error: could not verify %s opt selection during upgrade; leaving it in place\n", name)
			return false
		}
		opt_version := raw_target_version(target)
		if opt_version == "" ||
		   !upgrade_selection_version_allowed(opt_version, old_version, new_version) {
			fmt.printf("Error: %s opt selection changed to %s during upgrade; leaving it in place\n", name, opt_version)
			return false
		}
	}

	// Repoint brew's shared records at the new keg BEFORE the old
	// one disappears: if any install path skipped relinking, they
	// still reference old_version, and deleting its keg would
	// leave them dangling — making every later `brew upgrade`
	// abort with "Cellar/<name>/<old> is not a directory".
	if !installer.write_linked_keg_record(lock_name, new_version) || !installer.write_opt_links(lock_name, new_version) {
		fmt.printf("Error: failed to repoint %s link records at %s\n", name, new_version)
		return false
	}
	old_keg_dir := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, lock_name, old_version)
	// Clean up old-only prefix links before deleting the keg,
	// scoped to the exact old keg so new-version links survive.
	unlinked, unlinked_failed := 0, 0
	{
		old_root := fmt.tprintf("%s/", old_keg_dir)
		installer.unlink_keg_files(old_keg_dir, installer.HOMEBREW_PREFIX, old_root, false, &unlinked, &unlinked_failed)
		if installer.PREFIX != installer.HOMEBREW_PREFIX {
			installer.unlink_keg_files(old_keg_dir, installer.PREFIX, old_root, false, &unlinked, &unlinked_failed)
		}
	}
	if unlinked_failed > 0 {
		// An old-only prefix link could not be removed:
		// deleting the keg would leave it dangling while
		// finalization reports success. Retain the old keg
		// so a retry can finish unlinking it.
		fmt.printf("Error: could not unlink %d file(s) of %s %s; retaining the old keg\n", unlinked_failed, name, old_version)
		return false
	}
	_ = os.remove_all(old_keg_dir)
	return true
}

print_upgrade_usage :: proc() {
	fmt.println("Usage: ubrew upgrade [options] [installed_formula|installed_cask ...]")
	fmt.println()
	fmt.println("Upgrade outdated packages (formulae and casks).")
	fmt.println()
	fmt.println("Options:")
	fmt.println("  --formula, --formulae      Upgrade only formulae")
	fmt.println("  --cask, --casks            Upgrade only casks")
	fmt.println("  --greedy, -g               Also upgrade casks with 'auto_updates true' or 'version :latest'")
	fmt.println("  --greedy-latest            Also upgrade casks with 'version :latest'")
	fmt.println("  --greedy-auto-updates      Also upgrade casks with 'auto_updates true'")
	fmt.println("  --force, -f                Upgrade even if the latest version is already installed")
	fmt.println("  --dry-run, -n              Print what would be upgraded but do not upgrade")
	fmt.println("  --yes, -y, --no-ask        Skip the upgrade confirmation prompt")
	fmt.println("  --verbose, -v              Make output verbose")
	fmt.println("  --debug, -d                Print debugging/tracing information")
	fmt.println("  --quiet, -q                Make output quiet")
	fmt.println("  --help, -h                 Show this message")
}

run_upgrade :: proc(args: []string) {
	run_upgrade_internal(args, nil)
}

// cask_upgrade_lock_flats returns the per-cask lock directories a
// cask upgrade must hold across removal and installation, in a
// consistent (sorted, deduplicated) acquisition order: the
// selected installed directory and the replacement's install
// directory, which differ when the installed directory is a
// flattened qualified token and the replacement installs under
// its basename. Sorted order keeps two concurrent upgrades of
// the same pair from deadlocking on opposite orders.
@(private)
cask_upgrade_lock_flats :: proc(installed_name, install_flat: string) -> (first, second: string) {
	if installed_name == install_flat {
		return installed_name, ""
	}
	if installed_name < install_flat {
		return installed_name, install_flat
	}
	return install_flat, installed_name
}

// cask_replacement_dir_occupied reports whether a cask
// replacement's install directory already holds anything: an
// installed cask, a leftover entry, or a non-directory. A
// confirmed-absent or empty directory is not occupied, so an
// upgrade into it may proceed; an uninspectable one counts as
// occupied (fail closed, leave both installations in place).
@(private)
cask_replacement_dir_occupied :: proc(dir: string) -> bool {
	fi, ferr := os.lstat(dir, context.temp_allocator)
	if ferr != nil {
		return ferr != .Not_Exist
	}
	is_dir := fi.type == .Directory
	os.file_info_delete(fi, context.temp_allocator)
	if !is_dir {
		return true
	}
	infos, rerr := os.read_directory_by_path(dir, -1, context.allocator)
	if rerr != nil {
		return true
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	return len(infos) > 0
}

// cask_upgrade_replacement_matches reports whether the fetched
// replacement provably comes from the installed cask's recorded
// source. Removal metadata is resolved from the receipt, but
// when the recorded tap is untapped between fetching the
// replacement and removal, that fetch can fall back to a
// registry record with the same qualified name whose owner
// matches the receipt — removal then succeeds with the
// registry artifact list and the retained tap object installs
// unchecked, silently switching source. Judging the retained
// replacement against the receipt up front keeps the refusal
// the still-tapped case already produced. Unknown recorded
// provenance (legacy receipt) establishes nothing and allows.
@(private)
cask_upgrade_replacement_matches :: proc(recorded_tap, recorded_token, replacement_tap, replacement_token, installed_name: string) -> bool {
	if recorded_tap == "" {
		return true
	}
	basename := recorded_token
	if basename == "" {
		basename = replacement_token
	}
	if idx := strings.last_index_byte(basename, '/'); idx >= 0 {
		basename = basename[idx + 1:]
	}
	return cask_removal_metadata_matches(recorded_tap, recorded_token, replacement_tap, replacement_token, basename, installed_name)
}

// cask_upgrade_fetch_is_registry reports whether the recorded
// receipt provenance names the registry as the installed
// cask's source: an explicit registry: prefix, or the legacy
// shape (qualified recorded token whose prefix is the recorded
// tap). fetch_cask prefers a trusted Ruby tap defining the
// same qualified name, so a registry install upgraded through
// it fetched the tap cask and the provenance check then
// refused the replacement although registry metadata exists.
@(private)
cask_upgrade_fetch_is_registry :: proc(recorded_tap, recorded_token: string) -> bool {
	if _, is_registry := cask_registry_provenance(recorded_tap); is_registry {
		return true
	}
	if idx := strings.last_index_byte(recorded_token, '/'); idx > 0 {
		return strings.equal_fold(recorded_token[:idx], recorded_tap)
	}
	return false
}

// fetch_cask_for_upgrade resolves replacement metadata from
// the installed cask's recorded source (see
// cask_upgrade_fetch_is_registry): registry installs fetch
// from the registry directly, everything else through the
// general fetch. The provenance check at the call site still
// judges the result against the receipt.
@(private)
fetch_cask_for_upgrade :: proc(lookup_name, installed_name: string) -> (cask.Cask, json.Error) {
	if len(installed_name) > 0 {
		recorded_tap, recorded_token, _ := cask_receipt_source(
			fmt.tprintf("%s/%s", installer.CASKROOM_DIR, installed_name))
		if cask_upgrade_fetch_is_registry(recorded_tap, recorded_token) {
			return api.fetch_cask_registry(lookup_name)
		}
	}
	return api.fetch_cask(lookup_name)
}

// upgrade_one_cask replaces the selected installed cask with its
// replacement, holding the per-cask lock(s) across both removal
// and installation: releasing the removal lock before installing
// let another process install a different tap's same-token cask
// into the emptied directory, which the install then classified
// as a conflict and removed although it was never selected for
// upgrade. The selected installation's fingerprint is still
// revalidated at removal under the lock.
@(private)
upgrade_one_cask :: proc(pkg: Upgrade_Item) -> bool {
	// Fetch the replacement once and retain that exact object
	// through removal and installation. Refetching after
	// removal (the old install_cask_by_token handoff) let
	// metadata that changed in between — e.g. a qualified
	// alice/tools/app whose new release became a .dmg on
	// Linux — be rejected by the installer's host check with
	// the working installation already gone. Validating this
	// object against the host (and for token safety, which
	// install_cask_locked does not recheck) before removing
	// anything, then installing this same object through the
	// locked entry point, makes the checked metadata the
	// installed metadata. A metadata fetch failure likewise
	// leaves the installed cask in place. No already-installed
	// or conflict logic is replicated for the install step:
	// the selected directory is removed below under both
	// locks, and a distinct replacement directory was verified
	// unoccupied under those locks, so the destination is
	// vacant by construction. (Casks record no history event,
	// so there is no history step to replicate either; the
	// receipt is written by install_cask_locked itself.)
	replacement, rerr := fetch_cask_for_upgrade(pkg.lookup_name, pkg.cask_installed_name)
	if rerr != nil {
		fmt.printf("Error: could not resolve replacement metadata for %s; leaving installed cask in place\n", pkg.name)
		return false
	}
	defer api.destroy_cask(replacement)
	install_flat := strings.clone(installer.flatten_token(replacement.token), context.temp_allocator)
	if !installer.cask_token_safe(replacement.token) || !installer.cask_token_safe(install_flat) {
		fmt.printf("ubrew: refusing to install cask with unsafe token: %s; leaving installed cask in place\n", replacement.token)
		return false
	}
	if !installer.cask_host_supported(replacement) {
		fmt.printf("Error: %s is not supported on this host; leaving installed cask in place\n", pkg.lookup_name)
		return false
	}
	if pkg.cask_installed_name == "" {
		fmt.printf("Error: Failed to remove old version of cask %s\n", pkg.name)
		return false
	}
	// The replacement must come from the installed cask's
	// recorded source (see cask_upgrade_replacement_matches):
	// checked against the receipt the fingerprint pins, before
	// any removal, so untapping between fetch and removal
	// cannot switch the upgrade to a different source.
	recorded_tap, recorded_token, _ := cask_receipt_source(
		fmt.tprintf("%s/%s", installer.CASKROOM_DIR, pkg.cask_installed_name))
	if !cask_upgrade_replacement_matches(recorded_tap, recorded_token, replacement.tap, replacement.token, pkg.cask_installed_name) {
		fmt.printf("Error: replacement for %s resolved to %s from %s, not the installed cask from %s; leaving installed cask in place\n", pkg.lookup_name, replacement.token, replacement.tap, recorded_tap)
		return false
	}
	first, second := cask_upgrade_lock_flats(pkg.cask_installed_name, install_flat)
	lock_fd, lock_ok := installer.acquire_cask_lock(first)
	if !lock_ok {
		fmt.eprintf("Error: could not acquire install lock for cask %s\n", pkg.name)
		return false
	}
	defer posix.close(lock_fd)
	// The second lock's descriptor lives at function scope: a
	// defer inside the acquisition `if` would close it when
	// that block ends, before removal, so remove_cask_installed
	// would run with lock_held=true on a directory no longer
	// locked and a concurrent replacement could be deleted
	// with the selected cask's artifact list. -1 means no
	// second directory needed locking.
	lock_fd2: posix.FD = -1
	defer if lock_fd2 != -1 {
		posix.close(lock_fd2)
	}
	if len(second) > 0 {
		fd2, lock_ok2 := installer.acquire_cask_lock(second)
		if !lock_ok2 {
			fmt.eprintf("Error: could not acquire install lock for cask %s\n", pkg.name)
			return false
		}
		lock_fd2 = fd2
	}
	// Reject an occupied replacement directory before removing
	// anything: when the selected directory (zeta-app) differs
	// from the replacement's (app) and app already holds a
	// separately installed cask, removing the selected cask
	// first and then installing over the occupant would delete
	// or overwrite both. Under both
	// locks, so the occupancy judgement cannot race another
	// install into either directory. An empty replacement
	// directory still upgrades normally.
	if install_flat != pkg.cask_installed_name &&
	   cask_replacement_dir_occupied(fmt.tprintf("%s/%s", installer.CASKROOM_DIR, install_flat)) {
		fmt.eprintf("Error: replacement directory %s for cask %s is already occupied; leaving installed cask %s in place\n", install_flat, pkg.lookup_name, pkg.cask_installed_name)
		return false
	}
	// Fetch and verify the replacement archive into the cache
	// under the held locks before removing anything: a failed
	// download or checksum check then leaves the installed
	// cask intact instead of removed with no replacement.
	if !installer.prefetch_cask_archive(replacement) {
		fmt.printf("Error: Failed to download replacement for cask %s; leaving installed cask in place\n", pkg.name)
		return false
	}
	// Stage and validate the replacement (extraction plus
	// declared artifacts) before removing the working
	// installation, so a replacement that cannot install
	// leaves the prior cask usable instead of removed.
	if !installer.validate_cask_replacement(replacement, pkg.cask_installed_name) {
		fmt.printf("Error: Replacement for cask %s did not validate; leaving installed cask in place\n", pkg.name)
		return false
	}
	// Remove exactly the directory selected for upgrade,
	// revalidating its receipt provenance/entries: the
	// bare name could now resolve to a concurrent
	// replacement from another tap, which must not be
	// deleted before reinstalling the selected cask. Both
	// operations run through their locked entry points
	// under the locks held above.
	if !remove_cask_installed(pkg.name, pkg.cask_installed_name, "", true, false, pkg.cask_fingerprint, lock_held = true) {
		fmt.printf("Error: Failed to remove old version of cask %s\n", pkg.name)
		return false
	}
	// Install the retained replacement object itself under
	// the locks already held — no refetch, so no metadata
	// change can intervene between the host check above and
	// this install.
	if !installer.install_cask_locked(replacement) {
		fmt.printf("Error: Failed to install new version of cask %s\n", pkg.name)
		return false
	}
	return true
}

// run_upgrade_internal is run_upgrade with optional typed requests
// (Brewfile entries, see Upgrade_Request): typed kinds are preserved
// through selection instead of flattening to bare names that would
// select both a formula and a same-named cask.
run_upgrade_internal :: proc(args: []string, typed_requests: []Upgrade_Request) {
	// Homebrew parity: refresh taps/API before upgrading (freshness-gated).
	// Skipped for --help invocations.
	has_help := false
	for a in args {
		if a == "-h" || a == "--help" {
			has_help = true
			break
		}
	}
	if !has_help {
		if !maybe_auto_update() {
			fmt.eprintln("Error: auto-update could not establish a complete metadata snapshot; refusing to upgrade.")
			os.exit(1)
		}
	}

	// W6: surface untrusted taps before upgrading. maybe_auto_update runs a
	// quiet --auto-update (which deliberately suppresses the warning), so the
	// command itself prints it here, at most once per invocation.
	tap.print_untrusted_taps_warning_once()

	formula_only := false
	cask_only := false
	opt_greedy := false
	opt_greedy_latest := false
	opt_greedy_auto_updates := false
	force := false
	dry_run := false
	build_from_source := false
	verbose := false
	quiet := false
	min_version := ""
	assume_yes := false

	pkg_names := make([dynamic]string, context.temp_allocator)

	i := 0
	for i < len(args) {
		arg := args[i]
		if strings.has_prefix(arg, "-") {
			if arg == "--formula" || arg == "--formulae" {
				formula_only = true
			} else if arg == "--cask" || arg == "--casks" {
				cask_only = true
			} else if arg == "-g" || arg == "--greedy" {
				opt_greedy = true
			} else if arg == "--greedy-latest" {
				opt_greedy_latest = true
			} else if arg == "--greedy-auto-updates" {
				opt_greedy_auto_updates = true
			} else if arg == "-f" || arg == "--force" {
				force = true
			} else if arg == "-n" || arg == "--dry-run" {
				dry_run = true
			} else if arg == "-s" || arg == "--build-from-source" {
				build_from_source = true
			} else if arg == "-v" || arg == "--verbose" {
				verbose = true
			} else if arg == "-q" || arg == "--quiet" {
				quiet = true
			} else if arg == "--minimum-version" {
				if i + 1 < len(args) {
					min_version = args[i+1]
					i += 1
				} else {
					fmt.println("Error: --minimum-version requires an argument")
					os.exit(1)
				}
			} else if arg == "-y" || arg == "--yes" || arg == "--no-ask" {
				assume_yes = true
			} else if arg == "-d" || arg == "--debug" ||
			          arg == "--display-times" ||
			          arg == "-i" || arg == "--interactive" ||
			          arg == "--force-bottle" ||
			          arg == "--fetch-HEAD" ||
			          arg == "--keep-tmp" ||
			          arg == "--debug-symbols" ||
			          arg == "--overwrite" ||
			          arg == "--skip-cask-deps" ||
			          arg == "--no-quit" ||
			          arg == "--binaries" ||
			          arg == "--no-binaries" ||
			          arg == "--require-sha" {
				// Accepted but ignored for compatibility
			} else if arg == "-h" || arg == "--help" {
				print_upgrade_usage()
				return
			} else {
				fmt.printf("ubrew: unknown upgrade flag '%s'\n", arg)
				os.exit(1)
			}
		} else {
			append(&pkg_names, arg)
		}
		i += 1
	}

	greedy_env := os.get_env("HOMEBREW_UPGRADE_GREEDY", context.temp_allocator)
	greedy_default := len(greedy_env) > 0
	greedy_latest := opt_greedy || opt_greedy_latest || greedy_default
	greedy_auto_updates := opt_greedy || opt_greedy_auto_updates || greedy_default

	Upgrade_Target :: struct {
		name: string, // requested/display name
		lookup_name: string, // resolved metadata identity (casks)
		is_cask: bool,
		current_version: string,
		// Casks only: selected Caskroom directory + fingerprint
		// (see cask_upgrade_selection).
		cask_installed_name: string,
		cask_fingerprint: string,
	}

	targets := make([dynamic]Upgrade_Target, context.temp_allocator)
	installed_formulae: [dynamic]Installed_Pkg
	installed_casks:    [dynamic]Installed_Pkg
	defer {
		for f in installed_formulae {
			delete(f.name)
			delete(f.version)
		}
		delete(installed_formulae)
		for c in installed_casks {
			delete(c.name)
			delete(c.version)
		}
		delete(installed_casks)
	}

	requests := make([dynamic]Upgrade_Request, context.temp_allocator)
	append(&requests, ..typed_requests)
	for name in pkg_names {
		append(&requests, Upgrade_Request{name = name})
	}
	if len(requests) > 0 {
		for req in requests {
			name := req.name
			select_formula, select_cask := upgrade_request_kinds(req, formula_only, cask_only)
			found_formula := false
			found_cask := false
			formula_ver := ""
			cask_ver := ""
			cask_lookup_name := ""
			cask_installed_name := ""
			cask_fingerprint := ""

			if select_formula {
				if keg_path, ok := exec_formula_latest_keg(name); ok {
					if idx := strings.last_index(keg_path, "/"); idx >= 0 {
						found_formula = true
						formula_ver = strings.clone(keg_path[idx+1:], context.temp_allocator)
					}
				}
			}
			// A same-named installed cask is a target too, even when a
			// formula also exists (qualified Brewfile cask alice/tools/app
			// with Cellar/app present): skipping the cask lookup here
			// would silently leave the cask unupgraded. A typed brew
			// entry is the exception: select_cask is false for it, so
			// an unlisted same-named cask is never upgraded.
			if select_cask {
				// Version and fingerprint from one consistent
				// selection (see cask_upgrade_selection): a
				// concurrent install between a version read and
				// a later fingerprint capture would pair the
				// old version with the new install's
				// fingerprint and remove/reinstall an
				// already-current cask.
				lookup_name, installed_name, fingerprint, version, consistent :=
					cask_upgrade_selection(installer.CASKROOM_DIR, name)
				if len(installed_name) > 0 && !consistent {
					fmt.printf("Error: cask '%s' changed while it was being selected; retry\n", name)
					os.exit(1)
				}
				if consistent {
					found_cask = true
					cask_ver = version
					cask_lookup_name = lookup_name
					cask_installed_name = installed_name
					cask_fingerprint = fingerprint
				}
			}

			if !found_formula && !found_cask {
				if select_formula && !select_cask {
					fmt.printf("Error: formula '%s' is not installed\n", name)
				} else if select_cask && !select_formula {
					fmt.printf("Error: cask '%s' is not installed\n", name)
				} else {
					fmt.printf("Error: formula or cask '%s' is not installed\n", name)
				}
				os.exit(1)
			}

			if found_formula {
				append(&targets, Upgrade_Target{name = name, lookup_name = name, is_cask = false, current_version = formula_ver})
			}
			if found_cask {
				// Deduplicate by selected installation
				// directory: `upgrade --cask app app` (or a
				// repeated Brewfile entry) captures the same
				// version/fingerprint twice, and the second
				// upgrade would fail its fingerprint check
				// after the first changed the version
				// directory, failing a command that did
				// upgrade the cask. The fingerprint check
				// itself stays for concurrent replacements.
				duplicate := false
				for t in targets {
					if t.is_cask && t.cask_installed_name == cask_installed_name {
						duplicate = true
						break
					}
				}
				if !duplicate {
					append(&targets, Upgrade_Target{name = name, lookup_name = cask_lookup_name, is_cask = true, current_version = cask_ver, cask_installed_name = cask_installed_name, cask_fingerprint = cask_fingerprint})
				}
			}
		}
	} else {
		pins := read_pins()
		defer destroy_pins(pins)

		if !cask_only {
			installed_formulae = list_installed_formulae()
			for f in installed_formulae {
				if is_pinned(pins, f.name) {
					fmt.printf("==> Skipping pinned formula %s\n", f.name)
					continue
				}
				append(&targets, Upgrade_Target{name = f.name, lookup_name = f.name, is_cask = false, current_version = f.version})
			}
		}
		if !formula_only {
			installed_casks = list_installed_casks()
			for c in installed_casks {
				if is_pinned(pins, c.name) {
					fmt.printf("==> Skipping pinned cask %s\n", c.name)
					continue
				}
				// Re-capture version+fingerprint from one
				// consistent selection: c.version dates from
				// the list_installed_casks scan, and pairing
				// it with a fingerprint taken now could
				// describe two different installs. A cask
				// that changed (or vanished) since the scan
				// is skipped this run.
				lookup_name, installed_name, fingerprint, version, consistent :=
					cask_upgrade_selection(installer.CASKROOM_DIR, c.name)
				if !consistent {
					fmt.printf("==> Skipping cask %s: changed while being selected\n", c.name)
					continue
				}
				duplicate := false
				for t in targets {
					if t.is_cask && t.cask_installed_name == installed_name {
						duplicate = true
						break
					}
				}
				if !duplicate {
					append(&targets, Upgrade_Target{name = c.name, lookup_name = lookup_name, is_cask = true, current_version = version, cask_installed_name = installed_name, cask_fingerprint = fingerprint})
				}
			}
		}
	}

	// Quick catalog version pre-check from SQLite search-index.db (instant, zero network)
	formula_names_to_query := make([dynamic]string, context.temp_allocator)
	cask_tokens_to_query := make([dynamic]string, context.temp_allocator)
	for t in targets {
		if t.is_cask {
			append(&cask_tokens_to_query, t.lookup_name)
		} else {
			if !strings.contains(t.name, "/") {
				append(&formula_names_to_query, t.name)
			}
		}
	}

	cat_formula_versions := api.search_db_lookup_formula_versions(formula_names_to_query[:], context.temp_allocator)
	cat_cask_versions := api.search_db_lookup_cask_versions(cask_tokens_to_query[:], context.temp_allocator)

	// Filter targets: if not forced and catalog version matches current version, target is up-to-date!
	filtered_targets := make([dynamic]Upgrade_Target, context.temp_allocator)
	formulae_to_warm := make([dynamic]string, context.temp_allocator)
	casks_to_warm := make([dynamic]string, context.temp_allocator)
	defer {
		delete(formulae_to_warm)
		delete(casks_to_warm)
	}

	for t in targets {
		if !force && min_version == "" {
			if t.is_cask {
				if latest_ver, found := cat_cask_versions[t.lookup_name]; found {
					if latest_ver != "latest" && !is_update_available(t.current_version, latest_ver) {
						continue // Already up to date! Skip network and metadata fetch completely.
					}
				}
			} else {
				if latest_ver, found := cat_formula_versions[t.name]; found {
					if !is_update_available(t.current_version, latest_ver) {
						continue // Already up to date! Skip network and metadata fetch completely.
					}
				}
			}
		}

		append(&filtered_targets, t)
		if t.is_cask {
			append(&casks_to_warm, t.lookup_name)
		} else if !strings.contains(t.name, "/") {
			append(&formulae_to_warm, t.name)
		}
	}

	if len(filtered_targets) == 0 {
		fmt.println("==> All packages are up to date.")
		return
	}

	if len(formulae_to_warm) > 0 {
		_ = api.warm_formulae_cache_parallel(formulae_to_warm[:])
	}
	if len(casks_to_warm) > 0 {
		_ = api.warm_casks_cache_parallel(casks_to_warm[:])
	}

	upgrades := make([dynamic]Upgrade_Item, context.temp_allocator)
	defer {
		for pkg in upgrades {
			delete(pkg.name)
			delete(pkg.lookup_name)
			delete(pkg.old_version)
			delete(pkg.new_version)
			delete(pkg.cask_installed_name)
			delete(pkg.cask_fingerprint)
		}
	}

	// Unresolved metadata is not proof an installation is current:
	// a target whose metadata cannot be fetched is reported and
	// fails the run instead of silently reading as up to date.
	metadata_unresolved := false
	for t in filtered_targets {
		if t.is_cask {
			c, err := fetch_cask_for_upgrade(t.lookup_name, t.cask_installed_name)
			if err != nil {
				fmt.printf("Error: could not resolve metadata for %s; cannot tell whether it is up to date\n", t.name)
				metadata_unresolved = true
				continue
			}

			is_outdated := false
			latest_ver := c.version
			if force {
				is_outdated = true
			} else {
				if min_version != "" {
					is_outdated = is_update_available(t.current_version, min_version)
				} else if c.version == "latest" {
					if greedy_latest {
						is_outdated = true
					}
				} else if c.auto_updates {
					if greedy_auto_updates {
						is_outdated = is_update_available(t.current_version, c.version)
					}
				} else {
					is_outdated = is_update_available(t.current_version, c.version)
				}
			}

			if is_outdated {
				append(&upgrades, Upgrade_Item{
					name = strings.clone(t.name, context.allocator),
					lookup_name = strings.clone(t.lookup_name, context.allocator),
					old_version = strings.clone(t.current_version, context.allocator),
					new_version = strings.clone(latest_ver, context.allocator),
					is_cask = true,
					cask_installed_name = strings.clone(t.cask_installed_name, context.allocator),
					cask_fingerprint = strings.clone(t.cask_fingerprint, context.allocator),
				})
			}
			api.destroy_cask(c)
		} else {
			f, err := api.fetch_formula(t.name)
			if err != nil {
				fmt.printf("Error: could not resolve metadata for %s; cannot tell whether it is up to date\n", t.name)
				metadata_unresolved = true
				continue
			}

			is_outdated := false
			latest_ver := f.version
			if force {
				is_outdated = true
			} else {
				if min_version != "" {
					is_outdated = is_update_available(t.current_version, min_version)
				} else {
					is_outdated = is_update_available(t.current_version, f.version)
				}
			}

			if is_outdated {
				append(&upgrades, Upgrade_Item{
					name = strings.clone(t.name, context.allocator),
					lookup_name = strings.clone(t.lookup_name, context.allocator),
					old_version = strings.clone(t.current_version, context.allocator),
					new_version = strings.clone(latest_ver, context.allocator),
					is_cask = false,
				})
			}
			api.destroy_formula(f)
		}
	}

	if len(upgrades) == 0 {
		if metadata_unresolved {
			os.exit(1)
		}
		fmt.println("==> All packages are up to date.")
		return
	}

	// "Would upgrade" preview (Homebrew parity wording)
	pkg_word := len(upgrades) == 1 ? "package" : "packages"
	if dry_run {
		fmt.printf("==> Would upgrade %d outdated %s\n", len(upgrades), pkg_word)
	} else {
		fmt.printf("==> Upgrading %d outdated %s\n", len(upgrades), pkg_word)
	}
	for pkg in upgrades {
		tag := " (cask)" if pkg.is_cask else ""
		// TODO: bottle size via HEAD request on the bottle URL (Phase 2)
		fmt.printf("  %s %s -> %s%s\n", pkg.name, pkg.old_version, pkg.new_version, tag)
	}

	if dry_run {
		if metadata_unresolved {
			os.exit(1)
		}
		return
	}

	// Always confirm before upgrading on an interactive TTY (Homebrew parity).
	// -y/--yes/--no-ask skips the prompt; non-TTY auto-proceeds (see
	// prompt_user_yes_no, which returns true when stdin/stdout aren't TTYs).
	if !assume_yes {
		if !prompt_user_yes_no("==> Do you want to proceed with the upgrade?") {
			fmt.println("Aborted.")
			os.exit(1)
		}
	}

	failed := metadata_unresolved
	for pkg in upgrades {
		fmt.printf("==> Upgrading %s to version %s\n", pkg.name, pkg.new_version)
		if pkg.is_cask {
			if !upgrade_one_cask(pkg) {
				failed = true
				continue
			}
		} else {
			on_request := true
			if len(pkg_names) == 0 && len(typed_requests) == 0 {
				old_keg_dir := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, pkg.name, pkg.old_version)
				if receipt, ok := installer.read_install_receipt(old_keg_dir, context.temp_allocator); ok {
					on_request = receipt.installed_on_request
				}
			}

			if !install_formula_by_name(pkg.name, build_from_source, force, on_request) {
				fmt.printf("Error: Failed to install new version of formula %s\n", pkg.name)
				failed = true
				continue
			}
			if pkg.old_version != "" && pkg.old_version != pkg.new_version {
				// Finalize under the formula lock: the install
				// above released it, so the target keg and the
				// current selection are revalidated there
				// before the shared records are repointed and
				// the old keg is deleted (see
				// finalize_formula_upgrade).
				if !finalize_formula_upgrade(pkg.name, pkg.old_version, pkg.new_version) {
					failed = true
					continue
				}
			}
		}
		fmt.printf("==> Successfully upgraded %s!\n", pkg.name)
	}

	if failed {
		os.exit(1)
	}
}

// ── JSON output (for info --json) ──

print_formula_json :: proc(f: formula.Formula, is_installed: bool, installed_version: string, pinned: bool) {
 	fmt.print("  {\n")
 	fmt.printf("    \"name\": %q,\n", f.name)
 	fmt.printf("    \"full_name\": %q,\n", f.name)
 	fmt.print("    \"aliases\": [")
 	for alias, i in f.aliases {
 		if i > 0 { fmt.print(", ") }
 		fmt.printf("%q", alias)
 	}
 	fmt.print("],\n")
 	tap_val := f.tap != "" ? f.tap : "homebrew/core"
 	fmt.printf("    \"tap\": %q,\n", tap_val)
 	fmt.printf("    \"desc\": %q,\n", f.desc)
 	fmt.printf("    \"license\": null,\n")
 	fmt.printf("    \"homepage\": %q,\n", f.homepage)
 	fmt.printf("    \"versions\": {{\"stable\": %q, \"head\": \"HEAD\", \"bottle\": true}},\n", f.version)
 	fmt.print("    \"dependencies\": [")
 	for dep, i in f.dependencies {
 		if i > 0 { fmt.print(", ") }
 		fmt.printf("%q", dep)
 	}
 	fmt.print("],\n")
 	if is_installed {
 		fmt.printf("    \"installed\": [{{\"version\": %q, \"built_as_bottle\": true, \"poured_from_bottle\": true}}],\n", installed_version)
 		fmt.printf("    \"linked_keg\": %q,\n", installed_version)
 	} else {
 		fmt.printf("    \"installed\": [],\n")
 		fmt.printf("    \"linked_keg\": null,\n")
 	}
 	pinned_str := pinned ? "true" : "false"
 	fmt.printf("    \"pinned\": %s,\n", pinned_str)
 	fmt.printf("    \"outdated\": false\n")
 	fmt.print("  }")
 }
 
 print_cask_json :: proc(c: cask.Cask, is_installed: bool, installed_version: string) {
 	fmt.print("  {\n")
 	fmt.printf("    \"token\": %q,\n", c.token)
 	fmt.printf("    \"full_token\": %q,\n", c.token)
 	fmt.printf("    \"tap\": \"homebrew/cask\",\n")
 	fmt.printf("    \"name\": [%q],\n", c.name)
 	fmt.printf("    \"desc\": %q,\n", c.name)
 	fmt.printf("    \"homepage\": %q,\n", c.homepage)
 	fmt.printf("    \"url\": %q,\n", c.url)
 	fmt.printf("    \"version\": %q,\n", c.version)
 	if is_installed {
 		fmt.printf("    \"installed\": %q,\n", installed_version)
 	} else {
 		fmt.printf("    \"installed\": null,\n")
 	}
 	fmt.printf("    \"sha256\": %q,\n", c.sha256)
 	fmt.printf("    \"outdated\": false\n")
 	fmt.print("  }")
 }
 



// ── autoremove ──

// autoremove_scanner: read receipts for every installed formula, return the
// subset that should be removed (not installed on request, not pinned, and
// not depended on by any other installed formula). The list is built using
// the runtime dependencies recorded in each keg's INSTALL_RECEIPT.json
// (snapshotted at install time). Legacy installs without a receipt are
// treated as installed_on_request=true so autoremove skips them (safe).
// rack_any_keg_on_request reports whether any keg in the rack was
// installed on request (or has no receipt, the legacy safe case).
// remove_formula deletes the whole rack, so autoremove must protect
// it when any keg was explicitly requested, not only the
// latest-version keg list_installed_formulae selected.
rack_any_keg_on_request :: proc(rack_dir: string) -> bool {
	infos, err := os.read_directory_by_path(rack_dir, -1, context.allocator)
	if err != nil {
		return false
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	for info in infos {
		if info.type != .Directory || !is_version_dir(info.name) {
			continue
		}
		receipt, has_receipt := installer.read_install_receipt(info.fullpath)
		on_request := !has_receipt || receipt.installed_on_request
		if has_receipt {
			installer.destroy_install_receipt(receipt)
		}
		if on_request {
			return true
		}
	}
	return false
}

autoremove_scan :: proc(pkgs: []Installed_Pkg, pins: [dynamic]string) -> [dynamic]string {
    // First pass: read all receipts and build a set of names that have
    // receipts with installed_on_request=true (or no receipt at all —
    // those are treated as on_request=true). A second pass builds a
    // dependents map from receipts' runtime_dependencies.
    on_request := make(map[string]bool, context.allocator)
    defer delete(on_request)
    no_receipt := make(map[string]bool, context.allocator)
    defer delete(no_receipt)
    // For each formula name -> first install location (we have at most one
    // active keg per formula; the latest-version winner from
    // list_installed_formulae).
    keg_for := make(map[string]string, context.allocator)
    defer delete(keg_for)
    deps_map := make(map[string][]string, context.allocator) // name -> runtime_deps
    defer {
        for _, arr in deps_map {
            for d in arr { delete(d) }
            delete(arr)
        }
        delete(deps_map)
    }
    for p in pkgs {
        keg := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, p.name, p.version)
        keg_for[p.name] = keg
        receipt, has_receipt := installer.read_install_receipt(keg)
        if !has_receipt {
            no_receipt[p.name] = true
            on_request[p.name] = true
            continue
        }
        on_request[p.name] = receipt.installed_on_request
        if !on_request[p.name] {
            // The selected keg is a dependency, but another keg in
            // the rack (e.g. an explicitly requested HEAD keg) may
            // not be: removing the rack would delete it too. The
            // rack directory is the unqualified formula name.
            base := p.name
            if idx := strings.last_index_byte(base, '/'); idx >= 0 {
                base = base[idx + 1:]
            }
            if rack_any_keg_on_request(fmt.tprintf("%s/%s", installer.CELLAR_DIR, base)) {
                on_request[p.name] = true
            }
        }
        if len(receipt.runtime_dependencies) > 0 {
            // Clone so the slice survives receipt destruction.
            arr := make([dynamic]string, context.allocator)
            for d in receipt.runtime_dependencies {
                append(&arr, strings.clone(d, context.allocator))
            }
            deps_map[p.name] = arr[:]
        } else {
            deps_map[p.name] = make([dynamic]string, context.allocator)[:]
        }
        installer.destroy_install_receipt(receipt)
    }
    // Build the dependents map from receipts: for each installed formula F,
    // for each dep D in F.runtime_dependencies, dependents[D] += F.
    deps_of := make(map[string]map[string]bool, context.allocator)
    defer destroy_dependents_map(deps_of)
    for p in pkgs {
        deps := deps_map[p.name] or_else nil
        for d in deps {
            set, sok := deps_of[d]
            if !sok {
                set = make(map[string]bool, context.allocator)
                deps_of[d] = set
            }
            set[p.name] = true
        }
    }
    // Pick candidates.
    candidates := make([dynamic]string, context.allocator)
    for p in pkgs {
        if is_pinned(pins, p.name) { continue }
        if on_request[p.name] { continue }
        if _, has_deps := deps_of[p.name]; has_deps { continue }
        append(&candidates, p.name)
    }
    return candidates
}

// autoremove_pending_candidates drops candidates whose removal
// already failed in an earlier pass. Retrying them would reselect
// the same still-installed formula on every pass — when deferred
// recovery cannot complete (e.g. db/deferred-recovery unreadable)
// remove_formula refuses without removing anything, so an
// unfiltered loop never makes progress and never terminates.
@(private)
autoremove_pending_candidates :: proc(candidates: []string, failed: map[string]bool) -> [dynamic]string {
    pending := make([dynamic]string, context.temp_allocator)
    for n in candidates {
        if !failed[n] {
            append(&pending, n)
        }
    }
    return pending
}

run_autoremove :: proc(args: []string) {
    dry_run := false
    for a in args {
        if a == "--dry-run" || a == "-n" {
            dry_run = true
        } else {
            fmt.printf("ubrew: unknown autoremove flag '%s'\n", a)
            os.exit(1)
        }
    }

    pins := read_pins()
    defer destroy_pins(pins)

    // Iterative: a chain of dep-only formulae (A depends on B) is fully
    // removed across multiple passes. The receipt on A is gone after pass 1,
    // so B becomes a candidate in pass 2.
    total_removed := 0
    total_failed := 0
    pass := 0
    // Names whose removal failed: excluded from later passes so a
    // candidate deferred recovery (or the filesystem) will not let
    // us remove cannot keep the loop spinning; the failure is
    // reported and the command exits nonzero below.
    failed := make(map[string]bool, context.allocator)
    defer {
        for n in failed {
            delete(n, context.allocator)
        }
        delete(failed)
    }
    for {
        pkgs := list_installed_formulae()
        defer {
            for p in pkgs {
                delete(p.name)
                delete(p.version)
            }
            delete(pkgs)
        }
        if len(pkgs) == 0 {
            break
        }
        candidates := autoremove_pending_candidates(autoremove_scan(pkgs[:], pins)[:], failed)
        if len(candidates) == 0 {
            break
        }
        pass += 1
        for n in candidates {
            if dry_run {
                fmt.printf("Would autoremove %s\n", n)
            } else if remove_formula(n, true) {
                total_removed += 1
            } else {
                total_failed += 1
                failed[strings.clone(n, context.allocator)] = true
                fmt.eprintf("ubrew: autoremove could not remove %s; not retrying it in this run\n", n)
            }
        }
        if dry_run {
            // Dry-run: don't loop, just show one pass.
            break
        }
    }
    if total_removed == 0 && pass == 0 {
        fmt.println("==> Nothing to remove.")
    } else {
        fmt.printf("==> Autoremoved %d formula(s) in %d pass(es)\n", total_removed, pass)
    }
    if total_failed > 0 {
        fmt.eprintf("ubrew: autoremove failed to remove %d formula(s)\n", total_failed)
        os.exit(1)
    }
}

// ── leaves / pin / unpin / link / unlink / home / desc / etc ──

// ── pinning ──

run_uses :: proc(args: []string) {
    opt_installed := false
    targets := make([dynamic]string, context.temp_allocator)

    for arg in args {
        if arg == "--installed" {
            opt_installed = true
        } else if !strings.has_prefix(arg, "-") {
            append(&targets, arg)
        }
    }

    if len(targets) == 0 {
        fmt.println("Usage: ubrew uses [--installed] <formula> ...")
        os.exit(1)
    }

    cellar := platform.get_cellar_dir()
    infos, err := os.read_directory_by_path(cellar, -1, context.allocator)
    if err != nil {
        return
    }
    defer os.file_info_slice_delete(infos, context.allocator)

    for fi in infos {
        if !os.is_dir(fi.fullpath) { continue }
        keg_name := fi.name
        keg_path := fmt.tprintf("%s/%s", cellar, keg_name)
        v_infos, verr := os.read_directory_by_path(keg_path, -1, context.allocator)
        if verr != nil { continue }
        defer os.file_info_slice_delete(v_infos, context.allocator)

        matched := false
        for vfi in v_infos {
            if !os.is_dir(vfi.fullpath) { continue }
            keg_ver_dir := fmt.tprintf("%s/%s", keg_path, vfi.name)
            receipt, r_ok := installer.read_install_receipt(keg_ver_dir)
            // --installed restricts the report to installed formulae: an
            // entry with no install receipt is not treated as installed.
            if opt_installed && !r_ok {
                continue
            }
            if r_ok {
                deps := receipt.runtime_dependencies
                // Homebrew receipts can store runtime_dependencies as an
                // array of objects, which ubrew's parser reads as empty;
                // fall back to the formula API (mirroring get_runtime_deps)
                // so shared-Cellar kegs are covered.
                api_f: formula.Formula
                api_ok := false
                if len(deps) == 0 {
                    if f, ferr := api.fetch_formula(keg_name); ferr == nil {
                        api_f = f
                        api_ok = true
                        deps = f.dependencies
                    }
                }
                for target in targets {
                    for dep in deps {
                        if dep == target {
                            matched = true
                            break
                        }
                    }
                    if matched do break
                }
                if api_ok do api.destroy_formula(api_f)
                installer.destroy_install_receipt(receipt)
            }
            if matched do break
        }
        if matched {
            fmt.println(keg_name)
        }
    }
}

run_cat :: proc(args: []string) {
    if len(args) == 0 {
        fmt.println("Usage: ubrew cat <formula|cask> ...")
        os.exit(1)
    }
    for target in args {
        if strings.has_prefix(target, "-") { continue }
        if f, err := api.fetch_formula(target); err == nil {
            fmt.printf("Name:       %s\n", f.name)
            fmt.printf("Desc:       %s\n", f.desc)
            fmt.printf("Homepage:   %s\n", f.homepage)
            fmt.printf("Version:    %s\n", f.version)
            if len(f.dependencies) > 0 {
                fmt.printf("Dependencies: ")
                for dep, idx in f.dependencies {
                    if idx > 0 { fmt.printf(", ") }
                    fmt.printf("%s", dep)
                }
                fmt.println()
            }
            api.destroy_formula(f)
        } else if c, cerr := api.fetch_cask(target); cerr == nil {
            fmt.printf("Token:      %s\n", c.token)
            fmt.printf("Name:       %s\n", c.name)
            fmt.printf("Homepage:   %s\n", c.homepage)
            fmt.printf("Version:    %s\n", c.version)
            api.destroy_cask(c)
        } else {
            fmt.printf("ubrew: no formula or cask found for '%s'\n", target)
        }
    }
}

run_which :: proc(args: []string) {
    if len(args) == 0 {
        fmt.println("Usage: ubrew which <cmd> ...")
        os.exit(1)
    }
    bin_dir := platform.get_bin_dir()
    for cmd_name in args {
        if strings.has_prefix(cmd_name, "-") { continue }
        target_path := fmt.tprintf("%s/%s", bin_dir, cmd_name)
        if os.exists(target_path) {
            fmt.println(target_path)
        } else {
            fmt.printf("ubrew: binary '%s' not found in %s\n", cmd_name, bin_dir)
            os.exit(1)
        }
    }
}

run_fetch :: proc(args: []string) {
    if len(args) == 0 {
        fmt.println("Usage: ubrew fetch <formula> ...")
        os.exit(1)
    }
    for target in args {
        if strings.has_prefix(target, "-") { continue }
        if f, err := api.fetch_formula(target); err == nil {
            fmt.printf("==> Fetching bottle for formula %s...\n", f.name)
            if f.bottle_url != "" {
                if f.bottle_sha256 == "" {
                    fmt.printf("Error: no bottle SHA256 for %s; refusing to cache an unverified bottle\n", f.name)
                } else {
                    _ = os.make_directory_all(installer.CACHE_DIR, os.perm(0o755))
                    cache_path := fmt.tprintf("%s/%s-%s.bottle.tar.gz", installer.CACHE_DIR, f.name, f.version)
                    // Single download.
                    if http.fetch_to_file(f.bottle_url, cache_path, show_progress = true, accept_encoding = false) {
                        if installer.sha256_matches(cache_path, f.bottle_sha256) {
                            fmt.printf("Downloaded to: %s\n", cache_path)
                        } else {
                            fmt.printf("Error: Checksum mismatch for %s\n", f.bottle_url)
                            _ = os.remove(cache_path)
                        }
                    } else {
                        fmt.printf("Error: Failed to download %s\n", f.bottle_url)
                    }
                }
            } else {
                fmt.printf("No bottle URL for %s\n", f.name)
            }
            api.destroy_formula(f)
        } else {
            fmt.printf("Error: Formula '%s' not found\n", target)
        }
    }
}



run_readall :: proc(args: []string) {
    fmt.println("==> Validating local formula and cask indexes...")
    cellar := platform.get_cellar_dir()
    caskroom := platform.get_caskroom_dir()
    
    valid_count := 0

    allocator := context.allocator
    if infos, err := os.read_directory_by_path(cellar, -1, allocator); err == nil {
        defer os.file_info_slice_delete(infos, allocator)
        for fi in infos {
            if !os.is_dir(fi.fullpath) do continue
            keg_path := fmt.tprintf("%s/%s", cellar, fi.name)
            if v_infos, verr := os.read_directory_by_path(keg_path, -1, allocator); verr == nil {
                defer os.file_info_slice_delete(v_infos, allocator)
                for vfi in v_infos {
                    if !os.is_dir(vfi.fullpath) do continue
                    keg_ver_dir := fmt.tprintf("%s/%s", keg_path, vfi.name)
                    if receipt, r_ok := installer.read_install_receipt(keg_ver_dir); r_ok {
                        valid_count += 1
                        installer.destroy_install_receipt(receipt)
                    }
                }
            }
        }
    }

    if infos, err := os.read_directory_by_path(caskroom, -1, allocator); err == nil {
        defer os.file_info_slice_delete(infos, allocator)
        for fi in infos {
            if !os.is_dir(fi.fullpath) do continue
            valid_count += 1
        }
    }

    fmt.printf("Readall complete: %d local formula/cask entry(ies) syntax OK.\n", valid_count)
}

read_pins :: proc() -> [dynamic]string {
    pins := make([dynamic]string, context.allocator)
    data, err := os.read_entire_file(fmt.tprintf("%s/db/pinned.txt", installer.UBREW_ROOT), context.allocator)
    if err != nil {
        return pins
    }
    defer delete(data)
    data_str := transmute(string)data
    for line in strings.split_lines_iterator(&data_str) {
        name := strings.trim_space(line)
        if name == "" || strings.has_prefix(name, "#") {
            continue
        }
        append(&pins, strings.clone(name, context.allocator))
    }
    return pins
}

destroy_pins :: proc(pins: [dynamic]string) {
    for s in pins {
        delete(s)
    }
    delete(pins)
}

write_pins :: proc(pins: []string) -> bool {
    mkerr := os.make_directory_all(fmt.tprintf("%s/db", installer.UBREW_ROOT), os.perm(0o755))
    if mkerr != nil {
        if !os.is_dir(fmt.tprintf("%s/db", installer.UBREW_ROOT)) {
            fmt.printf("ubrew: failed to create pins dir: %v\n", mkerr)
            return false
        }
    }
    b := strings.builder_make(context.temp_allocator)
    for name in pins {
        strings.write_string(&b, name)
        strings.write_byte(&b, '\n')
    }
    payload := strings.to_string(b)
    return os.write_entire_file(fmt.tprintf("%s/db/pinned.txt", installer.UBREW_ROOT), payload) == nil
}

is_pinned :: proc(pins: [dynamic]string, name: string) -> bool {
    for p in pins {
        if p == name {
            return true
        }
    }
    return false
}

run_pin :: proc(args: []string) {
    flags := struct {
        formula_only: bool,
        cask_only:    bool,
    }{}

    pkg_names := make([dynamic]string, context.temp_allocator)

    for arg in args {
        if arg == "--formula" {
            flags.formula_only = true
        } else if arg == "--cask" {
            flags.cask_only = true
        } else if arg == "-h" || arg == "--help" {
            fmt.println("Usage: ubrew pin [options] <installed_formula|installed_cask> [...]")
            fmt.println("")
            fmt.println("Pin the specified package, preventing it from being upgraded.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  --formula  Treat all named arguments as formulae.")
            fmt.println("  --cask     Treat all named arguments as casks.")
            os.exit(0)
        } else if strings.has_prefix(arg, "-") {
            fmt.printf("ubrew: unknown pin flag '%s'\n", arg)
            os.exit(1)
        } else {
            append(&pkg_names, arg)
        }
    }

    if len(pkg_names) == 0 {
        // List pins
        pins := read_pins()
        defer destroy_pins(pins)
        if len(pins) == 0 {
            fmt.println("No pinned packages.")
            return
        }
        for p in pins {
            fmt.println(p)
        }
        return
    }

    pins := read_pins()
    defer destroy_pins(pins)
    added := 0
    failed := false

    for name in pkg_names {
        if !package_name_safe(name) {
            fmt.printf("ubrew: refusing to pin unsafe name: %s\n", name)
            failed = true
            continue
        }

        // Verify if package is installed based on flags
        short_name := name
        if idx := strings.last_index(name, "/"); idx >= 0 {
            short_name = name[idx+1:]
        }
        flat_name := installer.flatten_token(name)

        is_installed_formula := os.is_dir(fmt.tprintf("%s/%s", installer.CELLAR_DIR, short_name))
        is_installed_cask := os.is_dir(fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat_name))

        valid_install := false
        if flags.formula_only {
            valid_install = is_installed_formula
        } else if flags.cask_only {
            valid_install = is_installed_cask
        } else {
            valid_install = is_installed_formula || is_installed_cask
        }

        if !valid_install {
            if flags.formula_only {
                fmt.printf("ubrew: formula '%s' is not installed\n", name)
            } else if flags.cask_only {
                fmt.printf("ubrew: cask '%s' is not installed\n", name)
            } else {
                fmt.printf("ubrew: '%s' is not installed\n", name)
            }
            failed = true
            continue
        }

        target_name := short_name
        if is_installed_cask && !is_installed_formula {
            target_name = flat_name
        } else if flags.cask_only {
            target_name = flat_name
        }

        if is_pinned(pins, target_name) {
            fmt.printf("ubrew: '%s' is already pinned\n", target_name)
            continue
        }

        append(&pins, strings.clone(target_name, context.allocator))
        added += 1
        fmt.printf("Pinned %s\n", target_name)
    }

    if added > 0 {
        if !write_pins(pins[:]) {
            fmt.println("ubrew: failed to write pins file")
            os.exit(1)
        }
    }

    if failed {
        os.exit(1)
    }
}

run_unpin :: proc(args: []string) {
    flags := struct {
        formula_only: bool,
        cask_only:    bool,
    }{}

    pkg_names := make([dynamic]string, context.temp_allocator)

    for arg in args {
        if arg == "--formula" {
            flags.formula_only = true
        } else if arg == "--cask" {
            flags.cask_only = true
        } else if arg == "-h" || arg == "--help" {
            fmt.println("Usage: ubrew unpin [options] <installed_formula|installed_cask> [...]")
            fmt.println("")
            fmt.println("Unpin the specified package, allowing it to be upgraded.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  --formula  Treat all named arguments as formulae.")
            fmt.println("  --cask     Treat all named arguments as casks.")
            os.exit(0)
        } else if strings.has_prefix(arg, "-") {
            fmt.printf("ubrew: unknown unpin flag '%s'\n", arg)
            os.exit(1)
        } else {
            append(&pkg_names, arg)
        }
    }

    if len(pkg_names) == 0 {
        fmt.println("Usage: ubrew unpin [options] <installed_formula|installed_cask> [...]")
        os.exit(1)
    }

    pins := read_pins()
    defer destroy_pins(pins)

    kept := make([dynamic]string, context.temp_allocator)
    removed := 0
    failed := false
    unpinned_names := make(map[string]bool, context.temp_allocator)

    // Verify all specified packages are installed and valid
    valid_names := make([dynamic]string, context.temp_allocator)
    for name in pkg_names {
        short_name := name
        if idx := strings.last_index(name, "/"); idx >= 0 {
            short_name = name[idx+1:]
        }
        flat_name := installer.flatten_token(name)

        is_installed_formula := os.is_dir(fmt.tprintf("%s/%s", installer.CELLAR_DIR, short_name))
        is_installed_cask := os.is_dir(fmt.tprintf("%s/%s", installer.CASKROOM_DIR, flat_name))

        valid_install := false
        if flags.formula_only {
            valid_install = is_installed_formula
        } else if flags.cask_only {
            valid_install = is_installed_cask
        } else {
            valid_install = is_installed_formula || is_installed_cask
        }

        if !valid_install {
            if flags.formula_only {
                fmt.printf("ubrew: formula '%s' is not installed\n", name)
            } else if flags.cask_only {
                fmt.printf("ubrew: cask '%s' is not installed\n", name)
            } else {
                fmt.printf("ubrew: '%s' is not installed\n", name)
            }
            failed = true
        } else {
            append(&valid_names, name)
        }
    }

    for p in pins {
        drop := false
        for name in valid_names {
            short_name := name
            if idx := strings.last_index(name, "/"); idx >= 0 {
                short_name = name[idx+1:]
            }
            flat_name := installer.flatten_token(name)
            if p == name || p == short_name || p == flat_name {
                is_installed_formula := os.is_dir(fmt.tprintf("%s/%s", installer.CELLAR_DIR, p))
                is_installed_cask := os.is_dir(fmt.tprintf("%s/%s", installer.CASKROOM_DIR, p))

                valid_unpin := false
                if flags.formula_only {
                    valid_unpin = is_installed_formula
                } else if flags.cask_only {
                    valid_unpin = is_installed_cask
                } else {
                    valid_unpin = true
                }

                if valid_unpin {
                    drop = true
                    removed += 1
                    unpinned_names[name] = true
                    fmt.printf("Unpinned %s\n", p)
                    break
                }
            }
        }
        if !drop {
            append(&kept, p)
        }
    }

    if removed > 0 {
        if !write_pins(kept[:]) {
            fmt.println("ubrew: failed to write pins file")
            os.exit(1)
        }
    }

    // Print error for target packages that were not found in pins
    for name in valid_names {
        if !(name in unpinned_names) {
            fmt.printf("ubrew: '%s' is not pinned\n", name)
            failed = true
        }
    }

    if failed {
        os.exit(1)
    }
}

// ── leaves & autoremove ──

// dependents_of returns a map of package name -> set of installed packages
// that declare it as a runtime dependency. Built by walking each installed
// formula's API metadata. Uses the cached fetch_formula path.
build_dependents_map :: proc(pkgs: []Installed_Pkg) -> map[string]map[string]bool {
    deps_of := make(map[string]map[string]bool, context.allocator)
    for p in pkgs {
        f, err := api.fetch_formula(p.name)
        if err != nil {
            continue
        }
        defer api.destroy_formula(f)
        for d in f.dependencies {
            if _, ok := deps_of[d]; !ok {
                deps_of[d] = make(map[string]bool, context.allocator)
            }
            set := deps_of[d]
            set[strings.clone(p.name, context.allocator)] = true
            deps_of[d] = set
        }
    }
    return deps_of
}

destroy_dependents_map :: proc(m: map[string]map[string]bool) {
    for _, set in m {
        for k, _ in set {
            delete(k)
        }
        delete(set)
    }
    delete(m)
}

run_leaves :: proc() {
    pkgs := list_installed_formulae()
    defer {
        for p in pkgs {
            delete(p.name)
            delete(p.version)
        }
        delete(pkgs)
    }
    if len(pkgs) == 0 {
        return
    }
    deps_of := build_dependents_map(pkgs[:])
    defer destroy_dependents_map(deps_of)

    names := make([dynamic]string, context.temp_allocator)
    for p in pkgs {
        if _, has_deps := deps_of[p.name]; !has_deps {
            append(&names, p.name)
        }
    }
    slice.sort(names[:])
    for n in names {
        fmt.println(n)
    }
}
// ── link / unlink / home / desc / formulae / casks / commands ──

// keg_selection_candidate reports whether a rack entry may be
// selected as a keg by `link`: internal backup/staging directories
// (.ubrew_bak_*, .ubrew_stage_*, and any other .ubrew_* state) are
// temporary recovery paths, never user-selectable versions. Selecting
// one would point opt links and the linked-keg record at a path
// deferred recovery later renames away.
keg_selection_candidate :: proc(name: string) -> bool {
    return len(name) > 0 && !strings.has_prefix(name, ".ubrew_")
}

// formula_rack_identity resolves the identity link/unlink must
// use for lock, deferred recovery, selection generation, rack,
// opt links, and the linked-keg record: the identity the
// installer used for the rack that actually exists. A
// registry-only qualified formula (alice/tools/foo) installs
// under its full name, so stripping to the basename locked,
// consumed recovery, and bumped the generation under an
// unrelated foo while linking Cellar/alice/tools/foo. A tap
// formula installs under its basename, so a qualified request
// with only the basename rack present resolves to that. When
// neither rack exists the full name stands (the not-installed
// error follows under its lock). The upgrade path keeps its
// own basename rack identity and does not use this.
formula_rack_identity :: proc(cellar_dir, name: string) -> (identity, rack: string) {
    rack = fmt.tprintf("%s/%s", cellar_dir, name)
    if os.is_dir(rack) {
        return name, rack
    }
    if idx := strings.last_index_byte(name, '/'); idx >= 0 {
        short := name[idx + 1:]
        short_rack := fmt.tprintf("%s/%s", cellar_dir, short)
        if os.is_dir(short_rack) {
            return short, short_rack
        }
    }
    return name, rack
}

run_link :: proc(args: []string) {
    Link_Flags :: struct {
        overwrite: bool,
        dry_run:   bool,
        force:     bool,
        head:      bool,
    }

    flags := Link_Flags{}
    pkg_names := make([dynamic]string, context.temp_allocator)

    for arg in args {
        if arg == "--overwrite" {
            flags.overwrite = true
        } else if arg == "-n" || arg == "--dry-run" {
            flags.dry_run = true
        } else if arg == "-f" || arg == "--force" {
            flags.force = true
        } else if arg == "--HEAD" {
            flags.head = true
        } else if arg == "-h" || arg == "--help" {
            fmt.println("Usage: ubrew link [options] <installed_formula> [...]")
            fmt.println("")
            fmt.println("Symlink all of formula’s installed files into Homebrew’s prefix.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  --overwrite  Delete files that already exist in the prefix while linking.")
            fmt.println("  -n, --dry-run  List files which would be linked or deleted without actually doing it.")
            fmt.println("  -f, --force  Allow keg-only formulae to be linked.")
            fmt.println("  --HEAD       Link the HEAD version of the formula if it is installed.")
            os.exit(0)
        } else if strings.has_prefix(arg, "-") {
            fmt.printf("ubrew: unknown link flag '%s'\n", arg)
            os.exit(1)
        } else {
            append(&pkg_names, arg)
        }
    }

    if len(pkg_names) == 0 {
        fmt.println("Usage: ubrew link [options] <installed_formula> [...]")
        os.exit(1)
    }

    failed := false
    for name in pkg_names {
        if !package_name_safe(name) {
            fmt.printf("ubrew: refusing to link unsafe name: %s\n", name)
            failed = true
            continue
        }
        
        // Fetch formula to check if it's keg-only
        if f, err := api.fetch_formula(name); err == nil {
            is_keg_only := f.keg_only
            api.destroy_formula(f)
            
            if is_keg_only && !flags.force {
                fmt.printf("ubrew: '%s' is keg-only; use --force to link it\n", name)
                failed = true
                continue
            }
        }

        // Serialize with installs and post-failure repair on the
        // formula lock: repair's scoped link replacement must not
        // delete a selection this command just made (or vice versa).
        // Dry runs mutate nothing and take no lock.
        lock_fd := posix.FD(-1)
        lock_name, rack := formula_rack_identity(installer.CELLAR_DIR, name)
        if !flags.dry_run {
            fd, lock_ok := acquire_formula_lock(lock_name)
            if !lock_ok {
                fmt.eprintf("Error: could not acquire install lock for %s\n", name)
                failed = true
                continue
            }
            lock_fd = fd
        }

        // Consume pending deferred recovery under the formula lock
        // before selecting: a parked backup (.ubrew_bak_<version>)
        // must be restored to its real version first, or selection
        // could pick the temporary path and the generation bump below
        // would suppress the snapshot repair that fixes the links.
        // Dry runs take no lock and mutate nothing, so they only get
        // the internal-directory exclusion in the selection loops.
        if !flags.dry_run && !consume_deferred_recovery(lock_name) {
            fmt.eprintf("Error: deferred recovery for %s is incomplete; refusing to link\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        if !os.is_dir(rack) {
            fmt.printf("ubrew: '%s' is not installed\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        infos, err := os.read_directory_by_path(rack, -1, context.temp_allocator)
        if err != nil || len(infos) == 0 {
            fmt.printf("ubrew: '%s' has no kegs\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        version_to_link := ""
        if flags.head {
            for info in infos {
                if info.type == .Directory && keg_selection_candidate(info.name) {
                    if strings.contains(strings.to_lower(info.name, context.temp_allocator), "head") {
                        version_to_link = info.name
                        break
                    }
                }
            }
            if version_to_link == "" {
                fmt.printf("ubrew: HEAD version of '%s' is not installed\n", name)
                failed = true
                posix.close(lock_fd)
                continue
            }
        } else {
            // Prefer stable versions
            for info in infos {
                if info.type == .Directory && keg_selection_candidate(info.name) {
                    is_head := strings.contains(strings.to_lower(info.name, context.temp_allocator), "head")
                    if !is_head {
                        if version_to_link == "" || is_newer(info.name, version_to_link) {
                            version_to_link = info.name
                        }
                    }
                }
            }
            // Fall back to any version if no stable version was found
            if version_to_link == "" {
                for info in infos {
                    if info.type == .Directory && keg_selection_candidate(info.name) {
                        if version_to_link == "" || is_newer(info.name, version_to_link) {
                            version_to_link = info.name
                        }
                    }
                }
            }
        }

        if version_to_link == "" {
            fmt.printf("ubrew: '%s' has no kegs\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        // Invalidate repair snapshots taken before this selection
        // change (under the formula lock): a pending deferred
        // recovery must not replay its older snapshot over the
        // selection this command is about to make. Abort before
        // mutating if the invalidation cannot be recorded.
        if !flags.dry_run && !bump_selection_generation(installer.UBREW_ROOT, lock_name) {
            fmt.eprintf("Error: could not record selection change for %s; refusing to link\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        keg_root := fmt.tprintf("%s/%s/%s", installer.CELLAR_DIR, lock_name, version_to_link)

        linked := 0
        deleted := 0
        local_failed := 0

        // Link the keg into ubrew's own prefix...
        formula_marker := fmt.tprintf("%s/%s/", installer.CELLAR_DIR, lock_name)
        installer.link_keg_files(keg_root, installer.PREFIX, formula_marker, flags.overwrite, flags.dry_run, &linked, &deleted, &local_failed)
        // ...and into the shared Homebrew prefix when it differs, so both
        // tools see the same linked files.
        if installer.HOMEBREW_PREFIX != installer.PREFIX {
            installer.link_keg_files(keg_root, installer.HOMEBREW_PREFIX, formula_marker, flags.overwrite, flags.dry_run, &linked, &deleted, &local_failed)
        }

        if local_failed > 0 {
            failed = true
            posix.close(lock_fd)
            continue
        }

        if flags.dry_run {
            fmt.printf("==> Dry run: Would link %s %s (%d file(s) linked, %d file(s) deleted)\n", name, version_to_link, linked, deleted)
        } else {
            fmt.printf("==> Linked %s %s (%d file(s) linked, %d file(s) deleted)\n", name, version_to_link, linked, deleted)

            // brew-parity: record the linked keg and point opt/<name> at it
            // in both prefixes so brew's state stays consistent.
            if !installer.write_linked_keg_record(lock_name, version_to_link) {
                failed = true
            }
            if !installer.write_opt_links(lock_name, version_to_link) {
                failed = true
            }
        }
        posix.close(lock_fd)
    }

    if failed {
        os.exit(1)
    }
}

run_unlink :: proc(args: []string) {
    if len(args) < 1 {
        fmt.println("Usage: ubrew unlink [options] <installed_formula> [...]")
        os.exit(1)
    }
    dry_run := false
    names := make([dynamic]string, context.temp_allocator)
    for a in args {
        switch a {
        case "--dry-run", "-n":
            dry_run = true
        case "-h", "--help":
            fmt.println("Usage: ubrew unlink [options] <installed_formula> [...]")
            fmt.println("")
            fmt.println("Remove symlinks for formula’s installed files from the prefix.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  -n, --dry-run  Show what would be unlinked without actually doing it.")
            os.exit(0)
        case:
            if strings.has_prefix(a, "-") {
                fmt.printf("ubrew: unknown unlink flag '%s'\n", a)
                os.exit(1)
            }
            append(&names, a)
        }
    }

    failed := false
    for name in names {
        if !package_name_safe(name) {
            fmt.printf("ubrew: refusing to unlink unsafe name: %s\n", name)
            failed = true
            continue
        }

        unlinked_count := 0
        local_failed := 0

        // Same formula lock as link/install/repair (see run_link).
        lock_fd := posix.FD(-1)
        lock_name, rack := formula_rack_identity(installer.CELLAR_DIR, name)
        if !dry_run {
            fd, lock_ok := acquire_formula_lock(lock_name)
            if !lock_ok {
                fmt.eprintf("Error: could not acquire install lock for %s\n", name)
                failed = true
                continue
            }
            lock_fd = fd
        }

        // Consume pending deferred recovery under the formula lock
        // before bumping the generation (same ordering as run_link):
        // a parked backup (.ubrew_bak_<version>) must be restored to
        // its real version first, or the version-directory walk
        // below skips it, the existing prefix links stay in place,
        // and the generation bump suppresses the snapshot repair
        // that would have removed them — unlink would report
        // success with the links retained. Dry runs take no lock
        // and mutate nothing, so they skip consumption.
        if !dry_run && !consume_deferred_recovery(lock_name) {
            fmt.eprintf("Error: deferred recovery for %s is incomplete; refusing to unlink\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        if !os.is_dir(rack) {
            fmt.printf("ubrew: '%s' is not installed\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        // Invalidate repair snapshots taken before this unlink
        // (under the formula lock): a pending deferred recovery
        // must not recreate the opt links / linked record this
        // command removes. Abort before mutating if the
        // invalidation cannot be recorded.
        if !dry_run && !bump_selection_generation(installer.UBREW_ROOT, lock_name) {
            fmt.eprintf("Error: could not record selection change for %s; refusing to unlink\n", name)
            failed = true
            posix.close(lock_fd)
            continue
        }

        // Unlink the keg's files from ubrew's own prefix and from the
        // shared Homebrew prefix, then drop the linked-keg record.
        formula_marker := fmt.tprintf("%s/%s/", installer.CELLAR_DIR, lock_name)
        if v_infos, v_err := os.read_directory_by_path(rack, -1, context.temp_allocator); v_err == nil {
            for v_info in v_infos {
                if v_info.type == .Directory && is_version_dir(v_info.name) {
                    keg_root := v_info.fullpath
                    installer.unlink_keg_files(keg_root, installer.PREFIX, formula_marker, dry_run, &unlinked_count, &local_failed)
                    if installer.HOMEBREW_PREFIX != installer.PREFIX {
                        installer.unlink_keg_files(keg_root, installer.HOMEBREW_PREFIX, formula_marker, dry_run, &unlinked_count, &local_failed)
                    }
                }
            }
        }

        if local_failed > 0 {
            failed = true
            posix.close(lock_fd)
            continue
        }

        if dry_run {
            fmt.printf("==> Dry run: Would unlink %s (%d link(s))\n", name, unlinked_count)
        } else if !unlink_formula_opt_links(lock_name) {
            // Owned opt link survived: keep the linked record
            // and report failure instead of a clean unlink.
            fmt.eprintf("Error: opt link cleanup for %s incomplete\n", name)
            failed = true
        } else {
            installer.remove_linked_keg_record(lock_name)
            fmt.printf("==> Unlinked %s (%d link(s))\n", name, unlinked_count)
        }
        posix.close(lock_fd)
    }

    if failed {
        os.exit(1)
    }
}

run_home :: proc(args: []string) {
    is_cask := false
    names := make([dynamic]string, context.temp_allocator)
    for a in args {
        switch a {
        case "--cask":
            is_cask = true
        case "--formula":
            is_cask = false
        case:
            if strings.has_prefix(a, "-") {
                fmt.printf("ubrew: unknown home flag '%s'\n", a)
                os.exit(1)
            }
            append(&names, a)
        }
    }
    if len(names) == 0 {
        open_url("https://brew.sh")
        return
    }
    for name in names {
        url := ""
        if is_cask {
            c, err := api.fetch_cask(name)
            if err != nil {
                fmt.printf("ubrew: cannot resolve cask '%s'\n", name)
                continue
            }
            if len(c.homepage) > 0 {
                url = strings.clone(c.homepage, context.temp_allocator)
            }
            api.destroy_cask(c)
        } else {
            f, err := api.fetch_formula(name)
            if err != nil {
                fmt.printf("ubrew: cannot resolve formula '%s'\n", name)
                continue
            }
            if len(f.homepage) > 0 {
                url = strings.clone(f.homepage, context.temp_allocator)
            } else {
                url = fmt.tprintf("https://formulae.brew.sh/formula/%s", name)
            }
            api.destroy_formula(f)
        }
        if url == "" {
            fmt.printf("ubrew: no homepage for '%s'\n", name)
            continue
        }
        open_url(url)
    }
}

open_url :: proc(url: string) {
    fmt.printf("==> Opening %s\n", url)
    if command_exists("xdg-open") {
        platform.exec_cmd("xdg-open", []string{"xdg-open", url})
    } else if command_exists("open") {
        platform.exec_cmd("open", []string{"open", url})
    }
}

run_desc :: proc(args: []string) {
    search_names := false
    search_descs := false
    queries := make([dynamic]string, context.temp_allocator)
    for a in args {
        switch a {
        case "--search", "-s":
            search_names = true
            search_descs = true
        case "--name", "-n":
            search_names = true
        case "--description", "-d":
            search_descs = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.printf("ubrew: unknown desc flag '%s'\n", a)
                os.exit(1)
            }
            append(&queries, a)
        }
    }
    if len(queries) == 0 {
        fmt.println("Usage: ubrew desc <formula> | ubrew desc --search <text>")
        os.exit(1)
    }

    if !search_names && !search_descs {
        // Lookup mode: print "<name>: <desc>" for each named formula.
        for name in queries {
            f, err := api.fetch_formula(name)
            if err != nil {
                fmt.printf("%s: (not found)\n", name)
                continue
            }
            defer api.destroy_formula(f)
            if len(f.desc) > 0 {
                fmt.printf("%s: %s\n", f.name, f.desc)
            } else {
                fmt.printf("%s: (no description)\n", f.name)
            }
        }
        return
    }

    // Search mode: delegate to search_formulae and filter.
    for q in queries {
        results, err := api.search_formulae(q, 50)
        if err != nil {
            continue
        }
        defer api.destroy_formula_search_results(results)
        q_lower := strings.to_lower(q, context.temp_allocator)
        for r in results {
            name_lower := strings.to_lower(r.name, context.temp_allocator)
            desc_lower := strings.to_lower(r.desc, context.temp_allocator)
            hit := false
            if search_names && strings.contains(name_lower, q_lower) {
                hit = true
            }
            if !hit && search_descs && strings.contains(desc_lower, q_lower) {
                hit = true
            }
            if hit {
                fmt.printf("%s: %s\n", r.name, r.desc)
            }
        }
    }
}

run_list_names :: proc(kind: string) {
    // `formulae` and `casks` list every locally installable name. We dump
    // the cached registry and the installed cellar. Best-effort: produces a
    // sorted, de-duplicated list.
    seen := make(map[string]bool, context.temp_allocator)
    names := make([dynamic]string, context.temp_allocator)

    if kind == "formula" {
        cellar := installer.CELLAR_DIR
        if infos, err := os.read_directory_by_path(cellar, -1, context.temp_allocator); err == nil {
            for info in infos {
                if info.type == .Directory && !seen[info.name] {
                    seen[info.name] = true
                    append(&names, info.name)
                }
            }
        }
    } else {
        caskroom := installer.CASKROOM_DIR
        if infos, err := os.read_directory_by_path(caskroom, -1, context.temp_allocator); err == nil {
            for info in infos {
                if info.type == .Directory && !seen[info.name] {
                    seen[info.name] = true
                    append(&names, info.name)
                }
            }
        }
    }

    slice.sort(names[:])
    for n in names {
        fmt.println(n)
    }
}

run_formulae :: proc(args: []string) {
    // `formulae` lists every locally installable formula, one per line.
    // Mirrors `Library/Homebrew/cmd/formulae.rb`:
    //     puts Formula.all(eval_all: true)
    //         .flat_map { |f| [f.full_name, f.name] }.uniq.sort
    // For homebrew-core formulae, `name == full_name` so we only emit `name`.
    // For tap formulae, we emit BOTH the short name and the full
    // `user/repo/name` so both `ubrew install name` and
    // `ubrew install user/repo/name` work. Installed formulae are added at
    // the end as a safety net for stale caches.
    if len(args) > 0 {
        // `brew formulae` accepts --installed, --full-name, --versions etc.
        // We accept them silently (no-op) for brew-compat scripts.
        for a in args {
            if a == "-h" || a == "--help" {
                print_formulae_usage()
                return
            }
        }
    }

    seen := make(map[string]struct{}, context.temp_allocator)
    insert_name :: proc(seen: ^map[string]struct{}, name: string) {
        if name == "" { return }
        if _, exists := seen^[name]; !exists {
            seen^[name] = {}
        }
    }

    // 1. Homebrew-core formulae: pull from the SQLite search database.
    if names := api.get_all_formula_names(context.temp_allocator); names != nil {
        for name in names {
            insert_name(&seen, name)
        }
    } else if data, rerr2 := api.fetch_cached_api_list(api.formula_list_url(), api.FORMULA_LIST_CACHE); rerr2 == nil {
        // Fallback: read the raw 30MB formula.json if the index doesn't
        // exist yet (first run before `update`).
        defer delete(data)
        text := string(data)
        depth, obj_start: int
        for i in 0 ..< len(text) {
            c := text[i]
            if c == '{' {
                if depth == 0 { obj_start = i }
                depth += 1
            } else if c == '}' && depth > 0 {
                depth -= 1
                if depth == 0 {
                    obj := text[obj_start:i+1]
                    if name := api.json_field_string_raw(obj, "name"); name != "" {
                        insert_name(&seen, name)
                    }
                }
            } else if c == '[' && depth == 0 {
                // First '[' opens the array; skip.
            }
        }
    }

    // 2. Tap formulae: walk every tapped repo's Formula listing and emit
    //    both the short name and the full `user/repo/name`.
    tap_entries := tap.read_taps()
    defer {
        for e in tap_entries { tap.destroy_read_tap_entry(e) }
        delete(tap_entries)
    }
    for entry in tap_entries {
        t := tap.tap_from_entry(entry)
        listing_data, ok := api.fetch_tap_listing_cached(t)
        if !ok {
            tap.destroy_tap(t)
            continue
        }
        // Per-iteration cleanup. fetch_tap_listing_cached allocates with
        // context.allocator, so we must release the buffer after parsing.
        // (A `defer` inside a for-loop in Odin defers until function end,
        // which would accumulate one cleanup per tap and OOM on big tap
        // lists — explicit delete at end of iteration is correct.)
        listing_text := string(listing_data)
        i := 0
        for {
            marker := "\"name\""
            found := strings.index(listing_text[i:], marker)
            if found < 0 { break }
            i += found + len(marker)
            for i < len(listing_text) && (listing_text[i] == ' ' || listing_text[i] == ':' || listing_text[i] == '\t') {
                i += 1
            }
            if i >= len(listing_text) || listing_text[i] != '"' { continue }
            i += 1
            end := i
            for end < len(listing_text) && listing_text[end] != '"' {
                end += 1
            }
            if end >= len(listing_text) { break }
            fname := listing_text[i:end]
            if !strings.has_suffix(fname, ".rb") {
                i = end + 1
                continue
            }
            formula_name := fname[:len(fname) - 3]
            insert_name(&seen, formula_name)
            insert_name(&seen, fmt.tprintf("%s/%s", t.name, formula_name))
            i = end + 1
        }
        delete(listing_data)
        tap.destroy_tap(t)
    }

    // 3. Installed formulae: safety net. If a formula was installed then
    //    dropped from the index, we still want it listed.
    cellar := installer.CELLAR_DIR
    if infos, err := os.read_directory_by_path(cellar, -1, context.temp_allocator); err == nil {
        for info in infos {
            if info.type == .Directory {
                insert_name(&seen, info.name)
            }
        }
    }

    // 4. Sort and print. We materialize the set into a slice because Odin
    //    doesn't have a built-in sorted-map iterator.
    names := make([dynamic]string, 0, len(seen), context.temp_allocator)
    for name in seen {
        append(&names, name)
    }
    slice.sort(names[:])
    for n in names {
        fmt.println(n)
    }
}

print_formulae_usage :: proc() {
    fmt.println("Usage: ubrew formulae")
    fmt.println()
    fmt.println("List all locally installable formulae including short names.")
    fmt.println()
    fmt.println("For each tap formula, both the short name and the full")
    fmt.println("`user/repo/name` are printed. Output is sorted and de-duplicated.")
}

run_commands :: proc(args: []string) {
    include_aliases := false
    subcommands := make([dynamic]string, context.temp_allocator)
    defer delete(subcommands)
    for a in args {
        switch a {
        case "-q", "--quiet":
            // accepted; output is already terse
        case "--include-aliases":
            include_aliases = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.printf("ubrew: unknown commands flag '%s'\n", a)
                os.exit(1)
            }
            append(&subcommands, a)
        }
    }

    // Brew-style `commands <subcommand>`: print the path to the file
    // being used when invoking `ubrew <subcommand>`. For ubrew every
    // built-in command lives in the ubrew binary itself, so the path
    // is always the running executable.
    if len(subcommands) > 0 {
        known := ubrew_known_commands(include_aliases)
        for sub in subcommands {
            is_known := false
            for k in known {
                if sub == k {
                    is_known = true
                    break
                }
            }
            if !is_known {
                // Mirror brew: silent failure with non-zero exit so
                // callers can `if path=$(brew commands $cmd)`.
                os.exit(1)
            }
            exe_path, exe_err := os.get_executable_path(context.allocator)
            if exe_err != nil || len(exe_path) == 0 {
                // Fall back to argv[0] if the OS can't resolve it
                // (extremely rare; on Linux /proc/self/exe always works).
                fmt.println(os.args[0])
            } else {
                fmt.println(exe_path)
            }
        }
        return
    }

    for c in ubrew_known_commands(include_aliases) {
        fmt.println(c)
    }
}

// run_command implements the brew `command` subcommand. It takes one or
// more subcommand names and prints the path to the file being used
// when invoking `ubrew <subcommand>`. For ubrew every built-in command
// lives in the ubrew binary itself, so the printed path is always the
// running executable. Unknown commands print
// `Error: Unknown command: ubrew <cmd>` to stderr and exit 1, matching
// the brew behaviour at Library/Homebrew/cmd/command.rb.
run_command :: proc(args: []string) {
    if len(args) == 0 {
        fmt.eprintln("Error: `ubrew command` requires at least one subcommand name")
        fmt.eprintln("Usage: ubrew command <subcommand> [...]")
        os.exit(1)
    }
    // Skip the leading "command" if the dispatch ever routes it in.
    filtered := make([dynamic]string, context.temp_allocator)
    defer delete(filtered)
    for a in args {
        if strings.has_prefix(a, "-") {
            fmt.eprintf("Error: unknown option '%s'\n", a)
            os.exit(1)
        }
        append(&filtered, a)
    }
    if len(filtered) == 0 {
        fmt.eprintln("Error: `ubrew command` requires at least one subcommand name")
        os.exit(1)
    }

    known := ubrew_known_commands(true) // include aliases — `command ls` should resolve to the same path as `command list`
    exe_path, exe_err := os.get_executable_path(context.allocator)
    fallback := os.args[0]
    if exe_err != nil || len(exe_path) == 0 {
        exe_path = fallback
    }
    defer if exe_path != fallback { delete(exe_path) }

    unknown_any := false
    for sub in filtered {
        is_known := false
        for k in known {
            if sub == k {
                is_known = true
                break
            }
        }
        if !is_known {
            fmt.eprintf("Error: Unknown command: ubrew %s\n", sub)
            unknown_any = true
            continue
        }
        fmt.println(exe_path)
    }
    if unknown_any {
        os.exit(1)
    }
}

// run_which_formula prints the names of formulae (one per line) that
// provide an executable named `cmd`. The brew equivalent is
// `brew which-formula <cmd>`. With `--explain`, prints a brew-style
// "Did you mean: ubrew install <name>?" message and exits 0 only if
// at least one match was found (so callers can use it in a shell
// `if` for the command-not-found hook).
run_which_formula :: proc(args: []string) {
    explain := false
    cmds := make([dynamic]string, context.temp_allocator)
    defer delete(cmds)
    for a in args {
        switch a {
        case "--explain":
            explain = true
        case:
            if strings.has_prefix(a, "-") {
                fmt.eprintf("ubrew: unknown which-formula flag '%s'\n", a)
                os.exit(1)
            }
            append(&cmds, a)
        }
    }
    if len(cmds) == 0 {
        fmt.eprintln("Usage: ubrew which-formula [--explain] <cmd> [...]")
        os.exit(1)
    }

    any_match := false
    for cmd in cmds {
        matches := api.which_formula(cmd)
        if len(matches) == 0 {
            if explain {
                fmt.eprintf("No available formula provides %q.\n", cmd)
            }
            continue
        }
        any_match = true
        if explain {
            if len(matches) == 1 {
                fmt.printf("The program %q is not currently installed. You can install it by typing:\n", cmd)
                fmt.printf("  ubrew install %s\n", matches[0])
            } else {
                fmt.printf("The program %q is not currently installed. It is provided by several formulae:\n", cmd)
                for m in matches {
                    fmt.printf("  ubrew install %s\n", m)
                }
            }
        } else {
            for m in matches {
                fmt.println(m)
            }
        }
        // which_formula returns a slice allocated from the caller's
        // context.allocator; free it before the next iteration.
        delete(matches)
    }
    if !any_match {
        os.exit(1)
    }
}

// run_command_not_found_init implements the brew `command-not-found-init`
// subcommand. When stdout is a TTY it prints instructions on how to
// wire the command-not-found hook into the user's shell RC file. When
// stdout is redirected (e.g. `eval "$(ubrew command-not-found-init)"`),
// it prints the actual handler script for the user's shell.
//
// The handler script defines a `command_not_found_handle` (bash) /
// `command_not_found_handler` (zsh) / `fish_command_not_found` (fish)
// function that calls `ubrew which-formula --explain <cmd>` and prints
// a brew-style "did you mean" suggestion or a generic "command not
// found" message.
run_command_not_found_init :: proc() {
    is_tty := os.is_tty(os.stdout)
    shell_name := detect_shell()
    if is_tty {
        print_command_not_found_help(shell_name)
    } else {
        print_command_not_found_handler(shell_name)
    }
}

// detect_shell returns one of "bash", "zsh", "fish" based on the SHELL
// environment variable. Falls back to "bash" when SHELL is unset or
// doesn't match a known shell. Mirrors the `Utils::Shell` logic from
// upstream Homebrew at a much smaller scope.
detect_shell :: proc() -> string {
    sh := os.get_env("SHELL", context.temp_allocator)
    base := sh
    if idx := strings.last_index(sh, "/"); idx >= 0 {
        base = sh[idx+1:]
    }
    switch base {
    case "bash", "zsh", "fish":
        return base
    case:
        return "bash"
    }
}

// command_not_found_init_help_bash is the TTY-mode setup hint for
// bash/zsh shells. Tells the user to add the handler-source line to
// their RC file. Mirrors the brew output at
// Library/Homebrew/cmd/command-not-found-init.rb#help.
@(rodata)
command_not_found_init_help_bash := `# To enable command-not-found handling, add the following to your
# shell startup file (e.g. ~/.bashrc or ~/.zshrc):

eval "$(ubrew command-not-found-init)"

# Then restart your shell, or source the RC file in any open
# terminal. From then on, typing a command that isn't installed
# will suggest the formula that provides it.
`

// command_not_found_init_help_fish is the fish-shell equivalent.
@(rodata)
command_not_found_init_help_fish := `# To enable command-not-found handling, add the following to
# ~/.config/fish/config.fish:

ubrew command-not-found-init | source

# Then restart your shell, or source the file. From then on, typing
# a command that isn't installed will suggest the formula that
# provides it.
`

print_command_not_found_help :: proc(shell_name: string) {
    if shell_name == "fish" {
        fmt.print(command_not_found_init_help_fish)
    } else {
        fmt.print(command_not_found_init_help_bash)
    }
}

// command_not_found_handler_bash is the bash/zsh handler that gets
// sourced into the user's shell. Defines `command_not_found_handle`
// (bash) or `command_not_found_handler` (zsh) which the shell calls
// when a command isn't found. The handler asks `ubrew which-formula`
// for a suggestion; if found, prints the brew-style explanation;
// otherwise falls back to the standard "command not found" message.
@(rodata)
command_not_found_handler_bash := `#
# ubrew command-not-found handler for bash/zsh
# Generated by: ubrew command-not-found-init
# License: MIT
#

if ! command -v ubrew >/dev/null 2>&1; then
    return 0
fi

ubrew_command_not_found_handle() {
    local cmd="$1"

    # Skip self-referential options that the shell itself may try to
    # resolve.
    case "${cmd}" in
        -h|--help|--usage|-?) return 127 ;;
    esac

    # do not run when stdout is not a tty (e.g. inside a pipe or
    # midnight commander), unless explicitly opted in via
    # UBREW_COMMAND_NOT_FOUND_CI.
    if [ -z "${UBREW_COMMAND_NOT_FOUND_CI:-}" ] && { [ -n "${MC_SID:-}" ] || [ ! -t 1 ]; } then
        if [ -n "${BASH_VERSION:-}" ]; then
            echo "${cmd}: command not found"
        elif [ -n "${ZSH_VERSION:-}" ] && autoload is-at-least 2>/dev/null && is-at-least "5.2" "${ZSH_VERSION}"; then
            echo "zsh: command not found: ${cmd}" >&2
        fi
        return 127
    fi

    local txt
    txt="$(ubrew which-formula --explain "${cmd}" 2>/dev/null)"

    if [ -z "${txt}" ]; then
        if [ -n "${BASH_VERSION:-}" ]; then
            echo "${cmd}: command not found"
        elif [ -n "${ZSH_VERSION:-}" ] && autoload is-at-least 2>/dev/null && is-at-least "5.2" "${ZSH_VERSION}"; then
            echo "zsh: command not found: ${cmd}" >&2
        fi
    else
        echo "${txt}"
    fi

    return 127
}

if [ -n "${BASH_VERSION:-}" ]; then
    command_not_found_handle() {
        ubrew_command_not_found_handle "$@"
        return $?
    }
elif [ -n "${ZSH_VERSION:-}" ]; then
    command_not_found_handler() {
        ubrew_command_not_found_handle "$@"
        return $?
    }
fi
`

// command_not_found_handler_fish is the fish equivalent.
@(rodata)
command_not_found_handler_fish := `#
# ubrew command-not-found handler for fish
# Generated by: ubrew command-not-found-init
# License: MIT
#

if not command -v ubrew >/dev/null 2>&1
    return 0
end

function __ubrew_command_not_found
    set -l cmd $argv[1]
    set -l txt

    if test -z "$UBREW_COMMAND_NOT_FOUND_CI"
        if test -n "$MC_SID"; or not isatty 1
            __fish_default_command_not_found_handler $cmd
            return 127
        end
    end

    if not contains -- "$cmd" "-h" "--help" "--usage" "-?"
        set txt (ubrew which-formula --explain $cmd 2>/dev/null)
    end

    if test -z "$txt"
        __fish_default_command_not_found_handler $cmd
    else
        echo $txt
    end
end

function __ubrew_command_not_found_on_event --on-event fish_command_not_found
    __ubrew_command_not_found $argv
end
`

print_command_not_found_handler :: proc(shell_name: string) {
    if shell_name == "fish" {
        fmt.print(command_not_found_handler_fish)
    } else {
        fmt.print(command_not_found_handler_bash)
    }
}

// DEVELOPER_STATE_FILE is where ubrew persists developer-mode state.
// Mirrors Homebrew's `Homebrew::Settings.write("devcmdrun", "true")`,
// which stores `homebrew.devcmdrun` in the Homebrew repo's git config.
// For ubrew (no git-tracked repo) we use a plain file in the system
// state directory. The `UBREW_DEVELOPER` env var always takes
// precedence over the file.
DEVELOPER_STATE_FILE :: "/opt/ubrew/db/developer"

// developer_env_set reports whether the UBREW_DEVELOPER=1 env var is
// set, taking precedence over the on-disk state file.
developer_env_set :: proc() -> bool {
    return os.get_env("UBREW_DEVELOPER", context.temp_allocator) == "1"
}

developer_state :: proc() -> enum { On, Off, Unknown } {
    if developer_env_set() {
        return .On
    }
    data, err := os.read_entire_file(DEVELOPER_STATE_FILE, context.allocator)
    if err != nil {
        return .Unknown
    }
    defer delete(data)
    s := strings.trim_space(string(data))
    if s == "on"  { return .On  }
    if s == "off" { return .Off }
    return .Unknown
}

set_developer_state :: proc(on: bool) -> os.Error {
    // Ensure the parent dir exists. Odin's make_directory_all
    // returns .Exist when the dir is already there; treat that as
    // success (the common case for /opt/ubrew/db which is always
    // present after `ubrew init`).
    path := strings.clone(DEVELOPER_STATE_FILE, context.temp_allocator)
    if slash := strings.last_index(path, "/"); slash > 0 {
        if err := os.make_directory_all(path[:slash], os.Permissions_Default_Directory); err != nil {
            if err != .Exist {
                return err
            }
        }
    }
    payload := on ? "on\n" : "off\n"
    return os.write_entire_file(DEVELOPER_STATE_FILE, payload)
}

// run_developer implements `ubrew developer [on|off|state]`. Mirrors
// the Homebrew `brew developer` command. When developer mode is
// enabled, `update` checks for newer upstream content more frequently
// (5-minute cache TTL instead of 1-hour); the rest is forward-compat
// for future ubrew behaviour changes. Mirrors
// Library/Homebrew/cmd/developer.rb + subcommand/on|off|state.rb.
run_developer :: proc(args: []string) {
    if len(args) == 0 {
        developer_state_print()
        return
    }
    sub := args[0]
    switch sub {
    case "on":
        if err := set_developer_state(true); err != nil {
            fmt.eprintf("ubrew: failed to enable developer mode: %v\n", err)
            os.exit(1)
        }
        fmt.println("Developer mode is now enabled.")
        if developer_env_set() {
            fmt.eprintln("Note: UBREW_DEVELOPER=1 is set, so developer mode will remain enabled regardless of the on-disk state.")
        }
    case "off":
        if err := set_developer_state(false); err != nil {
            fmt.eprintf("ubrew: failed to disable developer mode: %v\n", err)
            os.exit(1)
        }
        fmt.println("Developer mode is now disabled.")
        if developer_env_set() {
            fmt.eprintln("Note: UBREW_DEVELOPER=1 is set; developer mode is still active until that env var is unset.")
        }
    case "state":
        developer_state_print()
    case:
        fmt.eprintf("ubrew: unknown developer subcommand: %s\n", sub)
        fmt.eprintln("Usage: ubrew developer [on|off|state]")
        os.exit(1)
    }
}

developer_state_print :: proc() {
    env_set := developer_env_set()
    st := developer_state()
    enabled := st == .On || env_set
    if env_set {
        fmt.println("Developer mode is enabled because UBREW_DEVELOPER=1 is set.")
    } else if st == .On {
        fmt.println("Developer mode is enabled (last set with `ubrew developer on`).")
    } else if st == .Off {
        fmt.println("Developer mode is disabled (last set with `ubrew developer off`).")
    } else {
        fmt.println("Developer mode is disabled (no prior state).")
    }
    if enabled {
        fmt.println("`update` will use a 5-minute cache TTL and check upstream more aggressively.")
    } else {
        fmt.println("`update` will use the standard 1-hour cache TTL.")
    }
}

// ── exec / x ──
//
// `ubrew exec [--formulae=formula1,formula2,...] [--] command [args...]`
// runs `command` in a PATH populated by Homebrew formulae. The `x`
// alias is a one-letter shortcut.
//
// With --formulae, the listed formulae (and their transitive
// dependencies) are installed if needed; their bin/sbin directories
// are prepended to PATH and the command is run. This is the path
// used by the `#!/usr/bin/env -S ubrew exec --formulae=jq,yq --`
// shebang pattern.
//
// Without --formulae, the command name is looked up against the
// formulae database (executables field of formula.json), the first
// matching formula is installed if needed, and the resolved
// executable is run.

exec_formula_name :: proc(name: string) -> string {
    // Strip the tap prefix (`user/repo/name` -> `name`).
    if idx := strings.last_index(name, "/"); idx >= 0 {
        return name[idx+1:]
    }
    return name
}

exec_formula_latest_keg :: proc(name: string) -> (string, bool) {
    short := exec_formula_name(name)
    cellar := fmt.tprintf("%s/%s", installer.CELLAR_DIR, short)
    cdir := strings.clone_to_cstring(cellar, context.temp_allocator)
    dirp := posix.opendir(cdir)
    if dirp == nil do return "", false
    defer posix.closedir(dirp)

    latest := ""
    for {
        ent := posix.readdir(dirp)
        if ent == nil do break
        cname := cstring(&ent.d_name[0])
        ename := string(cname)
        if ename == "." || ename == ".." || strings.has_prefix(ename, ".") {
            continue
        }
        if ent.d_type == .DIR || ent.d_type == .UNKNOWN {
            if ent.d_type == .UNKNOWN {
                subpath := fmt.tprintf("%s/%s", cellar, ename)
                if !os.is_dir(subpath) do continue
            }
            if latest == "" || is_newer(ename, latest) {
                latest = strings.clone(ename, context.temp_allocator)
            }
        }
    }
    if latest == "" {
        return "", false
    }
    return fmt.tprintf("%s/%s", cellar, latest), true
}

exec_formula_installed :: proc(name: string) -> bool {
    _, ok := exec_formula_latest_keg(name)
    return ok
}

// is_ubrew_owned reports whether the keg at keg_dir was installed by
// ubrew. The Cellar is shared with Homebrew, so the same directory
// could hold either: ubrew writes a stripped-down receipt (no
// "homebrew_version" field), while Homebrew's receipts always start
// with "homebrew_version". So we peek at the first JSON top-level key
// on disk as a fingerprint — no need to fully parse.
//
// Returns false for the (rare) keg that has no receipt at all; safer
// for callers that use this to gate "should we touch ubrew's book".
is_ubrew_owned :: proc(keg_dir: string) -> bool {
    path := fmt.tprintf("%s/INSTALL_RECEIPT.json", keg_dir)
    data, err := os.read_entire_file(path, context.temp_allocator)
    if err != nil {
        return false
    }
    defer delete(data, context.temp_allocator)

    s := strings.trim_space(string(data))
    // Skip the leading '{' if present (always present for receipts).
    if len(s) > 0 && s[0] == '{' {
        s = s[1:]
    }
    // Walk to the first key token: optional whitespace, then quotes,
    // then identifier chars. We compare against "homebrew_version".
    idx := strings.index(s, "\"")
    if idx < 0 {
        return false
    }
    rest := s[idx+1:]
    end := strings.index(rest, "\"")
    if end < 0 {
        return false
    }
    first_key := rest[:end]
    return first_key != "homebrew_version"
}

exec_collect_deps :: proc(name: string, visited: ^map[string]bool) -> [dynamic]string {
    // Topological-ish dep walk: visit each dep once, appending
    // to the result. Order doesn't matter for PATH construction
    // (we de-duplicate), so a pre-order walk is fine.
    out := make([dynamic]string, context.temp_allocator)
    walk :: proc(n: string, v: ^map[string]bool, out: ^[dynamic]string) {
        if n in v { return }
        v[n] = true
        f, err := api.fetch_formula(n)
        if err != nil {
            append(out, n)
            return
        }
        defer api.destroy_formula(f)
        for d in f.dependencies {
            walk(d, v, out)
        }
        append(out, n)
    }
    walk(name, visited, &out)
    return out
}

exec_add_path_entry :: proc(entry: string, entries: ^[dynamic]string) {
    // Skip non-existent dirs (a formula may not have shipped bin/).
    if !os.is_dir(entry) { return }
    for e in entries {
        if e == entry { return }
    }
    append(entries, entry)
}

exec_collect_path_entries :: proc(formulae: []string) -> [dynamic]string {
    out := make([dynamic]string, context.temp_allocator)
    visited := make(map[string]bool, context.allocator)
    defer delete(visited)
    for f in formulae {
        for d in exec_collect_deps(f, &visited) {
            short := exec_formula_name(d)
            exec_add_path_entry(fmt.tprintf("%s/opt/%s/bin", installer.PREFIX, short), &out)
            exec_add_path_entry(fmt.tprintf("%s/opt/%s/sbin", installer.PREFIX, short), &out)
        }
        // Also add the top-level formula's own bin/sbin (it may not
        // be in the dep closure of itself).
        short := exec_formula_name(f)
        exec_add_path_entry(fmt.tprintf("%s/opt/%s/bin", installer.PREFIX, short), &out)
        exec_add_path_entry(fmt.tprintf("%s/opt/%s/sbin", installer.PREFIX, short), &out)
    }
    return out
}

exec_resolve_command_path :: proc(cmd_name: string, formulae: []string) -> (string, bool) {
    // If the command contains a slash, treat it as a literal path
    // and resolve it. execve(2) needs an absolute path.
    if strings.contains_any(cmd_name, "/") {
        abs, err := os.get_absolute_path(cmd_name, context.temp_allocator)
        if err != nil || !os.is_file(abs) {
            return "", false
        }
        return abs, true
    }
    // Otherwise, look for it in the formulae bin/sbin dirs.
    candidates := make([dynamic]string, context.temp_allocator)
    defer delete(candidates)
    for f in formulae {
        short := exec_formula_name(f)
        append(&candidates, fmt.tprintf("%s/opt/%s/bin/%s", installer.PREFIX, short, cmd_name))
        append(&candidates, fmt.tprintf("%s/opt/%s/sbin/%s", installer.PREFIX, short, cmd_name))
        if keg, ok := exec_formula_latest_keg(f); ok {
            append(&candidates, fmt.tprintf("%s/bin/%s", keg, cmd_name))
            append(&candidates, fmt.tprintf("%s/sbin/%s", keg, cmd_name))
        }
    }
    for c in candidates {
        if os.is_file(c) {
            return c, true
        }
    }
    return "", false
}

exec_print_usage :: proc() {
    fmt.println("Usage: ubrew exec [--formulae=formula1,formula2,...] [--] <command> [<args>...]")
    fmt.println("")
    fmt.println("Run <command> in an environment populated by Homebrew formulae.")
    fmt.println("")
    fmt.println("If --formulae is passed, ubrew installs those comma-separated formulae")
    fmt.println("if needed, prepends their executable directories and those of their")
    fmt.println("dependencies to PATH and runs <command>. This allows <command> to be")
    fmt.println("a script path such as ./script.sh.")
    fmt.println("")
    fmt.println("If --formulae is omitted, ubrew finds a formula that provides <command>,")
    fmt.println("installs it if needed and runs that executable.")
    fmt.println("")
    fmt.println("Example: ubrew exec --formulae=jq,yq -- ./script.sh")
    fmt.println("")
    fmt.println("Scripts can also use a shebang on systems with env -S:")
    fmt.println("  #!/usr/bin/env -S ubrew exec --formulae=jq,yq --")
}

// run_exec implements `ubrew exec [--formulae=...] [--] <command> [args...]`.
// Mirrors Library/Homebrew/cmd/exec.rb + cmd/exec.sh. After the PATH
// is rebuilt and the command resolved, the current process is
// replaced via posix.execve(2) so signals and exit codes propagate
// to the caller as if the user had run the command directly.
run_exec :: proc(args: []string) {
    // 1. Parse options.
    formulae_arg := ""
    formulae_seen := false
    i := 0
    parsing_options := true
    for i < len(args) {
        a := args[i]
        if !parsing_options {
            // Past `--` or past the first non-option arg. Stop parsing
            // options; everything from here is the command + its args.
            break
        }
        if a == "--formulae" {
            if i + 1 >= len(args) {
                fmt.eprintln("ubrew exec: --formulae requires a comma-separated formula list.")
                os.exit(1)
            }
            formulae_arg = args[i+1]
            formulae_seen = true
            i += 2
            continue
        }
        if strings.has_prefix(a, "--formulae=") {
            formulae_arg = a[len("--formulae="):]
            formulae_seen = true
            i += 1
            continue
        }
        if a == "-h" || a == "--help" {
            exec_print_usage()
            return
        }
        if a == "--" {
            i += 1
            parsing_options = false
            continue
        }
        if strings.has_prefix(a, "-") {
            fmt.eprintf("ubrew exec: unknown option '%s'\n", a)
            os.exit(1)
        }
        break
    }

    cmd_args := args[i:]
    if len(cmd_args) == 0 {
        // Either we never got a command, or `--formulae=` was empty.
        // Distinguish the two so the error message is actionable.
        if formulae_seen && formulae_arg == "" {
            fmt.eprintln("ubrew exec: --formulae requires a comma-separated formula list.")
            os.exit(1)
        }
        exec_print_usage()
        os.exit(1)
    }
    cmd_name := cmd_args[0]
    _ = cmd_args[1:]

    // 2. Resolve which formulae to make available on PATH.
    formulae := make([dynamic]string, context.temp_allocator)
    if formulae_seen {
        fa := formulae_arg
        for raw in strings.split_iterator(&fa, ",") {
            trimmed := strings.trim_space(raw)
            if trimmed == "" { continue }
            append(&formulae, trimmed)
        }
        if len(formulae) == 0 {
            fmt.eprintln("ubrew exec: --formulae entries must not be empty.")
            os.exit(1)
        }
    } else {
        if strings.contains_any(cmd_name, "/") {
            fmt.eprintln("ubrew exec: executable name must not contain path separators without --formulae.")
            os.exit(1)
        }
        matches := api.which_formula(cmd_name)
        if len(matches) == 0 {
            fmt.eprintf("ubrew exec: no formula found that provides '%s'.\n", cmd_name)
            fmt.eprintln("Try `ubrew install <formula>` first, or use --formulae=<list>.")
            os.exit(1)
        }
        // Prefer an already-installed provider to avoid an install.
        selected := ""
        for m in matches {
            if exec_formula_installed(m) {
                selected = m
                break
            }
        }
        if selected == "" {
            selected = matches[0]
        }
        append(&formulae, selected)
        if !exec_formula_installed(selected) {
            fmt.eprintf("==> Installing %s because it provides %s\n", selected, cmd_name)
        }
    }

    // 3. Install any formulae that are not already installed.
    for f in formulae {
        if !exec_formula_installed(f) {
            if !install_formula_by_name(f, false) {
                fmt.eprintf("ubrew exec: failed to install %s\n", f)
                os.exit(1)
            }
        }
    }

    // 4. Build the PATH entries (formulae + transitive deps).
    path_entries := exec_collect_path_entries(formulae[:])

    // 5. Set PATH for the child.
    new_path := strings.join(path_entries[:], ":")
    orig_path, has_path := os.lookup_env_alloc("PATH", context.temp_allocator)
    if has_path {
        if new_path != "" {
            new_path = strings.concatenate({new_path, ":", orig_path}, context.allocator)
        } else {
            new_path = orig_path
        }
    }
    os.set_env("PATH", new_path)

    // 6. Resolve the command to an absolute path.
    exe_path, ok := exec_resolve_command_path(cmd_name, formulae[:])
    if !ok {
        if formulae_seen {
            fmt.eprintf("ubrew exec: '%s' not found in PATH after installing %s.\n", cmd_name, formulae[:])
        } else {
            fmt.eprintf("ubrew exec: '%s' was not found in %s's bin/sbin directories.\n", cmd_name, formulae[0])
        }
        os.exit(1)
    }

    // 7. Replace the current process with the command.
    // argv = [cmd_name, cmd_rest..., nil]
    argv := make([]cstring, len(cmd_args) + 1, context.allocator)
    for j in 0..<len(cmd_args) {
        argv[j] = strings.clone_to_cstring(cmd_args[j], context.allocator)
    }
    argv[len(cmd_args)] = nil

    exe_cstr := strings.clone_to_cstring(exe_path, context.allocator)
    platform.restore_sigxfsz_default()
    platform.restore_sigpipe_default()
    posix.execve(exe_cstr, &argv[0], posix.environ)
    // execve only returns on failure.
    fmt.eprintf("ubrew exec: execve(%s) failed: %s\n", exe_path, posix.strerror(posix.errno()))
    os.exit(127)
}

// ubrew_primary_commands and ubrew_alias_commands are file-scope
// (static-memory) slices of subcommand names. Used as the single
// source of truth by `commands <subcommand>` and `command <subcommand>`
// lookups. Aliases map back to their primary command in the main()
// dispatch. NOTE: a function cannot safely return a `[]string{...}`
// compound literal (the literal lives on the caller's stack), so the
// lists live at file scope.
ubrew_primary_commands := []string{
    "alias", "autoremove", "bundle", "casks", "cat", "cleanup", "command", "command-not-found-init",
    "commands", "completions", "config",
    "deps", "desc", "developer", "doctor", "exec", "fetch", "formulae", "gc", "help", "history", "home",
    "info", "init", "install", "leaves", "link", "list", "migrate", "mirror",
    "nuke", "outdated", "pin", "readall", "reinstall", "remove", "search",
    "shellenv", "tap", "trust", "unlink", "unpin", "untap", "untrust", "update", "upgrade", "uses",
    "version", "where", "which", "which-formula",
}
ubrew_alias_commands := []string{
    "abv", "clean", "dr", "env", "homepage", "i", "ln", "ls", "rm", "s",
    "service", "ui", "uninstall", "up", "wh", "x",
}

ubrew_option_commands := []string{
    "--prefix", "--cellar", "--caskroom", "--cache", "--repo", "--repository", "-S",
    "--version", "-v", "--help", "-h",
}

// ubrew_known_commands returns the canonical list of ubrew subcommand
// names. If `include_aliases` is true, aliases are appended to the
// primary list (the result is allocated on the heap; the caller may
// iterate it but should not retain the pointer past the call).
ubrew_known_commands :: proc(include_aliases: bool) -> []string {
    if !include_aliases {
        return ubrew_primary_commands[:]
    }
    out := make([dynamic]string, 0, len(ubrew_primary_commands) + len(ubrew_alias_commands), context.temp_allocator)
    for p in ubrew_primary_commands { append(&out, p) }
    for a in ubrew_alias_commands { append(&out, a) }
    return out[:]
}

is_builtin_command :: proc(cmd: string) -> bool {
    for p in ubrew_primary_commands {
        if cmd == p do return true
    }
    for a in ubrew_alias_commands {
        if cmd == a do return true
    }
    for o in ubrew_option_commands {
        if cmd == o do return true
    }
    return false
}

// ── path queries & shellenv ──

run_path_query :: proc(which: string, args: []string) {
    switch which {
    case "--prefix":
        if len(args) == 0 {
            fmt.println(installer.PREFIX)
            return
        }
        for name in args {
            fmt.printf("%s/opt/%s\n", installer.PREFIX, name)
        }
    case "--cellar":
    	if len(args) == 0 {
    		fmt.printf("%s\n", installer.CELLAR_DIR)
    		return
    	}
    	for name in args {
    		fmt.printf("%s/%s\n", installer.CELLAR_DIR, name)
    	}
    case "--caskroom":
    	if len(args) == 0 {
    		fmt.printf("%s\n", installer.CASKROOM_DIR)
    		return
    	}
    	for name in args {
    		fmt.printf("%s/%s\n", installer.CASKROOM_DIR, name)
    	}
    case "--cache":
        if len(args) == 0 {
            fmt.println(installer.CACHE_DIR)
            return
        }
        for name in args {
            if strings.has_prefix(name, "-") do continue
            if f, err := api.fetch_formula(name); err == nil {
                if f.bottle_sha256 != "" {
                    blob_buf := [512]u8{}
                    blob_path := store.blob_path(f.bottle_sha256, blob_buf[:])
                    if os.is_file(blob_path) {
                        fmt.println(blob_path)
                    } else {
                        fmt.printf("%s/%s-%s.bottle.tar.gz\n", installer.CACHE_DIR, f.name, f.version)
                    }
                } else {
                    fmt.printf("%s/%s-%s.bottle.tar.gz\n", installer.CACHE_DIR, f.name, f.version)
                }
                api.destroy_formula(f)
            } else if c, cerr := api.fetch_cask(name); cerr == nil {
                if c.sha256 != "" {
                    blob_buf := [512]u8{}
                    blob_path := store.blob_path(c.sha256, blob_buf[:])
                    if os.is_file(blob_path) {
                        fmt.println(blob_path)
                    } else {
                        fmt.println(installer.cask_download_path(c))
                    }
                } else {
                    fmt.println(installer.cask_download_path(c))
                }
                api.destroy_cask(c)
            } else {
                fmt.printf("%s/%s\n", installer.CACHE_DIR, name)
            }
        }
    case "--repo", "--repository":
        // With no args, report the ubrew root. With args, report the per-tap
        // store path: the git clone in shared mode (matching `brew --repo
        // <tap>`), else the fetch cache dir.
        if len(args) == 0 {
            fmt.println(installer.UBREW_ROOT)
            return
        }
        for name in args {
            if tap.mode() == .Shared && !strings.has_prefix(name, "homebrew/") {
                fmt.println(tap.shared_tap_dir(name))
            } else {
                fmt.printf("%s/cache/taps/%s\n", installer.UBREW_ROOT, name)
            }
        }
    case:
        fmt.printf("ubrew: unknown path query '%s'\n", which)
        os.exit(1)
    }
}

run_config :: proc() {
    fmt.println("=== ubrew configuration ===")
    fmt.printf("UBREW_ROOT   = %s\n", platform.get_ubrew_root())
    fmt.printf("UBREW_PREFIX = %s\n", platform.get_ubrew_prefix())
    fmt.printf("UBREW_CELLAR = %s\n", platform.get_cellar_dir())
    fmt.printf("UBREW_CASKROOM = %s\n", platform.get_caskroom_dir())
    fmt.printf("UBREW_BIN    = %s\n", platform.get_bin_dir())
    fmt.println("--- Homebrew equivalents ---")
    fmt.printf("HOMEBREW_PREFIX = %s\n", platform.get_homebrew_prefix())
    fmt.printf("HOMEBREW_CELLAR = %s\n", platform.get_cellar_dir())
    fmt.printf("HOMEBREW_CASKROOM = %s\n", platform.get_caskroom_dir())
    fmt.printf("HOMEBREW_BIN = %s\n", platform.get_bin_dir())
}

run_shellenv :: proc(args: []string) {
    shell := "bash"
    if len(args) > 0 {
        shell = args[0]
    }
    bin := platform.get_bin_dir()
    prefix := platform.get_homebrew_prefix()
    cellar := platform.get_cellar_dir()
    // HOMEBREW_REPOSITORY is the brew git checkout root: on Linux that is
    // <prefix>/Homebrew (where Library/Taps lives); on macOS the checkout
    // IS the prefix itself (/opt/homebrew or /usr/local).
    repository: string
    when ODIN_OS == .Linux {
        repository = fmt.tprintf("%s/Homebrew", prefix)
    } else {
        repository = prefix
    }
    switch shell {
    case "bash", "zsh", "sh":
        fmt.printf("export HOMEBREW_PREFIX=\"%s\"\n", prefix)
        fmt.printf("export HOMEBREW_CELLAR=\"%s\"\n", cellar)
        fmt.printf("export HOMEBREW_REPOSITORY=\"%s\"\n", repository)
        fmt.printf("export UBREW_PREFIX=\"%s\"\n", platform.get_ubrew_prefix())
        fmt.printf("export UBREW_CELLAR=\"%s\"\n", cellar)
        fmt.printf("export PATH=\"%s:$PATH\"\n", bin)
    case "fish":
        fmt.printf("set -gx HOMEBREW_PREFIX \"%s\"\n", prefix)
        fmt.printf("set -gx HOMEBREW_CELLAR \"%s\"\n", cellar)
        fmt.printf("set -gx HOMEBREW_REPOSITORY \"%s\"\n", repository)
        fmt.printf("set -gx UBREW_PREFIX \"%s\"\n", platform.get_ubrew_prefix())
        fmt.printf("set -gx UBREW_CELLAR \"%s\"\n", cellar)
        fmt.printf("set -gx PATH \"%s\" $PATH\n", bin)
    case "csh", "tcsh":
        fmt.printf("setenv HOMEBREW_PREFIX \"%s\"\n", prefix)
        fmt.printf("setenv HOMEBREW_CELLAR \"%s\"\n", cellar)
        fmt.printf("setenv HOMEBREW_REPOSITORY \"%s\"\n", repository)
        fmt.printf("setenv UBREW_PREFIX \"%s\"\n", platform.get_ubrew_prefix())
        fmt.printf("setenv UBREW_CELLAR \"%s\"\n", cellar)
        fmt.printf("setenv PATH \"%s:$PATH\"\n", bin)
    case "pwsh":
        fmt.printf("$env:HOMEBREW_PREFIX = \"%s\"\n", prefix)
        fmt.printf("$env:HOMEBREW_CELLAR = \"%s\"\n", cellar)
        fmt.printf("$env:HOMEBREW_REPOSITORY = \"%s\"\n", repository)
        fmt.printf("$env:UBREW_PREFIX = \"%s\"\n", platform.get_ubrew_prefix())
        fmt.printf("$env:UBREW_CELLAR = \"%s\"\n", cellar)
        fmt.printf("$env:PATH = \"%s:$env:PATH\"\n", bin)
    case "nu":
        fmt.println("# Add to your config.nu:")
        fmt.printf("$env.HOMEBREW_PREFIX = '%s'\n", prefix)
        fmt.printf("$env.HOMEBREW_CELLAR = '%s'\n", cellar)
        fmt.printf("$env.HOMEBREW_REPOSITORY = '%s'\n", repository)
        fmt.printf("$env.UBREW_PREFIX = '%s'\n", platform.get_ubrew_prefix())
        fmt.printf("$env.UBREW_CELLAR = '%s'\n", cellar)
        fmt.printf("$env.PATH = ($env.PATH | split row (char esep) | prepend '%s')\n", bin)
    case:
        fmt.printf("ubrew: unsupported shell '%s' (try bash|zsh|fish|csh|tcsh|pwsh|nu)\n", shell)
        os.exit(1)
    }
}

// ── shell completions ──

run_completions :: proc(args: []string) {
    COMPLETIONS_STATE_FILE :: "/opt/ubrew/db/completions"

    read_completions_state :: proc() -> bool {
        data, rerr := os.read_entire_file(COMPLETIONS_STATE_FILE, context.temp_allocator)
        if rerr != nil {
            return false
        }
        return string(data) == "true"
    }

    write_completions_state :: proc(state: bool) -> bool {
        dir := "/opt/ubrew/db"
        os.make_directory_all(dir, os.perm(0o755))
        output := "true" if state else "false"
        werr := os.write_entire_file_from_string(COMPLETIONS_STATE_FILE, output)
        return werr == nil
    }

    subcommand := "state"
    if len(args) > 0 {
        subcommand = args[0]
    }

    if subcommand == "-h" || subcommand == "--help" || subcommand == "help" {
        fmt.println("Control whether Homebrew automatically links external tap shell completion files.")
        fmt.println()
        fmt.println("Usage: ubrew completions [subcommand]")
        fmt.println()
        fmt.println("Subcommands:")
        fmt.println("  link     Link Homebrew’s completions.")
        fmt.println("  unlink   Unlink Homebrew’s completions.")
        fmt.println("  state    Display the current state of Homebrew’s completions.")
        fmt.println()
        fmt.println("Completions script generation:")
        fmt.println("  ubrew completions <shell>  Emit shell completion script (try zsh|bash|fish|nushell)")
        return
    }

    switch subcommand {
    case "link":
        write_completions_state(true)
    case "unlink":
        write_completions_state(false)
    case "state":
        if read_completions_state() {
            fmt.println("Completions are linked.")
        } else {
            fmt.println("Completions are unlinked.")
        }
    case "zsh":
        fmt.println("#compdef ubrew")
        fmt.println("_ubrew() {")
        fmt.println("  local -a cmds")
        fmt.println("  cmds=(")
        fmt.println("    'autoremove:remove unused dependencies'")
        fmt.println("    'bundle:dump installed packages as a Brewfile'")
        fmt.println("    'casks:list all installable casks'")
        fmt.println("    'cleanup:remove stale caches and broken bin links'")
        fmt.println("    'command:show path to file implementing subcommand'")
        fmt.println("    'command-not-found-init:initialize command-not-found handler'")
        fmt.println("    'commands:list available commands'")
        fmt.println("    'completions:emit shell completion script'")
        fmt.println("    'deps:show formula dependencies'")
        fmt.println("    'desc:show package description'")
        fmt.println("    'developer:manage developer mode'")
        fmt.println("    'doctor:check installation health'")
        fmt.println("    'exec:run command in PATH populated by formulae'")
        fmt.println("    'formulae:list all installable formulae'")
        fmt.println("    'gc:garbage collect unreferenced store entries'")
        fmt.println("    'help:show help'")
        fmt.println("    'history:show package version history'")
        fmt.println("    'home:open package homepage in browser'")
        fmt.println("    'info:show package metadata'")
        fmt.println("    'init:create /opt/ubrew directory tree'")
        fmt.println("    'install:install formula or cask'")
        fmt.println("    'leaves:list packages with no dependents'")
        fmt.println("    'link:symlink a keg into the prefix'")
        fmt.println("    'list:list installed packages'")
        fmt.println("    'migrate:migrate from a foreign Cellar'")
        fmt.println("    'mirror:manage offline mirrors'")
        fmt.println("    'nuke:completely uninstall ubrew and all packages'")
        fmt.println("    'outdated:list outdated packages'")
        fmt.println("    'pin:pin a package'")
        fmt.println("    'reinstall:remove and install a formula again'")
        fmt.println("    'remove:uninstall a package'")
        fmt.println("    'search:search for formulae and casks'")
        fmt.println("    'shellenv:print shell init lines'")
        fmt.println("    'tap:manage 3rd-party tap repositories'")
        fmt.println("    'unlink:remove a kegs symlinks'")
        fmt.println("    'unpin:unpin a package'")
        fmt.println("    'untap:untap a 3rd-party repository'")
        fmt.println("    'update:update registries and taps'")
        fmt.println("    'upgrade:upgrade outdated packages'")
        fmt.println("    'version:show version'")
        fmt.println("    'where:show installed file paths'")
        fmt.println("    'which-formula:find formula providing an executable'")
        fmt.println("  )")
        fmt.println("  _describe 'ubrew command' cmds")
        fmt.println("}")
        fmt.println("compdef _ubrew ubrew")
    case "bash":
        fmt.println("_ubrew_completions() {")
        fmt.println("  local cur cmds")
        fmt.println("  cur=\"${COMP_WORDS[COMP_CWORD]}\"")
        fmt.println("  cmds=\"autoremove bundle casks cleanup command command-not-found-init \\")
        fmt.println("        commands completions deps desc developer doctor exec formulae \\")
        fmt.println("        gc help history home info init install leaves link list \\")
        fmt.println("        migrate mirror nuke outdated pin reinstall remove search \\")
        fmt.println("        shellenv tap unlink unpin untap update upgrade version \\")
        fmt.println("        where which-formula --prefix --cellar --caskroom --cache \\")
        fmt.println("        --repo --version\"")
        fmt.println("  if [ \"$COMP_CWORD\" -eq 1 ]; then")
        fmt.println("    COMPREPLY=( $(compgen -W \"$cmds\" -- \"$cur\") )")
        fmt.println("  fi")
        fmt.println("  return 0")
        fmt.println("}")
        fmt.println("complete -F _ubrew_completions ubrew")
    case "fish":
        cmds := []string{
            "autoremove", "bundle", "casks", "cleanup", "command", "command-not-found-init",
            "commands", "completions", "deps", "desc", "developer", "doctor", "exec", "formulae",
            "gc", "help", "history", "home", "info", "init", "install", "leaves", "link", "list",
            "migrate", "mirror", "nuke", "outdated", "pin", "reinstall", "remove", "search",
            "shellenv", "tap", "unlink", "unpin", "untap", "update", "upgrade", "version",
            "where", "which-formula",
        }
        for c in cmds {
            fmt.printf("complete -c ubrew -n '__fish_use_subcommand' -a '%s'\n", c)
        }
    case "nushell", "nu":
        fmt.println("def \"nu-complete ubrew commands\" [] {")
        fmt.println("  [")
        fmt.println("    { value: \"autoremove\", description: \"Remove unused dependencies\" }")
        fmt.println("    { value: \"bundle\", description: \"Dump installed packages as a Brewfile\" }")
        fmt.println("    { value: \"casks\", description: \"List all installable casks\" }")
        fmt.println("    { value: \"cleanup\", description: \"Remove stale cache files and broken bin links\" }")
        fmt.println("    { value: \"command\", description: \"Show path to file implementing subcommand\" }")
        fmt.println("    { value: \"command-not-found-init\", description: \"Initialize command-not-found handler\" }")
        fmt.println("    { value: \"commands\", description: \"List available commands\" }")
        fmt.println("    { value: \"completions\", description: \"Emit shell completion script\" }")
        fmt.println("    { value: \"deps\", description: \"Show formula dependencies\" }")
        fmt.println("    { value: \"desc\", description: \"Show package description\" }")
        fmt.println("    { value: \"developer\", description: \"Manage developer mode\" }")
        fmt.println("    { value: \"doctor\", description: \"Check ubrew installation health\" }")
        fmt.println("    { value: \"exec\", description: \"Run command in PATH populated by formulae\" }")
        fmt.println("    { value: \"formulae\", description: \"List all installable formulae\" }")
        fmt.println("    { value: \"gc\", description: \"Garbage collect unreferenced store entries\" }")
        fmt.println("    { value: \"help\", description: \"Show help\" }")
        fmt.println("    { value: \"history\", description: \"Show package version history\" }")
        fmt.println("    { value: \"home\", description: \"Open package homepage in browser\" }")
        fmt.println("    { value: \"info\", description: \"Show package metadata\" }")
        fmt.println("    { value: \"init\", description: \"Create /opt/ubrew directory tree\" }")
        fmt.println("    { value: \"install\", description: \"Install formula or cask\" }")
        fmt.println("    { value: \"leaves\", description: \"List packages with no dependents\" }")
        fmt.println("    { value: \"link\", description: \"Symlink a keg into the prefix\" }")
        fmt.println("    { value: \"list\", description: \"List installed packages\" }")
        fmt.println("    { value: \"migrate\", description: \"Migrate from a foreign Cellar\" }")
        fmt.println("    { value: \"mirror\", description: \"Manage offline mirrors\" }")
        fmt.println("    { value: \"nuke\", description: \"Completely uninstall ubrew and all packages\" }")
        fmt.println("    { value: \"outdated\", description: \"List outdated packages\" }")
        fmt.println("    { value: \"pin\", description: \"Pin a package\" }")
        fmt.println("    { value: \"reinstall\", description: \"Remove and install a formula again\" }")
        fmt.println("    { value: \"remove\", description: \"Uninstall a package\" }")
        fmt.println("    { value: \"search\", description: \"Search for formulae and casks\" }")
        fmt.println("    { value: \"shellenv\", description: \"Print shell init lines\" }")
        fmt.println("    { value: \"tap\", description: \"Manage 3rd-party tap repositories\" }")
        fmt.println("    { value: \"unlink\", description: \"Remove a keg's symlinks\" }")
        fmt.println("    { value: \"unpin\", description: \"Unpin a package\" }")
        fmt.println("    { value: \"untap\", description: \"Untap a 3rd-party repository\" }")
        fmt.println("    { value: \"update\", description: \"Update registries and taps\" }")
        fmt.println("    { value: \"upgrade\", description: \"Upgrade outdated packages\" }")
        fmt.println("    { value: \"version\", description: \"Show version\" }")
        fmt.println("    { value: \"where\", description: \"Show installed file paths\" }")
        fmt.println("    { value: \"which-formula\", description: \"Find formula providing an executable\" }")
        fmt.println("  ]")
        fmt.println("}")
        fmt.println()
        fmt.println("export extern \"ubrew\" [")
        fmt.println("  command?: string@\"nu-complete ubrew commands\"")
        fmt.println("]")
    case:
        fmt.printf("ubrew: unsupported completions subcommand or shell '%s' (try link|unlink|state or zsh|bash|fish|nushell)\n", subcommand)
        os.exit(1)
    }
}

main :: proc() {
    // Ignore SIGXFSZ so a write past RLIMIT_FSIZE returns EFBIG instead of
    // terminating ubrew: in-process writers (libcurl download callback,
    // report/history writes) handle write errors and clean up their stage
    // files, which a signal death would skip. Forked children reset it to
    // the default in platform.reset_child_signals.
    platform.ignore_sigxfsz()
    // Ignore SIGPIPE likewise: libcurl transfers run with NOSIGNAL, so
    // a closed-peer write must surface as a transfer error (EPIPE),
    // not terminate ubrew before stage cleanup. Forked children reset
    // it to the default in platform.reset_child_signals.
    platform.ignore_sigpipe()
    when ODIN_DEBUG {
        track: mem.Tracking_Allocator
        mem.tracking_allocator_init(&track, context.allocator)
        context.allocator = mem.tracking_allocator(&track)

        defer {
            if len(track.allocation_map) > 0 {
                fmt.eprintf("=== %v allocations not freed: ===\n", len(track.allocation_map))
                for _, entry in track.allocation_map {
                    fmt.eprintf("- %v bytes @ %v\n", entry.size, entry.location)
                }
            }
            if len(track.bad_free_array) > 0 {
                fmt.eprintf("=== %v incorrect frees: ===\n", len(track.bad_free_array))
                for entry in track.bad_free_array {
                    fmt.eprintf("- %p @ %v\n", entry.memory, entry.location)
                }
            }
            mem.tracking_allocator_destroy(&track)
        }
    }

    if len(os.args) < 2 || os.args[1] == "--help" || os.args[1] == "-h" {
        print_usage()
        os.exit(0)
    }

    cmd := os.args[1]
    args_slice := os.args[2:]

    if cmd == "help" {
        if len(os.args) < 3 {
            print_usage()
            os.exit(0)
        }
        cmd = os.args[2]
        args_slice = []string{"--help"}
    }

    if cmd == "version" || cmd == "--version" || cmd == "-v" {
        fmt.printf("ubrew %s\n", UBREW_VERSION)
        os.exit(0)
    }

    // Initialize runtime paths from UBREW_*/HOMEBREW_* env vars
    // before any path-dependent work (install, list, doctor, etc).
    installer.init_paths()
    api.init_paths()
    store.init_paths()
    tap.init_paths()
    history.init_paths()

    // Hidden internal plumbing for Phase-3 child-process installs.
    // Dispatched before alias expansion (and absent from usage,
    // completions, and the known-commands list) so it can never be
    // shadowed or discovered by accident. Always exits.
    if cmd == "__install-one" {
        run_install_one(args_slice)
        return
    }

    // User-defined alias expansion: only read alias file from disk if cmd
    // is not already a built-in command. Built-in commands can never be shadowed.
    if !is_builtin_command(cmd) {
        user_aliases := read_aliases()
        defer delete(user_aliases)
        if target_cmd, found := user_aliases[cmd]; found {
            cmd = target_cmd
        }
    }

    // handle alias/readall dispatch AFTER help rewrites cmd, so
    // `ubrew help alias` / `ubrew help readall` resolve instead of
    // reporting an unknown command.
    if cmd == "alias" {
        run_alias(args_slice)
        return
    }

    if cmd == "readall" {
        run_readall(args_slice)
        return
    }

    if cmd == "init" {
        run_init()
        return
    }

    if cmd == "list" || cmd == "ls" {
        run_list(args_slice)
        return
    }

    if cmd == "leaves" {
        run_leaves()
        return
    }

    if cmd == "remove" || cmd == "uninstall" || cmd == "rm" || cmd == "ui" {
        run_remove(args_slice)
        return
    }

    if cmd == "reinstall" {
        run_reinstall(args_slice)
        return
    }

    if cmd == "tap" {
        run_tap(args_slice)
        return
    }

    if cmd == "untap" {
        run_untap(args_slice)
        return
    }

    if cmd == "where" || cmd == "wh" {
        run_where(args_slice)
        return
    }

    if cmd == "doctor" || cmd == "dr" {
        run_doctor(args_slice)
        return
    }

    if cmd == "bundle" {
        run_bundle(args_slice)
        return
    }

    if cmd == "deps" {
        run_deps(args_slice)
        return
    }

    if cmd == "uses" {
        run_uses(args_slice)
        return
    }

    if cmd == "cat" {
        run_cat(args_slice)
        return
    }

    if cmd == "which" {
        run_which(args_slice)
        return
    }

    if cmd == "fetch" {
        run_fetch(args_slice)
        return
    }

    if cmd == "migrate" {
        run_migrate()
        return
    }

    if cmd == "mirror" {
        run_mirror(args_slice)
        return
    }

    if cmd == "trust" {
        run_trust(args_slice)
        return
    }

    if cmd == "untrust" {
        run_untrust(args_slice)
        return
    }

    if cmd == "update" || cmd == "up" {
        // Propagate run_update's snapshot result (W8): an explicit update
        // must fail when the metadata snapshot could not be established,
        // matching how install/upgrade abort on maybe_auto_update failure.
        if !run_update(args_slice) {
            os.exit(1)
        }
        return
    }

    if cmd == "upgrade" {
        run_upgrade(args_slice)
        return
    }

    if cmd == "outdated" {
        run_outdated(args_slice)
        return
    }

    if cmd == "cleanup" || cmd == "clean" {
        run_cleanup(args_slice)
        return
    }

    if cmd == "pin" {
        run_pin(args_slice)
        return
    }

    if cmd == "unpin" {
        run_unpin(args_slice)
        return
    }

    if cmd == "link" || cmd == "ln" {
        run_link(args_slice)
        return
    }

    if cmd == "unlink" {
        run_unlink(args_slice)
        return
    }

    if cmd == "home" || cmd == "homepage" {
        run_home(args_slice)
        return
    }

    if cmd == "desc" {
        run_desc(args_slice)
        return
    }

    if cmd == "autoremove" {
        run_autoremove(args_slice)
        return
    }

    if cmd == "gc" {
        run_gc(args_slice)
        return
    }

    if cmd == "history" {
        run_history(args_slice)
        return
    }

    if cmd == "formulae" {
        run_formulae(args_slice)
        return
    }

    if cmd == "casks" {
        run_list_names("cask")
        return
    }

    if cmd == "commands" {
        run_commands(args_slice)
        return
    }

    if cmd == "command" {
        run_command(args_slice)
        return
    }

    if cmd == "command-not-found-init" {
        run_command_not_found_init()
        return
    }

    if cmd == "which-formula" {
        run_which_formula(args_slice)
        return
    }

    if cmd == "developer" {
        run_developer(args_slice)
        return
    }

    if cmd == "exec" || cmd == "x" {
        run_exec(args_slice)
        return
    }

    if cmd == "--prefix" || cmd == "--cellar" || cmd == "--caskroom" ||
       cmd == "--cache" || cmd == "--repo" || cmd == "--repository" {
        run_path_query(cmd, args_slice)
        return
    }

    if cmd == "config" {
        run_config()
        return
    }

    if cmd == "shellenv" || cmd == "env" {
        run_shellenv(args_slice)
        return
    }

    if cmd == "completions" {
        run_completions(args_slice)
        return
    }

    if cmd == "search" || cmd == "s" || cmd == "-S" {
        run_search(args_slice)
        return
    }

    if cmd == "info" || cmd == "abv" {
        run_info(args_slice)
        return
    }

    if cmd == "install" {
        run_install(args_slice)
        return
    }

    if cmd == "nuke" {
        run_nuke(args_slice)
        return
    }

    fmt.printf("ubrew: unknown command '%s'\n\n", cmd)
    print_usage()
    os.exit(1)
}

run_search :: proc(args_slice: []string) {
    flags := struct {
        formula_only: bool,
        cask_only:    bool,
        desc:         bool,
        pull_request: bool,
        open:         bool,
        closed:       bool,
        alpine:       bool,
        repology:     bool,
        macports:     bool,
        fink:         bool,
        opensuse:     bool,
        fedora:       bool,
        archlinux:    bool,
        debian:       bool,
        ubuntu:       bool,
    }{}

    pkg_names := make([dynamic]string, context.temp_allocator)

    for arg in args_slice {
        if arg == "--formula" {
            flags.formula_only = true
        } else if arg == "--cask" {
            flags.cask_only = true
        } else if arg == "--desc" {
            flags.desc = true
        } else if arg == "--pull-request" {
            flags.pull_request = true
        } else if arg == "--open" {
            flags.open = true
        } else if arg == "--closed" {
            flags.closed = true
        } else if arg == "--alpine" {
            flags.alpine = true
        } else if arg == "--repology" {
            flags.repology = true
        } else if arg == "--macports" {
            flags.macports = true
        } else if arg == "--fink" {
            flags.fink = true
        } else if arg == "--opensuse" {
            flags.opensuse = true
        } else if arg == "--fedora" {
            flags.fedora = true
        } else if arg == "--archlinux" {
            flags.archlinux = true
        } else if arg == "--debian" {
            flags.debian = true
        } else if arg == "--ubuntu" {
            flags.ubuntu = true
        } else if arg == "-h" || arg == "--help" {
            fmt.println("Usage: ubrew search [options] <text|/regex/> [...]")
            fmt.println("")
            fmt.println("Perform a substring or regular expression search of casks and formulae.")
            fmt.println("")
            fmt.println("Options:")
            fmt.println("  --formula       Search for formulae.")
            fmt.println("  --cask          Search for casks.")
            fmt.println("  --desc          Search names and descriptions.")
            fmt.println("  --pull-request  Search for GitHub pull requests.")
            fmt.println("  --open          Search only open pull requests.")
            fmt.println("  --closed        Search only closed pull requests.")
            fmt.println("  --alpine        Search Alpine Linux packages.")
            fmt.println("  --repology      Search Repology projects.")
            fmt.println("  --macports      Search MacPorts ports.")
            fmt.println("  --fink          Search Fink packages.")
            fmt.println("  --opensuse      Search OpenSUSE packages.")
            fmt.println("  --fedora        Search Fedora packages.")
            fmt.println("  --archlinux     Search Arch Linux packages.")
            fmt.println("  --debian        Search Debian packages.")
            fmt.println("  --ubuntu        Search Ubuntu packages.")
            os.exit(0)
        } else if strings.has_prefix(arg, "-") {
            fmt.printf("ubrew: unknown search flag '%s'\n", arg)
            os.exit(1)
        } else {
            append(&pkg_names, arg)
        }
    }

    if len(pkg_names) == 0 {
        fmt.println("Usage: ubrew search [options] <text|/regex/> [...]")
        os.exit(1)
    }

    // PR Search
    if flags.pull_request || flags.open || flags.closed {
        gh_args := make([dynamic]string, context.temp_allocator)
        append(&gh_args, "gh")
        append(&gh_args, "pr")
        append(&gh_args, "list")

        q_b := strings.builder_make(context.temp_allocator)
        for name, idx in pkg_names {
            if idx > 0 do strings.write_string(&q_b, " ")
            strings.write_string(&q_b, name)
        }
        query := strings.to_string(q_b)

        append(&gh_args, "--search")
        append(&gh_args, query)

        if flags.open {
            append(&gh_args, "--state")
            append(&gh_args, "open")
        } else if flags.closed {
            append(&gh_args, "--state")
            append(&gh_args, "closed")
        }

        platform.exec_cmd("gh", gh_args[:])
        return
    }

    // Database searches
    if flags.alpine {
        for name in pkg_names {
            fmt.printf("Alpine Linux package search for '%s': https://pkgs.alpinelinux.org/packages?name=%s\n", name, name)
        }
        return
    }
    if flags.repology {
        for name in pkg_names {
            fmt.printf("Repology project search for '%s': https://repology.org/project/%s\n", name, name)
        }
        return
    }
    if flags.macports {
        for name in pkg_names {
            fmt.printf("MacPorts port search for '%s': https://ports.macports.org/search/?q=%s\n", name, name)
        }
        return
    }
    if flags.fink {
        for name in pkg_names {
            fmt.printf("Fink package search for '%s': https://pdb.finkproject.org/pdb/browse.php?summary=%s\n", name, name)
        }
        return
    }
    if flags.opensuse {
        for name in pkg_names {
            fmt.printf("OpenSUSE package search for '%s': https://software.opensuse.org/search?q=%s\n", name, name)
        }
        return
    }
    if flags.fedora {
        for name in pkg_names {
            fmt.printf("Fedora package search for '%s': https://packages.fedoraproject.org/search?query=%s\n", name, name)
        }
        return
    }
    if flags.archlinux {
        for name in pkg_names {
            fmt.printf("Arch Linux package search for '%s': https://archlinux.org/packages/?q=%s\n", name, name)
        }
        return
    }
    if flags.debian {
        for name in pkg_names {
            fmt.printf("Debian package search for '%s': https://packages.debian.org/search?keywords=%s\n", name, name)
        }
        return
    }
    if flags.ubuntu {
        for name in pkg_names {
            fmt.printf("Ubuntu package search for '%s': https://packages.ubuntu.com/search?keywords=%s\n", name, name)
        }
        return
    }

    match_query :: proc(text, pattern: string, is_regex: bool) -> bool {
        if len(pattern) == 0 {
            return true
        }
        if is_regex {
            pat := pattern
            if len(pat) >= 2 && pat[0] == '/' && pat[len(pat)-1] == '/' {
                pat = pat[1:len(pat)-1]
            }
            re, err := regex.create(pat, { .Case_Insensitive }, context.temp_allocator, context.temp_allocator)
            if err == nil {
                defer regex.destroy_regex(re, context.temp_allocator)
                capture, success := regex.match(re, text, context.temp_allocator, context.temp_allocator)
                if success {
                    regex.destroy_capture(capture, context.temp_allocator)
                    return true
                }
            }
            return false
        } else {
            return strings.contains(strings.to_lower(text, context.temp_allocator), strings.to_lower(pattern, context.temp_allocator))
        }
    }

    matched_formulae := make([dynamic]api.Formula_Search_Result, context.temp_allocator)
    matched_casks := make([dynamic]api.Cask_Search_Result, context.temp_allocator)

    has_formula :: proc(mf: [dynamic]api.Formula_Search_Result, name: string) -> bool {
        for f in mf { if f.name == name { return true } }
        return false
    }
    has_cask :: proc(mc: [dynamic]api.Cask_Search_Result, token: string) -> bool {
        for c in mc { if c.token == token { return true } }
        return false
    }

    // Search using SQLite DB (includes core formulae/casks + upstream registry entries)
    // The DB is built during `ubrew update` — search only reads.
    // If the DB is missing, trigger a build from cached TSV files so searches
    // still work on fresh installs (the `ubrew update` path creates those caches).
    search_db_auto_build :: proc() {
        if !os.is_file(api.SEARCH_DB_PATH) {
            api.build_search_db()
        }
    }
    if !flags.cask_only {
        for query in pkg_names {
            is_regex := strings.has_prefix(query, "/") && strings.has_suffix(query, "/")
            if is_regex {
                results := api.search_db_all_formulae(context.temp_allocator)
                if results == nil { search_db_auto_build(); results = api.search_db_all_formulae(context.temp_allocator) }
                for r in results {
                    if (match_query(r.name, query, true) || (flags.desc && match_query(r.desc, query, true))) && !has_formula(matched_formulae, r.name) {
                        append(&matched_formulae, api.Formula_Search_Result{
                            name = strings.clone(r.name, context.temp_allocator),
                            desc = strings.clone(r.desc, context.temp_allocator),
                            version = strings.clone(r.version, context.temp_allocator),
                        })
                    }
                }
            } else {
                results := api.search_index_formulae(strings.to_lower(query, context.temp_allocator), 100)
                if results == nil { search_db_auto_build(); results = api.search_index_formulae(strings.to_lower(query, context.temp_allocator), 100) }
                for r in results {
                    if (flags.desc || strings.contains(strings.to_lower(r.name, context.temp_allocator), strings.to_lower(query, context.temp_allocator))) && !has_formula(matched_formulae, r.name) {
                        append(&matched_formulae, api.Formula_Search_Result{
                            name = strings.clone(r.name, context.temp_allocator),
                            desc = strings.clone(r.desc, context.temp_allocator),
                            version = strings.clone(r.version, context.temp_allocator),
                        })
                    }
                }
            }
        }
    }
    if !flags.formula_only {
        for query in pkg_names {
            is_regex := strings.has_prefix(query, "/") && strings.has_suffix(query, "/")
            if is_regex {
                results := api.search_db_all_casks(context.temp_allocator)
                if results == nil { search_db_auto_build(); results = api.search_db_all_casks(context.temp_allocator) }
                for r in results {
                    if (match_query(r.token, query, true) || match_query(r.name, query, true) || (flags.desc && match_query(r.desc, query, true))) && !has_cask(matched_casks, r.token) {
                        append(&matched_casks, api.Cask_Search_Result{
                            token = strings.clone(r.token, context.temp_allocator),
                            name = strings.clone(r.name, context.temp_allocator),
                            desc = strings.clone(r.desc, context.temp_allocator),
                            version = strings.clone(r.version, context.temp_allocator),
                        })
                    }
                }
            } else {
                results := api.search_index_casks(strings.to_lower(query, context.temp_allocator), 100)
                if results == nil { search_db_auto_build(); results = api.search_index_casks(strings.to_lower(query, context.temp_allocator), 100) }
                for r in results {
                    if (flags.desc || strings.contains(strings.to_lower(r.token, context.temp_allocator), strings.to_lower(query, context.temp_allocator)) || strings.contains(strings.to_lower(r.name, context.temp_allocator), strings.to_lower(query, context.temp_allocator))) && !has_cask(matched_casks, r.token) {
                        append(&matched_casks, api.Cask_Search_Result{
                            token = strings.clone(r.token, context.temp_allocator),
                            name = strings.clone(r.name, context.temp_allocator),
                            desc = strings.clone(r.desc, context.temp_allocator),
                            version = strings.clone(r.version, context.temp_allocator),
                        })
                    }
                }
            }
        }
    }

    if !flags.cask_only {
        for query in pkg_names {
            query_lower := strings.to_lower(query, context.temp_allocator)
            // Strip slashes if it's flanked for regex, otherwise just search normally
            if strings.has_prefix(query_lower, "/") && strings.has_suffix(query_lower, "/") && len(query_lower) >= 2 {
                query_lower = query_lower[1:len(query_lower)-1]
            }
            if strings.contains(query_lower, "/") {
                tap_part, f_part := api.parse_tap_token(query_lower)
                // parse_tap_token yields the "" literal for an empty part;
                // only free heap strings (len > 0).
                defer if len(tap_part) > 0 { delete(tap_part) }
                defer if len(f_part) > 0 { delete(f_part) }
                // Search is read-only: never tap a repository as a side
                // effect of a query. append_tap_formulae_matches only reads
                // already-tapped (or cloned) taps.
                if len(f_part) > 0 {
                    api.append_tap_formulae_matches(&matched_formulae, f_part, 100)
                }
            }
            api.append_tap_formulae_matches(&matched_formulae, query_lower, 100)
        }
    }

    if len(matched_formulae) > 0 {
        if flags.desc {
            fmt.println("Formulae:")
            for r in matched_formulae {
                if r.version != "" {
                    fmt.printf("  %s (%s)\n    %s\n", r.name, r.version, r.desc)
                } else {
                    fmt.printf("  %s\n    %s\n", r.name, r.desc)
                }
            }
        } else {
            fmt.println("==> Formulae")
            for r in matched_formulae {
                fmt.println(r.name)
            }
        }
    }

    if len(matched_casks) > 0 {
        if len(matched_formulae) > 0 {
            fmt.println()
        }
        if flags.desc {
            fmt.println("Casks:")
            for r in matched_casks {
                if r.version != "" {
                    fmt.printf("  %s (%s)\n    %s\n", r.token, r.version, r.desc)
                } else {
                    fmt.printf("  %s\n    %s\n", r.token, r.desc)
                }
            }
        } else {
            fmt.println("==> Casks")
            for r in matched_casks {
                fmt.println(r.token)
            }
        }
    }
}

run_gc :: proc(args: []string) {
    dry_run := false
    for arg in args {
        if arg == "--dry-run" || arg == "-n" {
            dry_run = true
        } else if arg == "--help" || arg == "-h" {
            fmt.println("Usage: ubrew gc [--dry-run|-n]")
            fmt.println("")
            fmt.println("Remove unreferenced entries from the COW bottle store at")
            fmt.println("/opt/ubrew/store-relocated. A store entry is unreferenced when")
            fmt.println("no installed formula in the Cellar has the same")
            fmt.println("name as the entry's embedded .brew/<name>.rb.")
            fmt.println("")
            fmt.println("With --dry-run (alias -n), print what would be removed without")
            fmt.println("actually deleting anything.")
            fmt.println("")
            fmt.println("Mirrors zerobrew's `zb gc`. The store is content-addressable,")
            fmt.println("so this is safe to run at any time.")
            return
        } else {
            fmt.printf("ubrew: unknown gc flag '%s'\n", arg)
            os.exit(1)
        }
    }

    fmt.println("==> Running garbage collection...")

    installed_names := make([dynamic]string, context.temp_allocator)
    defer delete(installed_names)

    if infos, derr := os.read_directory_by_path(installer.CELLAR_DIR, -1, context.temp_allocator); derr == nil {
        for info in infos {
            if info.type != .Directory { continue }
            if info.name == "." || info.name == ".." { continue }
            append(&installed_names, strings.clone(info.name, context.temp_allocator))
        }
    }

    installed_set := make(map[string]struct{}, context.temp_allocator)
    for n in installed_names {
        installed_set[n] = {}
    }

    removed := 0
    freed := i64(0)
    failed := 0
    kept := 0

    gc_store_tree :: proc(store_dir: string, installed_set: ^map[string]struct{}, dry_run: bool, removed: ^int, freed: ^i64, failed: ^int, kept: ^int) {
        if !os.is_dir(store_dir) {
            return
        }
        if infos, rerr := os.read_directory_by_path(store_dir, -1, context.temp_allocator); rerr == nil {
            for info in infos {
                if info.type != .Directory { continue }
                if info.name == "." || info.name == ".." { continue }
                hash := info.name
                entry_path := fmt.tprintf("%s/%s", store_dir, hash)

                brew_dir := fmt.tprintf("%s/.brew", entry_path)
                owning_formula := ""
                if brew_infos, berr := os.read_directory_by_path(brew_dir, -1, context.temp_allocator); berr == nil {
                    for binfo in brew_infos {
                        if binfo.type != .Regular { continue }
                        if strings.has_suffix(binfo.name, ".rb") {
                            owning_formula = strings.trim_suffix(binfo.name, ".rb")
                            break
                        }
                    }
                }

                if owning_formula == "" {
                    kept^ += 1
                    continue
                }

                if _, still_installed := installed_set^[owning_formula]; still_installed {
                    kept^ += 1
                    continue
                }

                entry_size := dir_size_bytes(entry_path)

                if dry_run {
                    hash_short := hash[:min(12, len(hash))]
                    fmt.printf("    %s Would remove %s (formula %s, %.2f MB)\n",
                        "\x1b[33m~\x1b[0m", hash_short, owning_formula, f64(entry_size) / (1024.0 * 1024.0))
                    removed^ += 1
                    freed^ += entry_size
                    continue
                }

                if err := os.remove_all(entry_path); err != nil {
                    hash_short := hash[:min(12, len(hash))]
                    fmt.printf("    Failed to remove %s: %v\n", hash_short, err)
                    failed^ += 1
                    continue
                }
                hash_short := hash[:min(12, len(hash))]
                fmt.printf("    %s Removed %s (formula %s, %.2f MB)\n",
                    "\x1b[32m✓\x1b[0m", hash_short, owning_formula, f64(entry_size) / (1024.0 * 1024.0))
                removed^ += 1
                freed^ += entry_size
            }
        }
    }

    gc_store_tree(store.STORE_RELOCATED_DIR, &installed_set, dry_run, &removed, &freed, &failed, &kept)
    gc_store_tree(store.STORE_DIR, &installed_set, dry_run, &removed, &freed, &failed, &kept)

    if removed == 0 {
        fmt.println("No unreferenced store entries to remove.")
    } else {
        if dry_run {
            fmt.printf("==> Would remove %d store entry/entries, freeing %.2f MB (%d %s kept)\n",
                removed,
                f64(freed) / (1024.0 * 1024.0),
                kept, kept == 1 ? "entry" : "entries")
        } else {
            fmt.printf("==> Removed %d store entry/entries, freed %.2f MB (%d %s kept)\n",
                removed,
                f64(freed) / (1024.0 * 1024.0),
                kept, kept == 1 ? "entry" : "entries")
            if failed > 0 {
                fmt.printf("==> Failed to remove %d store %s\n", failed, failed == 1 ? "entry" : "entries")
            }
        }
    }

    if failed > 0 && !dry_run {
        os.exit(1)
    }
}

dir_size_bytes :: proc(path: string) -> i64 {
    total: i64 = 0
    w := os.walker_create(path)
    defer os.walker_destroy(&w)
    for info in os.walker_walk(&w) {
        if info.type == .Regular {
            total += info.size
        }
    }
    return total
}

run_history :: proc(args: []string) {
    json_output := false
    limit := -1
    formula_name := ""

    for i := 0; i < len(args); i += 1 {
        a := args[i]
        if a == "--json" {
            json_output = true
        } else if a == "-n" || a == "--limit" {
            if i + 1 < len(args) {
                i += 1
                parsed, ok := strconv.parse_i64(args[i])
                if !ok || parsed <= 0 {
                    fmt.println("Error: --limit must be a positive integer")
                    os.exit(1)
                }
                limit = int(parsed)
            } else {
                fmt.println("Error: --limit requires an argument")
                os.exit(1)
            }
        } else if a == "-h" || a == "--help" {
            fmt.println("Usage: ubrew history [options] [formula]")
            fmt.println("")
            fmt.println("Show package version history. Mirrors stout's `stout history`.")
            fmt.println("")
            fmt.println("OPTIONS:")
            fmt.println("  --json         Output as JSON")
            fmt.println("  -n, --limit N  Show only the last N entries per package")
            fmt.println("  -h, --help     Show this help message")
            fmt.println("")
            fmt.println("Without a formula argument, shows history for all packages.")
            fmt.println("Entries are displayed newest-first.")
            return
        } else if strings.has_prefix(a, "-") {
            fmt.printf("ubrew: unknown history flag '%s'\n", a)
            os.exit(1)
        } else {
            formula_name = a
        }
    }

    h_names, h_entries := history.load(context.allocator)
    defer history.destroy(&h_names, &h_entries)

    if formula_name != "" {
        entries, ok := h_entries[formula_name]
        if !ok || len(entries) == 0 {
            if json_output {
                fmt.print("{\"packages\":[]}")
                fmt.println()
            } else {
                fmt.printf("No history found for \x1b[36m%s\x1b[0m\n", formula_name)
            }
            return
        }

        display_count := len(entries)
        if limit > 0 && limit < display_count {
            display_count = limit
        }

        if json_output {
            fmt.print("{\"packages\":[{\"name\":\"")
            fmt.print(formula_name)
            fmt.print("\",\"entries\":[")
            first := true
            for i := len(entries) - 1; i >= 0 && i >= len(entries) - display_count; i -= 1 {
                if !first { fmt.print(",") }
                first = false
                e := entries[i]
                print_entry_json(e)
            }
            fmt.println("]}]}")
        } else {
            fmt.printf("\x1b[1m\x1b[34m==>\x1b[0m History for \x1b[1m\x1b[36m%s\x1b[0m\n", formula_name)
            fmt.println()
            for i := len(entries) - 1; i >= 0 && i >= len(entries) - display_count; i -= 1 {
                e := entries[i]
                print_history_entry(e)
            }
        }
        return
    }

    if len(h_entries) == 0 {
        if json_output {
            fmt.println("{\"packages\":[]}")
        } else {
            fmt.println("No package history found")
        }
        return
    }

    sorted_names := make([dynamic]string, 0, len(h_names), context.temp_allocator)
    defer delete(sorted_names)
    for n in h_names {
        append(&sorted_names, n)
    }
    slice.sort(sorted_names[:])

    if json_output {
        fmt.print("{\"packages\":[")
        first_pkg := true
        for name in sorted_names {
            entries, ok := h_entries[name]
            if !ok { continue }
            display_count := len(entries)
            if limit > 0 && limit < display_count {
                display_count = limit
            }
            if !first_pkg { fmt.print(",") }
            first_pkg = false
            fmt.print("{\"name\":\"")
            fmt.print(name)
            fmt.print("\",\"entries\":[")
            first_entry := true
            for i := len(entries) - 1; i >= 0 && i >= len(entries) - display_count; i -= 1 {
                if !first_entry { fmt.print(",") }
                first_entry = false
                print_entry_json(entries[i])
            }
            fmt.print("]}")
        }
        fmt.println("]}")
    } else {
        fmt.printf("\x1b[1m\x1b[34m==>\x1b[0m Package History (\x1b[1m%d\x1b[0m packages)\n", len(h_entries))
        fmt.println()
        for name in sorted_names {
            entries, ok := h_entries[name]
            if !ok { continue }
            display_count := len(entries)
            if limit > 0 && limit < display_count {
                display_count = limit
            }
            fmt.printf("\x1b[1m\x1b[36m%s\x1b[0m\n", name)
            for i := len(entries) - 1; i >= 0 && i >= len(entries) - display_count; i -= 1 {
                print_history_entry(entries[i])
            }
            fmt.println()
        }
    }
}

print_entry_json :: proc(e: history.Entry) {
    fmt.print("{\"version\":\"")
    fmt.print(e.version)
    fmt.printf("\",\"revision\":%d", e.revision)
    fmt.print(",\"action\":\"")
    fmt.print(e.action)
    fmt.print("\",\"timestamp\":\"")
    fmt.print(e.timestamp)
    fmt.print("\"")
    if history.has_from_version(e) {
        fmt.print(",\"from_version\":\"")
        fmt.print(e.from_version)
        fmt.print("\"")
    }
    if history.has_from_revision(e) {
        fmt.printf(",\"from_revision\":%d", e.from_revision)
    }
    fmt.print("}")
}

print_history_entry :: proc(e: history.Entry) {
    action_color := ""
    action_reset := "\x1b[0m"
    switch e.action {
    case "install":    action_color = "\x1b[32m"
    case "upgrade":    action_color = "\x1b[34m"
    case "downgrade":  action_color = "\x1b[33m"
    case "reinstall":  action_color = "\x1b[36m"
    case "uninstall":  action_color = "\x1b[31m"
    }

    version_str := e.version
    if e.revision > 0 {
        version_str = fmt.tprintf("%s_%d", e.version, e.revision)
    }

    from_str := ""
    if history.has_from_version(e) {
        if history.has_from_revision(e) && e.from_revision > 0 {
            from_str = fmt.tprintf(" (from %s_%d)", e.from_version, e.from_revision)
        } else {
            from_str = fmt.tprintf(" (from %s)", e.from_version)
        }
    }

    fmt.printf(" \x1b[2m%s\x1b[0m %s%s%s \x1b[1m%s\x1b[0m \x1b[2m%s\x1b[0m\n",
        e.timestamp, action_color, e.action, action_reset, version_str, from_str)
}

find_stout_binary :: proc() -> string {
    prefix_stout := fmt.tprintf("%s/bin/stout", installer.PREFIX)
    if os.is_file(prefix_stout) {
        return strings.clone(prefix_stout, context.allocator)
    }

    candidates := []string{
        "/usr/bin/stout",
        "/usr/local/bin/stout",
    }
    for c in candidates {
        if os.is_file(c) {
            return c
        }
    }
    // Fall back to PATH search
    if path_env := os.get_env("PATH", context.temp_allocator); len(path_env) > 0 {
        for dir in strings.split(path_env, ":") {
            full := fmt.tprintf("%s/stout", dir)
            if os.is_file(full) {
                return strings.clone(full, context.allocator)
            }
        }
    }
    return ""
}

run_mirror :: proc(args: []string) {
    stout_path := find_stout_binary()
    if len(stout_path) == 0 {
        fmt.eprintln("Error: Stout binary not found. Please install stout or ensure it is in your PATH.")
        os.exit(1)
    }

    // Set STOUT_PREFIX to ubrew's PREFIX
    os.set_env("STOUT_PREFIX", installer.PREFIX)

    // Build arguments list: [stout_path, "mirror", args...]
    cmd_args := make([dynamic]string, context.temp_allocator)
    append(&cmd_args, stout_path)
    append(&cmd_args, "mirror")
    for a in args {
        append(&cmd_args, a)
    }

    argv := make([]cstring, len(cmd_args) + 1, context.allocator)
    for j in 0..<len(cmd_args) {
        argv[j] = strings.clone_to_cstring(cmd_args[j], context.allocator)
    }
    argv[len(cmd_args)] = nil

    exe_cstr := strings.clone_to_cstring(stout_path, context.allocator)
    platform.restore_sigxfsz_default()
    platform.restore_sigpipe_default()
    posix.execve(exe_cstr, &argv[0], posix.environ)
    
    // execve only returns on failure
    fmt.eprintf("ubrew mirror: execve(%s) failed: %s\n", stout_path, posix.strerror(posix.errno()))
    os.exit(127)
}

run_trust :: proc(args: []string) {
	json_opt := false
	pkg_names := make([dynamic]string, context.allocator)
	defer delete(pkg_names)
	
	for a in args {
		if a == "--json=v1" {
			json_opt = true
		} else if a == "--formula" || a == "--cask" || a == "--command" {
			continue
		} else if strings.has_prefix(a, "-") {
			fmt.printf("Error: unknown trust option '%s'\n", a)
			os.exit(1)
		} else {
			append(&pkg_names, a)
		}
	}
	
	if json_opt {
		taps := tap.get_trusted_taps(context.temp_allocator)
		fmt.print("[\n")
		for t, idx in taps {
			if idx > 0 do fmt.print(",\n")
			fmt.printf("  {{\n    \"name\": \"%s\",\n    \"trusted\": true\n  }}", t)
		}
		fmt.print("\n]\n")
		return
	}
	
	if len(pkg_names) == 0 {
		taps := tap.get_trusted_taps(context.temp_allocator)
		if len(taps) == 0 {
			fmt.println("No trusted taps.")
		} else {
			fmt.println("Trusted taps:")
			for t in taps {
				fmt.printf("  %s\n", t)
			}
		}
		return
	}
	
	for name in pkg_names {
		target_tap := name
		t_name, f_name := api.parse_tap_token(name)
		if len(t_name) > 0 {
			target_tap = t_name
		}
		if tap.tap_trust(target_tap) {
			fmt.printf("==> Trusted tap: %s\n", target_tap)
		} else {
			fmt.printf("Error: Failed to trust tap %s\n", target_tap)
			// parse_tap_token only allocates non-empty names (a bare
			// "formula" token yields the "" literal), so guard the delete.
			if len(t_name) > 0 do delete(t_name)
			if len(f_name) > 0 do delete(f_name)
			os.exit(1)
		}
		if len(t_name) > 0 do delete(t_name)
		if len(f_name) > 0 do delete(f_name)
	}
}

run_untrust :: proc(args: []string) {
	if len(args) == 0 {
		fmt.println("Usage: ubrew untrust <tap>")
		os.exit(1)
	}
	
	for name in args {
		if tap.tap_untrust(name) {
			fmt.printf("==> Untrusted tap: %s\n", name)
		} else {
			fmt.printf("Error: Failed to untrust tap %s\n", name)
			os.exit(1)
		}
	}
}

prompt_user_yes_no :: proc(question: string) -> bool {
	if !os.is_tty(os.stdin) || !os.is_tty(os.stdout) {
		return true
	}
	
	fmt.printf("%s [y/N]: ", question)
	
	buf: [8]u8
	n, err := os.read(os.stdin, buf[:])
	if err != nil || n <= 0 {
		return false
	}
	
	input := strings.trim_space(string(buf[:n]))
	if len(input) > 0 && (input[0] == 'y' || input[0] == 'Y') {
		return true
	}
	return false
}

run_info :: proc(args: []string) {
	opt_analytics := false
	opt_days := "30"
	opt_category := "install"
	opt_github := false
	opt_json := ""
	opt_installed := false
	opt_variations := false
	opt_verbose := false
	opt_formula := false
	opt_cask := false
	opt_sizes := false

	targets: [dynamic]string
	defer delete(targets)

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "--analytics" {
			opt_analytics = true
		} else if strings.has_prefix(arg, "--days=") {
			opt_days = arg[7:]
		} else if arg == "--days" {
			if i + 1 < len(args) {
				opt_days = args[i+1]
				i += 1
			} else {
				fmt.eprintln("Error: --days requires a value.")
				os.exit(1)
			}
		} else if strings.has_prefix(arg, "--category=") {
			opt_category = arg[11:]
		} else if arg == "--category" {
			if i + 1 < len(args) {
				opt_category = args[i+1]
				i += 1
			} else {
				fmt.eprintln("Error: --category requires a value.")
				os.exit(1)
			}
		} else if arg == "--github" {
			opt_github = true
		} else if arg == "--json" {
			opt_json = "default"
		} else if strings.has_prefix(arg, "--json=") {
			opt_json = arg[7:]
		} else if arg == "--installed" {
			opt_installed = true
		} else if arg == "--variations" {
			opt_variations = true
		} else if arg == "-v" || arg == "--verbose" {
			opt_verbose = true
		} else if arg == "--formula" {
			opt_formula = true
		} else if arg == "--cask" {
			opt_cask = true
		} else if arg == "--sizes" {
			opt_sizes = true
		} else if strings.has_prefix(arg, "-") {
			fmt.eprintf("Error: Unknown option: %s\n", arg)
			os.exit(1)
		} else {
			append(&targets, arg)
		}
	}

	// Validate days
	if opt_days != "30" && opt_days != "90" && opt_days != "365" {
		fmt.eprintln("Error: days must be 30, 90 or 365.")
		os.exit(1)
	}

	// Validate category
	if opt_category != "install" && opt_category != "install-on-request" &&
	   opt_category != "build-error" && opt_category != "cask-install" &&
	   opt_category != "os-version" {
		fmt.eprintln("Error: category must be install, install-on-request, build-error, cask-install or os-version.")
		os.exit(1)
	}

	// If --installed is specified
	if opt_installed {
		formulae := get_installed_formulae(context.temp_allocator)
		casks := get_installed_casks(context.temp_allocator)

		if opt_json != "" {
			fmt.println("[")
			count := 0
			// Print formulae if json is v1 or v2 (default)
			if opt_json == "v2" || opt_json == "default" || opt_json == "v1" {
				for f in formulae {
					if count > 0 do fmt.println(",")
					cache_path := fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, f)
					if !os.is_file(cache_path) {
						api.fetch_formula(f)
					}
					if data, err := os.read_entire_file(cache_path, context.temp_allocator); err == nil {
						fmt.printf("%s", string(data))
						count += 1
					}
				}
			}
			// Print casks only if json is v2
			if opt_json == "v2" {
				for c in casks {
					if count > 0 do fmt.println(",")
					cache_path := fmt.tprintf("%s/cask-%s.json", api.API_CACHE_DIR, c)
					if !os.is_file(cache_path) {
						api.fetch_cask(c)
					}
					if data, err := os.read_entire_file(cache_path, context.temp_allocator); err == nil {
						fmt.printf("%s", string(data))
						count += 1
					}
				}
			}
			fmt.println("\n]")
		} else {
			// Human-readable inventory of installed packages
			if len(formulae) > 0 {
				fmt.println("Installed Formulae:")
				for f in formulae {
					cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f)
					latest_version := ""
					if f_infos, err := os.read_directory_by_path(cellar_dir, -1, context.temp_allocator); err == nil {
						for info in f_infos {
							if os.is_dir(info.fullpath) && info.name > latest_version {
								latest_version = info.name
							}
						}
					}
					if opt_verbose {
						formula_val, err := api.fetch_formula(f)
						if err == nil {
							print_formula(formula_val)
							api.destroy_formula(formula_val)
							fmt.println("")
						}
					} else if opt_sizes && latest_version != "" {
						version_path := fmt.tprintf("%s/%s", cellar_dir, latest_version)
						files_count, total_size := get_dir_size(version_path)
						fmt.printf("  %s (%s) - %s (%s files)\n",
							f, latest_version, format_bytes(total_size), format_commas(files_count))
					} else if latest_version != "" {
						fmt.printf("  %s (%s)\n", f, latest_version)
					} else {
						fmt.printf("  %s\n", f)
					}
				}
			}
			if len(casks) > 0 {
				if len(formulae) > 0 do fmt.println("")
				fmt.println("Installed Casks:")
				for c in casks {
					caskroom_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, c)
					latest_version := ""
					if f_infos, err := os.read_directory_by_path(caskroom_dir, -1, context.temp_allocator); err == nil {
						for info in f_infos {
							if os.is_dir(info.fullpath) && info.name > latest_version {
								latest_version = info.name
							}
						}
					}
					if opt_verbose {
						cask_val, err := api.fetch_cask(c)
						if err == nil {
							print_cask(cask_val)
							api.destroy_cask(cask_val)
							fmt.println("")
						}
					} else if opt_sizes && latest_version != "" {
						version_path := fmt.tprintf("%s/%s", caskroom_dir, latest_version)
						files_count, total_size := get_dir_size(version_path)
						fmt.printf("  %s (%s) - %s (%s files)\n",
							c, latest_version, format_bytes(total_size), format_commas(files_count))
					} else if latest_version != "" {
						fmt.printf("  %s (%s)\n", c, latest_version)
					} else {
						fmt.printf("  %s\n", c)
					}
				}
			}
		}
		return
	}

	// If no targets specified, list brief stats or global analytics
	if len(targets) == 0 {
		if opt_analytics {
			no_analytics := os.get_env("HOMEBREW_NO_ANALYTICS", context.temp_allocator) != "" ||
			                os.get_env("HOMEBREW_NO_GITHUB_API", context.temp_allocator) != ""
			if no_analytics {
				fmt.println("Analytics are disabled.")
				return
			}

			temp_f, terr := os.create_temp_file("", "ubrew_global_analytics_*.json")
			if terr != nil {
				fmt.eprintln("Error: Failed to create temp file for analytics.")
				os.exit(1)
			}
			temp_path := strings.clone(os.name(temp_f), context.temp_allocator)
			os.close(temp_f)
			defer os.remove(temp_path)

			url: string
			if opt_category == "cask-install" {
				url = fmt.tprintf("https://formulae.brew.sh/api/analytics/cask-install/homebrew-cask/%sd.json", opt_days)
			} else if opt_category == "os-version" {
				url = fmt.tprintf("https://formulae.brew.sh/api/analytics/os-version/%sd.json", opt_days)
			} else {
				url = fmt.tprintf("https://formulae.brew.sh/api/analytics/%s/homebrew-core/%sd.json", opt_category, opt_days)
			}

			if !http.fetch_to_file(url, temp_path) {
				fmt.eprintln("Error: Failed to fetch global analytics data from Homebrew API.")
				os.exit(1)
			}

			data, read_err := os.read_entire_file(temp_path, context.temp_allocator)
			if read_err != nil {
				fmt.eprintln("Error: Failed to read global analytics data.")
				os.exit(1)
			}

			val, json_err := json.parse(data)
			if json_err != nil {
				fmt.eprintln("Error: Failed to parse global analytics data.")
				os.exit(1)
			}
			defer json.destroy_value(val)

			obj, ok := val.(json.Object)
			if !ok {
				fmt.eprintln("Error: Invalid analytics data.")
				os.exit(1)
			}

			if opt_category == "os-version" {
				items_val, has_items := obj["items"]
				if !has_items {
					fmt.eprintln("Error: Missing items in os-version analytics.")
					os.exit(1)
				}
				items_arr, is_arr := items_val.(json.Array)
				if !is_arr {
					fmt.eprintln("Error: Invalid items in os-version analytics.")
					os.exit(1)
				}

				fmt.printf("Global os-version analytics (last %s days):\n", opt_days)
				for item_val, idx in items_arr {
					if idx >= 30 do break // print top 30
					item_obj, is_item_obj := item_val.(json.Object)
					if !is_item_obj do continue

					os_ver := api.json_string_or_empty(item_obj, "os_version")
					cnt := api.json_string_or_empty(item_obj, "count")
					pct := api.json_string_or_empty(item_obj, "percent")
					fmt.printf("  %d. %s: %s (%s%%)\n", idx + 1, os_ver, cnt, pct)
				}
			} else {
				formulae_val, has_formulae := obj["formulae"]
				if !has_formulae {
					fmt.eprintln("Error: Missing formulae in analytics.")
					os.exit(1)
				}
				formulae_obj, is_formulae_obj := formulae_val.(json.Object)
				if !is_formulae_obj {
					fmt.eprintln("Error: Invalid formulae in analytics.")
					os.exit(1)
				}

				Global_Analytics_Item :: struct {
					name: string,
					count: int,
				}
				analytics_list := make([dynamic]Global_Analytics_Item, context.temp_allocator)

				for pkg_name, variations_val in formulae_obj {
					variations_arr, is_var_arr := variations_val.(json.Array)
					if !is_var_arr do continue
					total_pkg_count := 0
					for var_val in variations_arr {
						var_obj, is_var_obj := var_val.(json.Object)
						if !is_var_obj do continue
						cnt_str := api.json_string_or_empty(var_obj, "count")
						total_pkg_count += parse_comma_int(cnt_str)
					}
					append(&analytics_list, Global_Analytics_Item{
						name = strings.clone(pkg_name, context.temp_allocator),
						count = total_pkg_count,
					})
				}

				slice.sort_by(analytics_list[:], proc(i, j: Global_Analytics_Item) -> bool {
					return i.count > j.count
				})

				fmt.printf("Global %s analytics (last %s days):\n", opt_category, opt_days)
				for item, idx in analytics_list {
					if idx >= 30 do break // print top 30
					fmt.printf("  %d. %s: %s\n", idx + 1, item.name, format_commas(item.count))
				}
			}
		} else {
			// Display brief statistics
			formulae := get_installed_formulae(context.temp_allocator)
			casks := get_installed_casks(context.temp_allocator)

			total_f_files := 0
			total_f_size: i64 = 0
			for f in formulae {
				cellar_dir := fmt.tprintf("%s/%s", installer.CELLAR_DIR, f)
				files_count, total_size := get_dir_size(cellar_dir)
				total_f_files += files_count
				total_f_size += total_size
			}

			total_c_files := 0
			total_c_size: i64 = 0
			for c in casks {
				caskroom_dir := fmt.tprintf("%s/%s", installer.CASKROOM_DIR, c)
				files_count, total_size := get_dir_size(caskroom_dir)
				total_c_files += files_count
				total_c_size += total_size
			}

			fmt.printf("%d formulae, %s files, %s\n",
				len(formulae), format_commas(total_f_files), format_bytes(total_f_size))
			fmt.printf("%d casks, %s files, %s\n",
				len(casks), format_commas(total_c_files), format_bytes(total_c_size))
			fmt.println(installer.PREFIX)
		}
		return
	}

	// Targets specified
	if opt_json != "" {
		fmt.println("[")
	}
	for target, idx in targets {
		is_cask := opt_cask
		formula_fetched := false
		cask_fetched := false
		f_val: formula.Formula
		c_val: cask.Cask

		if !opt_cask && !opt_formula {
			// Auto-detect
			f, err_f := api.fetch_formula(target)
			if err_f == nil {
				is_cask = false
				f_val = f
				formula_fetched = true
			} else {
				c, err_c := api.fetch_cask(target)
				if err_c == nil {
					is_cask = true
					c_val = c
					cask_fetched = true
				} else {
					fmt.eprintf("Error: No formula or cask found for: %s\n", target)
					os.exit(1)
				}
			}
		}

		if opt_analytics {
			print_target_analytics(target, is_cask)
		} else if opt_github {
			open_github_page(target, is_cask)
		} else if opt_json != "" {
			if idx > 0 do fmt.println(",")
			cache_path: string
			if is_cask {
				cache_path = fmt.tprintf("%s/cask-%s.json", api.API_CACHE_DIR, target)
				if !os.is_file(cache_path) && !cask_fetched {
					c, err := api.fetch_cask(target)
					if err == nil {
						c_val = c
						cask_fetched = true
					}
				}
			} else {
				cache_path = fmt.tprintf("%s/formula-%s.json", api.API_CACHE_DIR, target)
				if !os.is_file(cache_path) && !formula_fetched {
					f, err := api.fetch_formula(target)
					if err == nil {
						f_val = f
						formula_fetched = true
					}
				}
			}
			data, read_err := os.read_entire_file(cache_path, context.temp_allocator)
			if read_err == nil {
				fmt.printf("%s", string(data))
			} else {
				if is_cask && cask_fetched {
					print_cask_json(c_val, false, "")
				} else if !is_cask && formula_fetched {
					print_formula_json(f_val, false, "", false)
				}
			}
		} else {
			if idx > 0 do fmt.println("")
			if is_cask {
				c: cask.Cask
				err: json.Error
				if cask_fetched {
					c = c_val
				} else {
					c, err = api.fetch_cask(target)
					if err == nil {
						c_val = c
						cask_fetched = true
					}
				}
				if cask_fetched {
					print_cask(c_val)
				} else {
					fmt.eprintf("Error: Failed to fetch cask %s: %v\n", target, err)
				}
			} else {
				f: formula.Formula
				err: json.Error
				if formula_fetched {
					f = f_val
				} else {
					f, err = api.fetch_formula(target)
					if err == nil {
						f_val = f
						formula_fetched = true
					}
				}
				if formula_fetched {
					print_formula(f_val)
				} else {
					fmt.eprintf("Error: Failed to fetch formula %s: %v\n", target, err)
				}
			}
		}

		if formula_fetched {
			api.destroy_formula(f_val)
		}
		if cask_fetched {
			api.destroy_cask(c_val)
		}
	}
	if opt_json != "" {
		fmt.println("\n]")
	}
}

get_installed_formulae :: proc(allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, allocator)
	cellar := installer.CELLAR_DIR
	if !os.is_dir(cellar) {
		return nil
	}
	if f_infos, err := os.read_directory_by_path(cellar, -1, allocator); err == nil {
		for info in f_infos {
			if os.is_dir(info.fullpath) {
				append(&list, strings.clone(info.name, allocator))
			}
		}
	}
	return list[:]
}

get_installed_casks :: proc(allocator := context.temp_allocator) -> []string {
	list := make([dynamic]string, allocator)
	caskroom := installer.CASKROOM_DIR
	if !os.is_dir(caskroom) {
		return nil
	}
	if f_infos, err := os.read_directory_by_path(caskroom, -1, allocator); err == nil {
		for info in f_infos {
			if os.is_dir(info.fullpath) {
				append(&list, strings.clone(info.name, allocator))
			}
		}
	}
	return list[:]
}
