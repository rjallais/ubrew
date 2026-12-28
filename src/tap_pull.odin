// Tap git-pull supervisor backed by core:nbio (io_uring on Linux, kqueue on
// BSD/macOS, IOCP on Windows).
//
// Runs `git pull --ff-only` for a batch of taps using non-blocking fork-per-pull
// plus nbio.timeout-driven WNOHANG reaping. No TINA shard threads, no 800 ms
// finish grace, no self-SIGTERM, and no process-wide signal mask takeover.
//
// Failure semantics: fork failure, nonzero exit, reap error, and global-budget
// expiry all mark the job failed (false). git pull is idempotent; a failure is
// retried on the next update.

package main

import "core:nbio"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"
import "platform"

// Max concurrent git children. Matches the legacy window (16): GitHub
// throttles concurrent fetches to a handful anyway.
PULL_MAX_CONCURRENCY :: 16
// Reap poll interval using core:nbio io_uring timeout.
PULL_TICK_DURATION :: 20 * time.Millisecond
// Global budget for the whole batch. On expiry outstanding pulls are
// SIGKILLed (no lock-holding orphans) and marked failed — partial results,
// never a hang.
PULL_DEADLINE :: 10 * time.Minute
// Budget for the synchronous git-config captures before spawning
// one pull (shared across both reads and any buffer retries). Config reads are normally instant; a blocking include.path
// (FIFO, hung filesystem) must not stall the supervisor past its
// cancellation/deadline checks.
TAP_CONFIG_CAPTURE_TIMEOUT :: 5 * time.Second

// Global list of git child PIDs that remained unreaped past the 2-second
// cleanup grace window (e.g. stuck in uninterruptible I/O). Drained
// non-blockingly on subsequent pull batches so they don't stay zombies.
@(private)
deferred_pull_reap_mu: sync.Mutex
@(private)
deferred_pull_reap_pids: [dynamic]posix.pid_t

@(private)
defer_pull_reap_pid :: proc(pid: posix.pid_t) {
	if pid <= 0 do return
	sync.mutex_lock(&deferred_pull_reap_mu)
	defer sync.mutex_unlock(&deferred_pull_reap_mu)
	append(&deferred_pull_reap_pids, pid)
}

@(private)
drain_deferred_pull_reaps :: proc() {
	sync.mutex_lock(&deferred_pull_reap_mu)
	defer sync.mutex_unlock(&deferred_pull_reap_mu)
	i := 0
	for i < len(deferred_pull_reap_pids) {
		reaped, _ := platform.try_reap_pid(deferred_pull_reap_pids[i])
		if reaped {
			unordered_remove(&deferred_pull_reap_pids, i)
		} else {
			i += 1
		}
	}
}

// Pull_Job is caller-owned and read-only during the batch.
Pull_Job :: struct {
	name: string, // borrowed; for logging only
	dest: string, // borrowed; passed as git -C <dest>
}

Pull_Slot :: struct {
	pid:    posix.pid_t,
	job:    int, // index into jobs; -1 = free
	active: bool,
}

PullSupervisor :: struct {
	jobs:            []Pull_Job,
	results:         []bool,
	slots:           [PULL_MAX_CONCURRENCY]Pull_Slot,
	next_job:        int,
	done_count:      int,
	max_concurrency: int,
	start_tick:      time.Tick,
	done:            bool,
}

@(private)
pull_schedule_tick :: proc(self: ^PullSupervisor) {
	op := nbio.timeout(PULL_TICK_DURATION, pull_nbio_tick_cb)
	if op != nil {
		op.user_data[0] = self
	}
}

@(private)
pull_nbio_tick_cb :: proc(op: ^nbio.Operation) {
	self := (^PullSupervisor)(op.user_data[0])
	if self == nil do return

	pull_reap_ready(self)

	if self.done_count >= len(self.jobs) {
		self.done = true
		return
	}
	// Cancellation: children run in their own process groups, so the
	// terminal's Ctrl-C reached only this parent. Forward the captured
	// signal to the child groups and stop scheduling; the post-loop
	// cleanup escalates TERM/KILL within a bounded grace, reaps, and
	// the guard restore re-raises the signal.
	if sig, cancelled := platform.cancellation_requested(); cancelled {
		platform.forward_cancellation_to_children(sig)
		self.done = true
		return
	}
	if time.tick_since(self.start_tick) >= PULL_DEADLINE {
		// Deadline expired: no new pulls; cleanup will SIGKILL active ones.
		self.done = true
		return
	}
	pull_spawn_wave(self)

	pull_schedule_tick(self)
}

// pull_free_slot returns a free slot index, or -1 when at capacity.
@(private)
pull_free_slot :: proc(self: ^PullSupervisor) -> int {
	count := 0
	for &slot in self.slots {
		if count >= self.max_concurrency do return -1
		if !slot.active do return count
		count += 1
	}
	return -1
}

// tap_pull_argv builds the non-interactive git pull argv shared by the
// TINA supervisor, the legacy fan-out, and git_pull_ff_only. Supervised
// children run in their own process group: an ssh passphrase/host-key
// prompt on /dev/tty would SIGTTIN-stop the child with no way to answer
// (core.askPass only covers git's HTTPS credential prompts), hanging the
// legacy path forever. BatchMode makes ssh fail fast instead.
//
// The -c core.sshCommand override is built from the transport Git would
// actually select, in Git's precedence order: a configured
// core.sshCommand first, then the GIT_SSH program, then plain ssh.
// Overriding with plain ssh when only GIT_SSH is set would mask identity
// wrappers and custom transports. GIT_SSH_COMMAND outranks every
// core.sshCommand override in Git, so when it is set the non-interactive
// options are applied to its value and the transformed command is passed
// in the child's environment instead (preserving its transport and
// highest precedence); a core override alone would be ignored and ssh
// could SIGTTIN-stop on a terminal prompt. Non-interactive options are
// variant-aware (ssh.variant /
// GIT_SSH_VARIANT): OpenSSH gets an effective BatchMode=yes, plink/putty
// get -batch, and tortoiseplink (Git adds -batch itself) and simple
// (host + remote command only) are left untouched so wrapper argument
// contracts are preserved. An unknown program under auto detection is
// also left untouched: Git probes it with -G during the pull and
// selects ssh or simple itself, so appending OpenSSH options here
// would break simple wrappers Git would have handled.
// tap_ssh_config_argv reads config in the target tap's own repository
// context, so tap-local config and includeIf.gitdir-selected settings
// are honoured instead of ubrew's current directory. Pure, so tests can
// pin the dest scoping.
@(private)
tap_git_config_argv :: proc(dest, key: string) -> [6]string {
	return {"git", "-C", dest, "config", "--get", key}
}

@(private)
tap_ssh_config_argv :: proc(dest: string) -> [6]string {
	return tap_git_config_argv(dest, "core.sshCommand")
}

// tap_config_remaining returns the preparation budget left: the
// per-spawn config timeout, further capped by the batch deadline
// when the caller threaded one through. Each capture in one spawn
// preparation shares the budget, so retries and the second config
// read cannot push preparation past the deadline.
@(private)
tap_config_remaining :: proc(start: time.Tick, budget: time.Duration) -> time.Duration {
	return budget - time.tick_since(start)
}

// tap_ssh_variant_for resolves the ssh variant for dest: GIT_SSH_VARIANT
// wins over ssh.variant config, as in Git. ok=false when the configured
// variant could not be read whole within timeout.
// tap_git_config_exit_ok reports whether a `git config --get` exit
// code means the read itself succeeded: 0 (key present) or 1 (key
// absent). Fatal errors (128, e.g. a malformed included config)
// must not read as an absent key.
@(private)
tap_git_config_exit_ok :: proc(exit_code: int) -> bool {
	return exit_code == 0 || exit_code == 1
}

@(private)
tap_ssh_variant_for :: proc(dest: string, timeout: time.Duration) -> (string, bool) {
	variant := strings.trim_space(os.get_env("GIT_SSH_VARIANT", context.temp_allocator))
	if len(variant) == 0 {
		variant_argv := tap_git_config_argv(dest, "ssh.variant")
		buf := make([]u8, 256, context.temp_allocator)
		out, truncated, completed, exec_failed, exit_code := platform.exec_cmd_capture_bounded_status("git", variant_argv[:], buf, timeout)
		if truncated || !completed || exec_failed || !tap_git_config_exit_ok(exit_code) {
			return "", false
		}
		variant = strings.trim_space(out)
	}
	return variant, true
}

// tap_ssh_command returns how to make the pull's ssh transport
// non-interactive: either a -c core.sshCommand override value, or
// per-child environment overrides carrying a transformed
// GIT_SSH_COMMAND (which outranks core.sshCommand in Git, so a core
// override would be ignored). ok=false when the configured transport
// could not be read whole: the caller then spawns without any override
// so Git keeps its original transport selection instead of a plain-ssh
// substitute. A failed capture must never read as "key absent".
@(private)
tap_ssh_command :: proc(dest: string, budget: time.Duration) -> (override: string, env_overrides: []string, ok: bool) {
	prep_start := time.tick_now()
	if env_command, present := os.lookup_env_alloc("GIT_SSH_COMMAND", context.temp_allocator); present && len(env_command) > 0 {
		variant, vok := tap_ssh_variant_for(dest, tap_config_remaining(prep_start, budget))
		if !vok {
			return "", nil, false
		}
		// Preserve the value bytes exactly (significant whitespace
		// included); only the variant-aware options are applied.
		transformed := tap_ssh_command_transform(env_command, variant)
		env := make([]string, 1, context.temp_allocator)
		env[0] = strings.concatenate({"GIT_SSH_COMMAND=", transformed}, context.temp_allocator)
		return "", env, true
	}
	argv := tap_ssh_config_argv(dest)
	configured := ""
	// A configured command longer than the capture buffer would be
	// truncated into a broken override (e.g. an unmatched quote), so
	// retry with larger buffers until the complete value fits.
	sizes := [4]int{1024, 16384, 65536, 1048576}
	captured := false
	for size in sizes {
		buf := make([]u8, size, context.temp_allocator)
		// Raw capture: whitespace in the value is significant (e.g. an
		// escaped trailing space in a -F path). Strip only the single
		// newline record delimiter `git config --get` appends.
		out, truncated, completed, exec_failed, exit_code := platform.exec_cmd_capture_bounded_status("git", argv[:], buf, tap_config_remaining(prep_start, budget), true, false)
		if !completed || exec_failed || !tap_git_config_exit_ok(exit_code) {
			return "", nil, false
		}
		if !truncated {
			configured = strings.trim_suffix(out, "\n")
			captured = true
			break
		}
	}
	if !captured {
		return "", nil, false
	}
	variant, vok := tap_ssh_variant_for(dest, tap_config_remaining(prep_start, budget))
	if !vok {
		return "", nil, false
	}
	// GIT_SSH is a program path; preserve it exactly, trailing spaces
	// included, and let the quoting in tap_ssh_command_resolved carry it.
	git_ssh := os.get_env("GIT_SSH", context.temp_allocator)
	return tap_ssh_command_resolved(configured, git_ssh, variant), nil, true
}

