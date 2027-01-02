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
		// shell invocation. A bare name matching a shell builtin
		// (GIT_SSH=command) needs external-program lookup: quoting
		// does not bypass builtins, so `command -o BatchMode=yes`
		// would invoke the shell's command builtin instead of the
		// PATH executable Git would have exec'd. Prefixing env
		// forces the external lookup (env itself is unwrapped by
		// the program scan when options are inserted).
		command = tap_shell_quote(git_ssh)
		if tap_shell_builtin_name(git_ssh) {
			command = strings.concatenate({"env ", command}, context.temp_allocator)
		}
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
	// skip_option_operand advances past an option's separate operand word,
	// skipping any intervening redirections and any separate target consumed
	// by a redirection glued to the operand itself (e.g. `env -u FOO> "$LOG" ssh`).
	skip_option_operand :: proc(words: []string, idx: int) -> int {
		pos := idx
		for pos < len(words) {
			if is_redirection, attached := tap_shell_redirection(words[pos]); is_redirection {
				if !attached && pos + 1 < len(words) {
					pos += 2
				} else {
					pos += 1
				}
				continue
			}
			_, arg_redir := tap_shell_split_glued_redirection(words[pos])
			arg_step := 2 if len(arg_redir) > 0 && tap_glued_redirection_needs_target(arg_redir) && pos + 1 < len(words) else 1
			return pos + arg_step
		}
		return pos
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
		raw_word, glued_redir := tap_shell_split_glued_redirection(words[i])
		skip_redir_target := len(glued_redir) > 0 && tap_glued_redirection_needs_target(glued_redir)
		step := 2 if skip_redir_target && i + 1 < len(words) else 1
		word := tap_shell_decode(raw_word)
		if at_command_start && is_shell_assignment(raw_word) {
			// An assignment value may expand; it cannot change
			// which program follows.
			i += step
			continue
		}
		at_command_start = false
		if tap_shell_word_expandable(raw_word) {
			if syntactic {
				return i, false
			}
			return -1, false
		}
		switch basename(word) {
		case "env", "env.exe":
			i += step
			after_terminator := false
			env_loop: for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				raw_w, w_redir := tap_shell_split_glued_redirection(words[i])
				w_skip_target := len(w_redir) > 0 && tap_glued_redirection_needs_target(w_redir)
				w_step := 2 if w_skip_target && i + 1 < len(words) else 1
				w := tap_shell_decode(raw_w)
				if after_terminator {
					// `env -- FOO=bar ssh`: `--` ends env's
					// options, but assignments after it are
					// still env's, not the executable.
					// Selecting FOO=bar as the program
					// inserted SSH options before the next
					// assignment, which env then tried to
					// execute. Only assignments are consumed
					// here; anything else (including -S) is
					// the program.
					if is_assignment(w) {
						i += w_step
						continue
					}
					break env_loop
				}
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
					i += w_step
					after_terminator = true
				case is_assignment(w):
					i += w_step
				case w == "-i" || w == "--ignore-environment" || w == "-0" || w == "--null" || w == "-" || w == "-v" || w == "--debug" || w == "--list-signal-handling" || w == "--default-signal" || w == "--ignore-signal" || w == "--block-signal":
					i += w_step
				case w == "-u" || w == "--unset" || w == "-C" || w == "--chdir":
					i = skip_option_operand(words, i + w_step)
				case strings.has_prefix(w, "--unset=") || strings.has_prefix(w, "--chdir=") || strings.has_prefix(w, "--default-signal=") || strings.has_prefix(w, "--ignore-signal=") || strings.has_prefix(w, "--block-signal="):
					i += w_step
				case len(w) > 2 && w[0] == '-' && w[1] != '-':
					// Short-option cluster: -i/-0 are flags; -u/-C
					// take the rest of the word or the next word.
					consumed_next := false
					valid := true
					for j := 1; j < len(w); j += 1 {
						switch w[j] {
						case 'i', '0', 'v':
						case 'u', 'C':
							consumed_next = j == len(w) - 1
							j = len(w)
						case:
							valid = false
							j = len(w)
						}
					}
					if !valid {
						if tap_shell_word_expandable(raw_w) {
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
					i = skip_option_operand(words, i + w_step) if consumed_next else i + w_step
				case strings.has_prefix(w, "-"):
					if tap_shell_word_expandable(raw_w) {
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
			i += step
			for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				raw_w, w_redir := tap_shell_split_glued_redirection(words[i])
				w_skip_target := len(w_redir) > 0 && tap_glued_redirection_needs_target(w_redir)
				w_step := 2 if w_skip_target && i + 1 < len(words) else 1
				w := tap_shell_decode(raw_w)
				if w == "-p" || w == "--" {
					i += w_step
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
			i += step
			exec_loop: for i < len(words) {
				if next, skipped := skip_redirection(words, i); skipped {
					i = next
					continue
				}
				raw_w, w_redir := tap_shell_split_glued_redirection(words[i])
				w_skip_target := len(w_redir) > 0 && tap_glued_redirection_needs_target(w_redir)
				w_step := 2 if w_skip_target && i + 1 < len(words) else 1
				w := tap_shell_decode(raw_w)
				switch {
				case w == "-c" || w == "-l" || w == "-cl" || w == "-lc":
					i += w_step
				case w == "--":
					i += w_step
					// The program follows, but it may itself be a
					// transparent prefix (`exec -- env ... ssh`):
					// keep unwrapping instead of selecting it.
					break exec_loop
				case w == "-a":
					i = skip_option_operand(words, i + w_step)
				case strings.has_prefix(w, "-a") && len(w) > 2:
					i += w_step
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

// tap_shell_split_glued_redirection splits a raw shell word at a
// redirection glued to it (`-oBatchMode=no>& 1`,
// `-oBatchMode=no>log`, `BatchMode=no&>log`): tap_shell_words
// keeps the operator in the option word (only separators split
// out), so judging or replacing the whole word would read the
// operator as part of the BatchMode value and then delete it,
// leaving its target (`1`, `log`) as SSH's destination. The
// prefix is the argument proper, to judge and rewrite; the
// suffix is the raw redirection spelling from the operator on,
// to reattach verbatim so its target keeps its quoting and
// expansion context. A quoted or escaped operator
// (`-o'BatchMode=no>&'`, `-oBatchMode=no\>log`) and one inside a
// substitution are argument content, not a redirection, and
// stay in the prefix. With no glued redirection the suffix is
// empty.
@(private)
tap_shell_split_glued_redirection :: proc(word: string) -> (prefix, suffix: string) {
	quote: u8 = 0
	i := 0
	for i < len(word) {
		c := word[i]
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			i += 1
			continue
		}
		if quote == '"' {
			if c == '\\' && i + 1 < len(word) {
				i += 2
				continue
			}
			if end := tap_shell_skip_substitution(word, i); end > i {
				i = end
				continue
			}
			if c == '"' {
				quote = 0
			}
			i += 1
			continue
		}
		if end := tap_shell_skip_substitution(word, i); end > i {
			i = end
			continue
		}
		if c == '\\' && i + 1 < len(word) {
			i += 2
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			i += 1
			continue
		}
		if c == '>' || c == '<' || (c == '&' && i + 1 < len(word) && word[i + 1] == '>') {
			return word[:i], word[i:]
		}
		i += 1
	}
	return word, ""
}

// tap_glued_redirection_needs_target reports whether a glued
// redirection suffix is a bare operator whose target is the
// following shell word (`-v> "$LOG"`, `-o>& 1`): discarding the
// suffix without marking that word let insertion land between
// operator and target (`ssh -v> -o BatchMode=yes "$LOG"`
// redirects to a file named -o). An attached target
// (`-v>log`, `-v>&1`) needs no marking.
@(private)
tap_glued_redirection_needs_target :: proc(suffix: string) -> bool {
	i := 0
	if i + 1 < len(suffix) && suffix[i] == '&' && suffix[i + 1] == '>' {
		i += 1
	}
	if i >= len(suffix) || (suffix[i] != '>' && suffix[i] != '<') {
		return false
	}
	op := suffix[i]
	i += 1
	if i < len(suffix) && suffix[i] == op {
		i += 1
	}
	if i < len(suffix) && (suffix[i] == '&' || suffix[i] == '|') {
		i += 1
	}
	return i >= len(suffix)
}

// tap_word_glued_redirection_needs_target reports whether word
// carries a glued bare redirection whose target is the next
// shell word (`ssh> "$LOG"`).
@(private)
tap_word_glued_redirection_needs_target :: proc(word: string) -> bool {
	_, suffix := tap_shell_split_glued_redirection(word)
	return tap_glued_redirection_needs_target(suffix)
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
	if tap_shell_word_expandable(token) {
		return
	}
	decoded := tap_shell_decode(token)
	if is_redir, _ := tap_shell_redirection(decoded); is_redir {
		return
	}
	for i := 0; i < len(decoded); i += 1 {
		b := decoded[i]
		if !((b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '-') {
			return
		}
	}
	words[idx] = tap_shell_quote(strings.concatenate({prefix, body}, context.temp_allocator))
	inject_at(words, idx + 1, decoded)
}

// tap_ssh_scan walks the option words after the program,
// marking operand words (is_operand) and, for each, the index
// of the consuming option or redirection operator
// (operand_owner, -1 when none). A consuming option keeps its
// operand across intervening shell redirections and their
// targets: in `ssh -i 2>/dev/null "$KEY"` the shell removes
// the redirection before SSH runs, so "$KEY" is still -i's
// operand and enforced options must insert before -i, never
// between the redirection and the key (SSH would consume the
// inserted -o as the identity filename). Redirection targets
// are operands of their operator likewise.
@(private)
tap_ssh_scan :: proc(words: [dynamic]string, plink: bool, program_idx := 0) -> (insert_at: int, is_operand: []bool, operand_owner: []int) {
	is_operand = make([]bool, len(words), context.temp_allocator)
	operand_owner = make([]int, len(words), context.temp_allocator)
	for idx in 0 ..< len(words) {
		operand_owner[idx] = -1
	}
	insert_at = len(words)
	// OpenSSH single-letter options taking an operand (attached or
	// next word). plink's are mostly long; the short ones listed take
	// the next word.
	ssh_operand_opts :: "BbcDEeFIiJLlmOoPpQRSWw"
	// mark_operand marks the operand of the option/operator at
	// owner, searching from start across any redirections (whose
	// targets are marked as their operators' operands). Returns
	// the index just past the operand, or start when no operand
	// word follows (end, separator, or `--`).
	mark_operand :: proc(words: [dynamic]string, is_operand: []bool, operand_owner: []int, owner, start: int) -> int {
		i := start
		for i < len(words) {
			if tap_shell_is_separator(words[i]) {
				return start
			}
			if is_redirection, attached := tap_shell_redirection(words[i]); is_redirection {
				is_operand[i] = true
				operand_owner[i] = owner
				if !attached && i + 1 < len(words) && !tap_shell_is_separator(words[i + 1]) {
					is_operand[i + 1] = true
					operand_owner[i + 1] = i
					i += 2
				} else {
					i += 1
				}
				continue
			}
			break
		}
		if i >= len(words) {
			return start
		}
		// `--` here is the option's operand word, not the
		// option terminator: getopt consumes it as the
		// argument (`ssh -i --` names -- as the identity).
		is_operand[i] = true
		operand_owner[i] = owner
		// The operand word may itself carry a glued bare
		// redirection (`-i "$KEY"> "$LOG"`): its target is the
		// redirection's operand, not a free argument insertion
		// may precede.
		if _, suffix := tap_shell_split_glued_redirection(words[i]);
		   tap_glued_redirection_needs_target(suffix) &&
		   i + 1 < len(words) && !tap_shell_is_separator(words[i + 1]) {
			is_operand[i + 1] = true
			operand_owner[i + 1] = i
			return i + 2
		}
		return i + 1
	}
	i := program_idx + 1
	// A redirection glued to the program word (`ssh> "$LOG"`)
	// keeps its separate target: mark it before choosing an
	// insertion point, or the expandable target reads as a
	// free argument and insertion lands between operator and
	// target (`ssh> -o BatchMode=yes "$LOG"` redirects stdout
	// to a file named -o). The spaced form (`ssh > "$LOG"`)
	// is handled by the redirection branch in the loop below.
	if program_idx >= 0 && program_idx < len(words) {
		if tap_word_glued_redirection_needs_target(words[program_idx]) &&
		   i < len(words) && !tap_shell_is_separator(words[i]) {
			is_operand[i] = true
			operand_owner[i] = program_idx
			i += 1
		}
	}
	// env -S 'ssh -i' "$KEY": the word after the split operand is
	// the trailing option's operand, not a free argument (across
	// any intervening redirection, as above).
	if _, _, _, pending := tap_ssh_split_pending_option(words[:], program_idx, plink); pending && i < len(words) && !tap_shell_is_separator(words[i]) {
		if next := mark_operand(words, is_operand, operand_owner, program_idx, i); next > i {
			i = next
		}
	}
	for i < len(words) {
		if tap_shell_is_separator(words[i]) {
			insert_at = i
			break
		}
		if is_redirection, attached := tap_shell_redirection(words[i]); is_redirection {
			if !attached && i + 1 < len(words) {
				is_operand[i + 1] = true
				operand_owner[i + 1] = i
				i += 2
			} else {
				i += 1
			}
			continue
		}
		// A redirection glued to the option word (`-o>log
		// BatchMode=no`) is not part of the option: judge the
		// prefix, whose last letter may still consume the
		// following operand word.
		option_raw, suffix := tap_shell_split_glued_redirection(words[i])
		word := tap_shell_decode(option_raw)
		if word == "--" {
			insert_at = i
			break
		}
		// A glued bare redirection (`-v> "$LOG"`) makes the next
		// word its target: mark it before judging the option, so
		// insertion never lands between operator and target and
		// a consuming option's operand is the word after it.
		operand_start := i + 1
		if tap_glued_redirection_needs_target(suffix) &&
		   i + 1 < len(words) && !tap_shell_is_separator(words[i + 1]) {
			is_operand[i + 1] = true
			operand_owner[i + 1] = i
			operand_start = i + 2
		}
		if len(word) < 2 || word[0] != '-' {
			i = operand_start
			continue
		}
		if plink {
			switch strings.to_lower(word, context.temp_allocator) {
			case "-p", "-l", "-pw", "-i", "-m", "-load", "-proxycmd", "-nc", "-d", "-l2", "-r", "-log", "-sshlog", "-sessionlog":
				if next := mark_operand(words, is_operand, operand_owner, i, operand_start); next > operand_start {
					i = next
					continue
				}
			}
			i = operand_start
			continue
		}
		// Combined short options: walk letters; an operand-taking
		// letter consumes the rest of the word, or the next word
		// when it is last.
		next_i := operand_start
		for j := 1; j < len(word); j += 1 {
			if strings.index_byte(ssh_operand_opts, word[j]) < 0 {
				continue
			}
			if j == len(word) - 1 {
				if next := mark_operand(words, is_operand, operand_owner, i, operand_start); next > operand_start {
					next_i = next
				}
			}
			break
		}
		i = next_i
	}
	return insert_at, is_operand, operand_owner
}

// tap_operand_index returns the operand word owned by the
// option at owner (see tap_ssh_scan), or -1 when it has none:
// the operand may sit past intervening redirections, so it is
// not necessarily owner+1.
@(private)
tap_operand_index :: proc(words: [dynamic]string, operand_owner: []int, owner: int) -> int {
	for candidate, idx in operand_owner {
		if candidate != owner {
			continue
		}
		// Intervening redirection operators are marked with
		// the consuming option as owner; the operand is the
		// first owned word that is not such an operator.
		if is_redirection, _ := tap_shell_redirection(words[idx]); is_redirection {
			continue
		}
		// A glued bare redirection's target is owned by the
		// option word too (`-o> "$LOG" BatchMode=no`); it is not
		// the option's operand.
		if idx > 0 {
			if _, suffix := tap_shell_split_glued_redirection(words[idx - 1]);
			   tap_glued_redirection_needs_target(suffix) {
				continue
			}
		}
		return idx
	}
	return -1
}

// tap_operand_root_owner follows an operand's owner chain to
// the consuming option: a redirection target between an option
// and its operand is owned by the operator, which is itself
// marked owned by the option, and insertion must precede the
// option, not land between it and the redirection.
@(private)
tap_operand_root_owner :: proc(is_operand: []bool, operand_owner: []int, idx: int) -> int {
	owner := operand_owner[idx]
	for owner >= 0 && owner < len(is_operand) && is_operand[owner] &&
	    operand_owner[owner] >= 0 && operand_owner[owner] != owner {
		owner = operand_owner[owner]
	}
	return owner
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
		if quote == 0 && c == '$' && i + 1 < len(word) && word[i + 1] == '\'' {
			// ANSI-C span is literal text, never an expansion:
			// skip to its closing quote (backslash escapes the
			// next byte, so \' does not close it).
			i += 2
			for i < len(word) && word[i] != '\'' {
				if word[i] == '\\' {
					i += 1
				}
				i += 1
			}
			continue
		}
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

// tap_shell_word_references_zero reports whether word contains an
// unescaped, non-single-quoted $0 (or ${0...}) expansion.
@(private)
tap_shell_word_references_zero :: proc(word: string) -> bool {
	quote: u8 = 0
	for i := 0; i < len(word); i += 1 {
		c := word[i]
		if quote == 0 && c == '$' && i + 1 < len(word) && word[i + 1] == '\'' {
			// ANSI-C span is literal text, never an expansion:
			// skip to its closing quote (backslash escapes the
			// next byte, so \' does not close it).
			i += 2
			for i < len(word) && word[i] != '\'' {
				if word[i] == '\\' {
					i += 1
				}
				i += 1
			}
			continue
		}
		if quote == '\'' {
			if c == '\'' {
				quote = 0
			}
			continue
		}
		if c == '\\' && i + 1 < len(word) {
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
		if c == '$' && i + 1 < len(word) {
			if word[i + 1] == '0' {
				return true
			}
			if word[i + 1] == '{' && i + 2 < len(word) && word[i + 2] == '0' &&
			   (i + 3 >= len(word) || word[i + 3] == '}' || word[i + 3] == ':' ||
			    word[i + 3] == '-' || word[i + 3] == '+' || word[i + 3] == '=' ||
			    word[i + 3] == '?' || word[i + 3] == '#' || word[i + 3] == '%' ||
			    word[i + 3] == '/' || word[i + 3] == '[') {
				return true
			}
		}
	}
	return false
}

// tap_shell_script_forwards_zero reports whether the wrapper script
// forwards its $0 (or ${0...}) to the transport as one of its
// arguments. Such a wrapper needs no injected placeholder: the
// first inserted option becomes $0 and is forwarded as SSH's first
// argument, while injecting `--` would forward that `--` ahead of
// the options and SSH would treat the following -o as the
// destination. A $0 the script merely references elsewhere —
// printed for diagnostics (`printf "%s\n" "$0" >&2; exec ssh
// "$@"`), or consumed as an option operand inside the script
// (`exec ssh -i "$0" "$@"`, where the placeholder is the identity
// filename) — is not forwarding: treating it as such inserted the
// options where the shell assigns them to $0, shifting every
// forwarded argument. A $0 inside single quotes or escaped is
// literal text, not forwarding.
@(private)
tap_shell_script_forwards_zero :: proc(script_word: string) -> bool {
	script := tap_shell_decode(script_word)
	inner := tap_shell_words(script)
	if len(inner) == 0 {
		return false
	}
	// Locate the transport invocation: a named ssh/plink program
	// in command position, else the last simple command that
	// forwards "$@" (the Git arguments reach the transport
	// there, whatever program name it uses), else the first
	// program.
	invocation := tap_ssh_invocation_index(
		inner[:],
		[]string{"ssh", "ssh.exe", "plink", "plink.exe", "putty", "putty.exe"},
	)
	if invocation < 0 {
		segment_start := 0
		forwarding_start := -1
		for word, i in inner {
			if tap_shell_is_separator(word) || word == "then" || word == "do" || word == "else" {
				segment_start = i + 1
				continue
			}
			decoded := tap_shell_decode(word)
			if strings.contains(decoded, "$@") || strings.contains(decoded, "$*") ||
			   strings.contains(decoded, "${@") || strings.contains(decoded, "${*") {
				forwarding_start = segment_start
			}
		}
		if forwarding_start >= 0 {
			if offset := tap_ssh_program_index(inner[forwarding_start:], true); offset >= 0 {
				invocation = forwarding_start + offset
			} else {
				invocation = forwarding_start
			}
		}
	}
	if invocation < 0 {
		invocation = tap_ssh_program_index(inner[:], true)
	}
	if invocation < 0 {
		invocation = 0
	}
	// The operand grammar is the transport's own: plink's -pw
	// consumes the following word, so `plink -pw "$0"` spends $0
	// as the password and still needs the placeholder, where
	// OpenSSH rules read -pw as -p with attached operand "w" and
	// $0 as forwarded. A split-string operand names the transport
	// in its body (`env -S 'plink -pw' "$0"`).
	plink := false
	switch tap_program_basename(inner[invocation]) {
	case "plink", "plink.exe", "putty", "putty.exe", "tortoiseplink", "tortoiseplink.exe":
		plink = true
	case:
		body := tap_shell_decode(inner[invocation])
		prefixes := []string{"--split-string=", "-S"}
		for prefix in prefixes {
			if strings.has_prefix(body, prefix) {
				body = body[len(prefix):]
				break
			}
		}
		body = strings.trim_left(body, " \t")
		if end := strings.index_any(body, " \t"); end >= 0 {
			body = body[:end]
		}
		switch tap_program_basename(body) {
		case "plink", "plink.exe", "putty", "putty.exe", "tortoiseplink", "tortoiseplink.exe":
			plink = true
		}
	}
	_, is_operand, _ := tap_ssh_scan(inner, plink, invocation)
	for i := invocation; i < len(inner); i += 1 {
		if tap_shell_is_separator(inner[i]) {
			break
		}
		if i > invocation && is_operand[i] {
			continue // consumed inside the script, not forwarded
		}
		decoded := tap_shell_decode(inner[i])
		if i > invocation && len(decoded) > 1 && decoded[0] == '-' {
			continue // option word; an attached $0 stays its operand
		}
		if tap_shell_word_references_zero(inner[i]) {
			return true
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

// tap_shell_c_wrapper_after_setup locates a shell `-c` wrapper
// in command position after setup commands (`cd "$HOME" && sh
// -c 'exec ssh "$@"' --`, also behind a known wrapper: `cd
// "$HOME" && timeout 10 sh -c 'exec ssh "$@"' --`, where the
// candidate must be resolved through the wrapper before the
// boundary check or timeout itself is judged and no shell
// boundary is found): the boundary check on the first
// program (cd) finds no wrapper and the invocation search finds
// no named SSH inside the quoted script, so insertion landed on
// the setup command (`cd -o BatchMode=yes "$HOME"`). Scanning
// command positions for a wrapper and returning its boundary
// keeps the setup command and wrapper structure intact, with
// enforced options forwarded after the $0 placeholder.
@(private)
tap_shell_c_wrapper_after_setup :: proc(words: [dynamic]string) -> (program_idx, boundary_idx: int, needs_placeholder: bool, script_idx: int, found: bool) {
	command_start := true
	for i in 0 ..< len(words) {
		if command_start {
			if idx, via_split := tap_ssh_program_index_detailed(words[i:], true); idx >= 0 && !via_split {
				candidate := tap_ssh_resolve_wrapper_command(words[:], i + idx)
				boundary, placeholder, _, script := tap_shell_c_boundary(words, candidate)
				if script >= 0 {
					return candidate, boundary, placeholder, script, true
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
	return 0, 0, false, -1, false
}

// Tap_Wrapper_Spec is the option grammar of a known wrapper
// command that runs another command as its argument (timeout,
// sudo, flock, ...): which options consume an operand, how many
// leading operands precede the command word, and so on. Shared by
// the wrapped-invocation walk and the command-string operand
// finder (flock/runuser -c).
@(private)
Tap_Wrapper_Spec :: struct {
	operand_short: string, // short-option letters taking an operand
	operand_long:  []string, // long options taking a separate operand
	leading:       int, // non-option operands before the command
	assignments:   bool, // NAME=value words precede the command
	list_clears:   bool, // taskset: -c list replaces the mask operand
}

@(private)
tap_wrapper_spec :: proc(program: string) -> (Tap_Wrapper_Spec, bool) {
	switch program {
	case "sudo", "sudo.exe":
		return {"ughpCTDRUrtcae",
			[]string{"user", "group", "host", "prompt", "close-from",
				"command-timeout", "chdir", "chroot", "other-user",
				"role", "type", "login-class", "auth-type"}, 0, true, false}, true
	case "doas":
		return {"uC", nil, 0, true, false}, true
	case "timeout", "timeout.exe":
		return {"ks", []string{"kill-after", "signal"}, 1, false, false}, true
	case "nice":
		return {"n", []string{"adjustment"}, 0, false, false}, true
	case "ionice":
		return {"cnPup", []string{"class", "level", "pgid", "uid", "pid"}, 0, false, false}, true
	case "stdbuf":
		return {"ioe", []string{"input", "output", "error"}, 0, false, false}, true
	case "flock":
		return {"wEc", []string{"timeout", "conflict-exit-code", "command"}, 1, false, false}, true
	case "setsid", "nohup":
		return {"", nil, 0, false, false}, true
	case "chrt":
		return {"PTDp", []string{"period", "runtime", "deadline", "pid"}, 1, false, false}, true
	case "taskset":
		return {"cp", []string{"cpu-list", "pid"}, 1, false, true}, true
	case "runuser":
		return {"ugGcsw",
			[]string{"user", "group", "supp-group", "command",
				"session-command", "shell",
				"whitelist-environment"}, 0, false, false}, true
	case "chroot":
		return {"ug", []string{"userspec", "groups"}, 1, false, false}, true
	case "watch":
		return {"n", []string{"interval"}, 0, false, false}, true
	}
	return {}, false
}

// tap_ssh_wrapped_invocation_index locates a named SSH (or plink)
// program passed as an argument to an unsupported wrapper command,
// e.g. `timeout "$SSH_TIMEOUT" ssh` under an explicit ssh variant.
// tap_ssh_invocation_index cannot find it: it only judges programs
// in command position (start, or after a separator), and here
// `timeout` is the program while `ssh` is its argument, so the
// fallback treated timeout as the transport and the expandable-word
// scan inserted `-o BatchMode=yes` before "$SSH_TIMEOUT", which
// timeout rejects. Scanning and inserting from the wrapped program
// instead keeps the wrapper's own operands (expandable or not, and
// any `--` ending its options) ahead of the enforced options,
// which land on SSH. A redirection target or an assignment value
// that merely spells ssh (`2> ssh`, `FOO=/usr/bin/ssh`) is not the
// boundary, but a program path that merely contains '=' is
// (`/opt/key=prod/ssh`): only a leading NAME= shape is an
// assignment. Callers use this only when tap_ssh_invocation_index
// found neither a named invocation nor a split-string boundary, so
// a named invocation anywhere still outranks a wrapped one.
//
// The first named token is not always the boundary: it may be a
// wrapper option's operand (`sudo -u ssh "$SSH_COMMAND"` runs the
// expandable command as user ssh; inserting after that ssh hands
// -o to sudo). Known wrappers are therefore walked with their own
// option grammar — operand-taking options consume their operand,
// leading operands (timeout's duration, flock's file) are skipped,
// and the first command word decides: named is the boundary, a
// nested known wrapper is walked in turn, and an expandable word
// is a candidate boundary (the transport under the explicit
// variant, as with `env "$MY_SSH"`) that a named boundary in a
// later segment still outranks. Behind an unknown wrapper, a
// named token directly after a bare option word is ambiguous —
// flag or operand-taking, it cannot be told apart — so it is
// skipped rather than guessed at.
@(private)
tap_ssh_wrapped_invocation_index :: proc(words: []string, names: []string) -> int {
	is_named :: proc(word: string, names: []string) -> bool {
		if tap_shell_assignment_shaped(tap_shell_decode(word)) {
			return false
		}
		program := tap_program_basename(word)
		for name in names {
			if program == name {
				return true
			}
		}
		return false
	}
	// heuristic_scan finds the first named token in words[from:end]
	// that is not a redirection target, an assignment value, or
	// directly behind a bare option word (see above).
	heuristic_scan :: proc(words: []string, from, end: int, names: []string) -> int {
		for k in from ..< end {
			if k > 0 {
				if is_redirection, attached := tap_shell_redirection(words[k - 1]); is_redirection && !attached {
					continue // redirection target, not a program
				}
			}
			if !is_named(words[k], names) {
				continue
			}
			if k > from {
				prev := tap_shell_decode(words[k - 1])
				if len(prev) >= 2 && prev[0] == '-' && prev != "--" &&
				   !strings.contains(prev, "=") {
					continue // possibly that option's operand
				}
			}
			return k
		}
		return -1
	}

	expandable_candidate := -1
	i := 0
	for i < len(words) {
		segment_end := len(words)
		for j in i ..< len(words) {
			if tap_shell_is_separator(words[j]) {
				segment_end = j
				break
			}
			switch words[j] {
			case "then", "do", "else":
				segment_end = j
			}
			if segment_end == j {
				break
			}
		}
		segment_program := -1
		if idx, via_split := tap_ssh_program_index_detailed(words[i:segment_end], true); idx >= 0 && !via_split {
			segment_program = i + idx
		}
		if segment_program >= 0 {
			if spec, known := tap_wrapper_spec(tap_program_basename(words[segment_program])); known {
				leading := spec.leading
				options_done := false
				k := segment_program + 1
				walk: for k < segment_end {
					if is_redirection, attached := tap_shell_redirection(words[k]); is_redirection {
						k += 1 if attached else 2
						continue
					}
					w := tap_shell_decode(words[k])
					if !options_done && w == "--" {
						options_done = true
						k += 1
						continue
					}
					if !options_done && len(w) > 2 && w[0] == '-' && w[1] == '-' {
						// Long option: --name=value carries its
						// operand; a bare operand-taking name
						// consumes the next word.
						name := w[2:]
						if !strings.contains(name, "=") {
							for operand_name in spec.operand_long {
								if name == operand_name {
									if spec.list_clears && name == "cpu-list" {
										leading = 0
									}
									k += 1
									break
								}
							}
						}
						k += 1
						continue
					}
					if !options_done && len(w) >= 2 && w[0] == '-' && w != "-" {
						// Short-option cluster (or a legacy
						// numeric adjustment, `nice -10`): an
						// operand-taking letter consumes the
						// rest of the word, or the next word
						// when it ends the cluster.
						consumed_next := false
						for j := 1; j < len(w); j += 1 {
							if strings.index_byte(spec.operand_short, w[j]) >= 0 {
								if spec.list_clears && w[j] == 'c' {
									leading = 0
								}
								consumed_next = j == len(w) - 1
								break
							}
						}
						k += 2 if consumed_next else 1
						continue
					}
					if spec.assignments && tap_shell_assignment_shaped(w) {
						k += 1
						continue
					}
					if leading > 0 {
						leading -= 1
						k += 1
						continue
					}
					// The wrapper's command word.
					if is_named(words[k], names) {
						return k
					}
					// A transparent prefix inside the wrapper
					// (`timeout 10 env SSH_AUTH_SOCK=... "$MY_SSH"`):
					// env/command/exec is not the executable
					// boundary, and stopping there inserted
					// SSH options onto env, which rejects
					// them. Resolve the nested command first:
					// a named program behind the prefix is
					// the boundary, an expandable one is the
					// candidate (options land after it,
					// assignments preserved ahead of it), and
					// a split-string operand is its own
					// boundary. Only a prefix that resolves
					// deeper (idx > 0) counts; a plain word
					// resolves to itself.
					if idx, via_split := tap_ssh_program_index_detailed(words[k:segment_end], true); idx > 0 || via_split {
						resolved := k + idx
						if is_named(words[resolved], names) || via_split {
							return resolved
						}
						// A known wrapper behind the prefix
						// (`timeout 10 env sudo -u root ssh`)
						// is not the boundary either: keep
						// walking with its grammar, or the
						// enforced option lands on the outer
						// wrapper.
						if nested, nested_known := tap_wrapper_spec(tap_program_basename(words[resolved])); nested_known {
							spec = nested
							leading = spec.leading
							options_done = false
							k = resolved + 1
							continue
						}
						if tap_shell_word_expandable(words[resolved]) && expandable_candidate < 0 {
							expandable_candidate = resolved
						}
						break walk
					}
					if nested, nested_known := tap_wrapper_spec(tap_program_basename(words[k])); nested_known {
						spec = nested
						leading = spec.leading
						options_done = false
						k += 1
						continue
					}
					if named_at := heuristic_scan(words, k + 1, segment_end, names); named_at >= 0 {
						return named_at
					}
					if tap_shell_word_expandable(words[k]) && expandable_candidate < 0 {
						expandable_candidate = k
					}
					break walk
				}
			} else if named_at := heuristic_scan(words, segment_program + 1, segment_end, names); named_at >= 0 {
				return named_at
			}
		}
		if segment_end >= len(words) {
			break
		}
		i = segment_end + 1
	}
	return expandable_candidate
}

// tap_ssh_wrapper_command_operand locates a shell command-string
// operand of a known wrapper in words: flock's `-c`/`--command`
// (only as a separate word after the lock file — flock rejects
// `-c` before the file and reads `-c<attached>`/`--command=<x>`
// after it as a command name) and runuser's `-c`/`--command`/
// `--session-command` (separate, attached, or `=` form, in a
// short-option cluster, before or after the user operand, or as
// the shell's own -c behind `--`). The operand is a nested shell
// command, not an opaque argument: consuming it as one left the
// SSH inside it without BatchMode (`flock /tmp/lock -c 'ssh
// host'` appended the enforced option after the string, where
// flock rejects it as an extra argument). No other supported
// wrapper takes a command string (watch joins its arguments and
// the transport stays a command word there). The wrapper may sit
// behind another known wrapper (`sudo flock ...`,
// `timeout 10 flock ...`) or setup segments (`cd /x && flock
// ...`); each segment's program is walked through nested known
// wrappers with their option grammars to the command word, as in
// tap_ssh_wrapped_invocation_index. Returns the operand word
// index and the length of the option prefix inside that word's
// decoded form (0 for a separate operand), or -1.
@(private)
tap_ssh_wrapper_command_operand :: proc(words: []string) -> (int, int) {
	flock_operand :: proc(words: []string, prog, end: int) -> (int, int) {
		file_seen := false
		options_done := false
		k := prog + 1
		for k < end {
			if is_redirection, attached := tap_shell_redirection(words[k]); is_redirection {
				k += 1 if attached else 2
				continue
			}
			w := tap_shell_decode(words[k])
			if !file_seen {
				if !options_done && w == "--" {
					options_done = true
					k += 1
					continue
				}
				if !options_done && len(w) >= 2 && w[0] == '-' && w != "-" {
					if w[1] == '-' {
						// Long flock option before the file.
						// --command here is not the command
						// string (see above); the word after
						// it is judged as the file and the
						// parse then fails to find -c.
						name := w[2:]
						consumed_next := false
						if !strings.contains(name, "=") &&
						   (name == "timeout" || name == "conflict-exit-code") {
							consumed_next = true
						}
						k += 2 if consumed_next else 1
						continue
					}
					consumed_next := false
					for j := 1; j < len(w); j += 1 {
						if w[j] == 'c' {
							return -1, 0 // -c before the file: flock rejects it
						}
						if w[j] == 'w' || w[j] == 'E' {
							consumed_next = j == len(w) - 1
							break
						}
					}
					k += 2 if consumed_next else 1
					continue
				}
				file_seen = true
				k += 1
				continue
			}
			// After the file, only a separate -c/--command
			// introduces the command string; anything else is
			// the command name form, whose ssh the wrapped
			// walk already finds as a command word.
			if w == "-c" || w == "--command" {
				if k + 1 < end {
					return k + 1, 0
				}
				return -1, 0
			}
			return -1, 0
		}
		return -1, 0
	}
	runuser_operand :: proc(words: []string, prog, end: int) -> (int, int) {
		spec, _ := tap_wrapper_spec("runuser")
		user_seen := false
		options_done := false
		k := prog + 1
		for k < end {
			if is_redirection, attached := tap_shell_redirection(words[k]); is_redirection {
				k += 1 if attached else 2
				continue
			}
			w := tap_shell_decode(words[k])
			if !options_done && w == "--" {
				options_done = true
				k += 1
				continue
			}
			if options_done {
				// su semantics: the user, then arguments for
				// the shell, whose own -c takes the command
				// string (`runuser -- root -c 'ssh host'`).
				if !user_seen {
					user_seen = true
					k += 1
					continue
				}
				if w == "-c" && k + 1 < end {
					return k + 1, 0
				}
				return -1, 0
			}
			if len(w) > 2 && w[0] == '-' && w[1] == '-' {
				name := w[2:]
				prefixes := []string{"command=", "session-command="}
				for prefix in prefixes {
					if strings.has_prefix(name, prefix) {
						return k, 2 + len(prefix)
					}
				}
				if name == "command" || name == "session-command" {
					if k + 1 < end {
						return k + 1, 0
					}
					return -1, 0
				}
				consumed_next := false
				if !strings.contains(name, "=") {
					for operand_name in spec.operand_long {
						if name == operand_name {
							consumed_next = true
							break
						}
					}
				}
				k += 2 if consumed_next else 1
				continue
			}
			if len(w) >= 2 && w[0] == '-' && w != "-" {
				consumed_next := false
				cluster: for j := 1; j < len(w); j += 1 {
					switch w[j] {
					case 'c':
						if j == len(w) - 1 {
							if k + 1 < end {
								return k + 1, 0
							}
							return -1, 0
						}
						return k, j + 1 // attached command string
					case 'u', 'g', 'G', 's', 'w':
						// Operand-taking: the rest of the
						// word, or the next word.
						consumed_next = j == len(w) - 1
						break cluster
					case 'l', 'm', 'p', 'f', 'P':
						// Flag letters; -c may follow in
						// the same cluster (`-lc 'ssh'`).
					case:
						break cluster // unknown letter: runuser rejects it
					}
				}
				k += 2 if consumed_next else 1
				continue
			}
			if w == "-" {
				k += 1 // login-shell flag, not the user
				continue
			}
			if !user_seen {
				user_seen = true
				k += 1
				continue
			}
			return -1, 0 // extra positional: shell arguments, no -c
		}
		return -1, 0
	}
	// walk_wrapper returns the command word index behind the
	// known wrapper at prog, walking its option grammar, or -1.
	walk_wrapper :: proc(words: []string, prog, end: int, spec: Tap_Wrapper_Spec) -> int {
		leading := spec.leading
		options_done := false
		k := prog + 1
		for k < end {
			if is_redirection, attached := tap_shell_redirection(words[k]); is_redirection {
				k += 1 if attached else 2
				continue
			}
			w := tap_shell_decode(words[k])
			if !options_done && w == "--" {
				options_done = true
				k += 1
				continue
			}
			if !options_done && len(w) > 2 && w[0] == '-' && w[1] == '-' {
				name := w[2:]
				if !strings.contains(name, "=") {
					for operand_name in spec.operand_long {
						if name == operand_name {
							if spec.list_clears && name == "cpu-list" {
								leading = 0
							}
							k += 1
							break
						}
					}
				}
				k += 1
				continue
			}
			if !options_done && len(w) >= 2 && w[0] == '-' && w != "-" {
				consumed_next := false
				for j := 1; j < len(w); j += 1 {
					if strings.index_byte(spec.operand_short, w[j]) >= 0 {
						if spec.list_clears && w[j] == 'c' {
							leading = 0
						}
						consumed_next = j == len(w) - 1
						break
					}
				}
				k += 2 if consumed_next else 1
				continue
			}
			if spec.assignments && tap_shell_assignment_shaped(w) {
				k += 1
				continue
			}
			if leading > 0 {
				leading -= 1
				k += 1
				continue
			}
			return k
		}
		return -1
	}

	i := 0
	for i < len(words) {
		segment_end := len(words)
		for j in i ..< len(words) {
			if tap_shell_is_separator(words[j]) {
				segment_end = j
				break
			}
			switch words[j] {
			case "then", "do", "else":
				segment_end = j
			}
			if segment_end == j {
				break
			}
		}
		segment_program := -1
		if idx, via_split := tap_ssh_program_index_detailed(words[i:segment_end], true); idx >= 0 && !via_split {
			segment_program = i + idx
		}
		if segment_program >= 0 {
			k := segment_program
			for {
				program := tap_program_basename(words[k])
				switch program {
				case "flock":
					if idx, prefix := flock_operand(words, k, segment_end); idx >= 0 {
						return idx, prefix
					}
				case "runuser":
					if idx, prefix := runuser_operand(words, k, segment_end); idx >= 0 {
						return idx, prefix
					}
				}
				spec, known := tap_wrapper_spec(program)
				if !known {
					break
				}
				// A flock/runuser without a command string
				// still runs its command word, which may
				// itself be a nested wrapper with one
				// (`flock /tmp/a flock /tmp/b -c 'ssh'`).
				cmd := walk_wrapper(words, k, segment_end, spec)
				if cmd < 0 || cmd == k {
					break
				}
				k = cmd
			}
		}
		if segment_end >= len(words) {
			break
		}
		i = segment_end + 1
	}
	return -1, 0
}

// tap_ssh_resolve_wrapper_command resolves the command word
// behind known wrappers at program_idx (`timeout 10 sh -c
// 'exec "$SSH" "$@"' --`, `sudo -u root timeout 10 ssh`),
// walking each wrapper's option grammar and any transparent
// prefix (env/command/exec) inside it, so the shell -c
// boundary and option scan start at the actual transport
// instead of the wrapper: inserting after `timeout` put -o
// where the shell consumed it as $0. flock/runuser stop the
// walk — their command-string form is rewritten inside the
// string by tap_ssh_rewrite_wrapper_command_string — and an
// unresolvable wrapper keeps program_idx, leaving the
// caller's invocation/wrapped searches as they were.
@(private)
tap_ssh_resolve_wrapper_command :: proc(words: []string, program_idx: int) -> int {
	segment_end := len(words)
	for j in program_idx ..< len(words) {
		if tap_shell_is_separator(words[j]) {
			segment_end = j
			break
		}
		switch words[j] {
		case "then", "do", "else":
			segment_end = j
		}
		if segment_end == j {
			break
		}
	}
	k := program_idx
	for k < segment_end {
		program := tap_program_basename(words[k])
		if program == "flock" || program == "runuser" {
			return k
		}
		spec, known := tap_wrapper_spec(program)
		if !known {
			return k
		}
		leading := spec.leading
		options_done := false
		cmd := -1
		walk: for w_idx := k + 1; w_idx < segment_end; {
			if is_redirection, attached := tap_shell_redirection(words[w_idx]); is_redirection {
				w_idx += 1 if attached else 2
				continue
			}
			w := tap_shell_decode(words[w_idx])
			if !options_done && w == "--" {
				options_done = true
				w_idx += 1
				continue
			}
			if !options_done && len(w) > 2 && w[0] == '-' && w[1] == '-' {
				name := w[2:]
				if !strings.contains(name, "=") {
					for operand_name in spec.operand_long {
						if name == operand_name {
							if spec.list_clears && name == "cpu-list" {
								leading = 0
							}
							w_idx += 1
							break
						}
					}
				}
				w_idx += 1
				continue
			}
			if !options_done && len(w) >= 2 && w[0] == '-' && w != "-" {
				consumed_next := false
				for j := 1; j < len(w); j += 1 {
					if strings.index_byte(spec.operand_short, w[j]) >= 0 {
						if spec.list_clears && w[j] == 'c' {
							leading = 0
						}
						consumed_next = j == len(w) - 1
						break
					}
				}
				w_idx += 2 if consumed_next else 1
				continue
			}
			if spec.assignments && tap_shell_assignment_shaped(w) {
				w_idx += 1
				continue
			}
			if leading > 0 {
				leading -= 1
				w_idx += 1
				continue
			}
			cmd = w_idx
			break walk
		}
		if cmd < 0 {
			return program_idx
		}
		// Transparent prefix inside the wrapper
		// (`timeout 10 env FOO=bar sh -c ...`): resolve
		// through it to the actual command word.
		if idx, via_split := tap_ssh_program_index_detailed(words[cmd:segment_end], true); idx > 0 || via_split {
			cmd += idx
			if via_split {
				return cmd
			}
		}
		k = cmd
	}
	return program_idx
}

// tap_ssh_rewrite_wrapper_command_string enforces BatchMode (or
// plink's -batch) inside a flock/runuser command-string operand
// in words, editing the operand word in place so its quoting and
// expansion context survive (the string is a complete command:
// no forwarded arguments follow it, so the enforced option is
// inserted inside it, ahead of any destination it names).
// Returns whether a command string was rewritten and the index
// of the edited word. Callers use it only when no named
// invocation or wrapped boundary outside the string was proven,
// so a flock setup command before a named ssh is never mistaken
// for the transport.
@(private)
tap_ssh_rewrite_wrapper_command_string :: proc(words: ^[dynamic]string, plink: bool) -> (bool, int) {
	idx, prefix := tap_ssh_wrapper_command_operand(words[:])
	if idx < 0 {
		return false, -1
	}
	raw := words[idx]
	decoded, starts, ends, ctx := tap_shell_decode_mapped(raw)
	if prefix < 0 || prefix > len(decoded) {
		return false, -1
	}
	script := decoded[prefix:]
	if len(strings.trim_space(script)) == 0 {
		return false, -1
	}
	new_raw: string
	handled: bool
	if plink {
		new_raw, handled = tap_plink_rewrite_embedded_batch_flag_mapped(
			raw, script, starts[prefix:], ends[prefix:], ctx[prefix:], true)
	} else {
		new_raw, handled = tap_ssh_rewrite_embedded_batch_mode_mapped(
			raw, script, starts[prefix:], ends[prefix:], ctx[prefix:], true)
	}
	if !handled {
		return false, -1
	}
	words[idx] = new_raw
	return true, idx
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

// tap_shell_encode_raw_edit encodes literal replacement text for
// insertion into a raw shell word at a span whose first decoded
// byte sat in start_ctx and whose last sat in end_ctx (0 =
// unquoted, '\'' or '"' = inside that quote; for an insertion both
// are the context at the insertion point), so decoding the raw
// word yields exactly text at that span. The text is usually a
// plain BatchMode assignment or an inserted `-o BatchMode=yes `,
// but a second encoding layer can hand it quotes of its own: the
// split-body insertion inside a shell -c script is first encoded
// for the split operand's context (unquoted there, so the option
// arrives single-quoted, `'-o BatchMode=yes '`), and those quotes
// are literal script bytes that must survive the script word's
// own quoting — left bare inside a single-quoted script they
// would terminate it (`'exec env -S ssh\ '-o BatchMode=yes
// '${OPTS} "$@"'` splits the script word and moves ${OPTS} out
// of the script). So inside single quotes a `'` in the text is
// written `'\''` (close, escaped quote, reopen, leaving the
// following bytes in single quotes and their expansions with the
// inner shell), inside double quotes `"`, `$`, backtick and `\`
// are backslash-escaped, and unquoted text that is not a plain
// word is single-quoted with the same `'\''` escape. When the
// span crossed a quote boundary, the start quote is closed and
// the end quote reopened after the text, so the raw bytes
// following the span keep the quoting context they originally
// had.
@(private)
tap_shell_encode_raw_edit :: proc(text: string, start_ctx, end_ctx: u8) -> string {
	body := text
	switch start_ctx {
	case '\'':
		if strings.contains(text, "'") {
			escaped, _ := strings.replace_all(text, "'", "'\\''", context.temp_allocator)
			body = escaped
		}
	case '"':
		builder := strings.builder_make(context.temp_allocator)
		for i := 0; i < len(text); i += 1 {
			if text[i] == '"' || text[i] == '$' || text[i] == '`' || text[i] == '\\' {
				strings.write_byte(&builder, '\\')
			}
			strings.write_byte(&builder, text[i])
		}
		body = strings.to_string(builder)
	case:
		plain := len(text) > 0
		for i := 0; i < len(text); i += 1 {
			c := text[i]
			if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
			   c == '_' || c == '@' || c == '%' || c == '+' || c == '=' ||
			   c == ':' || c == ',' || c == '.' || c == '/' || c == '-') {
				plain = false
				break
			}
		}
		if !plain {
			escaped, _ := strings.replace_all(text, "'", "'\\''", context.temp_allocator)
			body = strings.concatenate({"'", escaped, "'"}, context.temp_allocator)
		}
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

// Tap_Ssh_Split_Body_Edit is one plain-text replacement inside an
// env split-string body (`env -S 'ssh -oBatchMode=no'`): body
// [start:end] is replaced by text. The text is not yet encoded for
// any shell quoting context; callers map the span into the raw word
// they are editing (the split operand itself, or a shell -c script
// word containing it) and encode with tap_shell_encode_raw_edit
// there. start_ctx/end_ctx are the operand word's quoting contexts
// at the span, for the direct-operand caller.
@(private)
Tap_Ssh_Split_Body_Edit :: struct {
	start:     int,
	end:       int,
	text:      string,
	start_ctx: u8,
	end_ctx:   u8,
}

// Tap_Env_Split_Token is one argument env's -S splitting produces
// from a split-string body: its span in the body, its decoded value
// (env quotes and escapes resolved), and whether a shell or env
// expansion inside it could introduce further arguments (and where
// in the value that expansion starts).
@(private)
Tap_Env_Split_Token :: struct {
	start:            int,
	end:              int,
	value:            string,
	expandable:       bool,
	first_expandable: int,
}

// tap_env_split_escape decodes one env -S backslash escape letter
// (the letter after the backslash). \_ (a separator) and \c
// (truncate the string) are structural and handled by the caller;
// any other letter is an invalid sequence env rejects before the
// program starts.
@(private)
tap_env_split_escape :: proc(c: u8) -> (u8, bool) {
	switch c {
	case 'f':
		return '\f', true
	case 'n':
		return '\n', true
	case 'r':
		return '\r', true
	case 't':
		return '\t', true
	case 'v':
		return 11, true
	case '#', '$', '\'', '"', '\\':
		return c, true
	}
	return 0, false
}

// tap_env_split_tokens tokenises an env split-string body the way
// GNU env -S does: whitespace and \_ separate arguments, single and
// double quotes group (only \' and \\ escape inside single quotes;
// the tap_env_split_escape set plus \_ for a space inside double
// quotes), # at the start of an argument comments out the rest,
// \c truncates the string, and ${VARNAME} expands (except inside
// single quotes or escaped). Shell expansions that survive into
// the body are opaque spans: the shell expands them before env
// splits the result, so spaces and quotes inside a substitution
// are not env syntax, and the expansion can introduce whole
// option arguments. Whether a $ or backtick in the body is a shell
// expansion, an env expansion, or literal text depends on the
// operand word's quoting at that byte (prefix_len locates the body
// in the decoded operand; operand_starts/ends/ctx map decoded
// operand bytes back to the raw word): inside shell single quotes
// or shell-escaped it reaches env literally, where only ${VARNAME}
// expands; otherwise the shell expands it first. ok=false when
// env itself would reject the body (unterminated quote, invalid
// escape): the caller then leaves the command for env to reject.
@(private)
tap_env_split_tokens :: proc(
	body: string,
	prefix_len: int,
	raw_word: string,
	operand_starts, operand_ends: []int,
	operand_ctx: []u8,
) -> ([dynamic]Tap_Env_Split_Token, bool) {
	shell_expandable_at :: proc(
		body_offset, prefix_len: int,
		raw_word: string,
		operand_starts, operand_ends: []int,
		operand_ctx: []u8,
	) -> bool {
		d := prefix_len + body_offset
		if d < 0 || d >= len(operand_ctx) {
			return false
		}
		if operand_ctx[d] == '\'' {
			return false
		}
		// A shell-escaped byte (\$ or \` in the raw word) reaches
		// env literally.
		if operand_ends[d] - operand_starts[d] > 1 &&
		   operand_starts[d] >= 0 && operand_starts[d] < len(raw_word) &&
		   raw_word[operand_starts[d]] == '\\' {
			return false
		}
		return true
	}
	// env_var_end returns the index just past a ${VARNAME} env
	// expansion starting at i, or i when none starts there.
	env_var_end :: proc(body: string, i: int) -> int {
		if i + 2 >= len(body) || body[i] != '$' || body[i + 1] != '{' {
			return i
		}
		j := i + 2
		if !(body[j] == '_' || body[j] >= 'a' && body[j] <= 'z' ||
		   body[j] >= 'A' && body[j] <= 'Z') {
			return i
		}
		j += 1
		for j < len(body) && (body[j] == '_' || body[j] >= 'a' && body[j] <= 'z' ||
		    body[j] >= 'A' && body[j] <= 'Z' || body[j] >= '0' && body[j] <= '9') {
			j += 1
		}
		if j < len(body) && body[j] == '}' {
			return j + 1
		}
		return i
	}
	is_space :: proc(c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 11 || c == '\f'
	}

	tokens := make([dynamic]Tap_Env_Split_Token, context.temp_allocator)
	i := 0
	truncated := false
	for i < len(body) && !truncated {
		for i < len(body) {
			if is_space(body[i]) {
				i += 1
				continue
			}
			if body[i] == '\\' && i + 1 < len(body) && body[i + 1] == '_' {
				i += 2
				continue
			}
			if body[i] == '\\' && i + 1 < len(body) && body[i + 1] == 'c' {
				truncated = true
				i = len(body)
			}
			break
		}
		if i >= len(body) || body[i] == '#' {
			break // end of body, or a comment running to its end
		}
		start := i
		builder := strings.builder_make(context.temp_allocator)
		value_len := 0
		expandable := false
		first_expandable := -1
		env_quote: u8 = 0
		token_end := -1
		for i < len(body) {
			c := body[i]
			if env_quote == 0 && is_space(c) {
				break
			}
			if c == '$' || c == '`' {
				shell_exp := shell_expandable_at(i, prefix_len, raw_word, operand_starts, operand_ends, operand_ctx)
				env_end := env_var_end(body, i) if c == '$' else i
				env_exp := env_end > i && env_quote != '\''
				if shell_exp || env_exp {
					if !expandable {
						expandable = true
						first_expandable = value_len
					}
					end := i + 1
					if shell_exp {
						if sub_end := tap_shell_skip_substitution(body, i); sub_end > i {
							end = sub_end
						} else if c == '$' && i + 1 < len(body) &&
						   (body[i + 1] == '\'' || body[i + 1] == '"') {
							// $'...' / $"..." quoting: the
							// quoted span is one expansion.
							quote := body[i + 1]
							end = i + 2
							for end < len(body) && body[end] != quote {
								if body[end] == '\\' && end + 1 < len(body) {
									end += 1
								}
								end += 1
							}
							if end < len(body) {
								end += 1
							}
						} else if c == '$' && i + 1 < len(body) {
							n := body[i + 1]
							if n == '_' || n >= 'a' && n <= 'z' || n >= 'A' && n <= 'Z' {
								end = i + 2
								for end < len(body) && (body[end] == '_' ||
								    body[end] >= 'a' && body[end] <= 'z' ||
								    body[end] >= 'A' && body[end] <= 'Z' ||
								    body[end] >= '0' && body[end] <= '9') {
									end += 1
								}
							} else if n == '@' || n == '*' || n == '#' || n == '?' ||
							   n == '-' || n == '$' || n == '!' ||
							   n >= '0' && n <= '9' {
								end = i + 2
							}
						}
					} else {
						end = env_end
					}
					strings.write_string(&builder, body[i:end])
					value_len += end - i
					i = end
					continue
				}
				// Literal $ or backtick: fall through to the
				// ordinary character handling below.
			}
			if env_quote == '\'' {
				if c == '\'' {
					env_quote = 0
					i += 1
					continue
				}
				if c == '\\' && i + 1 < len(body) &&
				   (body[i + 1] == '\'' || body[i + 1] == '\\') {
					strings.write_byte(&builder, body[i + 1])
					value_len += 1
					i += 2
					continue
				}
				strings.write_byte(&builder, c)
				value_len += 1
				i += 1
				continue
			}
			if env_quote == '"' {
				if c == '"' {
					env_quote = 0
					i += 1
					continue
				}
				if c == '\\' {
					if i + 1 >= len(body) {
						return tokens, false
					}
					if body[i + 1] == '_' {
						strings.write_byte(&builder, ' ')
						value_len += 1
						i += 2
						continue
					}
					decoded_escape, valid := tap_env_split_escape(body[i + 1])
					if !valid {
						return tokens, false
					}
					strings.write_byte(&builder, decoded_escape)
					value_len += 1
					i += 2
					continue
				}
				strings.write_byte(&builder, c)
				value_len += 1
				i += 1
				continue
			}
			if c == '\'' || c == '"' {
				env_quote = c
				i += 1
				continue
			}
			if c == '\\' {
				if i + 1 >= len(body) {
					return tokens, false
				}
				if body[i + 1] == '_' {
					token_end = i
					i += 2
					break
				}
				if body[i + 1] == 'c' {
					token_end = i
					truncated = true
					i = len(body)
					break
				}
				decoded_escape, valid := tap_env_split_escape(body[i + 1])
				if !valid {
					return tokens, false
				}
				strings.write_byte(&builder, decoded_escape)
				value_len += 1
				i += 2
				continue
			}
			strings.write_byte(&builder, c)
			value_len += 1
			i += 1
		}
		if env_quote != 0 {
			return tokens, false // unterminated quote: env rejects it
		}
		append(&tokens, Tap_Env_Split_Token{
			start            = start,
			end              = token_end if token_end >= 0 else i,
			value            = strings.to_string(builder),
			expandable       = expandable,
			first_expandable = first_expandable,
		})
	}
	return tokens, true
}

// tap_batch_mode_separator_index returns the index in s of the
// separator character after the BatchMode keyword (the '=' or
// whitespace in "BatchMode=no" / "BatchMode no", after any leading
// whitespace and one leading '='), or -1 when s is not a BatchMode
// assignment. An expansion after that index is the assignment's
// value; one at or before it can change the keyword itself.
@(private)
tap_batch_mode_separator_index :: proc(s: string) -> int {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i += 1
	}
	if i < len(s) && s[i] == '=' {
		i += 1
		for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
			i += 1
		}
	}
	if i + len("batchmode") > len(s) ||
	   strings.to_lower(s[i:i + len("batchmode")], context.temp_allocator) != "batchmode" {
		return -1
	}
	return i + len("batchmode")
}

// tap_ssh_split_body_batch_mode_edits enforces BatchMode inside an
// env split-string body when words[idx] is the split operand
// (`env -S 'ssh -oBatchMode=no'`, attached `-S'ssh ...'` /
// `--split-string='ssh ...'` alike): options appended after the
// operand land after the body's own setting, and OpenSSH keeps the
// first value, so a BatchMode assignment in the body (attached
// `-oBatchMode=no`, separate `-o BatchMode=no`, quoted
// `-o "BatchMode no"`, any keyword case) is rewritten in place, an
// enforced option is inserted inside the body ahead of an
// expandable argument that could introduce BatchMode=no (a shell
// expansion the shell performs before env splits, or env's own
// ${VARNAME} expansion), and ahead of a `--` terminator in the
// body, after which an appended option would be the destination.
// Returns the plain body edits, where the body starts in the
// decoded operand, and the operand's decode mapping, with
// enforced=true only when the edits now carry BatchMode=yes ahead
// of anything appended after the operand; when the body needs no
// edit (plain `ssh`, an expandable program naming the whole
// command, a body env would reject) enforced=false and the caller
// appends after the operand as before. Env assignments and options
// in the body (`-i ssh ...`, `FOO=bar ssh ...`, a nested `env`)
// are skipped to the program; a nested split-string in the body
// is left alone rather than rewritten through two layers of env
// quoting.
@(private)
tap_ssh_split_body_batch_mode_edits :: proc(
	words: []string,
	idx: int,
) -> (
	[dynamic]Tap_Ssh_Split_Body_Edit,
	int,
	[]int,
	[]int,
	[]u8,
	bool,
) {
	edits := make([dynamic]Tap_Ssh_Split_Body_Edit, context.temp_allocator)
	if idx < 0 || idx >= len(words) {
		return edits, 0, nil, nil, nil, false
	}
	raw_word := words[idx]
	decoded, operand_starts, operand_ends, operand_ctx := tap_shell_decode_mapped(raw_word)
	prefix_len := -1
	if idx > 0 {
		prev := tap_shell_decode(words[idx - 1])
		separate := prev == "-S" || prev == "--split-string"
		if !separate && len(prev) > 2 && prev[0] == '-' && prev[1] != '-' &&
		   prev[len(prev) - 1] == 'S' {
			separate = true
			for j := 1; j < len(prev) - 1; j += 1 {
				if prev[j] != 'i' && prev[j] != '0' {
					separate = false
				}
			}
		}
		if separate {
			prefix_len = 0
		}
	}
	if prefix_len < 0 {
		if strings.has_prefix(decoded, "--split-string=") {
			prefix_len = len("--split-string=")
		} else if len(decoded) > 2 && decoded[0] == '-' && decoded[1] != '-' {
			for j := 1; j < len(decoded); j += 1 {
				if decoded[j] == 'S' {
					prefix_len = j + 1
					break
				}
				if decoded[j] != 'i' && decoded[j] != '0' {
					break
				}
			}
		}
	}
	if prefix_len < 0 || prefix_len >= len(decoded) {
		return edits, 0, nil, nil, nil, false
	}
	body := decoded[prefix_len:]
	tokens, valid := tap_env_split_tokens(body, prefix_len, raw_word, operand_starts, operand_ends, operand_ctx)
	if !valid || len(tokens) == 0 {
		return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
	}
	append_edit :: proc(
		edits: ^[dynamic]Tap_Ssh_Split_Body_Edit,
		body: string,
		prefix_len: int,
		operand_ctx: []u8,
		start, end: int,
		text: string,
	) {
		start_ctx: u8 = 0
		if prefix_len + start < len(operand_ctx) {
			start_ctx = operand_ctx[prefix_len + start]
		} else if len(operand_ctx) > 0 {
			start_ctx = operand_ctx[len(operand_ctx) - 1]
		}
		end_ctx := start_ctx
		if end > start && prefix_len + end - 1 < len(operand_ctx) {
			end_ctx = operand_ctx[prefix_len + end - 1]
		}
		append(edits, Tap_Ssh_Split_Body_Edit{
			start     = start,
			end       = end,
			text      = text,
			start_ctx = start_ctx,
			end_ctx   = end_ctx,
		})
	}

	// Skip env's own assignments and options in the body to the
	// program; a nested env restarts the same skipping.
	program_idx := -1
	i := 0
	prefix_loop: for i < len(tokens) {
		tok := tokens[i]
		value := tok.value
		if value == "--" && !tok.expandable {
			// `--` ends env's options, but assignments after
			// it are still env's, not the program
			// (`env -S '-- FOO=bar BAR=${VALUE} ssh'`):
			// selecting FOO=bar inserted the enforced
			// option before BAR, which env then tried to
			// execute. Consume assignments (same expandable
			// rule as below), then select the program.
			i += 1
			for i < len(tokens) {
				tok = tokens[i]
				value = tok.value
				if tap_shell_assignment_shaped(value) {
					eq := strings.index_byte(value, '=')
					if tok.first_expandable < 0 || tok.first_expandable > eq {
						i += 1
						continue
					}
				}
				break
			}
			if i >= len(tokens) {
				break prefix_loop
			}
			tok = tokens[i]
			value = tok.value
			program_idx = i
			i += 1
			if !tok.expandable && tap_env_split_is_env(value) {
				program_idx = -1
				continue prefix_loop
			}
			break prefix_loop
		}
		if value == "--split-string" || strings.has_prefix(value, "--split-string=") {
			return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
		}
		if tap_shell_assignment_shaped(value) {
			eq := strings.index_byte(value, '=')
			if tok.first_expandable < 0 || tok.first_expandable > eq {
				i += 1
				continue prefix_loop
			}
		}
		switch value {
		case "-i", "--ignore-environment", "-0", "--null", "-", "-v", "--debug":
			i += 1
			continue prefix_loop
		case "-u", "--unset", "-C", "--chdir":
			i += 2
			continue prefix_loop
		}
		if strings.has_prefix(value, "--unset=") || strings.has_prefix(value, "--chdir=") {
			i += 1
			continue prefix_loop
		}
		if len(value) > 1 && value[0] == '-' && value[1] != '-' && !tok.expandable {
			consumed_next := false
			valid_cluster := true
			for j := 1; j < len(value); j += 1 {
				switch value[j] {
				case 'i', '0', 'v':
				case 'u', 'C':
					consumed_next = j == len(value) - 1
					j = len(value)
				case 'S':
					// Nested split-string: leave both layers
					// for env rather than rewrite through them.
					return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
				case:
					valid_cluster = false
					j = len(value)
				}
			}
			if valid_cluster {
				i += 2 if consumed_next else 1
				continue prefix_loop
			}
		}
		program_idx = i
		i += 1
		if !tok.expandable && tap_env_split_is_env(value) {
			program_idx = -1
			continue prefix_loop
		}
		break prefix_loop
	}
	if program_idx < 0 {
		return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
	}

	// Resolve known wrappers inside the body before scanning
	// SSH options: `env -S 'timeout ${SSH_TIMEOUT} ssh'` unwraps
	// only env above, so timeout was selected as the transport
	// and the expansion scan inserted SSH options before its
	// duration, which timeout rejects. Walk each wrapper with
	// its option grammar (operand options, leading operands,
	// assignments) to its command word; a nested env restarts
	// env skipping. The scan below then starts after the real
	// program, keeping wrapper operands ahead of the enforced
	// option.
	wrapper_loop: for {
		prog_tok := tokens[program_idx]
		if prog_tok.expandable {
			break wrapper_loop
		}
		prog := strings.to_lower(prog_tok.value, context.temp_allocator)
		if idx := strings.last_index_byte(prog, '/'); idx >= 0 {
			prog = prog[idx + 1:]
		}
		if idx := strings.last_index_byte(prog, '\\'); idx >= 0 {
			prog = prog[idx + 1:]
		}
		if tap_env_split_is_env(prog_tok.value) {
			// Nested env behind a wrapper: skip its
			// assignments and options to its program.
			advanced := false
			for i < len(tokens) {
				tok := tokens[i]
				value := tok.value
				if value == "--split-string" || strings.has_prefix(value, "--split-string=") {
					return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
				}
				if tap_shell_assignment_shaped(value) {
					eq := strings.index_byte(value, '=')
					if tok.first_expandable < 0 || tok.first_expandable > eq {
						i += 1
						continue
					}
				}
				switch value {
				case "-i", "--ignore-environment", "-0", "--null", "-", "-v", "--debug", "--":
					i += 1
					continue
				case "-u", "--unset", "-C", "--chdir":
					i += 2
					continue
				}
				if strings.has_prefix(value, "--unset=") || strings.has_prefix(value, "--chdir=") {
					i += 1
					continue
				}
				if len(value) > 1 && value[0] == '-' && value[1] != '-' && !tok.expandable {
					consumed_next := false
					valid_cluster := true
					for j := 1; j < len(value); j += 1 {
						switch value[j] {
						case 'i', '0', 'v':
						case 'u', 'C':
							consumed_next = j == len(value) - 1
							j = len(value)
						case 'S':
							return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
						case:
							valid_cluster = false
							j = len(value)
						}
					}
					if valid_cluster {
						i += 2 if consumed_next else 1
						continue
					}
				}
				program_idx = i
				i += 1
				advanced = true
				break
			}
			if !advanced {
				return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
			}
			continue wrapper_loop
		}
		spec, known := tap_wrapper_spec(prog)
		if !known {
			break wrapper_loop
		}
		leading := spec.leading
		options_done := false
		advanced := false
		for i < len(tokens) {
			value := tokens[i].value
			if !options_done && value == "--" && !tokens[i].expandable {
				options_done = true
				i += 1
				continue
			}
			if !options_done && len(value) > 2 && value[0] == '-' && value[1] == '-' {
				name := value[2:]
				consumed_next := false
				if !strings.contains(name, "=") {
					for operand_name in spec.operand_long {
						if name == operand_name {
							if spec.list_clears && name == "cpu-list" {
								leading = 0
							}
							consumed_next = true
							break
						}
					}
				}
				i += 2 if consumed_next else 1
				continue
			}
			if !options_done && len(value) >= 2 && value[0] == '-' && value != "-" {
				consumed_next := false
				for j := 1; j < len(value); j += 1 {
					if strings.index_byte(spec.operand_short, value[j]) >= 0 {
						if spec.list_clears && value[j] == 'c' {
							leading = 0
						}
						consumed_next = j == len(value) - 1
						break
					}
				}
				i += 2 if consumed_next else 1
				continue
			}
			if spec.assignments && tap_shell_assignment_shaped(value) {
				i += 1
				continue
			}
			if leading > 0 {
				leading -= 1
				i += 1
				continue
			}
			program_idx = i
			i += 1
			advanced = true
			break
		}
		if !advanced {
			return edits, prefix_len, operand_starts, operand_ends, operand_ctx, false
		}
	}

	ssh_operand_opts :: "BbcDEeFIiJLlmOPpQRSWw"
	found_at := -1
	expandable_at := -1
	expandable_insert_at := -1
	terminator_at := -1
	for i < len(tokens) {
		tok := tokens[i]
		value := tok.value
		if value == "--" && !tok.expandable {
			terminator_at = i
			break
		}
		if len(value) < 2 || value[0] != '-' || value[1] == '-' {
			if tok.expandable && expandable_at < 0 {
				expandable_at = i
				expandable_insert_at = i
			}
			i += 1
			continue
		}
		consumed_next := false
		handled := false
		for j := 1; j < len(value); j += 1 {
			if tok.first_expandable >= 0 && j >= tok.first_expandable {
				// The expansion sits inside the cluster before
				// any -o or operand-taking letter settled what
				// this argument is.
				if expandable_at < 0 {
					expandable_at = i
					expandable_insert_at = i
				}
				handled = true
				break
			}
			if value[j] == 'o' {
				rest := value[j + 1:]
				if len(rest) == 0 {
					if i + 1 < len(tokens) {
						next := tokens[i + 1]
						if tap_is_batch_mode_assignment(next.value) {
							sep := tap_batch_mode_separator_index(next.value)
							if next.first_expandable < 0 || next.first_expandable > sep {
								append_edit(&edits, body, prefix_len, operand_ctx,
									next.start, next.end, "BatchMode=yes")
								if found_at < 0 {
									found_at = i
								}
							} else if expandable_at < 0 {
								expandable_at = i + 1
								expandable_insert_at = i
							}
						} else if next.expandable && expandable_at < 0 {
							expandable_at = i + 1
							expandable_insert_at = i
						}
						consumed_next = true
					}
					// A trailing -o awaits the following shell
					// word as its operand; nothing in the body
					// settles BatchMode.
				} else if tap_is_batch_mode_assignment(rest) {
					sep := j + 1 + tap_batch_mode_separator_index(rest)
					if tok.first_expandable < 0 || tok.first_expandable > sep {
						append_edit(&edits, body, prefix_len, operand_ctx,
							tok.start, tok.end,
							strings.concatenate({value[:j + 1], "BatchMode=yes"}, context.temp_allocator))
						if found_at < 0 {
							found_at = i
						}
					} else if expandable_at < 0 {
						expandable_at = i
						expandable_insert_at = i
					}
				} else if tok.expandable && expandable_at < 0 {
					expandable_at = i
					expandable_insert_at = i
				}
				handled = true
				break
			}
			if strings.index_byte(ssh_operand_opts, value[j]) >= 0 {
				if j == len(value) - 1 {
					if i + 1 < len(tokens) {
						if tokens[i + 1].expandable && expandable_at < 0 {
							expandable_at = i + 1
							expandable_insert_at = i
						}
						consumed_next = true
					}
				} else if tok.expandable && expandable_at < 0 {
					expandable_at = i
					expandable_insert_at = i
				}
				handled = true
				break
			}
		}
		if !handled && tok.expandable && expandable_at < 0 {
			expandable_at = i
			expandable_insert_at = i
		}
		i += 2 if consumed_next else 1
	}

	enforced := false
	if expandable_insert_at >= 0 && !(found_at >= 0 && found_at <= expandable_at) {
		at := tokens[expandable_insert_at].start
		append_edit(&edits, body, prefix_len, operand_ctx, at, at, "-o BatchMode=yes ")
		enforced = true
	} else if found_at >= 0 {
		enforced = true
	} else if terminator_at >= 0 {
		at := tokens[terminator_at].start
		append_edit(&edits, body, prefix_len, operand_ctx, at, at, "-o BatchMode=yes ")
		enforced = true
	}
	if !enforced {
		return make([dynamic]Tap_Ssh_Split_Body_Edit, context.temp_allocator),
			prefix_len, operand_starts, operand_ends, operand_ctx, false
	}
	return edits, prefix_len, operand_starts, operand_ends, operand_ctx, true
}

// tap_env_split_is_env reports whether a split-body program token
// names env itself, whose own assignments and options then precede
// the real program in the body.
@(private)
tap_env_split_is_env :: proc(value: string) -> bool {
	program := strings.to_lower(value, context.temp_allocator)
	if idx := strings.last_index_byte(program, '/'); idx >= 0 {
		program = program[idx + 1:]
	}
	if idx := strings.last_index_byte(program, '\\'); idx >= 0 {
		program = program[idx + 1:]
	}
	return program == "env" || program == "env.exe"
}

// tap_shell_apply_raw_edits applies raw edits to a raw shell word,
// rightmost first so earlier spans keep their offsets; at a shared
// start (an insertion ahead of a rewritten span) the wider
// replacement goes first, leaving the insertion before it.
@(private)
tap_shell_apply_raw_edits :: proc(raw_word: string, edits: [dynamic]Tap_Shell_Raw_Edit) -> string {
	for i := 1; i < len(edits); i += 1 {
		for j := i; j > 0; j -= 1 {
			a, b := edits[j - 1], edits[j]
			if a.start > b.start || (a.start == b.start && a.end >= b.end) {
				break
			}
			edits[j - 1], edits[j] = b, a
		}
	}
	result := raw_word
	for edit in edits {
		result = strings.concatenate(
			{result[:edit.start], edit.text, result[edit.end:]},
			context.temp_allocator,
		)
	}
	return result
}

// tap_ssh_apply_split_body_edits applies split-body edits to the
// split operand word itself, mapping each body span through the
// operand's decode mapping and encoding the replacement for the
// quoting context it lands in, so expansions elsewhere in the word
// keep their original quoting.
@(private)
tap_ssh_apply_split_body_edits :: proc(
	words: ^[dynamic]string,
	idx: int,
	edits: []Tap_Ssh_Split_Body_Edit,
	prefix_len: int,
	operand_starts, operand_ends: []int,
) {
	raw_edits := make([dynamic]Tap_Shell_Raw_Edit, context.temp_allocator)
	for edit in edits {
		raw_start, raw_end: int
		if edit.end > edit.start {
			raw_start = operand_starts[prefix_len + edit.start]
			raw_end = operand_ends[prefix_len + edit.end - 1]
		} else if prefix_len + edit.start < len(operand_starts) {
			raw_start = operand_starts[prefix_len + edit.start]
			raw_end = raw_start
		} else {
			raw_start = operand_ends[len(operand_ends) - 1]
			raw_end = raw_start
		}
		append(&raw_edits, Tap_Shell_Raw_Edit{
			start = raw_start,
			end   = raw_end,
			text  = tap_shell_encode_raw_edit(edit.text, edit.start_ctx, edit.end_ctx),
		})
	}
	words[idx] = tap_shell_apply_raw_edits(words[idx], raw_edits)
}

// tap_shell_inner_offsets returns the byte offset of each inner
// word within the decoded script it was split from:
// tap_shell_words splits on space/tab and unquoted separators
// outside quotes, so the words appear in order separated by that
// whitespace, with separator tokens tiling the script
// contiguously against their neighbouring words. ok=false when a
// word cannot be located, so no edit can be mapped back to the
// raw word.
@(private)
tap_shell_inner_offsets :: proc(script: string, inner: [dynamic]string) -> ([]int, bool) {
	inner_offsets := make([]int, len(inner), context.temp_allocator)
	pos := 0
	for word, idx in inner {
		// Skip the whitespace and #-comments tap_shell_words
		// dropped between words; the newline ending a comment
		// is itself a separator word and must not be skipped.
		for pos < len(script) {
			if script[pos] == ' ' || script[pos] == '\t' {
				pos += 1
				continue
			}
			if script[pos] == '#' {
				for pos < len(script) && script[pos] != '\n' {
					pos += 1
				}
				continue
			}
			break
		}
		if pos + len(word) > len(script) || script[pos:pos + len(word)] != word {
			return nil, false
		}
		inner_offsets[idx] = pos
		pos += len(word)
	}
	return inner_offsets, true
}

// tap_shell_append_word_edit records the raw replacement of the
// first span_len bytes of inner word idx by plain text, mapped
// through the decoded script's raw spans. Only the option prefix
// is replaced when a redirection is glued to the word
// (`-oBatchMode=no>$LOG`): re-encoding the whole word escaped an
// outer-shell expansion in the redirection target and moved it
// into the inner shell, so the raw redirection span is left
// byte-for-byte untouched.
@(private)
tap_shell_append_word_edit :: proc(
	edits: ^[dynamic]Tap_Shell_Raw_Edit,
	inner: [dynamic]string,
	inner_offsets: []int,
	raw_starts, raw_ends: []int,
	raw_ctx: []u8,
	idx: int,
	span_len: int,
	text: string,
) {
	start := inner_offsets[idx]
	last := start + span_len - 1
	append(edits, Tap_Shell_Raw_Edit{
		start = raw_starts[start],
		end   = raw_ends[last],
		text  = tap_shell_encode_raw_edit(text, raw_ctx[start], raw_ctx[last]),
	})
}

// tap_shell_append_insertion_edit records inserting plain text
// (a leading-space option, e.g. " -o BatchMode=yes") just after
// inner word idx in the decoded script, mapped to the raw word.
// A trailing space is added when the next script byte is not
// whitespace or a separator/redirection character, so the option
// cannot glue onto what follows.
@(private)
tap_shell_append_insertion_edit :: proc(
	edits: ^[dynamic]Tap_Shell_Raw_Edit,
	script: string,
	inner: [dynamic]string,
	inner_offsets: []int,
	raw_starts, raw_ends: []int,
	raw_ctx: []u8,
	idx: int,
	text: string,
) {
	at := inner_offsets[idx] + len(inner[idx])
	insert := text
	if at < len(script) {
		switch script[at] {
		case ' ', '\t', '\n', ';', '|', '&', '<', '>', '(', ')':
		case:
			insert = strings.concatenate({text, " "}, context.temp_allocator)
		}
	}
	raw_pos: int
	ctx_pos: u8
	if at < len(script) {
		raw_pos = raw_starts[at]
		ctx_pos = raw_ctx[at]
	} else {
		raw_pos = raw_ends[at - 1]
		ctx_pos = raw_ctx[at - 1]
	}
	append(edits, Tap_Shell_Raw_Edit{
		start = raw_pos,
		end   = raw_pos,
		text  = tap_shell_encode_raw_edit(insert, ctx_pos, ctx_pos),
	})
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
	new_raw, handled := tap_ssh_rewrite_embedded_batch_mode_mapped(
		raw_script, script, raw_starts, raw_ends, raw_ctx, false)
	if handled {
		words[script_idx] = new_raw
	}
	return handled
}

// tap_ssh_rewrite_embedded_batch_mode_mapped is the mapped core
// of tap_ssh_rewrite_embedded_batch_mode: script is the decoded
// form of (a span of) raw_script, with raw_starts/raw_ends/
// raw_ctx mapping each script byte back to raw_script. With
// complete=true the script is a whole command with no forwarded
// arguments behind it (a flock/runuser command string), so when
// no BatchMode setting or expandable word is present the
// enforced option is inserted inside the script right after the
// transport program — ahead of any destination it names —
// instead of reporting unhandled for an outer insertion that
// would land after the command string. Returns the edited raw
// word and whether BatchMode is now enforced inside it.
@(private)
tap_ssh_rewrite_embedded_batch_mode_mapped :: proc(
	raw_script: string,
	script: string,
	raw_starts, raw_ends: []int,
	raw_ctx: []u8,
	complete: bool,
) -> (string, bool) {
	// A heredoc inside the embedded script: its body is data,
	// not command text. Tokenizing the whole script selected
	// an `ssh -oBatchMode=no` spelled in the body as the
	// invocation and rewrote the data. Preserve the heredoc
	// prefix byte-exact and rewrite only the command text
	// after the delimiter line, through the sliced raw
	// mapping; an unterminated heredoc (or no transport after
	// it) reports unhandled so the caller's outer insertion
	// enforces the option in the forwarded arguments instead.
	if prefix_end, found, heredoc_ok := tap_shell_heredoc_split(script); found {
		if !heredoc_ok || prefix_end >= len(script) {
			return raw_script, false
		}
		return tap_ssh_rewrite_embedded_batch_mode_mapped(raw_script, script[prefix_end:],
			raw_starts[prefix_end:], raw_ends[prefix_end:], raw_ctx[prefix_end:], complete)
	}
	inner := tap_shell_words(script)
	if len(inner) == 0 {
		return raw_script, false
	}
	inner_offsets, offsets_ok := tap_shell_inner_offsets(script, inner)
	if !offsets_ok {
		return raw_script, false // cannot map the edit back to the raw word
	}
	edits := make([dynamic]Tap_Shell_Raw_Edit, context.temp_allocator)
	program_idx := tap_ssh_program_index(inner[:], true)
	if program_idx < 0 {
		program_idx = 0
	}
	// Setup commands may precede the SSH invocation inside the
	// script (`cd "$HOME" && exec ssh "$@"`): options belong at
	// SSH, never before the setup command's expandable operand.
	// An unsupported wrapper around SSH (`timeout "$T" ssh "$@"`)
	// is the same boundary one level down: ssh is the wrapper's
	// argument, not a program in command position.
	invocation := tap_ssh_invocation_index(inner[:], []string{"ssh", "ssh.exe"})
	wrapped := -1
	if invocation >= 0 {
		program_idx = invocation
	} else if wrapped = tap_ssh_wrapped_invocation_index(inner[:], []string{"ssh", "ssh.exe"}); wrapped >= 0 {
		program_idx = wrapped
	}
	if invocation < 0 && wrapped < 0 {
		// No SSH outside a nested command string: a
		// flock/runuser -c operand inside the script is where
		// the transport lives (`flock /tmp/lock -c 'ssh host'`
		// as the whole script, or nested in a command string),
		// and options forwarded after the script would land on
		// flock/runuser, which reject them. Rewrite inside the
		// operand and map the edited word back to the raw
		// script word.
		inner_copy := make([dynamic]string, 0, len(inner), context.temp_allocator)
		append(&inner_copy, ..inner[:])
		if handled, changed := tap_ssh_rewrite_wrapper_command_string(&inner_copy, false); handled {
			tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx,
				changed, len(inner[changed]), inner_copy[changed])
			return tap_shell_apply_raw_edits(raw_script, edits), true
		}
		// A nested shell -c wrapper (`exec sh -c "$SSH_SCRIPT"
		// -- "$@"`): the inner shell is not SSH, so its option
		// grammar must not be scanned as SSH's — that inserted
		// -o before -c, which the inner shell rejects. Rewrite
		// a literal nested script in place; otherwise enforce
		// BatchMode in the arguments forwarded after the nested
		// $0 placeholder, ahead of the outer forwarded words.
		if _, boundary, placeholder, nested_script, found := tap_shell_c_wrapper_after_setup(inner); found {
			if tap_ssh_rewrite_embedded_batch_mode(&inner_copy, nested_script) {
				tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx,
					nested_script, len(inner[nested_script]), inner_copy[nested_script])
				return tap_shell_apply_raw_edits(raw_script, edits), true
			}
			text := " -o BatchMode=yes"
			if placeholder {
				text = " -- -o BatchMode=yes"
			}
			tap_shell_append_insertion_edit(&edits, script, inner, inner_offsets,
				raw_starts, raw_ends, raw_ctx, boundary, text)
			return tap_shell_apply_raw_edits(raw_script, edits), true
		}
	}
	// A split-string body at the invocation (`exec env -S
	// 'ssh -oBatchMode=no' "$@"`) carries its setting ahead of
	// the forwarded arguments: enforce BatchMode inside the body
	// and map those edits through both quoting layers (the body
	// span's raw offset in the operand word is its offset in the
	// decoded script, which the script mapping then takes to the
	// raw script word).
	split_edits, split_prefix, split_starts, split_ends, _, split_enforced :=
		tap_ssh_split_body_batch_mode_edits(inner[:], program_idx)
	if split_enforced {
		for edit in split_edits {
			op_start, op_end: int
			if edit.end > edit.start {
				op_start = split_starts[split_prefix + edit.start]
				op_end = split_ends[split_prefix + edit.end - 1]
			} else if split_prefix + edit.start < len(split_starts) {
				op_start = split_starts[split_prefix + edit.start]
				op_end = op_start
			} else {
				op_start = split_ends[len(split_ends) - 1]
				op_end = op_start
			}
			script_start := inner_offsets[program_idx] + op_start
			script_end := inner_offsets[program_idx] + op_end
			raw_start, raw_end: int
			ctx_start, ctx_end: u8
			if script_start < len(script) {
				raw_start = raw_starts[script_start]
				ctx_start = raw_ctx[script_start]
			} else {
				raw_start = raw_ends[len(script) - 1]
				ctx_start = raw_ctx[len(script) - 1]
			}
			if script_end > script_start {
				raw_end = raw_ends[script_end - 1]
				ctx_end = raw_ctx[script_end - 1]
			} else {
				raw_end = raw_start
				ctx_end = ctx_start
			}
			// Encode for the split operand's quoting contexts
			// first (the replacement may cross the operand's
			// own quote boundary, e.g. `env -S "ssh
			// -oBatchMode="no` inside a single-quoted script:
			// dropping the operand's closing double quote
			// leaves the script unterminated), then for the
			// outer script word's contexts.
			operand_text := tap_shell_encode_raw_edit(edit.text, edit.start_ctx, edit.end_ctx)
			append(&edits, Tap_Shell_Raw_Edit{
				start = raw_start,
				end   = raw_end,
				text  = tap_shell_encode_raw_edit(operand_text, ctx_start, ctx_end),
			})
		}
		return tap_shell_apply_raw_edits(raw_script, edits), true
	}
	insert_at, is_operand, operand_owner := tap_ssh_scan(inner, false, program_idx)
	// Positional forwarding ("$@", "$0", "${0}", ...) ends the
	// embedded option list: words after it land after the forwarded
	// destination, and the forwarding word itself is not an
	// expandable option source — outer insertion handles it.
	for i := program_idx + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			// A positional operand (`ssh -i "$1" "${@:2}"`)
			// supplies the option's value; it does not start
			// destination forwarding. Stopping the scan here
			// pushed insertion outside the script, where the
			// inserted -o became the identity filename. The
			// operand-owner logic below inserts before the
			// consuming option instead.
			continue
		}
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
			// Insert before the consuming option/operator,
			// which may sit before intervening redirections
			// (`ssh -i 2>/dev/null "$KEY"`), never between
			// the redirection and the operand.
			expandable_insert_at = tap_operand_root_owner(is_operand, operand_owner, i) if is_operand[i] && operand_owner[i] >= 0 else i
			if is_operand[i] && expandable_insert_at == program_idx {
				if i == program_idx + 1 && tap_word_glued_redirection_needs_target(inner[program_idx]) {
					// Redirection glued to the program (`ssh>
					// "$LOG"`): neither before the program nor
					// between operator and target is a slot SSH
					// options can occupy; after the target is.
					expandable_insert_at = i + 1
				} else if _, _, _, pending := tap_ssh_split_pending_option(inner[:], program_idx, false); pending {
					// The consuming option lives inside the
					// split string, so the root owner is the
					// split operand itself: inserting there
					// hands -o to env as its split string.
					// The first safe slot is after the pending
					// option's actual operand, which may sit
					// past this expandable word when it is a
					// redirection target in between
					// (`env -S "$BODY -i" 2> "$LOG" "$KEY"`),
					// or the end of the script when that
					// operand never arrives.
					if operand_idx := tap_operand_index(inner, operand_owner, program_idx); operand_idx >= 0 {
						expandable_insert_at = operand_idx + 1
					} else {
						expandable_insert_at = len(inner)
					}
				}
			}
			break
		}
	}
	for i := program_idx + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			continue
		}
		// A redirection glued to the option word in the script
		// (`ssh -oBatchMode=no>& 1 "$@"`) is not part of the
		// setting: judge and replace only the prefix, leaving
		// the raw redirection span untouched (see
		// append_word_edit), or its target becomes SSH's
		// destination / its expansion changes shell.
		option_raw, _ := tap_shell_split_glued_redirection(inner[i])
		word := tap_shell_decode(option_raw)
		if len(word) < 2 || word[0] != '-' || word[1] == '-' {
			continue
		}
		for j := 1; j < len(word); j += 1 {
			if word[j] == 'o' {
				rest := word[j + 1:]
				if len(rest) == 0 {
					if operand_idx := tap_operand_index(inner, operand_owner, i); operand_idx >= 0 {
						operand_raw, _ := tap_shell_split_glued_redirection(inner[operand_idx])
						if tap_is_batch_mode_assignment(tap_shell_decode(operand_raw)) {
							tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx, operand_idx,
								len(operand_raw), "BatchMode=yes")
							found = true
							found_at = i
						}
					}
				} else if tap_is_batch_mode_assignment(tap_shell_decode(rest)) {
					tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx, i,
						len(option_raw), strings.concatenate({word[:j + 1], "BatchMode=yes"}, context.temp_allocator))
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
	if expandable_at >= 0 && !(found && found_at <= expandable_at) {
		if expandable_insert_at >= len(inner) {
			// The expandable word is the pending split option's
			// operand and the script's last word (`exec env -S
			// "ssh -i" "$KEY"` with nothing forwarded after it):
			// the first safe slot is the end of the script, past
			// the operand, so the option is appended there
			// instead of indexing a word that does not exist.
			// SSH still gets no destination and fails with its
			// ordinary usage error, exactly as unmodified.
			at := inner_offsets[len(inner) - 1] + len(inner[len(inner) - 1])
			raw_pos: int
			ctx_pos: u8
			if at < len(script) {
				raw_pos = raw_starts[at]
				ctx_pos = raw_ctx[at]
			} else {
				raw_pos = raw_ends[at - 1]
				ctx_pos = raw_ctx[at - 1]
			}
			append(&edits, Tap_Shell_Raw_Edit{
				start = raw_pos,
				end   = raw_pos,
				text  = tap_shell_encode_raw_edit(" -o BatchMode=yes", ctx_pos, ctx_pos),
			})
		} else {
			at := inner_offsets[expandable_insert_at]
			text := "-o BatchMode=yes "
			if at > 0 && script[at - 1] != ' ' && script[at - 1] != '\t' {
				// Glued to the preceding word or separator
				// (`"$KEY"&&echo done`): without a leading
				// space the option would join that word and
				// become part of its operand.
				text = " -o BatchMode=yes "
			}
			append(&edits, Tap_Shell_Raw_Edit{
				start = raw_starts[at],
				end   = raw_starts[at],
				text  = tap_shell_encode_raw_edit(text, raw_ctx[at], raw_ctx[at]),
			})
		}
	} else if !found {
		if !complete {
			return raw_script, false
		}
		// A complete command string: insert the enforced
		// option right after the transport program, ahead of
		// its options, any expandable word, and any
		// destination the string names (`ssh host` must not
		// become `ssh host -o BatchMode=yes`, a remote
		// command).
		tap_shell_append_insertion_edit(&edits, script, inner, inner_offsets,
			raw_starts, raw_ends, raw_ctx, program_idx, " -o BatchMode=yes")
	}
	return tap_shell_apply_raw_edits(raw_script, edits), true
}

// tap_plink_rewrite_embedded_batch_flag_mapped is plink's
// analogue of tap_ssh_rewrite_embedded_batch_mode_mapped:
// script is the decoded form of (a span of) raw_script, mapped
// back through raw_starts/raw_ends/raw_ctx. A flock/runuser
// command string inside the script is rewritten in its operand
// first; with complete=true (the script itself is such a
// command string, with no forwarded arguments behind it) -batch
// is inserted inside it right after the plink program, ahead of
// any destination it names, unless -batch already sits in
// plink's option list before the destination. With
// complete=false and no nested command string it reports
// unhandled, leaving the caller's outer append (the forwarded
// -batch behind a shell -c placeholder) as before.
@(private)
tap_plink_rewrite_embedded_batch_flag_mapped :: proc(
	raw_script: string,
	script: string,
	raw_starts, raw_ends: []int,
	raw_ctx: []u8,
	complete: bool,
) -> (string, bool) {
	// A heredoc inside the embedded script: its body is data,
	// not command text. Tokenizing the whole script selected
	// an `ssh -oBatchMode=no` spelled in the body as the
	// invocation and rewrote the data. Preserve the heredoc
	// prefix byte-exact and rewrite only the command text
	// after the delimiter line, through the sliced raw
	// mapping; an unterminated heredoc (or no transport after
	// it) reports unhandled so the caller's outer insertion
	// enforces the option in the forwarded arguments instead.
	if prefix_end, found, heredoc_ok := tap_shell_heredoc_split(script); found {
		if !heredoc_ok || prefix_end >= len(script) {
			return raw_script, false
		}
		return tap_plink_rewrite_embedded_batch_flag_mapped(raw_script, script[prefix_end:],
			raw_starts[prefix_end:], raw_ends[prefix_end:], raw_ctx[prefix_end:], complete)
	}
	inner := tap_shell_words(script)
	if len(inner) == 0 {
		return raw_script, false
	}
	inner_offsets, offsets_ok := tap_shell_inner_offsets(script, inner)
	if !offsets_ok {
		return raw_script, false
	}
	edits := make([dynamic]Tap_Shell_Raw_Edit, context.temp_allocator)
	program_idx := tap_ssh_program_index(inner[:], true)
	if program_idx < 0 {
		program_idx = 0
	}
	names := []string{"plink", "plink.exe", "putty", "putty.exe"}
	invocation := tap_ssh_invocation_index(inner[:], names)
	wrapped := -1
	if invocation >= 0 {
		program_idx = invocation
	} else if wrapped = tap_ssh_wrapped_invocation_index(inner[:], names); wrapped >= 0 {
		program_idx = wrapped
	}
	if invocation < 0 && wrapped < 0 {
		inner_copy := make([dynamic]string, 0, len(inner), context.temp_allocator)
		append(&inner_copy, ..inner[:])
		if handled, changed := tap_ssh_rewrite_wrapper_command_string(&inner_copy, true); handled {
			tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx,
				changed, len(inner[changed]), inner_copy[changed])
			return tap_shell_apply_raw_edits(raw_script, edits), true
		}
		// Nested shell -c wrapper, as in the SSH rewrite: never
		// scan the inner shell as plink; rewrite a literal
		// nested script or forward -batch after its placeholder.
		if _, boundary, placeholder, nested_script, found := tap_shell_c_wrapper_after_setup(inner); found {
			nested_raw := inner[nested_script]
			nested_decoded, nested_starts, nested_ends, nested_ctx := tap_shell_decode_mapped(nested_raw)
			if new_raw, handled := tap_plink_rewrite_embedded_batch_flag_mapped(
				nested_raw, nested_decoded, nested_starts, nested_ends, nested_ctx, false); handled {
				tap_shell_append_word_edit(&edits, inner, inner_offsets, raw_starts, raw_ends, raw_ctx,
					nested_script, len(inner[nested_script]), new_raw)
				return tap_shell_apply_raw_edits(raw_script, edits), true
			}
			text := " -batch"
			if placeholder {
				text = " -- -batch"
			}
			tap_shell_append_insertion_edit(&edits, script, inner, inner_offsets,
				raw_starts, raw_ends, raw_ctx, boundary, text)
			return tap_shell_apply_raw_edits(raw_script, edits), true
		}
	}
	if !complete {
		return raw_script, false
	}
	insert_at, is_operand, _ := tap_ssh_scan(inner, true, program_idx)
	for i := program_idx + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			continue
		}
		if is_redirection, _ := tap_shell_redirection(inner[i]); is_redirection {
			continue
		}
		word := tap_shell_decode(inner[i])
		if strings.to_lower(word, context.temp_allocator) == "-batch" {
			return raw_script, true // already enforced inside the string
		}
		if len(word) == 0 || word[0] != '-' {
			break // destination: a -batch after it is a remote command
		}
	}
	tap_shell_append_insertion_edit(&edits, script, inner, inner_offsets,
		raw_starts, raw_ends, raw_ctx, program_idx, " -batch")
	return tap_shell_apply_raw_edits(raw_script, edits), true
}

// tap_shell_write_ansi_c_escape decodes one ANSI-C quoting
// escape ($'...') starting at s[i] == '\\', writes the decoded
// bytes to builder, and returns the index just past the escape.
// Bash semantics: the letter escapes, \xHH (1-2 hex digits),
// \nnn (1-3 octal digits), \uHHHH/\UHHHHHHHH (up to 4/8 hex
// digits, written as UTF-8), and \cX control characters; an
// escape bash does not recognize (including \x or \u with no
// hex digit after it) stays literal, backslash included.
@(private)
tap_shell_write_ansi_c_escape :: proc(builder: ^strings.Builder, s: string, i: int) -> int {
	if i + 1 >= len(s) {
		strings.write_byte(builder, '\\')
		return i + 1
	}
	hex_value :: proc(c: u8) -> (int, bool) {
		switch {
		case c >= '0' && c <= '9':
			return int(c - '0'), true
		case c >= 'a' && c <= 'f':
			return int(c - 'a') + 10, true
		case c >= 'A' && c <= 'F':
			return int(c - 'A') + 10, true
		}
		return 0, false
	}
	c := s[i + 1]
	switch c {
	case 'a':
		strings.write_byte(builder, '\a')
	case 'b':
		strings.write_byte(builder, '\b')
	case 'e', 'E':
		strings.write_byte(builder, 0x1b)
	case 'f':
		strings.write_byte(builder, '\f')
	case 'n':
		strings.write_byte(builder, '\n')
	case 'r':
		strings.write_byte(builder, '\r')
	case 't':
		strings.write_byte(builder, '\t')
	case 'v':
		strings.write_byte(builder, '\v')
	case '\\', '\'', '"', '?':
		strings.write_byte(builder, c)
	case 'x', 'u', 'U':
		max_digits := 2
		if c == 'u' {
			max_digits = 4
		} else if c == 'U' {
			max_digits = 8
		}
		value := 0
		digits := 0
		for digits < max_digits && i + 2 + digits < len(s) {
			digit, is_hex := hex_value(s[i + 2 + digits])
			if !is_hex {
				break
			}
			value = value * 16 + digit
			digits += 1
		}
		if digits == 0 {
			strings.write_byte(builder, '\\')
			strings.write_byte(builder, c)
			return i + 2
		}
		if c == 'x' {
			strings.write_byte(builder, u8(value))
		} else {
			strings.write_rune(builder, rune(value))
		}
		return i + 2 + digits
	case 'c':
		if i + 2 >= len(s) {
			strings.write_byte(builder, '\\')
			strings.write_byte(builder, c)
			return i + 2
		}
		x := s[i + 2]
		if x == '?' {
			strings.write_byte(builder, 0x7f)
		} else {
			strings.write_byte(builder, x & 0x1f)
		}
		return i + 3
	case:
		if c >= '0' && c <= '7' {
			value := 0
			digits := 0
			for digits < 3 && i + 1 + digits < len(s) &&
			    s[i + 1 + digits] >= '0' && s[i + 1 + digits] <= '7' {
				value = value * 8 + int(s[i + 1 + digits] - '0')
				digits += 1
			}
			strings.write_byte(builder, u8(value))
			return i + 1 + digits
		}
		strings.write_byte(builder, '\\')
		strings.write_byte(builder, c)
	}
	return i + 2
}

// tap_shell_heredoc_split scans command for its first heredoc
// batch — the operators on one logical line (`<<EOF`, `<<-EOF`,
// glued or spaced) and the bodies that follow that line's newline
// in operator order. found reports whether any heredoc operator
// was seen; ok reports whether every body terminated, in which
// case prefix_end is the index just past the last delimiter line
// (including its newline): command[:prefix_end] is byte-exact
// heredoc text that rewriting must preserve, and the remainder is
// ordinary shell text the caller may transform on its own.
// Rewriting the whole command through tap_shell_words and joining
// the words with single spaces would corrupt the heredoc: newline
// tokens gain a leading space, so the delimiter line (` EOF `) no
// longer terminates it and the SSH command after it is swallowed
// as heredoc text.
//
// The scan is conservative: `<<` inside single/double quotes,
// after a backslash escape, inside a substitution (`$((1<<2))`,
// `$(...)`, backticks), or in a #-comment is not a heredoc
// operator, and a `<<<` herestring has no delimiter line to break.
// A bare `<<` inside an arithmetic command (`((1<<2)); ssh`,
// `for ((i=1<<2;;))`) is a shift, not a heredoc: arithmetic
// context is tracked from a `((` in command position (start, or
// after a separator or keyword) to its matching `))`. A span that
// hits a newline or — outside a for loop — a `;` before closing
// is not arithmetic but nested subshells, whose heredocs stay
// visible to the scan; an unterminated or unparseable heredoc
// reports found without ok, so callers preserve the command.
@(private)
tap_shell_heredoc_split :: proc(command: string) -> (prefix_end: int, found, ok: bool) {
	Heredoc :: struct {
		delimiter:  string,
		strip_tabs: bool,
	}
	batch: [dynamic]Heredoc
	defer delete(batch)
	quote: u8 = 0
	ansi_c_quote := false // inside $'...', where \' is an escaped quote
	command_start := true
	prev_word := ""
	word_start := -1
	i := 0
	for i < len(command) {
		c := command[i]
		if quote == '\'' {
			if ansi_c_quote && c == '\\' && i + 1 < len(command) {
				i += 2 // ANSI-C escape: \' does not end the quote
				continue
			}
			if c == '\'' {
				quote = 0
				ansi_c_quote = false
			}
			i += 1
			continue
		}
		if c == '\\' && i + 1 < len(command) {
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
		if c == '$' && i + 1 < len(command) && command[i + 1] == '\'' {
			quote = '\''
			ansi_c_quote = true
			i += 2
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			i += 1
			continue
		}
		if c == '#' &&
		   (i == 0 || command[i - 1] == ' ' || command[i - 1] == '\t' ||
		    command[i - 1] == '\n' || command[i - 1] == ';' ||
		    command[i - 1] == '|' || command[i - 1] == '&' ||
		    command[i - 1] == '(') {
			// Comment: skip to the newline ending it.
			for i < len(command) && command[i] != '\n' {
				i += 1
			}
			continue
		}
		// Arithmetic command: `((` in command position opens a
		// context where `<<` shifts. The span must close on the
		// same line (semicolons only in a for loop's header);
		// otherwise it is nested subshells and the scan falls
		// through to judge the inner text normally.
		if c == '(' && i + 1 < len(command) && command[i + 1] == '(' &&
		   (command_start || prev_word == "for") {
			depth := 0
			j := i
			arithmetic := false
			span: for j < len(command) {
				sc := command[j]
				if sc == '\n' || (sc == ';' && prev_word != "for") {
					break span
				}
				if sc == '\\' && j + 1 < len(command) {
					j += 2
					continue
				}
				if end := tap_shell_skip_substitution(command, j); end > j {
					j = end
					continue
				}
				if sc == '\'' || sc == '"' {
					j += 1
					for j < len(command) && command[j] != sc {
						if sc == '"' && command[j] == '\\' {
							j += 1
						}
						j += 1
					}
					j += 1
					continue
				}
				if sc == '(' {
					depth += 1
				} else if sc == ')' {
					depth -= 1
					if depth == 0 {
						arithmetic = true
						j += 1
						break span
					}
				}
				j += 1
			}
			if arithmetic {
				i = j
				command_start = false
				prev_word = ""
				word_start = -1
				continue
			}
		}
		if c == '<' && i + 1 < len(command) && command[i + 1] == '<' {
			if i + 2 < len(command) && command[i + 2] == '<' &&
			   (i + 3 >= len(command) || command[i + 3] != '<') {
				i += 3 // <<< herestring: no delimiter line
				continue
			}
			j := i + 2
			strip_tabs := false
			if j < len(command) && command[j] == '-' {
				strip_tabs = true
				j += 1
			}
			for j < len(command) && (command[j] == ' ' || command[j] == '\t') {
				j += 1
			}
			// The delimiter word, quote-removed: the body ends
			// at a line spelling exactly this.
			delimiter := strings.builder_make(context.temp_allocator)
			for j < len(command) {
				dc := command[j]
				if dc == ' ' || dc == '\t' || dc == '\n' || dc == '\r' ||
				   dc == ';' || dc == '|' || dc == '&' || dc == '<' ||
				   dc == '>' || dc == '(' || dc == ')' {
					break
				}
				if dc == '\\' && j + 1 < len(command) {
					strings.write_byte(&delimiter, command[j + 1])
					j += 2
					continue
				}
				ansi_c := false
				if dc == '$' && j + 2 < len(command) && command[j + 1] == '\'' {
					j += 1 // $'E\x4fF': ANSI-C quoting, delimiter EOF
					dc = '\''
					ansi_c = true
				}
				if dc == '\'' || dc == '"' {
					j += 1
					for j < len(command) && command[j] != dc && command[j] != '\n' {
						if ansi_c && command[j] == '\\' {
							// The body terminator is the
							// decoded delimiter: matching the
							// raw escape spelling (E\x4fF)
							// never terminates at the EOF
							// line, so the SSH command after
							// it was swallowed as heredoc
							// text and left unrewritten.
							j = tap_shell_write_ansi_c_escape(&delimiter, command, j)
							continue
						}
						if dc == '"' && command[j] == '\\' && j + 1 < len(command) &&
						   (command[j + 1] == '$' || command[j + 1] == '`' ||
						    command[j + 1] == '"' || command[j + 1] == '\\') {
							j += 1
						}
						strings.write_byte(&delimiter, command[j])
						j += 1
					}
					if j < len(command) && command[j] == dc {
						j += 1
					}
					continue
				}
				strings.write_byte(&delimiter, dc)
				j += 1
			}
			delimiter_text := strings.to_string(delimiter)
			if len(delimiter_text) == 0 {
				return 0, true, false
			}
			append(&batch, Heredoc{
				delimiter = delimiter_text,
				strip_tabs = strip_tabs,
			})
			i = j
			command_start = false
			prev_word = ""
			word_start = -1
			continue
		}
		if c == '\n' && len(batch) > 0 {
			// Bodies start after this newline, in operator
			// order, each ending at its delimiter line.
			pos := i + 1
			for heredoc in batch {
				terminated := false
				for pos <= len(command) {
					line_end := pos
					for line_end < len(command) && command[line_end] != '\n' {
						line_end += 1
					}
					line := command[pos:line_end]
					if len(line) > 0 && line[len(line) - 1] == '\r' {
						line = line[:len(line) - 1]
					}
					if heredoc.strip_tabs {
						line = strings.trim_left(line, "\t")
					}
					next := line_end + 1 if line_end < len(command) else line_end
					if line == heredoc.delimiter {
						pos = next
						terminated = true
						break
					}
					if line_end >= len(command) {
						pos = line_end
						break
					}
					pos = next
				}
				if !terminated {
					return 0, true, false
				}
			}
			return pos, true, true
		}
		// Track command position for the arithmetic check: a bare
		// word ends at whitespace or a separator character, and
		// separators and command-introducing keywords reopen
		// command position for the next word.
		if c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == ';' ||
		   c == '|' || c == '&' || c == '(' || c == ')' || c == '<' || c == '>' {
			if word_start >= 0 {
				prev_word = command[word_start:i]
				word_start = -1
				switch prev_word {
				case "then", "do", "else", "if", "elif", "while", "until", "for", "!", "{":
					command_start = true
				case:
					command_start = false
				}
			}
			if c == '\n' || c == ';' || c == '|' || c == '&' || c == '(' {
				command_start = true
				if c != '(' {
					prev_word = ""
				}
			}
			i += 1
			continue
		}
		if word_start < 0 {
			word_start = i
		}
		i += 1
	}
	return 0, len(batch) > 0, false
}

// tap_ssh_transform_after_heredoc handles a command containing a
// heredoc for the ensure helpers: the heredoc prefix is preserved
// byte-exact (space-joining its tokenized words would indent the
// delimiter line and break termination; see
// tap_shell_heredoc_split), and only the text after the delimiter
// line is transformed, and only when it names the transport —
// directly, wrapped, or as a known wrapper's expandable command.
// A suffix with no named transport (`done`, `echo done`) is not
// where the enforced option belongs, and an unterminated heredoc
// preserves the whole command. handled=false means no heredoc
// was present and the caller transforms the command normally.
@(private)
tap_ssh_transform_after_heredoc :: proc(command: string, names: []string, transform: proc(string) -> string) -> (string, bool) {
	prefix_end, found, ok := tap_shell_heredoc_split(command)
	if !found {
		return "", false
	}
	if ok && prefix_end < len(command) {
		suffix := command[prefix_end:]
		words := tap_shell_words(suffix)
		wrapper_operand, _ := tap_ssh_wrapper_command_operand(words[:])
		_, _, _, _, wrapper_after_setup := tap_shell_c_wrapper_after_setup(words)
		if tap_ssh_invocation_index(words[:], names) >= 0 ||
		   tap_ssh_wrapped_invocation_index(words[:], names) >= 0 ||
		   wrapper_after_setup ||
		   wrapper_operand >= 0 {
			return strings.concatenate(
				{command[:prefix_end], transform(suffix)}, context.temp_allocator), true
		}
	}
	return command, true
}

@(private)
tap_ssh_ensure_batch_mode :: proc(command: string) -> string {
	if result, handled := tap_ssh_transform_after_heredoc(
		command, []string{"ssh", "ssh.exe"}, tap_ssh_ensure_batch_mode); handled {
		return result
	}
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
	program_idx = tap_ssh_resolve_wrapper_command(words[:], program_idx)
	// Behind a shell -c wrapper, SSH's own argument list starts
	// after the $0 placeholder; scan and insert only there.
	scan_idx, needs_placeholder, _, script_idx := tap_shell_c_boundary(words, program_idx)
	if script_idx < 0 {
		// Compound command with setup before SSH (`cd "$HOME"
		// && exec ssh "$@"` as the whole GIT_SSH_COMMAND):
		// scan and insert at the SSH invocation, not at the
		// setup command. Behind an unsupported wrapper
		// (`timeout "$SSH_TIMEOUT" ssh`) ssh is the wrapper's
		// argument rather than a program in command position,
		// so the invocation search misses it and timeout would
		// be treated as the transport, receiving the inserted
		// -o before its expandable operand; the wrapped
		// boundary is where scanning and insertion belong.
		boundary_found := false
		if invocation := tap_ssh_invocation_index(words[:], []string{"ssh", "ssh.exe"}); invocation >= 0 {
			program_idx = invocation
			scan_idx = invocation
			boundary_found = true
		} else if wrapped := tap_ssh_wrapped_invocation_index(words[:], []string{"ssh", "ssh.exe"}); wrapped >= 0 {
			program_idx = wrapped
			scan_idx = wrapped
			boundary_found = true
		} else if wrapper_program, wrapper_boundary, wrapper_placeholder, wrapper_script, wrapper_found := tap_shell_c_wrapper_after_setup(words); wrapper_found {
			// Shell wrapper after setup (`cd "$HOME" && sh -c
			// 'exec ssh "$@"' --`): scan and insert at the
			// wrapper's forwarded arguments.
			program_idx = wrapper_program
			scan_idx = wrapper_boundary
			needs_placeholder = wrapper_placeholder
			script_idx = wrapper_script
			boundary_found = true
		}
		if !boundary_found {
			// No SSH outside a command string: flock/runuser
			// -c takes a nested shell command, and the
			// enforced option belongs inside it, not after
			// the string where the wrapper rejects it.
			if handled, _ := tap_ssh_rewrite_wrapper_command_string(&words, false); handled {
				return strings.join(words[:], " ", context.temp_allocator)
			}
		}
	}
	if script_idx < 0 {
		tap_ssh_expose_split_pending_option(&words, scan_idx, false)
	}
	// An embedded BatchMode=no inside the wrapper script precedes
	// anything forwarded after $0; rewrite it in place first.
	embedded_batch_yes := tap_ssh_rewrite_embedded_batch_mode(&words, script_idx)
	// Likewise a BatchMode=no inside a split-string body precedes
	// anything appended after the operand (`env -S
	// 'ssh -oBatchMode=no' -o BatchMode=yes` would stay
	// interactive, OpenSSH keeping the first value): enforce it
	// inside the body before scanning the following words.
	split_batch_yes := false
	if script_idx < 0 {
		split_edits, split_prefix, split_starts, split_ends, _, split_enforced :=
			tap_ssh_split_body_batch_mode_edits(words[:], scan_idx)
		if split_enforced {
			tap_ssh_apply_split_body_edits(&words, scan_idx, split_edits[:], split_prefix, split_starts, split_ends)
			split_batch_yes = true
		}
	}
	// A script that forwards $0 passes the word after it to SSH
	// as its first argument, so that word is part of SSH's
	// option list: `sh -c 'exec ssh "$0" "$@"' -i "$KEY"` must
	// scan from the script word, or -i is skipped as the $0
	// placeholder and the inserted options land between -i and
	// its operand, which SSH reads as the identity filename.
	// A script that does not forward $0 drops that word, so the
	// scan keeps starting after it.
	scan_from := scan_idx
	if script_idx >= 0 && scan_idx > script_idx &&
	   tap_shell_script_forwards_zero(words[script_idx]) {
		scan_from = script_idx
	}
	insert_at, is_operand, operand_owner := tap_ssh_scan(words, false, scan_from)
	ssh_operand_opts :: "BbcDEeFIiJLlmOPpQRSWw"
	found := false
	found_at := -1
	// First expandable word before the terminator, and where an
	// inserted option must go to precede its expansion without
	// splitting an option from its operand.
	expandable_at := -1
	expandable_insert_at := -1
	for i := scan_from + 1; i < insert_at; i += 1 {
		if tap_shell_word_expandable(words[i]) {
			expandable_at = i
			// An option operand keeps its option and a redirection
			// operand keeps its operator (`ssh 2> "$LOG"`): in both
			// cases insertion goes before the consuming
			// option/operator, which may sit before intervening
			// redirections (`ssh -i 2>/dev/null "$KEY"`), never
			// between a redirection and the operand.
			expandable_insert_at = tap_operand_root_owner(is_operand, operand_owner, i) if is_operand[i] && operand_owner[i] >= 0 else i
			if is_operand[i] && i == scan_from + 1 && tap_word_glued_redirection_needs_target(words[scan_from]) {
				// As in the embedded-script branch: after
				// the program-glued redirection's target.
				expandable_insert_at = i + 1
			} else if is_operand[i] && expandable_insert_at == scan_idx {
				if _, _, _, pending := tap_ssh_split_pending_option(words[:], scan_idx, false); pending {
					// The option lives inside the split string;
					// inserting before the split operand would
					// hand the option to env, and between the
					// split operand and the pending option's
					// operand would make it that operand.
					// After the pending option's actual operand
					// is the first safe slot; it may sit past
					// this expandable word when that word is a
					// redirection target in between
					// (`env -S "$BODY -i" 2> "$LOG" "$KEY"`),
					// and when it never arrives the end of the
					// command is the only slot past it.
					if operand_idx := tap_operand_index(words, operand_owner, scan_idx); operand_idx >= 0 {
						expandable_insert_at = operand_idx + 1
					} else {
						expandable_insert_at = len(words)
					}
				}
			}
			break
		}
	}
	for i := scan_from + 1; i < insert_at; i += 1 {
		if is_operand[i] {
			continue
		}
		// A redirection glued to the option word
		// (`ssh -oBatchMode=no>& 1`) is not part of the
		// setting: judge the prefix and reattach the raw
		// redirection spelling to the replacement, or its
		// target becomes SSH's destination.
		option_raw, redirection := tap_shell_split_glued_redirection(words[i])
		word := tap_shell_decode(option_raw)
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
					if operand_idx := tap_operand_index(words, operand_owner, i); operand_idx >= 0 {
						operand_raw, operand_redirection := tap_shell_split_glued_redirection(words[operand_idx])
						if tap_is_batch_mode_assignment(tap_shell_decode(operand_raw)) {
							words[operand_idx] = strings.concatenate({"BatchMode=yes", operand_redirection}, context.temp_allocator)
							found = true
							found_at = i
						}
					}
				} else if tap_is_batch_mode_assignment(tap_shell_decode(rest)) {
					words[i] = strings.concatenate({
						tap_shell_quote(strings.concatenate({word[:j + 1], "BatchMode=yes"}, context.temp_allocator)),
						redirection,
					}, context.temp_allocator)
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
	if !embedded_batch_yes && !split_batch_yes && expandable_at >= 0 && !(found && found_at <= expandable_at) {
		// The expansion may introduce BatchMode=no ahead of any
		// explicit setting; the enforced value must come first.
		inject_at(&words, expandable_insert_at, "-o", "BatchMode=yes")
	} else if !found && !embedded_batch_yes && !split_batch_yes {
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
	if result, handled := tap_ssh_transform_after_heredoc(
		command, []string{"plink", "plink.exe", "putty", "putty.exe"},
		tap_ssh_ensure_batch_flag); handled {
		return result
	}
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
	program_idx = tap_ssh_resolve_wrapper_command(words[:], program_idx)
	scan_idx, needs_placeholder, _, script_idx := tap_shell_c_boundary(words, program_idx)
	if script_idx < 0 {
		boundary_found := false
		if invocation := tap_ssh_invocation_index(words[:], []string{"plink", "plink.exe", "putty", "putty.exe"}); invocation >= 0 {
			program_idx = invocation
			scan_idx = invocation
			boundary_found = true
		} else if wrapped := tap_ssh_wrapped_invocation_index(words[:], []string{"plink", "plink.exe", "putty", "putty.exe"}); wrapped >= 0 {
			// Unsupported wrapper (`timeout -- "$T" plink`):
			// scan from plink, or -batch lands on the wrapper
			// (at its `--`) instead of on plink.
			program_idx = wrapped
			scan_idx = wrapped
			boundary_found = true
		} else if wrapper_program, wrapper_boundary, wrapper_placeholder, wrapper_script, wrapper_found := tap_shell_c_wrapper_after_setup(words); wrapper_found {
			// Shell wrapper after setup, as in
			// tap_ssh_ensure_batch_mode: -batch belongs in the
			// forwarded arguments, not on the setup command.
			program_idx = wrapper_program
			scan_idx = wrapper_boundary
			needs_placeholder = wrapper_placeholder
			script_idx = wrapper_script
			boundary_found = true
		}
		if !boundary_found {
			// As in tap_ssh_ensure_batch_mode: -batch belongs
			// inside a flock/runuser command string.
			if handled, _ := tap_ssh_rewrite_wrapper_command_string(&words, true); handled {
				return strings.join(words[:], " ", context.temp_allocator)
			}
		}
	} else {
		// A flock/runuser command string inside the shell -c
		// script: -batch forwarded after the $0 placeholder
		// would land on flock/runuser, so rewrite inside the
		// string instead. A plain plink script stays
		// unhandled and keeps the outer append below.
		raw_script := words[script_idx]
		script, raw_starts, raw_ends, raw_ctx := tap_shell_decode_mapped(raw_script)
		if new_raw, handled := tap_plink_rewrite_embedded_batch_flag_mapped(
			raw_script, script, raw_starts, raw_ends, raw_ctx, false); handled {
			words[script_idx] = new_raw
			return strings.join(words[:], " ", context.temp_allocator)
		}
	}
	if script_idx < 0 {
		tap_ssh_expose_split_pending_option(&words, scan_idx, true)
	}
	// As in tap_ssh_ensure_batch_mode: a $0-forwarding script
	// passes the placeholder word to plink, so scan from the
	// script word to keep its options and operands together.
	scan_from := scan_idx
	if script_idx >= 0 && scan_idx > script_idx &&
	   tap_shell_script_forwards_zero(words[script_idx]) {
		scan_from = script_idx
	}
	insert_at, is_operand, _ := tap_ssh_scan(words, true, scan_from)
	for i in scan_from + 1 ..< insert_at {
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
// preserves meaning for the option rewriting above. An unquoted
// # at the start of a word comments out the rest of the line
// (`ssh # comment`): the comment is dropped and tokenization
// resumes at the newline separator, so appended options land
// before the comment instead of inside it, where SSH would
// never see them. A quoted, escaped, or embedded # (`host#tag`,
// `'#tag'`) is argument content and stays.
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
		if command[i] == '#' {
			for i < len(command) && command[i] != '\n' {
				i += 1
			}
			continue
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
			if quote != '\'' && quote != '$' {
				if end := tap_shell_skip_substitution(command, i); end > i {
					i = end
					continue
				}
			}
			if quote == '$' {
				// ANSI-C $'...': backslash escapes the next
				// byte (so \' does not close the span).
				if c == '\\' && i + 1 < len(command) {
					i += 1
				} else if c == '\'' {
					quote = 0
				}
			} else if quote == '\'' {
				if c == '\'' {
					quote = 0
				}
			} else if quote == '"' {
				if c == '\\' && i + 1 < len(command) {
					i += 1
				} else if c == '"' {
					quote = 0
				}
			} else if c == '$' && i + 1 < len(command) && command[i + 1] == '\'' {
				quote = '$'
				i += 1 // consume the opening quote too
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
		if c == '$' && i + 1 < len(word) && word[i + 1] == '\'' {
			// ANSI-C quoting: $'-i' decodes as -i, so the
			// option scan recognizes the consuming option
			// instead of inserting between it and its operand.
			// Escapes decode through the same decoder heredoc
			// delimiters use.
			i += 2
			for i < len(word) && word[i] != '\'' {
				if word[i] == '\\' && i + 1 < len(word) {
					i = tap_shell_write_ansi_c_escape(&builder, word, i)
				} else {
					strings.write_byte(&builder, word[i])
					i += 1
				}
			}
			i += 1 // closing quote, or past the end if unterminated
			continue
		}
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
		if c == '$' && i + 1 < len(word) && word[i + 1] == '\'' {
			// ANSI-C span: bytes carry the single-quote context,
			// so in-place edits land inside the quotes as for a
			// plain single-quoted span.
			i += 2
			for i < len(word) && word[i] != '\'' {
				if word[i] == '\\' && i + 1 < len(word) {
					builder := strings.builder_make(context.temp_allocator)
					escape_end := tap_shell_write_ansi_c_escape(&builder, word, i)
					for b in transmute([]u8)strings.to_string(builder) {
						push(&bytes, &start_list, &end_list, &ctx_list, b, i, escape_end, '\'')
					}
					i = escape_end
				} else {
					push(&bytes, &start_list, &end_list, &ctx_list, word[i], i, i + 1, '\'')
					i += 1
				}
			}
			i += 1 // closing quote, or past the end if unterminated
			continue
		}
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

// tap_shell_builtin_name reports whether s is a bare name (no
// slash, so PATH lookup) that a POSIX/bash shell would resolve
// to a builtin rather than an external program in command
// position, quoted or not.
@(private)
tap_shell_builtin_name :: proc(s: string) -> bool {
	if len(s) == 0 || strings.contains(s, "/") {
		return false
	}
	builtins := []string{
		".", ":", "alias", "bg", "bind", "break", "builtin",
		"caller", "cd", "command", "compgen", "complete",
		"compopt", "continue", "declare", "dirs", "disown",
		"echo", "enable", "eval", "exec", "exit", "export",
		"false", "fc", "fg", "getopts", "hash", "help",
		"history", "jobs", "kill", "let", "local", "logout",
		"mapfile", "popd", "printf", "pushd", "pwd", "read",
		"readarray", "readonly", "return", "set", "shift",
		"shopt", "source", "suspend", "test", "times", "trap",
		"true", "type", "typeset", "ulimit", "umask", "unalias",
		"unset", "wait", "[",
	}
	for builtin in builtins {
		if s == builtin {
			return true
		}
	}
	return false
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
	// A shell keyword in command position is syntax, not a
	// program name: GIT_SSH=if must quote to 'if' or the shell
	// parses core.sshCommand=if -o ... as a conditional.
	keywords := []string{
		"if", "then", "else", "elif", "fi", "case", "esac",
		"for", "while", "until", "do", "done", "in", "!",
		"{", "}", "time", "function", "select", "[[", "]]",
	}
	is_keyword := false
	for keyword in keywords {
		if s == keyword {
			is_keyword = true
			break
		}
	}
	plain := len(s) > 0 && !tap_shell_assignment_shaped(s) && !is_keyword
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
