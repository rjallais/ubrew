package tap

import "core:fmt"
import "core:os"
import "core:strings"
import "../cask"
import "../platform"

// Ruby_Cask represents the subset of Homebrew's Ruby cask DSL that we parse
// out of `Casks/<name>.rb` files in tapped 3rd-party repositories. Only the
// directives we actually need to install Linux casks are extracted. The
// parser is line-oriented, modeled after nanobrew's tap.zig parser, and
// intentionally does not implement a full Ruby interpreter — it relies on
// the well-behaved patterns used by 3rd-party taps.
Ruby_Cask :: struct {
	token:           string, // e.g. "vscodium-linux"
	name:            string, // e.g. "VSCodium"
	desc:            string,
	homepage:        string,
	version:         string,
	url:             string, // url with #{version} interpolation already applied
	sha256:          string, // sha256 picked for current arch+os
	// sha256_declared: the cask body declares a sha256 directive,
	// whether or not a value resolved for this host. Declared but
	// unresolved must fail closed at download, never silently
	// skip verification like an explicit :no_check.
	sha256_declared: bool,
	binaries:        [dynamic]string, // bare names from `binary "..."` (target = source)
	artifact_sources: [dynamic]string, // source paths from `artifact "..."` directives
	artifact_targets: [dynamic]string, // target paths (same length as sources)
	binary_targets:    [dynamic]string, // target names for binaries (same length as binaries; "" means basename)
	preflight_files:   [dynamic]cask.Preflight_File,
}

Ruby_Variable :: struct {
	name:  string,
	value: string,
}

is_valid_identifier :: proc(s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	if !is_ident_start(s[0]) {
		return false
	}
	for i := 1; i < len(s); i += 1 {
		if !is_ident_cont(s[i]) {
			return false
		}
	}
	return true
}


// destroy_ruby_cask frees heap-allocated strings owned by a Ruby_Cask.
// Safe to call on a zero-value Ruby_Cask.
destroy_ruby_cask :: proc(c: Ruby_Cask) {
	delete(c.token)
	delete(c.name)
	delete(c.desc)
	delete(c.homepage)
	delete(c.version)
	delete(c.url)
	delete(c.sha256)
	nb := len(c.binaries)
	for i := 0; i < nb; i += 1 {
		delete(c.binaries[i])
	}
	delete(c.binaries)
	nbt := len(c.binary_targets)
	for i := 0; i < nbt; i += 1 {
		delete(c.binary_targets[i])
	}
	delete(c.binary_targets)
	ns := len(c.artifact_sources)
	for i := 0; i < ns; i += 1 {
		delete(c.artifact_sources[i])
	}
	delete(c.artifact_sources)
	nt := len(c.artifact_targets)
	for i := 0; i < nt; i += 1 {
		delete(c.artifact_targets[i])
	}
	delete(c.artifact_targets)
	for pf in c.preflight_files {
		delete(pf.path)
		delete(pf.content)
	}
	delete(c.preflight_files)
}

// Cask_Host is the local machine's view of the architecture for cask
// selection. The two values are intentionally machine-friendly (x64 /
// arm64) so they match the `value` side of the Ruby cask's `arch` hash.
Cask_Host :: struct {
	arch: string, // "x64" or "arm64"
	os:   string, // "linux" (ubrew is Linux-only for cask installs)
}

current_cask_host :: proc() -> Cask_Host {
	host: Cask_Host
	when ODIN_OS == .Linux {
		host.os = "linux"
		when ODIN_ARCH == .arm64 {
			host.arch = "arm64"
		} else {
			host.arch = "x64"
		}
	} else {
		// The cask parser is Linux-only; other OSes fall through to x64 linux
		// so url/sha256 lookup still returns a value.
		host.os = "linux"
		host.arch = "x64"
	}
	return host
}

// parse_ruby_cask extracts a Ruby_Cask from a Homebrew Ruby cask file. The
// `cask_name` argument is used when the file does not contain a parseable
// `cask "..."` header. The returned Ruby_Cask is fully heap-allocated; the
// caller must call destroy_ruby_cask when done.
parse_ruby_cask :: proc(src: string, cask_name: string) -> (c: Ruby_Cask, ok: bool) {
	host := current_cask_host()

	// 1. Try to read the cask name from `cask "name" do`. If absent, use
	//    the caller-supplied cask_name as a fallback. extract_cask_token
	//    returns a heap-allocated string; transfer ownership directly.
	c.token = strings.clone(cask_name, context.allocator)
	if name := extract_cask_token(src); len(name) > 0 {
		delete(c.token)
		c.token = name
	}

	// 2. Metadata, artifacts, and download fields come only from
	//    the selected cask's body (selected_cask_source): a helper
	//    method's version/binary/etc. is never called when the
	//    file loads and must not supply or overwrite them.
	//    Local variables are the exception: a legitimate top-level
	//    variable the cask references is in scope, so they are read
	//    from ruby_variable_scope_source (whole file minus helper
	//    and other-cask bodies).
	selected_src := selected_cask_source(src)
	//    State for picking the right sha256 when the cask uses an
	//    arch/os-keyed hash:
	arch_keys, arch_values := parse_arch_hash(selected_src)
	defer delete_dynamic_string_array(arch_keys)
	defer delete_dynamic_string_array(arch_values)
	os_keys, os_values := parse_os_hash(selected_src)
	defer delete_dynamic_string_array(os_keys)
	defer delete_dynamic_string_array(os_values)

	arch_val := resolved_arch_value(arch_keys[:], arch_values[:], host.arch)

	if c.version == "" {
		// extract_cask_string_field returns a heap-allocated string;
		// assign directly to avoid leaking the original.
		c.version = extract_cask_string_field(selected_src, "version")
	}
	c.name = extract_cask_string_field(selected_src, "name")
	c.desc = extract_cask_string_field(selected_src, "desc")
	c.homepage = extract_cask_string_field(selected_src, "homepage")

	// Extract local Ruby variables.
	variables := make([dynamic]Ruby_Variable, context.temp_allocator)
	defer {
		for v in variables {
			delete(v.name)
			delete(v.value)
		}
	}

	variable_src := ruby_variable_scope_source(src)
	lines := strings.split(variable_src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	noncode: Ruby_Noncode_Tracker
	for line in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := strings.trim_space(code_line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		eq_idx := strings.index(trimmed, "=")
		if eq_idx < 0 {
			continue
		}
		left := strings.trim_space(trimmed[:eq_idx])
		if !is_valid_identifier(left) {
			continue
		}
		right := strings.trim_space(trimmed[eq_idx + 1:])
		if len(right) == 0 {
			continue
		}
		if right[0] == '"' || right[0] == '\'' {
			val, _ := read_quoted_string(right, 0)
			interpolated := interpolate_cask_string(val, c.version, arch_val, variables[:])
			delete(val)
			append(&variables, Ruby_Variable{
				name  = strings.clone(left, context.allocator),
				value = interpolated,
			})
		}
	}

	// 3b. Resolve the arch/os keys for the current host.
	local_arch_key := arch_key_for_host(arch_keys[:], arch_values[:], host.arch)
	local_os_key := os_key_for_host(os_keys[:], os_values[:], host.os)

	// 4 & 5. Extract active cask fields for url and sha256, taking desktop environment into account.
	// Download fields come only from the selected cask's body:
	// a helper method's url/sha256 (inside or outside the cask
	// block) is never called when the file loads and must not
	// supply or overwrite them, in the fallbacks either.
	download_src := selected_src
	url_line, sha256_line := extract_active_cask_fields(download_src)
	defer delete(url_line)
	defer delete(sha256_line)

	sha256_picked := ""
	if len(sha256_line) > 0 {
		sha256_picked = pick_sha256_for_host(sha256_line, local_arch_key, local_os_key, host)
	} else {
		sha256_picked = pick_sha256_for_host(download_src, local_arch_key, local_os_key, host)
	}
	c.sha256 = sha256_picked
	c.sha256_declared = len(sha256_line) > 0 || ruby_source_declares_sha256(download_src)

	url_raw := ""
	if len(url_line) > 0 {
		url_raw = extract_cask_string_field(url_line, "url")
	} else {
		url_raw = extract_cask_string_field(download_src, "url")
	}
	defer delete(url_raw)
	if len(url_raw) > 0 {
		c.url = interpolate_cask_string(url_raw, c.version, arch_val, variables[:])
	}

	// 6. binary and artifact directives.
	extract_binary_and_artifact_directives(selected_src, &c.binaries, &c.binary_targets, &c.artifact_sources, &c.artifact_targets)

	// Interpolate variables in extracted binaries and artifacts.
	for b, i in c.binaries {
		interpolated := interpolate_cask_string(b, c.version, arch_val, variables[:])
		delete(b)
		c.binaries[i] = interpolated
	}
	for b, i in c.binary_targets {
		if b != "" {
			interpolated := interpolate_cask_string(b, c.version, arch_val, variables[:])
			delete(b)
			c.binary_targets[i] = interpolated
		}
	}
	for b, i in c.artifact_sources {
		interpolated := interpolate_cask_string(b, c.version, arch_val, variables[:])
		delete(b)
		c.artifact_sources[i] = interpolated
	}
	for b, i in c.artifact_targets {
		if b != "" {
			interpolated := interpolate_cask_string(b, c.version, arch_val, variables[:])
			delete(b)
			c.artifact_targets[i] = interpolated
		}
	}

	// 7. preflight file generation (File.write and write_file).
	// Scoped like variables (helper/other-cask bodies removed)
	// rather than to selected_src alone: the preflight scanner
	// tracks its own scope stack over the whole cask body.
	extract_preflight_file_writes(variable_src, &c.preflight_files, host.os)
	for pf, i in c.preflight_files {
		if !pf.raw_path {
			interp_path := interpolate_cask_string(pf.path, c.version, arch_val, variables[:])
			delete(pf.path)
			c.preflight_files[i].path = interp_path
		}
		if !pf.raw {
			interp_content := interpolate_cask_string(pf.content, c.version, arch_val, variables[:])
			delete(pf.content)
			c.preflight_files[i].content = interp_content
		}
	}

	// Re-validate interpolated paths against absolute paths and directory traversal
	kept := make([dynamic]cask.Preflight_File, 0, len(c.preflight_files), context.allocator)
	for pf in c.preflight_files {
		if strings.has_prefix(pf.path, "/") || strings.contains(pf.path, "..") {
			delete(pf.path)
			delete(pf.content)
			continue
		}
		append(&kept, pf)
	}
	delete(c.preflight_files)
	c.preflight_files = kept

	if len(c.url) == 0 {
		return c, false
	}
	return c, true
}

// ruby_line_opens_helper_scope reports whether a masked (literals
// blanked, comment stripped) line opens a helper scope whose body
// is not cask DSL: a def/class/module, optionally behind a
// visibility modifier (`private def foo`). Only the first
// semicolon segment is judged, so a directive sharing the line
// before a helper definition keeps its own scope.
@(private)
ruby_line_opens_helper_scope :: proc(masked: string) -> bool {
	seg := masked
	if semi := strings.index_byte(seg, ';'); semi >= 0 {
		seg = strings.trim_space(seg[:semi])
	}
	prefixes := []string{"private ", "protected ", "public ", "private_class_method "}
	for prefix in prefixes {
		if strings.has_prefix(seg, prefix) {
			seg = strings.trim_space(seg[len(prefix):])
			break
		}
	}
	keywords := []string{"def", "class", "module"}
	for kw in keywords {
		// `class::Helper` / `module::Helper` name a top-level
		// constant with no space after the keyword, exactly
		// like the spaced `class ::Helper` form.
		if seg == kw || strings.has_prefix(seg, fmt.tprintf("%s ", kw)) ||
		   strings.has_prefix(seg, fmt.tprintf("%s\t", kw)) ||
		   strings.has_prefix(seg, fmt.tprintf("%s(", kw)) ||
		   strings.has_prefix(seg, fmt.tprintf("%s<<", kw)) ||
		   ((kw == "class" || kw == "module") &&
		    strings.has_prefix(seg, fmt.tprintf("%s::", kw))) {
			return true
		}
	}
	return false
}

// Ruby_Cask_Guard_Scopes tracks, per enclosing block scope,
// whether that scope is a top-level OS conditional (`if
// OS.linux?`, `unless OS.mac?`, `if OS.linux? && ...`) and
// whether its current branch is active on this host (the cask
// parser's host is Linux, see current_cask_host): a cask
// declaration directly inside a host-active guard still executes
// when the file loads, so it counts as the file's cask, where a
// header in a host-inactive branch (`if OS.mac?` on Linux, the
// `else` of `if OS.linux?`, an `elsif` after a taken branch)
// declares nothing here and must not shadow the host-active
// declaration that follows, and a header nested in a helper
// def/class/module (or any other block) declares nothing at load
// time. A guard only qualifies when every enclosing scope is
// itself such a guard, so a conditional inside a helper or a
// generic `if` never re-admits a header. Branch activity is
// three-valued: a condition the parser cannot prove false for
// this host (`OS.linux? && RUBY_PLATFORM...`) stays admissible,
// only a provably inactive branch is skipped.
@(private)
Ruby_Guard_Branch :: enum {
	Active,
	Inactive,
	Unknown,
}

@(private)
Ruby_Cask_Guard_Scope :: struct {
	guard:         bool, // OS guard scope (vs plain block)
	branch:        Ruby_Guard_Branch,
	prior_active:  bool, // an earlier branch was provably active
	prior_unknown: bool, // an earlier branch may have been active
}

@(private)
Ruby_Cask_Guard_Scopes :: struct {
	stack: [dynamic]Ruby_Cask_Guard_Scope, // innermost last
}

// ruby_guard_scopes_allow_cask reports whether a cask header at
// the current scope counts: at top level, or inside OS guards
// whose current branches are not provably inactive on this host.
@(private)
ruby_guard_scopes_allow_cask :: proc(scopes: ^Ruby_Cask_Guard_Scopes) -> bool {
	for scope in scopes.stack {
		if !scope.guard || scope.branch == .Inactive {
			return false
		}
	}
	return true
}

// ruby_segment_is_os_guard reports whether a masked segment is an
// anchored `if`/`unless` whose condition references the OS
// constant (`OS.linux?`, `!OS.mac?`, `OS.linux? && ...`). The
// condition is judged on masked text, so an "OS" inside a string
// literal does not qualify, and neither does a longer identifier
// merely containing the letters (`myOS.linux?`).
@(private)
ruby_segment_is_os_guard :: proc(seg: string) -> bool {
	s := strings.trim_space(seg)
	keywords := []string{"if", "unless"}
	rest := ""
	for kw in keywords {
		if len(s) > len(kw) && strings.has_prefix(s, kw) &&
		   (s[len(kw)] == ' ' || s[len(kw)] == '\t' || s[len(kw)] == '(' || s[len(kw)] == '!') {
			rest = s[len(kw):]
			break
		}
	}
	if len(rest) == 0 {
		return false
	}
	for i := 0; i < len(rest); {
		if !is_ident_start(rest[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(rest) && (is_ident_start(rest[i]) || (rest[i] >= '0' && rest[i] <= '9')) {
			i += 1
		}
		if rest[start:i] == "OS" && (start == 0 || rest[start - 1] != '.') {
			return true
		}
	}
	return false
}

// ruby_os_condition_branch evaluates a masked guard condition
// (the text after if/unless/elsif) for this host with
// three-valued logic: OS.linux?/OS.posix? are true, OS.mac?/
// OS.macos?/OS.windows? false, every other atom unknown, combined
// through !/not, &&/and, ||/or and parentheses. Anything the
// parser cannot model (comparisons, method arguments, ternaries)
// degrades to Unknown rather than a guessed verdict, so only a
// provably inactive branch is ever skipped.
@(private)
Ruby_OS_Cond_State :: struct {
	c:   string,
	pos: int,
}

@(private)
ruby_os_cond_negate :: proc(b: Ruby_Guard_Branch) -> Ruby_Guard_Branch {
	switch b {
	case .Active:
		return .Inactive
	case .Inactive:
		return .Active
	case .Unknown:
		return .Unknown
	}
	return .Unknown
}

@(private)
ruby_os_cond_skip_ws :: proc(st: ^Ruby_OS_Cond_State) {
	for st.pos < len(st.c) && (st.c[st.pos] == ' ' || st.c[st.pos] == '\t') {
		st.pos += 1
	}
}

@(private)
ruby_os_cond_peek_word :: proc(st: ^Ruby_OS_Cond_State, word: string) -> bool {
	p := st.pos
	for p < len(st.c) && (st.c[p] == ' ' || st.c[p] == '\t') {
		p += 1
	}
	if strings.has_prefix(st.c[p:], word) {
		after := p + len(word)
		if after >= len(st.c) || !(is_ident_start(st.c[after]) || (st.c[after] >= '0' && st.c[after] <= '9') || st.c[after] == '?' || st.c[after] == '!') {
			st.pos = after
			return true
		}
	}
	return false
}

// Ruby Boolean precedence, tightest first among the operators
// modelled here: `!`, then `&&`, then `||`, then `not`, then the
// keyword `and`/`or` at one shared, left-associative level. The
// levels matter to the verdict: `OS.mac? and OS.linux? || true`
// is `OS.mac? and (OS.linux? || true)` (inactive here), not
// `(OS.mac? and OS.linux?) || true`, and `not OS.mac? && false`
// is `not (OS.mac? && false)` (active), not
// `(not OS.mac?) && false`. Folding every operator at one level
// flipped both, skipping a live branch / keeping a dead one.
@(private)
ruby_os_cond_combine_and :: proc(left, right: Ruby_Guard_Branch) -> Ruby_Guard_Branch {
	if left == .Inactive || right == .Inactive {
		return .Inactive
	}
	if left == .Active && right == .Active {
		return .Active
	}
	return .Unknown
}

@(private)
ruby_os_cond_combine_or :: proc(left, right: Ruby_Guard_Branch) -> Ruby_Guard_Branch {
	if left == .Active || right == .Active {
		return .Active
	}
	if left == .Inactive && right == .Inactive {
		return .Inactive
	}
	return .Unknown
}

// ruby_os_cond_parse_keyword parses the loosest level: keyword
// `and`/`or`, same precedence, left-associative
// (`a or b and c` is `(a or b) and c`).
@(private)
ruby_os_cond_parse_keyword :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	left := ruby_os_cond_parse_not(st)
	for {
		save := st.pos
		if ruby_os_cond_peek_word(st, "and") {
			left = ruby_os_cond_combine_and(left, ruby_os_cond_parse_not(st))
			continue
		}
		st.pos = save
		if ruby_os_cond_peek_word(st, "or") {
			left = ruby_os_cond_combine_or(left, ruby_os_cond_parse_not(st))
			continue
		}
		st.pos = save
		break
	}
	return left
}

// ruby_os_cond_parse_not parses `not`, which binds looser than
// `&&`/`||` but tighter than `and`/`or`: its operand is a whole
// symbolic expression (`not a && b` is `not (a && b)`), while a
// following keyword operator stays outside it
// (`not a and b` is `(not a) and b`).
@(private)
ruby_os_cond_parse_not :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	if ruby_os_cond_peek_word(st, "not") {
		return ruby_os_cond_negate(ruby_os_cond_parse_not(st))
	}
	return ruby_os_cond_parse_or(st)
}

@(private)
ruby_os_cond_parse_or :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	left := ruby_os_cond_parse_and(st)
	for {
		p := st.pos
		for p < len(st.c) && (st.c[p] == ' ' || st.c[p] == '\t') {
			p += 1
		}
		if !strings.has_prefix(st.c[p:], "||") {
			break
		}
		st.pos = p + 2
		left = ruby_os_cond_combine_or(left, ruby_os_cond_parse_and(st))
	}
	return left
}

@(private)
ruby_os_cond_parse_and :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	left := ruby_os_cond_parse_unary(st)
	for {
		p := st.pos
		for p < len(st.c) && (st.c[p] == ' ' || st.c[p] == '\t') {
			p += 1
		}
		if !strings.has_prefix(st.c[p:], "&&") {
			break
		}
		st.pos = p + 2
		left = ruby_os_cond_combine_and(left, ruby_os_cond_parse_unary(st))
	}
	return left
}

// ruby_os_cond_parse_unary parses `!`, the tightest operator
// modelled; `not` is handled a level up (see
// ruby_os_cond_parse_not), so it must not be folded in here.
@(private)
ruby_os_cond_parse_unary :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	ruby_os_cond_skip_ws(st)
	if st.pos < len(st.c) && st.c[st.pos] == '!' &&
	   !(st.pos + 1 < len(st.c) && st.c[st.pos + 1] == '=') {
		st.pos += 1
		return ruby_os_cond_negate(ruby_os_cond_parse_unary(st))
	}
	return ruby_os_cond_parse_atom(st)
}

@(private)
ruby_os_cond_parse_atom :: proc(st: ^Ruby_OS_Cond_State) -> Ruby_Guard_Branch {
	ruby_os_cond_skip_ws(st)
	if st.pos >= len(st.c) {
		return .Unknown
	}
	if st.c[st.pos] == '(' {
		st.pos += 1
		inner := ruby_os_cond_parse_keyword(st)
		ruby_os_cond_skip_ws(st)
		if st.pos < len(st.c) && st.c[st.pos] == ')' {
			st.pos += 1
			return inner
		}
		return .Unknown
	}
	if !is_ident_start(st.c[st.pos]) {
		// Literal/operator the model does not cover: consume
		// one byte so callers make progress.
		st.pos += 1
		return .Unknown
	}
	start := st.pos
	for st.pos < len(st.c) {
		ch := st.c[st.pos]
		if is_ident_start(ch) || (ch >= '0' && ch <= '9') || ch == '?' || ch == '!' {
			st.pos += 1
			continue
		}
		// Method/constant chains: OS.linux?, OS::Mac,
		// RUBY_PLATFORM.include? (arguments degrade the atom
		// to Unknown via the trailing '(' check).
		if (ch == '.' || ch == ':') && st.pos + 1 < len(st.c) &&
		   (is_ident_start(st.c[st.pos + 1]) || st.c[st.pos + 1] == ':') {
			st.pos += 1
			continue
		}
		break
	}
	atom := st.c[start:st.pos]
	ruby_os_cond_skip_ws(st)
	if st.pos < len(st.c) && st.c[st.pos] == '(' {
		// Call with arguments: not a bare OS predicate.
		return .Unknown
	}
	switch atom {
	case "OS.linux?", "OS.posix?", "true":
		return .Active
	case "OS.mac?", "OS.macos?", "OS.windows?", "false", "nil":
		return .Inactive
	}
	return .Unknown
}

@(private)
ruby_os_condition_branch :: proc(cond: string) -> Ruby_Guard_Branch {
	c := strings.trim_space(cond)
	// A trailing `then`/`do` keyword introduces the branch body.
	keywords := []string{"then", "do"}
	for kw in keywords {
		if strings.has_suffix(c, kw) {
			before := c[:len(c) - len(kw)]
			if len(before) == 0 || before[len(before) - 1] == ' ' || before[len(before) - 1] == '\t' {
				c = strings.trim_space(before)
			}
		}
	}
	st := Ruby_OS_Cond_State{c = c}
	result := ruby_os_cond_parse_keyword(&st)
	// Trailing material the model did not consume (comparison,
	// ternary, method call tail) means the verdict is not proven.
	ruby_os_cond_skip_ws(&st)
	if st.pos < len(st.c) {
		return .Unknown
	}
	return result
}

// ruby_guard_segment_branch returns the branch activity a guard
// segment (`if ...` / `unless ...`) opens, and whether it is an
// OS guard at all.
@(private)
ruby_guard_segment_branch :: proc(seg: string) -> (Ruby_Guard_Branch, bool) {
	if !ruby_segment_is_os_guard(seg) {
		return .Unknown, false
	}
	s := strings.trim_space(seg)
	if strings.has_prefix(s, "unless") {
		branch := ruby_os_condition_branch(s[len("unless"):])
		switch branch {
		case .Active:
			return .Inactive, true
		case .Inactive:
			return .Active, true
		case .Unknown:
			return .Unknown, true
		}
	}
	return ruby_os_condition_branch(s[len("if"):]), true
}

// ruby_guard_scopes_apply folds one masked logical line's block
// scopes into the stack, segment by segment so a closer and an
// opener sharing a line (`end; if OS.linux?`) pop and push in
// order. A segment opening several scopes at once (`if
// OS.linux? then begin`) marks only the outermost as the guard:
// the inner scope is a plain block, so a header inside both is
// still rejected. `else`/`elsif` open nothing; they move the
// innermost guard to its next branch: provably active only when
// every earlier branch was provably inactive (and, for elsif,
// its own condition is active), provably inactive when an
// earlier branch was taken or its condition is inactive.
@(private)
ruby_guard_scopes_apply :: proc(scopes: ^Ruby_Cask_Guard_Scopes, masked: string) {
	if scopes.stack == nil {
		scopes.stack = make([dynamic]Ruby_Cask_Guard_Scope, 0, 8, context.temp_allocator)
	}
	for seg in strings.split(masked, ";", context.temp_allocator) {
		s := strings.trim_space(seg)
		if len(s) == 0 {
			continue
		}
		// else/elsif transition on the innermost scope, before
		// any opener sharing the segment folds in.
		if len(scopes.stack) > 0 && scopes.stack[len(scopes.stack) - 1].guard {
			top := &scopes.stack[len(scopes.stack) - 1]
			is_else := s == "else" || strings.has_prefix(s, "else ") || strings.has_prefix(s, "else\t")
			is_elsif := strings.has_prefix(s, "elsif ") || strings.has_prefix(s, "elsif\t") || strings.has_prefix(s, "elsif(")
			if is_else || is_elsif {
				prior_active := top.prior_active || top.branch == .Active
				prior_unknown := top.prior_unknown || top.branch == .Unknown
				branch := Ruby_Guard_Branch.Unknown
				if prior_active {
					branch = .Inactive
				} else if is_else {
					branch = .Unknown if prior_unknown else .Active
				} else {
					cond := ruby_os_condition_branch(s[len("elsif"):])
					if cond == .Inactive {
						branch = .Inactive
					} else if prior_unknown {
						branch = .Unknown
					} else {
						branch = cond
					}
				}
				top.branch = branch
				top.prior_active = prior_active
				top.prior_unknown = prior_unknown
			}
		}
		delta := ruby_block_depth_delta(s)
		if delta > 0 {
			branch, is_guard := ruby_guard_segment_branch(s)
			guard := is_guard && ruby_guard_scopes_allow_cask(scopes)
			for k in 0 ..< delta {
				scope := Ruby_Cask_Guard_Scope{guard = k == 0 && guard, branch = .Unknown}
				if k == 0 && guard {
					scope.branch = branch
				}
				append(&scopes.stack, scope)
			}
		} else if delta < 0 {
			for _ in 0 ..< min(-delta, len(scopes.stack)) {
				resize(&scopes.stack, len(scopes.stack) - 1)
			}
		}
	}
}

// write_ruby_excluded_literal_suffix writes the real code after
// the closing delimiter of a multiline literal an excluded
// helper line opened (`def helper = %q{` ... `}; sha256 "..."`):
// the literal body and its closing delimiter are dropped with
// the helper, but the suffix is cask code. code is the suffix
// ruby_effective_code_line returned, comment already stripped
// and prefixed with its `0` completed-literal placeholder.
// Semicolon segments become separate lines so a directive after
// the delimiter (`; sha256 ...`) starts a line the downstream
// scanners recognize, instead of hiding behind the placeholder;
// semicolons inside literals do not split (judged on the masked
// suffix). A suffix opening a heredoc stays one line: its body
// follows the whole physical line, so moving a later segment
// ahead of that body would desync the downstream tracker.
@(private)
write_ruby_excluded_literal_suffix :: proc(
	builder: ^strings.Builder,
	code: string,
	locals: []string,
	opens_heredoc: bool,
) {
	if len(strings.trim_space(code)) == 0 {
		return
	}
	// Keep the `0` completed-literal placeholder in the first
	// segment: stripping it turned a postfix condition
	// (`} if false`) into a standalone block opener, shifting
	// every following platform block a nesting level deeper
	// than the scanner recognizes. Segments after real
	// semicolons are separate statements and carry no
	// placeholder.
	suffix := code
	if opens_heredoc {
		if trimmed := strings.trim_space(suffix); len(trimmed) > 0 {
			strings.write_string(builder, trimmed)
			strings.write_byte(builder, '\n')
		}
		return
	}
	masked := strip_quoted_literals(suffix, context.temp_allocator, locals)
	seg_start := 0
	for i := 0; i <= len(suffix); i += 1 {
		if i < len(suffix) && masked[i] != ';' {
			continue
		}
		if segment := strings.trim_space(suffix[seg_start:i]); len(segment) > 0 {
			strings.write_string(builder, segment)
			strings.write_byte(builder, '\n')
		}
		seg_start = i + 1
	}
}

// Ruby_Masked_Segment is one semicolon-separated statement of a
// masked line, with its own scope-depth delta and the cumulative
// delta through it. Scope transitions must be processed in
// segment order, not by the line's net delta alone: in
// `end; on_linux do` the net delta is zero, but the first
// segment closes an excluded helper and the second opens a live
// block whose checksum the net judgement discarded.
@(private)
Ruby_Masked_Segment :: struct {
	start:      int, // byte range in the masked line
	end:        int,
	delta:      int,
	cumulative: int,
}

@(private)
ruby_masked_segments :: proc(masked: string) -> []Ruby_Masked_Segment {
	segments := make([dynamic]Ruby_Masked_Segment, 0, 4, context.temp_allocator)
	cumulative := 0
	seg_start := 0
	for i := 0; i <= len(masked); i += 1 {
		if i < len(masked) && masked[i] != ';' {
			continue
		}
		delta := ruby_block_depth_delta(strings.trim_space(masked[seg_start:i]))
		cumulative += delta
		append(&segments, Ruby_Masked_Segment{
			start = seg_start, end = i, delta = delta, cumulative = cumulative,
		})
		seg_start = i + 1
	}
	return segments[:]
}

// ruby_header_segment finds a cask header in a top-level
// semicolon segment of one logical line (`ready = true; cask
// "app" do`), replaying guard scopes segment by segment from
// the stack enclosing the line: a header behind a helper or
// inactive-guard opener on the same line does not count, and
// one after a segment closing such a scope does. code is the
// comment-stripped line, masked its trimmed literal-masked
// form (strip_quoted_literals preserves length, so segment
// positions map back into code at the trim offset). Returns
// the token, the header segment's start offset in code, and
// the depth cumulative before it.
@(private)
ruby_header_segment :: proc(code, stripped: string, guard_before: []Ruby_Cask_Guard_Scope, line_locals: []string = nil) -> (token: string, seg_start, cumulative_before: int, header_locals: []string, ok: bool) {
	masked := strings.trim_space(stripped)
	if !strings.contains(masked, ";") {
		return "", 0, 0, nil, false
	}
	offset := len(stripped) - len(strings.trim_left(stripped, " \t\r"))
	scopes: Ruby_Cask_Guard_Scopes
	scopes.stack = make([dynamic]Ruby_Cask_Guard_Scope, 0, len(guard_before) + 4, context.temp_allocator)
	for scope in guard_before {
		append(&scopes.stack, scope)
	}
	// Bindings established by earlier segments on the same
	// physical line (`total = 10; cask "app" do`) are in scope
	// inside the cask, but the selected source drops those
	// segments and line_locals is the snapshot from before the
	// line: collect them so the synthetic bindings preserve
	// them (a later `total %q+1` is modulo, not a percent
	// literal hiding the checksum). Bindings inside a scope
	// the segment closes are truncated by the scan itself.
	locals := make([dynamic]string, 0, len(line_locals) + 4, context.temp_allocator)
	for name in line_locals {
		append(&locals, name)
	}
	for seg in ruby_masked_segments(masked) {
		seg_text := strings.trim_space(code[offset + seg.start:offset + seg.end])
		if ruby_guard_scopes_allow_cask(&scopes) {
			if tok, is_header := parse_cask_header_line(seg_text); is_header {
				return tok, offset + seg.start, seg.cumulative - seg.delta, locals[:], true
			}
		}
		set: Ruby_Local_Set
		ruby_local_set_seed(&set, locals[:])
		_ = ruby_scan_local_assignments(strings.trim_space(masked[seg.start:seg.end]), &set)
		for entry in set.entries {
			if entry.pos >= 0 && !ruby_locals_contains(locals[:], entry.name) {
				append(&locals, entry.name)
			}
		}
		// Interpolation assignments in the segment bind too
		// (masking blanks them).
		if strings.contains(seg_text, "#{") {
			iset: Ruby_Local_Set
			ruby_local_set_seed(&iset, locals[:])
			ruby_record_interpolation_locals(seg_text, locals[:], &iset)
			for entry in iset.entries {
				if entry.pos >= 0 && !ruby_locals_contains(locals[:], entry.name) {
					append(&locals, entry.name)
				}
			}
		}
		ruby_guard_scopes_apply(&scopes, strings.trim_space(masked[seg.start:seg.end]))
	}
	return "", 0, 0, nil, false
}

// ruby_write_live_segments processes a masked line's segments in
// order from an initial exclusion state (excluded_from, -1 when
// live), writing each live segment to builder as its own line
// and dropping excluded/helper segments. A segment that closes
// the excluded scope clears exclusion for the segments after
// it; a live segment opening a helper scope (or, when
// exclude_other_cask, another cask's header) re-engages
// exclusion until its matching close. Returns the exclusion
// state at line end, whether anything was written, whether
// the last segment opened an endless helper (whose multiline
// literal body the caller must then skip), and the ownership
// of each heredoc queued by this line (true = the opener's
// segment was excluded, so its body must be dropped even
// though a live segment on the same line was kept: emitting
// the body without its opener would let downstream extraction
// read inert text as metadata). Depth is judged by segment
// cumulatives against depth_before.
@(private)
ruby_write_live_segments :: proc(builder: ^strings.Builder, code, masked: string, locals: []string, segments: []Ruby_Masked_Segment, depth_before, excluded_from: int, selected: string, exclude_other_cask: bool, tracker: ^Ruby_Noncode_Tracker) -> (excluded_out: int, wrote: bool, endless_helper: bool, heredoc_owners: []bool) {
	stripped := strip_quoted_literals(code, context.temp_allocator, locals)
	offset := len(stripped) - len(strings.trim_left(stripped, " \t\r"))
	excluded_out = excluded_from
	segment_excluded := make([]bool, len(segments), context.temp_allocator)
	segment_has_heredoc := make([]bool, len(segments), context.temp_allocator)
	keep_all_same_line := false
	if tracker != nil && tracker.heredoc_count > 0 {
		for k in 0 ..< tracker.heredoc_count {
			pos_idx := tracker.heredoc_head + k
			if pos_idx >= len(tracker.heredoc_opener_positions) {
				keep_all_same_line = true
				break
			}
			pos := tracker.heredoc_opener_positions[pos_idx]
			for seg, idx in segments {
				if pos >= offset + seg.start && pos < offset + seg.end {
					segment_has_heredoc[idx] = true
					break
				}
			}
		}
	}
	in_heredoc_line := false
	for seg, idx in segments {
		depth_after := depth_before + seg.cumulative
		if excluded_out >= 0 {
			segment_excluded[idx] = true
			if depth_after <= excluded_out {
				excluded_out = -1
			}
			continue
		}
		seg_masked := strings.trim_space(masked[seg.start:seg.end])
		seg_text := strings.trim_space(code[offset + seg.start:offset + seg.end])
		if len(seg_text) == 0 {
			continue
		}
		opens_helper := ruby_line_opens_helper_scope(seg_masked)
		if !opens_helper && exclude_other_cask && depth_after - seg.delta <= 1 {
			if token, ok := parse_cask_header_line(seg_text); ok && token != selected {
				opens_helper = true
			}
		}
		if opens_helper {
			segment_excluded[idx] = true
			if seg.delta > 0 {
				excluded_out = depth_after - seg.delta
			} else if idx == len(segments) - 1 {
				endless_helper = true
			}
			continue
		}
		if keep_all_same_line || segment_has_heredoc[idx] || in_heredoc_line {
			if in_heredoc_line {
				strings.write_string(builder, "; ")
			}
			strings.write_string(builder, seg_text)
			in_heredoc_line = true
		} else {
			strings.write_string(builder, seg_text)
			strings.write_byte(builder, '\n')
		}
		wrote = true
	}
	if in_heredoc_line {
		strings.write_byte(builder, '\n')
	}
	if tracker != nil && tracker.heredoc_count > 0 {
		heredoc_owners = make([]bool, tracker.heredoc_count, context.temp_allocator)
		for k in 0 ..< tracker.heredoc_count {
			pos_idx := tracker.heredoc_head + k
			if pos_idx >= len(tracker.heredoc_opener_positions) {
				// No recorded opener position: fail closed
				// when any segment was excluded.
				for excluded in segment_excluded {
					if excluded {
						heredoc_owners[k] = true
					}
				}
				continue
			}
			pos := tracker.heredoc_opener_positions[pos_idx]
			for seg, idx in segments {
				if pos >= offset + seg.start && pos < offset + seg.end {
					heredoc_owners[k] = segment_excluded[idx]
					break
				}
			}
		}
	}
	return excluded_out, wrote, endless_helper, heredoc_owners
}

// ruby_queue_heredoc_owners appends a line's heredoc ownership
// to the filter's pending queue when any body is excluded;
// all-live ownership needs no queue (bodies are written by
// default). The queue drains in body order as terminators are
// consumed, before any later code line can queue more.
@(private)
ruby_queue_heredoc_owners :: proc(queue: ^[dynamic]bool, owners: []bool) {
	any_excluded := false
	for owner in owners {
		if owner {
			any_excluded = true
		}
	}
	if !any_excluded {
		return
	}
	if queue^ == nil {
		queue^ = make([dynamic]bool, 0, len(owners), context.temp_allocator)
	}
	for owner in owners {
		append(queue, owner)
	}
}

// ruby_heredoc_owners_at_boundary is the ownership form for a
// header segment splitting one line at boundary: heredocs
// opened before it belong to the preceding statement, those
// at/after it to the header statement onward.
@(private)
ruby_heredoc_owners_at_boundary :: proc(tracker: ^Ruby_Noncode_Tracker, boundary: int, excluded_before: bool) -> []bool {
	if tracker.heredoc_count == 0 {
		return nil
	}
	owners := make([]bool, tracker.heredoc_count, context.temp_allocator)
	for k in 0 ..< tracker.heredoc_count {
		pos_idx := tracker.heredoc_head + k
		if pos_idx >= len(tracker.heredoc_opener_positions) {
			owners[k] = true // fail closed: drop the body
			continue
		}
		owners[k] = excluded_before if tracker.heredoc_opener_positions[pos_idx] < boundary else !excluded_before
	}
	return owners
}

// selected_cask_source returns the source of the cask selected by
// top_level_cask_token — its header through the matching end —
// with helper def/class/module bodies removed, so download-field
// extraction sees only that cask's DSL (platform blocks such as
// on_linux/on_macos/livecheck are preserved verbatim for the
// caller's selection logic). Lines before and after the cask,
// including helper methods whose url/sha256 would otherwise
// overwrite the real ones, are dropped. Heredoc/block-comment/
// literal content inside the cask is preserved so the caller's
// noncode tracking stays in sync. With no top-level cask header
// the source is returned unchanged (legacy headerless files).
// Temp-allocated.
@(private)
selected_cask_source :: proc(src: string) -> string {
	selected, found := top_level_cask_token(src)
	if !found {
		return src
	}
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	builder := strings.builder_make(context.temp_allocator)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	depth := 0
	logical_depth: Ruby_Logical_Depth
	guard_scopes: Ruby_Cask_Guard_Scopes
	outer_locals: []string
	in_selected := false
	cask_depth := 0
	excluded_from := -1 // depth before a helper opener, -1 = not excluded
	// An excluded helper line with no block depth of its own
	// (an endless def) that leaves a multiline literal or
	// heredoc open: its body lines are helper text, not cask
	// source, even though excluded_from never engaged.
	excluded_literal := false
	excluded_heredoc_owners: [dynamic]bool
	excluded_heredoc_head := 0
	// A header split over backslash continuations or inside
	// unmatched parentheses is buffered until its token proves
	// it is the selected cask: a split header for another token
	// must not be taken as the body.
	header_pending := false
	header_token_known := false
	header_paren_depth := 0
	pending := make([dynamic]string, context.temp_allocator)
	defer delete(pending)
	for line in lines {
		heredoc_before := noncode.heredoc_count
		heredoc_owner_excluded := heredoc_before > 0 && excluded_heredoc_head < len(excluded_heredoc_owners) &&
			excluded_heredoc_owners[excluded_heredoc_head]
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if heredoc_before > 0 && noncode.heredoc_count < heredoc_before && excluded_heredoc_head < len(excluded_heredoc_owners) {
			excluded_heredoc_head += 1
			if excluded_heredoc_head >= len(excluded_heredoc_owners) {
				clear(&excluded_heredoc_owners)
				excluded_heredoc_head = 0
			}
		}
		if !is_code {
			if in_selected && excluded_from < 0 && !excluded_literal && !heredoc_owner_excluded {
				strings.write_string(&builder, line)
				strings.write_byte(&builder, '\n')
			}
			if excluded_literal && !noncode.literal.active &&
			   noncode.heredoc_count == 0 {
				// The heredoc terminator was consumed as
				// a non-code line; the next line is
				// ordinary code again. (A literal
				// instead closes on a code line, whose
				// suffix is handled below.)
				excluded_literal = false
			}
			continue
		}
		code := code_line
		if comment_idx := find_unquoted_comment_index(code, noncode.line_locals); comment_idx >= 0 {
			code = code[:comment_idx]
		}
		trimmed := strings.trim_space(code)
		// ruby_effective_code_line already excludes a multiline
		// literal's closing delimiter: the suffix is real code
		// (`}` closes a hash, `; end` closes a block), so it must
		// not have another delimiter stripped here.
		delta_code := code
		stripped := strip_quoted_literals(delta_code, context.temp_allocator, noncode.line_locals)
		masked := strings.trim_space(stripped)
		// A header on this line is judged by the scopes enclosing
		// it, before this line's own openers/closers fold in; a
		// backslash-continued statement folds in only once it
		// completes, judged on the joined text so a guard whose
		// condition arrives on a continuation line still counts.
		header_allowed := ruby_guard_scopes_allow_cask(&guard_scopes)
		guard_before := make([dynamic]Ruby_Cask_Guard_Scope, 0, len(guard_scopes.stack), context.temp_allocator)
		for scope in guard_scopes.stack {
			append(&guard_before, scope)
		}
		was_pending := logical_depth.pending
		pending_prefix := logical_depth.prefix
		delta := ruby_logical_depth_delta(&logical_depth, masked)
		if !strings.has_suffix(masked, "\\") {
			joined := masked
			if was_pending {
				joined = fmt.tprintf("%s %s", pending_prefix, masked)
			}
			ruby_guard_scopes_apply(&guard_scopes, joined)
		}
		if header_pending {
			if len(trimmed) == 0 {
				if header_paren_depth > 0 {
					// Blank/comment-only lines inside the
					// header parentheses are part of it.
					append(&pending, line)
					continue
				}
				// A comment-only continuation ends the logical
				// line; this was not the selected header.
				header_pending = false
				header_token_known = false
				clear(&pending)
				continue
			}
			header_paren_depth += ruby_masked_paren_delta(masked)
			append(&pending, line)
			if !header_token_known {
				// First quoted string on a continuation line
				// is the token (raw slice; cask tokens carry
				// no escapes).
				for i in 0 ..< len(trimmed) {
					if trimmed[i] == '"' || trimmed[i] == '\'' {
						if end := strings.index_byte(trimmed[i + 1:], trimmed[i]); end > 0 {
							if trimmed[i + 1:i + 1 + end] != selected {
								header_pending = false
								header_paren_depth = 0
								clear(&pending)
								depth += delta
								if depth < 0 {
									depth = 0
								}
							} else {
								header_token_known = true
							}
						}
						break
					}
				}
				if !header_pending {
					continue
				}
			}
			if delta > 0 && header_token_known {
				for pending_line in pending {
					strings.write_string(&builder, pending_line)
					strings.write_byte(&builder, '\n')
				}
				write_outer_local_bindings(&builder, outer_locals)
				clear(&pending)
				header_pending = false
				header_paren_depth = 0
				in_selected = true
				depth += delta
				cask_depth = depth
			} else if !strings.has_suffix(trimmed, "\\") && header_paren_depth <= 0 {
				// Continuation ended without a block opener:
				// not a header after all.
				header_pending = false
				header_token_known = false
				header_paren_depth = 0
				clear(&pending)
				depth += delta
				if depth < 0 {
					depth = 0
				}
			}
			continue
		}
		if !in_selected {
			// Header after a top-level semicolon (`ready =
			// true; cask "app" do`): keep only from the header
			// segment on, so a preceding statement cannot
			// supply directives, and judge it by the scopes
			// its own line's earlier segments establish.
			if !was_pending && !strings.has_suffix(masked, "\\") {
				if token, seg_start, cumulative_before, header_locals, seg_ok := ruby_header_segment(code, stripped, guard_before[:], noncode.line_locals); seg_ok && token == selected {
					strings.write_string(&builder, strings.trim_left(code[seg_start:], " \t\r"))
					strings.write_byte(&builder, '\n')
					write_outer_local_bindings(&builder, header_locals)
					// A heredoc opened by a preceding excluded
					// segment (`def h = <<~A; cask "app" do`)
					// keeps its body out of the selected source.
					ruby_queue_heredoc_owners(&excluded_heredoc_owners,
						ruby_heredoc_owners_at_boundary(&noncode, seg_start, true))
					depth += delta
					// Judge openness from the header segment
					// onward, not the whole line: a preceding
					// segment closing a helper (`end; cask
					// "app" do`) nets the line to zero while
					// the cask block it opens is still open.
					if delta - cumulative_before <= 0 {
						break // one-line cask block
					}
					in_selected = true
					cask_depth = depth
					continue
				}
			}
			if header_allowed {
				if token, ok := parse_cask_header_line(trimmed); ok && token == selected {
					strings.write_string(&builder, line)
					strings.write_byte(&builder, '\n')
					write_outer_local_bindings(&builder, noncode.line_locals)
					depth += delta
					if delta <= 0 {
						break // one-line cask block
					}
					in_selected = true
					cask_depth = depth
					continue
				}
				// Split header: `cask "app" \` / `cask \` with
				// the token and/or `do` on later lines, or a
				// parenthesized header whose parens are still
				// unmatched (`cask(` / `cask("app"`).
				paren_depth := ruby_cask_header_paren_depth(trimmed, noncode.line_locals)
				if (strings.has_suffix(trimmed, "\\") &&
				   (trimmed == "cask \\" || strings.has_prefix(trimmed, "cask ") ||
				    strings.has_prefix(trimmed, "cask(") || strings.has_prefix(trimmed, "cask\t"))) ||
				   paren_depth > 0 {
					outer_locals = noncode.line_locals
					header_pending = true
					header_token_known = false
					header_paren_depth = paren_depth
					clear(&pending)
					append(&pending, line)
					header_line := trimmed
					if strings.has_suffix(header_line, "\\") {
						header_line = strings.trim_space(header_line[:len(header_line) - 1])
					}
					if token, ok := parse_cask_header_line(header_line); ok {
						header_token_known = token == selected
						if !header_token_known {
							header_pending = false
							header_paren_depth = 0
							clear(&pending)
						}
					} else {
						// Token may already be on this line
						// (`cask "app" \`): parse_cask_header_line
						// rejects it only for the missing `do`.
						for i in 0 ..< len(trimmed) {
							if trimmed[i] == '"' || trimmed[i] == '\'' {
								if end := strings.index_byte(trimmed[i + 1:], trimmed[i]); end > 0 {
									header_token_known = trimmed[i + 1:i + 1 + end] == selected
									if !header_token_known {
										header_pending = false
										header_paren_depth = 0
										clear(&pending)
									}
								}
								break
							}
						}
					}
					continue
				}
			}
			depth += delta
			if depth < 0 {
				depth = 0
			}
			continue
		}
		// Inside the selected cask.
		if excluded_from >= 0 {
			if !was_pending && !strings.has_suffix(masked, "\\") &&
			   strings.contains(masked, ";") {
				// Process scope transitions in segment
				// order: `end; on_linux do` closes the
				// helper and opens a live block on one
				// line (net delta zero), and the live
				// remainder must be kept, not discarded
				// with the helper exclusion.
				segments := ruby_masked_segments(masked)
				new_excluded, _, endless, heredoc_owners := ruby_write_live_segments(
					&builder, code, masked, noncode.line_locals, segments, depth, excluded_from, selected, false, &noncode)
				excluded_from = new_excluded
				ruby_queue_heredoc_owners(&excluded_heredoc_owners, heredoc_owners)
				if endless && noncode.literal.active {
					excluded_literal = true
				}
				depth += delta
				if depth < cask_depth {
					break
				}
				continue
			}
			depth += delta
			if depth <= excluded_from {
				excluded_from = -1
			}
			if depth < cask_depth {
				break
			}
			continue
		}
		if excluded_literal {
			// This code line closes the excluded helper's
			// multiline literal: drop the closing
			// delimiter with the body already skipped,
			// keep only the real code after it. Clearing
			// the state first means a literal or heredoc
			// the suffix itself opens is preserved with
			// its body, in sync for downstream scans.
			excluded_literal = false
			write_ruby_excluded_literal_suffix(
				&builder,
				code,
				noncode.line_locals,
				noncode.heredoc_count > 0,
			)
			depth += delta
			if depth < cask_depth {
				break
			}
			continue
		}
		if ruby_line_opens_helper_scope(masked) {
			if !was_pending && !strings.has_suffix(masked, "\\") &&
			   strings.contains(masked, ";") {
				// A helper that opens and closes on this
				// line (`def helper; 1; end; on_linux do`)
				// excludes only its own segments; live
				// segments after its close are kept.
				segments := ruby_masked_segments(masked)
				new_excluded, _, endless, heredoc_owners := ruby_write_live_segments(
					&builder, code, masked, noncode.line_locals, segments, depth, -1, selected, false, &noncode)
				excluded_from = new_excluded
				ruby_queue_heredoc_owners(&excluded_heredoc_owners, heredoc_owners)
				if endless && noncode.literal.active {
					excluded_literal = true
				}
				depth += delta
				if depth < cask_depth {
					break
				}
				continue
			}
			// Helper body: drop it (a one-line or endless def
			// drops only its own line). Platform blocks are
			// not helper scopes and stay for the caller. An
			// endless helper opening a multiline literal
			// (`def helper = %q{`) has delta 0, so
			// excluded_from never engages and the literal
			// body would leak into the selected source as
			// code, its sha256 line overriding the real
			// checksum; excluded_literal skips the body
			// and closing line instead.
			if delta > 0 {
				excluded_from = depth
			} else if noncode.literal.active || noncode.heredoc_count > 0 {
				excluded_literal = true
			}
			depth += delta
			if depth < cask_depth {
				break
			}
			continue
		}
		strings.write_string(&builder, line)
		strings.write_byte(&builder, '\n')
		depth += delta
		if depth < cask_depth {
			break // the cask's matching end
		}
	}
	if !in_selected && strings.builder_len(builder) == 0 {
		return src
	}
	return strings.to_string(builder)
}

// ruby_variable_scope_source returns src with helper def/class/
// module bodies and other casks' bodies removed, for local-variable
// extraction: a top-level variable the selected cask references
// (`base = "..."` before the cask block) is legitimate scope and
// stays, in source order, while a variable assigned inside a
// helper (never called at load) or another cask must not supply
// interpolation values. With no top-level cask header the source
// is returned unchanged (legacy headerless files). Temp-allocated.
// Quote state is tracked across lines here, as in
// selected_cask_source: this is a structural scope filter, so a
// `def` inside a multiline string (EXAMPLE = '...') must not open
// a helper exclusion that swallows the assignment and cask after
// it. The downstream extraction scanners keep their permissive
// line-scoped quote recovery unchanged.
@(private)
ruby_variable_scope_source :: proc(src: string) -> string {
	selected, found := top_level_cask_token(src)
	if !found {
		return src
	}
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	builder := strings.builder_make(context.temp_allocator)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	depth := 0
	logical_depth: Ruby_Logical_Depth
	guard_scopes: Ruby_Cask_Guard_Scopes
	excluded_from := -1 // depth before an excluded opener, -1 = not excluded
	excluded_literal := false // endless helper's open literal/heredoc body
	excluded_heredoc_owners: [dynamic]bool
	excluded_heredoc_head := 0
	exclude_pending := false // split other-cask header, block not yet opened
	exclude_paren_depth := 0
	exclude_token_known := false
	for line in lines {
		heredoc_before := noncode.heredoc_count
		heredoc_owner_excluded := heredoc_before > 0 && excluded_heredoc_head < len(excluded_heredoc_owners) &&
			excluded_heredoc_owners[excluded_heredoc_head]
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if heredoc_before > 0 && noncode.heredoc_count < heredoc_before && excluded_heredoc_head < len(excluded_heredoc_owners) {
			excluded_heredoc_head += 1
			if excluded_heredoc_head >= len(excluded_heredoc_owners) {
				clear(&excluded_heredoc_owners)
				excluded_heredoc_head = 0
			}
		}
		if !is_code {
			if excluded_from < 0 && !excluded_literal && !heredoc_owner_excluded {
				strings.write_string(&builder, line)
				strings.write_byte(&builder, '\n')
			}
			if excluded_literal && !noncode.literal.active &&
			   noncode.heredoc_count == 0 {
				excluded_literal = false // heredoc terminator consumed
			}
			continue
		}
		code := code_line
		if comment_idx := find_unquoted_comment_index(code, noncode.line_locals); comment_idx >= 0 {
			code = code[:comment_idx]
		}
		trimmed := strings.trim_space(code)
		stripped := strip_quoted_literals(code, context.temp_allocator, noncode.line_locals)
		masked := strings.trim_space(stripped)
		// As in selected_cask_source: judge a header by its
		// enclosing scopes, and fold a continued statement in
		// only once it completes, on the joined text.
		header_allowed := ruby_guard_scopes_allow_cask(&guard_scopes)
		guard_before := make([dynamic]Ruby_Cask_Guard_Scope, 0, len(guard_scopes.stack), context.temp_allocator)
		for scope in guard_scopes.stack {
			append(&guard_before, scope)
		}
		was_pending := logical_depth.pending
		pending_prefix := logical_depth.prefix
		delta := ruby_logical_depth_delta(&logical_depth, masked)
		if !strings.has_suffix(masked, "\\") {
			joined := masked
			if was_pending {
				joined = fmt.tprintf("%s %s", pending_prefix, masked)
			}
			ruby_guard_scopes_apply(&guard_scopes, joined)
		}
		if excluded_from >= 0 && exclude_pending && !exclude_token_known {
			// A parenthesized header whose token had not arrived
			// when exclusion started: the first quoted string
			// decides whether this is another cask at all.
			for i in 0 ..< len(trimmed) {
				if trimmed[i] == '"' || trimmed[i] == '\'' {
					if end := strings.index_byte(trimmed[i + 1:], trimmed[i]); end > 0 {
						if trimmed[i + 1:i + 1 + end] == selected {
							excluded_from = -1
							exclude_pending = false
							exclude_paren_depth = 0
						} else {
							exclude_token_known = true
						}
					}
					break
				}
			}
		}
		if excluded_from >= 0 && !exclude_pending && !was_pending &&
		   !strings.has_suffix(masked, "\\") && strings.contains(masked, ";") {
			// Segment-order transitions, as in
			// selected_cask_source: `end; base = "..."` keeps
			// the assignment after the excluded scope closes.
			segments := ruby_masked_segments(masked)
			new_excluded, _, endless, heredoc_owners := ruby_write_live_segments(
				&builder, code, masked, noncode.line_locals, segments, depth, excluded_from, selected, header_allowed, &noncode)
			excluded_from = new_excluded
			ruby_queue_heredoc_owners(&excluded_heredoc_owners, heredoc_owners)
			if endless && noncode.literal.active {
				excluded_literal = true
			}
			depth += delta
			if depth < 0 {
				depth = 0
			}
			continue
		}
		if excluded_from >= 0 {
			depth += delta
			if depth < 0 {
				depth = 0
			}
			if exclude_pending {
				exclude_paren_depth += ruby_masked_paren_delta(masked)
				if delta > 0 {
					exclude_pending = false
					exclude_paren_depth = 0
				} else if !strings.has_suffix(trimmed, "\\") && exclude_paren_depth <= 0 {
					// Continuation ended without a block
					// opener: not a header after all.
					excluded_from = -1
					exclude_pending = false
				}
			} else if depth <= excluded_from {
				excluded_from = -1
			}
			continue
		}
		if excluded_literal {
			// Closing line of an endless helper's multiline
			// literal, as in selected_cask_source: keep
			// only the real code after the delimiter, so
			// an assignment inside the literal cannot
			// supply interpolation values.
			excluded_literal = false
			write_ruby_excluded_literal_suffix(
				&builder,
				code,
				noncode.line_locals,
				noncode.heredoc_count > 0,
			)
			depth += delta
			if depth < 0 {
				depth = 0
			}
			continue
		}
		// Another cask's header after a top-level semicolon
		// (`ready = true; cask "other" do`): keep the preceding
		// top-level statement, drop the header segment on, and
		// exclude the body while its block remains open.
		if !was_pending && !strings.has_suffix(masked, "\\") {
			if token, seg_start, cumulative_before, _, seg_ok := ruby_header_segment(code, stripped, guard_before[:], noncode.line_locals); seg_ok && token != selected {
				if preceding := strings.trim_space(code[:seg_start]); len(preceding) > 0 {
					strings.write_string(&builder, preceding)
					strings.write_byte(&builder, '\n')
				}
				ruby_queue_heredoc_owners(&excluded_heredoc_owners,
					ruby_heredoc_owners_at_boundary(&noncode, seg_start, false))
				if depth + delta > depth + cumulative_before {
					excluded_from = depth + cumulative_before
				}
				depth += delta
				if depth < 0 {
					depth = 0
				}
				continue
			}
		}
		// Another cask's body at top level (or inside a top-level
		// OS guard, like the selected cask itself) is out of
		// scope, including a header split over backslash
		// continuations or inside unmatched parentheses (token
		// and/or `do` on later lines).
		if header_allowed {
			if token, ok := parse_cask_header_line(trimmed); ok && token != selected {
				if delta > 0 {
					excluded_from = depth
				}
				depth += delta
				continue
			}
			paren_depth := ruby_cask_header_paren_depth(trimmed, noncode.line_locals)
			if (strings.has_suffix(trimmed, "\\") &&
			   (strings.has_prefix(trimmed, "cask ") || strings.has_prefix(trimmed, "cask(") ||
			    strings.has_prefix(trimmed, "cask\t"))) || paren_depth > 0 {
				token_seen := false
				for i in 0 ..< len(trimmed) {
					if trimmed[i] == '"' || trimmed[i] == '\'' {
						if end := strings.index_byte(trimmed[i + 1:], trimmed[i]); end > 0 {
							token_seen = true
							if trimmed[i + 1:i + 1 + end] != selected {
								excluded_from = depth
								exclude_pending = true
								exclude_paren_depth = paren_depth
								exclude_token_known = true
							}
						}
						break
					}
				}
				if !token_seen && paren_depth > 0 {
					// Token on a later line: exclude
					// tentatively until it decides.
					excluded_from = depth
					exclude_pending = true
					exclude_paren_depth = paren_depth
					exclude_token_known = false
				}
				if excluded_from >= 0 {
					depth += delta
					continue
				}
			}
		}
		if ruby_line_opens_helper_scope(masked) {
			if !was_pending && !strings.has_suffix(masked, "\\") &&
			   strings.contains(masked, ";") {
				segments := ruby_masked_segments(masked)
				new_excluded, _, endless, heredoc_owners := ruby_write_live_segments(
					&builder, code, masked, noncode.line_locals, segments, depth, -1, selected, header_allowed, &noncode)
				excluded_from = new_excluded
				ruby_queue_heredoc_owners(&excluded_heredoc_owners, heredoc_owners)
				if endless && noncode.literal.active {
					excluded_literal = true
				}
				depth += delta
				if depth < 0 {
					depth = 0
				}
				continue
			}
			if delta > 0 {
				excluded_from = depth
			} else if noncode.literal.active || noncode.heredoc_count > 0 {
				excluded_literal = true
			}
			depth += delta
			if depth < 0 {
				depth = 0
			}
			continue
		}
		strings.write_string(&builder, line)
		strings.write_byte(&builder, '\n')
		depth += delta
		if depth < 0 {
			depth = 0
		}
	}
	return strings.to_string(builder)
}

// ruby_masked_code_line strips a code line's comment and
// masks its literal contents, so statement splitting and
// directive-token checks see only code: a semicolon inside a
// caveats string or comment must not expose a false sha256
// directive (`caveats "For integrity; sha256 is optional"`).
@(private)
ruby_masked_code_line :: proc(code_line: string, locals: []string) -> string {
	masked := code_line
	if comment_idx := find_unquoted_comment_index(masked, locals); comment_idx >= 0 {
		masked = masked[:comment_idx]
	}
	return strip_quoted_literals(masked, context.temp_allocator, locals)
}

@(private)
is_ruby_ws :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\f' || b == '\v'
}

@(private)
ruby_trim_ws :: proc(s: string) -> string {
	start := 0
	for start < len(s) && is_ruby_ws(s[start]) {
		start += 1
	}
	end := len(s)
	for end > start && is_ruby_ws(s[end - 1]) {
		end -= 1
	}
	return s[start:end]
}

@(private)
ruby_is_directive :: proc(trimmed, kw: string) -> bool {
	if !strings.has_prefix(trimmed, kw) {
		return false
	}
	if len(trimmed) == len(kw) {
		return true
	}
	next := trimmed[len(kw)]
	return is_ruby_ws(next) || next == '('
}

// ruby_sha256_key_after finds key as a whole word/symbol in a masked
// sha256 directive statement (after the leading `sha256` keyword) and
// returns the byte offset immediately after key, or -1 if absent.
@(private)
ruby_sha256_key_after :: proc(stmt, key: string) -> int {
	trimmed := ruby_trim_ws(stmt)
	if !ruby_is_directive(trimmed, "sha256") {
		return -1
	}
	base := len(stmt) - len(trimmed) + len("sha256")
	return ruby_sha256_key_after_from(stmt, key, base)
}

@(private)
ruby_sha256_arg_depths :: proc(masked: string) -> (paren_depth, brace_depth, bracket_depth: int) {
	args := ruby_trim_ws(masked)
	if ruby_is_directive(args, "sha256") {
		args = ruby_trim_ws(args[len("sha256"):])
	}
	for len(args) > 0 && args[0] == '(' {
		paren_depth += 1
		args = ruby_trim_ws(args[1:])
	}
	if len(args) > 0 && args[0] == '{' {
		brace_depth = 1
	}
	return paren_depth, brace_depth, bracket_depth
}

@(private)
ruby_is_sha256_key_at :: proc(stmt, key: string, i: int) -> bool {
	if !strings.has_prefix(stmt[i:], key) {
		return false
	}
	if i > 0 && is_ident_cont(stmt[i - 1]) {
		return false
	}
	if ruby_word_qualified_before(stmt, i) {
		return false
	}
	p := i - 1
	for p >= 0 && is_ruby_ws(stmt[p]) {
		p -= 1
	}
	if p < 0 {
		return false
	}
	if stmt[p] == ',' || stmt[p] == '(' || stmt[p] == '{' {
		return true
	}
	return ruby_trim_ws(stmt[:p + 1]) == "sha256"
}

@(private)
ruby_sha256_key_after_from :: proc(stmt, key: string, start_offset: int) -> int {
	want_paren, want_brace, want_bracket := ruby_sha256_arg_depths(stmt)
	paren, brace, bracket := 0, 0, 0
	block_depth, loop_do_pending := 0, 0
	for i := 0; i < len(stmt); i += 1 {
		switch stmt[i] {
		case '(':
			paren += 1
			continue
		case ')':
			if paren > 0 {
				paren -= 1
			}
			continue
		case '{':
			brace += 1
			continue
		case '}':
			if brace > 0 {
				brace -= 1
			}
			continue
		case '[':
			bracket += 1
			continue
		case ']':
			if bracket > 0 {
				bracket -= 1
			}
			continue
		case ';':
			if paren == 0 && brace == 0 && bracket == 0 {
				loop_do_pending = 0
			}
			continue
		}
		if paren == want_paren && brace == want_brace && bracket == want_bracket {
			if block_depth == 0 && i >= start_offset && ruby_is_sha256_key_at(stmt, key, i) {
				return i + len(key)
			}
			next_i, _, _ := ruby_block_keyword_step(stmt, i, &block_depth, &loop_do_pending, false)
			i = next_i
		}
	}
	return -1
}

// ruby_sha256_has_key reports whether any sha256 directive in src
// declares the given candidate key (in masked code, including
// continuation lines).
@(private)
ruby_sha256_has_key :: proc(src, key: string) -> bool {
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	stmt := ""
	in_stmt := false
	for line in strings.split(src, "\n", context.temp_allocator) {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		masked := ruby_masked_code_line(code_line, noncode.line_locals)
		for segment in ruby_split_top_level_stmts(masked, nil, true) {
			trimmed := ruby_trim_ws(segment)
			if !in_stmt {
				if ruby_is_directive(trimmed, "sha256") {
					stmt = trimmed
					in_stmt = true
				} else {
					continue
				}
			} else {
				stmt = fmt.tprintf("%s %s", stmt, trimmed)
			}
			if strings.has_suffix(trimmed, ",") {
				continue
			}
			if ruby_sha256_key_after(stmt, key) >= 0 {
				return true
			}
			in_stmt = false
			stmt = ""
		}
	}
	return in_stmt && ruby_sha256_key_after(stmt, key) >= 0
}

@(private)
ruby_postfix_os_cond_active :: proc(s: string) -> bool {
	t := ruby_trim_ws(s)
	negate := false
	if strings.has_prefix(t, "if") && len(t) > 2 && (is_ruby_ws(t[2]) || t[2] == '(') {
		t = ruby_trim_ws(t[2:])
	} else if strings.has_prefix(t, "unless") && len(t) > 6 && (is_ruby_ws(t[6]) || t[6] == '(') {
		negate = true
		t = ruby_trim_ws(t[6:])
	} else {
		return false
	}
	for len(t) >= 2 && t[0] == '(' && t[len(t) - 1] == ')' {
		depth := 0
		wraps_all := true
		for idx := 0; idx < len(t) - 1; idx += 1 {
			if t[idx] == '(' {
				depth += 1
			} else if t[idx] == ')' {
				depth -= 1
				if depth == 0 {
					wraps_all = false
					break
				}
			}
		}
		if !wraps_all {
			break
		}
		t = ruby_trim_ws(t[1:len(t) - 1])
	}
	host_os := current_cask_host().os
	is_linux := host_os == "linux"
	is_mac := host_os == "macos" || host_os == "darwin"
	cond_active := false
	switch t {
	case "OS.linux?":
		cond_active = is_linux
	case "OS.posix?":
		cond_active = is_linux || is_mac
	case "OS.mac?", "OS.macos?":
		cond_active = is_mac
	case "OS.windows?":
		cond_active = host_os == "windows"
	case:
		return false
	}
	return !cond_active if negate else cond_active
}

@(private)
ruby_stmt_hash_is_static :: proc(m: string) -> bool {
	_, brace_depth, _ := ruby_sha256_arg_depths(m)
	if brace_depth == 0 {
		return true
	}
	brace := 0
	for i := 0; i < len(m); i += 1 {
		if m[i] == '{' {
			brace += 1
		} else if m[i] == '}' && brace > 0 {
			brace -= 1
			if brace == 0 {
				tail := ruby_trim_ws(m[i + 1:])
				if len(tail) > 0 && tail[0] == ',' {
					after_comma := ruby_trim_ws(tail[1:])
					if len(after_comma) > 0 && after_comma[0] == ')' {
						tail = after_comma
					}
				}
				for len(tail) > 0 && tail[0] == ')' {
					tail = ruby_trim_ws(tail[1:])
				}
				return len(tail) == 0 || ruby_postfix_os_cond_active(tail)
			}
		}
	}
	return true
}

// ruby_block_keyword_step advances block_depth and loop_do_pending for a
// keyword at masked[i] (already checked at delim depth 0). Returns
// (next_i, saw_guard_reject) where saw_guard_reject is true when an
// unguarded postfix keyword (`if`, `unless`, `while`, `until`, `rescue`)
// appears outside a value expression at block_depth 0.
@(private)
ruby_block_keyword_step :: proc(
	masked: string,
	i: int,
	block_depth, loop_do_pending: ^int,
	check_postfix_guards: bool,
) -> (next_i: int, is_postfix_cond: bool, reject_guard: bool) {
	c := masked[i]
	if !is_ident_start(c) || (i > 0 && is_ident_cont(masked[i - 1])) || ruby_word_qualified_before(masked, i) {
		return i, false, false
	}
	j := i + 1
	for j < len(masked) && is_ident_cont(masked[j]) {
		// Do not consume `!=` (comparison operator) as a bang-method suffix.
		if masked[j] == '!' && j + 1 < len(masked) && masked[j + 1] == '=' {
			break
		}
		j += 1
	}
	if j == len(masked) || masked[j] != ':' {
		word := masked[i:j]
		p := i - 1
		for p >= 0 && is_ruby_ws(masked[p]) {
			p -= 1
		}
		prev_is_value_pos := false
		if p >= 0 {
			if masked[p] == ':' ||
			   (masked[p] == '?' && !ruby_question_is_predicate_suffix(masked, p)) ||
			   (block_depth^ > 0 && masked[p] == ';') ||
			   (masked[p] == '>' && p > 0 && masked[p - 1] == '=') ||
			   (masked[p] == '=' && (p == 0 || (masked[p - 1] != '=' && masked[p - 1] != '!' && masked[p - 1] != '<' && masked[p - 1] != '>'))) {
				prev_is_value_pos = true
			} else if is_ident_cont(masked[p]) {
				ws := p
				for ws >= 0 && is_ident_cont(masked[ws]) {
					ws -= 1
				}
				if !ruby_word_qualified_before(masked, ws + 1) {
					switch masked[ws + 1:p + 1] {
					case "then", "else", "elsif", "when", "do":
						prev_is_value_pos = true
					}
				}
			}
		}
		switch word {
		case "end":
			if block_depth^ > 0 {
				block_depth^ -= 1
			}
			loop_do_pending^ = 0
		case "do":
			if loop_do_pending^ > 0 {
				loop_do_pending^ -= 1
			} else {
				block_depth^ += 1
			}
		case "begin", "case", "def", "class", "module":
			block_depth^ += 1
		case "if", "unless":
			if block_depth^ > 0 {
				if prev_is_value_pos {
					block_depth^ += 1
				}
			} else if prev_is_value_pos {
				block_depth^ += 1
			} else if check_postfix_guards {
				return j - 1, true, false
			}
		case "while", "until":
			if block_depth^ > 0 {
				if prev_is_value_pos {
					block_depth^ += 1
					loop_do_pending^ += 1
				}
			} else if prev_is_value_pos {
				block_depth^ += 1
				loop_do_pending^ += 1
			} else if check_postfix_guards {
				return j - 1, false, true
			}
		case "rescue":
			if block_depth^ == 0 && check_postfix_guards {
				return j - 1, false, true
			}
		}
	}
	return j - 1, false, false
}

@(private)
Ruby_Stmt_Scan_State :: struct {
	paren:           int,
	brace:           int,
	bracket:         int,
	block_depth:     int,
	loop_do_pending: int,
}

@(private)
ruby_stmt_state_open :: proc(s: Ruby_Stmt_Scan_State) -> bool {
	return s.paren > 0 || s.brace > 0 || s.bracket > 0 || s.block_depth > 0
}

@(private)
ruby_stmt_block_advance :: proc(masked: string, state: ^Ruby_Stmt_Scan_State) {
	for i := 0; i < len(masked); i += 1 {
		switch masked[i] {
		case '(':
			state.paren += 1
		case ')':
			if state.paren > 0 {
				state.paren -= 1
			}
		case '{':
			state.brace += 1
		case '}':
			if state.brace > 0 {
				state.brace -= 1
			}
		case '[':
			state.bracket += 1
		case ']':
			if state.bracket > 0 {
				state.bracket -= 1
			}
		case ';':
			if state.paren == 0 && state.brace == 0 && state.bracket == 0 {
				state.loop_do_pending = 0
			}
		case:
			if state.paren == 0 && state.brace == 0 && state.bracket == 0 {
				next_i, _, _ := ruby_block_keyword_step(masked, i, &state.block_depth, &state.loop_do_pending, false)
				i = next_i
			}
		}
	}
}

// ruby_stmt_postfix_guard_ok rejects statements with inactive or
// unresolved postfix conditionals (including brace-free keyed
// sha256 directives like `sha256 a: :no_check, b: :no_check if OS.mac?`).
@(private)
ruby_stmt_postfix_guard_ok :: proc(stmt: string) -> bool {
	trimmed := ruby_trim_ws(stmt)
	if !ruby_is_directive(trimmed, "sha256") {
		return false
	}
	bare := ruby_trim_ws(trimmed[len("sha256"):])
	if len(bare) == 0 {
		return true
	}
	if bare[0] == '(' {
		paren := 0
		brace := 0
		bracket := 0
		for i := 0; i < len(bare); i += 1 {
			switch bare[i] {
			case '(':
				paren += 1
			case ')':
				paren -= 1
				if paren == 0 && brace == 0 && bracket == 0 {
					tail := ruby_trim_ws(bare[i + 1:])
					return len(tail) == 0 || ruby_postfix_os_cond_active(tail)
				}
			case '{':
				brace += 1
			case '}':
				if brace > 0 {
					brace -= 1
				}
			case '[':
				bracket += 1
			case ']':
				if bracket > 0 {
					bracket -= 1
				}
			}
		}
		return false
	}
	paren := 0
	brace := 0
	bracket := 0
	block_depth := 0
	loop_do_pending := 0
	for i := 0; i < len(bare); i += 1 {
		c := bare[i]
		switch c {
		case '(':
			paren += 1
		case ')':
			if paren > 0 {
				paren -= 1
			}
		case '{':
			brace += 1
		case '}':
			if brace > 0 {
				brace -= 1
			}
		case '[':
			bracket += 1
		case ']':
			if bracket > 0 {
				bracket -= 1
			}
		case ';':
			loop_do_pending = 0
		}
		if paren != 0 || brace != 0 || bracket != 0 {
			continue
		}
		next_i, is_postfix_cond, reject_guard := ruby_block_keyword_step(bare, i, &block_depth, &loop_do_pending, true)
		if is_postfix_cond {
			return ruby_postfix_os_cond_active(bare[i:])
		}
		if reject_guard {
			return false
		}
		i = next_i
	}
	return paren == 0 && brace == 0 && bracket == 0 && block_depth == 0
}

// ruby_sha256_no_check reports whether a sha256 directive in
// src explicitly opts out with :no_check, bare or under one
// of the host candidate keys. Judged on masked code, so a
// :no_check spelled inside a string or comment cannot bypass
// verification, and a quoted checksum for another arch does
// not mask this host's opt-out.
@(private)
ruby_sha256_no_check :: proc(src: string, candidates: []string) -> bool {
	no_check_at :: proc(s: string, allow_rocket := false, allow_comma := false, max_close_parens := 0, allow_trailing_comma := false) -> bool {
		trimmed := ruby_trim_ws(s)
		if allow_rocket && strings.has_prefix(trimmed, "=>") {
			trimmed = ruby_trim_ws(trimmed[2:])
		}
		if !strings.has_prefix(trimmed, ":no_check") {
			return false
		}
		rest := ruby_trim_ws(trimmed[len(":no_check"):])
		if len(rest) == 0 {
			return true
		}
		if allow_comma && rest[0] == ',' {
			return true
		}
		if allow_trailing_comma && rest[0] == ',' && max_close_parens > 0 {
			after_comma := ruby_trim_ws(rest[1:])
			if len(after_comma) > 0 && after_comma[0] == ')' {
				rest = after_comma
			}
		}
		closed_brace := false
		if allow_comma && rest[0] == '}' {
			closed_brace = true
			rest = ruby_trim_ws(rest[1:])
			if len(rest) == 0 {
				return true
			}
			if max_close_parens > 0 && rest[0] == ',' {
				after_comma := ruby_trim_ws(rest[1:])
				if len(after_comma) > 0 && after_comma[0] == ')' {
					rest = after_comma
				}
			}
		}
		closed := 0
		for len(rest) > 0 && rest[0] == ')' && closed < max_close_parens {
			closed += 1
			rest = ruby_trim_ws(rest[1:])
		}
		if (closed > 0 || closed_brace) && (len(rest) == 0 || (allow_comma && !closed_brace && rest[0] == ',')) {
			return true
		}
		return ruby_postfix_os_cond_active(rest)
	}
	stmt_is_no_check :: proc(stmt: string, candidates: []string) -> bool {
		trimmed := ruby_trim_ws(stmt)
		if !ruby_is_directive(trimmed, "sha256") {
			return false
		}
		if !ruby_stmt_hash_is_static(trimmed) || !ruby_stmt_postfix_guard_ok(trimmed) {
			return false
		}
		rest := trimmed[len("sha256"):]
		bare := ruby_trim_ws(rest)
		open_parens, _, _ := ruby_sha256_arg_depths(trimmed)
		if strings.has_prefix(bare, "(") {
			if no_check_at(bare[1:], max_close_parens = 1, allow_trailing_comma = true) {
				return true
			}
		}
		if no_check_at(rest) {
			return true
		}
		for cand in candidates {
			if after_idx := ruby_sha256_key_after(trimmed, cand); after_idx >= 0 {
				// Reject duplicate selected keys so a later binding cannot
				// override :no_check (e.g. `k: :no_check, k: "<digest>"`).
				if ruby_sha256_key_after_from(trimmed, cand, after_idx) >= 0 {
					return false
				}
				if no_check_at(trimmed[after_idx:], allow_rocket = true, allow_comma = true, max_close_parens = open_parens) {
					return true
				}
			}
		}
		return false
	}
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	stmt := ""
	in_stmt := false
	stmt_state: Ruby_Stmt_Scan_State
	for line in strings.split(src, "\n", context.temp_allocator) {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		masked := ruby_masked_code_line(code_line, noncode.line_locals)
		for segment in ruby_split_top_level_stmts(masked, nil, true) {
			trimmed := ruby_trim_ws(segment)
			if len(trimmed) == 0 {
				continue
			}
			if !in_stmt {
				if ruby_is_directive(trimmed, "sha256") {
					stmt = trimmed
					in_stmt = true
					stmt_state = {}
				} else {
					continue
				}
			} else {
				stmt = fmt.tprintf("%s %s", stmt, trimmed)
			}
			ruby_stmt_block_advance(trimmed, &stmt_state)
			if ruby_stmt_state_open(stmt_state) || strings.has_suffix(trimmed, ",") {
				continue // statement continues on the next line
			}
			if stmt_is_no_check(stmt, candidates) {
				return true
			}
			in_stmt = false
			stmt = ""
			stmt_state = {}
		}
	}
	return in_stmt && stmt_is_no_check(stmt, candidates)
}

// ruby_source_declares_sha256 reports whether any code line
// segment of src is a sha256 directive (literal, comment, and
// heredoc content does not count). It only matters when no
// checksum resolved, where failing closed is the safe
// outcome; a resolved value is unaffected.
@(private)
ruby_source_declares_sha256 :: proc(src: string) -> bool {
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	for line in strings.split(src, "\n", context.temp_allocator) {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		masked := ruby_masked_code_line(code_line, noncode.line_locals)
		// Split raw masked segments (not ruby_split_top_level_stmts) so
		// executable calls inside grouped statements like `(nil; sha256(x))`
		// are still recognized as declarations (fail closed).
		for segment in strings.split(masked, ";", context.temp_allocator) {
			trimmed := ruby_trim_ws(segment)
			if ruby_is_directive(trimmed, "sha256") {
				return true
			}
		}
	}
	return false
}

@(private)
ruby_paren_delta :: proc(unquoted: string) -> int {
	delta := 0
	for i := 0; i < len(unquoted); i += 1 {
		if unquoted[i] == '(' {
			delta += 1
		} else if unquoted[i] == ')' {
			delta -= 1
		}
	}
	return delta
}

extract_active_cask_fields :: proc(src: string) -> (url_line, sha256_line: string) {
	// Only the selected cask's body supplies download fields;
	// helper-method bodies are excluded (see selected_cask_source).
	lines := strings.split(selected_cask_source(src), "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)

	is_kde := os.is_file("/usr/bin/plasmashell")
	is_gnome := os.is_file("/usr/bin/gnome-shell") || os.is_file("/usr/bin/mutter")

	nesting := 0
	in_macos := false
	in_livecheck := false
	in_linux := false

	in_kde_cond := false
	in_gnome_cond := false
	in_fallback_cond := false

	toplevel_url := ""
	toplevel_sha := ""

	picked_url := ""
	picked_sha := ""

	in_sha_cont := false
	sha_stmt := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&sha_stmt)
	sha_state: Ruby_Stmt_Scan_State
	sha_ignore := false
	sha_in_linux := false
	sha_active := false

	flush_sha_stmt :: proc(
		stmt: string,
		ignore, in_linux_scope, active: bool,
		picked_sha, toplevel_sha: ^string,
	) {
		if ignore || len(stmt) == 0 {
			return
		}
		if in_linux_scope {
			if active {
				if picked_sha^ != "" { delete(picked_sha^) }
				picked_sha^ = strings.clone(stmt, context.allocator)
			}
		} else {
			if toplevel_sha^ != "" { delete(toplevel_sha^) }
			toplevel_sha^ = strings.clone(stmt, context.allocator)
		}
	}

	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	// A url/sha256 directive sharing its line with a trailing block
	// closure (`url "..."; end`) is extracted under the current scope
	// first; the closure itself is applied before the next line.
	pending_block_close := 0
	for line in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := ruby_trim_ws(code_line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}
		if pending_block_close > 0 {
			nesting -= pending_block_close
			pending_block_close = 0
			if nesting < 2 {
				in_macos = false
				in_livecheck = false
				in_linux = false
			}
			if in_linux && nesting == 2 {
				in_kde_cond = false
				in_gnome_cond = false
				in_fallback_cond = false
			}
		}

		// Judge block openers on the masked line, as closers are
		// judged below: a `do` inside a string (a URL carrying
		// `;do;`) or a trailing comment is not a block opener and
		// must not add a nesting level that then misattributes
		// the following platform blocks.
		masked := trimmed
		if comment_idx := find_unquoted_comment_index(masked, noncode.line_locals); comment_idx >= 0 {
			masked = ruby_trim_ws(masked[:comment_idx])
		}
		unquoted_masked := strip_quoted_literals(masked, context.temp_allocator, noncode.line_locals)
		if in_sha_cont {
			// Scan delimiters/blocks across the line first so a continuation
			// like `].first; end` or `end; end` closes the continuation state
			// before separating the trailing enclosing-block closure.
			probe := sha_state
			split_at := -1
			for k := 0; k < len(unquoted_masked); k += 1 {
				switch unquoted_masked[k] {
				case '(':
					probe.paren += 1
				case ')':
					if probe.paren > 0 {
						probe.paren -= 1
					}
				case '{':
					probe.brace += 1
				case '}':
					if probe.brace > 0 {
						probe.brace -= 1
					}
				case '[':
					probe.bracket += 1
				case ']':
					if probe.bracket > 0 {
						probe.bracket -= 1
					}
				case ';':
					if !ruby_stmt_state_open(probe) &&
					   ruby_end_token_count(unquoted_masked[k + 1:]) > 0 {
						split_at = k
					}
					if probe.paren == 0 && probe.brace == 0 && probe.bracket == 0 {
						probe.loop_do_pending = 0
					}
				case:
					if probe.paren == 0 && probe.brace == 0 && probe.bracket == 0 {
						next_k, _, _ := ruby_block_keyword_step(unquoted_masked, k, &probe.block_depth, &probe.loop_do_pending, false)
						k = next_k
					}
				}
				if split_at >= 0 {
					break
				}
			}
			if split_at >= 0 {
				pending_block_close = ruby_end_token_count(unquoted_masked[split_at + 1:])
				masked = ruby_trim_ws(masked[:split_at])
				unquoted_masked = ruby_trim_ws(unquoted_masked[:split_at])
			}
			if len(masked) > 0 {
				strings.write_byte(&sha_stmt, ' ')
				strings.write_string(&sha_stmt, masked)
			}
			ruby_stmt_block_advance(unquoted_masked, &sha_state)
			if !strings.has_suffix(ruby_trim_ws(unquoted_masked), ",") && !ruby_stmt_state_open(sha_state) {
				flush_sha_stmt(strings.to_string(sha_stmt), sha_ignore, sha_in_linux, sha_active, &picked_sha, &toplevel_sha)
				strings.builder_reset(&sha_stmt)
				in_sha_cont = false
				sha_state = {}
			}
			continue
		}
		is_block_start := false
		if ruby_has_do_token(unquoted_masked) {
			is_block_start = true
		} else if strings.has_prefix(masked, "if ") || strings.has_prefix(masked, "if\t") ||
		   strings.has_prefix(masked, "unless ") || strings.has_prefix(masked, "unless\t") {
			is_block_start = true
		}

		if is_block_start {
			nesting += 1
			if nesting == 2 {
				if strings.has_prefix(trimmed, "on_macos") {
					in_macos = true
				} else if strings.has_prefix(trimmed, "livecheck") {
					in_livecheck = true
				} else if strings.has_prefix(trimmed, "on_linux") {
					in_linux = true
				}
			}
			continue
		}

		// A closer may share the line with preceding code, e.g. the
		// `; end` suffix after a multiline literal closes; it is
		// judged on the masked line above so a quoted " end"
		// cannot close a block.
		if is_ruby_block_closer(ruby_trim_ws(unquoted_masked)) {
			// Directive before the trailing closure: keep the
			// directive (under the scope the closure ends) and
			// defer the closure to the next line. The masked line
			// is length-preserving, so its `; end` index cuts the
			// original directive text at the same place.
			if ruby_is_directive(trimmed, "url") || ruby_is_directive(trimmed, "sha256") {
				if semi := strings.index(unquoted_masked, ";"); semi >= 0 &&
				   ruby_end_token_count(unquoted_masked[semi + 1:]) > 0 {
					pending_block_close = ruby_end_token_count(unquoted_masked[semi + 1:])
					trimmed = ruby_trim_ws(trimmed[:semi])
					masked = ruby_trim_ws(masked[:semi])
					unquoted_masked = ruby_trim_ws(unquoted_masked[:semi])
				} else {
					nesting -= max(1, ruby_end_closer_count(unquoted_masked))
					if nesting < 2 {
						in_macos = false
						in_livecheck = false
						in_linux = false
					}
					if in_linux && nesting == 2 {
						in_kde_cond = false
						in_gnome_cond = false
						in_fallback_cond = false
					}
					continue
				}
			} else {
				// `end end` closes two blocks, not one.
				nesting -= max(1, ruby_end_closer_count(unquoted_masked))
			if nesting < 2 {
				in_macos = false
				in_livecheck = false
				in_linux = false
			}
				if in_linux && nesting == 2 {
					in_kde_cond = false
					in_gnome_cond = false
					in_fallback_cond = false
				}
				continue
			}
		}

		if in_linux {
			if strings.has_prefix(trimmed, "if ") && strings.contains(trimmed, "plasmashell") {
				in_kde_cond = true
				in_gnome_cond = false
				in_fallback_cond = false
				continue
			} else if strings.has_prefix(trimmed, "elsif ") && (strings.contains(trimmed, "gnome-shell") || strings.contains(trimmed, "mutter")) {
				in_kde_cond = false
				in_gnome_cond = true
				in_fallback_cond = false
				continue
			} else if trimmed == "else" {
				in_kde_cond = false
				in_gnome_cond = false
				in_fallback_cond = true
				continue
			}
		}

		is_url := ruby_is_directive(trimmed, "url")
		is_sha := ruby_is_directive(trimmed, "sha256")

		if !is_url && !is_sha {
			continue
		}

		key := is_url ? "url" : "sha256"
		rest := ruby_trim_ws(trimmed[len(key):])
		if len(rest) == 0 {
			continue
		}

		if is_sha {
			active := false
			if in_linux {
				if in_kde_cond && is_kde {
					active = true
				} else if in_gnome_cond && is_gnome {
					active = true
				} else if in_fallback_cond && !is_kde && !is_gnome {
					active = true
				} else if !in_kde_cond && !in_gnome_cond && !in_fallback_cond {
					active = true
				}
			}
			sha_state = {}
			ruby_stmt_block_advance(unquoted_masked, &sha_state)
			if strings.has_suffix(ruby_trim_ws(unquoted_masked), ",") || ruby_stmt_state_open(sha_state) {
				strings.builder_reset(&sha_stmt)
				strings.write_string(&sha_stmt, masked)
				sha_ignore = in_livecheck || in_macos
				sha_in_linux = in_linux
				sha_active = active
				in_sha_cont = true
				continue
			}
			flush_sha_stmt(masked, in_livecheck || in_macos, in_linux, active, &picked_sha, &toplevel_sha)
			continue
		}

		if in_livecheck || in_macos {
			continue
		}

		if in_linux {
			active := false
			if in_kde_cond && is_kde {
				active = true
			} else if in_gnome_cond && is_gnome {
				active = true
			} else if in_fallback_cond && !is_kde && !is_gnome {
				active = true
			} else if !in_kde_cond && !in_gnome_cond && !in_fallback_cond {
				active = true
			}

			if active {
				if picked_url != "" { delete(picked_url) }
				picked_url = strings.clone(trimmed, context.allocator)
			}
		} else {
			if toplevel_url != "" { delete(toplevel_url) }
			toplevel_url = strings.clone(trimmed, context.allocator)
		}
	}
	if in_sha_cont {
		flush_sha_stmt(strings.to_string(sha_stmt), sha_ignore, sha_in_linux, sha_active, &picked_sha, &toplevel_sha)
	}

	url_line = picked_url != "" ? picked_url : toplevel_url
	sha256_line = picked_sha != "" ? picked_sha : toplevel_sha

	// Clean up unused clones
	if picked_url != "" && picked_url != url_line { delete(picked_url) }
	if toplevel_url != "" && toplevel_url != url_line { delete(toplevel_url) }
	if picked_sha != "" && picked_sha != sha256_line { delete(picked_sha) }
	if toplevel_sha != "" && toplevel_sha != sha256_line { delete(toplevel_sha) }

	return
}

// parse_cask_header_line reports whether a trimmed line is a cask
// declaration header and, if so, returns its token (a slice of the
// line). Both the bare form (`cask "name" do`, `cask 'name' do`) and
// the parenthesized form (`cask("name") do`, with optional spacing
// around the parentheses) are accepted; the token must be non-empty
// and the header must end in a `do` block opener.
parse_cask_header_line :: proc(trimmed: string) -> (string, bool) {
	if !strings.has_prefix(trimmed, "cask") {
		return "", false
	}
	rest := trimmed[len("cask"):]
	if len(rest) == 0 {
		return "", false
	}
	// `cask` must be a whole word: `casks "name" do` is not a header.
	if rest[0] != ' ' && rest[0] != '\t' && rest[0] != '(' && rest[0] != '"' && rest[0] != '\'' {
		return "", false
	}
	rest = strings.trim_space(rest)
	parenthesized := false
	if len(rest) > 0 && rest[0] == '(' {
		parenthesized = true
		rest = strings.trim_space(rest[1:])
	}
	if len(rest) < 2 || (rest[0] != '"' && rest[0] != '\'') {
		return "", false
	}
	quote := rest[0]
	end := strings.index_byte(rest[1:], quote)
	if end <= 0 {
		return "", false // empty or unterminated token
	}
	token := rest[1:1 + end]
	tail := strings.trim_space(rest[1 + end + 1:])
	if parenthesized {
		if len(tail) == 0 || tail[0] != ')' {
			return "", false
		}
		tail = strings.trim_space(tail[1:])
	}
	if tail == "do" || strings.has_prefix(tail, "do ") || strings.has_prefix(tail, "do\t") ||
	   strings.has_prefix(tail, "do|") || strings.has_prefix(tail, "do#") ||
	   strings.has_prefix(tail, "do;") {
		return token, true
	}
	return "", false
}

// ruby_cask_header_paren_depth returns how many parentheses a
// parenthesized cask header candidate leaves unmatched: `cask(` and
// `cask("app"` return 1, so the logical line continues on the next
// physical line without a backslash, as Ruby allows. A balanced
// header, a bare header, and non-headers return 0. Parentheses
// inside the token literal do not count (masked text).
@(private)
ruby_cask_header_paren_depth :: proc(s: string, locals: []string = nil) -> int {
	trimmed := strings.trim_space(s)
	if !strings.has_prefix(trimmed, "cask") {
		return 0
	}
	rest := trimmed[len("cask"):]
	if len(rest) == 0 ||
	   (rest[0] != ' ' && rest[0] != '\t' && rest[0] != '(' &&
	    rest[0] != '"' && rest[0] != '\'') {
		return 0
	}
	rest = strings.trim_space(rest)
	if len(rest) == 0 || rest[0] != '(' {
		return 0
	}
	masked := strip_quoted_literals(trimmed, context.temp_allocator, locals)
	return max(0, ruby_masked_paren_delta(masked))
}

// ruby_masked_paren_delta returns the net '(' minus ')' count of
// masked text.
@(private)
ruby_masked_paren_delta :: proc(masked: string) -> int {
	delta := 0
	for i in 0 ..< len(masked) {
		if masked[i] == '(' {
			delta += 1
		} else if masked[i] == ')' {
			delta -= 1
		}
	}
	return delta
}

// ruby_def_is_endless reports whether a masked `def ...` segment is
// an endless method definition (`def foo = expr`, `def foo(x) = x`),
// which has no matching `end`. A setter (`def foo=(v)`, `def foo= v`) and operator
// methods (`def ==(other)`) still open a block. The endless `=` sits
// at paren depth 0; a parenthesized default argument's `=` is inside
// the parens, and an unparenthesized default (`def foo value = 1`)
// is told apart by the bare parameter name before its `=`: endless
// definitions with parameters require parentheses, so a second bare
// word between `def` and the `=` makes it a regular definition.
// ruby_def_has_bare_params reports whether the text before a
// candidate endless `=` carries an unparenthesized parameter: a
// second bare word after `def` at paren depth 0 (`def foo value`,
// `def foo value, other`). A receiver-qualified name is one word
// (`def self.foo`, `def Foo::Bar.foo`: dot/colon-joined words do
// not count separately), and parenthesized parameters are inside
// the parens. Operator/setter names carry no second word.
@(private)
ruby_def_has_bare_params :: proc(prefix: string) -> bool {
	// Start after the `def` keyword (a visibility modifier may
	// precede it: `private def foo value = 1`).
	start := -1
	for i in 0 ..< len(prefix) {
		if i + 3 <= len(prefix) && prefix[i:i + 3] == "def" {
			before_ok := i == 0 || prefix[i - 1] == ' ' || prefix[i - 1] == '\t'
			after_ok := i + 3 == len(prefix) || prefix[i + 3] == ' ' || prefix[i + 3] == '\t'
			if before_ok && after_ok {
				start = i + 3
				break
			}
		}
	}
	if start < 0 {
		return false
	}
	words := 0
	depth := 0
	prev_nonspace := byte(0)
	i := start
	for i < len(prefix) {
		b := prefix[i]
		switch {
		case b == '(' || b == '[':
			depth += 1
		case b == ')' || b == ']':
			depth -= 1
		case depth == 0 && ((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_'):
			// A word joined to the previous one by `.`/`::`
			// is part of the receiver-qualified method name.
			if prev_nonspace != '.' && prev_nonspace != ':' {
				words += 1
				if words > 1 {
					return true
				}
			}
			for i < len(prefix) {
				c := prefix[i]
				if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
				   (c >= '0' && c <= '9') || c == '_' || c == '?' || c == '!' {
					i += 1
				} else {
					break
				}
			}
			prev_nonspace = prefix[i - 1]
			continue
		}
		if b != ' ' && b != '\t' {
			prev_nonspace = b
		}
		i += 1
	}
	return false
}

@(private)
ruby_def_is_endless :: proc(seg: string) -> bool {
	_, ok := ruby_def_endless_expr(seg)
	return ok
}

// ruby_def_endless_expr is ruby_def_is_endless plus the endless
// method's body expression (the text after the endless `=`), so
// block scopes inside the expression can be counted: the method
// itself has no closing `end`, but `def helper = begin ... end`
// still opens a block whose `end` must not close the cask.
@(private)
ruby_def_endless_expr :: proc(seg: string) -> (string, bool) {
	_, expr, ok := ruby_def_endless_parts(seg)
	return expr, ok
}

// ruby_def_endless_parts is ruby_def_endless_expr plus the
// declaration prefix before the endless `=`, so block expressions
// in a parameter default (`def helper(value = begin) = value`)
// can be counted separately from the body expression's own
// opener, which the prefix scan would otherwise double-count.
@(private)
ruby_def_endless_parts :: proc(seg: string) -> (string, string, bool) {
	depth := 0
	for i in 0 ..< len(seg) {
		switch seg[i] {
		case '(', '[':
			depth += 1
		case ')', ']':
			depth -= 1
		case '=':
			if depth != 0 {
				continue
			}
			next := seg[i + 1] if i + 1 < len(seg) else byte(0)
			prev := seg[i - 1] if i > 0 else byte(0)
			if next == '=' || next == '~' || next == '>' ||
			   prev == '=' || prev == '!' || prev == '<' || prev == '>' {
				continue // comparison operator method / expression
			}
			if prev != ' ' && prev != '\t' && prev != ')' {
				// The '=' is glued to the method name, so it
				// belongs to it: a setter (`def foo=(v)`,
				// `def foo= v`, `def []= (k, v)`), not an
				// endless definition. Endless forms separate
				// the '=' from the name/parameter list
				// (`def foo = 1`, `def foo(x) = x`,
				// `def foo(x)= x`).
				continue
			}
			if prev != ')' && ruby_def_has_bare_params(seg[:i]) {
				// `def foo value = 1`: the '=' assigns a
				// default to an unparenthesized parameter,
				// so the definition still requires `end`.
				return "", "", false
			}
			return seg[:i], strings.trim_space(seg[i + 1:]), true
		}
	}
	return "", "", false
}

// ruby_assigned_opener reports whether masked segment s contains
// `= kw` or `(kw` as a whole word: an assigned or parenthesized
// block expression. Postfix uses (`x = compute while y`) have the
// keyword after a value, not after '='/'(', and longer identifiers
// (`= whilex`) fail the word-boundary check. Any amount of real
// whitespace may separate them (`value =   begin`): a masked
// literal leaves an operand placeholder (see
// strip_quoted_literals), so `value = "x" if true` still reads as
// a postfix conditional on the literal, not an assigned `if`.
@(private)
ruby_assigned_opener :: proc(s, kw: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] != '=' && s[i] != '(' {
			continue
		}
		j := i + 1
		for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
			j += 1
		}
		if j + len(kw) > len(s) || s[j:j + len(kw)] != kw {
			continue
		}
		after := j + len(kw)
		if after == len(s) || s[after] == ' ' || s[after] == '\t' || s[after] == '(' {
			return true
		}
	}
	return false
}

// ruby_word_qualified_before reports whether the word at
// s[start] is qualified as a method/variable name rather than a
// keyword: receiver-qualified (`obj.then`, `obj. then`,
// `obj&.then`, `Foo::then`) or glued to `@`/`$`/`:` (`@then`,
// `$then`, `:then`). Such a word cannot make a following
// modifier keyword (`obj.then if true`) an expression opener.
@(private)
ruby_word_qualified_before :: proc(s: string, start: int) -> bool {
	if start > 0 && (s[start - 1] == '@' || s[start - 1] == '$' || s[start - 1] == ':') {
		return true
	}
	j := start - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return false
	}
	if s[j] == '.' {
		return true
	}
	return s[j] == ':' && j > 0 && s[j - 1] == ':'
}

// ruby_question_is_predicate_suffix reports whether the '?' at
// s[j] is a predicate-method suffix glued to an identifier
// (`enabled? if true` is a postfix condition on the call), as
// opposed to a ternary operator (`cond ? if true ... end : x`,
// `(cond)? if ...`, `1 ? if ...`), where the '?' is spaced from
// or follows a non-identifier operand. Counting the postfix
// keyword as a block opener left helper exclusion active past
// its `end` and dropped the declared checksum.
@(private)
ruby_question_is_predicate_suffix :: proc(s: string, j: int) -> bool {
	if j <= 0 || s[j] != '?' {
		return false
	}
	k := j - 1
	for k >= 0 && (is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
		k -= 1
	}
	// The glued run must start as an identifier (`foo1?`), not a
	// number (`1?` is a ternary/character-literal context).
	return k + 1 < j && is_ident_start(s[k + 1])
}

// ruby_nested_expr_opener_count counts block-expression openers
// in masked segment s that sit in expression position after
// another token: `= begin` (a parameter default or assignment),
// `(begin`, `, if`, `then begin`, `do begin`, `else begin`,
// `&& begin`, `return begin`, a condition keyword's expression
// (`if begin`, `for x in begin`), and the like. The
// segment-anchored opener itself is not counted (no token
// precedes it), nor are postfix/modifier keywords (`compute
// while false`, `compute if true`: the keyword follows a value,
// not an expression opener), labels or symbols (`begin:`,
// `:begin`), or method names after `.`. Any amount of real
// whitespace may separate the keyword from the preceding token
// (`value =   begin`, `return   begin`): a masked literal
// leaves an operand placeholder (see strip_quoted_literals),
// so a modifier keyword after a literal (`x = "a" if true`)
// still follows that operand, not an expression opener.
@(private)
ruby_nested_expr_opener_count :: proc(s: string) -> int {
	return ruby_nested_expr_opener_count_excluding(s, -1)
}

// ruby_nested_expr_opener_count_excluding is
// ruby_nested_expr_opener_count with the keyword token at
// exclude_start left out, for a caller that already counts that
// token as its primary opener (`private def` versus `= def`,
// where the nested scan counts the def itself).
@(private)
ruby_nested_expr_opener_count_excluding :: proc(s: string, exclude_start: int) -> int {
	// Method names after def/alias/undef are not openers
	// (`undef end, begin`, `def if`).
	s := ruby_blank_method_names(s)
	keywords := []string{"class", "module", "def", "if", "unless", "case", "begin", "while", "until", "for"}
	count := 0
	i := 0
	for i < len(s) {
		if !is_ident_start(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		// A trailing predicate/bang suffix belongs to the
		// method name: `begin?`/`begin!` call a method, they
		// do not open a `begin` block.
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			i += 1
		}
		word := s[start:i]
		if start == exclude_start {
			continue
		}
		is_keyword := false
		for kw in keywords {
			if word == kw {
				is_keyword = true
				break
			}
		}
		if !is_keyword {
			continue
		}
		// A label (`begin: 1`) names a key, it opens nothing;
		// `::` after the word is a constant path, not a label.
		if i < len(s) && s[i] == ':' && !(i + 1 < len(s) && s[i + 1] == ':') {
			continue
		}
		j := start - 1
		for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
			j -= 1
		}
		if j < 0 {
			continue // anchored opener, counted by the caller
		}
		prev := s[j]
		// A keyword glued to a heredoc opener (`<<begin`,
		// `<<~begin`) is the terminator name, not an opener;
		// a spaced shovel (`arr << begin`) is an expression.
		if start - j == 1 &&
		   ((prev == '<' && j > 0 && s[j - 1] == '<') ||
		    ((prev == '~' || prev == '-') && j > 1 &&
		     s[j - 1] == '<' && s[j - 2] == '<')) {
			continue
		}
		switch {
		case prev == '=' || prev == '(' || prev == ',' || prev == '[' ||
		     prev == '{' || prev == '|' || prev == '&' || prev == '*' ||
		     prev == '~' || prev == '^' || prev == '<' || prev == '>' ||
		     prev == '+' || prev == '-' || prev == '/' || prev == '%' ||
		     prev == ';' ||
		     (prev == '?' && !ruby_question_is_predicate_suffix(s, j)):
			// ';' reaches here only in an endless body or
			// parameter default, which the caller does not
			// split into segments (`= if x; while y do`).
			count += 1
		case prev == ':':
			// Ternary/hash value (`cond ? a : begin`,
			// `key: begin`); a glued `:begin` is a symbol.
			if j + 1 < start {
				count += 1
			}
		case prev == '!':
			// Negation (`!begin`); a `!` glued to a method
			// name (`foo! begin`) takes the keyword as an
			// argument position this scan cannot judge.
			if j == 0 || !(is_ident_start(s[j - 1]) ||
			   (s[j - 1] >= '0' && s[j - 1] <= '9') ||
			   s[j - 1] == '?' || s[j - 1] == '!') {
				count += 1
			}
		case is_ident_start(prev) || (prev >= '0' && prev <= '9'):
			k := j
			for k >= 0 && (is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
				k -= 1
			}
			prev_word := s[k + 1:j + 1]
			// `return if true` / `yield while true` are
			// modifier guards, not block expressions;
			// `return begin` and friends are expressions.
			modifier_guard := (prev_word == "return" || prev_word == "yield") &&
				(word == "if" || word == "unless" ||
				 word == "while" || word == "until")
			// `obj.then if true` / `foo.begin while false` /
			// `@ensure if true`: a receiver-qualified (or
			// @/$/: glued) preceding word is a method or
			// variable name, not a statement keyword, so the
			// following keyword is a modifier, opening no body.
			if ruby_word_qualified_before(s, k + 1) {
				modifier_guard = true
			}
			if !modifier_guard {
				switch prev_word {
				case "then", "do", "else", "return", "yield", "and", "or",
				     "not", "if", "unless", "while", "until", "when",
				     "elsif", "case", "rescue", "in", "begin", "ensure":
					// `begin while true do` / `ensure begin`:
					// the body statement opens its own scope.
					// Omitting begin left the separator `do`
					// to stand in for the loop, which broke
					// once that `do` stopped counting.
					count += 1
				}
			}
		}
	}
	return count
}

// ruby_word_token_start returns the start index of the first
// whole-word occurrence of word in s, or -1.
@(private)
ruby_word_token_start :: proc(s, word: string) -> int {
	i := 0
	for i < len(s) {
		if !is_ident_start(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		// Predicate/bang suffixes belong to the method name
		// (`def?` is not the `def` keyword).
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			i += 1
		}
		if s[start:i] == word {
			return start
		}
	}
	return -1
}

// ruby_receiver_dot_before reports whether the token at s[i] is
// receiver-qualified: the previous non-space byte is '.', as in
// both `obj.end` and `obj. end` (Ruby permits whitespace after
// the receiver separator, and the spaced form is still a method
// name, never a block keyword).
@(private)
ruby_receiver_dot_before :: proc(s: string, i: int) -> bool {
	j := i - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	return j >= 0 && s[j] == '.'
}

// ruby_do_boundary_before reports whether the `do` at s[i] is
// bounded before by a token boundary: the start of the text,
// whitespace, `;`, a closing parenthesis (`cask("app")do`), a
// closing bracket (`handlers[0]do` — the block binds to the `[]`
// call), or a completed literal. Masking leaves a standalone `0` placeholder
// for a literal, so `cask "app"do` masks to `cask      0do` and
// the placeholder is the boundary; a digit glued to an identifier
// (`foo0do`) is part of that identifier and bounds nothing, as do
// the letters of a longer identifier (`undo`, `dodo`).
@(private)
ruby_do_boundary_before :: proc(s: string, i: int) -> bool {
	if ruby_receiver_dot_before(s, i) {
		return false // `obj. do` is a method call, not a block
	}
	if i == 0 {
		return true
	}
	switch s[i - 1] {
	case ' ', '\t', ';', ')', ']':
		return true
	case '0':
		return i == 1 || !(is_ident_start(s[i - 2]) ||
			(s[i - 2] >= '0' && s[i - 2] <= '9'))
	}
	return false
}

// ruby_blank_method_names blanks the method-name tokens after
// def (one name, receiver chain included), alias (two names),
// and undef (a comma-separated name list) in masked text s,
// preserving length. A keyword used as a method name opens and
// closes nothing: `def do` is one definition scope, not a
// definition plus a do block; `alias end to_s` and `undef end`
// close no block. Counting those names as do/end tokens left
// helper exclusion active past the helper (or ended it early),
// dropping a following sha256. Genuine blocks after the name
// (`def foo(x = items.each do ...)`) keep their do. Returns s
// unchanged when no def/alias/undef appears; otherwise a
// temp-allocated copy.
@(private)
ruby_blank_method_names :: proc(s: string) -> string {
	if !strings.contains(s, "def") && !strings.contains(s, "alias") &&
	   !strings.contains(s, "undef") {
		return s
	}
	bytes := make([]byte, len(s), context.temp_allocator)
	copy(bytes, s)
	// pending: 0 none, 1 def name, 2 alias names (alias_left
	// remaining), 3 undef name list.
	pending := 0
	alias_left := 0
	i := 0
	for i < len(s) {
		if pending != 0 {
			for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
				i += 1
			}
			if i >= len(s) {
				break
			}
			// One name unit: identifier/keyword, symbol,
			// operator, sigil variable, or a masked literal
			// placeholder (alias :"end" masks to a 0).
			if s[i] == '(' && pending == 1 {
				// Parenthesized singleton receiver:
				// def (obj).do — skip to the name after
				// the closing paren and dot.
				depth := 0
				for i < len(s) {
					if s[i] == '(' {
						depth += 1
					} else if s[i] == ')' {
						depth -= 1
						if depth == 0 {
							i += 1
							break
						}
					}
					i += 1
				}
				for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
					i += 1
				}
				if i < len(s) && s[i] == '.' {
					i += 1
					continue
				}
				pending = 0
				continue
			}
			if s[i] == ':' && i + 1 < len(s) &&
			   (is_ident_start(s[i + 1]) || strings.index_byte("=<>!+-*/%~^&|[]", s[i + 1]) >= 0) {
				i += 1 // symbol colon; the name follows
			}
			switch {
			case is_ident_start(s[i]):
				start := i
				for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
					i += 1
				}
				for k in start ..< i {
					bytes[k] = ' '
				}
				if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
					i += 1
				}
			case s[i] >= '0' && s[i] <= '9':
				for i < len(s) && s[i] >= '0' && s[i] <= '9' {
					i += 1
				}
			case s[i] == '$' || s[i] == '@':
				for i < len(s) && (s[i] == '$' || s[i] == '@') {
					i += 1
				}
				for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
					i += 1
				}
			case strings.index_byte("=<>!+-*/%~^&|[]`", s[i]) >= 0:
				for i < len(s) && strings.index_byte("=<>!+-*/%~^&|[]`", s[i]) >= 0 {
					i += 1
				}
			case:
				pending = 0
				continue
			}
			switch pending {
			case 1:
				// Receiver chain: def self.do, def Foo::Bar.do
				j := i
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == '.' && !(j + 1 < len(s) && s[j + 1] == '.') {
					i = j + 1
					continue
				}
				if j + 1 < len(s) && s[j] == ':' && s[j + 1] == ':' {
					i = j + 2
					continue
				}
				pending = 0
			case 2:
				alias_left -= 1
				if alias_left <= 0 {
					pending = 0
				}
			case 3:
				j := i
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == ',' {
					i = j + 1
				} else {
					pending = 0
				}
			}
			continue
		}
		if !is_ident_start(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			i += 1 // predicate/bang method, not the keyword
			continue
		}
		word := s[start:i]
		if word != "def" && word != "alias" && word != "undef" {
			continue
		}
		// A label (alias: 1), symbol (:alias), or receiver
		// method call (obj.alias) is not the keyword.
		if i < len(s) && s[i] == ':' && !(i + 1 < len(s) && s[i + 1] == ':') {
			continue
		}
		j := start - 1
		for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
			j -= 1
		}
		if j >= 0 {
			switch s[j] {
			case '.', ':', '@', '$':
				continue
			}
		}
		switch word {
		case "def":
			pending = 1
		case "alias":
			pending = 2
			alias_left = 2
		case "undef":
			pending = 3
		}
	}
	return string(bytes)
}

// ruby_do_token_counts returns how many standalone `do` tokens s
// carries (same boundaries as ruby_has_do_token) and whether any
// of them is not followed by block parameters: a `do` without
// parameters after while/until/for is that loop's separator, not
// a block, while `do |x|` always opens a block.
@(private)
ruby_do_token_counts :: proc(s: string) -> (int, bool) {
	s := ruby_blank_method_names(s)
	count := 0
	separator_candidate := false
	for i in 0 ..< len(s) - 1 {
		if s[i] != 'd' || s[i + 1] != 'o' {
			continue
		}
		before_ok := ruby_do_boundary_before(s, i)
		after := i + 2
		after_ok := after == len(s) || s[after] == ' ' || s[after] == '\t' ||
			s[after] == '|' || s[after] == ';'
		if !before_ok || !after_ok {
			continue
		}
		count += 1
		j := after
		for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
			j += 1
		}
		if j >= len(s) || s[j] != '|' {
			separator_candidate = true
		}
	}
	return count, separator_candidate
}

// ruby_nested_do_delta returns the genuine `do` block scopes in
// masked segment s, beyond the keyword scopes the caller counts
// (a primary opener primary_kw and ruby_nested_expr_opener_count).
// A parameterless `do` is a while/until/for separator, opening
// nothing, when it belongs to the innermost open scope and that
// scope is a loop still awaiting its body separator: `while true
// do`, but also a loop nested under another primary (`if true
// then while false do`, `begin while true do`, `items.each do
// while false do`), where subtracting only for a loop primary
// counted if+while+do as three scopes for two `end`s and helper
// exclusion stayed active past the helper, dropping its sha256.
// Association is positional, so genuine method-call blocks keep
// counting: a `do` before the loop (`if x then items.each do
// while false`), after the loop's `then`/`;` body separator
// (`while false then items.each do`), inside brackets or a nested
// scope in the condition (`while (items.each do end) do`, `while
// begin items.each do end end do`), or with block parameters
// (`do |x|` always opens a block) is a block, and each loop
// consumes at most its own separator (`while true do items.each
// do` is the loop plus one block). primary_kw is retained for the
// callers' accounting; the loop token itself is in s, so the scan
// needs no special case for it.
@(private)
ruby_nested_do_delta :: proc(s, primary_kw: string) -> int {
	_ = primary_kw
	s := ruby_blank_method_names(s)
	// One frame per keyword/`do` scope opened in s and not yet
	// closed by an `end` in s. loop_pending marks a while/until/
	// for whose body separator has not been seen; bracket_depth
	// is the ()/[]/{} nesting at its keyword, so a `do` inside a
	// parenthesized condition expression cannot consume it.
	Frame :: struct {
		loop_pending:  bool,
		bracket_depth: int,
	}
	frames := make([dynamic]Frame, 0, 8, context.temp_allocator)
	bracket_depth := 0
	genuine := 0
	i := 0
	for i < len(s) {
		c := s[i]
		switch c {
		case ' ', '\t', '\r', '\n':
			i += 1
			continue
		case '(', '[', '{':
			bracket_depth += 1
			i += 1
			continue
		case ')', ']', '}':
			bracket_depth -= 1
			i += 1
			continue
		case ';':
			// The loop body starts: a later `do` in the body
			// is a method-call block, not the separator.
			if len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.loop_pending && top.bracket_depth == bracket_depth {
					top.loop_pending = false
				}
			}
			i += 1
			continue
		}
		if !is_ident_start(c) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		word := s[start:i]
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			i += 1 // predicate/bang method, not the keyword
			continue
		}
		// A label (`do: 1`), symbol (`:do`), receiver method
		// (`obj. do`), or sigil variable (`@do`) is no keyword.
		if i < len(s) && s[i] == ':' && !(i + 1 < len(s) && s[i + 1] == ':') {
			continue
		}
		if start > 0 {
			switch s[start - 1] {
			case '@', '$', ':':
				continue
			}
		}
		if ruby_receiver_dot_before(s, start) {
			continue
		}
		switch word {
		case "do":
			after := i
			after_ok := after == len(s) || s[after] == ' ' || s[after] == '\t' ||
				s[after] == '|' || s[after] == ';'
			if !ruby_do_boundary_before(s, start) || !after_ok {
				continue
			}
			j := after
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			has_params := j < len(s) && s[j] == '|' &&
				!(j + 1 < len(s) && s[j + 1] == '|')
			if !has_params && len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.loop_pending && top.bracket_depth == bracket_depth {
					top.loop_pending = false // the loop's separator
					continue
				}
			}
			genuine += 1
			append(&frames, Frame{bracket_depth = bracket_depth})
		case "end":
			if len(frames) > 0 {
				resize(&frames, len(frames) - 1)
			}
		case "then":
			if len(frames) > 0 {
				top := &frames[len(frames) - 1]
				if top.loop_pending && top.bracket_depth == bracket_depth {
					top.loop_pending = false
				}
			}
		case "class", "module", "def", "if", "unless", "case", "begin",
		     "while", "until", "for":
			if ruby_expr_opener_position(s, start, word) {
				append(&frames, Frame{
					loop_pending  = word == "while" || word == "until" || word == "for",
					bracket_depth = bracket_depth,
				})
			}
		}
	}
	return genuine
}

// ruby_expr_opener_position reports whether the keyword token
// word at s[start] sits in expression position, mirroring
// ruby_nested_expr_opener_count_excluding's judgement plus the
// segment-anchored opener that scan leaves to its caller: the
// anchored token, one after an operator/`;`/statement keyword
// (`then while`, `begin while`, `= while`), but not a modifier
// keyword after a value (`compute while false`, `return if
// true`) or a heredoc terminator name (`<<begin`).
@(private)
ruby_expr_opener_position :: proc(s: string, start: int, word: string) -> bool {
	j := start - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return true // anchored opener
	}
	prev := s[j]
	if start - j == 1 &&
	   ((prev == '<' && j > 0 && s[j - 1] == '<') ||
	    ((prev == '~' || prev == '-') && j > 1 &&
	     s[j - 1] == '<' && s[j - 2] == '<')) {
		return false // heredoc terminator name
	}
	switch {
	case prev == '=' || prev == '(' || prev == ',' || prev == '[' ||
	     prev == '{' || prev == '|' || prev == '&' || prev == '*' ||
	     prev == '~' || prev == '^' || prev == '<' || prev == '>' ||
	     prev == '+' || prev == '-' || prev == '/' || prev == '%' ||
	     prev == ';' ||
	     (prev == '?' && !ruby_question_is_predicate_suffix(s, j)):
		return true
	case prev == ':':
		return j + 1 < start // ternary/hash value, not a symbol
	case prev == '!':
		return j == 0 || !(is_ident_start(s[j - 1]) ||
			(s[j - 1] >= '0' && s[j - 1] <= '9') ||
			s[j - 1] == '?' || s[j - 1] == '!')
	case is_ident_start(prev) || (prev >= '0' && prev <= '9'):
		k := j
		for k >= 0 && (is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
			k -= 1
		}
		prev_word := s[k + 1:j + 1]
		modifier_guard := (prev_word == "return" || prev_word == "yield") &&
			(word == "if" || word == "unless" ||
			 word == "while" || word == "until")
		// `obj.then if true` / `foo.begin while false`: a
		// receiver-qualified preceding word is a method name,
		// so the following keyword is a modifier (see
		// ruby_nested_expr_opener_count_excluding).
		if ruby_word_qualified_before(s, k + 1) {
			modifier_guard = true
		}
		if modifier_guard {
			return false
		}
		switch prev_word {
		case "then", "do", "else", "return", "yield", "and", "or",
		     "not", "if", "unless", "while", "until", "when",
		     "elsif", "case", "rescue", "in", "begin", "ensure":
			return true
		case "private", "public", "protected":
			return word == "def" // `private def foo`
		}
	}
	return false
}

// ruby_endless_expr_delta returns the block scopes an endless
// method's body expression opens on its declaration line: the
// method needs no `end`, but `def helper = begin`, `= if ...`,
// or a trailing `do` block each open a scope whose `end` must
// balance here rather than close the enclosing cask. Nested
// block expressions inside the body (`= if true then begin`)
// each open their own scope too. Brace scopes are not counted:
// ruby_block_depth_delta already nets the whole segment's
// braces. A same-line closing `end` is likewise already netted
// by the caller.
@(private)
ruby_endless_expr_delta :: proc(expr: string) -> int {
	s := strings.trim_space(expr)
	if len(s) == 0 {
		return 0
	}
	opener_keywords := []string{"class", "module", "def", "if", "unless", "case", "begin", "while", "until", "for"}
	for kw in opener_keywords {
		if s == kw || strings.has_prefix(s, fmt.tprintf("%s ", kw)) ||
		   strings.has_prefix(s, fmt.tprintf("%s\t", kw)) ||
		   strings.has_prefix(s, fmt.tprintf("%s(", kw)) ||
		   (kw == "class" && strings.has_prefix(s, "class<<")) ||
		   ((kw == "class" || kw == "module") &&
		    strings.has_prefix(s, fmt.tprintf("%s::", kw))) {
			if kw == "def" {
				if prefix, inner, endless := ruby_def_endless_parts(s); endless {
					return ruby_nested_expr_opener_count(prefix) +
						ruby_nested_do_delta(prefix, kw) +
						ruby_endless_expr_delta(inner)
				}
			}
			return 1 + ruby_nested_expr_opener_count(s) + ruby_nested_do_delta(s, kw)
		}
	}
	assigned_keywords := []string{"if", "unless", "case", "begin", "while", "until", "for"}
	for kw in assigned_keywords {
		if ruby_assigned_opener(s, kw) {
			// The nested count includes the assigned opener
			// itself and any further nested expressions.
			return max(1, ruby_nested_expr_opener_count(s)) + ruby_nested_do_delta(s, kw)
		}
	}
	if is_ruby_block_opener(s) {
		// The `do` is not always a primary scope of its own:
		// `when 1 then while false do` opens only the loop,
		// its separator `do` adding nothing, while
		// `items.each do while false do` opens the block and
		// the loop. Count nested keyword scopes plus genuine
		// `do` blocks, as ruby_nested_do_delta associates them.
		return ruby_nested_expr_opener_count(s) + ruby_nested_do_delta(s, "")
	}
	return ruby_nested_expr_opener_count(s)
}

// ruby_end_closer_count returns how many closing `end` tokens a
// masked segment carries, wherever they sit: `value = (begin 1
// end)` closes its begin before the parenthesis, and counting
// only leading/trailing closers left that scope open, so the
// enclosing helper's `end` was spent on it and exclusion stayed
// active past the helper. `end` as part of a longer identifier
// (`ending`), a predicate/bang method (`end?`), a symbol or label
// (`:end`, `end: 1`), a method call (`range.end`), a variable
// (`@end`), or a method name after `def` closes nothing. A
// postfix keyword after a closer (`end while false`) is not an
// opener either; the nested-opener scan already leaves it
// uncounted, since its preceding word is `end`.
@(private)
ruby_end_closer_count :: proc(s: string) -> int {
	s := ruby_blank_method_names(s)
	count := 0
	i := 0
	for i < len(s) {
		if !is_ident_start(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			i += 1 // predicate/bang method name, not the keyword
		}
		if s[start:i] != "end" {
			continue
		}
		// A keyword glued to a heredoc opener (`<<end`, `<<~end`,
		// `<<-end`) is the terminator name, not a closer; a spaced
		// shovel cannot take the `end` keyword as an operand.
		if (start >= 2 && s[start - 2:start] == "<<") ||
		   (start >= 3 && (s[start - 3:start] == "<<~" || s[start - 3:start] == "<<-")) {
			continue
		}
		if ruby_receiver_dot_before(s, start) {
			continue // `obj. end` is a method call, not a closer
		}
		if start > 0 {
			switch s[start - 1] {
			case ':', '@', '$':
				continue // symbol or variable
			}
			// `def end` names a method; it closes nothing.
			j := start - 1
			for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
				j -= 1
			}
			k := j
			for k >= 0 && (is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
				k -= 1
			}
			if j >= 0 && s[k + 1:j + 1] == "def" {
				continue
			}
		}
		if i < len(s) && s[i] == ':' && !(i + 1 < len(s) && s[i + 1] == ':') {
			continue // label (`end: 1`), not a closer
		}
		if i < len(s) && s[i] == '=' && !(i + 1 < len(s) && (s[i + 1] == '=' || s[i + 1] == '>')) {
			continue // setter name (`def end=(v)`), not a closer or `end=>` hash rocket
		}
		count += 1
	}
	return count
}

// ruby_unqualified_def_start returns the start of the first
// `def` token in masked segment s that is a definition keyword
// in non-anchored position (`private def foo`, `result = def
// foo`), or -1. A receiver-qualified `obj. def value` (or
// `obj.def value`, `@def`, `:def`) is a method call or symbol,
// never a definition, and must not open a scope. Whitespace is
// required on both sides, as before: an anchored `def` is the
// caller's primary opener, and `def(` names no method.
@(private)
ruby_unqualified_def_start :: proc(s: string) -> int {
	i := 0
	for i < len(s) {
		if !is_ident_start(s[i]) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		if s[start:i] != "def" {
			continue
		}
		if start == 0 || (s[start - 1] != ' ' && s[start - 1] != '\t') {
			continue
		}
		if i >= len(s) || (s[i] != ' ' && s[i] != '\t') {
			continue
		}
		if ruby_word_qualified_before(s, start) {
			continue
		}
		return start
	}
	return -1
}

// ruby_block_depth_delta returns the net block-scope change of one
// masked (literals blanked, comment stripped) logical line: anchored
// class/module/def/if/unless/case/begin/while/until/for and `do`
// blocks open, `end` closes, and net `{`/`}` covers brace blocks.
// Nested block expressions on the same segment (`def
// helper(value = begin`, `if true then begin`) each open their
// own scope before the segment is left. Modifier conditionals
// (`x if y`) are not anchored and do not open. Semicolon-separated
// segments are judged independently so one-line `def foo; end`
// nets to zero.
@(private)
ruby_block_depth_delta :: proc(masked: string) -> int {
	delta := 0
	for seg in strings.split(masked, ";", context.temp_allocator) {
		s := strings.trim_space(seg)
		if len(s) == 0 {
			continue
		}
		for i in 0 ..< len(s) {
			if s[i] == '{' {
				delta += 1
			} else if s[i] == '}' {
				delta -= 1
			}
		}
		// Every closing `end` token in the segment counts,
		// wherever it sits (`end end`, `begin end end`,
		// `value = (begin 1 end)`): the opener logic below
		// counts the segment's openers on the same text, so
		// same-segment pairs net out and only unmatched
		// closers move the depth. A postfix keyword after a
		// closer (`end while false`) opens nothing (see
		// ruby_end_closer_count), while a block expression in
		// its condition (`end while begin`) still counts
		// through the nested-opener scan below.
		delta -= ruby_end_closer_count(s)
		opener_keywords := []string{"class", "module", "def", "if", "unless", "case", "begin", "while", "until", "for"}
		anchored := ""
		for kw in opener_keywords {
			// `class<<self` is a compact singleton-class opener:
			// ruby_line_opens_helper_scope already treats it as a
			// helper scope, so depth must count it or its `end`
			// closes the enclosing cask early. Likewise
			// `class::Helper` / `module::Helper`, the compact
			// top-level-constant forms of `class ::Helper`.
			if s == kw || strings.has_prefix(s, fmt.tprintf("%s ", kw)) ||
			   strings.has_prefix(s, fmt.tprintf("%s\t", kw)) ||
			   strings.has_prefix(s, fmt.tprintf("%s(", kw)) ||
			   (kw == "class" && strings.has_prefix(s, "class<<")) ||
			   ((kw == "class" || kw == "module") &&
			    strings.has_prefix(s, fmt.tprintf("%s::", kw))) {
				anchored = kw
				break
			}
		}
		if len(anchored) > 0 {
			if anchored == "def" {
				if prefix, expr, endless := ruby_def_endless_parts(s); endless {
					// No method-closing `end`, but blocks
					// in a parameter default and inside
					// the body expression (`def helper =
					// begin`) still open scopes their
					// `end` must balance.
					delta += ruby_nested_expr_opener_count(prefix) +
						ruby_nested_do_delta(prefix, anchored) +
						ruby_endless_expr_delta(expr)
				} else {
					// The definition plus any nested
					// block expression in a parameter
					// default (`def helper(value =
					// begin` needs two `end`s).
					delta += 1 + ruby_nested_expr_opener_count(s) +
						ruby_nested_do_delta(s, anchored)
				}
			} else {
				delta += 1 + ruby_nested_expr_opener_count(s) +
					ruby_nested_do_delta(s, anchored)
			}
			continue
		}
		if def_start := ruby_unqualified_def_start(s); def_start >= 0 {
			// `private def foo` and friends. The def is the
			// primary opener here, so the nested scan must
			// not count it again when it sits in expression
			// position (`result = def foo`). A receiver-
			// qualified `obj. def value` is a method call,
			// not a definition: counting it left exclusion
			// active past the helper's `end` and discarded
			// the following sha256.
			if prefix, expr, endless := ruby_def_endless_parts(s); endless {
				delta += ruby_nested_expr_opener_count_excluding(prefix, def_start) +
					ruby_nested_do_delta(prefix, "def") +
					ruby_endless_expr_delta(expr)
			} else {
				delta += 1 + ruby_nested_expr_opener_count_excluding(s, def_start) +
					ruby_nested_do_delta(s, "def")
			}
			continue
		}
		// Assigned/parenthesized block expressions
		// (`result = begin ... end`, `result = while false
		// ... end`) open a block whose `end` must not close
		// the enclosing cask. The keyword must follow '=' or
		// '(' directly (modulo spaces) as a whole word, so a
		// postfix condition (`result = compute while false`)
		// and a longer identifier (`result = beginning`) do
		// not count.
		opened := false
		assigned_keywords := []string{"if", "unless", "case", "begin", "while", "until", "for"}
		for kw in assigned_keywords {
			if ruby_assigned_opener(s, kw) {
				// The nested count includes the assigned
				// opener itself and any further nested
				// block expressions (`result = if true
				// then begin` opens two scopes).
				delta += max(1, ruby_nested_expr_opener_count(s)) +
					ruby_nested_do_delta(s, kw)
				opened = true
				break
			}
		}
		if opened {
			continue
		}
		if is_ruby_block_opener(s) {
			// As in ruby_endless_expr_delta: the `do` may be
			// only a nested loop's separator (`when 1 then
			// while false do` opens just the loop), so count
			// nested keyword scopes plus genuine `do` blocks
			// rather than assuming a primary `do` scope.
			delta += ruby_nested_expr_opener_count(s) +
				ruby_nested_do_delta(s, "")
		} else {
			// A block expression with no anchored, assigned,
			// or `do` primary (`when 1 then begin`,
			// `return begin`, `end, begin` after the closer
			// above) still opens its scope.
			delta += ruby_nested_expr_opener_count(s)
		}
	}
	return delta
}

// Ruby_Logical_Depth carries a backslash-continued statement's
// masked prefix across physical lines so scope depth is judged on
// the logical statement: `value = "x" \` continued by `if true`
// is a postfix conditional opening nothing, where the physical
// `if true` line alone reads as a conditional block whose depth
// never balances and swallows what follows the enclosing scope.
// Each physical line contributes only the change in the joined
// statement's delta, so openers already counted on an earlier
// physical line are not counted again when the joined judgement
// revises them.
@(private)
Ruby_Logical_Depth :: struct {
	prefix:  string, // masked joined statement so far, continuation stripped
	applied: int, // delta already contributed by earlier physical lines
	pending: bool,
}

@(private)
ruby_logical_depth_delta :: proc(state: ^Ruby_Logical_Depth, masked: string) -> int {
	joined := masked
	if state.pending {
		joined = fmt.tprintf("%s %s", state.prefix, masked)
	}
	total := ruby_block_depth_delta(joined)
	increment := total - state.applied
	if strings.has_suffix(masked, "\\") {
		state.prefix = strings.trim_space(joined[:len(joined) - 1])
		state.applied = total
		state.pending = true
	} else {
		state^ = {}
	}
	return increment
}

// write_outer_local_bindings emits one synthetic assignment line
// binding the locals that were in scope outside the cask header,
// so later scans of the filtered cask source judge `%`/`<<` by
// the same locals Ruby had (`total %q+1` is modulo when total and
// q are outer locals, an unterminated percent literal without
// them, swallowing the checksum). The bindings ride inside an
// array assignment under a name no directive extractor matches,
// so a local named `arch`/`url`/`sha256` cannot shadow the real
// directive, and no outside-cask directive is carried over.
@(private)
write_outer_local_bindings :: proc(builder: ^strings.Builder, locals: []string) {
	wrote := false
	for name, i in locals {
		if !is_valid_identifier(name) || ruby_is_keyword(name) {
			continue
		}
		duplicate := false
		for earlier in locals[:i] {
			if earlier == name {
				duplicate = true
				break
			}
		}
		if duplicate {
			continue
		}
		if !wrote {
			strings.write_string(builder, "__ubrew_outer_locals__=[")
			wrote = true
		} else {
			strings.write_byte(builder, ',')
		}
		strings.write_string(builder, name)
		strings.write_string(builder, "=nil")
	}
	if wrote {
		strings.write_string(builder, "]\n")
	}
}

// Ruby_Comment_Scan_State is the resumable equivalent of
// find_unquoted_comment_index: feeding it the bytes of a logical
// line in order reports the first unquoted '#' exactly where that
// whole-line scan would, but the state can be carried across the
// physical lines of a backslash continuation (and restored to an
// earlier position, see Ruby_Comment_Snapshot) instead of rescanning
// the accumulated prefix for every continuation, which made joining
// a long continued statement quadratic. Quote, percent-literal, and
// regexp-literal contents are tracked with the same rules as
// percent_literal_end/regexp_literal_end, including the lookbehind
// that decides whether '%' or '/' opens a literal at all: the
// previous non-space byte and, when it ends an identifier/number,
// that word (kept whole so it can be checked against the known
// locals: a '%' after a local is modulo, not a literal opener).
// A '%' whose delimiter has not
// been seen yet is Percent_Pending: the next byte decides, which
// matters when a continuation backslash is stripped right after
// '%' or '%q' and the joining space becomes the would-be delimiter
// (not a literal opener). Likewise a '#' inside a regexp is held
// pending until the next byte shows whether it opens #{...}
// interpolation, and a '?' that may open a character literal
// (`?/`, `?#`, `?'`, `?\u{...}`) is Char_Pending until the next
// byte decides, mirroring ruby_char_literal_end: without it the
// literal's delimiter byte would open regexp/quote/percent state
// (or a comment) the whole-line scan never enters. The zero value
// is the state at a line start.
@(private)
Ruby_Comment_Scan_Kind :: enum {
	Normal,
	Quote,
	Percent,
	Percent_Pending,
	Regexp,
	Char_Pending, // '?' seen where a character literal may open
	Char_Escape, // '?\' (or a control/meta prefix's '\') seen
	Char_Escape_Prefix, // '?\C'/'?\M'/'?\c' seen, '-' would make it a prefix
	Char_Prefix_Body, // control/meta prefix dash seen, final byte next
	Char_Unicode_Pending, // '?\u' seen, '{' or hex digits next
	Char_Unicode_Brace, // '?\u{' seen, consuming through '}'
	Char_Hex, // consuming bounded hex digits ('\xHH', '\uHHHH')
	Char_Octal, // consuming bounded octal digits ('\ooo')
	Global_Pending, // '$' seen, the deciding byte is next
	Global_Name, // consuming a $name global's identifier bytes
	Global_Nth, // consuming a $1.. nth-reference's digits
	Global_Dash_Pending, // '$-' seen, an option byte would complete $-x
}

@(private)
Ruby_Comment_Scan_State :: struct {
	kind:                   Ruby_Comment_Scan_Kind,
	quote:                  byte, // Quote: the opening quote byte
	escaped:                bool, // Quote/Percent/Regexp: previous byte was '\'
	percent_open:           byte,
	percent_close:          byte,
	percent_depth:          int,
	percent_pending_letter: bool, // Percent_Pending: '%q' seen, delimiter next
	percent_pending_prev:   byte, // prev_nonspace before the pending '%'
	percent_pending_literal: bool, // pending '%' followed a completed literal
	percent_pending_local:   bool, // pending '%' followed a known local (modulo)
	regexp_in_class:        bool,
	regexp_class_first:     bool,
	regexp_pending_hash:    bool, // '#' seen in Regexp, '{' would open interpolation
	pending_hash:           bool, // '#' seen in Quote/Percent, '{' would open interpolation
	pending_hash_dollar:    bool, // '#$' seen in Quote/Percent/Regexp
	pending_hash_dash:      bool, // '#$-' seen in Quote/Percent/Regexp
	percent_letter:         byte, // Percent: type letter, 0 for the bare form
	// stack: interpolation nesting inside the current literal
	// (see Ruby_Interp_Frame). While it is non-empty its top
	// frame governs scanning, so a nested string inside #{...}
	// ("#{helper("#")}") cannot close the outer literal or
	// expose its '#' as a comment.
	stack:                  [32]Ruby_Interp_Frame,
	stack_count:            int,
	char_remaining:         int,  // Char_Hex/Char_Octal: digits still allowed
	char_lowercase_c:       bool, // Char_Escape_Prefix: lowercase \c (no dash required)
	regexp_command_pending: bool, // Regexp opened as a command argument; next byte decides
	prev_nonspace:          byte, // last non-space/tab byte, 0 at line start
	prev_word_len:          int,  // word ending at prev_nonspace, capped past the buffer
	prev_word:              [128]byte,
	prev_word_before:       byte, // prev_nonspace before prev_word started
	prev_word_before_2:     byte, // prev_nonspace before prev_word_before
	prev_nonspace_2:        byte, // nonspace byte before prev_nonspace
	// locals/history: locals in scope at the logical line's start
	// (seeded by the caller from the tracker) and the bytes fed so
	// far, so a '%' after a local assigned earlier in the logical
	// line (`total = 10; unused = total %q+1 # note`) is modulo
	// and the '#' still starts the comment, exactly as
	// percent_literal_end judges it. Snapshot restore truncates
	// history with the state.
	locals:                 []string,
	history:                [dynamic]byte,
	last_byte:              byte,
	last_byte_2:            byte, // byte before last_byte (bang-method check)
	// prev_literal_operand: the previous non-space token is a
	// completed literal (regexp/character/quote/percent), so a
	// following '/' is division, '%' modulo, and '?' ternary,
	// even when the literal's closing delimiter ('/' in
	// `/a/ / 2` or `?/ / 2`) reads as an opener context to the
	// prev_nonspace lookbehind alone.
	prev_literal_operand:   bool,
}

// Ruby_Comment_Snapshot is the scan state just after the byte at
// pos in the assembled logical line. Only positions that a
// continuation truncation can land on are recorded: truncation
// removes a trailing backslash and the whitespace before it, so it
// lands after the last non-whitespace byte before that backslash,
// and repeated truncations (comment-only continuation lines)
// walk back only over the trailing whitespace/backslash
// run. The snapshot stack therefore holds the state after the last
// ordinary byte plus one entry per backslash in the trailing run;
// any other byte resets it, since truncation can never cross such
// a byte.
@(private)
Ruby_Comment_Snapshot :: struct {
	pos:   int,
	state: Ruby_Comment_Scan_State,
}

@(private)
ruby_comment_snapshot_record :: proc(stack: ^[dynamic]Ruby_Comment_Snapshot, pos: int, c: byte, state: Ruby_Comment_Scan_State) {
	switch c {
	case ' ', '\t', '\r', '\v', '\f':
		return // whitespace: the trailing run, and its snapshots, continue
	}
	if c != '\\' {
		clear(stack)
	}
	append(stack, Ruby_Comment_Snapshot{pos = pos, state = state})
}

@(private)
ruby_comment_word_is_receiver :: proc(state: ^Ruby_Comment_Scan_State) -> bool {
	return state.prev_word_before == '.' || (state.prev_word_before == ':' && state.prev_word_before_2 == ':')
}

@(private)
ruby_comment_word_is_sigil :: proc(state: ^Ruby_Comment_Scan_State) -> bool {
	return state.prev_word_before == '@' || state.prev_word_before == '$'
}

// ruby_comment_scan_regexp_opener reports whether a '/' at the
// current scan position opens a regexp literal, mirroring
// regexp_literal_end's lookbehind: after an operand end it is
// division, after an expression keyword it is a regexp.
@(private)
ruby_comment_scan_regexp_opener :: proc(state: ^Ruby_Comment_Scan_State) -> bool {
	prev := state.prev_nonspace
	if prev == 0 {
		return true
	}
	if is_ident_start(prev) || (prev >= '0' && prev <= '9') {
		if ruby_comment_word_is_sigil(state) {
			return false // @next / 2, $next / 2 are completed sigil operands
		}
		word := string(state.prev_word[:min(state.prev_word_len, len(state.prev_word))])
		is_receiver := ruby_comment_word_is_receiver(state)
		if !is_receiver {
			switch word {
			case "return", "yield", "super", "break", "next",
			     "if", "elsif", "unless", "while", "until",
			     "when", "case", "and", "or", "not":
				return state.prev_word_len <= 6
			}
		}
		// Command-style method call (`puts /{/`): a lowercase
		// method name that is not a known local, separated
		// from the slash by whitespace. The byte after the
		// slash decides (regexp_command_pending): whitespace
		// or '=' there makes it division after all.
		if state.prev_word_len == 0 || state.prev_word_len > len(state.prev_word) {
			return false
		}
		if !(state.last_byte == ' ' || state.last_byte == '\t') {
			return false
		}
		if word[0] < 'a' || word[0] > 'z' || (!is_receiver && ruby_is_keyword(word)) {
			return false
		}
		if is_receiver {
			return true // receiver-qualified method name
		}
		return !ruby_comment_percent_local_operand(state)
	}
	switch prev {
	case ')', ']', '}', '"', '\'', '`', '.':
		return false
	}
	return true
}

// ruby_comment_percent_local_operand reports whether the word
// before a '%' at the current scan position is a known local
// variable, making the '%' modulo rather than a literal opener:
// in the seeded locals, or assigned earlier in the logical line
// (the history prefix before the operand).
@(private)
ruby_comment_percent_local_operand :: proc(state: ^Ruby_Comment_Scan_State) -> bool {
	if state.prev_word_len == 0 || state.prev_word_len > len(state.prev_word) {
		return false
	}
	name := string(state.prev_word[:state.prev_word_len])
	if name[0] >= 'A' && name[0] <= 'Z' {
		return false
	}
	switch state.prev_word_before {
	case '@', '$':
		return true // @total %q+1 is modulo, as in percent_literal_end
	case '.', ':':
		return false
	}
	if ruby_is_keyword(name) {
		return false
	}
	if ruby_locals_contains(state.locals, name) {
		return true
	}
	// History prefix before the operand word (skipping the spaces
	// between it and the '%').
	end := len(state.history)
	for end > 0 && (state.history[end - 1] == ' ' || state.history[end - 1] == '\t') {
		end -= 1
	}
	end -= len(name)
	if end < 0 {
		return false
	}
	return ruby_prefix_has_local(string(state.history[:end]), name, state.locals)
}

// ruby_comment_stack_scan_byte feeds one byte to the top
// interpolation frame of the comment scanner, returning whether
// the byte must be reprocessed by the frame below (a rejected
// percent/character-literal opener leaves its deciding byte as
// ordinary interpolation code) and whether this byte completed a
// nested literal. Frame kinds mirror the top-level kinds: 'i'
// interpolation code, 'q'/'p'/'r' nested literals, 'P'
// percent-pending, 'c'/'e'/'C'/'B'/'u'/'U'/'h'/'o' character
// literal substates, and 'g'/'G'/'N'/'D' global-variable
// substates (pending/name/nth-reference/dash-pending).
@(private)
ruby_comment_stack_scan_byte :: proc(
	state: ^Ruby_Comment_Scan_State,
	c: byte,
) -> (reprocess, literal_completed: bool) {
	is_hex := proc(c: byte) -> bool {
		return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
	}
	f := &state.stack[state.stack_count - 1]
	if f.pending_hash {
		f.pending_hash = false
		if c == '{' {
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame{kind = 'i', depth = 1},
			)
			return false, false
		}
		// Not interpolation: scan c as frame content below.
	}
	switch f.kind {
	case 'i':
		switch {
		case c == '"' || c == '\'' || c == '`':
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame {
					kind = 'q',
					open = c,
					close = c,
					depth = 1,
					interpolating = c != '\'',
				},
			)
		case c == '$':
			// A global token may start here; its deciding
			// byte ($/, $", $?) is consumed by the 'g'
			// substate, never as a literal opener.
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame{kind = 'g'},
			)
		case c == '%':
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame {
					kind = 'P',
					prev_nonspace = state.prev_nonspace,
					prev_literal = state.prev_literal_operand,
					pending_local = ruby_comment_percent_local_operand(state),
				},
			)
		case c == '/':
			if !state.prev_literal_operand && ruby_comment_scan_regexp_opener(state) {
				command_pending := false
				if is_ident_start(state.prev_nonspace) {
					if ruby_comment_word_is_receiver(state) {
						command_pending = true
					} else {
						switch string(state.prev_word[:min(state.prev_word_len, len(state.prev_word))]) {
						case "return", "yield", "super", "break", "next",
						     "if", "elsif", "unless", "while", "until",
						     "when", "case", "and", "or", "not":
						case:
							command_pending = true
						}
					}
				}
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame {
						kind = 'r',
						open = '/',
						close = '/',
						depth = 1,
						interpolating = true,
						pending_letter = command_pending,
					},
				)
			}
		case c == '?':
			// Character literal may open here, judged as in
			// Normal state: glued to an operand end the '?'
			// is a ternary/predicate suffix.
			prev := state.last_byte
			operand_end := is_ident_start(prev) || (prev >= '0' && prev <= '9') ||
				prev == ')' || prev == ']' || prev == '}' ||
				prev == '"' || prev == '\'' || prev == '`' || prev == '?'
			bang_method := prev == '!' &&
				(is_ident_start(state.last_byte_2) ||
				 (state.last_byte_2 >= '0' && state.last_byte_2 <= '9') ||
				 state.last_byte_2 == '?' || state.last_byte_2 == '!')
			if !operand_end && !bang_method && !state.prev_literal_operand {
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame{kind = 'c'},
				)
			}
		case c == '{':
			f.depth += 1
		case c == '}':
			f.depth -= 1
			if f.depth <= 0 {
				state.stack_count -= 1
			}
		}
	case 'q', 'p', 'r':
		if f.kind == 'r' && f.pending_letter {
			f.pending_letter = false
			if c == ' ' || c == '\t' || c == '=' {
				// Division after all (`a / b` in
				// interpolation); c is ordinary code.
				state.stack_count -= 1
				return true, false
			}
		}
		if f.escaped {
			f.escaped = false
			f.class_first = false
			return false, false
		}
		if c == '\\' {
			f.escaped = true
			f.class_first = false
			return false, false
		}
		if f.interpolating && c == '#' {
			f.pending_hash = true
			f.class_first = false
			return false, false
		}
		if f.kind == 'r' {
			if f.in_class {
				if c == ']' && !f.class_first {
					f.in_class = false
				} else if !(f.class_first && c == '^') {
					f.class_first = false
				}
				return false, false
			}
			if c == '[' {
				f.in_class = true
				f.class_first = true
				return false, false
			}
			if c == '/' {
				state.stack_count -= 1
				return false, true
			}
			return false, false
		}
		if f.kind == 'p' && f.close != f.open && c == f.open {
			f.depth += 1
			return false, false
		}
		if c == f.close {
			f.depth -= 1
			if f.depth <= 0 {
				state.stack_count -= 1
				return false, true
			}
		}
	case 'P':
		letter := false
		switch c {
		case 'q', 'Q', 'w', 'W', 'i', 'I', 'r', 's', 'x':
			letter = true
		}
		if letter && !f.pending_letter {
			f.pending_letter = true
			f.letter = c
			return false, false
		}
		// c is the delimiter candidate, judged as in
		// percent_literal_end. A rejected '%' leaves c to be
		// scanned as ordinary interpolation code.
		open := c
		close := open
		paired := true
		switch open {
		case '(':
			close = ')'
		case '[':
			close = ']'
		case '{':
			close = '}'
		case '<':
			close = '>'
		case:
			paired = false
		}
		invalid_open := (open >= 'a' && open <= 'z') ||
			(open >= 'A' && open <= 'Z') ||
			(open >= '0' && open <= '9') || open == ' ' || open == '\t' || open == '_'
		prev := f.prev_nonspace
		operand_end := (prev >= '0' && prev <= '9') ||
			prev == '"' || prev == '\'' || prev == '`' ||
			prev == ')' || prev == ']' || prev == '}' ||
			f.prev_literal || f.pending_local
		if !invalid_open && (paired || f.pending_letter) && !operand_end {
			letter_byte := f.letter if f.pending_letter else byte(0)
			f.kind = 'p'
			f.open = open
			f.close = close
			f.depth = 1
			f.interpolating = ruby_percent_interpolating(letter_byte)
			f.pending_letter = false
			return false, false
		}
		state.stack_count -= 1
		return true, false
	case 'g':
		// The byte after '$' decides the global form,
		// mirroring ruby_global_var_end. A '$' that starts
		// no global leaves c as ordinary interpolation code.
		switch {
		case is_ident_start(c):
			f.kind = 'G'
		case c >= '1' && c <= '9':
			f.kind = 'N'
		case c == '-':
			f.kind = 'D'
		case ruby_is_global_punct(c):
			state.stack_count -= 1
			return false, true
		case:
			state.stack_count -= 1
			return true, false
		}
	case 'G', 'N':
		if (f.kind == 'G' && is_ident_start(c)) ||
		   (c >= '0' && c <= '9') {
			// Still inside the global token.
		} else {
			state.stack_count -= 1
			state.prev_literal_operand = true
			return true, false
		}
	case 'D':
		if is_ident_start(c) || (c >= '0' && c <= '9') {
			state.stack_count -= 1
			return false, true // $-x complete
		}
		// '$-' was no global: '-' was an operator and c is
		// ordinary interpolation code.
		state.stack_count -= 1
		return true, false
	case 'c':
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
		   is_ident_start(c) || (c >= '0' && c <= '9') {
			state.stack_count -= 1
			return true, false
		} else if c == '\\' {
			f.kind = 'e'
		} else {
			state.stack_count -= 1
			return false, true
		}
	case 'e':
		switch {
		case c == 'C' || c == 'M' || c == 'c':
			f.kind = 'C'
			f.char_lowercase_c = c == 'c'
		case c == 'u':
			f.kind = 'u'
		case c == 'x':
			f.kind = 'h'
			f.char_remaining = 2
		case c >= '0' && c <= '7':
			f.kind = 'o'
			f.char_remaining = 2
		case:
			state.stack_count -= 1
			return false, true
		}
	case 'C':
		if f.char_lowercase_c && c != '-' {
			// `?\c{`: lowercase \c needs no dash; c is the
			// literal body, judged as an escape body.
			f.char_lowercase_c = false
			f.kind = 'e'
			return true, false
		}
		if c == '-' {
			f.char_lowercase_c = false
			f.kind = 'B'
		} else {
			state.stack_count -= 1
			state.prev_literal_operand = true
			return true, false
		}
	case 'B':
		if c == '\\' {
			f.kind = 'e'
		} else {
			f.kind = 'e'
			return true, false
		}
	case 'u':
		if c == '{' {
			f.kind = 'U'
		} else if is_hex(c) {
			f.kind = 'h'
			f.char_remaining = 3
		} else {
			state.stack_count -= 1
			state.prev_literal_operand = true
			return true, false
		}
	case 'U':
		if c == '}' {
			state.stack_count -= 1
			return false, true
		}
	case 'h':
		if is_hex(c) && f.char_remaining > 0 {
			f.char_remaining -= 1
			if f.char_remaining == 0 {
				state.stack_count -= 1
				return false, true
			}
		} else {
			state.stack_count -= 1
			state.prev_literal_operand = true
			return true, false
		}
	case 'o':
		if c >= '0' && c <= '7' && f.char_remaining > 0 {
			f.char_remaining -= 1
			if f.char_remaining == 0 {
				state.stack_count -= 1
				return false, true
			}
		} else {
			state.stack_count -= 1
			state.prev_literal_operand = true
			return true, false
		}
	}
	return false, false
}

// ruby_comment_scan_byte feeds one byte of a logical line to the
// comment scanner, returning true when the byte is the '#' that
// starts an unquoted comment (the byte itself is not consumed into
// the lookbehind, as it is not part of the code).
@(private)
ruby_comment_scan_byte :: proc(state: ^Ruby_Comment_Scan_State, c: byte) -> bool {
	is_hex := proc(c: byte) -> bool {
		return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
	}
	// literal_completed_at_byte: this byte was a literal's final
	// byte, so the next non-space byte follows a completed
	// operand (see prev_literal_operand).
	literal_completed_at_byte := false
	for {
		reprocess := false
		if state.stack_count > 0 &&
		   state.stack[state.stack_count - 1].kind == 'i' && c == '#' {
			// A '#' in interpolation code starts a comment
			// to the physical line ending, exactly as in
			// Normal state: the rest of the segment is
			// comment text, so its braces/quotes cannot
			// close the interpolation or the outer literal.
			return true
		}
		if state.stack_count > 0 {
			// Interpolation nesting governs this byte (see
			// ruby_comment_stack_scan_byte); the outer kind
			// resumes when the stack empties.
			completed: bool
			reprocess, completed = ruby_comment_stack_scan_byte(state, c)
			literal_completed_at_byte = literal_completed_at_byte || completed
			if !reprocess {
				break
			}
			continue
		}
		switch state.kind {
		case .Normal:
			if c == '#' {
				return true
			} else if c == '"' || c == '\'' ||
			          (c == '`' && !ruby_backtick_is_method_name(fmt.tprintf("%s`", string(state.history[:])), len(state.history))) {
				state.kind = .Quote
				state.quote = c
				state.escaped = false
				state.pending_hash = false
			} else if c == '%' {
				state.kind = .Percent_Pending
				state.percent_pending_letter = false
				state.percent_letter = 0
				state.percent_pending_prev = state.prev_nonspace
				state.percent_pending_literal = state.prev_literal_operand
				state.percent_pending_local = ruby_comment_percent_local_operand(state)
			} else if c == '/' && !state.prev_literal_operand &&
			   ruby_comment_scan_regexp_opener(state) {
				state.kind = .Regexp
				state.regexp_command_pending = false
				if is_ident_start(state.prev_nonspace) {
					if ruby_comment_word_is_receiver(state) {
						state.regexp_command_pending = true
					} else {
						switch string(state.prev_word[:min(state.prev_word_len, len(state.prev_word))]) {
						case "return", "yield", "super", "break", "next",
						     "if", "elsif", "unless", "while", "until",
						     "when", "case", "and", "or", "not":
						case:
							state.regexp_command_pending = true
						}
					}
				}
				state.escaped = false
				state.regexp_in_class = false
				state.regexp_class_first = false
				state.regexp_pending_hash = false
			} else if c == '$' {
				// A global token may start here; its deciding
				// byte ($/, $", $?) is consumed by the
				// Global_* substates, never as a literal
				// opener or comment.
				state.kind = .Global_Pending
			} else if c == '?' {
				// A character literal may open here, judged
				// by the immediately preceding byte as in
				// ruby_char_literal_end: glued to an operand
				// end the '?' is a ternary/predicate suffix,
				// and `foo!?{` is a bang method's block brace.
				prev := state.last_byte
				operand_end := is_ident_start(prev) || (prev >= '0' && prev <= '9') ||
					prev == ')' || prev == ']' || prev == '}' ||
					prev == '"' || prev == '\'' || prev == '`' || prev == '?'
				bang_method := prev == '!' &&
					(is_ident_start(state.last_byte_2) ||
					 (state.last_byte_2 >= '0' && state.last_byte_2 <= '9') ||
					 state.last_byte_2 == '?' || state.last_byte_2 == '!')
				if !operand_end && !bang_method && !state.prev_literal_operand {
					state.kind = .Char_Pending
				}
			}
		case .Char_Pending:
			if c == ' ' || c == '\t' || c == '\r' || c == '\n' ||
			   is_ident_start(c) || (c >= '0' && c <= '9') {
				// Ternary `?` or an alphanumeric branch:
				// ruby_char_literal_end leaves `?a` alone,
				// so c is ordinary code.
				state.kind = .Normal
				reprocess = true
			} else if c == '\\' {
				state.kind = .Char_Escape
			} else {
				state.kind = .Normal // single-byte literal consumed
				literal_completed_at_byte = true
			}
		case .Char_Escape:
			switch {
			case c == 'C' || c == 'M' || c == 'c':
				state.kind = .Char_Escape_Prefix
				state.char_lowercase_c = c == 'c'
			case c == 'u':
				state.kind = .Char_Unicode_Pending
			case c == 'x':
				state.kind = .Char_Hex
				state.char_remaining = 2
			case c >= '0' && c <= '7':
				state.kind = .Char_Octal
				state.char_remaining = 2
			case:
				state.kind = .Normal // single escaped byte consumed
				literal_completed_at_byte = true
			}
		case .Char_Escape_Prefix:
			if state.char_lowercase_c && c != '-' {
				// `?\c{`: lowercase \c needs no dash; c is
				// the literal body.
				state.char_lowercase_c = false
				state.kind = .Char_Escape
				reprocess = true
			} else if c == '-' {
				state.char_lowercase_c = false
				state.kind = .Char_Prefix_Body
			} else {
				// `?\C` alone was the whole literal; c is code.
				state.kind = .Normal
				state.prev_literal_operand = true
				reprocess = true
			}
		case .Char_Prefix_Body:
			if c == '\\' {
				state.kind = .Char_Escape
			} else {
				// Final byte, judged as an escape body
				// (`?\C-a`, `?\C-M-a`, `?\c-a`), as
				// ruby_char_literal_end's prefix loop does.
				state.kind = .Char_Escape
				reprocess = true
			}
		case .Char_Unicode_Pending:
			if c == '{' {
				state.kind = .Char_Unicode_Brace
			} else if is_hex(c) {
				state.kind = .Char_Hex
				state.char_remaining = 3
			} else {
				state.kind = .Normal
				state.prev_literal_operand = true
				reprocess = true
			}
		case .Char_Unicode_Brace:
			if c == '}' {
				state.kind = .Normal
				literal_completed_at_byte = true
			}
		case .Char_Hex:
			if is_hex(c) && state.char_remaining > 0 {
				state.char_remaining -= 1
				if state.char_remaining == 0 {
					state.kind = .Normal
					literal_completed_at_byte = true
				}
			} else {
				state.kind = .Normal
				state.prev_literal_operand = true
				reprocess = true
			}
		case .Char_Octal:
			if c >= '0' && c <= '7' && state.char_remaining > 0 {
				state.char_remaining -= 1
				if state.char_remaining == 0 {
					state.kind = .Normal
					literal_completed_at_byte = true
				}
			} else {
				state.kind = .Normal
				state.prev_literal_operand = true
				reprocess = true
			}
		case .Global_Pending:
			// The byte after '$' decides the global form,
			// mirroring ruby_global_var_end. A '$' that starts
			// no global leaves c as ordinary code (a '#' is
			// still the comment, a '%' still a literal).
			switch {
			case is_ident_start(c):
				state.kind = .Global_Name
			case c >= '1' && c <= '9':
				state.kind = .Global_Nth
			case c == '-':
				state.kind = .Global_Dash_Pending
			case ruby_is_global_punct(c):
				state.kind = .Normal
				literal_completed_at_byte = true
			case:
				state.kind = .Normal
				reprocess = true
			}
		case .Global_Name, .Global_Nth:
			if (state.kind == .Global_Name && is_ident_start(c)) ||
			   (c >= '0' && c <= '9') {
				// Still inside the global token.
			} else {
				state.kind = .Normal
				state.prev_literal_operand = true
				reprocess = true
			}
		case .Global_Dash_Pending:
			if is_ident_start(c) || (c >= '0' && c <= '9') {
				state.kind = .Normal
				literal_completed_at_byte = true // $-x complete
			} else {
				// '$-' was no global: '-' was an operator
				// and c is ordinary code.
				state.kind = .Normal
				reprocess = true
			}
		case .Quote:
			if state.pending_hash_dash {
				state.pending_hash_dash = false
				if is_ident_start(c) {
					break
				}
			}
			if state.pending_hash_dollar {
				state.pending_hash_dollar = false
				if c == '-' {
					state.pending_hash_dash = true
					break
				}
				if ruby_is_global_punct(c) {
					break
				}
			}
			if state.pending_hash {
				state.pending_hash = false
				if c == '{' {
					_ = ruby_interp_stack_push(
						&state.stack,
						&state.stack_count,
						Ruby_Interp_Frame{kind = 'i', depth = 1},
					)
					break
				}
				if c == '$' {
					state.pending_hash_dollar = true
					break
				}
				// Not interpolation: scan c as content below.
			}
			if state.escaped {
				state.escaped = false
			} else if c == '\\' {
				state.escaped = true
			} else if c == '#' && state.quote != '\'' {
				state.pending_hash = true
			} else if c == state.quote {
				state.kind = .Normal
				literal_completed_at_byte = true
			}
		case .Percent:
			if state.pending_hash_dash {
				state.pending_hash_dash = false
				if is_ident_start(c) {
					break
				}
				if state.percent_close == '$' || state.percent_close == '-' {
					// `$-` did not form shorthand interpolation, so the saved
					// `$` or `-` closed the percent literal before c. Set
					// literal_completed_at_byte only for `-` (immediately before
					// c); for `$`, `-` acted as an operator before c.
					state.percent_depth -= 1
					if state.percent_depth <= 0 {
						state.kind = .Normal
						state.prev_literal_operand = state.percent_close == '-'
					}
					reprocess = true
					break
				}
			}
			if state.pending_hash_dollar {
				state.pending_hash_dollar = false
				if c == '-' {
					state.pending_hash_dash = true
					break
				}
				if ruby_is_global_punct(c) {
					break
				}
				if state.percent_close == '$' && !is_ident_start(c) && !(c >= '1' && c <= '9') {
					state.percent_depth -= 1
					if state.percent_depth <= 0 {
						state.kind = .Normal
						state.prev_literal_operand = true
					}
					reprocess = true
					break
				}
			}
			if state.pending_hash {
				state.pending_hash = false
				if c == '{' {
					_ = ruby_interp_stack_push(
						&state.stack,
						&state.stack_count,
						Ruby_Interp_Frame{kind = 'i', depth = 1},
					)
					break
				}
				if c == '$' {
					state.pending_hash_dollar = true
					break
				}
				// Not interpolation: scan c as content below.
			}
			if state.escaped {
				state.escaped = false
			} else if c == '\\' {
				state.escaped = true
			} else if c == '#' && ruby_percent_interpolating(state.percent_letter) {
				state.pending_hash = true
			} else if state.percent_close != state.percent_open && c == state.percent_open {
				state.percent_depth += 1
			} else if c == state.percent_close {
				state.percent_depth -= 1
				if state.percent_depth <= 0 {
					state.kind = .Normal
					literal_completed_at_byte = true
				}
			}
		case .Percent_Pending:
			letter := false
			switch c {
			case 'q', 'Q', 'w', 'W', 'i', 'I', 'r', 's', 'x':
				letter = true
			}
			if letter && !state.percent_pending_letter {
				state.percent_pending_letter = true
				state.percent_letter = c
			} else {
				// c is the delimiter candidate, judged as in
				// percent_literal_end: a non-alphanumeric,
				// non-space delimiter, paired for the bare
				// form, and not after an operand end (where
				// '%' is modulo/format). A rejected '%'
				// leaves c to be scanned as ordinary code:
				// it may open a quote or start the comment.
				open := c
				close := open
				paired := true
				switch open {
				case '(':
					close = ')'
				case '[':
					close = ']'
				case '{':
					close = '}'
				case '<':
					close = '>'
				case:
					paired = false
				}
				invalid_open := (open >= 'a' && open <= 'z') ||
					(open >= 'A' && open <= 'Z') ||
					(open >= '0' && open <= '9') ||
					open == ' ' || open == '\t' || open == '_'
				prev := state.percent_pending_prev
				operand_end := (prev >= '0' && prev <= '9') ||
					prev == '"' || prev == '\'' || prev == '`' ||
					prev == ')' || prev == ']' || prev == '}' ||
					state.percent_pending_literal || state.percent_pending_local
				if !invalid_open && (paired || state.percent_pending_letter) && !operand_end {
					state.kind = .Percent
					state.percent_open = open
					state.percent_close = close
					state.percent_depth = 1
					state.escaped = false
					state.percent_pending_letter = false
				} else {
					state.kind = .Normal
					state.percent_pending_letter = false
					reprocess = true
				}
			}
		case .Regexp:
			if state.regexp_command_pending {
				state.regexp_command_pending = false
				if c == ' ' || c == '\t' || c == '=' {
					// `a / b`: division, not a command
					// argument; c is ordinary code.
					state.kind = .Normal
					reprocess = true
					continue
				}
			}
			interp_open := false
			if state.pending_hash_dash {
				state.pending_hash_dash = false
				if is_ident_start(c) {
					interp_open = true
				}
			}
			if !interp_open && state.pending_hash_dollar {
				state.pending_hash_dollar = false
				if c == '-' {
					state.pending_hash_dash = true
					interp_open = true
				} else if ruby_is_global_punct(c) {
					interp_open = true
				}
			}
			if !interp_open && state.regexp_pending_hash {
				state.regexp_pending_hash = false
				if c == '{' {
					_ = ruby_interp_stack_push(
						&state.stack,
						&state.stack_count,
						Ruby_Interp_Frame{kind = 'i', depth = 1},
					)
					interp_open = true
				} else if !state.regexp_in_class && c == '$' {
					state.pending_hash_dollar = true
					interp_open = true
				}
				// Otherwise not interpolation: scan c as
				// regexp content below.
			}
			if interp_open {
				// '{' consumed as the interpolation opener.
			} else if state.escaped {
				state.escaped = false
				state.regexp_class_first = false
			} else if c == '\\' {
				state.escaped = true
				state.regexp_class_first = false
			} else if c == '#' {
				// Interpolation only if '{' follows; either
				// way the '#' is content, and as a class
				// member it would clear class_first.
				state.regexp_pending_hash = true
				state.regexp_class_first = false
			} else if state.regexp_in_class {
				if c == ']' && !state.regexp_class_first {
					state.regexp_in_class = false
				} else if !(state.regexp_class_first && c == '^') {
					state.regexp_class_first = false
				}
			} else if c == '[' {
				state.regexp_in_class = true
				state.regexp_class_first = true
			} else if c == '/' {
				// Trailing option letters need no state:
				// scanned as ordinary code they are inert
				// identifier bytes, exactly where
				// regexp_literal_end's skip would leave
				// the whole-line scan.
				state.kind = .Normal
				literal_completed_at_byte = true
			}
		}
		if !reprocess {
			break
		}
	}
	// Completed-literal context for the next byte: set when this
	// byte finished a literal, preserved across spaces/tabs in
	// Normal state, cleared by any other byte (an operator, a
	// keyword, a new literal's interior, regexp option letters).
	if literal_completed_at_byte {
		state.prev_literal_operand = true
	} else if (c == ' ' || c == '\t') &&
	   (state.kind == .Normal ||
	    (state.stack_count > 0 && state.stack[state.stack_count - 1].kind == 'i')) {
		// preserve prev_literal_operand across whitespace
	} else {
		state.prev_literal_operand = false
	}
	// Lookbehind for the next byte: spaces/tabs are skipped by the
	// literal-opener checks, so they leave prev_nonspace and its
	// word untouched (but break word adjacency via last_byte).
	if c == ' ' || c == '\t' {
		// prev_nonspace/prev_word unchanged
	} else if is_ident_start(c) || (c >= '0' && c <= '9') {
		if is_ident_start(state.last_byte) || (state.last_byte >= '0' && state.last_byte <= '9') {
			if state.prev_word_len < len(state.prev_word) {
				state.prev_word[state.prev_word_len] = c
			}
			if state.prev_word_len < len(state.prev_word) + 1 {
				state.prev_word_len += 1
			}
		} else {
			state.prev_word_before = state.prev_nonspace
			state.prev_word_before_2 = state.prev_nonspace_2
			state.prev_word[0] = c
			state.prev_word_len = 1
		}
		state.prev_nonspace_2 = state.prev_nonspace
		state.prev_nonspace = c
	} else {
		state.prev_nonspace_2 = state.prev_nonspace
		state.prev_nonspace = c
		state.prev_word_len = 0
	}
	state.last_byte_2 = state.last_byte
	state.last_byte = c
	if state.history == nil {
		state.history = make([dynamic]byte, 0, 64, context.temp_allocator)
	}
	append(&state.history, c)
	return false
}

// top_level_cask_token returns the token of the first cask header
// declared at Ruby top level, if any. Explicit backslash
// continuations and implicit continuations inside a parenthesized
// header's unmatched parentheses are joined before validating, so
//   cask "app" \
//     do
// and
//   cask(
//     "app"
//   ) do
// are the headers they are in Ruby. Headers inside heredocs, block
// comments, or percent literals do not count (noncode tracker), and
// neither does a header nested in a helper method/class/block:
// loading such a file declares no cask, so a root-level helper must
// not shadow the real Casks/<name>.rb. A header inside a top-level
// OS conditional (`if OS.linux? ... end`) does count: it executes
// when the file loads on the matching OS (see
// Ruby_Cask_Guard_Scopes). The token slices a temp-allocated
// logical line; clone it to keep it.
//
// Continuations are assembled incrementally: each physical line's
// code segment is comment-scanned once with the carried
// Ruby_Comment_Scan_State and appended to a builder, instead of
// rescanning and recopying the accumulated prefix per continuation.
// The semantics are the joined-line ones: a comment ends the code
// segment (so a backslash before a comment still continues, and a
// backslash inside a comment does not), a continuation whose next
// line is non-code ends the logical line with its trailing
// backslash kept, and stripping the continuation backslash also
// strips the whitespace before it, with the scan state restored to
// that truncated position before the next segment is scanned. The
// joining space itself is preserved where the joined line would
// carry it at an edge (an empty left side leaves a leading space,
// which the header parser rejects; an empty right segment leaves a
// trailing space, which ends the logical line instead of
// continuing it), tracked as flags rather than builder bytes so
// snapshot positions stay in builder coordinates.
top_level_cask_token :: proc(src: string) -> (string, bool) {
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	guard_scopes: Ruby_Cask_Guard_Scopes
	i := 0
	builder := strings.builder_make(context.temp_allocator)
	snapshots := make([dynamic]Ruby_Comment_Snapshot, 0, 8, context.temp_allocator)
	for i < len(lines) {
		line := lines[i]
		i += 1
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		strings.builder_reset(&builder)
		clear(&snapshots)
		append(&snapshots, Ruby_Comment_Snapshot{pos = 0})
		state: Ruby_Comment_Scan_State
		state.locals = noncode.line_locals
		segment := strings.trim_space(code_line)
		joined := false
		leading_space := false
		trailing_space := false
		for {
			prefix_len := strings.builder_len(builder)
			// Scan the joining space and this segment once,
			// stopping at an unquoted comment. Segment bytes
			// before the comment are the code segment; the
			// comment and anything after it never join.
			comment_idx := -1
			if prefix_len > 0 {
				_ = ruby_comment_scan_byte(&state, ' ')
			}
			for idx in 0 ..< len(segment) {
				c := segment[idx]
				if ruby_comment_scan_byte(&state, c) {
					comment_idx = idx
					break
				}
				pos := idx + 1
				if prefix_len > 0 {
					pos = prefix_len + 1 + idx + 1
				}
				ruby_comment_snapshot_record(&snapshots, pos, c, state)
			}
			code_part := segment
			if comment_idx >= 0 {
				code_part = strings.trim_space(segment[:comment_idx])
			}
			if len(code_part) > 0 {
				if prefix_len > 0 {
					strings.write_string(&builder, " ")
				}
				strings.write_string(&builder, code_part)
			}
			leading_space = joined && prefix_len == 0 && len(code_part) > 0 && comment_idx < 0
			trailing_space = joined && len(code_part) == 0 && comment_idx < 0
			logical := strings.to_string(builder)
			backslash_cont := !trailing_space && strings.has_suffix(logical, "\\")
			// A parenthesized header with unmatched parens
			// continues implicitly, blank and comment-only
			// lines included, until the parens balance and
			// the assembled header can be validated.
			header_parens := ruby_cask_header_paren_depth(logical, state.locals)
			if i >= len(lines) || (!backslash_cont && header_parens <= 0) {
				break
			}
			next := lines[i]
			i += 1
			next_code, next_is_code := ruby_effective_code_line(&noncode, next)
			if !next_is_code {
				break
			}
			if !backslash_cont {
				segment = strings.trim_space(next_code)
				joined = true
				continue
			}
			// Join the next segment: drop the continuation
			// backslash and the whitespace before it, and
			// restore the scan state at the truncated
			// position so the next segment is judged as
			// part of the joined line (a quote, percent, or
			// regexp literal opened earlier still governs
			// whether its '#' bytes are comments).
			trimmed_len := len(strings.trim_space(logical[:len(logical) - 1]))
			for len(snapshots) > 0 && snapshots[len(snapshots) - 1].pos > trimmed_len {
				resize(&snapshots, len(snapshots) - 1)
			}
			if len(snapshots) > 0 && snapshots[len(snapshots) - 1].pos == trimmed_len {
				state = snapshots[len(snapshots) - 1].state
			} else {
				// trim_space also strips non-ASCII
				// whitespace, which the snapshot stack
				// (keyed on ASCII whitespace) cannot
				// land on: rebuild the state and stack
				// by rescanning the truncated prefix.
				saved_locals := state.locals
				state = {}
				state.locals = saved_locals
				clear(&snapshots)
				append(&snapshots, Ruby_Comment_Snapshot{pos = 0})
				prefix := logical[:trimmed_len]
				for idx in 0 ..< len(prefix) {
					c := prefix[idx]
					_ = ruby_comment_scan_byte(&state, c)
					ruby_comment_snapshot_record(&snapshots, idx + 1, c, state)
				}
			}
			resize(&builder.buf, trimmed_len)
			segment = strings.trim_space(next_code)
			joined = true
		}
		logical := strings.to_string(builder)
		if leading_space || trailing_space {
			logical = fmt.tprintf("%s%s%s",
				" " if leading_space else "", logical,
				" " if trailing_space else "")
		}
		if len(logical) == 0 {
			continue
		}
		// Process top-level semicolon segments in order: a
		// header after another statement on the same line
		// (`ready = true; cask "app" do`) is still a top-level
		// header, while one behind a helper/guard opener on
		// that line is judged by the scope that opener
		// establishes. Segment positions come from the masked
		// line (semicolons inside literals do not split);
		// strip_quoted_literals preserves length, so they map
		// back into logical at the trim offset. A leading or
		// trailing joining space keeps the whole-line
		// judgement (the header parser rejects it).
		stripped := strip_quoted_literals(logical, context.temp_allocator, noncode.line_locals)
		masked := strings.trim_space(stripped)
		if leading_space || trailing_space || !strings.contains(masked, ";") {
			if ruby_guard_scopes_allow_cask(&guard_scopes) {
				if token, ok := parse_cask_header_line(logical); ok {
					return token, true
				}
			}
			ruby_guard_scopes_apply(&guard_scopes, masked)
			continue
		}
		offset := len(stripped) - len(strings.trim_left(stripped, " \t\r"))
		for seg in ruby_masked_segments(masked) {
			seg_text := strings.trim_space(logical[offset + seg.start:offset + seg.end])
			if ruby_guard_scopes_allow_cask(&guard_scopes) {
				if token, ok := parse_cask_header_line(seg_text); ok {
					return token, true
				}
			}
			ruby_guard_scopes_apply(&guard_scopes, strings.trim_space(masked[seg.start:seg.end]))
		}
	}
	return "", false
}

// extract_cask_token reads the cask name from the first top-level
// `cask "name" do` (or `cask("name") do`) header, joining explicit
// line continuations. Headers inside heredocs, block comments, or
// nested scopes do not count, except inside a top-level OS
// conditional. Returns "" if not found; the result is
// heap-allocated.
extract_cask_token :: proc(src: string) -> string {
	if token, ok := top_level_cask_token(src); ok {
		return strings.clone(token, context.allocator)
	}
	return ""
}

// extract_cask_string_field returns the value of the FIRST top-level
// directive `key "value"` in the source. Used for `name`, `desc`,
// `homepage`, `version`, `url`, `sha256 "..."` (when not keyed). Stops
// at the first match. Returns "" if not found. (Named differently from
// the formula parser to avoid clashing in the `tap` package.)
extract_cask_string_field :: proc(src, key: string) -> string {
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	for line in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := strings.trim_space(code_line)
		if !strings.has_prefix(trimmed, key) {
			continue
		}
		rest := strings.trim_space(trimmed[len(key):])
		// Accept both `key "value"` and `key(value)` styles.
		if len(rest) == 0 {
			continue
		}
		if rest[0] == '"' || rest[0] == '\'' {
			val, _ := read_quoted_string(rest, 0)
			return val
		}
		if rest[0] == '(' {
			// Parenthesized call form: key("value").
			inner := strings.trim_space(rest[1:])
			if len(inner) > 0 && (inner[0] == '"' || inner[0] == '\'') {
				val, _ := read_quoted_string(inner, 0)
				return val
			}
		}
		// Skip hash-style: `key foo: "value"`, `key foo: "value", bar: "..."`.
		// We treat this as a keyed hash and let the dedicated pickers
		// handle it. For `version` and other scalar fields, this means
		// we still scan for the first quoted value.
		if rest[0] == ' ' {
			rest2 := strings.trim_space(rest)
			if len(rest2) > 0 && rest2[0] != '#' {
				// Find first quoted string in the rest.
				val, _ := read_first_quoted(rest2)
				return val
			}
		}
	}
	return ""
}

// parse_arch_hash returns parallel dynamic arrays of keys and values from
// the `arch ...` line in the cask. The keys are the bareword symbols
// (e.g. "arm", "intel"); the values are the quoted strings (e.g. "arm64",
// "x64"). Both dynamic arrays are heap-allocated; the caller must call
// delete_dynamic_string_array on each.
//
// Example: `arch arm: "arm64", intel: "x64"` ->
//   keys = ["arm", "intel"], values = ["arm64", "x64"]
parse_arch_hash :: proc(src: string) -> ([dynamic]string, [dynamic]string) {
	return parse_simple_symbol_hash(src, "arch")
}

// parse_os_hash is the same as parse_arch_hash but for the `os ...` line.
parse_os_hash :: proc(src: string) -> ([dynamic]string, [dynamic]string) {
	return parse_simple_symbol_hash(src, "os")
}

// delete_dynamic_string_array frees each string in a [dynamic]string and
// then deletes the dynamic array itself.
delete_dynamic_string_array :: proc(arr: [dynamic]string) {
	n := len(arr)
	for i := 0; i < n; i += 1 {
		delete(arr[i])
	}
	delete(arr)
}

// parse_simple_symbol_hash parses a single-line `key sym: "value", sym2:
// "value2"` directive. Returns parallel key/value dynamic arrays.
// Allocation is from context.allocator.
parse_simple_symbol_hash :: proc(src, key: string) -> ([dynamic]string, [dynamic]string) {
	keys := make([dynamic]string, context.allocator)
	values := make([dynamic]string, context.allocator)

	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	for line in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := strings.trim_space(code_line)
		if !strings.has_prefix(trimmed, key) {
			continue
		}
		rest := strings.trim_space(trimmed[len(key):])
		if len(rest) == 0 || rest[0] == '#' {
			continue
		}
		// Walk tokens: bareword, then `:`, then quoted value.
		i := 0
		pending_key: string
		for i < len(rest) {
			c := rest[i]
			if c == ' ' || c == '\t' || c == ',' {
				i += 1
				continue
			}
			if c == '#' {
				// rest of line is a comment
				break
			}
			if c == '"' || c == '\'' {
				val, ni := read_quoted_string(rest, i)
				if ni < 0 {
					break
				}
				if len(pending_key) > 0 {
					append(&keys, pending_key)
					append(&values, val)
					pending_key = ""
				} else {
					delete(val, context.allocator)
				}
				i = ni
				continue
			}
			if is_ident_start(c) {
				word, ni := read_bareword(rest, i)
				if ni < 0 {
					break
				}
				// Optional `:` immediately after.
				if ni < len(rest) && rest[ni] == ':' {
					if len(pending_key) > 0 {
						delete(pending_key, context.allocator)
					}
					pending_key = word
					i = ni + 1
				} else {
					delete(word, context.allocator)
					i = ni
				}
				continue
			}
			if c == ':' {
				i += 1
				continue
			}
			i += 1
		}
		if len(pending_key) > 0 {
			delete(pending_key, context.allocator)
			pending_key = ""
		}
		// Only honour the first occurrence.
		break
	}

	return keys, values
}

// arch_key_for_host returns the *key* in the `arch` hash whose value
// matches `host_arch`. e.g. for `arch arm: "arm64", intel: "x64"` and
// host_arch="x64", returns "intel". If no match, returns the host_arch
// itself as a sensible default.
arch_key_for_host :: proc(keys, values: []string, host_arch: string) -> string {
	for v, i in values {
		if v == host_arch {
			return keys[i]
		}
	}
	return host_arch
}

os_key_for_host :: proc(keys, values: []string, host_os: string) -> string {
	for v, i in values {
		if v == host_os {
			return keys[i]
		}
	}
	return host_os
}

resolved_arch_value :: proc(keys, values: []string, host_arch: string) -> string {
	target_key := "intel"
	if host_arch == "arm64" {
		target_key = "arm"
	}
	for k, i in keys {
		if k == target_key {
			return values[i]
		}
	}
	return host_arch
}

resolved_os_value :: proc(keys, values: []string, host_os: string) -> string {
	for k, i in keys {
		if k == host_os {
			return values[i]
		}
	}
	return host_os
}


// pick_sha256_for_host returns the sha256 value appropriate for the local
// arch+os. The search order is:
//   1. The host OS-and-arch key      (e.g. `x86_64_linux:`)
//   2. `<arch_key>_<os_key>:`         (e.g. `intel_linux:`)
//   3. `<host_arch>_<host_os>:`      (e.g. `x64_linux:`)
//   4. `<os_key>:`                   (e.g. `linux:`)
//   5. `<arch_key>:`                 (e.g. `intel:`)
//   6. The first quoted string in any `sha256` directive.
// At each keyed step a :no_check for that key is the value.
// If nothing is found, returns "".
pick_sha256_for_host :: proc(src, arch_key, os_key: string, host: Cask_Host) -> string {
	// candidates is a slice literal whose elements are fmt.tprintf strings
	// from the temp allocator; we must NOT call `delete` on the slice
	// itself (it's not a heap allocation) and the strings are managed by
	// the temp allocator so they don't need explicit cleanup.
	// Host OS-and-arch key first: on Linux that is
	// x86_64_linux:/arm64_linux:, ahead of the bare arch key
	// (intel:/arm:), which in Homebrew's cask DSL names the
	// macOS value. Judging :no_check against any candidate
	// before reading quoted values let a macOS
	// `intel: :no_check` silently override the declared
	// Linux checksum in a mixed declaration.
	candidates := []string{
		host.arch == "x64" ? fmt.tprintf("x86_64_%s:", host.os) : fmt.tprintf("%s_%s:", host.arch, host.os),
		host.arch == "arm64" ? fmt.tprintf("arm64_%s:", host.os) : fmt.tprintf("%s_%s:", host.arch, host.os),
		fmt.tprintf("%s_%s:", arch_key, os_key),
		fmt.tprintf("%s_%s:", host.arch, host.os),
		fmt.tprintf("%s:", os_key),
		fmt.tprintf("%s:", arch_key),
	}

	// An explicit :no_check (bare, or for the selected host
	// key) is the checksum value, not an unresolved
	// declaration: returning "" with sha256_declared set made
	// the installer reject the opt-out as unverifiable. The
	// first candidate key present decides, quoted or
	// :no_check, so another platform's entry cannot stand in
	// for this host's.
	if ruby_sha256_no_check(src, nil) {
		return strings.clone("no_check", context.allocator)
	}
	for cand in candidates {
		if !ruby_sha256_has_key(src, cand) {
			continue
		}
		if ruby_sha256_no_check(src, []string{cand}) {
			return strings.clone("no_check", context.allocator)
		}
		if v := find_sha256_value_for_key(src, cand); len(v) > 0 {
			return v
		}
		// The first declared host key did not resolve to :no_check
		// or a quoted digest; reject it instead of falling through
		// to an inactive platform's opt-out or digest.
		return ""
	}
	// Fallback: first quoted string in any `sha256 ...` directive.
	return extract_cask_string_field(src, "sha256")
}

eval_sha256_stmt :: proc(body, key: string) -> (val: string, ok: bool) {
	first_seg := ruby_split_top_level_stmts(body)[0]
	body := first_seg
	masked := strip_quoted_literals(body, context.temp_allocator)
	if !ruby_stmt_hash_is_static(masked) || !ruby_stmt_postfix_guard_ok(masked) {
		return "", false
	}
	want_paren, want_brace, want_bracket := ruby_sha256_arg_depths(masked)
	paren, brace, bracket := 0, 0, 0
	block_depth, loop_do_pending := 0, 0
	for i := 0; i < len(masked); i += 1 {
		switch masked[i] {
		case '(':
			paren += 1
			continue
		case ')':
			if paren > 0 {
				paren -= 1
			}
			continue
		case '{':
			brace += 1
			continue
		case '}':
			if brace > 0 {
				brace -= 1
			}
			continue
		case '[':
			bracket += 1
			continue
		case ']':
			if bracket > 0 {
				bracket -= 1
			}
			continue
		case ';':
			if paren == 0 && brace == 0 && bracket == 0 {
				loop_do_pending = 0
			}
			continue
		}
		if paren != want_paren || brace != want_brace || bracket != want_bracket {
			continue
		}
		if block_depth == 0 && ruby_is_sha256_key_at(masked, key, i) {
			// Fall through to parse key value below.
		} else {
			next_i, _, _ := ruby_block_keyword_step(masked, i, &block_depth, &loop_do_pending, false)
			i = next_i
			continue
		}
		// Reject duplicate selected keys at this argument depth to mirror
		// ruby_sha256_no_check (fail closed instead of first-wins).
		if ruby_sha256_key_after_from(masked, key, i + len(key)) >= 0 {
			return "", false
		}
		after := ruby_trim_ws(body[i + len(key):])
		// Skip whitespace and optional `=>` (Ruby hash rocket); only accept a
		// static quoted value (optionally wrapped in balanced parentheses)
		// directly bound to this key so an unresolved expression cannot
		// borrow a later or nested key's quoted digest.
		if strings.has_prefix(after, "=>") {
			after = ruby_trim_ws(after[2:])
		}
		depth := 0
		for len(after) > 0 && after[0] == '(' {
			depth += 1
			after = ruby_trim_ws(after[1:])
		}
		if len(after) > 0 && (after[0] == '"' || after[0] == '\'') {
			if v, next_idx := read_quoted_string(after, 0); len(v) > 0 && next_idx > 0 {
				rest := ruby_trim_ws(after[next_idx:])
				balanced := true
				for depth > 0 {
					if !strings.has_prefix(rest, ")") {
						balanced = false
						break
					}
					depth -= 1
					rest = ruby_trim_ws(rest[1:])
				}
				if balanced && (len(rest) == 0 || rest[0] == ',' || rest[0] == ')' || rest[0] == '}' || ruby_postfix_os_cond_active(rest)) {
					return v, true
				}
				delete(v)
			}
		}
		// Selected key's value failed static parsing; stop instead of
		// searching into nested hashes or later keys.
		return "", false
	}
	return "", false
}

@(private)
ruby_split_top_level_stmts :: proc(s: string, locals: []string = nil, already_masked := false) -> []string {
	masked := s if already_masked else strip_quoted_literals(s, context.temp_allocator, locals)
	parts := make([dynamic]string, 0, 1, context.temp_allocator)
	p, b, br := 0, 0, 0
	block_depth := 0
	loop_do_pending := 0
	start := 0
	in_sha256 := ruby_is_directive(ruby_trim_ws(masked), "sha256")
	for i := 0; i < len(masked); i += 1 {
		switch masked[i] {
		case '(':
			p += 1
		case ')':
			if p > 0 {
				p -= 1
			}
		case '{':
			b += 1
		case '}':
			if b > 0 {
				b -= 1
			}
		case '[':
			br += 1
		case ']':
			if br > 0 {
				br -= 1
			}
		case ';':
			if p == 0 && b == 0 && br == 0 {
				if in_sha256 && block_depth > 0 {
					loop_do_pending = 0
				} else {
					append(&parts, s[start:i])
					start = i + 1
					block_depth = 0
					loop_do_pending = 0
					in_sha256 = ruby_is_directive(ruby_trim_ws(masked[start:]), "sha256")
				}
			}
		case:
			if in_sha256 && p == 0 && b == 0 && br == 0 {
				next_i, _, _ := ruby_block_keyword_step(masked, i, &block_depth, &loop_do_pending, false)
				i = next_i
			}
		}
	}
	append(&parts, s[start:])
	return parts[:]
}

// find_sha256_value_for_key scans the entire source for `sha256 ... <key>
// "value"` and returns the value. Multi-line sha256 statements are handled
// by stripping newlines and treating the whole statement as one logical
// line for the search.
find_sha256_value_for_key :: proc(src, key: string) -> string {
	// Find every `sha256` directive and check the keys in the statement.
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	in_sha256 := false
	stmt_state: Ruby_Stmt_Scan_State
	scope_depth := 0
	inactive_depth := 0
	stmt := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&stmt)
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	for line in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := ruby_trim_ws(code_line)
		if comment_idx := find_unquoted_comment_index(trimmed, noncode.line_locals); comment_idx >= 0 {
			trimmed = ruby_trim_ws(trimmed[:comment_idx])
		}
		if len(trimmed) == 0 {
			continue
		}
		for raw_seg in ruby_split_top_level_stmts(trimmed, noncode.line_locals) {
			seg := ruby_trim_ws(raw_seg)
			if len(seg) == 0 {
				continue
			}
			seg_unquoted := ruby_trim_ws(strip_quoted_literals(seg, context.temp_allocator, noncode.line_locals))
			if !in_sha256 {
				is_sha256 := ruby_is_directive(seg, "sha256")
				if !is_sha256 {
					delta := ruby_block_depth_delta(seg_unquoted)
					if delta > 0 {
						scope_depth += delta
						if inactive_depth == 0 &&
						   (ruby_is_directive(seg_unquoted, "on_macos") || ruby_is_directive(seg_unquoted, "livecheck")) {
							inactive_depth = scope_depth
						}
						continue
					}
					if delta < 0 {
						for _ in 0 ..< (-delta) {
							if scope_depth == inactive_depth && inactive_depth > 0 {
								inactive_depth = 0
							}
							if scope_depth > 0 {
								scope_depth -= 1
							}
						}
						continue
					}
				}
				if inactive_depth > 0 {
					continue
				}
			}
			if in_sha256 {
				// Continue appending until delimiters and blocks balance and no
				// trailing comma remains (the statement is finished).
				strings.write_string(&stmt, " ")
				strings.write_string(&stmt, seg)
				ruby_stmt_block_advance(seg_unquoted, &stmt_state)
				if !ruby_stmt_state_open(stmt_state) && !strings.has_suffix(seg_unquoted, ",") {
					body := strings.to_string(stmt)
					if val, ok := eval_sha256_stmt(body, key); ok {
						return val
					}
					strings.builder_reset(&stmt)
					in_sha256 = false
					stmt_state = {}
				}
				continue
			}
			if ruby_is_directive(seg, "sha256") {
				strings.builder_reset(&stmt)
				strings.write_string(&stmt, seg)
				stmt_state = {}
				ruby_stmt_block_advance(seg_unquoted, &stmt_state)
				if !ruby_stmt_state_open(stmt_state) && !strings.has_suffix(seg_unquoted, ",") {
					body := strings.to_string(stmt)
					if val, ok := eval_sha256_stmt(body, key); ok {
						return val
					}
					strings.builder_reset(&stmt)
					in_sha256 = false
					stmt_state = {}
				} else {
					in_sha256 = true
				}
			}
		}
	}
	if in_sha256 {
		if val, ok := eval_sha256_stmt(strings.to_string(stmt), key); ok {
			return val
		}
	}
	return ""
}

// extract_binary_and_artifact_directives parses `binary` and `artifact`
// directives in the source. Returns heap-allocated slices owned by the
// caller.
extract_binary_and_artifact_directives :: proc(
	src: string,
	binaries: ^[dynamic]string,
	binary_targets: ^[dynamic]string,
	artifact_sources: ^[dynamic]string,
	artifact_targets: ^[dynamic]string,
) {
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)
	// track_quotes: a directive-like line inside a multiline
	// quoted string (caveats text spelling `binary "..."`)
	// is string content, not a directive; extracting it made
	// uninstall delete an unrelated BIN_DIR entry of that
	// name without an ownership check.
	noncode := Ruby_Noncode_Tracker{track_quotes = true}
	for line, idx in lines {
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := strings.trim_space(code_line)
		if len(trimmed) == 0 {
			continue
		}
		// `binary "path"` — single line, no continuation.
		if strings.has_prefix(trimmed, "binary ") || trimmed == "binary" {
			rest := strings.trim_space(trimmed[len("binary"):])
			if len(rest) > 0 {
				val, _ := read_first_quoted(rest)
				if len(val) > 0 {
					append(binaries, val)
					target := extract_target_from_hash(rest)
					if len(target) > 0 {
						append(binary_targets, target)
					} else {
						append(binary_targets, strings.clone("", context.allocator))
					}
				}
			}
			continue
		}
		// `bash_completion "..."`, `zsh_completion "..."`, etc. — skip.
		if strings.has_prefix(trimmed, "bash_completion") ||
		   strings.has_prefix(trimmed, "zsh_completion") ||
		   strings.has_prefix(trimmed, "fish_completion") {
			continue
		}
		if strings.has_prefix(trimmed, "artifact ") || trimmed == "artifact" {
			rest := strings.trim_space(trimmed[len("artifact"):])
			path, after_idx := read_first_quoted(rest)
			if len(path) > 0 {
				target := extract_target_from_hash(rest[after_idx:])
				if target == "" && idx + 1 < len(lines) {
					next_line := strings.trim_space(lines[idx + 1])
					target = extract_target_from_hash(next_line)
				}
				append(artifact_sources, path)
				if len(target) > 0 {
					append(artifact_targets, target)
				} else {
					append(artifact_targets, strings.clone("", context.allocator))
				}
			}
			continue
		}
	}
}

// ruby_is_global_punct reports whether c is the single
// punctuation byte of a Ruby global variable: the special
// globals ($/, $\, $;, $,, $., $<, $>, $0, $", $:, $=, $~,
// $*, $$, $?, $!, $@) and the back-reference globals
// ($&, $`, $', $+). Several of these bytes are literal
// openers or comment/ternary markers in their own right
// ($/ a regexp, $" $' $` quotes, $? a character literal),
// so every literal/comment scanner must consume the whole
// token before judging its second byte: `separator = $/`
// inside a helper otherwise opened multiline regexp state
// that swallowed the helper's `end` and the sha256 after
// it, leaving the checksum silently empty.
@(private)
ruby_is_global_punct :: proc(c: byte) -> bool {
	switch c {
	case '~', '*', '$', '?', '!', '@', '/', '\\', ';', ',', '.',
	     '<', '>', '0', '"', ':', '=', '&', '`', '\'', '+':
		return true
	}
	return false
}

// ruby_global_var_end returns the index just past a complete
// Ruby global-variable token starting at s[i] == '$', or -1
// when the '$' does not start one (`$` alone, `$%`, `$#`,
// `$-` with no option byte: the following byte keeps its
// ordinary meaning). Forms: $name ($LOAD_PATH, $_), the
// punctuation globals above, nth-reference $1..$9... (all
// digits; $0 is the punctuation form, the program name),
// and the option globals $-x ($-v, $-W, $-0). A global is
// a complete operand, so scanners record its end exactly
// like a completed literal's: a following '/' is division,
// '%' modulo, and '?' the ternary operator.
@(private)
ruby_global_var_end :: proc(s: string, i: int) -> int {
	if i + 1 >= len(s) || s[i] != '$' {
		return -1
	}
	c := s[i + 1]
	if is_ident_start(c) {
		j := i + 2
		for j < len(s) && (is_ident_start(s[j]) || (s[j] >= '0' && s[j] <= '9')) {
			j += 1
		}
		return j
	}
	if c >= '1' && c <= '9' {
		j := i + 2
		for j < len(s) && s[j] >= '0' && s[j] <= '9' {
			j += 1
		}
		return j
	}
	if c == '-' {
		// Option global $-x: exactly one identifier/digit byte.
		if i + 2 < len(s) &&
		   (is_ident_start(s[i + 2]) || (s[i + 2] >= '0' && s[i + 2] <= '9')) {
			return i + 3
		}
		return -1
	}
	if ruby_is_global_punct(c) {
		return i + 2
	}
	return -1
}

// ruby_percent_interpolating reports whether a percent literal
// with the given type letter (0 for the bare form) interpolates:
// %Q/%W/%I/%r/%x and bare %(...) do, %q/%w/%i/%s do not.
@(private)
ruby_percent_interpolating :: proc(letter: byte) -> bool {
	switch letter {
	case 0, 'Q', 'W', 'I', 'r', 'x':
		return true
	}
	return false
}

// ruby_quoted_literal_end returns the index just past a quoted
// literal starting at s[i] ('...', "...", or `...`) and whether
// it closed. Double-quoted and backtick literals interpolate, so
// a nested string inside #{...} cannot close the outer literal:
// in "#{helper("{")}" the inner quotes pair with each other and
// the literal "{" stays string content, where a naive quote scan
// took the inner opening quote as the outer close and left that
// brace visible to scope-depth counting. An unterminated literal
// runs to the end of s. Nesting past a generous depth falls back
// to a plain quote scan rather than recursing without bound on
// pathological input.
@(private)
ruby_quoted_literal_end :: proc(s: string, i: int, locals: []string = nil) -> (int, bool) {
	return ruby_quoted_literal_end_depth(s, i, 0, locals)
}

@(private)
ruby_quoted_literal_end_depth :: proc(s: string, i, depth: int, locals: []string) -> (int, bool) {
	quote := s[i]
	interpolating := quote != '\'' && depth < 64
	for j := i + 1; j < len(s); {
		c := s[j]
		if c == '\\' {
			j += 2 // escaped byte cannot delimit or interpolate
			continue
		}
		if interpolating && c == '#' {
			if j + 1 < len(s) && s[j + 1] == '{' {
				end, _ := ruby_interp_end_depth(s, j, depth + 1, locals)
				j = end
				continue
			}
			if end := ruby_shorthand_interp_end(s, j); end > j {
				j = end
				continue
			}
		}
		if c == quote {
			return j + 1, true
		}
		j += 1
	}
	return len(s), false
}

// ruby_interp_end returns the index just past the } matching the
// #{ at s[i], and whether it was found. The interpolation body is
// code: nested strings, percent/regexp/character literals, and
// hash/block braces inside it are scanned with their own rules,
// so a brace inside a nested literal ("#{helper("}")}") neither
// closes the interpolation nor leaks into the surrounding scan,
// while real braces balance. An unterminated interpolation runs
// to the end of s.
@(private)
ruby_interp_end :: proc(s: string, i: int, locals: []string = nil) -> (int, bool) {
	return ruby_interp_end_depth(s, i, 0, locals)
}

@(private)
ruby_interp_end_depth :: proc(s: string, i, depth: int, locals: []string) -> (int, bool) {
	brace_depth := 1
	// A '/', '%', or '?' right after a completed literal is
	// division/modulo/ternary, not a literal opener
	// ("#{/a/ / 2}"), exactly as in strip_quoted_literals.
	last_literal_end := -1
	for j := i + 2; j < len(s); {
		c := s[j]
		switch {
		case c == '$':
			// A global token is a complete operand: its second
			// byte ($/, $", $?) opens no literal, and a '/'
			// after it is division.
			if end := ruby_global_var_end(s, j); end > j {
				last_literal_end = end
				j = end
			} else {
				j += 1
			}
		case c == '#':
			// A comment inside interpolation code runs to
			// the physical line ending: its braces and
			// quotes are comment text, not interpolation
			// structure (`"#{1 # }"; begin` — the } and "
			// in the comment close nothing).
			for j < len(s) && s[j] != '\n' {
				j += 1
			}
		case c == '"' || c == '\'' || c == '`':
			end, _ := ruby_quoted_literal_end_depth(s, j, depth + 1, locals)
			last_literal_end = end
			j = end
		case c == '?' && !ruby_after_completed_literal(s, j, last_literal_end):
			if end := ruby_char_literal_end(s, j); end > j {
				last_literal_end = end
				j = end
			} else {
				j += 1
			}
		case c == '%' && !ruby_after_completed_literal(s, j, last_literal_end):
			if end := percent_literal_end_depth(s, j, depth + 1, locals); end > j {
				last_literal_end = end
				j = end
			} else {
				j += 1
			}
		case c == '/' && !ruby_after_completed_literal(s, j, last_literal_end):
			if end := regexp_literal_end_depth(s, j, depth + 1, locals); end > j {
				last_literal_end = end
				j = end
			} else {
				j += 1
			}
		case c == '{':
			brace_depth += 1
			j += 1
		case c == '}':
			brace_depth -= 1
			j += 1
			if brace_depth == 0 {
				return j, true
			}
		case:
			j += 1
		}
	}
	return len(s), false
}

// Local-variable tracking shared by the percent-literal and
// heredoc scanners. Ruby resolves two ambiguities from its local
// table: `total %q+1` is modulo when `total` is a local but a
// string argument when it is a method call (`caveats %q{text}`),
// and `args << "--flag"` is a shovel when `args` is a local but a
// heredoc when it is a method call (`caveats <<EOS`). An identifier
// therefore counts as an operand only when it names a known local:
// assigned earlier in the same scope (tracked across lines by
// Ruby_Noncode_Tracker, and within a line by the prefix scan in
// ruby_prefix_has_local). Entries carry their position so the
// tracker can distribute a line's assignments between the scope
// the line opens and the enclosing one.
@(private)
Ruby_Local_Entry :: struct {
	name: string,
	pos:  int, // -1 for locals known before the scanned text
}

@(private)
Ruby_Local_Set :: struct {
	entries:      [dynamic]Ruby_Local_Entry,
	visible_from: int, // entries before this are hidden by a hard scope
}

@(private)
ruby_local_set_seed :: proc(set: ^Ruby_Local_Set, known: []string) {
	set.entries = make([dynamic]Ruby_Local_Entry, 0, len(known) + 8, context.temp_allocator)
	for name in known {
		append(&set.entries, Ruby_Local_Entry{name = name, pos = -1})
	}
	set.visible_from = 0
}

@(private)
ruby_local_set_contains :: proc(set: ^Ruby_Local_Set, name: string) -> bool {
	for entry in set.entries[set.visible_from:] {
		if entry.name == name {
			return true
		}
	}
	return false
}

@(private)
ruby_local_set_add :: proc(set: ^Ruby_Local_Set, name: string, pos: int) {
	if len(name) == 0 || ruby_is_keyword(name) || ruby_local_set_contains(set, name) {
		return
	}
	append(&set.entries, Ruby_Local_Entry{
		name = strings.clone(name, context.temp_allocator),
		pos  = pos,
	})
}

@(private)
ruby_locals_contains :: proc(locals: []string, name: string) -> bool {
	for local in locals {
		if local == name {
			return true
		}
	}
	return false
}

@(private)
ruby_is_keyword :: proc(name: string) -> bool {
	// `defined` is not reserved — only the `defined?` operator
	// is — so a local named `defined` binds and reads as an
	// operand (`defined = 10; unused = defined %q+1` is modulo).
	// The `?` suffix keeps `defined?` itself out of the local
	// table at every call site.
	switch name {
	case "alias", "and", "begin", "BEGIN", "break", "case", "class", "def",
	     "do", "else", "elsif", "end", "END", "ensure", "false",
	     "for", "if", "in", "module", "next", "nil", "not", "or", "redo",
	     "rescue", "retry", "return", "self", "super", "then", "true",
	     "undef", "unless", "until", "when", "while", "yield":
		return true
	}
	return false
}

// ruby_local_operand_before returns the identifier word ending
// before pos (modulo spaces/tabs) when it could be a local-variable
// reference: a lowercase/underscore name not glued to a receiver,
// sigil, or symbol colon (`obj.total`, `@total`, `:total` are not
// local references). A trailing `?`/`!` makes it a method call.
@(private)
ruby_local_operand_before :: proc(s: string, pos: int) -> (string, int, bool) {
	k := pos - 1
	for k >= 0 && (s[k] == ' ' || s[k] == '\t') {
		k -= 1
	}
	if k < 0 || !(is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
		return "", -1, false
	}
	start := k
	for start >= 0 && (is_ident_start(s[start]) || (s[start] >= '0' && s[start] <= '9')) {
		start -= 1
	}
	start += 1
	if s[start] >= 'A' && s[start] <= 'Z' {
		return "", -1, false // constant, not a local
	}
	if start > 0 {
		switch s[start - 1] {
		case '.', '@', '$', ':':
			return "", -1, false
		}
	}
	name := s[start:k + 1]
	if ruby_is_keyword(name) {
		return "", -1, false
	}
	return name, start, true
}

// ruby_sigil_operand_before reports whether the token ending
// before pos is a complete instance/class/global variable
// (`@total`, `@@total`, `$total`): a completed operand, so a
// following '%' is modulo, '/' division, and '<<' the shovel
// operator, never a literal or heredoc opener. The local
// lookup rejects sigil names, so without this `@total %q+1`
// opened false percent-literal state and `@args <<"--flag"`
// queued a false heredoc terminator, either hiding the
// helper's `end` and a following sha256.
@(private)
ruby_sigil_operand_before :: proc(s: string, pos: int) -> bool {
	k := pos - 1
	for k >= 0 && (s[k] == ' ' || s[k] == '\t') {
		k -= 1
	}
	if k < 0 || !(is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
		return false
	}
	start := k
	for start >= 0 && (is_ident_start(s[start]) || (s[start] >= '0' && s[start] <= '9')) {
		start -= 1
	}
	start += 1
	if start == 0 {
		return false
	}
	switch s[start - 1] {
	case '@', '$':
		return true
	}
	return false
}

// ruby_record_param_list records the parameter names of a def,
// block, or lambda parameter list (masked text; defaults are
// ignored past the first `=`/`:` of each parameter). Destructured
// parameters recurse into their parentheses.
@(private)
ruby_record_param_list :: proc(list: string, base_pos: int, set: ^Ruby_Local_Set) {
	depth := 0
	seg_start := 0
	record_segment :: proc(seg: string, seg_pos: int, set: ^Ruby_Local_Set) {
		trimmed := strings.trim_space(seg)
		if len(trimmed) == 0 || trimmed == "..." {
			return
		}
		offset := seg_pos + (len(seg) - len(strings.trim_left(seg, " \t")))
		if trimmed[0] == '(' {
			// Destructured parameter: names inside the parens.
			end := strings.last_index_byte(trimmed, ')')
			if end > 0 {
				ruby_record_param_list(trimmed[1:end], offset + 1, set)
			}
			return
		}
		rest := trimmed
		rest_pos := offset
		for len(rest) > 0 && (rest[0] == '*' || rest[0] == '&') {
			rest = rest[1:]
			rest_pos += 1
		}
		rest = strings.trim_left(rest, " \t")
		if len(rest) == 0 || !is_ident_start(rest[0]) {
			return
		}
		end := 0
		for end < len(rest) && (is_ident_start(rest[end]) || (rest[end] >= '0' && rest[end] <= '9')) {
			end += 1
		}
		ruby_local_set_add(set, rest[:end], rest_pos)
	}
	for i in 0 ..< len(list) {
		switch list[i] {
		case '(', '[', '{':
			depth += 1
		case ')', ']', '}':
			depth -= 1
		case ',', ';':
			if depth == 0 {
				record_segment(list[seg_start:i], base_pos + seg_start, set)
				seg_start = i + 1
			}
		}
	}
	record_segment(list[seg_start:], base_pos + seg_start, set)
}

// ruby_masked_matching_paren returns the index of the `)` matching
// the `(` at open in masked text, or len(s) when unbalanced.
@(private)
ruby_masked_matching_paren :: proc(s: string, open: int) -> int {
	depth := 0
	for i := open; i < len(s); i += 1 {
		switch s[i] {
		case '(':
			depth += 1
		case ')':
			depth -= 1
			if depth == 0 {
				return i
			}
		}
	}
	return len(s)
}

@(private)
Ruby_Local_Scan_Frame :: struct {
	depth_before:     int,
	base_len:         int, // entries added from here belong to the frame
	prev_visible_from: int,
	truncate:         bool, // hard/block scope: its locals die at the close
	endless:          bool, // endless def: scope ends at the segment end
	opener_pos:       int, // hard/block opener position, -1 if none
	opener_hard:      bool,
}

// Ruby_Pending_Loop is a while/until/for scope in
// ruby_scan_local_assignments still awaiting its body separator,
// so a parameterless `do` can be associated with the innermost
// such loop (see ruby_nested_do_delta) rather than with the
// segment's first opener: `if true then while false do` has the
// loop, not the `if`, as the `do`'s owner. depth_before is the
// scan depth before the loop frame, bracket_depth the ()/[]
// nesting at its keyword.
@(private)
Ruby_Pending_Loop :: struct {
	depth_before:  int,
	bracket_depth: int,
}

@(private)
Ruby_Local_Opener :: struct {
	pos:  int,
	hard: bool,
	// depth is the scan depth before this opener: a
	// conditional between two same-segment blocks consumes a
	// depth level no opener reports, so the opener's index
	// is not its depth and the inner frame outlived its end.
	depth: int,
}

@(private)
Ruby_Local_Scan_Result :: struct {
	opener_pos:  int, // first hard/block opener in the text, -1 if none
	opener_hard: bool,
	// Hard/block scopes still open at the end of the text, in
	// opening order: same-segment nested blocks (`each do |a|
	// each do |b|`) each keep their own frame so the inner
	// bindings expire at the inner `end`. Temp-allocated.
	openers: []Ruby_Local_Opener,
	// pending_param_depth: unclosed def/lambda parameter-list
	// parens at the end of the text (`def helper(` with the
	// parameters on following lines). The tracker carries the
	// list across physical lines so multiline declarations bind
	// the same names as single-line ones.
	pending_param_depth: int,
}

// ruby_paren_is_grouping reports whether the `(` at open in s
// is a grouping parenthesis rather than a method-call argument
// list: a method name, receiver, or operand directly before it
// (`check(/.../)`, `obj.check(/.../)`) makes it a call, while
// an operator, opener, separator, or expression keyword
// (`= (/.../)`, `if (/.../)`) makes it transparent grouping.
@(private)
ruby_paren_is_grouping :: proc(s: string, open: int) -> bool {
	j := open - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return true
	}
	c := s[j]
	if is_ident_start(c) || (c >= '0' && c <= '9') || c == '?' || c == '!' {
		start := j
		for start >= 0 && (is_ident_start(s[start]) || (s[start] >= '0' && s[start] <= '9')) {
			start -= 1
		}
		word := s[start + 1:j + 1]
		keywords := []string{"if", "elsif", "unless", "while", "until", "when", "case", "and", "or", "not", "return", "then", "do", "begin", "rescue", "ensure"}
		for kw in keywords {
			if word == kw {
				return true
			}
		}
		return false // method call argument list
	}
	if c == ')' || c == ']' || c == '}' || c == '"' || c == '\'' || c == '`' {
		return false // call on a completed operand
	}
	return true
}

// ruby_regexp_literal_binds_captures reports whether the
// regexp literal at s[start:end] is the direct left operand of
// =~, the one form where Ruby binds named captures to local
// variables (`/(?<total>\d+)/ =~ version` binds total; the
// reversed form and Regexp#match bind nothing). Transparent
// grouping parentheses may wrap it (`(%r{(?<x>.)}i) =~ y`),
// but a regexp passed as a method argument does not bind even
// when the call result is matched (`check(/(?<x>.)/) =~ y`):
// each closing parenthesis after the literal must match a
// grouping opener directly wrapping it.
@(private)
ruby_regexp_literal_binds_captures :: proc(s: string, start, end: int) -> bool {
	// Grouping openers directly wrapping the literal, innermost
	// first.
	opens := make([dynamic]int, 0, 4, context.temp_allocator)
	pos := start
	for {
		j := pos - 1
		for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
			j -= 1
		}
		if j < 0 || s[j] != '(' {
			break
		}
		append(&opens, j)
		pos = j
	}
	i := end
	for i < len(s) && (s[i] == 'i' || s[i] == 'm' || s[i] == 'x' || s[i] == 'o' ||
	    s[i] == 'u' || s[i] == 'n' || s[i] == 's' || s[i] == 'e') {
		i += 1
	}
	closed := 0
	for {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i < len(s) && s[i] == ')' {
			if closed >= len(opens) {
				return false // closes a call/tuple, not grouping
			}
			if !ruby_paren_is_grouping(s, opens[closed]) {
				return false // method argument, not the operand
			}
			closed += 1
			i += 1
			continue
		}
		break
	}
	return i + 1 < len(s) && s[i] == '=' && s[i + 1] == '~'
}

// ruby_record_regexp_capture_names records the named captures
// in a regexp literal's text (`(?<name>...)`, `(?'name'...)`,
// `(?P<name>...)`) into set at base_pos. Escaped,
// character-class, \Q...\E, (?#...) comment, and extended-mode
// comment text binds nothing. An interpolated regexp binds
// nothing at all: Ruby only introduces capture locals for a
// static regexp, so any #{...}/#@var/#$var interpolation
// discards every name collected from the literal.
@(private)
ruby_record_regexp_capture_names :: proc(literal: string, set: ^Ruby_Local_Set, base_pos: int) {
	// Extended mode from the trailing option letters (the
	// literal text includes its closing delimiter, so trailing
	// option letters are modifiers).
	extended := false
	for i := len(literal) - 1; i >= 0; i -= 1 {
		c := literal[i]
		if c == 'x' {
			extended = true
		} else if !(c == 'i' || c == 'm' || c == 'o' || c == 'u' ||
		           c == 'n' || c == 's' || c == 'e') {
			break
		}
	}
	names := make([dynamic]string, 0, 4, context.temp_allocator)
	in_class := false
	class_first := false
	// Saved extended state per open group, restored at its
	// close so (?x:...) does not leak past the group.
	saved_extended: [64]bool
	group_depth := 0
	for i := 0; i < len(literal); i += 1 {
		c := literal[i]
		if c == '\\' {
			i += 1
			class_first = false
			continue
		}
		if c == '#' && i + 1 < len(literal) &&
		   (literal[i + 1] == '{' ||
		    (literal[i + 1] == '@' && i + 2 < len(literal) &&
		     (is_ident_start(literal[i + 2]) ||
		      (literal[i + 2] == '@' && i + 3 < len(literal) && is_ident_start(literal[i + 3])))) ||
		    (literal[i + 1] == '$' && ruby_global_var_end(literal, i + 1) > i + 1)) {
			// Interpolated regexp (#{...}, #@var/#@@var, or
			// #$var including numbered and punctuation globals
			// like #$1/#$!): Ruby binds no capture locals for a
			// dynamic regexp.
			return
		}
		if in_class {
			if c == ']' && !class_first {
				in_class = false
			} else if !(class_first && c == '^') {
				class_first = false
			}
			continue
		}
		if extended && c == '#' {
			// Extended-mode comment runs to end of line;
			// capture-like text in it binds nothing. Escaped
			// hashes and character classes were handled above.
			for i < len(literal) && literal[i] != '\n' {
				i += 1
			}
			continue
		}
		if c == '[' {
			in_class = true
			class_first = true
			continue
		}
		if c == '(' {
			if group_depth < len(saved_extended) {
				saved_extended[group_depth] = extended
			}
			group_depth += 1
			if i + 2 < len(literal) && literal[i + 1] == '?' && literal[i + 2] == '#' {
				// (?#...) comment: skip to its close.
				end := strings.index_byte(literal[i + 3:], ')')
				if end < 0 {
					break
				}
				group_depth -= 1
				i = i + 3 + end
				continue
			}
			// Inline option directive/group: (?x), (?-x),
			// (?ix:...), (?i-x:...) adjust extended state.
			if i + 2 < len(literal) && literal[i + 1] == '?' {
				j := i + 2
				negate := false
				saw_flag := false
				for j < len(literal) {
					f := literal[j]
					if f == '-' && !negate {
						negate = true
						j += 1
						continue
					}
					if !(f == 'i' || f == 'm' || f == 'x' || f == 'o' ||
					     f == 'u' || f == 'n' || f == 's' || f == 'e') {
						break
					}
					saw_flag = true
					if f == 'x' {
						extended = !negate
					}
					j += 1
				}
				if saw_flag && j < len(literal) && literal[j] == ')' {
					group_depth -= 1 // directive, not a group
					i = j
					continue
				}
				if !(saw_flag && j < len(literal) && literal[j] == ':') {
					// Not an option group; restore the state
					// the flag scan may have toggled.
					if group_depth - 1 < len(saved_extended) {
						extended = saved_extended[group_depth - 1]
					}
				}
			}
		}
		if c == ')' {
			if group_depth > 0 {
				group_depth -= 1
				if group_depth < len(saved_extended) {
					extended = saved_extended[group_depth]
				}
			}
			continue
		}
		if c != '(' || i + 2 >= len(literal) || literal[i + 1] != '?' {
			continue
		}
		name_start := -1
		name_end := -1
		switch {
		case literal[i + 2] == '<' && i + 3 < len(literal) && literal[i + 3] != '=' && literal[i + 3] != '!':
			name_start = i + 3
			if end := strings.index_byte(literal[name_start:], '>'); end > 0 {
				name_end = name_start + end
			}
		case literal[i + 2] == '\'':
			name_start = i + 3
			if end := strings.index_byte(literal[name_start:], '\''); end > 0 {
				name_end = name_start + end
			}
		case literal[i + 2] == 'P' && i + 3 < len(literal) && literal[i + 3] == '<':
			name_start = i + 4
			if end := strings.index_byte(literal[name_start:], '>'); end > 0 {
				name_end = name_start + end
			}
		}
		if name_start < 0 || name_end <= name_start {
			continue
		}
		name := literal[name_start:name_end]
		if !(name[0] == '_' || (name[0] >= 'a' && name[0] <= 'z')) {
			continue
		}
		valid := true
		for k := 1; k < len(name); k += 1 {
			if !is_ident_start(name[k]) && !(name[k] >= '0' && name[k] <= '9') {
				valid = false
			}
		}
		if valid {
			append(&names, name)
		}
		i = name_end
	}
	for name in names {
		ruby_local_set_add(set, name, base_pos)
	}
}

// ruby_record_regexp_capture_locals scans original (unmasked)
// code for regexp literals that bind named captures and
// records them: masking a regexp before collecting its
// captures lost the binding, so later arithmetic on the local
// (`total %q+1`) read as a percent literal and swallowed the
// following checksum. Literals inside strings/comments bind
// nothing and are skipped whole.
@(private)
ruby_record_regexp_capture_locals :: proc(s: string, locals: []string, set: ^Ruby_Local_Set, base_pos := 0) {
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		switch {
		case c == '#':
			return
		case c == '$':
			if end := ruby_global_var_end(s, i); end > i {
				i = end - 1
			}
		case c == '"' || c == '\'' || (c == '`' && !ruby_backtick_is_method_name(s, i)):
			end, _ := ruby_quoted_literal_end(s, i, locals)
			i = end - 1
		case c == '%':
			if end := percent_literal_end(s, i, locals); end > i {
				letter := byte(0)
				if i + 1 < len(s) && is_ident_start(s[i + 1]) {
					letter = s[i + 1]
				}
				if letter == 'r' && ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], set, base_pos + i)
				}
				i = end - 1
			}
		case c == '/':
			if end := regexp_literal_end(s, i, locals); end > i {
				if ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], set, base_pos + i)
				}
				i = end - 1
			}
		case c == '?':
			if end := ruby_char_literal_end(s, i); end > i {
				i = end - 1
			}
		}
	}
}

// ruby_record_pattern_captures records the local variables a
// pattern starting at s[pos] binds (`in total`, `in [a, *rest]`,
// `in {key: value}`, `in {total:}` shorthand, `10 => total`).
// Pattern matching binds without an assignment operator, so the
// ordinary assignment check never sees these names: without
// recording them, `total %q+1` in the pattern body read as an
// unterminated percent literal and swallowed the helper's `end`
// and the following sha256. Constants, hash keys with a value
// pattern, pinned variables (`^total`), symbols, and
// receiver/sigil-qualified names bind nothing. Scanning stops
// at the pattern's guard (`if`/`unless`), `then`, or segment
// end at the pattern's own nesting level.
@(private)
ruby_record_pattern_captures :: proc(s: string, pos: int, set: ^Ruby_Local_Set) {
	depth := 0
	i := pos
	for i < len(s) {
		c := s[i]
		if depth == 0 && c == ';' {
			return
		}
		switch c {
		case '(', '[', '{':
			depth += 1
			i += 1
			continue
		case ')', ']', '}':
			if depth == 0 {
				return
			}
			depth -= 1
			i += 1
			continue
		}
		if !is_ident_start(c) {
			i += 1
			continue
		}
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		word := s[start:i]
		if depth == 0 && (word == "if" || word == "unless" || word == "then") {
			return // guard / body separator: pattern ended
		}
		if ruby_is_keyword(word) || (word[0] >= 'A' && word[0] <= 'Z') {
			continue // keyword or constant pattern
		}
		// Qualified names bind nothing: receiver (`obj.total`),
		// sigil (`@total`, `$total`), symbol (`:total`), pin
		// (`^total`).
		if start > 0 {
			switch s[start - 1] {
			case '.', '@', '$', ':', '^':
				continue
			}
		}
		// A label with a value pattern (`key: value`) is a hash
		// key; the shorthand (`{total:}`, `{total:, ...}`) binds.
		if i < len(s) && s[i] == ':' && !(i + 1 < len(s) && s[i + 1] == ':') {
			j := i + 1
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if j >= len(s) || s[j] == ',' || s[j] == '}' || s[j] == ']' || s[j] == ';' {
				ruby_local_set_add(set, word, start)
			}
			continue
		}
		// A name glued to `(` is a deconstruction pattern head
		// (`Point(x, y)` is constant-headed; a lowercase head is
		// not a capture either).
		if i < len(s) && s[i] == '(' {
			continue
		}
		ruby_local_set_add(set, word, start)
	}
}

// ruby_pattern_arrow_context reports whether the `=>` at s[pos]
// is one-line pattern matching (`10 => total`, `value => total`)
// rather than a hash rocket. Hash rockets sit inside brackets
// or braces (`foo(k => v)`, `{k => v}`), after a comma, or in a
// command call's argument list (`foo k => v`, where a bare
// identifier precedes the key); a pattern arrow's left operand
// stands at a statement or expression start. bracket_depth is
// the caller's ()/[] nesting at the arrow.
@(private)
ruby_pattern_arrow_context :: proc(s: string, pos, bracket_depth: int) -> bool {
	if bracket_depth != 0 {
		return false
	}
	j := pos - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return false
	}
	// Left operand start: identifier/number word, or a closing
	// bracket's matching opener.
	operand_start := j
	switch {
	case is_ident_start(s[j]) || (s[j] >= '0' && s[j] <= '9'):
		for operand_start >= 0 &&
		    (is_ident_start(s[operand_start]) || (s[operand_start] >= '0' && s[operand_start] <= '9')) {
			operand_start -= 1
		}
		operand_start += 1
		if ruby_is_keyword(s[operand_start:j + 1]) {
			return false
		}
	case s[j] == ')' || s[j] == ']' || s[j] == '}':
		close := s[j]
		open := byte('(') if close == ')' else byte('[') if close == ']' else byte('{')
		depth := 0
		for operand_start >= 0 {
			if s[operand_start] == close {
				depth += 1
			} else if s[operand_start] == open {
				depth -= 1
				if depth == 0 {
					break
				}
			}
			operand_start -= 1
		}
		if operand_start < 0 {
			return false
		}
	case s[j] == '0':
		// Masked literal placeholder: a literal left operand.
		operand_start = j
	case:
		return false
	}
	// What precedes the left operand decides: nothing, an
	// operator, or an expression keyword is pattern matching;
	// a bare identifier (command call / return hash), a comma,
	// or an opening bracket/brace is a hash rocket. A
	// receiver-qualified operand (`foo.bar => total` pattern,
	// `foo bar.baz => v` hash argument) is judged by what
	// precedes the receiver, by looping with the receiver as
	// the operand.
	for {
	k := operand_start - 1
	for k >= 0 && (s[k] == ' ' || s[k] == '\t') {
		k -= 1
	}
	if k < 0 {
		return true
	}
	switch s[k] {
	case '{', '[', '(', ',', ';', ':':
		return false
	case '.':
		r := k - 1
		for r >= 0 && (s[r] == ' ' || s[r] == '\t') {
			r -= 1
		}
		if r < 0 || !(is_ident_start(s[r]) || (s[r] >= '0' && s[r] <= '9')) {
			return true
		}
		operand_start = r
		for operand_start >= 0 &&
		    (is_ident_start(s[operand_start]) || (s[operand_start] >= '0' && s[operand_start] <= '9')) {
			operand_start -= 1
		}
		operand_start += 1
		continue
	}
	if is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9') {
		word_start := k
		for word_start >= 0 &&
		    (is_ident_start(s[word_start]) || (s[word_start] >= '0' && s[word_start] <= '9')) {
			word_start -= 1
		}
		switch s[word_start + 1:k + 1] {
		case "if", "unless", "while", "until", "and", "or", "not",
		     "then", "do", "else", "elsif", "when", "case", "begin",
		     "rescue", "ensure":
			return true // expression keyword: pattern in condition/body
		}
		return false // command-call argument / return hash
	}
	return true
	}
}

// ruby_scan_local_assignments records the locals masked code s
// brings into scope: assignments (plain, operator, and multiple),
// def/block/lambda parameters, `for` variables, `rescue ... =>`
// bindings, pattern-matching captures (`case/in`, one-line `in`
// and `=>`), and assignments inside string interpolation. Scope frames opened and closed inside s truncate
// their locals at the close (a helper's locals do not leak past
// its `end`), and a hard scope (def/class/module) hides outer
// locals while it is open; frames still open at the end of s leave
// their entries for the caller (the tracker) to keep. The result
// reports the first hard/block opener so the tracker can tell
// assignments before it (enclosing scope) from those after.
@(private)
ruby_scan_local_assignments :: proc(s: string, set: ^Ruby_Local_Set) -> Ruby_Local_Scan_Result {
	result := Ruby_Local_Scan_Result{opener_pos = -1}
	frames := make([dynamic]Ruby_Local_Scan_Frame, 0, 8, context.temp_allocator)
	depth := 0
	statement_start := true
	pending_loops := make([dynamic]Ruby_Pending_Loop, 0, 4, context.temp_allocator)
	bracket_depth := 0 // ()/[] nesting; {} scopes ride depth instead
	prev_word := ""
	prev_char := byte(0) // last non-space byte before the cursor

	// pending_loop_innermost reports whether the innermost open
	// scope is a loop awaiting its body separator at the current
	// bracket nesting, so a `do`/`then`/`;` here belongs to it.
	pending_loop_innermost :: proc(
		pending: [dynamic]Ruby_Pending_Loop,
		depth, bracket_depth: int,
	) -> bool {
		if len(pending) == 0 {
			return false
		}
		top := pending[len(pending) - 1]
		return top.depth_before == depth - 1 && top.bracket_depth == bracket_depth
	}

	push_frame :: proc(
		frames: ^[dynamic]Ruby_Local_Scan_Frame,
		set: ^Ruby_Local_Set,
		depth: int,
		truncate, hard: bool,
		opener_pos := -1,
	) {
		append(frames, Ruby_Local_Scan_Frame{
			depth_before      = depth,
			base_len          = len(set.entries),
			prev_visible_from = set.visible_from,
			truncate          = truncate,
			opener_pos        = opener_pos,
			opener_hard       = hard,
		})
		if hard {
			set.visible_from = len(set.entries)
		}
	}
	pop_frames :: proc(
		frames: ^[dynamic]Ruby_Local_Scan_Frame,
		set: ^Ruby_Local_Set,
		depth: int,
	) {
		for len(frames) > 0 && frames[len(frames) - 1].depth_before >= depth {
			frame := frames[len(frames) - 1]
			resize(frames, len(frames) - 1)
			if frame.truncate {
				resize(&set.entries, frame.base_len)
			}
			set.visible_from = frame.prev_visible_from
		}
	}

	i := 0
	for i < len(s) {
		c := s[i]
		if c == '#' && i + 1 < len(s) && s[i + 1] == '{' &&
		   (i == 0 || s[i - 1] == '"' || s[i - 1] == '`' || s[i - 1] == '/' ||
		    s[i - 1] == '{') {
			// String interpolation fragment (a literal
			// continuation line, or an unmasked literal):
			// assignments inside bind in the enclosing
			// scope (`"#{total = 10; total %q+1}"` is
			// modulo). The frame is soft — its locals
			// survive the closing `}`, which pops it
			// through the brace handling below. A `#`
			// elsewhere is comment text and assigns
			// nothing.
			push_frame(&frames, set, depth, false, false, -1)
			depth += 1
			i += 2
			statement_start = true
			prev_word = ""
			prev_char = '{'
			continue
		}
		if c == '#' {
			break // comment text assigns nothing
		}
		if c == ' ' || c == '\t' || c == '\r' {
			i += 1
			continue
		}
		if c == ';' {
			// A loop body starts at its `;`: a later `do` in
			// the body is a method-call block.
			if pending_loop_innermost(pending_loops, depth, bracket_depth) {
				resize(&pending_loops, len(pending_loops) - 1)
			}
			// An endless def's scope ends with its segment:
			// locals bound in its body do not leak past it.
			for len(frames) > 0 && frames[len(frames) - 1].endless {
				frame := frames[len(frames) - 1]
				resize(&frames, len(frames) - 1)
				resize(&set.entries, frame.base_len)
				set.visible_from = frame.prev_visible_from
				depth = frame.depth_before
			}
			statement_start = true
			prev_word = ""
			prev_char = c
			i += 1
			continue
		}
		if c == '{' {
			// A brace after a value/method name is a block; after
			// an operator or keyword it is a hash. Only a block
			// scopes its locals.
			is_block := prev_char == ')' || prev_char == ']' || prev_char == '?' ||
				prev_char == '!' || prev_char == '0' ||
				(len(prev_word) > 0 && !ruby_is_keyword(prev_word))
			if is_block && result.opener_pos < 0 {
				result.opener_pos = i
				result.opener_hard = false
			}
			push_frame(&frames, set, depth, is_block, false, i if is_block else -1)
			depth += 1
			statement_start = true
			prev_word = ""
			prev_char = c
			i += 1
			// Block parameters: `{ |args| ... }`.
			j := i
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if is_block && j < len(s) && s[j] == '|' &&
			   !(j + 1 < len(s) && s[j + 1] == '|') {
				if end := strings.index_byte(s[j + 1:], '|'); end >= 0 {
					ruby_record_param_list(s[j + 1:j + 1 + end], j + 1, set)
					i = j + 1 + end + 1
					prev_char = '|'
				}
			}
			continue
		}
		if c == '}' {
			depth -= 1
			pop_frames(&frames, set, depth)
			for len(pending_loops) > 0 &&
			    pending_loops[len(pending_loops) - 1].depth_before >= depth {
				resize(&pending_loops, len(pending_loops) - 1)
			}
			statement_start = false
			prev_word = ""
			prev_char = c
			i += 1
			continue
		}
		if c == '-' && i + 1 < len(s) && s[i + 1] == '>' {
			// Lambda parameters: `->(args) { }`, `-> args { }`.
			// Open the lambda scope before recording its
			// parameters: recording them first put them in the
			// enclosing scope, so the body frame's base count
			// included them and closing the lambda kept them
			// alive (`fn = ->(caveats) { caveats }` then made a
			// following `caveats %q{` read as modulo, hiding the
			// checksum). An outer binding of the same name is
			// already in the set and survives the truncation.
			if result.opener_pos < 0 {
				result.opener_pos = i
				result.opener_hard = false
			}
			push_frame(&frames, set, depth, true, false, i)
			j := i + 2
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if j < len(s) && s[j] == '(' {
				end := ruby_masked_matching_paren(s, j)
				ruby_record_param_list(s[j + 1:end], j + 1, set)
				if end >= len(s) {
					for k := j; k < len(s); k += 1 {
						if s[k] == '(' {
							result.pending_param_depth += 1
						} else if s[k] == ')' {
							result.pending_param_depth -= 1
						}
					}
				}
				i = end + 1 if end < len(s) else len(s)
			} else if j < len(s) && is_ident_start(s[j]) {
				end := j
				for end < len(s) && (is_ident_start(s[end]) || (s[end] >= '0' && s[end] <= '9')) {
					end += 1
				}
				ruby_local_set_add(set, s[j:end], j)
				i = end
			} else {
				i += 2
			}
			statement_start = false
			prev_word = ""
			prev_char = ')'
			continue
		}
		if !is_ident_start(c) {
			if c == '=' && i + 1 < len(s) && s[i + 1] == '>' &&
			   ruby_pattern_arrow_context(s, i, bracket_depth) {
				// One-line pattern matching (`10 => total`)
				// binds its captures with no assignment
				// operator. Record them without consuming
				// the pattern: the main scan walks it as
				// ordinary tokens, which bind nothing
				// further. Hash rockets are excluded by
				// the context check; `rescue => e` never
				// reaches here (the rescue case jumps
				// past its binding).
				ruby_record_pattern_captures(s, i + 2, set)
			}
			if c == '(' && statement_start {
				if end, ok := ruby_try_multiple_assignment(s, i, set); ok {
					i = end
					statement_start = false
					prev_word = ""
					prev_char = '='
					continue
				}
			}
			if c == '(' || c == '[' {
				bracket_depth += 1
			} else if c == ')' || c == ']' {
				bracket_depth -= 1
			}
			if c == '(' || c == '[' || c == ',' || c == '=' {
				statement_start = c != ','
			} else if c != '.' && c != ':' {
				statement_start = false
			}
			prev_word = ""
			prev_char = c
			i += 1
			continue
		}
		// Identifier or keyword token.
		start := i
		for i < len(s) && (is_ident_start(s[i]) || (s[i] >= '0' && s[i] <= '9')) {
			i += 1
		}
		word := s[start:i]
		suffix := byte(0)
		if i < len(s) && (s[i] == '?' || (s[i] == '!' && !(i + 1 < len(s) && s[i + 1] == '='))) {
			suffix = s[i]
			i += 1
		}
		// A receiver dot may be spaced (`obj. end` is still a
		// method name); '@'/'$'/':' qualify only glued
		// (`key: begin` is a hash value, not a symbol).
		glued_prev := start > 0 && prev_char != 0 &&
			(prev_char == '.' || s[start - 1] == '@' ||
			 s[start - 1] == '$' || s[start - 1] == ':')
		// A label (`total: 1`) names a key; `::` is a constant path.
		is_label := suffix == 0 && i < len(s) && s[i] == ':' &&
			!(i + 1 < len(s) && s[i + 1] == ':')
		if glued_prev || is_label {
			statement_start = false
			// A qualified method name or label is not the
			// keyword it spells: `obj.then if true` must not
			// leave prev_word="then" to make the modifier
			// `if` an expression opener.
			prev_word = ""
			prev_char = s[i - 1]
			continue
		}
		switch word {
		case "def", "class", "module":
			if suffix != 0 {
				break
			}
			if result.opener_pos < 0 {
				result.opener_pos = start
				result.opener_hard = true
			}
			push_frame(&frames, set, depth, true, true, start)
			depth += 1
			if word == "def" {
				// Skip the method name (receiver-qualified and
				// operator/setter forms included), then record
				// its parameters as locals of the new scope.
				j := i
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				// Receiver: `self.`, `Foo::Bar.`, `obj.`
				for {
					k := j
					for k < len(s) && (is_ident_start(s[k]) || (s[k] >= '0' && s[k] <= '9')) {
						k += 1
					}
					if k + 1 < len(s) && s[k] == ':' && s[k + 1] == ':' {
						j = k + 2
						continue
					}
					if k < len(s) && s[k] == '.' && k > j {
						j = k + 1
						continue
					}
					break
				}
				// Method name token.
				for j < len(s) && (is_ident_start(s[j]) || (s[j] >= '0' && s[j] <= '9')) {
					j += 1
				}
				for j < len(s) && strings.contains_rune("?!<>=[]+-*/%&|^~`", rune(s[j])) {
					j += 1
				}
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == '(' {
					end := ruby_masked_matching_paren(s, j)
					ruby_record_param_list(s[j + 1:end], j + 1, set)
					if end >= len(s) {
						for k := j; k < len(s); k += 1 {
							if s[k] == '(' {
								result.pending_param_depth += 1
							} else if s[k] == ')' {
								result.pending_param_depth -= 1
							}
						}
					}
					i = end + 1 if end < len(s) else len(s)
				} else if j < len(s) && s[j] != ';' && s[j] != '=' {
					// Bare parameters run to the segment end;
					// an endless `=` was excluded above, so
					// `=` here assigns a default.
					end := j
					for end < len(s) && s[end] != ';' {
						end += 1
					}
					ruby_record_param_list(s[j:end], j, set)
					i = end
				} else {
					i = j
				}
			}
			if word == "def" {
				j := i
				for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
					j += 1
				}
				if j < len(s) && s[j] == '=' &&
				   !(j + 1 < len(s) && (s[j + 1] == '=' || s[j + 1] == '~' || s[j + 1] == '>')) {
					frames[len(frames) - 1].endless = true
				}
			}
			statement_start = true
			prev_word = word
			prev_char = s[i - 1] if i > start else c
			continue
		case "do":
			// A while/until/for separator `do` opens no block,
			// including a loop nested under another opener
			// (`if true then while false do`); `do |x|` always
			// does, as does a `do` before the loop, after its
			// `then`/`;`, or inside its parenthesized
			// condition (`while (items.each do end) do`).
			j := i
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			has_params := j < len(s) && s[j] == '|' &&
				!(j + 1 < len(s) && s[j + 1] == '|')
			separator := !has_params &&
				pending_loop_innermost(pending_loops, depth, bracket_depth)
			if separator {
				resize(&pending_loops, len(pending_loops) - 1)
			} else {
				if result.opener_pos < 0 {
					result.opener_pos = start
					result.opener_hard = false
				}
				push_frame(&frames, set, depth, true, false, start)
				depth += 1
				if has_params {
					if end := strings.index_byte(s[j + 1:], '|'); end >= 0 {
						ruby_record_param_list(s[j + 1:j + 1 + end], j + 1, set)
						i = j + 1 + end + 1
					}
				}
			}
			statement_start = true
			prev_word = word
			prev_char = s[i - 1]
			continue
		case "if", "unless", "while", "until", "case", "begin", "for":
			// `return if true` / `yield while true` are modifier
			// guards, not block expressions.
			modifier_guard := (prev_word == "return" || prev_word == "yield") &&
				(word == "if" || word == "unless" ||
				 word == "while" || word == "until")
			// A predicate suffix (`enabled? if true`) is a
			// value, so the keyword is a modifier; only a
			// ternary '?' puts it in expression position.
			question_j := start - 1
			for question_j >= 0 && (s[question_j] == ' ' || s[question_j] == '\t') {
				question_j -= 1
			}
			ternary_question := prev_char == '?' && question_j >= 0 &&
				s[question_j] == '?' &&
				!ruby_question_is_predicate_suffix(s, question_j)
			// Likewise a bang suffix (`foo! if true`) is a
			// value; only a negation '!' opens an expression.
			negation_bang := prev_char == '!' && question_j >= 0 &&
				s[question_j] == '!' &&
				!(question_j > 0 && (is_ident_start(s[question_j - 1]) ||
					(s[question_j - 1] >= '0' && s[question_j - 1] <= '9') ||
					s[question_j - 1] == '?' || s[question_j - 1] == '!'))
			expr_position := !modifier_guard && (statement_start || prev_char == '=' ||
				prev_char == '(' || prev_char == '[' || prev_char == '{' ||
				prev_char == ',' || prev_char == '|' || prev_char == '&' ||
				negation_bang || ternary_question || prev_char == ':' ||
				prev_word == "then" || prev_word == "do" || prev_word == "else" ||
				prev_word == "elsif" || prev_word == "when" || prev_word == "return" ||
				prev_word == "yield" || prev_word == "and" || prev_word == "or" ||
				prev_word == "not" || prev_word == "in" || prev_word == "rescue" ||
				prev_word == "ensure")
			if expr_position && suffix == 0 {
				if word == "while" || word == "until" || word == "for" {
					append(&pending_loops, Ruby_Pending_Loop{
						depth_before  = depth,
						bracket_depth = bracket_depth,
					})
				}
				push_frame(&frames, set, depth, false, false)
				depth += 1
				if word == "for" {
					// `for a, b in ...`: the variables are
					// locals of the enclosing scope.
					j := i
					for j < len(s) {
						for j < len(s) && (s[j] == ' ' || s[j] == '\t' || s[j] == ',' ||
						                   s[j] == '(' || s[j] == ')' || s[j] == '*') {
							j += 1
						}
						if j >= len(s) || !is_ident_start(s[j]) {
							break
						}
						end := j
						for end < len(s) && (is_ident_start(s[end]) || (s[end] >= '0' && s[end] <= '9')) {
							end += 1
						}
						if s[j:end] == "in" {
							j = end
							break
						}
						ruby_local_set_add(set, s[j:end], j)
						j = end
					}
					i = j
				}
			}
			statement_start = word == "begin" || word == "else"
			prev_word = word
			prev_char = s[i - 1]
			continue
		case "end":
			if suffix == 0 {
				depth -= 1
				pop_frames(&frames, set, depth)
				for len(pending_loops) > 0 &&
				    pending_loops[len(pending_loops) - 1].depth_before >= depth {
					resize(&pending_loops, len(pending_loops) - 1)
				}
			}
			statement_start = false
			prev_word = word
			prev_char = s[i - 1]
			continue
		case "in":
			if suffix == 0 {
				// Pattern clause (`case value; in total`,
				// one-line `value in total`): captures bind
				// in the enclosing scope with no assignment
				// operator, so `total %q+1` in the clause
				// body is modulo. `for a in list` never
				// reaches here (the for case jumps past
				// its `in`). Record without consuming the
				// pattern; the main scan walks it as
				// ordinary tokens.
				ruby_record_pattern_captures(s, i, set)
			}
		case "then", "else", "elsif", "when", "rescue", "ensure":
			if word == "then" &&
			   pending_loop_innermost(pending_loops, depth, bracket_depth) {
				// The loop body starts: a later `do` in the
				// body is a method-call block.
				resize(&pending_loops, len(pending_loops) - 1)
			}
			if word == "rescue" {
				// `rescue => e`, `rescue StandardError => e`, and
				// `rescue Foo, Bar::Baz => e` all bind e: scan the
				// optional exception-class list (class names,
				// `::` paths, commas, a splat) up to the `=>`.
				// Any other syntax ends the scan with no binding,
				// so a modifier rescue's hash argument
				// (`x = foo rescue bar(k => v)`) binds nothing:
				// the `(` after `bar` is not class-list syntax.
				// Without the binding, `total %q+1` in the rescue
				// body read as an unterminated percent literal
				// and swallowed the directives after the helper.
				j := i
				binding := -1 // index just past a binding `=>`
				expect_class := false // a comma was just consumed
				for {
					for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
						j += 1
					}
					if j + 1 < len(s) && s[j] == '=' && s[j + 1] == '>' {
						if !expect_class {
							binding = j + 2
						}
						break
					}
					// One exception class: `[*] [::] Name (::Name)*`.
					if j < len(s) && s[j] == '*' {
						j += 1
						for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
							j += 1
						}
					}
					if j + 1 < len(s) && s[j] == ':' && s[j + 1] == ':' {
						j += 2
					}
					if j >= len(s) || !is_ident_start(s[j]) {
						break
					}
					valid := true
					for {
						for j < len(s) && (is_ident_start(s[j]) || (s[j] >= '0' && s[j] <= '9')) {
							j += 1
						}
						if j + 1 < len(s) && s[j] == ':' && s[j + 1] == ':' {
							if j + 2 < len(s) && is_ident_start(s[j + 2]) {
								j += 2
								continue
							}
							valid = false
						}
						break
					}
					if !valid {
						break
					}
					expect_class = false
					for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
						j += 1
					}
					if j < len(s) && s[j] == ',' {
						j += 1
						expect_class = true
						continue
					}
					if j + 1 < len(s) && s[j] == '=' && s[j + 1] == '>' {
						binding = j + 2
					}
					break
				}
				if binding >= 0 {
					j = binding
					for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
						j += 1
					}
					if j < len(s) && is_ident_start(s[j]) {
						end := j
						for end < len(s) && (is_ident_start(s[end]) || (s[end] >= '0' && s[end] <= '9')) {
							end += 1
						}
						ruby_local_set_add(set, s[j:end], j)
						i = end
					}
				}
			}
			statement_start = true
			prev_word = word
			prev_char = s[i - 1]
			continue
		}
		if ruby_is_keyword(word) || suffix != 0 {
			statement_start = false
			prev_word = word
			prev_char = s[i - 1]
			continue
		}
		// Multiple assignment at a statement start:
		// `a, (b, c), *d = ...` binds every name on the left.
		if statement_start {
			if end, ok := ruby_try_multiple_assignment(s, start, set); ok {
				i = end
				statement_start = false
				prev_word = ""
				prev_char = '='
				continue
			}
		}
		// Plain or operator assignment: `total = 1`, `total += 1`,
		// `total ||= 1` (but not `==`, `=~`, `=>`, `>=`).
		j := i
		for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
			j += 1
		}
		assigned := false
		if j < len(s) && s[j] == '=' {
			next := s[j + 1] if j + 1 < len(s) else byte(0)
			assigned = next != '=' && next != '~' && next != '>'
		} else if j + 1 < len(s) && s[j + 1] == '=' {
			switch s[j] {
			case '+', '-', '*', '/', '%', '|', '&', '^':
				assigned = true
			case '<', '>':
				assigned = j + 2 < len(s) && s[j + 2] == '='
			}
		} else if j + 2 < len(s) && s[j + 2] == '=' {
			// `||=`, `&&=`, `**=`, `<<=`, `>>=`
			assigned = (s[j] == '|' && s[j + 1] == '|') ||
				(s[j] == '&' && s[j + 1] == '&') ||
				(s[j] == '*' && s[j + 1] == '*') ||
				(s[j] == '<' && s[j + 1] == '<') ||
				(s[j] == '>' && s[j + 1] == '>')
		}
		if assigned {
			ruby_local_set_add(set, word, start)
		}
		statement_start = false
		prev_word = word
		prev_char = s[i - 1]
	}
	openers := make([dynamic]Ruby_Local_Opener, 0, len(frames), context.temp_allocator)
	for frame in frames {
		if frame.truncate && frame.opener_pos >= 0 {
			append(&openers, Ruby_Local_Opener{pos = frame.opener_pos, hard = frame.opener_hard, depth = frame.depth_before})
		}
	}
	result.openers = openers[:]
	return result
}

// ruby_try_multiple_assignment parses a multiple-assignment left
// side at s[start] (`a, b = ...`, `a, (b, c) = ...`, `*a = ...`),
// recording its names and returning the index just past the `=`
// when the shape matches. A lone name is left to the plain
// assignment check, so a method argument list (`foo(a, b)`) binds
// nothing here.
@(private)
ruby_try_multiple_assignment :: proc(s: string, start: int, set: ^Ruby_Local_Set) -> (int, bool) {
	if s[start] == '(' {
		// Parenthesized left side: `(a, b) = ...`.
		end := ruby_masked_matching_paren(s, start)
		if end >= len(s) {
			return start, false
		}
		j := end + 1
		for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
			j += 1
		}
		if j >= len(s) || s[j] != '=' ||
		   (j + 1 < len(s) && (s[j + 1] == '=' || s[j + 1] == '~' || s[j + 1] == '>')) {
			return start, false
		}
		ruby_record_param_list(s[start + 1:end], start + 1, set)
		return j + 1, true
	}
	names := make([dynamic]Ruby_Local_Entry, 0, 4, context.temp_allocator)
	i := start
	commas := 0
	for {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i < len(s) && s[i] == '*' {
			i += 1
			for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
				i += 1
			}
		}
		if i < len(s) && s[i] == '(' {
			end := ruby_masked_matching_paren(s, i)
			if end >= len(s) {
				return start, false
			}
			inner: Ruby_Local_Set
			ruby_local_set_seed(&inner, nil)
			ruby_record_param_list(s[i + 1:end], i + 1, &inner)
			for entry in inner.entries {
				append(&names, entry)
			}
			i = end + 1
		} else if i < len(s) && is_ident_start(s[i]) {
			end := i
			for end < len(s) && (is_ident_start(s[end]) || (s[end] >= '0' && s[end] <= '9')) {
				end += 1
			}
			if ruby_is_keyword(s[i:end]) {
				return start, false
			}
			append(&names, Ruby_Local_Entry{name = s[i:end], pos = i})
			i = end
		} else {
			return start, false
		}
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
		if i < len(s) && s[i] == ',' {
			commas += 1
			i += 1
			// A trailing comma (`a, = ...`) ends the list.
			j := i
			for j < len(s) && (s[j] == ' ' || s[j] == '\t') {
				j += 1
			}
			if j < len(s) && s[j] == '=' {
				i = j
				break
			}
			continue
		}
		break
	}
	if commas == 0 {
		return start, false
	}
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i >= len(s) || s[i] != '=' ||
	   (i + 1 < len(s) && (s[i + 1] == '=' || s[i + 1] == '~' || s[i + 1] == '>')) {
		return start, false
	}
	for entry in names {
		ruby_local_set_add(set, entry.name, entry.pos)
	}
	return i + 1, true
}

// ruby_prefix_has_local reports whether name is a known local at
// the end of prefix: either in locals (assigned on earlier lines,
// tracked by the caller) or brought into scope by prefix itself
// (`q = 2; total = 10; unused = total %q+1`). The prefix is masked
// first so assignments inside literals do not count; masking a
// percent literal there re-enters this check on a shorter prefix.
// ruby_record_interpolation_locals records locals bound inside
// string/regexp/percent-literal interpolation in original
// (unmasked) code s: `"#{total = 10; ...}"` binds total in the
// enclosing scope, but masking the literal blanks the whole
// interpolation, so a masked scan never sees the assignment
// and a later `total %q+1` read as a percent literal. Single-
// quoted literals do not interpolate and bind nothing. Nested
// interpolations recurse. Positions recorded are offset by
// base (the position of s in the caller's segment), so they
// compare directly against the segment's opener positions:
// recording them relative to the interpolation body placed a
// block-local binding (`each do "#{caveats = 10}"`) before the
// block opener, leaking it into the parent frame past `end`.
@(private)
ruby_record_interpolation_locals :: proc(s: string, locals: []string, set: ^Ruby_Local_Set, base: int = 0) {
	i := 0
	for i < len(s) {
		c := s[i]
		switch {
		case c == '#':
			return // comment: nothing after it binds
		case c == '$' && i + 1 < len(s):
			i += 2 // $' $" $` and friends open no literal
		case c == '\'':
			// Single-quoted: no interpolation.
			i += 1
			for i < len(s) && s[i] != '\'' {
				if s[i] == '\\' {
					i += 1
				}
				i += 1
			}
			i += 1
		case c == '"' || c == '`':
			i = ruby_scan_interpolating_literal(s, i + 1, c, locals, set, base)
		case c == '%':
			end := percent_literal_end_depth(s, i, 0, locals)
			if end < 0 {
				i += 1 // modulo
				continue
			}
			letter := byte(0)
			if i + 1 < len(s) && is_ident_start(s[i + 1]) {
				letter = s[i + 1]
			}
			if ruby_percent_interpolating(letter) {
				ruby_record_interpolation_bodies(s[i:end], locals, set, base + i)
			}
			i = end
		case c == '/':
			end := regexp_literal_end_depth(s, i, 0, locals)
			if end < 0 {
				i += 1 // division
				continue
			}
			ruby_record_interpolation_bodies(s[i:end], locals, set, base + i)
			i = end
		case:
			i += 1
		}
	}
}

// ruby_scan_interpolating_literal scans a double-quoted or
// backtick literal body starting at s[pos] (just past the
// opening quote), records interpolation bindings, and returns
// the index just past the closing quote (or len(s)).
@(private)
ruby_scan_interpolating_literal :: proc(
	s: string,
	pos: int,
	quote: byte,
	locals: []string,
	set: ^Ruby_Local_Set,
	base: int = 0,
) -> int {
	i := pos
	for i < len(s) {
		switch s[i] {
		case '\\':
			i += 2
		case quote:
			return i + 1
		case '#':
			if i + 1 < len(s) && s[i + 1] == '{' {
				i = ruby_record_interpolation_body(s, i, locals, set, base)
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return len(s)
}

// ruby_record_interpolation_bodies records bindings from every
// `#{...}` inside literal text s (a percent/regexp literal,
// delimiters included).
@(private)
ruby_record_interpolation_bodies :: proc(s: string, locals: []string, set: ^Ruby_Local_Set, base: int = 0) {
	i := 0
	for i + 1 < len(s) {
		if s[i] == '\\' {
			i += 2
			continue
		}
		if s[i] == '#' && s[i + 1] == '{' {
			i = ruby_record_interpolation_body(s, i, locals, set, base)
			continue
		}
		i += 1
	}
}

// ruby_record_interpolation_body records the locals the
// interpolation at s[pos] (`#{`) binds and returns the index
// just past its closing `}` (or len(s) when unterminated, as
// in a prefix cut at the judged `%`).
@(private)
ruby_record_interpolation_body :: proc(
	s: string,
	pos: int,
	locals: []string,
	set: ^Ruby_Local_Set,
	base: int = 0,
) -> int {
	body_start := pos + 2
	// ruby_interp_end expects the position of the '#' and
	// returns just past the closing '}': passing body_start
	// skipped the body's first two bytes, so a leading hash
	// (`"#{ {}.size + (total = 10) }"`) closed the scan at the
	// hash's brace, before the binding.
	end, closed := ruby_interp_end(s, pos, locals)
	body_end := end - 1 if closed else end
	body := s[body_start:body_end]
	masked := strip_quoted_literals(body, context.temp_allocator, locals)
	// The masked scan records positions relative to the body;
	// shift the entries it added into segment coordinates.
	before := len(set.entries)
	_ = ruby_scan_local_assignments(masked, set)
	for k in before ..< len(set.entries) {
		if set.entries[k].pos >= 0 {
			set.entries[k].pos += base + body_start
		}
	}
	ruby_record_interpolation_locals(body, locals, set, base + body_start)
	return end
}

@(private)
ruby_prefix_has_local :: proc(prefix, name: string, locals: []string) -> bool {
	if ruby_locals_contains(locals, name) {
		return true
	}
	// Quick reject: with no assignment, parameter list, `for`,
	// pattern clause, or interpolation in the prefix, nothing
	// can have bound the name. This keeps the common
	// `caveats %q{...}` check from masking the line.
	if !strings.contains(prefix, "=") && !strings.contains(prefix, "|") &&
	   !strings.contains(prefix, "for ") && !strings.contains(prefix, "for\t") &&
	   !strings.contains(prefix, "in ") && !strings.contains(prefix, "in\t") &&
	   !strings.contains(prefix, "#{") {
		return false
	}
	masked := strip_quoted_literals(prefix, context.temp_allocator, locals)
	if ruby_masked_prefix_has_local(masked, name, locals) {
		return true
	}
	// Masking blanks interpolation bodies, so an assignment
	// inside one (`"#{total = 10; total %q+1}"`) is invisible
	// to the masked scan; extract those bindings from the
	// original prefix.
	if strings.contains(prefix, "#{") {
		set: Ruby_Local_Set
		ruby_local_set_seed(&set, locals)
		ruby_record_interpolation_locals(prefix, locals, &set)
		return ruby_local_set_contains(&set, name)
	}
	return false
}

// ruby_masked_prefix_has_local is ruby_prefix_has_local for a
// prefix the caller has already masked left-to-right
// (strip_quoted_literals, find_unquoted_comment_index): the
// assignment scan runs on the masked bytes in hand instead of
// remasking the whole prefix, whose percent or command-argument
// regexp literals would each re-enter this check on a shorter
// prefix — exponential in the number of such literals on the
// line (`values = [(note %q{x}), (note /x/), ...]` with note
// not a local). Scanning assignments in the masked prefix is
// linear per literal, so the whole line stays polynomial.
@(private)
ruby_masked_prefix_has_local :: proc(masked, name: string, locals: []string) -> bool {
	if ruby_locals_contains(locals, name) {
		return true
	}
	if !strings.contains(masked, "=") && !strings.contains(masked, "|") &&
	   !strings.contains(masked, "for ") && !strings.contains(masked, "for\t") &&
	   !strings.contains(masked, "in ") && !strings.contains(masked, "in\t") &&
	   !strings.contains(masked, "#{") {
		return false
	}
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, locals)
	_ = ruby_scan_local_assignments(masked, &set)
	return ruby_local_set_contains(&set, name)
}

// ruby_operand_local_override computes the
// operand-is-local verdict for a '%' or '/' at s[i] from the
// masked prefix the caller built while scanning s
// left-to-right, for percent_literal_end_depth's and
// regexp_literal_end_depth's override: -1 when no identifier
// operand precedes (the override is then irrelevant, and the
// recognizer falls back to its own prefix check), else 0/1.
// masked must hold the masked form of s[:i].
@(private)
ruby_operand_local_override :: proc(s: string, i: int, masked: string, locals: []string, interp: ^Ruby_Local_Set = nil) -> int {
	name, start, ok := ruby_local_operand_before(s, i)
	if !ok {
		return -1
	}
	// Bindings established inside interpolations of literals
	// the scanner already masked (`note = "#{total = 10}";
	// unused = total %q+1`): masking blanks the interpolation
	// body, so the masked-prefix scan cannot see them. The
	// scanner carries them alongside (interp, recorded as each
	// literal is masked) instead of remasking the prefix.
	if interp != nil && ruby_local_set_contains(interp, name) {
		return 1
	}
	if start > len(masked) {
		start = len(masked)
	}
	return 1 if ruby_masked_prefix_has_local(masked[:start], name, locals) else 0
}

// percent_literal_end returns the index just past a Ruby percent
// literal starting at s[i] == '%' (%q{...}, %w[...], %(...) etc.), or
// -1 when the '%' is not a literal opener (modulo, %=, format). Paired
// delimiters nest; a backslash escapes the next byte. An unterminated
// literal runs to the end of the line. Letter forms (%q, %Q, %w, %W,
// %i, %I, %r, %s, %x) need a non-alphanumeric delimiter. The bare
// %(...) form additionally needs a paired delimiter. Neither form is
// taken after an operand end (digit, quote, closing bracket), where
// '%' is the modulo/format operator instead: `10 %q+1` is modulo by
// the variable q, not a %q+...+ literal, and treating it as one
// retains '+' as an unmatched delimiter that hides following lines.
// An identifier operand counts only when it names a known local
// (locals, assigned on earlier lines, or an assignment earlier in
// s): `total %q+1` is modulo, `caveats %q{text}` is a literal.
percent_literal_end :: proc(s: string, i: int, locals: []string = nil) -> int {
	return percent_literal_end_depth(s, i, 0, locals)
}

@(private)
percent_literal_end_depth :: proc(s: string, i, depth: int, locals: []string, operand_local_override := -1) -> int {
	// A % in method-name position (`def %(other)`, `def
	// self.%(other)`, the `:%` symbol, `alias %`) names the
	// modulo operator method, not a percent literal: reading
	// `%(other)` as a literal left the parameter unrecorded,
	// so a later `other %q+1` opened a literal hiding the
	// sha256. Same position rule as the backtick operator;
	// `caveats %(text)` keeps its literal.
	if ruby_backtick_is_method_name(s, i) {
		return -1
	}
	j := i + 1
	if j >= len(s) {
		return -1
	}
	letter := false
	letter_byte: byte = 0
	switch s[j] {
	case 'q', 'Q', 'w', 'W', 'i', 'I', 'r', 's', 'x':
		letter = true
		letter_byte = s[j]
		j += 1
		if j >= len(s) {
			return -1
		}
	}
	open := s[j]
	if (open >= 'a' && open <= 'z') || (open >= 'A' && open <= 'Z') ||
	   (open >= '0' && open <= '9') || open == ' ' || open == '\t' || open == '_' {
		return -1
	}
	close: byte
	switch open {
	case '(':
		close = ')'
	case '[':
		close = ']'
	case '{':
		close = '}'
	case '<':
		close = '>'
	case:
		if !letter {
			return -1 // bare % needs a paired delimiter (%=, %/ are operators)
		}
		close = open
	}
	{
		// Percent after an operand end is modulo/format, letter
		// forms included: `10 %(3)`, `10 %q+1`, `"fmt" % (x)`,
		// `a) % (b)`. After a method name or operator it is a
		// string: `caveats %(text)`, `caveats %q{text}`. An
		// identifier is an operand only when it is a known
		// local: `total %q+1` after `total = 10` is modulo by
		// q, and taking %q+ as a literal opener would hide the
		// following lines (including a sha256) inside it.
		k := i - 1
		for k >= 0 && (s[k] == ' ' || s[k] == '\t') {
			k -= 1
		}
		if k >= 0 {
			p := s[k]
			if (p >= '0' && p <= '9') || p == '"' || p == '\'' || p == '`' ||
			   p == ')' || p == ']' || p == '}' {
				return -1
			}
			if ruby_sigil_operand_before(s, i) {
				return -1 // @total %q+1 is modulo
			}
			if name, _, ok := ruby_local_operand_before(s, i); ok &&
			   name[0] >= '0' && name[0] <= '9' {
				return -1 // numeric literal (0xff) is an operand: modulo
			}
			if operand_local_override >= 0 {
				// Caller scanning left-to-right already
				// judged the operand from its masked
				// prefix; remasking here recursed
				// exponentially (see
				// ruby_masked_prefix_has_local).
				if operand_local_override == 1 {
					return -1
				}
			} else if name, start, ok := ruby_local_operand_before(s, i); ok &&
			   ruby_prefix_has_local(s[:start], name, locals) {
				return -1
			}
		}
	}
	delim_depth := 1
	for k := j + 1; k < len(s); k += 1 {
		c := s[k]
		if c == '\\' {
			k += 1 // escaped byte cannot delimit (loop adds one more)
			continue
		}
		if depth < 64 && ruby_percent_interpolating(letter_byte) && c == '#' &&
		   k + 1 < len(s) && s[k + 1] == '{' {
			// Interpolation body is code: a delimiter inside a
			// nested string (%Q{#{helper("}")}}) is content,
			// not this literal's close, and the body's own
			// braces do not nest the delimiter depth.
			end, _ := ruby_interp_end_depth(s, k, depth + 1, locals)
			k = end - 1 // loop adds one more
			continue
		}
		if ruby_percent_interpolating(letter_byte) && c == '#' {
			if end := ruby_shorthand_interp_end(s, k); end > k {
				k = end - 1 // loop adds one more
				continue
			}
		}
		if close != open && c == open {
			delim_depth += 1
		} else if c == close {
			delim_depth -= 1
			if delim_depth == 0 {
				return k + 1
			}
		}
	}
	return len(s)
}

// regexp_literal_end returns the index just past a Ruby regexp
// literal starting at s[i] == '/', or -1 when the '/' is division.
// A slash opens a regexp only where an operand is expected: at the
// start, after an operator/opening delimiter, or after a keyword
// that takes an expression (return, if, ...). After an operand end
// (identifier, number, closing bracket, quote) it is division, so
// `a / b` is never masked. Escapes, character classes, and #{...}
// interpolation cannot close the literal; trailing option letters
// are consumed. An unterminated literal runs to the end of the line.
regexp_literal_end :: proc(s: string, i: int, locals: []string = nil) -> int {
	return regexp_literal_end_depth(s, i, 0, locals)
}

@(private)
regexp_literal_end_depth :: proc(s: string, i, depth: int, locals: []string, operand_local_override := -1) -> int {
	if ruby_sigil_operand_before(s, i) {
		return -1 // @total /x/ is division
	}
	k := i - 1
	for k >= 0 && (s[k] == ' ' || s[k] == '\t') {
		k -= 1
	}
	if k >= 0 {
		p := s[k]
		if is_ident_start(p) || (p >= '0' && p <= '9') {
			// Operand end unless the word is an expression keyword.
			start := k
			for start >= 0 && (is_ident_start(s[start]) || (s[start] >= '0' && s[start] <= '9')) {
				start -= 1
			}
			word := s[start + 1:k + 1]
			recv_pos := start
			for recv_pos >= 0 && (s[recv_pos] == ' ' || s[recv_pos] == '\t') {
				recv_pos -= 1
			}
			receiver := recv_pos >= 0 && (s[recv_pos] == '.' || (recv_pos >= 1 && s[recv_pos] == ':' && s[recv_pos - 1] == ':'))
			keywords := []string{"return", "yield", "super", "break", "next", "if", "elsif", "unless", "while", "until", "when", "case", "and", "or", "not"}
			is_keyword := false
			if !receiver {
				for kw in keywords {
					if word == kw {
						is_keyword = true
						break
					}
				}
			}
			if !is_keyword {
				// Command-style method call: `puts /{/` takes
				// the regexp as an argument. The word must be
				// a method name (lowercase, not a known local
				// -- `total /x/` with total assigned is
				// division), separated from the slash by
				// whitespace, and the slash must not be
				// followed by whitespace or '=' (`a / b` and
				// `a /= b` are division/assignment).
				command_arg := k + 1 < i && i + 1 < len(s) &&
					s[i + 1] != ' ' && s[i + 1] != '\t' && s[i + 1] != '=' &&
					word[0] >= 'a' && word[0] <= 'z' &&
					(receiver || !ruby_is_keyword(word))
				if command_arg {
					if receiver {
						// fall through: regexp literal
					} else if operand_local_override >= 0 {
						// Caller scanning left-to-right
						// already judged the operand
						// from its masked prefix;
						// remasking here recursed
						// exponentially through the
						// earlier command-argument
						// regexps (see
						// ruby_masked_prefix_has_local).
						if operand_local_override == 1 {
							return -1 // division by a known local
						}
					} else if ruby_prefix_has_local(s[:start + 1], word, locals) {
						return -1
					}
				} else {
					return -1
				}
			}
		} else if p == ')' || p == ']' || p == '}' || p == '"' || p == '\'' || p == '`' || p == '.' {
			return -1
		}
	}
	in_class := false
	class_first := false
	for j := i + 1; j < len(s); j += 1 {
		c := s[j]
		if c == '\\' {
			j += 1 // escaped byte cannot delimit (loop adds one more)
			class_first = false
			continue
		}
		if depth < 64 && c == '#' && j + 1 < len(s) && s[j + 1] == '{' {
			// Interpolation body is code: a slash or brace
			// inside a nested string (/#{helper("}")}/) is
			// content, not this literal's close.
			end, _ := ruby_interp_end_depth(s, j, depth + 1, locals)
			j = end - 1 // loop adds one more
			class_first = false
			continue
		}
		if !in_class && c == '#' {
			if end := ruby_shorthand_interp_end(s, j); end > j {
				j = end - 1 // loop adds one more
				class_first = false
				continue
			}
		}
		if in_class {
			if c == ']' && !class_first {
				in_class = false
			} else if !(class_first && c == '^') {
				class_first = false
			}
			continue
		}
		if c == '[' {
			in_class = true
			class_first = true
			continue
		}
		if c == '/' {
			end := j + 1
			for end < len(s) {
				o := s[end]
				if o == 'i' || o == 'm' || o == 'x' || o == 'o' || o == 'u' || o == 'n' || o == 's' || o == 'e' {
					end += 1
				} else {
					break
				}
			}
			return end
		}
	}
	return len(s)
}

// ruby_char_literal_end returns the index just past a Ruby
// character literal starting at s[i] == '?' (`?{`, `?\{`, `?'`,
// `?\u{...}`), or -1 when the '?' is not a character-literal
// opener. A '?' glued to an operand end is the ternary operator
// or a predicate-method suffix, so its following brace is a real
// hash/block brace (`cond?{a: 1}: b`, `items.any?{ |x| x }`),
// as is a '?' followed by whitespace (`cond ? {a: 1} : {}`).
// Unescaped alphanumeric literals (`?a`) are left alone: they
// carry no delimiter to mask, and masking one would eat the
// first letter of a ternary branch keyword (`cond ?begin : x`).
@(private)
ruby_char_literal_end :: proc(s: string, i: int) -> int {
	if i + 1 >= len(s) {
		return -1
	}
	if i > 0 {
		prev := s[i - 1]
		if is_ident_start(prev) || (prev >= '0' && prev <= '9') ||
		   prev == ')' || prev == ']' || prev == '}' ||
		   prev == '"' || prev == '\'' || prev == '`' || prev == '?' {
			return -1 // ternary operator / predicate suffix
		}
		if prev == '!' && i > 1 &&
		   (is_ident_start(s[i - 2]) || (s[i - 2] >= '0' && s[i - 2] <= '9') ||
		    s[i - 2] == '?' || s[i - 2] == '!') {
			return -1 // `foo!?{`: bang method, not negation
		}
	}
	next := s[i + 1]
	if next == ' ' || next == '\t' || next == '\r' || next == '\n' {
		return -1
	}
	if next != '\\' {
		if is_ident_start(next) || (next >= '0' && next <= '9') {
			return -1
		}
		return i + 2
	}
	// Escaped form: `?\{`, `?\n`, `?\\`, control/meta prefixes
	// (`?\C-a`, `?\M-\C-a`), and unicode/hex/octal escapes whose
	// braces or digits must not be read as code (`?\u{1F600}`).
	j := i + 2
	if j >= len(s) {
		return -1
	}
	for j < len(s) {
		if s[j] == 'c' {
			// Lowercase \c is a control prefix without a
			// dash (`?\c{` is one character literal; the
			// dash form `?\c-a` also occurs). Consume it
			// and judge the following byte as the body.
			j += 1
			if j < len(s) && s[j] == '-' {
				j += 1
			}
			if j < len(s) && s[j] == '\\' {
				j += 1 // `?\c\M-a`: chained prefix
				continue
			}
			break
		}
		if (s[j] == 'C' || s[j] == 'M') && j + 1 < len(s) && s[j + 1] == '-' {
			j += 2
			if j < len(s) && s[j] == '\\' {
				j += 1 // `?\C-\M-a`: the second prefix carries its own '\'
			}
			continue
		}
		break
	}
	if j >= len(s) {
		return len(s)
	}
	is_hex := proc(c: byte) -> bool {
		return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
	}
	switch s[j] {
	case 'u':
		if j + 1 < len(s) && s[j + 1] == '{' {
			if end := strings.index_byte(s[j + 2:], '}'); end >= 0 {
				return j + 2 + end + 1
			}
			return len(s)
		}
		k := j + 1
		for k < len(s) && k < j + 5 && is_hex(s[k]) {
			k += 1
		}
		return k
	case 'x':
		k := j + 1
		for k < len(s) && k < j + 3 && is_hex(s[k]) {
			k += 1
		}
		return k
	case '0', '1', '2', '3', '4', '5', '6', '7':
		k := j
		for k < len(s) && k < j + 3 && s[k] >= '0' && s[k] <= '7' {
			k += 1
		}
		return k
	}
	return j + 1
}

// ruby_after_completed_literal reports whether the token before
// s[i] is a literal that ended at last_literal_end (exclusive):
// the previous non-space byte lies inside that literal, so an
// operator-looking byte at i (`/`, `%`, a ternary `?`) follows a
// completed operand. The lookbehinds in regexp_literal_end /
// percent_literal_end / ruby_char_literal_end judge only that
// previous byte, which for `/a/ / 2`, `?/ / 2`, or `%q/a/ % 2`
// is the literal's own closing delimiter and reads as an opener
// context; tracking the completed literal separately keeps the
// division/modulo/ternary reading. An intervening operator or
// keyword (`/a/ + /b/`, `/a/ if /b/`) sits at or past
// last_literal_end and does not trigger the guard.
@(private)
ruby_after_completed_literal :: proc(s: string, i, last_literal_end: int) -> bool {
	if last_literal_end <= 0 {
		return false
	}
	j := i - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	return j >= 0 && j < last_literal_end
}

// ruby_backtick_is_method_name reports whether the backtick at
// s[i] names the backtick operator method rather than opening a
// command literal: after `def`/`alias`/`undef` (`def `(cmd)`),
// after a receiver dot (`def self.`(cmd)`), or as a symbol
// (:`). Treating a method-name backtick as a literal opener left
// it unterminated, swallowing the method's `end` and every
// following directive (the checksum included) as literal content.
@(private)
ruby_backtick_is_method_name :: proc(s: string, i: int) -> bool {
	j := i - 1
	for j >= 0 && (s[j] == ' ' || s[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return false
	}
	if s[j] == '.' {
		return true
	}
	if s[j] == ':' && j == i - 1 && !(j > 0 && s[j - 1] == ':') {
		return true // symbol :`
	}
	if !is_ident_start(s[j]) && !(s[j] >= '0' && s[j] <= '9') {
		return false
	}
	start := j
	for start >= 0 && (is_ident_start(s[start]) || (s[start] >= '0' && s[start] <= '9')) {
		start -= 1
	}
	start += 1
	if start > 0 {
		switch s[start - 1] {
		case '.', '@', '$', ':':
			return false // qualified name, not the keyword
		}
	}
	switch s[start:j + 1] {
	case "def", "alias", "undef":
		return true
	}
	return false
}

// ruby_literal_interp_comment_index returns the index of a '#'
// comment inside interpolation code within the literal whose
// body starts at body_start in s, or -1. The literal state is
// the caller's candidate for that literal; scanning stops at
// the comment, which runs to the physical line ending.
@(private)
ruby_literal_interp_comment_index :: proc(state: ^Ruby_Literal_State, s: string, body_start: int) -> int {
	_, _ = ruby_literal_continuation(state, s[body_start:])
	if state.interp_comment_found {
		return body_start + state.interp_comment_at
	}
	return -1
}

// find_unquoted_comment_index returns the byte index of the first '#' in `s`
// that is not enclosed within single/double/backtick quotes, a percent
// literal, a regexp literal, or a character literal (`?#`, `?'`),
// or -1 if none exists.
find_unquoted_comment_index :: proc(s: string, locals: []string = nil) -> int {
	last_literal_end := -1
	// masked mirrors strip_quoted_literals' masking of the
	// prefix scanned so far, so a percent or regexp literal's
	// operand verdict comes from the bytes in hand instead of
	// remasking the prefix (exponential with many such
	// literals; see ruby_masked_prefix_has_local).
	masked := make([]byte, len(s), context.temp_allocator)
	interp: Ruby_Local_Set
	ruby_local_set_seed(&interp, locals)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '$' {
			// Skip a complete global token before its second
			// byte can open a literal ($/, $", $`): masked to
			// the operand placeholder exactly as
			// strip_quoted_literals masks it, so the masked
			// prefix percent verdicts read stays in step.
			if end := ruby_global_var_end(s, i); end > i {
				for k := i; k < end; k += 1 {
					masked[k] = ' '
				}
				masked[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				masked[i] = c
			}
		} else if c == '?' && !ruby_after_completed_literal(s, i, last_literal_end) {
			if end := ruby_char_literal_end(s, i); end > i {
				for k := i; k < end; k += 1 {
					masked[k] = ' '
				}
				masked[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				masked[i] = c
			}
		} else if c == '"' || c == '\'' || (c == '`' && !ruby_backtick_is_method_name(s, i)) {
			// Skip the whole literal, interpolation and nested
			// strings included: a '#' inside a nested string
			// ("#{helper("#")}") is content, not a comment.
			end, _ := ruby_quoted_literal_end(s, i, locals)
			if c != '\'' {
				candidate := Ruby_Literal_State{active = true, open = c, close = c, depth = 1, quoted = true, interpolating = true, locals = locals}
				if comment_at := ruby_literal_interp_comment_index(&candidate, s, i + 1); comment_at >= 0 {
					return comment_at
				}
			}
			if c != '\'' {
				ruby_record_interpolation_bodies(s[i:end], locals, &interp)
			}
			for k := i; k < end; k += 1 {
				masked[k] = ' '
			}
			masked[end - 1] = '0'
			last_literal_end = end
			i = end - 1
		} else if c == '%' && !ruby_after_completed_literal(s, i, last_literal_end) {
			override := ruby_operand_local_override(s, i, string(masked[:i]), locals, &interp)
			if end := percent_literal_end_depth(s, i, 0, locals, override); end > i {
				letter, open, close, body_start := ruby_percent_opener(s, i)
				if ruby_percent_interpolating(letter) {
					candidate := Ruby_Literal_State{active = true, open = open, close = close, depth = 1, interpolating = true, locals = locals}
					if comment_at := ruby_literal_interp_comment_index(&candidate, s, body_start); comment_at >= 0 {
						return comment_at
					}
					ruby_record_interpolation_bodies(s[i:end], locals, &interp)
				}
				if letter == 'r' && ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], &interp, i)
				}
				for k := i; k < end; k += 1 {
					masked[k] = ' '
				}
				masked[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				masked[i] = c
			}
		} else if c == '/' && !ruby_after_completed_literal(s, i, last_literal_end) {
			// Judge the operand from the masked prefix
			// already built, as for percent literals above:
			// regexp_literal_end remasking it recursed
			// exponentially in the number of earlier
			// command-argument regexps (`(note /x/)` repeated).
			override := ruby_operand_local_override(s, i, string(masked[:i]), locals, &interp)
			if end := regexp_literal_end_depth(s, i, 0, locals, override); end > i {
				candidate := Ruby_Literal_State{active = true, open = '/', close = '/', depth = 1, regexp = true, interpolating = true, locals = locals}
				if comment_at := ruby_literal_interp_comment_index(&candidate, s, i + 1); comment_at >= 0 {
					return comment_at
				}
				ruby_record_interpolation_bodies(s[i:end], locals, &interp)
				if ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], &interp, i)
				}
				for k := i; k < end; k += 1 {
					masked[k] = ' '
				}
				masked[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				masked[i] = c
			}
		} else if c == '#' {
			return i
		} else {
			masked[i] = c
		}
	}
	return -1
}

// strip_quoted_literals replaces characters inside single/double/
// backtick quotes, percent literals (%q{...} etc.), regexp
// literals, and character literals (`?{`, `?\{`) with spaces,
// preserving string length and token boundaries for outer
// parsing. The literal's final byte becomes a `0` operand
// placeholder instead of a space: the masked text must keep
// telling a literal operand apart from real whitespace, or
// `value =   begin` (three real spaces) reads like a masked
// literal intervening before a modifier keyword and the assigned
// block is missed, while `value = "x" if true` must keep its
// postfix reading. With the placeholder the latter masks to
// `value =    0 if true` and the former stays visibly spaced. Percent, regexp, and backtick literals must be
// masked too: `caveats %q{Use <<EOS}`, `pattern = /<<EOS/`, and
// a backtick command holding <<EOS are literal content, and an
// unmasked <<EOS would queue a phantom heredoc that swallows the
// cask's real url line. A character literal's brace likewise
// opens no scope, while a real hash/block brace after a ternary
// or predicate `?` stays visible. A heredoc delimiter itself
// (<<`EOS`) still leaves << visible, and the heredoc scanners
// read the delimiter from the original text.
strip_quoted_literals :: proc(s: string, allocator := context.temp_allocator, locals: []string = nil) -> string {
	bytes := make([]byte, len(s), allocator)
	last_literal_end := -1
	interp: Ruby_Local_Set
	ruby_local_set_seed(&interp, locals)

	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if c == '$' {
			// Mask a complete global token to the operand
			// placeholder: its second byte must not be read
			// as a literal opener ($/, $", $'), a heredoc
			// shift ($<<EOS is $< compared with EOS, not a
			// heredoc), or a scope keyword ($begin), and the
			// placeholder keeps a following '/' division,
			// '%' modulo, and '?' ternary.
			if end := ruby_global_var_end(s, i); end > i {
				for k := i; k < end; k += 1 {
					bytes[k] = ' '
				}
				bytes[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				bytes[i] = c
			}
		} else if c == '?' && !ruby_after_completed_literal(s, i, last_literal_end) {
			if end := ruby_char_literal_end(s, i); end > i {
				for k := i; k < end; k += 1 {
					bytes[k] = ' '
				}
				bytes[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				bytes[i] = c
			}
		} else if c == '"' || c == '\'' || (c == '`' && !ruby_backtick_is_method_name(s, i)) {
			// Mask the whole literal, interpolation and nested
			// strings included: in "#{helper("{")}" the inner
			// "{" is string content, and leaving it visible
			// added a phantom scope level that kept helper
			// exclusion active past the helper's `end`. Real
			// hash/block braces outside literals stay visible.
			// An unterminated literal masks to the end of the
			// line, its placeholder on the final byte.
			end, _ := ruby_quoted_literal_end(s, i, locals)
			if c != '\'' {
				ruby_record_interpolation_bodies(s[i:end], locals, &interp)
			}
			for k := i; k < end; k += 1 {
				bytes[k] = ' '
			}
			bytes[end - 1] = '0' // operand placeholder (see above)
			last_literal_end = end
			i = end - 1
		} else if c == '%' && !ruby_after_completed_literal(s, i, last_literal_end) {
			// Judge the operand from the masked prefix
			// already built: percent_literal_end remasking
			// it recursed exponentially in the number of
			// earlier percent literals.
			override := ruby_operand_local_override(s, i, string(bytes[:i]), locals, &interp)
			if end := percent_literal_end_depth(s, i, 0, locals, override); end > i {
				letter := byte(0)
				if i + 1 < len(s) && is_ident_start(s[i + 1]) {
					letter = s[i + 1]
				}
				if ruby_percent_interpolating(letter) {
					ruby_record_interpolation_bodies(s[i:end], locals, &interp)
				}
				if letter == 'r' && ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], &interp, i)
				}
				for k := i; k < end; k += 1 {
					bytes[k] = ' '
				}
				bytes[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				bytes[i] = c
			}
		} else if c == '/' && !ruby_after_completed_literal(s, i, last_literal_end) {
			// Judge the operand from the masked prefix
			// already built, as for percent literals above:
			// regexp_literal_end remasking it recursed
			// exponentially in the number of earlier
			// command-argument regexps (`values = [(note
			// /x/), ...]` with note not a local).
			override := ruby_operand_local_override(s, i, string(bytes[:i]), locals, &interp)
			if end := regexp_literal_end_depth(s, i, 0, locals, override); end > i {
				ruby_record_interpolation_bodies(s[i:end], locals, &interp)
				if ruby_regexp_literal_binds_captures(s, i, end) {
					ruby_record_regexp_capture_names(s[i:end], &interp, i)
				}
				for k := i; k < end; k += 1 {
					bytes[k] = ' '
				}
				bytes[end - 1] = '0'
				last_literal_end = end
				i = end - 1
			} else {
				bytes[i] = c
			}
		} else {
			bytes[i] = c
		}
	}
	return string(bytes)
}

// ruby_has_do_token reports whether s carries a standalone `do`
// keyword: bounded before as in ruby_do_boundary_before (so both
// `cask("app")do` and the masked `cask "app"do`, whose token
// literal leaves a `0` placeholder glued to the `do`, count) and
// after by the end of the line, whitespace, a block-parameter
// `|`, or `;`. A longer identifier merely containing the letters
// (`undo`, `dodo`) does not count.
@(private)
ruby_has_do_token :: proc(s: string) -> bool {
	for i in 0 ..< len(s) - 1 {
		if s[i] != 'd' || s[i + 1] != 'o' {
			continue
		}
		before_ok := ruby_do_boundary_before(s, i)
		after := i + 2
		after_ok := after == len(s) || s[after] == ' ' || s[after] == '\t' ||
			s[after] == '|' || s[after] == ';'
		if before_ok && after_ok {
			return true
		}
	}
	return false
}

is_ruby_block_opener :: proc(unquoted: string) -> bool {
	if ruby_has_do_token(ruby_blank_method_names(unquoted)) {
		return true
	}
	if strings.has_prefix(unquoted, "def ") || strings.has_prefix(unquoted, "def\t") ||
	   strings.has_prefix(unquoted, "if ") || strings.has_prefix(unquoted, "if\t") || unquoted == "if" ||
	   strings.has_prefix(unquoted, "unless ") || strings.has_prefix(unquoted, "unless\t") || unquoted == "unless" ||
	   strings.has_prefix(unquoted, "case ") || strings.has_prefix(unquoted, "case\t") || unquoted == "case" ||
	   unquoted == "begin" || strings.has_prefix(unquoted, "begin ") || strings.has_prefix(unquoted, "begin\t") ||
	   strings.has_prefix(unquoted, "while ") || strings.has_prefix(unquoted, "while\t") ||
	   strings.has_prefix(unquoted, "for ") || strings.has_prefix(unquoted, "for\t") ||
	   strings.has_prefix(unquoted, "until ") || strings.has_prefix(unquoted, "until\t") {
		return true
	}
	return false
}

is_ruby_block_closer :: proc(unquoted: string) -> bool {
	if unquoted == "end" || strings.has_suffix(unquoted, " end") {
		return true
	}
	if strings.has_prefix(unquoted, "end") {
		rest := unquoted[3:]
		if len(rest) > 0 && (rest[0] == ' ' || rest[0] == '\t' || rest[0] == ';') {
			return true
		}
	}
	return false
}

// ruby_end_token_count returns how many closing `end` tokens s
// consists of, when s is nothing but `end` tokens separated by
// whitespace or semicolons (`end`, `end end`, `end; end`); 0 for
// anything else (`end while false` is one closer with a postfix
// condition, not a run of closers, and counts 0 here).
@(private)
ruby_end_token_count :: proc(s: string) -> int {
	rest := strings.trim_space(s)
	count := 0
	for len(rest) > 0 {
		if rest != "end" && !strings.has_prefix(rest, "end ") &&
		   !strings.has_prefix(rest, "end\t") && !strings.has_prefix(rest, "end;") {
			return 0
		}
		count += 1
		rest = strings.trim_space(rest[len("end"):])
		if strings.has_prefix(rest, ";") {
			rest = strings.trim_space(rest[1:])
		}
	}
	return count
}

is_active_os_for_target :: proc(os_scope: string, target_os: string) -> bool {
	if len(os_scope) == 0 {
		return true
	}
	norm_scope := os_scope
	if norm_scope == "darwin" { norm_scope = "macos" }

	norm_target := target_os
	if norm_target == "darwin" { norm_target = "macos" }

	return norm_scope == norm_target
}

// Ruby_Literal_State is an unterminated multiline literal carried
// across lines: its content is literal text, so an embedded
// =begin line inside e.g. caveats %q{...} must not open a block
// comment that swallows the rest of the cask, and a cask header
// inside an ordinary multiline quoted string (EXAMPLE = '...')
// must not validate as a real header or supply fields. Paired
// percent delimiters nest (depth); open == close for non-paired
// delimiters and for plain single/double/backtick quotes.
Ruby_Literal_State :: struct {
	active: bool,
	open:   byte,
	close:  byte,
	depth:  int,
	// regexp: an unterminated /.../ literal. Its closing slash is
	// governed by character-class and #{...} interpolation state,
	// not delimiter nesting, so those carry across lines too: a
	// fake cask header inside a multiline regexp must not validate
	// as a real header.
	regexp:      bool,
	in_class:    bool,
	class_first: bool,
	// quoted: a plain single/double/backtick string (open ==
	// close, no delimiter nesting). interpolating: #{...} inside
	// is code (double/backtick strings, %Q-style percent literals,
	// regexps), so a nested string there cannot close this
	// literal. stack carries that interpolation nesting across
	// lines: a nested string opened inside #{...} on one line
	// still governs the next.
	quoted:        bool,
	interpolating: bool,
	stack:         [32]Ruby_Interp_Frame,
	stack_count:   int,
	// interp_comment_at/found: a '#' comment inside
	// interpolation code, recorded by ruby_literal_stack_scan
	// (index into the segment it was scanning) so
	// find_unquoted_comment_index can report it instead of
	// jumping over the whole literal.
	interp_comment_at:    int,
	interp_comment_found: bool,
	// locals: local variables in scope where the literal opened,
	// so a `%` after one inside interpolation
	// ("#{total %q+1}") is modulo, not a nested literal opener.
	locals: []string,
	// regexp_pending_prefix/text: for an unterminated regexp
	// (slash or %r), the code before it on its opening line and
	// the literal text accumulated so far. A direct static
	// multiline regexp binds named captures exactly like its
	// single-line form, but the =~ that proves it only appears
	// on the closing line, after the literal state would
	// otherwise be cleared: retaining both lets the closing
	// line judge the whole operand (grouping vs method
	// argument included) and record the captures.
	regexp_pending_prefix: string,
	regexp_pending_text:   string,
}

// Ruby_Interp_Frame is one level of interpolation nesting inside
// a literal: 'i' interpolation code (depth = brace depth), 'q' a
// nested quoted string, 'p' a nested percent literal, 'r' a
// nested regexp. The resumable comment scanner adds its own
// pending kinds ('P' percent-pending, 'c'/'e'/... character
// literal substates) on the same frame shape.
@(private)
Ruby_Interp_Frame :: struct {
	kind:          byte,
	open:          byte,
	close:         byte,
	depth:         int,
	interpolating: bool,
	escaped:       bool,
	pending_hash:  bool, // '#' seen; '{' next would open interpolation
	in_class:      bool,
	class_first:   bool,
	// Comment-scanner pending state (percent/character literals).
	pending_letter: bool,
	letter:         byte,
	prev_nonspace:  byte,
	prev_literal:   bool,
	pending_local:  bool, // '%' followed a known local (modulo)
	char_remaining: int,
	char_lowercase_c: bool, // 'C' frame: lowercase \c (no dash required)
}

@(private)
ruby_interp_stack_push :: proc(
	stack: ^[32]Ruby_Interp_Frame,
	count: ^int,
	frame: Ruby_Interp_Frame,
) -> bool {
	if count^ >= len(stack) {
		return false
	}
	stack[count^] = frame
	count^ += 1
	return true
}

// ruby_percent_opener parses the letter and delimiter of a
// percent literal at s[i] == '%' that percent_literal_end has
// already accepted, returning the index where its body starts.
@(private)
ruby_percent_opener :: proc(s: string, i: int) -> (letter, open, close: byte, body_start: int) {
	j := i + 1
	switch s[j] {
	case 'q', 'Q', 'w', 'W', 'i', 'I', 'r', 's', 'x':
		letter = s[j]
		j += 1
	}
	open = s[j]
	close = open
	switch open {
	case '(':
		close = ')'
	case '[':
		close = ']'
	case '{':
		close = '}'
	case '<':
		close = '>'
	}
	return letter, open, close, j + 1
}

// ruby_literal_stack_scan scans s[i] as the top interpolation
// frame of a multiline literal, returning the next index. A
// comment inside interpolation code runs to the end of the line,
// so it returns len(s) with the frame preserved for the next.
@(private)
ruby_literal_stack_scan :: proc(state: ^Ruby_Literal_State, s: string, i: int) -> int {
	f := &state.stack[state.stack_count - 1]
	c := s[i]
	if f.pending_hash {
		f.pending_hash = false
		if c == '{' {
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame{kind = 'i', depth = 1},
			)
			return i + 1
		}
		if i > 0 {
			if end := ruby_shorthand_interp_end(s, i - 1); end > i {
				return end
			}
		}
		// Not interpolation: scan c as frame content below.
	}
	switch f.kind {
	case 'i':
		// A '/', '%', or '?' right after a completed nested
		// literal is division/modulo/ternary, not an opener.
		after_literal := f.prev_literal
		if c != ' ' && c != '\t' {
			f.prev_literal = false
		}
		switch {
		case c == '$':
			// A global token inside interpolation is a
			// complete operand: $/ $" $? open no literal.
			if end := ruby_global_var_end(s, i); end > i {
				f.prev_literal = true
				return end
			}
		case c == '#':
			state.interp_comment_at = i
			state.interp_comment_found = true
			return len(s) // comment to end of line
		case c == '"' || c == '\'' || c == '`':
			_ = ruby_interp_stack_push(
				&state.stack,
				&state.stack_count,
				Ruby_Interp_Frame {
					kind = 'q',
					open = c,
					close = c,
					depth = 1,
					interpolating = c != '\'',
				},
			)
		case c == '?' && !after_literal:
			if end := ruby_char_literal_end(s, i); end > i {
				f.prev_literal = true
				return end
			}
		case c == '%' && !after_literal:
			if percent_literal_end(s, i, state.locals) > i {
				letter, open, close, body_start := ruby_percent_opener(s, i)
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame {
						kind = 'p',
						open = open,
						close = close,
						depth = 1,
						interpolating = ruby_percent_interpolating(letter),
					},
				)
				return body_start
			}
		case c == '/' && !after_literal:
			if regexp_literal_end(s, i, state.locals) > i {
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame{kind = 'r', open = '/', close = '/', depth = 1, interpolating = true},
				)
			}
		case c == '{':
			f.depth += 1
		case c == '}':
			f.depth -= 1
			if f.depth <= 0 {
				state.stack_count -= 1
			}
		}
		return i + 1
	case 'q', 'p', 'r':
		if f.kind == 'r' && f.pending_letter {
			f.pending_letter = false
			if c == ' ' || c == '\t' || c == '=' {
				// Division after all (`a / b` in
				// interpolation); c is ordinary code.
				state.stack_count -= 1
				return i
			}
		}
		if f.escaped {
			f.escaped = false
			f.class_first = false
			return i + 1
		}
		if c == '\\' {
			f.escaped = true
			f.class_first = false
			return i + 1
		}
		if f.interpolating && c == '#' {
			f.pending_hash = true
			f.class_first = false
			return i + 1
		}
		if f.kind == 'r' {
			if f.in_class {
				if c == ']' && !f.class_first {
					f.in_class = false
				} else if !(f.class_first && c == '^') {
					f.class_first = false
				}
				return i + 1
			}
			if c == '[' {
				f.in_class = true
				f.class_first = true
				return i + 1
			}
			if c == '/' {
				state.stack_count -= 1
				if state.stack_count > 0 && state.stack[state.stack_count - 1].kind == 'i' {
					state.stack[state.stack_count - 1].prev_literal = true
				}
				end := i + 1
				for end < len(s) {
					o := s[end]
					if o == 'i' || o == 'm' || o == 'x' || o == 'o' ||
					   o == 'u' || o == 'n' || o == 's' || o == 'e' {
						end += 1
					} else {
						break
					}
				}
				return end
			}
			return i + 1
		}
		if f.kind == 'p' && f.close != f.open && c == f.open {
			f.depth += 1
			return i + 1
		}
		if c == f.close {
			f.depth -= 1
			if f.depth <= 0 {
				state.stack_count -= 1
				if state.stack_count > 0 && state.stack[state.stack_count - 1].kind == 'i' {
					state.stack[state.stack_count - 1].prev_literal = true
				}
			}
		}
		return i + 1
	}
	return i + 1
}

// ruby_literal_continuation_step scans one step of s (starting
// at i) as the continuation of the literal in state, updating
// state. It returns the next index and whether the literal
// closed within the step (next just past the closing
// delimiter). Stepping byte by byte lets callers judge each
// span by the interpolation state at that byte: a `#{` opening
// mid-line makes the following bytes code, which a single
// whole-line scan judged by the line-start state missed.
// ruby_shorthand_interp_end returns the index just past a Ruby
// shorthand interpolation (`#@var`, `#@@var`, or `#$global`) starting
// at '#', or 0 when s[i:] is not shorthand interpolation. Uses
// ruby_global_var_end so punctuation globals like `#$"` or `#$/`
// consume their punctuation byte instead of closing the literal.
@(private)
ruby_shorthand_interp_end :: proc(s: string, i: int) -> int {
	if i + 1 >= len(s) || s[i] != '#' {
		return 0
	}
	switch s[i + 1] {
	case '$':
		// Ruby shorthand interpolation requires an identifier-start byte
		// after `$-` (unlike standalone `$-0`).
		if i + 3 < len(s) && s[i + 2] == '-' && !is_ident_start(s[i + 3]) {
			return 0
		}
		if end := ruby_global_var_end(s, i + 1); end > i + 1 {
			return end
		}
	case '@':
		j := i + 2
		if j < len(s) && s[j] == '@' {
			j += 1
		}
		if j < len(s) && is_ident_start(s[j]) {
			for j < len(s) && (is_ident_start(s[j]) || (s[j] >= '0' && s[j] <= '9')) {
				j += 1
			}
			return j
		}
	}
	return 0
}

@(private)
ruby_literal_continuation_step :: proc(state: ^Ruby_Literal_State, s: string, i: int) -> (int, bool) {
	{
		if state.stack_count > 0 {
			return ruby_literal_stack_scan(state, s, i), false
		}
		c := s[i]
		if state.regexp {
			// Mirror regexp_literal_end's body scan, carrying
			// its character-class / interpolation state in
			// the state struct so it survives the line break.
			if c == '\\' {
				state.class_first = false
				return i + 2, false // escaped byte cannot delimit
			}
			if c == '#' && i + 1 < len(s) && s[i + 1] == '{' {
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame{kind = 'i', depth = 1},
				)
				state.class_first = false
				return i + 2, false
			}
			if !state.in_class && c == '#' {
				if end := ruby_shorthand_interp_end(s, i); end > i {
					state.class_first = false
					return end, false
				}
			}
			if state.in_class {
				if c == ']' && !state.class_first {
					state.in_class = false
				} else if !(state.class_first && c == '^') {
					state.class_first = false
				}
				return i + 1, false
			}
			if c == '[' {
				state.in_class = true
				state.class_first = true
				return i + 1, false
			}
			if c == '/' {
				end := i + 1
				for end < len(s) {
					o := s[end]
					if o == 'i' || o == 'm' || o == 'x' || o == 'o' ||
					   o == 'u' || o == 'n' || o == 's' || o == 'e' {
						end += 1
					} else {
						break
					}
				}
				return end, true
			}
			return i + 1, false
		}
		if c == '\\' {
			return i + 2, false // escaped byte cannot delimit
		}
		if state.interpolating && c == '#' {
			if i + 1 < len(s) && s[i + 1] == '{' {
				_ = ruby_interp_stack_push(
					&state.stack,
					&state.stack_count,
					Ruby_Interp_Frame{kind = 'i', depth = 1},
				)
				return i + 2, false
			}
			if end := ruby_shorthand_interp_end(s, i); end > i {
				return end, false
			}
		}
		if !state.quoted && state.close != state.open && c == state.open {
			state.depth += 1
		} else if c == state.close {
			state.depth -= 1
			if state.depth <= 0 {
				return i + 1, true
			}
		}
		return i + 1, false
	}
}

// ruby_literal_continuation scans s as the continuation of the
// literal in state, updating state. It returns (rest, true) with
// rest just past the closing delimiter when the literal closes in
// s, or (len(s), false) when it is still open at end of line.
ruby_literal_continuation :: proc(state: ^Ruby_Literal_State, s: string) -> (int, bool) {
	i := 0
	for i < len(s) {
		next, closed := ruby_literal_continuation_step(state, s, i)
		if closed {
			return next, true
		}
		i = next if next > i else i + 1
	}
	// A backslash or '#' at the end of the line does not carry
	// into the next: backslash-newline is consumed, and a '{' on
	// the next line after a trailing '#' is not interpolation.
	for k in 0 ..< state.stack_count {
		state.stack[k].escaped = false
		state.stack[k].pending_hash = false
	}
	return len(s), false
}

// ruby_scan_line_literals scans a code line for a percent literal
// or plain quoted string that does not close on the line,
// recording it in state so following lines are treated as literal
// content until it closes.
// Closed literals and comment text are skipped; percent opener
// validity is the same test the masking helpers use, so modulo and
// format percent never open a literal. locals are the local
// variables in scope at the line start (assigned on earlier
// lines): `total %q+1` after `total = 10` is modulo and must not
// open literal state that hides the following sha256, while
// `caveats %q{text}` still opens its literal.
ruby_scan_line_literals :: proc(code: string, state: ^Ruby_Literal_State, track_quotes := false, locals: []string = nil) {
	// End index of the last completed literal on this line
	// (regexp, character, quoted, or percent): a slash directly
	// after it is division (`/a/ / 2`, `?/ / 2`), which the
	// lookbehind in regexp_literal_end cannot tell from an
	// opener, and a `%`/`?` there is modulo/ternary likewise.
	last_literal_end := -1
	// Names bound earlier on this line by regexp named
	// captures, so a later `total %q{` reads as modulo, not a
	// percent-literal opener carrying state to the next line.
	names := make([dynamic]string, 0, len(locals) + 4, context.temp_allocator)
	for name in locals {
		append(&names, name)
	}
	capture_set: Ruby_Local_Set
	ruby_local_set_seed(&capture_set, locals)
	for i := 0; i < len(code); i += 1 {
		c := code[i]
		if c == '#' {
			return // comment text cannot open a literal
		}
		if c == '$' {
			// Skip a complete global token so its second byte
			// opens no multiline literal state: `separator =
			// $/` taken as a regexp opener swallowed the
			// helper's `end` and the sha256 after it. The
			// token is a complete operand, so a following
			// '/' is division, '%' modulo, '?' ternary.
			if end := ruby_global_var_end(code, i); end > i {
				last_literal_end = end
				i = end - 1 // loop adds one more
				continue
			}
		}
		if c == '?' && !ruby_after_completed_literal(code, i, last_literal_end) {
			// Skip a complete character literal (`?/`, `?'`,
			// `?%`, `?\u{...}`) so its delimiter byte is not
			// taken as a regexp/quote/percent opener: `?/`
			// opening multiline regexp state would swallow
			// the closing `end` and sha256 after it. A
			// ternary/predicate `?` is not a literal and
			// falls through (`cond ? /re/ : x` still scans
			// the regexp).
			if end := ruby_char_literal_end(code, i); end > i {
				last_literal_end = end
				i = end - 1 // loop adds one more
				continue
			}
		}
		if c == '"' || c == '\'' || (c == '`' && !ruby_backtick_is_method_name(code, i)) {
			// Skip a closed quoted string so a % inside it is not
			// taken as a percent opener. An unterminated quote
			// opens a multiline string: record it so following
			// lines are literal content until the closing quote
			// (a fake cask header inside EXAMPLE = '...' must
			// not validate). A character literal (?' / ?") is
			// not a string opener.
			if i > 0 && code[i - 1] == '?' &&
			   (i == 1 || code[i - 2] == ' ' || code[i - 2] == '\t' ||
			    code[i - 2] == '(' || code[i - 2] == '[' || code[i - 2] == ',' ||
			    code[i - 2] == '=' || code[i - 2] == ':') {
				continue
			}
			// The continuation scan decides where the string
			// closes, interpolation and nested strings
			// included ("#{helper("{")}"), and carries the
			// nesting state across the line break when it
			// does not close.
			candidate := Ruby_Literal_State {
				active        = true,
				open          = c,
				close         = c,
				depth         = 1,
				quoted        = true,
				interpolating = c != '\'',
				locals        = locals,
			}
			rest, closed := ruby_literal_continuation(&candidate, code[i + 1:])
			if !closed {
				if track_quotes {
					state^ = candidate
				}
				return
			}
			last_literal_end = i + 1 + rest
			i = last_literal_end - 1 // loop adds one more
			continue
		}
		if c == '/' {
			// Skip a regexp literal so a % inside it is not taken
			// as a percent opener; division is not a regexp. An
			// unterminated regexp carries its state across lines
			// (like a percent literal): the next physical line is
			// regexp content, not code, so a cask header embedded
			// in it must not validate. regexp_literal_end alone
			// cannot distinguish that from a regexp closing
			// exactly at end of line, so the continuation scan
			// decides.
			if ruby_after_completed_literal(code, i, last_literal_end) {
				continue // division after a literal operand
			}
			if end := regexp_literal_end(code, i, names[:]); end > i {
				candidate := Ruby_Literal_State{active = true, open = '/', close = '/', depth = 1, regexp = true, interpolating = true, locals = locals}
				rest, closed := ruby_literal_continuation(&candidate, code[i + 1:])
				if !closed {
					candidate.regexp_pending_prefix = code[:i]
					candidate.regexp_pending_text = fmt.tprintf("%s\n", code[i:])
					state^ = candidate
					return
				}
				last_literal_end = i + 1 + rest
				if ruby_regexp_literal_binds_captures(code, i, end) {
					before := len(capture_set.entries)
					ruby_record_regexp_capture_names(code[i:end], &capture_set, i)
					for entry in capture_set.entries[before:] {
						append(&names, entry.name)
					}
				}
				i = last_literal_end - 1 // loop adds one more
			}
			continue
		}
		if c != '%' || ruby_after_completed_literal(code, i, last_literal_end) ||
		   percent_literal_end(code, i, names[:]) <= i {
			continue
		}
		letter, open, close, body_start := ruby_percent_opener(code, i)
		j := body_start - 1
		candidate := Ruby_Literal_State {
			active        = true,
			open          = open,
			close         = close,
			depth         = 1,
			interpolating = ruby_percent_interpolating(letter),
			locals        = locals,
		}
		rest, closed := ruby_literal_continuation(&candidate, code[j + 1:])
		if !closed {
			if letter == 'r' {
				candidate.regexp_pending_prefix = code[:i]
				candidate.regexp_pending_text = fmt.tprintf("%s\n", code[i:])
			}
			state^ = candidate
			return
		}
		last_literal_end = j + 1 + rest
		if letter == 'r' && ruby_regexp_literal_binds_captures(code, i, last_literal_end) {
			before := len(capture_set.entries)
			ruby_record_regexp_capture_names(code[i:last_literal_end], &capture_set, i)
			for entry in capture_set.entries[before:] {
				append(&names, entry.name)
			}
		}
		i = last_literal_end - 1 // loop adds one more
	}
}

// Ruby_Noncode_Tracker tracks heredoc bodies, =begin/=end block
// comments, multiline percent literals, and the terminal __END__
// data section while scanning Ruby source
// by line, so directive scanners never treat heredoc/comment/
// literal text as code (e.g. an embedded example `cask "x" do` or
// `url "..."` must not supply real fields). The zero value is ready
// to use; feed every line, in order, to ruby_effective_code_line. Queued
// heredoc terminators are slices of the scanned source, so the
// source must outlive the scan.
Ruby_Noncode_Tracker :: struct {
	// Queued terminators in body order, append-only with
	// heredoc_head consuming from the front: a line may open any
	// number of heredocs, and dropping terminators past a fixed
	// capacity would let later bodies (e.g. a ninth body's
	// =begin) be scanned as code. Temp-allocated on first queue;
	// the tracker must not outlive the temp arena.
	heredoc_terms:    [dynamic]string,
	// heredoc_opener_positions parallels heredoc_terms: byte
	// offset of each opener in the code line that queued it, so
	// segment filters can tell which statement owns each body
	// when an excluded helper and a live statement share a line.
	heredoc_opener_positions: [dynamic]int,
	heredoc_indented: [dynamic]bool, // <<~/<<- terminators may be indented
	heredoc_interpolating: [dynamic]bool, // false only for <<'EOS': body #{ } is literal
	heredoc_head:     int,
	heredoc_count:    int,
	in_block_comment: bool,
	literal:          Ruby_Literal_State,
	// track_quotes: carry ordinary single/double/backtick quote
	// state across lines, so a header or field inside a multiline
	// string is not treated as code. Set by header validation, the
	// structural scope filters (selected-cask and variable-scope),
	// and the download-field scanners and their fallbacks
	// (extract_active_cask_fields, extract_cask_string_field,
	// parse_simple_symbol_hash, find_sha256_value_for_key): a
	// directive-like line inside a multiline caveats string must
	// not replace the real url/sha256. Left off where permissive
	// recovery from a malformed unterminated quote matters more
	// (the downstream preflight and variable extraction scanners
	// keep quotes line-scoped there).
	track_quotes:     bool,
	// in_data_section: a column-zero __END__ marker outside tracked
	// non-code content ended the program; every later line is DATA
	// text, never code, so the state is terminal.
	in_data_section: bool,
	// Local-variable scopes, for the percent/heredoc ambiguity
	// (see Ruby_Local_Set): frames nest with block depth, a hard
	// frame (def/class/module) hides outer locals, and a block
	// frame's locals die at its `end`. line_locals is the visible
	// set at the start of the current line, before that line's
	// own assignments are recorded, so consumers masking the line
	// judge its `%`/`<<` by the locals Ruby had in scope there.
	// Temp-allocated; the tracker must not outlive the temp arena.
	local_frames: [dynamic]Ruby_Local_Frame,
	local_depth:  int,
	line_locals:  []string,
	// pending_param_depth: unclosed def/lambda parameter-list
	// parens carried across physical lines (see
	// Ruby_Local_Scan_Result.pending_param_depth).
	pending_param_depth: int,
	// Backslash-continued statement state: the masked prefix
	// joined so far and the depth delta its last segment
	// contributed when judged alone, so the continuation line
	// is judged as part of the logical statement (a continued
	// postfix `if` opens no scope) without recounting the
	// prefix. Temp-allocated prefix.
	logical_prefix:          string,
	logical_prefix_last_delta: int,
	logical_pending:         bool,
}

@(private)
Ruby_Local_Frame :: struct {
	names: [dynamic]string,
	depth: int, // block depth before the opener; pops at or below it
	hard:  bool,
}

// ruby_tracker_visible_locals flattens the locals visible in the
// innermost scope: frames from the top down to and including the
// first hard frame. Temp-allocated.
@(private)
ruby_tracker_visible_locals :: proc(tracker: ^Ruby_Noncode_Tracker) -> []string {
	names := make([dynamic]string, 0, 8, context.temp_allocator)
	for idx := len(tracker.local_frames) - 1; idx >= 0; idx -= 1 {
		frame := tracker.local_frames[idx]
		for name in frame.names {
			append(&names, name)
		}
		if frame.hard {
			break
		}
	}
	return names[:]
}

// ruby_tracker_begin_line initializes local tracking on first use
// and snapshots the visible locals for the line about to be fed.
@(private)
ruby_tracker_begin_line :: proc(tracker: ^Ruby_Noncode_Tracker) {
	if tracker.local_frames == nil {
		tracker.local_frames = make([dynamic]Ruby_Local_Frame, 0, 4, context.temp_allocator)
		append(&tracker.local_frames, Ruby_Local_Frame{
			names = make([dynamic]string, 0, 8, context.temp_allocator),
			depth = -1,
			hard  = true,
		})
	}
	tracker.line_locals = ruby_tracker_visible_locals(tracker)
}

@(private)
ruby_tracker_frame_add :: proc(frame: ^Ruby_Local_Frame, name: string) {
	if ruby_locals_contains(frame.names[:], name) {
		return
	}
	append(&frame.names, strings.clone(name, context.temp_allocator))
}

// ruby_tracker_record_line records the locals a code line brings
// into scope, segment by segment: a segment opening a hard or
// block scope pushes a frame (assignments before the opener stay
// in the enclosing scope, parameters and later assignments belong
// to the new one), and frames pop when the block depth returns to
// their opener's depth. A scope opened and closed within one
// segment (endless def, one-line block) keeps nothing.
@(private)
ruby_tracker_record_line :: proc(tracker: ^Ruby_Noncode_Tracker, code: string) {
	masked := strip_quoted_literals(code, context.temp_allocator, tracker.line_locals)
	// Join a backslash-continued statement before judging scope
	// depth or openers: the continuation's first segment merges
	// with the prefix's last segment, and only the change from
	// that segment's earlier judgement is applied, so a continued
	// postfix conditional opens no frame and an opener completed
	// by the continuation opens exactly one. Segments entirely
	// inside the prefix were recorded with their physical line.
	joined := masked
	prefix_boundary := 0 // joined offset where this physical line starts
	if tracker.logical_pending {
		joined = fmt.tprintf("%s %s", tracker.logical_prefix, masked)
		prefix_boundary = len(tracker.logical_prefix) + 1
	}
	seg_start := 0
	for seg_start <= len(joined) {
		seg_end := seg_start
		for seg_end < len(joined) && joined[seg_end] != ';' {
			seg_end += 1
		}
		seg := joined[seg_start:seg_end]
		this_start := seg_start
		seg_start = seg_end + 1
		if seg_end <= prefix_boundary {
			continue // recorded with its physical line
		}
		if len(strings.trim_space(seg)) == 0 {
			continue
		}
		if tracker.pending_param_depth > 0 && this_start >= prefix_boundary {
			// Continuation of a multiline parameter list: record
			// its parameters into the innermost frame (the def
			// scope) until the matching close, so they bind
			// exactly as a single-line declaration's would. The
			// segment still processes normally below (defaults
			// bind, the closing paren is inert).
			depth := tracker.pending_param_depth
			param_end := len(seg)
			for k := 0; k < len(seg); k += 1 {
				if seg[k] == '(' {
					depth += 1
				} else if seg[k] == ')' {
					depth -= 1
					if depth <= 0 {
						param_end = k
						break
					}
				}
			}
			pset: Ruby_Local_Set
			ruby_local_set_seed(&pset, ruby_tracker_visible_locals(tracker))
			ruby_record_param_list(seg[:param_end], 0, &pset)
			for entry in pset.entries {
				if entry.pos < 0 {
					continue
				}
				ruby_tracker_frame_add(
					&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
			}
			tracker.pending_param_depth = depth if depth > 0 else 0
		}
		delta := ruby_block_depth_delta(strings.trim_space(seg))
		merged := this_start < prefix_boundary
		if merged {
			delta -= tracker.logical_prefix_last_delta
		}
		set: Ruby_Local_Set
		ruby_local_set_seed(&set, ruby_tracker_visible_locals(tracker))
		result := ruby_scan_local_assignments(seg, &set)
		if result.pending_param_depth > 0 {
			tracker.pending_param_depth = result.pending_param_depth
		}
		opener_in_prefix := merged && result.opener_pos >= 0 &&
			this_start + result.opener_pos < prefix_boundary
		// An opener already in the prefix pushed its frame with
		// its physical line; a further positive delta is a new
		// scope the continuation completes (`def f(a = \` /
		// `begin`), soft unless the opener itself is new.
		pushed := result.opener_pos >= 0 && delta > 0
		// Same-segment nested blocks each keep their own frame
		// (`each do |outer| each do |inner|`): grouping both
		// parameters under the outer frame kept the inner
		// binding alive past the inner `end`, so a later
		// `inner %q{` read as modulo and its literal body (an
		// `=begin` line) swallowed the rest of the cask. Only
		// when every opener contributes a depth level: an
		// endless def plus a block in its body has more
		// openers than delta and keeps the single-frame path.
		multi := pushed && !merged && len(result.openers) > 1 &&
			len(result.openers) <= delta
		base_frames := len(tracker.local_frames)
		if multi {
			for opener in result.openers {
				append(&tracker.local_frames, Ruby_Local_Frame{
					names = make([dynamic]string, 0, 4, context.temp_allocator),
					depth = tracker.local_depth + opener.depth,
					hard  = opener.hard,
				})
			}
		} else if pushed {
			// A single block after a conditional on the same
			// segment (`if x then items.each do |caveats|`)
			// opens at the conditional's depth, not the
			// segment base: its parameter must die at the
			// block's end, one level before the conditional's.
			frame_depth := tracker.local_depth
			if !merged && len(result.openers) == 1 {
				frame_depth += result.openers[0].depth
			}
			append(&tracker.local_frames, Ruby_Local_Frame{
				names = make([dynamic]string, 0, 4, context.temp_allocator),
				depth = frame_depth,
				hard  = result.opener_hard && !opener_in_prefix,
			})
		}
		for entry in set.entries {
			if entry.pos < 0 {
				continue // known before this segment
			}
			if this_start + entry.pos < prefix_boundary {
				continue // recorded with its physical line
			}
			if multi {
				// Innermost opener at or before the binding
				// owns it; bindings before the first opener
				// stay in the enclosing frame.
				owner := base_frames - 1
				for opener, k in result.openers {
					if entry.pos >= opener.pos {
						owner = base_frames + k
					}
				}
				ruby_tracker_frame_add(&tracker.local_frames[owner], entry.name)
				continue
			}
			switch {
			case pushed && entry.pos < result.opener_pos:
				ruby_tracker_frame_add(
					&tracker.local_frames[len(tracker.local_frames) - 2], entry.name)
			case pushed:
				ruby_tracker_frame_add(
					&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
			case result.opener_pos >= 0 && entry.pos >= result.opener_pos &&
			     !opener_in_prefix:
				// Bound inside a scope that does not outlive
				// the segment (endless def, closed block).
			case:
				ruby_tracker_frame_add(
					&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
			}
		}
		// Interpolation assignments and regexp named captures
		// bind in the enclosing scope but masking blanks them
		// (`"#{total = 10}"`, `/(?<total>\d+)/ =~ version`,
		// then `total %q+1` on a later line): extract them
		// from the original segment text (masking preserves
		// length, so offsets align) and route them like
		// ordinary entries, so a capture inside a helper or
		// block scope dies with that scope.
		if !merged && (strings.contains(code, "#{") || strings.contains(code, "(?<") ||
		   strings.contains(code, "(?'") || strings.contains(code, "(?P<")) {
			orig_start := this_start - prefix_boundary
			orig_end := seg_end - prefix_boundary
			if orig_start >= 0 && orig_end <= len(code) && orig_start < orig_end {
				iset: Ruby_Local_Set
				ruby_local_set_seed(&iset, ruby_tracker_visible_locals(tracker))
				ruby_record_interpolation_locals(
					code[orig_start:orig_end],
					ruby_tracker_visible_locals(tracker),
					&iset,
				)
				ruby_record_regexp_capture_locals(
					code[orig_start:orig_end],
					ruby_tracker_visible_locals(tracker),
					&iset,
				)
				for entry in iset.entries {
					if entry.pos < 0 {
						continue
					}
					if pushed && entry.pos < result.opener_pos {
						ruby_tracker_frame_add(
							&tracker.local_frames[len(tracker.local_frames) - 2],
							entry.name,
						)
					} else if result.opener_pos >= 0 &&
					          entry.pos >= result.opener_pos && !pushed &&
					          !opener_in_prefix {
						// Bound inside a scope that does not
						// outlive the segment.
					} else {
						ruby_tracker_frame_add(
							&tracker.local_frames[len(tracker.local_frames) - 1],
							entry.name,
						)
					}
				}
			}
		}
		tracker.local_depth += delta
		if tracker.local_depth < 0 {
			tracker.local_depth = 0
		}
		for len(tracker.local_frames) > 1 &&
		    tracker.local_frames[len(tracker.local_frames) - 1].depth >= tracker.local_depth {
			resize(&tracker.local_frames, len(tracker.local_frames) - 1)
		}
	}
	if strings.has_suffix(strings.trim_space(masked), "\\") {
		prefix := strings.trim_space(joined)
		prefix = strings.trim_space(prefix[:len(prefix) - 1])
		tracker.logical_prefix = prefix
		last := prefix
		if semi := strings.last_index_byte(prefix, ';'); semi >= 0 {
			last = prefix[semi + 1:]
		}
		tracker.logical_prefix_last_delta = ruby_block_depth_delta(strings.trim_space(last))
		tracker.logical_pending = true
	} else {
		tracker.logical_prefix = ""
		tracker.logical_prefix_last_delta = 0
		tracker.logical_pending = false
	}
}

// is_ruby_block_comment_begin/end report =begin/=end markers, which
// Ruby only recognizes at the start of a line.
is_ruby_block_comment_begin :: proc(line: string) -> bool {
	return strings.has_prefix(line, "=begin") &&
		(len(line) == len("=begin") || line[len("=begin")] == ' ' ||
			line[len("=begin")] == '\t' || line[len("=begin")] == '\r')
}

is_ruby_block_comment_end :: proc(line: string) -> bool {
	return strings.has_prefix(line, "=end") &&
		(len(line) == len("=end") || line[len("=end")] == ' ' ||
			line[len("=end")] == '\t' || line[len("=end")] == '\r')
}

// heredoc_line_terminates reports whether line is the exact
// terminator of a heredoc. Only the line-ending CR and (for
// <<~/<<-) leading indentation may surround the terminator:
// trailing whitespace makes the line heredoc body, not the
// terminator ("    EOS " inside <<~EOS), and trimming it would
// end the heredoc early. Shared by the noncode tracker and the
// preflight extractor's explicit heredoc consumer.
heredoc_line_terminates :: proc(line, term: string, indented: bool) -> bool {
	candidate := strings.trim_suffix(line, "\r")
	if indented {
		candidate = strings.trim_left(candidate, " \t")
	}
	return candidate == term
}

// is_ruby_end_marker reports Ruby's __END__ data-section marker,
// which Ruby only recognizes as the whole line at column zero
// (a trailing CR from CRLF source aside): indented, suffixed, or
// commented forms are ordinary code.
is_ruby_end_marker :: proc(line: string) -> bool {
	return strings.trim_suffix(line, "\r") == "__END__"
}

// ruby_tracker_record_heredoc_body records locals bound by
// interpolation inside an interpolating heredoc body line
// (`#{total = 10}`): the body text itself is never directive
// code, but the binding is real, and dropping it made a later
// `total %q+1` read as a percent literal hiding the sha256.
// Single-quoted heredocs do not interpolate; callers pass only
// interpolating bodies.
@(private)
ruby_tracker_record_heredoc_body :: proc(tracker: ^Ruby_Noncode_Tracker, line: string) {
	if !strings.contains(line, "#{") {
		return
	}
	ruby_tracker_begin_line(tracker)
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, ruby_tracker_visible_locals(tracker))
	ruby_record_interpolation_bodies(line, ruby_tracker_visible_locals(tracker), &set)
	for entry in set.entries {
		if entry.pos < 0 {
			continue
		}
		ruby_tracker_frame_add(&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
	}
}

// ruby_tracker_record_literal_continuation records locals bound
// by interpolation code on a multiline literal's continuation
// line: `note = "#{` / `total = 10` / `}"` binds total in the
// enclosing scope, but the continuation returned as non-code
// without recording it, so a later `total %q+1` read as a
// percent literal hiding the sha256. The line is replayed
// through a copy of the literal state byte by byte; bytes
// consumed while the innermost frame is interpolation code
// are code, everything else (literal text, nested literal
// bodies, the closing delimiter and the remainder after it,
// which the caller records as ordinary code) is masked out.
@(private)
ruby_tracker_record_literal_continuation :: proc(tracker: ^Ruby_Noncode_Tracker, line: string) {
	if !tracker.literal.interpolating && tracker.literal.stack_count == 0 {
		return
	}
	if len(tracker.local_frames) == 0 {
		return
	}
	state := tracker.literal
	code := make([]byte, len(line), context.temp_allocator)
	for i in 0 ..< len(code) {
		code[i] = ' '
	}
	i := 0
	for i < len(line) {
		// Judge each span by the interpolation state at that
		// byte, not at line start: a `#{` opening later on a
		// continuation line that began as literal text makes
		// its assignment code (`note = "` / `text #{total =
		// 10}`), and missing it let a later `total %q+1` hide
		// the sha256.
		in_interp := state.stack_count > 0 &&
			state.stack[state.stack_count - 1].kind == 'i'
		next, closed := ruby_literal_continuation_step(&state, line, i)
		if next <= i {
			next = i + 1
		}
		if in_interp {
			for k in i ..< min(next, len(line)) {
				code[k] = line[k]
			}
		}
		if closed {
			break
		}
		i = next
	}
	set: Ruby_Local_Set
	ruby_local_set_seed(&set, ruby_tracker_visible_locals(tracker))
	_ = ruby_scan_local_assignments(string(code), &set)
	// Nested interpolation inside a nested literal on this
	// line is already code above; assignments in the masked
	// scan's own literals were blanked by the mask, so also
	// extract from the code text as the single-line path does.
	ruby_record_interpolation_locals(string(code), ruby_tracker_visible_locals(tracker), &set)
	for entry in set.entries {
		if entry.pos < 0 {
			continue
		}
		ruby_tracker_frame_add(&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
	}
}

// ruby_effective_code_line returns the code portion of line, or
// ("", false) when the line is heredoc body/terminator, block-comment
// text, multiline percent-literal content, or the __END__ marker /
// its data section. It updates the tracker
// for heredocs and literals the line opens. The line that opens a
// heredoc or literal is code; its body starts on the next line.
// When a multiline literal closes mid-line, only the suffix after
// the closing delimiter is code, and that suffix is returned so
// scope consumers see e.g. the `end` in `}; end` (discarding it left
// the enclosing block open and misattributed following blocks),
// prefixed with a `0` placeholder for the completed literal operand
// it follows (see below).
// Literal contents before the delimiter stay excluded. The suffix
// can still open a heredoc or another literal, so it is scanned for
// those before returning.
ruby_effective_code_line :: proc(tracker: ^Ruby_Noncode_Tracker, line: string) -> (string, bool) {
	ruby_tracker_begin_line(tracker)
	if tracker.in_data_section {
		return "", false
	}
	if tracker.in_block_comment {
		if is_ruby_block_comment_end(line) {
			tracker.in_block_comment = false
		}
		return "", false
	}
	if tracker.heredoc_count > 0 {
		term := tracker.heredoc_terms[tracker.heredoc_head]
		if heredoc_line_terminates(line, term, tracker.heredoc_indented[tracker.heredoc_head]) {
			tracker.heredoc_head += 1
			tracker.heredoc_count -= 1
		} else if tracker.heredoc_head < len(tracker.heredoc_interpolating) &&
		   tracker.heredoc_interpolating[tracker.heredoc_head] {
			ruby_tracker_record_heredoc_body(tracker, line)
		}
		return "", false
	}
	if tracker.literal.active {
		ruby_tracker_record_literal_continuation(tracker, line)
		pending_prefix := tracker.literal.regexp_pending_prefix
		pending_text := tracker.literal.regexp_pending_text
		rest, closed := ruby_literal_continuation(&tracker.literal, line)
		if !closed {
			if len(pending_text) > 0 {
				tracker.literal.regexp_pending_text = fmt.tprintf("%s%s\n", pending_text, line)
			}
			return "", false
		}
		tracker.literal = {}
		remainder := line[rest:]
		if len(pending_text) > 0 {
			// Judge the completed multiline regexp as one
			// operand: prefix + literal + closing suffix, so
			// a direct static match binds its captures and a
			// method-argument regexp does not.
			full_text := fmt.tprintf("%s%s", pending_text, line[:rest])
			synthetic := fmt.tprintf("%s%s%s", pending_prefix, full_text, remainder)
			if ruby_regexp_literal_binds_captures(synthetic, len(pending_prefix), len(pending_prefix) + len(full_text)) {
				// Percent-regexp modifiers sit at the start of
				// the remainder; carry them into the literal
				// text so extended-mode comments are judged.
				mod_end := 0
				for mod_end < len(remainder) &&
				    (remainder[mod_end] == 'i' || remainder[mod_end] == 'm' ||
				     remainder[mod_end] == 'x' || remainder[mod_end] == 'o' ||
				     remainder[mod_end] == 'u' || remainder[mod_end] == 'n' ||
				     remainder[mod_end] == 's' || remainder[mod_end] == 'e') {
					mod_end += 1
				}
				set: Ruby_Local_Set
				ruby_local_set_seed(&set, ruby_tracker_visible_locals(tracker))
				ruby_record_regexp_capture_names(
					fmt.tprintf("%s%s", full_text, remainder[:mod_end]), &set, 0)
				for entry in set.entries {
					if entry.pos < 0 {
						continue
					}
					ruby_tracker_frame_add(
						&tracker.local_frames[len(tracker.local_frames) - 1], entry.name)
				}
				tracker.line_locals = ruby_tracker_visible_locals(tracker)
			}
		}
		if len(strings.trim_space(remainder)) > 0 {
			// The suffix follows a completed literal operand,
			// and must keep that context from the first scan:
			// returned bare, a postfix conditional
			// (`} if false`) read as a new conditional block
			// and a division (`} / 2 # <<EOS`) opened regexp
			// state, so comment detection missed the `#` and
			// the comment's heredoc marker was queued,
			// swallowing the following checksum. Prefix the
			// same `0` operand placeholder
			// strip_quoted_literals leaves for a masked
			// literal before comment detection, so every scan
			// of the suffix (and every consumer judging it)
			// sees the operand it follows. Real closures stay
			// visible after it (`0; end`, `0}`).
			remainder = fmt.tprintf("0%s", remainder)
		}
		code := remainder
		if comment_idx := find_unquoted_comment_index(remainder, tracker.line_locals); comment_idx >= 0 {
			code = remainder[:comment_idx]
		}
		if strings.contains(code, "<<") {
			queue_heredoc_terminators(tracker, code)
		}
		ruby_scan_line_literals(code, &tracker.literal, tracker.track_quotes, tracker.line_locals)
		ruby_tracker_record_line(tracker, code)
		return remainder, true
	}
	if is_ruby_block_comment_begin(line) {
		tracker.in_block_comment = true
		return "", false
	}
	// Only reached outside tracked non-code content (block comment,
	// heredoc body, multiline literal all returned above), so a
	// column-zero __END__ here is Ruby's data-section marker, not
	// embedded text. Actual code before it stays valid.
	if is_ruby_end_marker(line) {
		tracker.in_data_section = true
		return "", false
	}
	// Code line: queue any heredocs it opens (comment text and quoted
	// literals cannot open one) and record any literal it leaves open.
	code := line
	if comment_idx := find_unquoted_comment_index(line, tracker.line_locals); comment_idx >= 0 {
		code = line[:comment_idx]
	}
	if strings.contains(code, "<<") {
		queue_heredoc_terminators(tracker, code)
	}
	ruby_scan_line_literals(code, &tracker.literal, tracker.track_quotes, tracker.line_locals)
	ruby_tracker_record_line(tracker, code)
	return line, true
}

// ruby_bare_shift_context reports whether a bare `<<IDENT` at pos is
// the shift/shovel operator rather than a heredoc opener, from the
// token before it: a left operand that already ends an expression
// (`1<<BITS`, `1 <<BITS`, `(mask)<<BITS`, `"a"<<'EOS'`) or an operand
// glued to the operator (`value<<BITS`, `arr<<item`) makes it an
// operator. A spaced identifier is an operand only when it is a
// known local (`args << "--flag"` after `args = []` appends, and
// queuing --flag as a terminator would skip the following
// sha256); a spaced method name (`caveats <<EOS`, `print <<EOF`)
// and argument positions (`x = <<EOS`, `foo(<<EOS)`) stay heredocs.
// The <<~/<<- forms are always heredocs and never reach this check.
// A singleton-class declaration (`class <<self`) is likewise not a
// heredoc: `self` must never be queued as a terminator.
ruby_bare_shift_context :: proc(code: string, pos: int, locals: []string = nil) -> bool {
	j := pos - 1
	for j >= 0 && (code[j] == ' ' || code[j] == '\t') {
		j -= 1
	}
	if j < 0 {
		return false
	}
	// Singleton-class declaration (`class <<self`, `class << self`):
	// the `<<` opens the singleton class, it is not a heredoc, and
	// queuing `self` as a terminator would swallow the following
	// lines (including the closing `end` and any sha256) as heredoc
	// body. The keyword must stand alone: `foo.class <<EOS` and
	// `Class <<EOS` keep their heredoc/shovel reading.
	if j >= len("class") - 1 && code[j - len("class") + 1:j + 1] == "class" {
		before := j - len("class")
		if before < 0 || !(is_ident_start(code[before]) ||
		   (code[before] >= '0' && code[before] <= '9') ||
		   code[before] == '.' || code[before] == '@' || code[before] == '$' ||
		   code[before] == ':' || code[before] == '?' || code[before] == '!') {
			return true
		}
	}
	c := code[j]
	if (c >= '0' && c <= '9') || c == ')' || c == ']' || c == '}' ||
	   c == '\'' || c == '"' || c == '`' {
		return true
	}
	// Instance/class/global variable operand: `@args << "--flag"`.
	if ruby_sigil_operand_before(code, pos) {
		return true
	}
	// Numeric literal operand ending in a-f: `0xff <<BITS` is
	// shift, not a heredoc (the trailing-letter check above
	// only sees the final hex digit).
	if name, _, ok := ruby_local_operand_before(code, pos); ok &&
	   name[0] >= '0' && name[0] <= '9' {
		return true
	}
	// Spaced local-variable operand: `args << "--flag"`.
	if name, start, ok := ruby_local_operand_before(code, pos); ok &&
	   ruby_prefix_has_local(code[:start], name, locals) {
		return true
	}
	// Glued to a preceding identifier/operand: value<<BITS.
	return j == pos - 1 && (is_ident_start(c) || c == '?' || c == '!')
}

// queue_heredoc_terminators scans a code line for heredoc openers
// (`<<EOS`, `<<-EOS`, `<<~'EOS'`, ...) and queues their terminators in
// order. A bare `<<` followed by whitespace is the shovel/shift
// operator, not a heredoc.
queue_heredoc_terminators :: proc(tracker: ^Ruby_Noncode_Tracker, code: string) {
	masked := strip_quoted_literals(code, context.temp_allocator, tracker.line_locals)
	search_from := 0
	for search_from < len(masked) {
		idx := strings.index(masked[search_from:], "<<")
		if idx < 0 {
			return
		}
		pos := search_from + idx
		i := pos + 2
		indented := false
		if i < len(code) && (code[i] == '~' || code[i] == '-') {
			indented = true
			i += 1
		} else if i < len(code) && (code[i] == ' ' || code[i] == '\t') {
			search_from = pos + 2
			continue
		}
		if !indented && ruby_bare_shift_context(code, pos, tracker.line_locals) {
			// Shift/shovel with an identifier operand (1<<BITS):
			// queuing BITS as a terminator would skip every
			// following line, including the cask's url.
			search_from = pos + 2
			continue
		}
		quote: byte = 0
		if i < len(code) && (code[i] == '\'' || code[i] == '"' || code[i] == '`') {
			quote = code[i]
			i += 1
		}
		start := i
		term_end := i
		if quote != 0 {
			// A quoted delimiter runs through its closing quote and
			// may contain hyphens (<<~'END-TEXT'); identifier
			// scanning would stop at the hyphen and reject the
			// opener, leaving the body to be scanned as code.
			end := strings.index_byte(code[start:], quote)
			// end == 0 is Ruby's empty delimiter (<<''): the
			// terminator is an empty line. Only a missing
			// closing quote (end < 0) rejects the opener.
			if end < 0 {
				search_from = pos + 2
				continue
			}
			term_end = start + end
			i = term_end + 1
		} else {
			if i >= len(code) || !is_ident_start(code[i]) {
				search_from = pos + 2
				continue
			}
			for i < len(code) && (is_ident_start(code[i]) || (code[i] >= '0' && code[i] <= '9')) {
				i += 1
			}
			term_end = i
		}
		if tracker.heredoc_terms == nil {
			tracker.heredoc_terms = make([dynamic]string, 0, 8, context.temp_allocator)
			tracker.heredoc_opener_positions = make([dynamic]int, 0, 8, context.temp_allocator)
			tracker.heredoc_indented = make([dynamic]bool, 0, 8, context.temp_allocator)
			tracker.heredoc_interpolating = make([dynamic]bool, 0, 8, context.temp_allocator)
		}
		append(&tracker.heredoc_terms, code[start:term_end])
		append(&tracker.heredoc_opener_positions, pos)
		append(&tracker.heredoc_indented, indented)
		append(&tracker.heredoc_interpolating, quote != '\'')
		tracker.heredoc_count += 1
		search_from = i
	}
}

find_heredoc_terminator :: proc(code_part: string, locals: []string = nil) -> (term: string, indented: bool, ok: bool) {
	masked := strip_quoted_literals(code_part, context.temp_allocator, locals)
	search_from := 0
	for search_from < len(masked) {
		idx := strings.index(masked[search_from:], "<<")
		if idx < 0 {
			return "", false, false
		}
		pos := search_from + idx
		if pos + 2 >= len(code_part) {
			return "", false, false
		}
		after := code_part[pos + 2:]
		indented = false
		if after[0] == '~' || after[0] == '-' {
			indented = true
			after = after[1:]
		} else if after[0] == ' ' || after[0] == '\t' {
			// Bare << with trailing space is a bitshift or shovel
			// operator, not a heredoc; a later << may still open one.
			search_from = pos + 2
			continue
		}
		if !indented && ruby_bare_shift_context(code_part, pos, locals) {
			// Shift/shovel operand (1<<BITS), not a terminator.
			search_from = pos + 2
			continue
		}
		after = strings.trim_space(after)
		if len(after) == 0 {
			return "", false, false
		}
		first_ch := after[0]
		if !((first_ch >= 'a' && first_ch <= 'z') || (first_ch >= 'A' && first_ch <= 'Z') || first_ch == '_' || first_ch == '\'' || first_ch == '"' || first_ch == '`') {
			search_from = pos + 2
			continue
		}
		if first_ch == '\'' || first_ch == '"' || first_ch == '`' {
			// Quoted delimiter through its closing quote (hyphens
			// and spaces included), as in queue_heredoc_terminators.
			end := strings.index_byte(after[1:], first_ch)
			if end < 0 { // empty delimiter <<'' is valid; see queue_heredoc_terminators
				search_from = pos + 2
				continue
			}
			return after[1:1 + end], indented, true
		}
		term_end := 0
		for term_end < len(after) {
			ch := after[term_end]
			if ch == ')' || ch == ',' || ch == ']' || ch == '}' || ch == ' ' || ch == '\t' || ch == '\r' || ch == ';' {
				break
			}
			term_end += 1
		}
		term = after[:term_end]
		if len(term) > 0 {
			return term, indented, true
		}
		search_from = pos + 2
	}
	return "", false, false
}

Scope_Frame :: struct {
	os_scope:     string,
	is_preflight: bool,
	os_from_cond: bool,
	parent_os:    string,
}

// extract_preflight_file_writes parses `File.write(...)` and `write_file(...)`
// blocks from preflight / preflight_steps sections, scoped to active host OS.
extract_preflight_file_writes :: proc(src: string, files: ^[dynamic]cask.Preflight_File, target_os: string = "linux") {
	lines := strings.split(src, "\n", context.temp_allocator)
	defer delete(lines, context.temp_allocator)

	scope_stack := make([dynamic]Scope_Frame, 0, 16, context.temp_allocator)
	defer delete(scope_stack)

	// Shared noncode tracker: =begin/=end block comments and
	// multiline percent literals (a %q{...} body containing =begin is
	// literal text, not a comment) never reach directive scanning.
	// Heredoc bodies queued by an opener line are consumed explicitly below
	// (all of them, in order) so File.write content can be captured;
	// any queue left by an early continue is consumed by the tracker
	// itself on the following lines.
	noncode: Ruby_Noncode_Tracker
	i := 0
	for i < len(lines) {
		line := lines[i]
		i += 1
		code_line, is_code := ruby_effective_code_line(&noncode, line)
		if !is_code {
			continue
		}
		trimmed := strings.trim_space(code_line)
		if len(trimmed) == 0 || trimmed[0] == '#' {
			continue
		}

		code_part := trimmed
		if comment_idx := find_unquoted_comment_index(trimmed, noncode.line_locals); comment_idx >= 0 {
			code_part = strings.trim_space(trimmed[:comment_idx])
		}
		if len(code_part) == 0 {
			continue
		}

		unquoted := strings.trim_space(strip_quoted_literals(code_part, context.temp_allocator, noncode.line_locals))

		closes_block := is_ruby_block_closer(unquoted)
		opens_block := is_ruby_block_opener(unquoted)

		is_preflight_decl := false
		check_preflight_decl :: proc(s, name: string) -> bool {
			if !strings.has_prefix(s, name) {
				return false
			}
			if len(s) > len(name) {
				next_ch := s[len(name)]
				if next_ch == '_' || (next_ch >= 'a' && next_ch <= 'z') || (next_ch >= 'A' && next_ch <= 'Z') || (next_ch >= '0' && next_ch <= '9') {
					return false
				}
			}
			rest := strings.trim_space(s[len(name):])
			return ruby_has_do_token(rest)
		}

		if check_preflight_decl(unquoted, "preflight_steps") || check_preflight_decl(unquoted, "preflight") {
			is_preflight_decl = true
		}

		if closes_block && !opens_block {
			if len(scope_stack) > 0 {
				pop(&scope_stack)
			}
			continue
		}

		if strings.has_prefix(unquoted, "elsif ") {
			if len(scope_stack) > 0 {
				top := &scope_stack[len(scope_stack) - 1]
				if strings.contains(unquoted, "OS.linux?") || strings.contains(unquoted, "on_linux") ||
				   strings.contains(unquoted, "!OS.mac?") || strings.contains(unquoted, "not OS.mac?") {
					top.os_scope = "linux"
					top.os_from_cond = true
				} else if strings.contains(unquoted, "OS.mac?") || strings.contains(unquoted, "on_macos") ||
				          strings.contains(unquoted, "!OS.linux?") || strings.contains(unquoted, "not OS.linux?") {
					top.os_scope = "macos"
					top.os_from_cond = true
				} else {
					top.os_scope = top.parent_os
					top.os_from_cond = false
				}
			}
		} else if unquoted == "else" || strings.has_prefix(unquoted, "else ") {
			if len(scope_stack) > 0 {
				top := &scope_stack[len(scope_stack) - 1]
				if top.os_from_cond {
					if top.os_scope == "macos" {
						top.os_scope = "linux"
					} else if top.os_scope == "linux" {
						top.os_scope = "macos"
					}
				}
			}
		}

		if opens_block || is_preflight_decl {
			parent_os := ""
			parent_preflight := false
			if len(scope_stack) > 0 {
				top := scope_stack[len(scope_stack) - 1]
				parent_os = top.os_scope
				parent_preflight = top.is_preflight
			}

			new_os := parent_os
			os_from_cond := false
			if strings.has_prefix(unquoted, "unless ") {
				if strings.contains(unquoted, "OS.mac?") {
					new_os = "linux"
					os_from_cond = true
				} else if strings.contains(unquoted, "OS.linux?") {
					new_os = "macos"
					os_from_cond = true
				}
			} else if strings.contains(unquoted, "on_macos") || strings.contains(unquoted, "OS.mac?") {
				new_os = "macos"
				os_from_cond = true
			} else if strings.contains(unquoted, "on_linux") || strings.contains(unquoted, "OS.linux?") {
				new_os = "linux"
				os_from_cond = true
			}

			new_preflight := parent_preflight
			if is_preflight_decl {
				new_preflight = true
			}

			append(&scope_stack, Scope_Frame{ os_scope = new_os, is_preflight = new_preflight, os_from_cond = os_from_cond, parent_os = parent_os })
		}

		is_file_write := false
		is_write_file := false
		arg_part := ""
		if strings.has_prefix(code_part, "File.write(") || strings.has_prefix(code_part, "::File.write(") {
			idx := strings.index(code_part, "File.write(")
			arg_part = strings.trim_space(code_part[idx + len("File.write("):])
			is_file_write = true
		} else if strings.has_prefix(code_part, "File.write ") || strings.has_prefix(code_part, "::File.write ") {
			idx := strings.index(code_part, "File.write ")
			arg_part = strings.trim_space(code_part[idx + len("File.write "):])
			is_file_write = true
		} else if strings.has_prefix(code_part, "write_file(") {
			arg_part = strings.trim_space(code_part[len("write_file("):])
			is_file_write = true
			is_write_file = true
		} else if strings.has_prefix(code_part, "write_file ") {
			arg_part = strings.trim_space(code_part[len("write_file "):])
			is_file_write = true
			is_write_file = true
		}

		if noncode.heredoc_count > 0 {
			// Consume every heredoc queued by this line, in body
			// order, before resuming directive scanning: with
			// [<<~ONE, <<~TWO] the second body follows the first
			// terminator, and leaving it queued would let its
			// "=begin" open a block comment swallowing later
			// preflight writes. Only the first body is File.write
			// content; later bodies are discarded.
			raw_lines := make([dynamic]string, 0, 16, context.temp_allocator)
			first_body := true
			for noncode.heredoc_count > 0 {
				term := noncode.heredoc_terms[noncode.heredoc_head]
				term_indented := noncode.heredoc_indented[noncode.heredoc_head]
				term_interpolating := noncode.heredoc_head < len(noncode.heredoc_interpolating) &&
					noncode.heredoc_interpolating[noncode.heredoc_head]
				noncode.heredoc_head += 1
				noncode.heredoc_count -= 1
				for i < len(lines) {
					cur_line := lines[i]
					i += 1
					// Exact termination, as in the tracker: a body
					// line like "    EOS " (trailing space) or an
					// indented terminator for a bare <<EOS is still
					// body, and ending early would let a body
					// "=begin" swallow every later preflight write
					// as a block comment.
					if heredoc_line_terminates(cur_line, term, term_indented) {
						break
					}
					if term_interpolating {
						ruby_tracker_record_heredoc_body(&noncode, cur_line)
					}
					if first_body {
						append(&raw_lines, cur_line)
					}
				}
				first_body = false
			}

			if !is_file_write {
				continue
			}

			in_preflight := len(scope_stack) > 0 && scope_stack[len(scope_stack) - 1].is_preflight
			if !in_preflight {
				continue
			}

			current_os := len(scope_stack) > 0 ? scope_stack[len(scope_stack) - 1].os_scope : ""
			is_active := is_active_os_for_target(current_os, target_os)
			if !is_active {
				continue
			}

			// Determine whether path argument is single-quoted
			is_path_single_quoted := false
			for j := 0; j < len(arg_part); j += 1 {
				if arg_part[j] == '\'' {
					is_path_single_quoted = true
					break
				} else if arg_part[j] == '"' {
					break
				}
			}

			// Extract target path (first quoted string)
			path, after_path := read_first_quoted(arg_part)
			if len(path) == 0 || after_path <= 0 {
				if len(path) > 0 {
					delete(path)
				}
				continue
			}

			// Clean up "#{staged_path}/" or "{{staged_path}}/" prefix if present on expandable paths
			clean_path := path
			if !is_path_single_quoted {
				if strings.has_prefix(clean_path, "#{staged_path}/") {
					clean_path = clean_path[len("#{staged_path}/"):]
				} else if strings.has_prefix(clean_path, "{{staged_path}}/") {
					clean_path = clean_path[len("{{staged_path}}/"):]
				}
			}

			// Reject absolute paths and directory traversal
			invalid_path := strings.has_prefix(clean_path, "/") || strings.contains(clean_path, "..")
			if invalid_path {
				delete(path)
				continue
			}

			rest := arg_part[after_path:]
			comma_idx := strings.index_byte(rest, ',')
			if comma_idx < 0 {
				delete(path)
				continue
			}
			second_arg := strings.trim_space(rest[comma_idx + 1:])

			heredoc_idx := strings.index(second_arg, "<<")
			is_squiggly := false
			is_single_quoted := false
			opts_str := ""
			if heredoc_idx >= 0 {
				after_heredoc := second_arg[heredoc_idx + 2:]
				if len(after_heredoc) > 0 && after_heredoc[0] == '~' {
					is_squiggly = true
					after_heredoc = after_heredoc[1:]
				} else if len(after_heredoc) > 0 && after_heredoc[0] == '-' {
					after_heredoc = after_heredoc[1:]
				}
				after_heredoc = strings.trim_space(after_heredoc)
				term_end := 0
				for term_end < len(after_heredoc) {
					ch := after_heredoc[term_end]
					if ch == ')' || ch == ',' || ch == ']' || ch == ' ' || ch == '\t' || ch == '\r' {
						break
					}
					term_end += 1
				}
				raw_term := after_heredoc[:term_end]
				opts_str = after_heredoc[term_end:]
				is_single_quoted = len(raw_term) >= 2 && raw_term[0] == '\'' && raw_term[len(raw_term)-1] == '\''
			}

			min_indent := -1
			if is_squiggly {
				for rl in raw_lines {
					if len(strings.trim_space(rl)) == 0 {
						continue
					}
					indent := 0
					for indent < len(rl) && (rl[indent] == ' ' || rl[indent] == '\t') {
						indent += 1
					}
					if min_indent < 0 || indent < min_indent {
						min_indent = indent
					}
				}
			}
			if min_indent < 0 {
				min_indent = 0
			}

			content_builder := strings.builder_make(context.temp_allocator)
			append_newline := !strings.contains(opts_str, "append_newline: false")
			for rl, idx in raw_lines {
				line_to_write := rl
				if is_squiggly && min_indent > 0 {
					strip := min(min_indent, len(rl))
					line_to_write = rl[strip:]
				}
				strings.write_string(&content_builder, line_to_write)
				if append_newline || idx < len(raw_lines) - 1 {
					strings.write_byte(&content_builder, '\n')
				}
			}

			content := strings.to_string(content_builder)
			no_overwrite := strings.contains(opts_str, "overwrite: false")

			append(files, cask.Preflight_File{
				path         = strings.clone(clean_path, context.allocator),
				content      = strings.clone(content, context.allocator),
				raw          = is_single_quoted,
				raw_path     = is_path_single_quoted,
				no_overwrite = no_overwrite,
			})
			strings.builder_destroy(&content_builder)
			delete(path)
			continue
		}

		if !is_file_write {
			continue
		}

		in_preflight := len(scope_stack) > 0 && scope_stack[len(scope_stack) - 1].is_preflight
		if !in_preflight {
			continue
		}

		current_os := len(scope_stack) > 0 ? scope_stack[len(scope_stack) - 1].os_scope : ""
		is_active := is_active_os_for_target(current_os, target_os)
		if !is_active {
			continue
		}

		// Determine whether path argument is single-quoted
		is_path_single_quoted := false
		for j := 0; j < len(arg_part); j += 1 {
			if arg_part[j] == '\'' {
				is_path_single_quoted = true
				break
			} else if arg_part[j] == '"' {
				break
			}
		}

		// Extract target path (first quoted string)
		path, after_path := read_first_quoted(arg_part)
		if len(path) == 0 || after_path <= 0 {
			if len(path) > 0 {
				delete(path)
			}
			continue
		}

		// Clean up "#{staged_path}/" or "{{staged_path}}/" prefix if present on expandable paths
		clean_path := path
		if !is_path_single_quoted {
			if strings.has_prefix(clean_path, "#{staged_path}/") {
				clean_path = clean_path[len("#{staged_path}/"):]
			} else if strings.has_prefix(clean_path, "{{staged_path}}/") {
				clean_path = clean_path[len("{{staged_path}}/"):]
			}
		}

		// Reject absolute paths and directory traversal
		invalid_path := strings.has_prefix(clean_path, "/") || strings.contains(clean_path, "..")
		if invalid_path {
			delete(path)
			continue
		}

		rest := arg_part[after_path:]
		comma_idx := strings.index_byte(rest, ',')
		if comma_idx < 0 {
			delete(path)
			continue
		}
		second_arg := strings.trim_space(rest[comma_idx + 1:])

		// Check if second argument is a quoted string
		if len(second_arg) > 0 && (second_arg[0] == '"' || second_arg[0] == '\'') {
			is_single_quoted := second_arg[0] == '\''
			if content_str, content_end := read_first_quoted(second_arg); content_end > 0 {
				opts_str := second_arg[content_end:]
				no_overwrite := strings.contains(opts_str, "overwrite: false")
				final_content := content_str
				if is_write_file {
					if !strings.contains(opts_str, "append_newline: false") && !strings.has_suffix(final_content, "\n") {
						new_content := strings.concatenate({final_content, "\n"}, context.allocator)
						delete(final_content)
						final_content = new_content
					}
				}

				append(files, cask.Preflight_File{
					path         = strings.clone(clean_path, context.allocator),
					content      = final_content,
					raw          = is_single_quoted,
					raw_path     = is_path_single_quoted,
					no_overwrite = no_overwrite,
				})
				delete(path)
				continue
			} else if len(content_str) > 0 {
				delete(content_str)
			}
		}

		delete(path)
	}
}

// extract_target_from_hash looks for `target: "value"` in a string that
// follows an artifact's source path. Returns "" if not present.
extract_target_from_hash :: proc(s: string) -> string {
	idx := strings.index(s, "target")
	if idx < 0 {
		return ""
	}
	// Find the next `:` after `target`.
	for j := idx + len("target"); j < len(s); j += 1 {
		if s[j] == ':' {
			for k := j + 1; k < len(s); k += 1 {
				if s[k] == '"' || s[k] == '\'' {
					val, _ := read_quoted_string(s, k)
					return val
				}
			}
			return ""
		}
		if !(s[j] == ' ' || s[j] == '\t') {
			return ""
		}
	}
	return ""
}

interpolate_cask_string :: proc(s, version, arch: string, variables: []Ruby_Variable) -> string {
	b := strings.builder_make(context.temp_allocator)
	defer strings.builder_destroy(&b)

	version_first := version
	version_second := ""
	if comma := strings.index_byte(version, ','); comma >= 0 {
		version_first = version[:comma]
		version_second = version[comma + 1:]
	}

	i := 0
	for i < len(s) {
		if strings.has_prefix(s[i:], "#{") {
			num_backslashes := 0
			k := i - 1
			for k >= 0 && s[k] == '\\' {
				num_backslashes += 1
				k -= 1
			}
			if num_backslashes % 2 == 1 {
				// Escaped with backslash (e.g. `\#{version}`), treat '#' as literal
				strings.write_byte(&b, s[i])
				i += 1
				continue
			}
		}

		if strings.has_prefix(s[i:], "#{version.csv.first}") {
			strings.write_string(&b, version_first)
			i += len("#{version.csv.first}")
			continue
		}
		if strings.has_prefix(s[i:], "#{version.csv.second}") {
			strings.write_string(&b, version_second)
			i += len("#{version.csv.second}")
			continue
		}
		if strings.has_prefix(s[i:], "#{version}") {
			strings.write_string(&b, version)
			i += len("#{version}")
			continue
		}
		if strings.has_prefix(s[i:], "#{arch}") {
			strings.write_string(&b, arch)
			i += len("#{arch}")
			continue
		}
		if strings.has_prefix(s[i:], "#{HOMEBREW_PREFIX}") {
			strings.write_string(&b, platform.get_homebrew_prefix())
			i += len("#{HOMEBREW_PREFIX}")
			continue
		}
		if strings.has_prefix(s[i:], "{{HOMEBREW_PREFIX}}") {
			strings.write_string(&b, platform.get_homebrew_prefix())
			i += len("{{HOMEBREW_PREFIX}}")
			continue
		}
		if strings.has_prefix(s[i:], "#{Dir.home}") {
			home := os.get_env("HOME", context.temp_allocator)
			strings.write_string(&b, home)
			i += len("#{Dir.home}")
			continue
		}
		if strings.has_prefix(s[i:], "{{Dir.home}}") {
			home := os.get_env("HOME", context.temp_allocator)
			strings.write_string(&b, home)
			i += len("{{Dir.home}}")
			continue
		}

		matched_var := false
		for v in variables {
			pattern := strings.concatenate({"#{", v.name, "}"}, context.temp_allocator)
			if strings.has_prefix(s[i:], pattern) {
				strings.write_string(&b, v.value)
				i += len(pattern)
				matched_var = true
				break
			}
		}
		if matched_var {
			continue
		}

		strings.write_byte(&b, s[i])
		i += 1
	}
	return strings.clone(strings.to_string(b), context.allocator)
}

// read_quoted_string reads a quoted string starting at position `start`.
// Returns the value (without surrounding quotes) and the index of the
// character after the closing quote. Returns "", -1 if the start position
// is not a quote.
read_quoted_string :: proc(src: string, start: int) -> (string, int) {
	if start >= len(src) {
		return "", -1
	}
	delim := src[start]
	if delim != '"' && delim != '\'' {
		return "", -1
	}
	b := strings.builder_make(context.temp_allocator)
	for j := start + 1; j < len(src); j += 1 {
		c := src[j]
		if c == '\\' && j + 1 < len(src) {
			// Preserve the escaped character; we don't interpret Ruby
			// escape sequences in detail.
			strings.write_byte(&b, c)
			strings.write_byte(&b, src[j + 1])
			j += 1
			continue
		}
		if c == delim {
			return strings.clone(strings.to_string(b), context.allocator), j + 1
		}
		// Detect interpolation `#{...}` and resolve `version`; leave
		// other interpolations literal.
		if c == '#' && j + 1 < len(src) && src[j + 1] == '{' {
			end := strings.index(src[j + 2:], "}")
			if end >= 0 {
				name := src[j + 2:j + 2 + end]
				if name == "version" {
					// Caller should have interpolated already; leave
					// the literal text for visibility.
				}
				strings.write_string(&b, "#{")
				strings.write_string(&b, name)
				strings.write_byte(&b, '}')
				j = j + 2 + end
				continue
			}
		}
		strings.write_byte(&b, c)
	}
	return strings.clone(strings.to_string(b), context.allocator), -1
}

// read_first_quoted returns the first quoted string in `s` and the index
// immediately after it. Returns "", 0 if none found.
read_first_quoted :: proc(s: string) -> (string, int) {
	for i := 0; i < len(s); i += 1 {
		if s[i] == '"' || s[i] == '\'' {
			return read_quoted_string(s, i)
		}
	}
	return "", 0
}

// read_bareword reads a Ruby bareword identifier starting at `start`.
// Returns the identifier and the index immediately after it, or "", -1
// if the start is not an identifier character.
read_bareword :: proc(src: string, start: int) -> (string, int) {
	if start >= len(src) || !is_ident_start(src[start]) {
		return "", -1
	}
	b := strings.builder_make(context.temp_allocator)
	for j := start; j < len(src); j += 1 {
		c := src[j]
		if is_ident_cont(c) {
			strings.write_byte(&b, c)
		} else {
			return strings.clone(strings.to_string(b), context.allocator), j
		}
	}
	return strings.clone(strings.to_string(b), context.allocator), len(src)
}

is_ident_start :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_'
}

is_ident_cont :: proc(c: byte) -> bool {
	return is_ident_start(c) || (c >= '0' && c <= '9') || c == '?' || c == '!'
}