// tap_ssh_command_resolved builds the -c core.sshCommand value from the
// configured core.sshCommand ("" when unset), the GIT_SSH program (""
// when unset), and the ssh variant ("" or "auto" to detect from the
// command, as Git does). Pure, so tests do not depend on the developer's
// ambient Git configuration or environment.
@(private)
tap_ssh_command_resolved :: proc(configured, git_ssh, variant: string) -> string {
	command := configured
	if len(command) == 0 && len(git_ssh) > 0 {
		// GIT_SSH is a program path, not a shell command; quote it so a
		// path with spaces or shell characters survives core.sshCommand's
		// shell invocation.
		command = tap_shell_quote(git_ssh)
	}
	if len(command) == 0 {
		// Default to plain ssh and fall through variant dispatch: an
		// explicit simple variant (GIT_SSH_VARIANT/ssh.variant) may
		// select an ssh wrapper from PATH that accepts only host +
		// remote command, so embedding -o BatchMode=yes here would
		// break it; normal OpenSSH still gets BatchMode below.
		command = "ssh"
	}
	return strings.concatenate({"core.sshCommand=", tap_ssh_command_transform(command, variant)}, context.temp_allocator)
}

// tap_ssh_command_transform applies the variant-aware non-interactive
// options to one ssh shell command (core.sshCommand or
// GIT_SSH_COMMAND value), preserving its transport otherwise.
@(private)
tap_ssh_command_transform :: proc(command, variant: string) -> string {
	switch tap_ssh_variant(command, variant) {
	case "ssh":
		return tap_ssh_ensure_batch_mode(command)
	case "plink", "putty":
		return tap_ssh_ensure_batch_flag(command)
	case:
		// tortoiseplink (Git appends -batch itself), simple (host +
		// remote command only), unknown variants (Git rejects them
		// itself), and unknown programs under auto detection (Git
		// probes them with -G and picks ssh or simple): preserve the
		// configured argument contract exactly.
		return command
	}
}

// tap_ssh_program_index returns the word index of the actual ssh
// program in a shell command, unwrapping transparent prefixes that
// exec the program with its arguments unchanged: leading shell
// assignments (FOO=bar ssh ...), env (with its options and
// assignments), command, and exec. Without this, `env ssh -o
// BatchMode=no` auto-detects as an unknown program and the pull
// stays interactive. Returns -1 when no program can be proven
// (expandable or unrecognized wrapper options): auto detection then
// leaves the command to Git's own probing.
// With syntactic=true (explicit variant, where the transport is
// already known to be SSH/plink), an expandable word in executable
// position is still the executable: `env "$MY_SSH"` must receive its
// options after "$MY_SSH", not after env. Variant auto-detection
// keeps syntactic=false: an expandable program proves nothing about
// the variant, so Git's own probing decides.
// env's split-string option (`-S`, `--split-string`, attached or
// separate operand, also in a short-option cluster such as `-iS`)
// is a boundary of the same kind: env splits the operand into the
// program and its leading arguments, and every following word is a
// program argument, so under an explicit variant the operand word
// itself is the program position and enforced options belong after
// it (`env -S "$MY_SSH_COMMAND" -o BatchMode=yes`), never inside
// env's own option list, which rejects -o. Auto-detection keeps
// returning -1 for it: what the split string expands to proves
// nothing about the variant. The detailed form also reports
// whether the index came from a split-string operand, whose
// basename need not spell ssh/plink even though it is where the
// transport is named (see tap_ssh_invocation_index).
@(private)
tap_ssh_program_index :: proc(words: []string, syntactic := false) -> int {
	idx, _ := tap_ssh_program_index_detailed(words, syntactic)
	return idx
}

@(private)
tap_ssh_program_index_detailed :: proc(words: []string, syntactic := false) -> (int, bool) {
	// is_assignment judges a decoded word, for env's own
	// arguments: env parses NAME=value itself, so a quoted
	// 'NAME=value' behind env is still an assignment to env.
	is_assignment :: proc(word: string) -> bool {
		eq := strings.index_byte(word, '=')
		if eq <= 0 {
			return false
		}
		for c, i in word[:eq] {
			if !(c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
			     i > 0 && c >= '0' && c <= '9') {
				return false
			}
		}
		return true
	}
	// is_shell_assignment judges the raw word: a shell
	// assignment needs an unquoted name immediately followed
	// by an unquoted '='. Decoding first would discard that
	// distinction and skip a quoted executable ('NAME=value'
	// -i key) as an assignment, selecting -i as the program.
	// The value may be quoted or expand (NAME='a b',
	// NAME="$HOME"); only name and '=' must be bare.
	is_shell_assignment :: proc(word: string) -> bool {
		if len(word) == 0 || !(word[0] == '_' || word[0] >= 'a' && word[0] <= 'z' ||
		   word[0] >= 'A' && word[0] <= 'Z') {
			return false
		}
		i := 1
		for i < len(word) && (word[i] == '_' || word[i] >= 'a' && word[i] <= 'z' ||
		    word[i] >= 'A' && word[i] <= 'Z' || word[i] >= '0' && word[i] <= '9') {
			i += 1
		}
		return i < len(word) && word[i] == '='
	}
	basename :: proc(word: string) -> string {
		program := strings.to_lower(word, context.temp_allocator)
		if idx := strings.last_index_byte(program, '/'); idx >= 0 {
			program = program[idx + 1:]
		}
		if idx := strings.last_index_byte(program, '\\'); idx >= 0 {
			program = program[idx + 1:]
		}
		return program
	}
	// split_string_word reports whether a decoded env argument is
	// the split-string option, and whether its operand is attached
	// to the same word (-Sssh, --split-string=ssh, -iSssh) rather
	// than the next word (-S ssh, --split-string ssh, -iS ssh).
	// In a short-option cluster only flag letters (-i/-0) may
	// precede S: an operand-taking letter (-u/-C) consumes the
	// rest of the word, so the S in -uS is -u's operand, and any
	// other letter makes the cluster unrecognized, S or not.
	split_string_word :: proc(w: string) -> (is_split, attached: bool) {
		if w == "-S" || w == "--split-string" {
			return true, false
		}
		if strings.has_prefix(w, "--split-string=") {
			return true, true
		}
		if len(w) > 2 && w[0] == '-' && w[1] != '-' {
			for j := 1; j < len(w); j += 1 {
				switch w[j] {
				case 'i', '0':
				case 'S':
					return true, j < len(w) - 1
				case:
					return false, false
				}
			}
		}
		return false, false
	}
	// skip_redirection returns the index past a redirection
	// operator word and its separate target, when words[i] is
	// one: `2> "$SSH_LOG" ssh` runs ssh with stderr redirected,
	// so the operator is not the program (inserting options
	// after it would rewrite the redirection target), and the
	// same holds behind env/command/exec, where the shell strips
	// the redirection before the wrapper runs. The target may
	// expand; it cannot change which program follows.
	skip_redirection :: proc(words: []string, i: int) -> (int, bool) {
		if is_redirection, attached := tap_shell_redirection(words[i]); is_redirection {
			if !attached && i + 1 < len(words) {
				return i + 2, true
			}
			return i + 1, true
		}
		return i, false
	}
	i := 0
	// Shell assignments are recognized only in leading command
	// position. Behind env/command/exec an assignment-shaped
	// word is the program itself (exec NAME=value tries to run
	// it), except env's own arguments, judged in env_loop.
	at_command_start := true
	prefix_loop: for i < len(words) {
		if next, skipped := skip_redirection(words, i); skipped {
			i = next
			continue
		}
		word := tap_shell_decode(words[i])
		if at_command_start && is_shell_assignment(words[i]) {
			// An assignment value may expand; it cannot change
			// which program follows.
			i += 1
			continue
		}
		at_command_start = false
		if tap_shell_word_expandable(words[i]) {
			if syntactic {
				return i, false
			}
			return -1, false
		}
		switch basename(word) {
		case "env", "env.exe":
			i += 1
			env_loop: for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				w := tap_shell_decode(words[i])
				if is_split, attached := split_string_word(w); is_split {
					// env -S "$MY_SSH_COMMAND": the operand
					// (attached, or the next word) is split
					// into the program and its leading
					// arguments, so it is the program
					// position and following words are
					// program arguments. Checked before the
					// expandable-word return below so an
					// attached expandable operand
					// (--split-string="$MY_SSH_COMMAND")
					// still reports the split boundary.
					// Without an explicit variant, or with
					// the operand missing, no program is
					// proven.
					if !syntactic {
						return -1, false
					}
					if attached {
						return i, true
					}
					if i + 1 < len(words) {
						return i + 1, true
					}
					return -1, false
				}
				// Recognized env options are consumed before
				// the expandable-word judgement below: an
				// attached expandable operand
				// (--chdir="$DIR", -C"$DIR") is still env's
				// option, not the executable, and treating it
				// as the program inserted ssh options into
				// env's own argument list, which env rejects.
				// Only a word no recognized option form
				// matches can be the expandable executable
				// (env "$MY_SSH").
				switch {
				case w == "--":
					i += 1
					break env_loop
				case is_assignment(w):
					i += 1
				case w == "-i" || w == "--ignore-environment" || w == "-0" || w == "--null" || w == "-":
					i += 1
				case w == "-u" || w == "--unset" || w == "-C" || w == "--chdir":
					i += 2
				case strings.has_prefix(w, "--unset=") || strings.has_prefix(w, "--chdir="):
					i += 1
				case len(w) > 2 && w[0] == '-' && w[1] != '-':
					// Short-option cluster: -i/-0 are flags; -u/-C
					// take the rest of the word or the next word.
					consumed_next := false
					valid := true
					for j := 1; j < len(w); j += 1 {
						switch w[j] {
						case 'i', '0':
						case 'u', 'C':
							consumed_next = j == len(w) - 1
							j = len(w)
						case:
							valid = false
							j = len(w)
						}
					}
					if !valid {
						if tap_shell_word_expandable(words[i]) {
							// Not a proven env option: the
							// expandable word may be the
							// executable (env "$MY_SSH"
							// with a leading dash in its
							// expansion).
							if syntactic {
								return i, false
							}
							return -1, false
						}
						return -1, false
					}
					i += 2 if consumed_next else 1
				case strings.has_prefix(w, "-"):
					if tap_shell_word_expandable(words[i]) {
						if syntactic {
							return i, false
						}
						return -1, false
					}
					return -1, false // unrecognized env option
				case:
					break env_loop
				}
			}
		case "command":
			i += 1
			for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				w := tap_shell_decode(words[i])
				if w == "-p" || w == "--" {
					i += 1
					if w == "--" {
						break
					}
					continue
				}
				if strings.has_prefix(w, "-") {
					return -1, false // -v/-V print instead of exec'ing
				}
				break
			}
		case "exec":
			i += 1
			exec_loop: for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				w := tap_shell_decode(words[i])
				switch {
				case w == "-c" || w == "-l" || w == "-cl" || w == "-lc":
					i += 1
				case w == "--":
					i += 1
					// The program follows, but it may itself be a
					// transparent prefix (`exec -- env ... ssh`):
					// keep unwrapping instead of selecting it.
					break exec_loop
				case w == "-a":
					i += 2
				case strings.has_prefix(w, "-a") && len(w) > 2:
					i += 1
				case strings.has_prefix(w, "-"):
					return -1, false
				case:
					// As above: `exec env FOO=bar ssh` must unwrap
					// env, not select it as the transport (the
					// inserted -o would land on env, which rejects
					// it). Plain `exec ssh` and an expandable
					// program word are settled by the outer loop.
					break exec_loop
				}
			}
			if i >= len(words) {
				return -1, false
			}
			continue prefix_loop
		case:
			return i, false
		}
	}
	return -1, false
}

// tap_ssh_variant resolves the effective variant: an explicit variant
// wins; ""/"auto" detects from the command's program basename the way
// Git does: exact tortoiseplink/plink/putty/ssh names (each optionally
// .exe), never substrings — a wrapper named e.g. myplinkwrapper is an
// unknown program Git probes and may classify simple, so it must not
// receive plink's -batch here.
// Any other program is "auto": Git probes unknown programs with -G
// during the pull and falls back to simple when the probe fails, so
// treating them as OpenSSH here would append -o options a simple
// wrapper rejects. Leaving the command untouched preserves Git's own
// detection; an explicit ssh variant still opts a wrapper into
// BatchMode.
@(private)
tap_ssh_variant :: proc(command, variant: string) -> string {
	v := strings.to_lower(strings.trim_space(variant), context.temp_allocator)
	if len(v) > 0 && v != "auto" {
		return v
	}
	words := tap_shell_words(command)
	program_idx := tap_ssh_program_index(words[:])
	if program_idx < 0 {
		return "auto"
	}
	program := strings.to_lower(tap_shell_decode(words[program_idx]), context.temp_allocator)
	if idx := strings.last_index_byte(program, '/'); idx >= 0 {
		program = program[idx + 1:]
	}
	// Windows paths in core.sshCommand may use backslashes.
	if idx := strings.last_index_byte(program, '\\'); idx >= 0 {
		program = program[idx + 1:]
	}
	switch program {
	case "tortoiseplink", "tortoiseplink.exe":
		return "tortoiseplink"
	case "plink", "plink.exe":
		return "plink"
	case "putty", "putty.exe":
		return "putty"
	case "ssh", "ssh.exe":
		return "ssh"
	}
	return "auto"
}

// tap_ssh_ensure_batch_mode makes the effective OpenSSH BatchMode yes.
// OpenSSH uses the first obtained value, so an existing -o BatchMode=no
// (any case, optional spaces around '=') is rewritten in place rather
// than appended after; a "BatchMode" substring elsewhere (e.g. an
// identity filename) is not a setting and does not suppress the append.
// Shell expansions are opaque to that scan: `ssh $UBREW_SSH_OPTIONS`
// with UBREW_SSH_OPTIONS='-o BatchMode=no' would put the expanded
// setting first, so when an expandable word precedes any explicit
// setting (or there is none) the enforced option is inserted before
// that word instead of appended after it. An expandable operand keeps
// its option: insertion goes before the option word consuming it.
// tap_ssh_scan walks option words (skipping the program word and
// any transparent wrapper prefix before it)
// tracking options that consume an operand, so operands are never
// mistaken for options or for the "--" terminator: in
// `ssh -F -oBatchMode=no` the -oBatchMode=no is a config filename, and
// in `ssh -i --` the -- is an identity filename. It returns the insert
// index for appended options (before a real "--" terminator, since Git
// appends the remote host after the configured command and
// OpenSSH/plink would treat an option after "--" as the destination),
// plus a per-word operand mask for existing-setting scans. Words after
// a real terminator are not options. The scan likewise stops at a
// shell separator token: words after `&&`/`;`/`|`/... belong to the
// next command, so an option appended past one would land on that
// command (`ssh; echo done -o BatchMode=yes`) and a BatchMode=no
// spelled there is not SSH's setting.
// tap_shell_is_separator reports whether a raw word is exactly a
// shell separator token as tap_shell_words emits them (&&, ||, ;,
// ;;, ;&, ;;&, |, |&, &, newline, and the spaced grouping words
// "(" and ")"). The raw word is judged, not the decoded one: a
// quoted '&&' is an argument, not a separator.
// tap_shell_separator_len returns the length of the unquoted
// separator starting at command[i], or 0 when none starts there.
// Redirection spellings that contain a separator character are not
// separators: >&2/<&0/2>&1 (the & belongs to the redirection),
// &>file/&>>file (likewise), and >|file (clobber). Parentheses are
// not split out when attached to a word: <(...) process
// substitution and ((...)) arithmetic would not survive the
// space-join, and a spaced "(" or ")" already arrives as its own
// word.
@(private)
tap_shell_is_separator :: proc(word: string) -> bool {
	switch word {
	case "&&", "||", ";", ";;", ";&", ";;&", "|", "|&", "&", "\n", "\r\n", "(", ")":
		return true
	}
	return false
}

@(private)
tap_shell_separator_len :: proc(command: string, i: int) -> int {
	if i >= len(command) {
		return 0
	}
	// A > or < immediately before the separator character only
	// makes it part of a redirection when that character is itself
	// unescaped: in `a\>&echo` the \> is literal argument content
	// and the & backgrounds the command, unlike 2>&1.
	prev_escaped := false
	if i >= 2 {
		backslashes := 0
		for j := i - 2; j >= 0 && command[j] == '\\'; j -= 1 {
			backslashes += 1
		}
		prev_escaped = backslashes % 2 == 1
	}
	switch command[i] {
	case '\n':
		return 1
	case '\r':
		if i + 1 < len(command) && command[i + 1] == '\n' {
			return 2
		}
	case ';':
		if i + 1 < len(command) && command[i + 1] == ';' {
			if i + 2 < len(command) && command[i + 2] == '&' {
				return 3 // ;;&
			}
			return 2 // ;;
		}
		if i + 1 < len(command) && command[i + 1] == '&' {
			return 2 // ;&
		}
		return 1
	case '|':
		if i > 0 && command[i - 1] == '>' && !prev_escaped {
			return 0 // >| clobber redirection
		}
		if i + 1 < len(command) && (command[i + 1] == '|' || command[i + 1] == '&') {
			return 2 // || or |&
		}
		return 1
	case '&':
		if i > 0 && (command[i - 1] == '>' || command[i - 1] == '<') && !prev_escaped {
			return 0 // >&2, <&0, 2>&1
		}
		if i + 1 < len(command) && command[i + 1] == '>' {
			return 0 // &> / &>> redirection
		}
		if i + 1 < len(command) && command[i + 1] == '&' {
			return 2 // &&
		}
		return 1
	}
	return 0
}

// tap_shell_redirection reports whether word is a shell redirection
// operator (`2>`, `>`, `>>`, `<`, `&>`, `2>&1`, `>file`, ...), and
// whether its target is attached to the same word. A quoted or
// escaped operator is a literal argument, not a redirection. The
// target of a bare operator is the next word: it is a filename, so
// option scans must never rewrite it (`ssh 2> -oBatchMode=no` logs
// to a file of that name) and inserted options must never land
// between operator and target (`ssh 2> "$LOG"`).
@(private)
tap_shell_redirection :: proc(word: string) -> (is_redirection, attached_target: bool) {
	if len(word) == 0 || word[0] == '\'' || word[0] == '"' || word[0] == '\\' {
		return false, false
	}
	i := 0
	for i < len(word) && word[i] >= '0' && word[i] <= '9' {
		i += 1
	}
	if i < len(word) && word[i] == '&' && i + 1 < len(word) && word[i + 1] == '>' {
		i += 1 // &> / &>> form; fall through to the '>' handling
	}
	if i >= len(word) || (word[i] != '>' && word[i] != '<') {
		return false, false
	}
	// A bare fd number before the operator is part of it; digits
	// alone (i == len) were handled above. `2>`, `>`, `<` qualify.
	op := word[i]
	i += 1
	if i < len(word) && word[i] == op {
		i += 1 // >> or <<
	}
	if i < len(word) && (word[i] == '&' || word[i] == '|') {
		i += 1 // >&2, >|file
	}
	return true, i < len(word)
}

// tap_ssh_split_pending_option reports whether words[idx] is an
// env split-string operand (`env -S 'ssh -i'`, attached
// `-S'ssh -i'` / `--split-string='ssh -i'`) whose split body ends
// with an option still awaiting its operand, so the NEXT shell
// word is that operand (`env -S 'ssh -i' "$KEY"`): inserting
// enforced options between the split operand and that word would
// make the inserted option the identity/config operand. Returns
// the trailing token, the split prefix (`-S`, `--split-string=`,
// or "" for a separate operand), and the body without the token.
@(private)
tap_ssh_split_pending_option :: proc(words: []string, idx: int, plink: bool) -> (token, prefix, body: string, pending: bool) {
	if idx < 0 || idx >= len(words) {
		return "", "", "", false
	}
	decoded := tap_shell_decode(words[idx])
	body = decoded
	if idx > 0 {
		prev := tap_shell_decode(words[idx - 1])
		// Separate operand: previous word is the split option
		// itself (or a cluster ending in S with nothing attached).
		separate := prev == "-S" || prev == "--split-string"
		if !separate && len(prev) > 2 && prev[0] == '-' && prev[1] != '-' && prev[len(prev) - 1] == 'S' {
			separate = true
			for j := 1; j < len(prev) - 1; j += 1 {
				if prev[j] != 'i' && prev[j] != '0' {
					separate = false
				}
			}
		}
		if !separate {
			// Attached forms carry the body in this word.
			if strings.has_prefix(decoded, "--split-string=") {
				prefix = "--split-string="
				body = decoded[len(prefix):]
			} else if len(decoded) > 2 && decoded[0] == '-' && decoded[1] != '-' {
				attached := false
				for j := 1; j < len(decoded); j += 1 {
					if decoded[j] == 'S' {
						prefix = decoded[:j + 1]
						body = decoded[j + 1:]
						attached = true
						break
					}
					if decoded[j] != 'i' && decoded[j] != '0' {
						break
					}
				}
				if !attached {
					return "", "", "", false
				}
			} else {
				return "", "", "", false
			}
		}
	} else {
		return "", "", "", false
	}
	trimmed := strings.trim_right(body, " \t")
	if len(trimmed) == 0 {
		return "", "", "", false
	}
	start := len(trimmed)
	for start > 0 && trimmed[start - 1] != ' ' && trimmed[start - 1] != '\t' {
		start -= 1
	}
	token = trimmed[start:]
	// A quoted trailing token ('-i' / "-i" in env's split syntax)
	// is the same option once env splits it.
	if len(token) >= 2 && (token[0] == '\'' || token[0] == '"') && token[len(token) - 1] == token[0] {
		token = token[1:len(token) - 1]
	}
	if plink {
		switch strings.to_lower(token, context.temp_allocator) {
		case "-p", "-l", "-pw", "-i", "-m", "-load", "-proxycmd", "-nc", "-d", "-l2", "-r", "-log", "-sshlog", "-sessionlog":
			return token, prefix, strings.trim_right(trimmed[:start], " \t"), true
		}
		return "", "", "", false
	}
	if is_redirection, attached := tap_shell_redirection(token); is_redirection && !attached {
		return token, prefix, strings.trim_right(trimmed[:start], " \t"), true
	}
	if len(token) < 2 || token[0] != '-' || token[1] == '-' {
		return "", "", "", false
	}
	ssh_operand_opts :: "BbcDEeFIiJLlmOoPpQRSWw"
	for j := 1; j < len(token); j += 1 {
		if strings.index_byte(ssh_operand_opts, token[j]) >= 0 {
			if j == len(token) - 1 {
				return token, prefix, strings.trim_right(trimmed[:start], " \t"), true
			}
			return "", "", "", false // earlier letter consumes the rest
		}
	}
	return "", "", "", false
}

// tap_ssh_expose_split_pending_option rewrites a split operand
// ending in an operand-awaiting option into the same command with
// that option as a following shell word (`env -S 'ssh -i' "$KEY"`
// -> `env -S ssh -i "$KEY"`), so the ordinary option scan keeps
// the option attached to its operand and enforced options insert
// before it, never between it and the operand. Only when the raw
// operand word carries no shell expansion: requoting the decoded
// body would otherwise move expansions between quoting contexts.
// Expandable operands keep their spelling; tap_ssh_scan still
// marks the following word as the pending option's operand.
@(private)
tap_ssh_expose_split_pending_option :: proc(words: ^[dynamic]string, idx: int, plink: bool) {
	token, prefix, body, pending := tap_ssh_split_pending_option(words[:], idx, plink)
	if !pending || len(body) == 0 || tap_shell_word_expandable(words[idx]) {
		return
	}
	words[idx] = tap_shell_quote(strings.concatenate({prefix, body}, context.temp_allocator))
	inject_at(words, idx + 1, token)
}

@(private)
tap_ssh_scan :: proc(words: [dynamic]string, plink: bool, program_idx := 0) -> (insert_at: int, is_operand: []bool) {
	is_operand = make([]bool, len(words), context.temp_allocator)
	insert_at = len(words)
	// OpenSSH single-letter options taking an operand (attached or
	// next word). plink's are mostly long; the short ones listed take
	// the next word.
	ssh_operand_opts :: "BbcDEeFIiJLlmOoPpQRSWw"
	i := program_idx + 1
	// env -S 'ssh -i' "$KEY": the word after the split operand is
	// the trailing option's operand, not a free argument.
	if _, _, _, pending := tap_ssh_split_pending_option(words[:], program_idx, plink); pending && i < len(words) && !tap_shell_is_separator(words[i]) {
		is_operand[i] = true
		i += 1
	}
	for i < len(words) {
		if tap_shell_is_separator(words[i]) {
			insert_at = i
			break
		}
		if is_redirection, attached := tap_shell_redirection(words[i]); is_redirection {
			if !attached && i + 1 < len(words) {
				is_operand[i + 1] = true
				i += 2
			} else {
				i += 1
			}
			continue
		}
		word := tap_shell_decode(words[i])
		if word == "--" {
			insert_at = i
			break
		}
		if len(word) < 2 || word[0] != '-' {
			i += 1
			continue
		}
		if plink {
			switch strings.to_lower(word, context.temp_allocator) {
			case "-p", "-l", "-pw", "-i", "-m", "-load", "-proxycmd", "-nc", "-d", "-l2", "-r", "-log", "-sshlog", "-sessionlog":
				if i + 1 < len(words) {
					is_operand[i + 1] = true
					i += 2
					continue
				}
			}
			i += 1
			continue
		}
		// Combined short options: walk letters; an operand-taking
		// letter consumes the rest of the word, or the next word
		// when it is last.
		consumed_next := false
		for j := 1; j < len(word); j += 1 {
			if strings.index_byte(ssh_operand_opts, word[j]) < 0 {
				continue
			}
			if j == len(word) - 1 && i + 1 < len(words) {
				is_operand[i + 1] = true
				consumed_next = true
			}
			break
		}
		i += 2 if consumed_next else 1
	}
	return insert_at, is_operand
}

// tap_shell_word_expandable reports whether the shell would expand
// part of word: an unquoted or double-quoted $parameter/$(...) or
// backtick substitution. Single-quoted spans and backslash-escaped
// characters are literal. The expansion's value is unknowable here,
// so callers must assume it can introduce whole option words.
@(private)
tap_shell_word_expandable :: proc(word: string) -> bool {
	quote: u8 = 0
	for i := 0; i < len(word); i += 1 {
		c := word[i]
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			continue
		}
		if c == '\\' && i + 1 < len(word) {
			// Inside double quotes a backslash escapes only $, `,
			// ", \\ and newline; before anything else both bytes
			// stay literal and the next byte cannot start an
			// expansion either way.
			i += 1
			continue
		}
		if quote == 0 && (c == '\'' || c == '"') {
			quote = c
			continue
		}
		if quote == '"' && c == '"' {
			quote = 0
			continue
		}
		if c == '`' {
			return true
		}
		if c == '$' && i + 1 < len(word) {
			n := word[i + 1]
			if n == '{' || n == '(' || n == '*' || n == '@' || n == '#' ||
			   n == '?' || n == '-' || n == '$' || n == '!' || n == '_' ||
			   (n >= 'a' && n <= 'z') || (n >= 'A' && n <= 'Z') ||
			   (n >= '0' && n <= '9') {
				return true
			}
		}
	}
	return false
}

// tap_shell_script_forwards_zero reports whether the wrapper script
// forwards its $0 (or ${0...}) to the transport. Such a wrapper
// needs no injected placeholder: the first inserted option becomes
// $0 and is forwarded as SSH's first argument, while injecting `--`
// would forward that `--` ahead of the options and SSH would treat
// the following -o as the destination. A $0 inside single quotes or
// escaped is literal text, not forwarding.
@(private)
tap_shell_script_forwards_zero :: proc(script_word: string) -> bool {
	script := tap_shell_decode(script_word)
	quote: u8 = 0
	for i := 0; i < len(script); i += 1 {
		c := script[i]
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			continue
		}
		if c == '\\' && i + 1 < len(script) {
			i += 1
			continue
		}
		if quote == 0 && (c == '\'' || c == '"') {
			quote = c
			continue
		}
		if quote == '"' && c == '"' {
			quote = 0
			continue
		}
		if c == '$' && i + 1 < len(script) {
			if script[i + 1] == '0' {
				return true
			}
			if script[i + 1] == '{' && i + 2 < len(script) && script[i + 2] == '0' &&
			   (i + 3 >= len(script) || script[i + 3] == '}' || script[i + 3] == ':' ||
			    script[i + 3] == '-' || script[i + 3] == '+' || script[i + 3] == '=' ||
			    script[i + 3] == '?' || script[i + 3] == '#' || script[i + 3] == '%' ||
			    script[i + 3] == '/' || script[i + 3] == '[') {
				return true
			}
		}
	}
	return false
}

// tap_shell_c_script_boundary locates the $0 placeholder for a
// wrapper whose script is at script_idx: the first non-redirection
// word after the script. Redirections after the script
// (`sh -c 'exec ssh "$@"' 2>/dev/null --`) belong to the shell
// command itself, wherever they sit, and are not positional:
// mistaking `2>/dev/null` for $0 would insert the SSH options
// before the real placeholder, forwarding them as the destination.
// Both attached (`2>/dev/null`) and separate-target (`2>
// /dev/null`) forms are skipped, operator and target together; a
// quoted `'2>/dev/null'` is a literal word and stays the
// placeholder. When only redirections follow the script there is
// no $0 yet: the boundary is the last redirection word, so the
// caller's scan and insertion start after the complete
// redirections — never between a bare operator and its target —
// and needs_placeholder asks it to inject a `--` placeholder ahead
// of the inserted options or they would become $0 themselves,
// unless the script forwards $0 to the transport, in which case
// becoming $0 is exactly how the first option reaches SSH and an
// injected `--` would be forwarded ahead of it as a bogus argument.
@(private)
tap_shell_c_script_boundary :: proc(words: [dynamic]string, script_idx: int) -> (boundary_idx: int, needs_placeholder, is_wrapper: bool, found_script_idx: int) {
	j := script_idx + 1
	for j < len(words) {
		is_redirection, attached := tap_shell_redirection(words[j])
		if !is_redirection {
			break
		}
		j += 1 if attached else 2
	}
	if j < len(words) {
		return j, false, true, script_idx
	}
	boundary_idx = script_idx
	if len(words) > script_idx + 1 {
		boundary_idx = len(words) - 1
	}
	return boundary_idx, !tap_shell_script_forwards_zero(words[script_idx]), true, script_idx
}

// tap_shell_c_boundary detects a shell `-c` wrapper in executable
// position (`sh -c 'exec "$MY_SSH" "$@"' --`): the first
// non-redirection word after the script is the wrapper's $0
// placeholder and only the words after it are forwarded to SSH, so
// the wrapper's `--` is a positional boundary, not SSH's option
// terminator. Inserting options before it would assign them to
// $0/$1 and corrupt the forwarded arguments. Returns the index of
// the $0 word (scans and insertion start after it); when the
// command ends at the script, or only redirections follow it,
// there is no $0 yet and needs_placeholder is set as described on
// tap_shell_c_script_boundary.
@(private)
tap_shell_c_boundary :: proc(words: [dynamic]string, program_idx: int) -> (boundary_idx: int, needs_placeholder, is_wrapper: bool, script_idx: int) {
	program := strings.to_lower(tap_shell_decode(words[program_idx]), context.temp_allocator)
	if idx := strings.last_index_byte(program, '/'); idx >= 0 {
		program = program[idx + 1:]
	}
	if idx := strings.last_index_byte(program, '\\'); idx >= 0 {
		program = program[idx + 1:]
	}
	switch program {
	case "sh", "bash", "zsh", "dash", "ash", "ksh", "mksh", "yash",
	     "sh.exe", "bash.exe", "zsh.exe":
	case:
		return program_idx, false, false, -1
	}
	// The script is the first non-option word after the complete
	// option list: every letter of a cluster is a flag (`-ce` is
	// -c plus -e, not -c with an attached script "e"; `-ec` and
	// `-c -e` mean the same), and each `o` in a cluster consumes
	// one following option-name word (`-co errexit 'script'`,
	// `-oc errexit 'script'`). Reading the script early would
	// place inserted SSH options where the shell assigns them to
	// $0/$1 instead of forwarding them.
	pending_c := false
	i := program_idx + 1
	for i < len(words) {
		if is_redirection, attached := tap_shell_redirection(words[i]); is_redirection {
			i += 1 if attached else 2
			continue
		}
		word := tap_shell_decode(words[i])
		if word == "--" || word == "-" {
			// End of options: with -c pending the next word is
			// the script; without it, a script file follows.
			if !pending_c || i + 1 >= len(words) {
				return program_idx, false, false, -1
			}
			return tap_shell_c_script_boundary(words, i + 1)
		}
		if len(word) < 2 || (word[0] != '-' && word[0] != '+') {
			if !pending_c {
				// A script file operand: not a -c wrapper
				// whose arguments we can model.
				return program_idx, false, false, -1
			}
			return tap_shell_c_script_boundary(words, i)
		}
		if word[1] == '-' {
			// Long shell option, e.g. --login. Most are flag-only,
			// but a few take a separate operand word (bash
			// --rcfile/--init-file, yash --rcfile/--profile):
			// skipping only the option would leave its operand
			// as the first non-option word, rejecting the -c
			// wrapper and inserting SSH options after the script
			// where the shell assigns them to $0. The
			// --option=value form is a single word already.
			i += 1
			switch word {
			case "--rcfile", "--init-file", "--profile":
				i += 1 // consume the operand word
			}
			continue
		}
		o_operands := 0
		for j := 1; j < len(word); j += 1 {
			switch word[j] {
			case 'c':
				pending_c = true
			case 'o':
				o_operands += 1
			case 'O':
				// bash -O/+O takes a shopt-name operand word,
				// like -o; other shells reject or flag it, so
				// only bash consumes the following word.
				if program == "bash" || program == "bash.exe" {
					o_operands += 1
				}
			}
		}
		i += 1 + o_operands
	}
	return program_idx, false, false, -1
}


// tap_program_basename is the lowercased final path component of a
// program word, for invocation matching.
@(private)
tap_program_basename :: proc(word: string) -> string {
	program := strings.to_lower(tap_shell_decode(word), context.temp_allocator)
	if idx := strings.last_index_byte(program, '/'); idx >= 0 {
		program = program[idx + 1:]
	}
	if idx := strings.last_index_byte(program, '\\'); idx >= 0 {
		program = program[idx + 1:]
	}
	return program
}

// tap_ssh_invocation_index locates the actual SSH (or plink)
// invocation in a compound shell command whose first simple command
// is setup, e.g. `cd "$HOME" && exec ssh "$@"`: treating `cd` as
// the SSH program would insert options before "$HOME", which cd
// rejects, so the pull fails before SSH starts. Only a program in
// command position (start, or after a shell separator, unwrapping
// assignments/env/command/exec) whose basename matches counts; an
// argument that merely spells ssh does not. Separators and the
// then/do/else keywords are judged on the raw word: tap_shell_words
// emits unquoted separators as their own tokens however they were
// spaced (`cd "$HOME"&&exec ssh` included), while a quoted '&&' or
// 'then' is an argument and starts no command.
// When no named invocation is proven, an env split-string operand
// in command position is still where the transport is named under
// the explicit variant the caller already established
// (`cd "$HOME" && env -S "$MY_SSH_COMMAND"`): its basename need
// not spell ssh, but options belong after the operand, not after
// the setup command. The last such operand wins, and a named
// invocation anywhere outranks it, so an env -S setup command
// before a named ssh is never mistaken for the transport.
// Returns -1 when neither is proven, leaving the caller's fallback
// (the first program is the transport under an explicit variant).
@(private)
tap_ssh_invocation_index :: proc(words: []string, names: []string) -> int {
	command_start := true
	split_candidate := -1
	for i in 0 ..< len(words) {
		if command_start {
			if idx, via_split := tap_ssh_program_index_detailed(words[i:], true); idx >= 0 {
				program := tap_program_basename(words[i + idx])
				for name in names {
					if program == name {
						return i + idx
					}
				}
				if via_split {
					split_candidate = i + idx
				}
			}
			command_start = false
		}
		if tap_shell_is_separator(words[i]) {
			command_start = true
			continue
		}
		switch words[i] {
		case "then", "do", "else":
			command_start = true
		}
	}
	return split_candidate
}

// Tap_Shell_Raw_Edit is one replacement in a raw (still-quoted)
// shell word: raw[start:end] is replaced by text, already encoded
// for the quoting context at that span (see
// tap_shell_encode_raw_edit). A zero-width span is an insertion.
@(private)
Tap_Shell_Raw_Edit :: struct {
	start: int,
	end:   int,
	text:  string,
}

// tap_shell_encode_raw_edit encodes plain replacement text (a
// BatchMode assignment or an inserted `-o BatchMode=yes `, neither
// of which contains quotes, `$`, backticks, or backslashes) for
// insertion into a raw shell word at a span whose first decoded
// byte sat in start_ctx and whose last sat in end_ctx (0 =
// unquoted, '\'' or '"' = inside that quote; for an insertion both
// are the context at the insertion point). Inside quotes the text
// is literal as-is; unquoted, text containing spaces is wrapped in
// single quotes so it stays part of the same outer word. When the
// span crossed a quote boundary, the start quote is closed and the
// end quote reopened after the text, so the raw bytes following
// the span keep the quoting context they originally had.
@(private)
tap_shell_encode_raw_edit :: proc(text: string, start_ctx, end_ctx: u8) -> string {
	body := text
	if start_ctx == 0 && strings.contains(text, " ") {
		body = strings.concatenate({"'", text, "'"}, context.temp_allocator)
	}
	if start_ctx == end_ctx {
		return body
	}
	suffix := make([dynamic]u8, context.temp_allocator)
	if start_ctx != 0 {
		append(&suffix, start_ctx) // close the start quote
	}
	if end_ctx != 0 {
		append(&suffix, end_ctx) // reopen the end quote
	}
	return strings.concatenate({body, string(suffix[:])}, context.temp_allocator)
}

// tap_ssh_rewrite_embedded_batch_mode enforces BatchMode at the SSH
// invocation inside a shell -c wrapper script (`sh -c 'exec ssh -o
// BatchMode=no "$@"' --`): options inserted after the $0 placeholder
// are forwarded after the embedded setting, and OpenSSH keeps the
// first value, so the embedded assignment itself must be rewritten
// (or an enforced option inserted ahead of an embedded expandable
// word that could introduce BatchMode=no). Returns true when the
// script now carries BatchMode=yes ahead of the forwarded arguments,
// making an outer insertion unnecessary. The wrapper's positional
// boundary ($0 placeholder and everything after it) is untouched.
//
// The rewrite edits the raw script word in place rather than
// decoding it, joining the inner words, and single-quoting the
// result: the script word's own quoting decides which expansions
// the outer shell performs before the inner shell starts, and
// requoting would move them. In `env KEY=/inner sh -c "exec ssh
// -o BatchMode=no -i \"$KEY\" \"\$@\"" --` the outer shell expands
// $KEY (to the parent's value) while \$@ stays for the inner
// shell; a single-quoted replacement would expand both inside,
// selecting the env-assigned /inner identity instead. Mapping each
// decoded script byte back to its raw span and quoting context
// (tap_shell_decode_mapped) lets the BatchMode edits land without
// disturbing any other byte of the word.
@(private)
tap_ssh_rewrite_embedded_batch_mode :: proc(words: ^[dynamic]string, script_idx: int) -> bool {
	if script_idx < 0 || script_idx >= len(words) {
		return false
	}
	raw_script := words[script_idx]
	script, raw_starts, raw_ends, raw_ctx := tap_shell_decode_mapped(raw_script)
	inner := tap_shell_words(script)
	if len(inner) == 0 {
		return false
	}
	// Byte offset of each inner word within the decoded script:
	// tap_shell_words splits on space/tab and unquoted separators
	// outside quotes, so the words appear in order separated by
	// that whitespace, with separator tokens tiling the script
	// contiguously against their neighbouring words.
	inner_offsets := make([]int, len(inner), context.temp_allocator)
	pos := 0
	for word, idx in inner {
		for pos < len(script) && (script[pos] == ' ' || script[pos] == '\t') {
			pos += 1
		}
		if pos + len(word) > len(script) || script[pos:pos + len(word)] != word {
			return false // cannot map the edit back to the raw word
		}
		inner_offsets[idx] = pos
		pos += len(word)
	}
	// append_word_edit records the raw replacement of inner word
	// idx's whole decoded span by plain text.
	edits := make([dynamic]Tap_Shell_Raw_Edit, context.temp_allocator)
	append_word_edit :: proc(
		edits: ^[dynamic]Tap_Shell_Raw_Edit,
		inner: [dynamic]string,
		inner_offsets: []int,
		raw_starts, raw_ends: []int,
		raw_ctx: []u8,
		idx: int,
		text: string,
	) {
		start := inner_offsets[idx]
		last := start + len(inner[idx]) - 1
		append(edits, Tap_Shell_Raw_Edit{
			start = raw_starts[start],
			end   = raw_ends[last],
			text  = tap_shell_encode_raw_edit(text, raw_ctx[start], raw_ctx[last]),
		})
	}
	program_idx := tap_ssh_program_index(inner[:], true)
	if program_idx < 0 {
		program_idx = 0
	}
	// Setup commands may precede the SSH invocation inside the
	// script (`cd "$HOME" && exec ssh "$@"`): options belong at
	// SSH, never before the setup command's expandable operand.
	if invocation := tap_ssh_invocation_index(inner[:], []string{"ssh", "ssh.exe"}); invocation >= 0 {
		program_idx = invocation
	}
	insert_at, is_operand := tap_ssh_scan(inner, false, program_idx)
	// Positional forwarding ("$@", "$0", "${0}", ...) ends the
	// embedded option list: words after it land after the forwarded
	// destination, and the forwarding word itself is not an
	// expandable option source — outer insertion handles it.
	for i := program_idx + 1; i < insert_at; i += 1 {
		decoded := tap_shell_decode(inner[i])
		if len(decoded) >= 2 && decoded[0] == '$' &&
		   (decoded[1] == '@' || decoded[1] == '*' || decoded[1] == '#' ||
		    (decoded[1] >= '0' && decoded[1] <= '9') ||
		    (decoded[1] == '{' && len(decoded) >= 3 && decoded[2] >= '0' && decoded[2] <= '9')) {
			insert_at = i
			break
		}
	}
	ssh_operand_opts :: "BbcDEeFIiJLlmOPpQRSWw"
	found := false
	found_at := -1
	expandable_at := -1
	expandable_insert_at := -1
	for i := program_idx + 1; i < insert_at; i += 1 {
		if tap_shell_word_expandable(inner[i]) {
			expandable_at = i
			expandable_insert_at = i - 1 if is_operand[i] else i
			if is_operand[i] && i == program_idx + 1 {
				if _, _, _, pending := tap_ssh_split_pending_option(inner[:], program_idx, false); pending {
					expandable_insert_at = i + 1
				}
			}
			break
		}
	}
	for i := program_idx + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			continue
		}
		word := tap_shell_decode(inner[i])
		if len(word) < 2 || word[0] != '-' || word[1] == '-' {
			continue
		}
		for j := 1; j < len(word); j += 1 {
			if word[j] == 'o' {
				rest := word[j + 1:]
				if len(rest) == 0 {
					if i + 1 < len(inner) && tap_is_batch_mode_assignment(tap_shell_decode(inner[i + 1])) {
						append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx, i + 1, "BatchMode=yes")
						found = true
						found_at = i
					}
				} else if tap_is_batch_mode_assignment(tap_shell_decode(rest)) {
					append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx, i,
						strings.concatenate({word[:j + 1], "BatchMode=yes"}, context.temp_allocator))
					found = true
					found_at = i
				}
				break
			}
			if strings.index_byte(ssh_operand_opts, word[j]) >= 0 {
				break
			}
		}
	}
	if expandable_at >= 0 && !(found && found_at < expandable_at) {
		at := inner_offsets[expandable_insert_at]
		append(&edits, Tap_Shell_Raw_Edit{
			start = raw_starts[at],
			end   = raw_starts[at],
			text  = tap_shell_encode_raw_edit("-o BatchMode=yes ", raw_ctx[at], raw_ctx[at]),
		})
	} else if !found {
		return false
	}
	// Apply rightmost first so earlier spans keep their offsets; at
	// a shared start (insertion ahead of a rewritten word) the
	// wider replacement goes first, leaving the insertion before it.
	for i := 1; i < len(edits); i += 1 {
		for j := i; j > 0; j -= 1 {
			a, b := edits[j - 1], edits[j]
			if a.start > b.start || (a.start == b.start && a.end >= b.end) {
				break
			}
			edits[j - 1], edits[j] = b, a
		}
	}
	result := raw_script
	for edit in edits {
		result = strings.concatenate(
			{result[:edit.start], edit.text, result[edit.end:]},
			context.temp_allocator,
		)
	}
	words[script_idx] = result
	return true
}

@(private)
tap_ssh_ensure_batch_mode :: proc(command: string) -> string {
	words := tap_shell_words(command)
	if len(words) == 0 {
		// Whitespace-only command (e.g. GIT_SSH_COMMAND=" " with
		// an explicit ssh variant): no program word to index.
		// Preserve the original for Git to reject instead of
		// aborting on an empty token list.
		return command
	}
	program_idx := tap_ssh_program_index(words[:], true)
	if program_idx < 0 {
		program_idx = 0 // explicit ssh variant: first word is the program
	}
	// Behind a shell -c wrapper, SSH's own argument list starts
	// after the $0 placeholder; scan and insert only there.
	scan_idx, needs_placeholder, _, script_idx := tap_shell_c_boundary(words, program_idx)
	if script_idx < 0 {
		// Compound command with setup before SSH (`cd "$HOME"
		// && exec ssh "$@"` as the whole GIT_SSH_COMMAND):
		// scan and insert at the SSH invocation, not at the
		// setup command.
		if invocation := tap_ssh_invocation_index(words[:], []string{"ssh", "ssh.exe"}); invocation >= 0 {
			program_idx = invocation
			scan_idx = invocation
		}
	}
	if script_idx < 0 {
		tap_ssh_expose_split_pending_option(&words, scan_idx, false)
	}
	// An embedded BatchMode=no inside the wrapper script precedes
	// anything forwarded after $0; rewrite it in place first.
	embedded_batch_yes := tap_ssh_rewrite_embedded_batch_mode(&words, script_idx)
	insert_at, is_operand := tap_ssh_scan(words, false, scan_idx)
	ssh_operand_opts :: "BbcDEeFIiJLlmOPpQRSWw"
	found := false
	found_at := -1
	// First expandable word before the terminator, and where an
	// inserted option must go to precede its expansion without
	// splitting an option from its operand.
	expandable_at := -1
	expandable_insert_at := -1
	for i := scan_idx + 1; i < insert_at; i += 1 {
		if tap_shell_word_expandable(words[i]) {
			expandable_at = i
			// An option operand keeps its option and a redirection
			// operand keeps its operator (`ssh 2> "$LOG"`): in both
			// cases insertion goes before the preceding word, never
			// between operator/option and operand.
			expandable_insert_at = i - 1 if is_operand[i] else i
			if is_operand[i] && i == scan_idx + 1 {
				if _, _, _, pending := tap_ssh_split_pending_option(words[:], scan_idx, false); pending {
					// The option lives inside the split string;
					// inserting before the split operand would
					// hand the option to env, and between the
					// operand and this word would make it the
					// pending option's operand. After the
					// operand word is the first safe slot.
					expandable_insert_at = i + 1
				}
			}
			break
		}
	}
	for i := scan_idx + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			continue
		}
		word := tap_shell_decode(words[i])
		if len(word) < 2 || word[0] != '-' || word[1] == '-' {
			continue
		}
		// Walk the short-option cluster: -o may sit behind flag
		// letters (-vo BatchMode=no); an earlier operand-taking
		// letter consumes the rest, so no -o follows it. -O is a
		// different option (control command), not -o.
		for j := 1; j < len(word); j += 1 {
			if word[j] == 'o' {
				rest := word[j + 1:]
				if len(rest) == 0 {
					if i + 1 < len(words) && tap_is_batch_mode_assignment(tap_shell_decode(words[i + 1])) {
						words[i + 1] = "BatchMode=yes"
						found = true
						found_at = i
					}
				} else if tap_is_batch_mode_assignment(tap_shell_decode(rest)) {
					words[i] = tap_shell_quote(strings.concatenate({word[:j + 1], "BatchMode=yes"}, context.temp_allocator))
					found = true
					found_at = i
				}
				break
			}
			if strings.index_byte(ssh_operand_opts, word[j]) >= 0 {
				break
			}
		}
	}
	if !embedded_batch_yes && expandable_at >= 0 && !(found && found_at < expandable_at) {
		// The expansion may introduce BatchMode=no ahead of any
		// explicit setting; the enforced value must come first.
		inject_at(&words, expandable_insert_at, "-o", "BatchMode=yes")
	} else if !found && !embedded_batch_yes {
		if needs_placeholder {
			// No $0 word yet: without a placeholder the
			// inserted option would become $0 and only its
			// operand would be forwarded to SSH.
			inject_at(&words, insert_at, "--", "-o", "BatchMode=yes")
		} else {
			inject_at(&words, insert_at, "-o", "BatchMode=yes")
		}
	}
	return strings.join(words[:], " ", context.temp_allocator)
}

// tap_is_batch_mode_assignment reports whether s is a BatchMode option
// assignment (case-insensitive keyword). OpenSSH accepts both
// "BatchMode=value" and whitespace-separated "BatchMode value" (the
// latter only survives as one -o word when quoted), with optional
// spaces around the separator. The attached form may also carry the
// "=" separator directly after -o ("-o=BatchMode=no"), so one leading
// "=" in the operand is normalized away before matching.
@(private)
tap_is_batch_mode_assignment :: proc(s: string) -> bool {
	// OpenSSH trims leading whitespace in -o operands (' BatchMode=no').
	operand := strings.trim_left(s, " \t")
	if len(operand) > 0 && operand[0] == '=' {
		operand = strings.trim_left(operand[1:], " \t")
	}
	lower := strings.to_lower(operand, context.temp_allocator)
	if !strings.has_prefix(lower, "batchmode") {
		return false
	}
	rest := lower[len("batchmode"):]
	if len(rest) == 0 {
		return false
	}
	if rest[0] == '=' {
		return len(strings.trim_space(rest[1:])) > 0
	}
	if rest[0] == ' ' || rest[0] == '\t' {
		return len(strings.trim_space(rest)) > 0
	}
	return false
}

// tap_ssh_ensure_batch_flag appends plink/putty's -batch unless present.
@(private)
tap_ssh_ensure_batch_flag :: proc(command: string) -> string {
	words := tap_shell_words(command)
	if len(words) == 0 {
		// Whitespace-only command: preserve it for Git to
		// reject (see tap_ssh_ensure_batch_mode).
		return command
	}
	program_idx := tap_ssh_program_index(words[:], true)
	if program_idx < 0 {
		program_idx = 0 // explicit plink variant: first word is the program
	}
	scan_idx, needs_placeholder, _, script_idx := tap_shell_c_boundary(words, program_idx)
	if script_idx < 0 {
		if invocation := tap_ssh_invocation_index(words[:], []string{"plink", "plink.exe", "putty", "putty.exe"}); invocation >= 0 {
			program_idx = invocation
			scan_idx = invocation
		}
	}
	if script_idx < 0 {
		tap_ssh_expose_split_pending_option(&words, scan_idx, true)
	}
	insert_at, is_operand := tap_ssh_scan(words, true, scan_idx)
	for i in scan_idx + 1 ..< insert_at {
		word := words[i]
		if is_operand[i] {
			continue
		}
		if strings.to_lower(tap_shell_decode(word), context.temp_allocator) == "-batch" {
			return command
		}
	}
	if needs_placeholder {
		inject_at(&words, insert_at, "--", "-batch")
	} else {
		inject_at(&words, insert_at, "-batch")
	}
	return strings.join(words[:], " ", context.temp_allocator)
}

// tap_shell_skip_substitution returns the index just past a shell
// substitution starting at i — $(...), ${...}, or `...` — or i itself
// when none starts there. The span is opaque: spaces, quotes and
// option-looking text inside it belong to the substituted command,
// so word splitting and option rewriting must never reach inside
// (splitting `ssh $(printf '%s' '-oBatchMode=no')` at the inner
// spaces let the BatchMode rewrite replace the closing fragment and
// drop the ')'). Nested substitutions and quoted spans inside are
// skipped with their own quoting rules; an unterminated substitution
// runs to the end of the command.
@(private)
tap_shell_skip_substitution :: proc(command: string, start: int) -> int {
	i := start
	if i >= len(command) {
		return i
	}
	if command[i] == '`' {
		i += 1
		for i < len(command) {
			if command[i] == '\\' && i + 1 < len(command) &&
			   (command[i + 1] == '$' || command[i + 1] == '`' || command[i + 1] == '\\') {
				i += 2
				continue
			}
			if command[i] == '`' {
				return i + 1
			}
			i += 1
		}
		return i
	}
	if command[i] != '$' || i + 1 >= len(command) ||
	   (command[i + 1] != '(' && command[i + 1] != '{') {
		return i
	}
	open := command[i + 1]
	close: u8 = ')' if open == '(' else '}'
	depth := 1
	i += 2
	quote: u8 = 0
	for i < len(command) {
		c := command[i]
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			i += 1
			continue
		}
		if c == '\\' && i + 1 < len(command) {
			// Inside double quotes a backslash escapes only
			// $, `, ", \ and newline; either way the next byte
			// cannot start a substitution or close this one.
			i += 2
			continue
		}
		if end := tap_shell_skip_substitution(command, i); end > i {
			i = end
			continue
		}
		if quote == '"' {
			if c == '"' {
				quote = 0
			}
			i += 1
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
		} else if c == open {
			depth += 1
		} else if c == close {
			depth -= 1
			if depth == 0 {
				return i + 1
			}
		}
		i += 1
	}
	return i
}

// tap_shell_words splits a shell command into words without splitting
// inside single/double quotes, shell substitutions, or after a
// backslash escape. Unquoted shell separators (&&, ||, ;, |, &,
// newline, and their variants; see tap_shell_separator_len) are
// tokens of their own however they are spaced, so
// `cd "$HOME"&&exec ssh` tokenizes the && separately instead of
// gluing it to the neighbouring words and hiding the ssh
// invocation behind it. Quoted or escaped separators stay argument
// content (`-o 'ProxyCommand=echo a&&b'`, `host\&`), as do the
// separator characters inside redirection spellings (2>&1, &>file).
// Words keep their original quoting; joining with single spaces
// preserves meaning for the option rewriting above.
@(private)
tap_shell_words :: proc(command: string) -> [dynamic]string {
	words := make([dynamic]string, context.temp_allocator)
	i := 0
	for i < len(command) {
		for i < len(command) && (command[i] == ' ' || command[i] == '\t') {
			i += 1
		}
		if i >= len(command) {
			break
		}
		if sep_len := tap_shell_separator_len(command, i); sep_len > 0 {
			append(&words, command[i:i + sep_len])
			i += sep_len
			continue
		}
		start := i
		quote: u8 = 0
		for i < len(command) {
			c := command[i]
			if quote != '\'' {
				if end := tap_shell_skip_substitution(command, i); end > i {
					i = end
					continue
				}
			}
			if quote == '\'' {
				if c == '\'' {
					quote = 0
				}
			} else if quote == '"' {
				if c == '\\' && i + 1 < len(command) {
					i += 1
				} else if c == '"' {
					quote = 0
				}
			} else if c == '\'' || c == '"' {
				quote = c
			} else if c == '\\' && i + 1 < len(command) {
				i += 1
			} else if c == ' ' || c == '\t' {
				break
			} else if tap_shell_separator_len(command, i) > 0 {
				break
			}
			i += 1
		}
		append(&words, command[start:i])
	}
	return words
}

// tap_shell_decode resolves shell quoting anywhere in a word, not just
// one surrounding layer: -o"BatchMode=no", -o'BatchMode=no' and
// -oBatchMode\=no all decode to the operand OpenSSH receives.
// Single-quoted spans are literal; inside double quotes a backslash
// escapes only $, `, ", \ and newline; elsewhere it escapes the next
// character. Unterminated quotes decode what is present.
@(private)
tap_shell_decode :: proc(word: string) -> string {
	builder := strings.builder_make(context.temp_allocator)
	i := 0
	for i < len(word) {
		c := word[i]
		switch c {
		case '\'':
			i += 1
			for i < len(word) && word[i] != '\'' {
				strings.write_byte(&builder, word[i])
				i += 1
			}
			i += 1 // closing quote, or past the end if unterminated
		case '"':
			i += 1
			for i < len(word) && word[i] != '"' {
				if word[i] == '\\' && i + 1 < len(word) &&
				   (word[i + 1] == '$' || word[i + 1] == '`' || word[i + 1] == '"' ||
				    word[i + 1] == '\\' || word[i + 1] == '\n') {
					if word[i + 1] != '\n' {
						strings.write_byte(&builder, word[i + 1])
					}
					i += 2
				} else {
					strings.write_byte(&builder, word[i])
					i += 1
				}
			}
			i += 1
		case '\\':
			if i + 1 < len(word) {
				if word[i + 1] != '\n' {
					strings.write_byte(&builder, word[i + 1])
				}
				i += 2
			} else {
				strings.write_byte(&builder, c)
				i += 1
			}
		case:
			strings.write_byte(&builder, c)
			i += 1
		}
	}
	return strings.to_string(builder)
}

// tap_shell_decode_mapped is tap_shell_decode plus, for every
// decoded byte, the raw span it came from (starts/ends, ends
// exclusive) and the quoting context it sat in (0 = unquoted, '\''
// or '"' = inside that quote). Escaped bytes map to their two raw
// bytes; quote characters themselves produce no decoded byte.
// Callers use the map to edit a raw word in place without
// disturbing its quoting or expansion context.
@(private)
tap_shell_decode_mapped :: proc(word: string) -> (string, []int, []int, []u8) {
	bytes := make([dynamic]u8, context.temp_allocator)
	start_list := make([dynamic]int, context.temp_allocator)
	end_list := make([dynamic]int, context.temp_allocator)
	ctx_list := make([dynamic]u8, context.temp_allocator)
	push :: proc(
		bytes: ^[dynamic]u8,
		start_list, end_list: ^[dynamic]int,
		ctx_list: ^[dynamic]u8,
		b: u8,
		start, end: int,
		ctx: u8,
	) {
		append(bytes, b)
		append(start_list, start)
		append(end_list, end)
		append(ctx_list, ctx)
	}
	i := 0
	for i < len(word) {
		c := word[i]
		switch c {
		case '\'':
			i += 1
			for i < len(word) && word[i] != '\'' {
				push(&bytes, &start_list, &end_list, &ctx_list, word[i], i, i + 1, '\'')
				i += 1
			}
			i += 1 // closing quote, or past the end if unterminated
		case '"':
			i += 1
			for i < len(word) && word[i] != '"' {
				if word[i] == '\\' && i + 1 < len(word) &&
				   (word[i + 1] == '$' || word[i + 1] == '`' || word[i + 1] == '"' ||
				    word[i + 1] == '\\' || word[i + 1] == '\n') {
					if word[i + 1] != '\n' {
						push(&bytes, &start_list, &end_list, &ctx_list, word[i + 1], i, i + 2, '"')
					}
					i += 2
				} else {
					push(&bytes, &start_list, &end_list, &ctx_list, word[i], i, i + 1, '"')
					i += 1
				}
			}
			i += 1
		case '\\':
			if i + 1 < len(word) {
				if word[i + 1] != '\n' {
					push(&bytes, &start_list, &end_list, &ctx_list, word[i + 1], i, i + 2, 0)
				}
				i += 2
			} else {
				push(&bytes, &start_list, &end_list, &ctx_list, c, i, i + 1, 0)
				i += 1
			}
		case:
			push(&bytes, &start_list, &end_list, &ctx_list, c, i, i + 1, 0)
			i += 1
		}
	}
	return string(bytes[:]), start_list[:], end_list[:], ctx_list[:]
}

// tap_shell_assignment_shaped reports whether s matches
// NAME=value with a valid shell identifier before the '='.
@(private)
tap_shell_assignment_shaped :: proc(s: string) -> bool {
	eq := strings.index_byte(s, '=')
	if eq <= 0 {
		return false
	}
	for c, i in s[:eq] {
		if !(c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' ||
		     i > 0 && c >= '0' && c <= '9') {
			return false
		}
	}
	return true
}

// tap_shell_quote returns s unchanged when it is a plain shell word,
// otherwise single-quoted with embedded quotes escaped. An
// assignment-shaped word (NAME=value) is quoted even though its
// characters are plain: in command position the shell would read
// it as an environment assignment, not the program GIT_SSH named.
// A path containing '=' (/opt/NAME=value) is not assignment-shaped
// and stays plain.
@(private)
tap_shell_quote :: proc(s: string) -> string {
	plain := len(s) > 0 && !tap_shell_assignment_shaped(s)
	for i := 0; i < len(s); i += 1 {
		c := s[i]
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
		   c == '_' || c == '@' || c == '%' || c == '+' || c == '=' ||
		   c == ':' || c == ',' || c == '.' || c == '/' || c == '-') {
			plain = false
			break
		}
	}
	if plain {
		return s
	}
	escaped, _ := strings.replace_all(s, "'", "'\\''", context.temp_allocator)
	return strings.concatenate({"'", escaped, "'"}, context.temp_allocator)
}

// tap_pull_argv builds the git pull argv plus any per-child environment
// overrides (transformed GIT_SSH_COMMAND; see tap_ssh_command).
tap_pull_argv :: proc(dest: string, config_budget: time.Duration = TAP_CONFIG_CAPTURE_TIMEOUT) -> (argv: []string, env_overrides: []string) {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "git")
	append(&args, "-c", "http.connectTimeout=10")
	append(&args, "-c", "http.lowSpeedLimit=1000")
	append(&args, "-c", "http.lowSpeedTime=30")
	append(&args, "-c", "core.askPass=true")
	if ssh_override, env, ok := tap_ssh_command(dest, config_budget); ok {
		if len(ssh_override) > 0 {
			append(&args, "-c", ssh_override)
		}
		env_overrides = env
	}
	append(&args, "-C", dest, "pull", "--ff-only", "--quiet")
	return args[:], env_overrides
}

// tap_pull_spawn forks one non-interactive git pull child in its own
// process group. Shared by both pull backends and git_pull_ff_only so
// the ssh transport handling cannot diverge between them. Building
// the argv captures git config (bounded, cancellable); if
// cancellation arrived or the batch deadline expired during that
// preparation, no pull is started.
tap_pull_spawn :: proc(dest: string, batch_start: time.Tick = {}, has_deadline := false) -> (posix.pid_t, bool) {
	// Cap preparation by the batch deadline itself, not just the
	// per-spawn config timeout: a config capture starting just
	// before the deadline must end at it, after which the checks
	// below refuse the spawn and the supervisor stops scheduling
	// and cleans up the active children.
	config_budget := TAP_CONFIG_CAPTURE_TIMEOUT
	if has_deadline {
		remaining := PULL_DEADLINE - time.tick_since(batch_start)
		if remaining <= 0 {
			return -1, false
		}
		config_budget = min(config_budget, remaining)
	}
	argv, env_overrides := tap_pull_argv(dest, config_budget)
	if _, cancelled := platform.cancellation_requested(); cancelled {
		return -1, false
	}
	if has_deadline && time.tick_since(batch_start) >= PULL_DEADLINE {
		return -1, false
	}
	// Detached from the controlling terminal: BatchMode covers the
	// destination ssh, but not a jump-host/proxy ssh it spawns
	// (-J / ProxyJump / ProxyCommand, on the command line or in
	// ~/.ssh/config) — that process would prompt on /dev/tty and
	// SIGTTIN-stop this background group until the deadline (or
	// forever on the legacy backend). With no controlling terminal
	// the prompt fails fast, preserving the configured transport.
	return platform.exec_cmd_async_env("git", argv, env_overrides, detach_from_terminal = true)
}

// pull_spawn_wave forks pulls for queued jobs while slots are free.
// Fork failures mark the job failed immediately. Never starts a job
// after cancellation: the initial wave runs before the first tick, so
// the tick's check alone would let a Ctrl-C during spawning launch the
// whole wave.
@(private)
pull_spawn_wave :: proc(self: ^PullSupervisor) {
	for self.next_job < len(self.jobs) {
		if _, cancelled := platform.cancellation_requested(); cancelled {
			return
		}
		if time.tick_since(self.start_tick) >= PULL_DEADLINE {
			return
		}
		slot_idx := pull_free_slot(self)
		if slot_idx < 0 do return
		job := &self.jobs[self.next_job]

		pid, fork_ok := tap_pull_spawn(job.dest, self.start_tick, true)
		if !fork_ok {
			self.results[self.next_job] = false
			self.done_count += 1
		} else {
			self.slots[slot_idx] = Pull_Slot{pid = pid, job = self.next_job, active = true}
		}
		self.next_job += 1
	}
}

// pull_reap_ready WNOHANG-reaps settled children into the results slice.
@(private)
pull_reap_ready :: proc(self: ^PullSupervisor) {
	for &slot in self.slots {
		if !slot.active do continue
		// Peek before reaping: a failed leader may leave descendants
		// in its group, and the zombie leader keeps the group ID
		// reserved while it is signalled. Reaping first would free
		// the ID for reuse before the kill.
		peek := platform.peek_child_exit(slot.pid)
		if peek == .Running do continue
		if peek == .Exited_Failed {
			// Confirmed exit: the zombie still reserves the group
			// ID, so pre-reap group cleanup is safe. .Lost (ECHILD,
			// auto-reaped) must not signal a possibly reused PID.
			platform.kill_live_process_group(slot.pid, .SIGKILL)
		}
		done, reap_ok := platform.try_reap_pid(slot.pid)
		if !done do continue
		self.results[slot.job] = reap_ok
		self.done_count += 1
		slot.active = false
		slot.job = -1
	}
}

// ── Entry points ─────────────────────────────────────────────────────────

// tina_pulls_enabled reports whether the core:nbio-supervised pull path is
// active. UBREW_TINA_PULLS=0/false/no selects the legacy windowed fork/wait
// fan-out in run_update. Also returns false if core:nbio cannot acquire an
// event loop on this host (e.g. io_uring blocked by seccomp). Defaults on.
tina_pulls_enabled :: proc() -> bool {
	v := os.get_env("UBREW_TINA_PULLS", context.temp_allocator)
	if v != "" {
		lower := strings.to_lower(v, context.temp_allocator)
		if v == "0" || lower == "false" || lower == "no" || lower == "off" {
			return false
		}
	}
	return tina_backend_available()
}

// pull_cleanup_active terminates every active slot's process group and
// reaps the leaders, bounded so a child stuck in uninterruptible I/O
// cannot hang return; stragglers are deferred for a later drain.
// Leaders are peeked (waitid WNOWAIT), not reaped, during the TERM
// grace: a zombie leader keeps its PID — hence its process-group ID —
// reserved, so the SIGKILL pass can never signal a reused ID, while
// TERM-ignoring descendants of an exited leader are still reached.
@(private)
pull_cleanup_active :: proc(slots: []Pull_Slot, results: []bool, done_count: ^int) {
	// A .Lost slot (ECHILD: auto-reaped under SIG_IGN, ownership
	// gone) is retired without signalling: its PID/group may have
	// been reused. try_reap_pid unregisters it; confirmed exits and
	// running leaders keep the TERM/KILL group cleanup below.
	any_active := false
	for &slot in slots {
		if !slot.active do continue
		if platform.peek_child_exit(slot.pid) == .Lost {
			_, _ = platform.try_reap_pid(slot.pid)
			results[slot.job] = false
			done_count^ += 1
			slot.active = false
			slot.job = -1
			continue
		}
		platform.kill_live_process_group(slot.pid, .SIGTERM)
		any_active = true
	}
	if !any_active do return
	term_start := time.tick_now()
	for time.tick_since(term_start) < 200 * time.Millisecond {
		still := false
		for &slot in slots {
			if !slot.active do continue
			if platform.peek_child_exit(slot.pid) == .Running {
				still = true
			}
		}
		if !still do break
		time.sleep(10 * time.Millisecond)
	}
	for &slot in slots {
		if !slot.active do continue
		if platform.peek_child_exit(slot.pid) == .Lost {
			_, _ = platform.try_reap_pid(slot.pid)
			results[slot.job] = false
			done_count^ += 1
			slot.active = false
			slot.job = -1
			continue
		}
		platform.kill_live_process_group(slot.pid, .SIGKILL)
	}
	reap_start := time.tick_now()
	for {
		remaining := false
		for &slot in slots {
			if !slot.active do continue
			reaped, _ := platform.try_reap_pid(slot.pid)
			if reaped {
				results[slot.job] = false
				done_count^ += 1
				slot.active = false
				slot.job = -1
			} else {
				remaining = true
			}
		}
		if !remaining || time.tick_since(reap_start) >= 2 * time.Second {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	for &slot in slots {
		if !slot.active do continue
		defer_pull_reap_pid(slot.pid)
		results[slot.job] = false
		done_count^ += 1
		slot.active = false
		slot.job = -1
	}
}

// run_tap_pulls_tina pulls all jobs with at most max_concurrency git children
// in flight, supervised by a core:nbio event loop (io_uring on Linux).
// Returns per-job success flags in job order; the caller owns the slice.
// Empty jobs return immediately without acquiring an event loop.
run_tap_pulls_tina :: proc(jobs: []Pull_Job, max_concurrency: int, allocator := context.allocator) -> (results: []bool, tina_active: bool) {
	results = make([]bool, len(jobs), allocator)
	drain_deferred_pull_reaps()
	if len(jobs) == 0 do return results, false

	if nbio.acquire_thread_event_loop() != nil {
		// Acquisition failed: caller should use the legacy fork/wait path instead.
		return results, false
	}
	defer nbio.release_thread_event_loop()

	sup := PullSupervisor{
		jobs            = jobs,
		results         = results,
		max_concurrency = clamp(max_concurrency, 1, PULL_MAX_CONCURRENCY),
		start_tick      = time.tick_now(),
	}
	for &slot in sup.slots {
		slot.job = -1
	}

	// Capture SIGINT/SIGTERM before the first spawn: children run in
	// their own process groups, so without this a Ctrl-C kills only
	// the parent and the git children keep modifying tap clones
	// unsupervised. The guard is restored (and any captured signal
	// re-raised) after cleanup below.
	cancel_guard := platform.install_cancellation_handler()
	pull_spawn_wave(&sup)
	if sup.done_count < len(sup.jobs) {
		pull_schedule_tick(&sup)
		_ = nbio.run_until(&sup.done)
	}
	// Shared cleanup for cancellation, deadline expiry and early
	// backend tick error. On cancellation the signal was already
	// forwarded by the tick; forward again here to cover paths where
	// no tick ran (cancelled during the initial spawn wave).
	if sig, cancelled := platform.cancellation_requested(); cancelled {
		platform.forward_cancellation_to_children(sig)
	}
	pull_cleanup_active(sup.slots[:], results, &sup.done_count)
	for i in sup.next_job ..< len(sup.jobs) {
		results[i] = false
	}
	if sig, cancelled := platform.restore_cancellation_handler(cancel_guard); cancelled {
		posix.raise(sig)
	}
	return results, true
}

// run_tap_pulls_legacy is the windowed fork/wait backend
// (UBREW_TINA_PULLS=0 and the nbio-acquisition fallback). It carries
// the same cancellation contract as the supervised backend: the
// handler is armed before the first spawn, scheduling stops on
// cancellation, the captured signal is forwarded to the active child
// groups, TERM/KILL cleanup and reaping are bounded, and the signal
// is re-raised after the guard is restored. There is no batch
// deadline on this path (matching its historical behaviour); only
// cancellation bounds the wait.
run_tap_pulls_legacy :: proc(jobs: []Pull_Job, max_concurrency: int, allocator := context.allocator) -> []bool {
	results := make([]bool, len(jobs), allocator)
	drain_deferred_pull_reaps()
	if len(jobs) == 0 do return results
	concurrency := clamp(max_concurrency, 1, PULL_MAX_CONCURRENCY)

	cancel_guard := platform.install_cancellation_handler()
	slots := make([]Pull_Slot, concurrency, context.temp_allocator)
	for &slot in slots {
		slot.job = -1
	}
	next_job := 0
	done_count := 0
	for done_count < len(jobs) {
		if sig, cancelled := platform.cancellation_requested(); cancelled {
			platform.forward_cancellation_to_children(sig)
			break
		}
		// Spawn while slots are free.
		for next_job < len(jobs) {
			if _, cancelled := platform.cancellation_requested(); cancelled {
				break
			}
			slot_idx := -1
			for &slot, i in slots {
				if !slot.active {
					slot_idx = i
					break
				}
			}
			if slot_idx < 0 do break
			pid, fork_ok := tap_pull_spawn(jobs[next_job].dest)
			if !fork_ok {
				results[next_job] = false
				done_count += 1
			} else {
				slots[slot_idx] = Pull_Slot{pid = pid, job = next_job, active = true}
			}
			next_job += 1
		}
		// Reap settled children (peek first, as in pull_reap_ready).
		any_active := false
		for &slot in slots {
			if !slot.active do continue
			peek := platform.peek_child_exit(slot.pid)
			if peek == .Running {
				any_active = true
				continue
			}
			if peek == .Exited_Failed {
				// Confirmed exit only: .Lost must not signal a
				// possibly reused PID/group (see pull_reap_ready).
				platform.kill_live_process_group(slot.pid, .SIGKILL)
			}
			done, reap_ok := platform.try_reap_pid(slot.pid)
			if !done {
				any_active = true
				continue
			}
			results[slot.job] = reap_ok
			done_count += 1
			slot.active = false
			slot.job = -1
		}
		if done_count >= len(jobs) do break
		if !any_active && next_job >= len(jobs) do break
		time.sleep(5 * time.Millisecond)
	}
	if _, cancelled := platform.cancellation_requested(); cancelled {
		// Bounded TERM/KILL cleanup of whatever is still active;
		// unspawned jobs keep their false results.
		pull_cleanup_active(slots, results, &done_count)
	}
	if sig, cancelled := platform.restore_cancellation_handler(cancel_guard); cancelled {
		posix.raise(sig)
	}
	return results
}
