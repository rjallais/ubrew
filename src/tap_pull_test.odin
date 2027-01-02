// Tap-pull supervisor tests (core:nbio backend).
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true -define:ODIN_TEST_THREADS=1

package main

import "core:c"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "platform"

@(private)
test_pid_running :: proc(pid: int) -> bool {
	if pid <= 0 {
		return false
	}
	if posix.kill(posix.pid_t(pid), .NONE) != .OK {
		return false
	}
	when ODIN_OS == .Linux {
		stat_path := fmt.tprintf("/proc/%d/stat", pid)
		data, err := os.read_entire_file(stat_path, context.allocator)
		if err != nil {
			return false
		}
		defer delete(data, context.allocator)
		text := string(data)
		if idx := strings.last_index(text, ")"); idx >= 0 && idx + 2 < len(text) {
			if text[idx + 2] == 'Z' {
				return false // zombie: terminated, awaiting reap by its parent
			}
		}
	}
	return true
}

@(test)
test_kill_orphaned_process_group_terminates_descendant :: proc(t: ^testing.T) {
	tmp_file, ferr := os.create_temp_file("", "ubrew_pg_*.pid")
	if ferr != nil {
		testing.fail_now(t, "create_temp_file failed")
	}
	pid_file := strings.clone(os.name(tmp_file), context.allocator)
	defer delete(pid_file)
	_ = os.close(tmp_file)
	_ = os.remove(pid_file)
	defer os.remove(pid_file)

	script := `sleep 30 & echo $! > "$1"; wait`
	pid, fork_ok := platform.exec_cmd_async("sh", []string{"sh", "-c", script, "sh", pid_file})
	testing.expect(t, fork_ok, "fork of sh must succeed")
	if !fork_ok do return

	desc_pid := 0
	for _ in 0 ..< 2000 {
		if data, rerr := os.read_entire_file(pid_file, context.allocator); rerr == nil && len(data) > 0 {
			trimmed := strings.trim_space(string(data))
			if parsed, ok := strconv.parse_int(trimmed); ok && parsed > 0 {
				desc_pid = int(parsed)
				delete(data, context.allocator)
				break
			}
			delete(data, context.allocator)
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expectf(t, desc_pid > 0, "descendant pid should be recorded, got %d", desc_pid)
	if desc_pid <= 0 {
		platform.kill_live_process_group(pid, .SIGKILL)
		for _ in 0 ..< 1000 {
			if done, _ := platform.try_reap_pid(pid); done do break
			time.sleep(1 * time.Millisecond)
		}
		return
	}

	// Kill only the direct child and reap it. The background descendant must
	// remain alive, proving a direct-child kill alone is insufficient.
	_ = posix.kill(pid, .SIGKILL)
	reaped := false
	for _ in 0 ..< 1000 {
		if done, _ := platform.try_reap_pid(pid); done {
			reaped = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, reaped, "direct child must be reaped")
	time.sleep(20 * time.Millisecond)
	testing.expect(t, test_pid_running(desc_pid), "descendant must survive direct-child kill")

	testing.expect(t, platform.kill_orphaned_process_group(pid, .SIGKILL), "orphaned group kill should report success")
	terminated := false
	for _ in 0 ..< 2000 {
		if !test_pid_running(desc_pid) {
			terminated = true
			break
		}
		time.sleep(1 * time.Millisecond)
	}
	if !terminated {
		_ = posix.kill(posix.pid_t(desc_pid), .SIGKILL)
	}
	testing.expect(t, terminated, "process-group kill must terminate descendant")
}

@(test)
test_pull_supervisor_slot_limits :: proc(t: ^testing.T) {
	sup := PullSupervisor{max_concurrency = 2}
	for &slot in sup.slots {
		slot.job = -1
	}

	testing.expect_value(t, pull_free_slot(&sup), 0)
	sup.slots[0].active = true
	testing.expect_value(t, pull_free_slot(&sup), 1)
	sup.slots[1].active = true
	testing.expect_value(t, pull_free_slot(&sup), -1)

	sup.slots[0].active = false
	testing.expect_value(t, pull_free_slot(&sup), 0)
}

@(test)
test_try_reap_pid_success :: proc(t: ^testing.T) {
	pid, fork_ok := platform.exec_cmd_async("true", []string{"true"})
	testing.expect(t, fork_ok, "fork of `true` must succeed")
	if !fork_ok do return

	done := false
	ok := false
	for _ in 0 ..< 1000 {
		done, ok = platform.try_reap_pid(pid)
		if done do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, done, "`true` must be reaped")
	testing.expect(t, ok, "`true` must report ok")
}

@(test)
test_try_reap_pid_failure :: proc(t: ^testing.T) {
	pid, fork_ok := platform.exec_cmd_async("false", []string{"false"})
	testing.expect(t, fork_ok, "fork of `false` must succeed")
	if !fork_ok do return

	done := false
	ok := true
	for _ in 0 ..< 1000 {
		done, ok = platform.try_reap_pid(pid)
		if done do break
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, done, "`false` must be reaped")
	testing.expect(t, !ok, "`false` must report !ok")
}

@(test)
test_run_tap_pulls_empty_no_boot :: proc(t: ^testing.T) {
	jobs := make([]Pull_Job, 0, context.allocator)
	defer delete(jobs)
	results, _ := run_tap_pulls_tina(jobs, 16, context.allocator)
	defer delete(results)
	testing.expect_value(t, len(results), 0)
}

@(test)
test_kill_orphaned_process_group_never_signals_numeric_pid :: proc(t: ^testing.T) {
	// Fork a sleeper WITHOUT its own process group (plain fork, unlike
	// exec_cmd_async): no group is named by its PID, so the orphaned-group
	// cleanup must report false and leave the process alive. The old
	// killpg-then-kill fallback would SIGKILL it via the numeric PID, which
	// is exactly the reused-PID hazard after a leader is reaped.
	pid := posix.fork()
	testing.expect(t, pid >= 0, "fork must succeed")
	if pid < 0 do return
	if pid == 0 {
		argv := []cstring{"sleep", "30", nil}
		posix.execvp("sleep", &argv[0])
		posix._exit(1)
	}
	defer {
		_ = posix.kill(pid, .SIGKILL)
		status: c.int
		posix.waitpid(pid, &status, nil)
	}
	// Give exec a moment; the child is in our process group either way.
	time.sleep(20 * time.Millisecond)
	testing.expect(t, !platform.kill_orphaned_process_group(pid, .SIGKILL), "no group named by pid: must not signal")
	testing.expect(t, test_pid_running(int(pid)), "sleeper must survive orphaned-group cleanup")
}

@(test)
test_tap_pull_argv_non_interactive :: proc(t: ^testing.T) {
	// Isolate GIT_SSH_COMMAND: when it is set in the ambient
	// environment the ssh override rides the child environment
	// instead of argv, so the argv is two entries shorter and any
	// fixed-index assertion reads out of bounds. Both shapes are
	// pinned here explicitly, checking the pull suffix by position
	// from the end rather than a fixed index.
	saved, had_saved := os.lookup_env_alloc("GIT_SSH_COMMAND", context.allocator)
	defer {
		if had_saved {
			_ = os.set_env("GIT_SSH_COMMAND", saved)
			delete(saved, context.allocator)
		} else {
			_ = os.unset_env("GIT_SSH_COMMAND")
		}
	}
	// Isolate GIT_SSH_VARIANT too: an inherited simple/plink variant
	// changes the transformation (no -o options / -batch), so the
	// OpenSSH BatchMode assertions below must pin the ssh variant.
	saved_variant, had_saved_variant := os.lookup_env_alloc("GIT_SSH_VARIANT", context.allocator)
	defer {
		if had_saved_variant {
			_ = os.set_env("GIT_SSH_VARIANT", saved_variant)
			delete(saved_variant, context.allocator)
		} else {
			_ = os.unset_env("GIT_SSH_VARIANT")
		}
	}
	_ = os.set_env("GIT_SSH_VARIANT", "ssh")
	// The dest must be a readable repository: git config against a
	// missing/non-repo dest exits 128, which the config readers now
	// reject as fatal instead of reading as an absent key. A bare
	// .git/config is enough for `git config --get` (exit 1, absent).
	tmp_dir := os.get_env("TMPDIR", context.temp_allocator)
	if tmp_dir == "" {
		tmp_dir = "/tmp"
	}
	tap_dest := fmt.tprintf("%s/ubrew-tapargv-%d", tmp_dir, os.get_pid())
	_ = os.remove_all(tap_dest)
	defer os.remove_all(tap_dest)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", tap_dest), os.perm(0o755))
	_ = os.write_entire_file_from_string(fmt.tprintf("%s/.git/config", tap_dest), "")
	check_suffix :: proc(t: ^testing.T, argv: []string, tap_dest: string) {
		testing.expect(t, len(argv) >= 5, "pull argv must carry the pull suffix")
		if len(argv) < 5 do return
		suffix := argv[len(argv) - 5:]
		testing.expect_value(t, suffix[0], "-C")
		testing.expect_value(t, suffix[1], tap_dest)
		testing.expect_value(t, suffix[2], "pull")
		testing.expect_value(t, suffix[3], "--ff-only")
		testing.expect_value(t, suffix[4], "--quiet")
	}

	_ = os.unset_env("GIT_SSH_COMMAND")
	argv, env_overrides := tap_pull_argv(tap_dest)
	testing.expect_value(t, argv[0], "git")
	check_suffix(t, argv, tap_dest)
	// ssh must fail fast instead of prompting on /dev/tty: supervised
	// children are in a background process group and would SIGTTIN-stop.
	// The argv carries a core.sshCommand override; its exact value
	// depends on ambient Git config, so BatchMode behaviour is pinned
	// by the pure tap_ssh_command_resolved cases below instead.
	found := false
	for i in 0 ..< len(argv) - 1 {
		if argv[i] == "-c" && strings.has_prefix(argv[i + 1], "core.sshCommand=") {
			found = true
		}
	}
	testing.expect(t, found, "pull argv must set core.sshCommand")
	testing.expect_value(t, len(env_overrides), 0)

	// With GIT_SSH_COMMAND set, the transformed command rides the
	// child environment (it outranks core.sshCommand in Git) and no
	// core override is added to argv.
	_ = os.set_env("GIT_SSH_COMMAND", "ssh -o BatchMode=no")
	argv, env_overrides = tap_pull_argv(tap_dest)
	testing.expect_value(t, argv[0], "git")
	check_suffix(t, argv, tap_dest)
	for i in 0 ..< len(argv) - 1 {
		testing.expect(t, !strings.has_prefix(argv[i], "core.sshCommand="), "env-command pull must not add a core override")
	}
	testing.expect_value(t, len(env_overrides), 1)
	if len(env_overrides) == 1 {
		testing.expect_value(t, env_overrides[0], "GIT_SSH_COMMAND=ssh -o BatchMode=yes")
	}
}

@(test)
test_tap_ssh_command_resolved :: proc(t: ^testing.T) {
	// Nothing configured: plain ssh with BatchMode.
	testing.expect_value(t, tap_ssh_command_resolved("", "", ""), "core.sshCommand=ssh -o BatchMode=yes")
	// Nothing configured but an explicit variant: the default ssh
	// command still goes through variant dispatch, so a simple
	// wrapper selected from PATH gets no -o options, while plink
	// gets its -batch flag.
	testing.expect_value(t, tap_ssh_command_resolved("", "", "simple"), "core.sshCommand=ssh")
	testing.expect_value(t, tap_ssh_command_resolved("", "", "plink"), "core.sshCommand=ssh -batch")
	testing.expect_value(t, tap_ssh_command_resolved("", "", "ssh"), "core.sshCommand=ssh -o BatchMode=yes")
	// GIT_SSH naming a shell builtin: quoting does not bypass
	// builtins, so external lookup is forced through env or the
	// shell's command builtin would swallow the inserted -o.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "command", "ssh"),
		"core.sshCommand=env command -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "echo", "ssh"),
		"core.sshCommand=env echo -o BatchMode=yes",
	)
	// A path is never a builtin, even with a builtin basename.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/usr/bin/command", "ssh"),
		"core.sshCommand=/usr/bin/command -o BatchMode=yes",
	)
	// Configured core.sshCommand is preserved with BatchMode appended.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i ~/.ssh/id_tap", "", ""),
		"core.sshCommand=ssh -i ~/.ssh/id_tap -o BatchMode=yes",
	)
	// An explicit BatchMode=no is rewritten, not preserved or appended
	// after: OpenSSH uses the first obtained value, so appending
	// BatchMode=yes would leave the pull interactive.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o BatchMode=no", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -obatchmode=no -i ~/.ssh/id_tap", "", ""),
		"core.sshCommand=ssh -oBatchMode=yes -i ~/.ssh/id_tap",
	)
	// The "-o=BatchMode=no" attached form is also an assignment:
	// missing it and appending BatchMode=yes would leave the first
	// (interactive) value in force.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o=BatchMode=no -i ~/.ssh/id_tap", "", ""),
		"core.sshCommand=ssh -oBatchMode=yes -i ~/.ssh/id_tap",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -vo=BatchMode=no", "", ""),
		"core.sshCommand=ssh -voBatchMode=yes",
	)
	// Whitespace-separated BatchMode is also an assignment OpenSSH
	// honors; leaving it would keep the pull interactive.
	// Leading whitespace in the -o operand is trimmed by OpenSSH.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o ' BatchMode=no'", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o 'BatchMode no'", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes",
	)
	// "BatchMode" inside an identity filename is not a setting.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i /tmp/BatchMode-key", "", ""),
		"core.sshCommand=ssh -i /tmp/BatchMode-key -o BatchMode=yes",
	)
	// GIT_SSH is preserved when core.sshCommand is unset, instead of
	// being masked by plain ssh; core.sshCommand still wins over it.
	// An unknown wrapper under auto detection is left untouched: Git
	// probes it with -G during the pull and selects simple when the
	// probe fails, so appending -o BatchMode here would break simple
	// wrappers. An explicit ssh variant opts the wrapper into it.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/wrappers/tap-ssh", ""),
		"core.sshCommand=/opt/wrappers/tap-ssh",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/wrappers/tap-ssh", "auto"),
		"core.sshCommand=/opt/wrappers/tap-ssh",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/wrappers/tap-ssh", "ssh"),
		"core.sshCommand=/opt/wrappers/tap-ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i ~/.ssh/id_tap", "/opt/wrappers/tap-ssh", ""),
		"core.sshCommand=ssh -i ~/.ssh/id_tap -o BatchMode=yes",
	)
	// An assignment-shaped GIT_SSH program name must be quoted, or
	// the shell reads core.sshCommand=NAME=value as an assignment
	// and never runs the program. A path containing '=' is not
	// assignment-shaped and stays plain.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "NAME=value", "simple"),
		"core.sshCommand='NAME=value'",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/NAME=value", "simple"),
		"core.sshCommand=/opt/NAME=value",
	)
	// A shell-keyword GIT_SSH program name must be quoted, or
	// the shell parses it as syntax instead of running it.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "if", "ssh"),
		"core.sshCommand='if' -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "while", "simple"),
		"core.sshCommand='while'",
	)
	// git config exit codes: 0 present, 1 absent, anything else
	// (128 malformed config, -1 unknown) is a failed read.
	testing.expect(t, tap_git_config_exit_ok(0), "present key ok")
	testing.expect(t, tap_git_config_exit_ok(1), "absent key ok")
	testing.expect(t, !tap_git_config_exit_ok(128), "fatal config error rejected")
	testing.expect(t, !tap_git_config_exit_ok(-1), "unknown exit rejected")
	// A GIT_SSH path with spaces is shell-quoted.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/my wrappers/tap-ssh", ""),
		"core.sshCommand='/opt/my wrappers/tap-ssh'",
	)
	// Known OpenSSH program names still get BatchMode under auto.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("/usr/bin/ssh -i ~/.ssh/id_tap", "", ""),
		"core.sshCommand=/usr/bin/ssh -i ~/.ssh/id_tap -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh.exe -i ~/.ssh/id_tap", "", "auto"),
		"core.sshCommand=ssh.exe -i ~/.ssh/id_tap -o BatchMode=yes",
	)
	// Variant-aware options: simple wrappers accept only host + remote
	// command and must not receive -o; plink/putty get -batch;
	// tortoiseplink is left alone (Git appends -batch itself).
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/wrappers/tap-ssh", "simple"),
		"core.sshCommand=/opt/wrappers/tap-ssh",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("plink -i key.ppk", "", ""),
		"core.sshCommand=plink -i key.ppk -batch",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("plink -batch -i key.ppk", "", "plink"),
		"core.sshCommand=plink -batch -i key.ppk",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("tortoiseplink -i key.ppk", "", ""),
		"core.sshCommand=tortoiseplink -i key.ppk",
	)
	// Exact Git-recognized basenames only (optional .exe): wrappers
	// merely containing plink/putty/tortoiseplink are unknown programs
	// under auto detection and keep their argument contract exactly.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("plink.exe -i key.ppk", "", ""),
		"core.sshCommand=plink.exe -i key.ppk -batch",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("putty.exe -i key.ppk", "", ""),
		"core.sshCommand=putty.exe -i key.ppk -batch",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("myplinkwrapper -i key.ppk", "", ""),
		"core.sshCommand=myplinkwrapper -i key.ppk",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("/opt/wrappers/putty-ssh", "", ""),
		"core.sshCommand=/opt/wrappers/putty-ssh",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("my-tortoiseplink-helper", "", ""),
		"core.sshCommand=my-tortoiseplink-helper",
	)
	// An explicit variant overrides basename detection.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i ~/.ssh/id_tap", "", "simple"),
		"core.sshCommand=ssh -i ~/.ssh/id_tap",
	)
	// A bare "--" terminator: options must be inserted before it, or
	// OpenSSH/plink treats them as the destination Git appends after.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh --", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes --",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("plink --", "", ""),
		"core.sshCommand=plink -batch --",
	)
	// A shell -c wrapper's "--" is its $0 placeholder, not SSH's
	// terminator: options inserted before it would become $0/$1 and
	// corrupt the arguments the wrapper forwards via "$@". They go
	// after the placeholder, into SSH's own argument list.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec "$REVIEW_SSH" "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	// Behind a known wrapper the shell boundary still applies:
	// inserting before the placeholder made the shell consume
	// -o as $0 and forwarded BatchMode=yes/-- to the transport.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' --`, "", "ssh"),
		`core.sshCommand=timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sudo -u root timeout 10 sh -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sudo -u root timeout 10 sh -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`timeout 10 env FOO=bar sh -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=timeout 10 env FOO=bar sh -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`timeout 10 sh -c 'exec plink "$@"' --`, "", "plink"),
		`core.sshCommand=timeout 10 sh -c 'exec plink "$@"' -- -batch`,
	)
	// A named $0 placeholder works the same, and an existing
	// forwarded BatchMode=no is rewritten in place.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash -ec 'exec ssh "$@"' wrapper -o BatchMode=no`, "", "ssh"),
		`core.sshCommand=bash -ec 'exec ssh "$@"' wrapper -o BatchMode=yes`,
	)
	// An embedded BatchMode=no inside the wrapper script precedes
	// the forwarded arguments and OpenSSH keeps the first value, so
	// it is rewritten inside the script; the $0 boundary is intact
	// and no outer option is appended after it.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh -o BatchMode=no "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh -o BatchMode=yes "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh -oBatchMode=no "$@"' wrapper`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh -oBatchMode=yes "$@"' wrapper`,
	)
	// Split-body replacement crossing the operand's own quote
	// boundary inside the script: both quoting layers apply,
	// so the operand's closing double quote is preserved and
	// the script stays terminated.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec env -S "ssh -oBatchMode="no "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec env -S "ssh -oBatchMode=yes" "$@"' --`,
	)
	// An embedded expandable word could introduce BatchMode=no
	// ahead of the forwarded arguments: enforce inside the script,
	// before the expansion.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh $SSH_OPTS "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh -o BatchMode=yes $SSH_OPTS "$@"' --`,
	)
	// A nested shell -c wrapper is not SSH: scanning it with
	// SSH's grammar inserted -o before the inner -c, which the
	// inner shell rejects. The enforced option rides in the
	// arguments forwarded after the nested placeholder.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec sh -c "$SSH_SCRIPT" -- "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec sh -c "$SSH_SCRIPT" -- -o BatchMode=yes "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec sh -c "$SSH_SCRIPT" -- "$@"' --`, "", "plink"),
		`core.sshCommand=sh -c 'exec sh -c "$SSH_SCRIPT" -- -batch "$@"' --`,
	)
	// The script word's own quoting decides which expansions the
	// outer shell performs: in a double-quoted script $KEY expands
	// in the outer shell (before env's KEY=/inner applies to the
	// inner shell) while \$@ is left for the inner shell. The
	// BatchMode rewrite must edit the raw word in place; decoding
	// and single-quoting the replacement would move $KEY's
	// expansion inside, selecting the wrong identity.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`env KEY=/inner sh -c "exec ssh -o BatchMode=no -i \"$KEY\" \"\$@\"" --`, "", "ssh"),
		`core.sshCommand=env KEY=/inner sh -c "exec ssh -o BatchMode=yes -i \"$KEY\" \"\$@\"" --`,
	)
	// Same for an enforced option inserted ahead of an expandable
	// word in a double-quoted script: $SSH_OPTS stays an outer
	// expansion, and the insertion lands inside the same quotes.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c "exec ssh $SSH_OPTS \"\$@\"" --`, "", "ssh"),
		`core.sshCommand=sh -c "exec ssh -o BatchMode=yes $SSH_OPTS \"\$@\"" --`,
	)
	// Mixed quoting segments keep their boundaries: only the
	// BatchMode value changes, $KEY stays double-quoted for the
	// outer shell.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh -o BatchMode=no -i '"$KEY"' "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh -o BatchMode=yes -i '"$KEY"' "$@"' --`,
	)
	// An unquoted script word (escaped spaces) gets the inserted
	// option as a single-quoted segment concatenated into the same
	// outer word, so $SSH_OPTS keeps its unquoted outer expansion
	// and the script stays one argument.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c exec\ ssh\ $SSH_OPTS\ "$@" --`, "", "ssh"),
		`core.sshCommand=sh -c exec\ ssh\ '-o BatchMode=yes '$SSH_OPTS\ "$@" --`,
	)
	// -ce is the same flag cluster with the script in the next
	// word, not -c with an attached script "e": options must land
	// after the $0 placeholder or the shell forwards them as
	// SSH's first arguments. Both transports share the boundary.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -ce 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -ce 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -ce 'exec plink "$@"' --`, "", "plink"),
		`core.sshCommand=sh -ce 'exec plink "$@"' -- -batch`,
	)
	// -o inside the cluster consumes its option-name word before
	// the script, in either letter order; a separate flag word
	// after -c likewise precedes the script.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -co errexit 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -co errexit 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -oc errexit 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -oc errexit 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c -e 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c -e 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// Long shell options with a separate operand word: the operand
	// must be consumed before locating the -c script, or it is
	// mistaken for a script file, the wrapper is rejected, and the
	// inserted options land after the script as $0.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash --rcfile /dev/null -c 'exec "$REVIEW_SSH" "$@"' --`, "", "ssh"),
		`core.sshCommand=bash --rcfile /dev/null -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash --init-file /dev/null -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=bash --init-file /dev/null -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// The --option=value form is already a single word.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash --init-file=/dev/null -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=bash --init-file=/dev/null -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// Flag-only long options consume no operand: the script still
	// follows -c and the $0 placeholder still bounds the insert.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash --login --noprofile -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=bash --login --noprofile -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// bash -O takes a shopt-name operand word, like -o.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash -O extglob -c 'exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=bash -O extglob -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// A whitespace-only command has no program word: preserve it
	// verbatim for Git to reject instead of indexing an empty
	// token list, for both OpenSSH and plink/putty variants.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("   ", "", "ssh"),
		"core.sshCommand=   ",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("\t ", "", "plink"),
		"core.sshCommand=\t ",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(" ", "", "putty"),
		"core.sshCommand= ",
	)
	// No $0 word yet: a placeholder must be injected ahead of the
	// options or -o itself would become $0.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"'`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// A wrapper forwarding $0 needs no placeholder: the inserted -o
	// becomes $0 and reaches SSH first, while an injected `--` would
	// be forwarded ahead of the options and break the pull. Same for
	// ${0} and for the plink -batch transport.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$0" "$@"'`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$0" "$@"' -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "${0}" "$@"'`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "${0}" "$@"' -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec plink "$0" "$@"'`, "", "plink"),
		`core.sshCommand=sh -c 'exec plink "$0" "$@"' -batch`,
	)
	// A $0-forwarding script passes the placeholder word to SSH
	// as its first argument, so an option there keeps its
	// operand: scanning after -i inserted the enforced options
	// between -i and "$KEY", which SSH read as the identity
	// filename. The enforced options go before -i instead.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$0" "$@"' -i "$KEY"`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$0" "$@"' -o BatchMode=yes -i "$KEY"`,
	)
	// A BatchMode=no in the $0 position is rewritten in place.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$0" "$@"' -o BatchMode=no`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$0" "$@"' -o BatchMode=yes`,
	)
	// A $0 the script only prints is not forwarded: the existing
	// placeholder keeps its position and the options go after it.
	// Treating any $0 reference as forwarding inserted -o as $0
	// and forwarded BatchMode=yes as SSH's destination.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'printf "%s\n" "$0" >&2; exec ssh "$@"' --`, "", "ssh"),
		`core.sshCommand=sh -c 'printf "%s\n" "$0" >&2; exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'printf "%s\n" "$0" >&2; exec ssh "$@"'`, "", "ssh"),
		`core.sshCommand=sh -c 'printf "%s\n" "$0" >&2; exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'printf "%s\n" "$0" >&2; exec plink "$@"' --`, "", "plink"),
		`core.sshCommand=sh -c 'printf "%s\n" "$0" >&2; exec plink "$@"' -- -batch`,
	)
	// A positional operand inside the script (`-i "$1"`) does not
	// start destination forwarding: BatchMode is enforced inside
	// the script, before -i, without touching wrapper arguments.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`bash -c 'exec ssh -i "$1" "${@:2}"' wrapper "$KEY"`, "", "ssh"),
		`core.sshCommand=bash -c 'exec ssh -o BatchMode=yes -i "$1" "${@:2}"' wrapper "$KEY"`,
	)
	// An escaped \$0 is literal text, not forwarding: the $@-only
	// placeholder is still required.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "\$0" "$@"'`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "\$0" "$@"' -- -o BatchMode=yes`,
	)
	// Redirections after the script belong to the shell command,
	// not to its positional parameters: the $0 placeholder is the
	// first non-redirection word after them. Mistaking the
	// redirection for $0 would insert the options before the real
	// placeholder and forward them as SSH's destination. Attached
	// and separate-target forms alike, and a forwarded BatchMode=no
	// after the placeholder is still found and rewritten.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' 2>/dev/null --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' 2>/dev/null -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' 2> /dev/null --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' 2> /dev/null -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' >out.log 2>&1 wrapper -o BatchMode=no`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' >out.log 2>&1 wrapper -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c -- 'exec ssh "$@"' 2>/dev/null --`, "", "ssh"),
		`core.sshCommand=sh -c -- 'exec ssh "$@"' 2>/dev/null -- -o BatchMode=yes`,
	)
	// Only redirections after the script: no $0 yet, so a
	// placeholder is injected after the complete redirections —
	// never between a bare operator and its target, which would
	// make the placeholder the redirection's filename.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' 2>/dev/null`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' 2>/dev/null -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' 2> /dev/null`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' 2> /dev/null -- -o BatchMode=yes`,
	)
	// A $0-forwarding script with only redirections after it needs
	// no placeholder: the inserted option becomes $0, after the
	// redirections.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$0" "$@"' 2>/dev/null`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$0" "$@"' 2>/dev/null -o BatchMode=yes`,
	)
	// A quoted redirection lookalike is a literal word: it is the
	// $0 placeholder, and the options go after it with no injected
	// placeholder of their own.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' '2>/dev/null'`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' '2>/dev/null' -o BatchMode=yes`,
	)
	// SSH's own terminator after the placeholder still bounds the
	// insert.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`sh -c 'exec ssh "$@"' -- --`, "", "ssh"),
		`core.sshCommand=sh -c 'exec ssh "$@"' -- -o BatchMode=yes --`,
	)
	// A BatchMode after "--" is not an option and must not suppress
	// the insert (nor be rewritten).
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -- -o BatchMode=no", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes -- -o BatchMode=no",
	)
	// Option operands are not options: -F's operand that looks like a
	// BatchMode setting is a config filename and must not be
	// rewritten or suppress the append; -i's operand "--" is an
	// identity filename, not the terminator.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -F -oBatchMode=no", "", ""),
		"core.sshCommand=ssh -F -oBatchMode=no -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i --", "", ""),
		"core.sshCommand=ssh -i -- -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -F cfg -o BatchMode=no", "", ""),
		"core.sshCommand=ssh -F cfg -o BatchMode=yes",
	)
	// -o behind flag letters in a cluster is still the setting;
	// -O (control command) is not -o, and its operand is untouched.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -vo BatchMode=no", "", ""),
		"core.sshCommand=ssh -vo BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -O BatchMode=no", "", ""),
		"core.sshCommand=ssh -O BatchMode=no -o BatchMode=yes",
	)
	// Attached quoted operands decode before matching: OpenSSH keeps
	// the first BatchMode, so missing -o"BatchMode=no" and appending
	// BatchMode=yes would leave the pull interactive.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -o"BatchMode=no"`, "", ""),
		"core.sshCommand=ssh -oBatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o'BatchMode=no'", "", ""),
		"core.sshCommand=ssh -oBatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -oBatchMode\=no`, "", ""),
		"core.sshCommand=ssh -oBatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -o "BatchMode"="no"`, "", ""),
		"core.sshCommand=ssh -o BatchMode=yes",
	)
	// Quoting inside the option cluster itself: -'o'BatchMode=no decodes
	// to -oBatchMode=no; rewriting must not leave an unmatched quote.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -'o'BatchMode=no", "", ""),
		"core.sshCommand=ssh -oBatchMode=yes",
	)
	// A quoted attached operand that is another option's operand is
	// still skipped, and insertion stays before a real "--".
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -F -o"BatchMode=no" --`, "", ""),
		`core.sshCommand=ssh -F -o"BatchMode=no" -o BatchMode=yes --`,
	)
	// Shell expansions are opaque: $UBREW_SSH_OPTIONS could expand to
	// '-o BatchMode=no', and OpenSSH keeps the first value, so the
	// enforced option must precede the expandable word.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh $UBREW_SSH_OPTIONS", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes $UBREW_SSH_OPTIONS",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i key \"$UBREW_SSH_OPTIONS\"", "", ""),
		"core.sshCommand=ssh -i key -o BatchMode=yes \"$UBREW_SSH_OPTIONS\"",
	)
	// An explicit setting after the expansion is rewritten too, but
	// only the inserted value is guaranteed to come first.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh $UBREW_SSH_OPTIONS -o BatchMode=no", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes $UBREW_SSH_OPTIONS -o BatchMode=yes",
	)
	// An explicit setting before the expansion already wins once
	// rewritten; no duplicate is inserted.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -o BatchMode=no $UBREW_SSH_OPTIONS", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes $UBREW_SSH_OPTIONS",
	)
	// An expandable operand keeps its option: insertion goes before
	// the consuming option word, not between it and its operand.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i $UBREW_SSH_KEY", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes -i $UBREW_SSH_KEY",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -v -i${UBREW_SSH_KEY}", "", ""),
		"core.sshCommand=ssh -v -o BatchMode=yes -i${UBREW_SSH_KEY}",
	)
	// Single-quoted and escaped dollars are literal, not expansions.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh -i '$UBREW_SSH_KEY'", "", ""),
		"core.sshCommand=ssh -i '$UBREW_SSH_KEY' -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -i \$UBREW_SSH_KEY`, "", ""),
		`core.sshCommand=ssh -i \$UBREW_SSH_KEY -o BatchMode=yes`,
	)
	// Command substitutions are opaque spans: the BatchMode text
	// inside is the substituted command's argument, not an ssh
	// option. Splitting inside $() let the rewrite replace the
	// closing fragment and drop the ')', breaking the command;
	// the enforced option is inserted before the substitution
	// with its contents and delimiter intact.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh $(printf '%s' '-oBatchMode=no')", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes $(printf '%s' '-oBatchMode=no')",
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh "$(printf '%s' '-oBatchMode=no')"`, "", ""),
		`core.sshCommand=ssh -o BatchMode=yes "$(printf '%s' '-oBatchMode=no')"`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh `printf '%s' '-oBatchMode=no'`", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes `printf '%s' '-oBatchMode=no'`",
	)
	// An explicit setting after the substitution is still
	// rewritten; the inserted value comes first either way.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("ssh $(printf '%s' '-oBatchMode=no') -o BatchMode=no", "", ""),
		"core.sshCommand=ssh -o BatchMode=yes $(printf '%s' '-oBatchMode=no') -o BatchMode=yes",
	)
	// plink: -pw's operand "-batch" is a password, not the flag.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("plink -pw -batch", "", ""),
		"core.sshCommand=plink -pw -batch -batch",
	)
}

@(test)
test_tap_ssh_config_argv_reads_target_tap :: proc(t: ^testing.T) {
	// core.sshCommand must be read in the target tap's context (-C
	// dest), not ubrew's current directory, or tap-local and
	// includeIf.gitdir settings are masked by the override.
	argv := tap_ssh_config_argv("/tmp/some-tap")
	testing.expect_value(t, argv[0], "git")
	testing.expect_value(t, argv[1], "-C")
	testing.expect_value(t, argv[2], "/tmp/some-tap")
	testing.expect_value(t, argv[3], "config")
	testing.expect_value(t, argv[4], "--get")
	testing.expect_value(t, argv[5], "core.sshCommand")
}

@(test)
test_tap_ssh_whitespace_preserved :: proc(t: ^testing.T) {
	// A GIT_SSH program whose filename ends with a space must reach the
	// shell quoted with that space intact, not trimmed away.
	testing.expect_value(
		t,
		tap_ssh_command_resolved("", "/opt/wrappers/ssh ", "ssh"),
		"core.sshCommand='/opt/wrappers/ssh ' -o BatchMode=yes",
	)
	// An escaped trailing space in core.sshCommand is part of the -F
	// filename; appending options must not eat it.
	testing.expect_value(
		t,
		tap_ssh_command_resolved(`ssh -F /path/config\ `, "", ""),
		`core.sshCommand=ssh -F /path/config\  -o BatchMode=yes`,
	)
}

@(test)
test_tap_ssh_command_transform_env_command :: proc(t: ^testing.T) {
	// GIT_SSH_COMMAND values get the same variant-aware options as
	// core.sshCommand, so the transformed env value is non-interactive
	// even though Git would ignore a core override.
	testing.expect_value(t, tap_ssh_command_transform("ssh -i ~/.ssh/id_tap", ""), "ssh -i ~/.ssh/id_tap -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("ssh -o BatchMode=no", ""), "ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("plink -i key.ppk", ""), "plink -i key.ppk -batch")
	testing.expect_value(t, tap_ssh_command_transform("/opt/wrappers/tap-ssh", "simple"), "/opt/wrappers/tap-ssh")
	// Transparent wrappers around OpenSSH auto-detect as ssh: the
	// interactive BatchMode=no must not survive just because env
	// (or an assignment, command, or exec) fronts the program.
	testing.expect_value(t, tap_ssh_command_transform("env ssh -o BatchMode=no", ""), "env ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("env FOO=bar ssh", ""), "env FOO=bar ssh -o BatchMode=yes")
	// `env --` ends env's options, not its assignments: both
	// assignments stay env's and ssh is the program. Selecting
	// FOO=bar inserted the options before BAR="$VALUE", which
	// env then tried to execute.
	testing.expect_value(t, tap_ssh_command_transform(`env -- FOO=bar BAR="$VALUE" ssh`, "ssh"), `env -- FOO=bar BAR="$VALUE" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("env -- ssh", ""), "env -- ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("env -i -u HOME ssh -oBatchMode=no", ""), "env -i -u HOME ssh -oBatchMode=yes")
	// env diagnostic flags are env's own options, not the
	// transport: selecting env (or -v) inserted -o into env's
	// argument list, which env rejects. Clusters and an
	// expandable executable keep the program position.
	testing.expect_value(t, tap_ssh_command_transform(`env -v "$MY_SSH"`, "ssh"), `env -v "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("env --debug ssh", ""), "env --debug ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("env -iv ssh", ""), "env -iv ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("/usr/bin/env -- ssh --", ""), "/usr/bin/env -- ssh -o BatchMode=yes --")
	testing.expect_value(t, tap_ssh_command_transform("FOO=bar ssh -o BatchMode=no", ""), "FOO=bar ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("command ssh", ""), "command ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("exec ssh -o BatchMode=no", ""), "exec ssh -o BatchMode=yes")
	// A quoted assignment-shaped executable stays the program:
	// decoding 'NAME=value' and judging the decoded word skipped
	// it as a shell assignment and selected -i, breaking the
	// identity operand. Only an unquoted name+'=' in leading
	// position is a shell assignment; env's own arguments keep
	// the decoded rule (env parses 'NAME=value' itself), and an
	// assignment-shaped word behind exec is the program exec
	// tries to run.
	testing.expect_value(t, tap_ssh_command_transform(`'NAME=value' -i "$REVIEW_KEY"`, "ssh"), `'NAME=value' -o BatchMode=yes -i "$REVIEW_KEY"`)
	// ANSI-C-quoted option words decode as the option they name:
	// $'-i' consumes the next word, so enforced options insert
	// after its operand, never between -i and the key (SSH would
	// consume -o as the identity filename).
	testing.expect_value(t, tap_ssh_command_transform(`ssh $'-i' "$REVIEW_KEY"`, "ssh"), `ssh -o BatchMode=yes $'-i' "$REVIEW_KEY"`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh $'-o' $'BatchMode=no'`, "ssh"), `ssh $'-o' BatchMode=yes`)
	testing.expect_value(t, tap_shell_decode(`$'a\tb\'c\x41'`), "a\tb'cA")
	testing.expect_value(t, tap_ssh_command_transform(`"NAME=value" -i key`, "ssh"), `"NAME=value" -i key -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("NAME='a b' ssh", ""), "NAME='a b' ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("env 'NAME=value' ssh", ""), "env 'NAME=value' ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("exec NAME=value -i key", "ssh"), "exec NAME=value -i key -o BatchMode=yes")
	// exec does not end prefix unwrapping: a transparent prefix
	// behind it (`exec env FOO=bar ssh`, also after `exec --`) is
	// still a wrapper, so the option lands on ssh, never on env
	// (which rejects -o). An expandable program behind exec keeps
	// the explicit-variant handling.
	testing.expect_value(t, tap_ssh_command_transform(`exec env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" ssh`, "ssh"), `exec env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`exec env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" ssh -o BatchMode=no`, ""), `exec env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("exec -- env FOO=bar ssh", "ssh"), "exec -- env FOO=bar ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform("exec -a myssh env ssh", ""), "exec -a myssh env ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform(`exec "$MY_SSH"`, "ssh"), `exec "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`exec -- "$MY_SSH"`, "ssh"), `exec -- "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("env plink -i key.ppk", ""), "env plink -i key.ppk -batch")
	// An unknown program behind env stays unknown: Git probes it
	// and may classify it simple, so its contract is preserved.
	testing.expect_value(t, tap_ssh_command_transform("env /opt/wrappers/tap-ssh", ""), "env /opt/wrappers/tap-ssh")
	testing.expect_value(t, tap_ssh_command_transform("env -S ssh -o BatchMode=no", ""), "env -S ssh -o BatchMode=no")
	// Explicit ssh variant with an expandable executable behind a
	// wrapper: options go after the executable, not after env
	// (env would reject -o). Auto-detection is unchanged: the
	// expandable program proves no variant, so Git probes it.
	testing.expect_value(t, tap_ssh_command_transform(`env "$MY_SSH"`, "ssh"), `env "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env FOO=bar "$MY_SSH" -o BatchMode=no`, "ssh"), `env FOO=bar "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env "$MY_SSH"`, ""), `env "$MY_SSH"`)
	// Attached expandable env-option operands are env's options,
	// not the executable: options belong after ssh, never inside
	// env's argument list (env rejects -o). The separate-operand
	// forms already worked; the attached forms must too, in both
	// explicit-variant and auto-detection modes.
	testing.expect_value(t, tap_ssh_command_transform(`env --chdir="$DIR" VALUE="$VALUE" ssh`, "ssh"), `env --chdir="$DIR" VALUE="$VALUE" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --chdir="$DIR" ssh`, ""), `env --chdir="$DIR" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -C"$DIR" ssh`, "ssh"), `env -C"$DIR" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --unset="$NAME" ssh`, "ssh"), `env --unset="$NAME" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -u"$NAME" ssh`, ""), `env -u"$NAME" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --chdir="$DIR" "$MY_SSH"`, "ssh"), `env --chdir="$DIR" "$MY_SSH" -o BatchMode=yes`)
	// GNU env signal options (bare or =SIG) stay in env's option
	// prefix so scanning continues to the executable (including
	// expandable executables and alongside --chdir).
	testing.expect_value(t, tap_ssh_command_transform(`env --list-signal-handling ssh`, ""), `env --list-signal-handling ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --default-signal ssh`, ""), `env --default-signal ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --default-signal=PIPE ssh`, ""), `env --default-signal=PIPE ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --ignore-signal=HUP "$MY_SSH"`, "ssh"), `env --ignore-signal=HUP "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --block-signal=INT --chdir="$DIR" ssh`, "ssh"), `env --block-signal=INT --chdir="$DIR" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --block-signal "$MY_SSH"`, "ssh"), `env --block-signal "$MY_SSH" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --ignore-signal="$SIG" ssh`, "ssh"), `env --ignore-signal="$SIG" ssh -o BatchMode=yes`)
	// Shell redirections keep their filename: the enforced option
	// is inserted before the operator, never between operator and
	// target, and a redirection target is never rewritten as an
	// option operand.
	testing.expect_value(t, tap_ssh_command_transform(`ssh 2> "$SSH_LOG"`, ""), `ssh -o BatchMode=yes 2> "$SSH_LOG"`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -v 2> "$SSH_LOG" -o BatchMode=no`, ""), `ssh -v -o BatchMode=yes 2> "$SSH_LOG" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh 2> -oBatchMode=no`, ""), `ssh 2> -oBatchMode=no -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh >"$SSH_LOG"`, ""), `ssh -o BatchMode=yes >"$SSH_LOG"`)
	// Redirection glued to the executable itself: its separate
	// target is marked, so insertion lands after the target,
	// never between operator and target or before the program.
	testing.expect_value(t, tap_ssh_command_transform(`ssh> "$SSH_LOG"`, "ssh"), `ssh> "$SSH_LOG" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh > "$SSH_LOG"`, "ssh"), `ssh -o BatchMode=yes > "$SSH_LOG"`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh> "$SSH_LOG" -o BatchMode=no host`, "ssh"), `ssh> "$SSH_LOG" -o BatchMode=yes -o BatchMode=yes host`)
	testing.expect_value(t, tap_ssh_command_transform(`plink> "$LOG"`, "plink"), `plink> "$LOG" -batch`)
	testing.expect_value(t, tap_ssh_command_transform(`sh -c 'exec ssh> "$LOG" "$@"' sh`, "ssh"), `sh -c 'exec ssh> "$LOG" -o BatchMode=yes "$@"' sh`)
	// A redirection between a consuming option and its operand:
	// the shell removes it before SSH runs, so the operand is
	// still the option's and enforced options insert before
	// the consuming option, never between redirection and
	// operand (SSH would consume -o as the identity filename).
	testing.expect_value(t, tap_ssh_command_transform(`ssh -i 2>/dev/null "$REVIEW_KEY"`, "ssh"), `ssh -o BatchMode=yes -i 2>/dev/null "$REVIEW_KEY"`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -i 2> "$SSH_LOG" "$REVIEW_KEY" host`, "ssh"), `ssh -o BatchMode=yes -i 2> "$SSH_LOG" "$REVIEW_KEY" host`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -o 2>/dev/null BatchMode=no host`, "ssh"), `ssh -o 2>/dev/null BatchMode=yes host`)
	testing.expect_value(t, tap_ssh_command_transform(`sh -c 'exec ssh -i 2>/dev/null "$REVIEW_KEY" "$@"' sh`, "ssh"), `sh -c 'exec ssh -o BatchMode=yes -i 2>/dev/null "$REVIEW_KEY" "$@"' sh`)
	// A redirection glued to the BatchMode word itself stays a
	// redirection when the setting is rewritten: deleting the
	// operator would leave its target as SSH's destination
	// (`ssh -oBatchMode=yes 1`). Attached and separate targets,
	// attached and separate -o operands, and the &> form alike;
	// a quoted operator is part of the value, not a redirection.
	testing.expect_value(t, tap_ssh_command_transform(`ssh -oBatchMode=no>& 1`, "ssh"), `ssh -oBatchMode=yes>& 1`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -oBatchMode=no>&1`, "ssh"), `ssh -oBatchMode=yes>&1`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -o BatchMode=no>ssh.log`, "ssh"), `ssh -o BatchMode=yes>ssh.log`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -oBatchMode=no&>ssh.log`, "ssh"), `ssh -oBatchMode=yes&>ssh.log`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -o>ssh.log BatchMode=no`, "ssh"), `ssh -o>ssh.log BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -o'BatchMode=no>&' host`, "ssh"), `ssh -oBatchMode=yes host`)
	// A glued bare redirection keeps its separate target: the
	// target is marked before insertion is chosen, so the
	// enforced option never lands between operator and target
	// (`ssh -v> -o BatchMode=yes "$LOG"` would redirect to a
	// file named -o), and a consuming option's operand is the
	// word after the target.
	testing.expect_value(t, tap_ssh_command_transform(`ssh -v> "$LOG"`, "ssh"), `ssh -o BatchMode=yes -v> "$LOG"`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -o> "$LOG" BatchMode=no`, "ssh"), `ssh -o> "$LOG" BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`ssh -i> "$LOG" "$KEY" host`, "ssh"), `ssh -o BatchMode=yes -i> "$LOG" "$KEY" host`)
	testing.expect_value(t, tap_ssh_command_transform(`plink -v> "$LOG"`, "plink"), `plink -v> "$LOG" -batch`)
	// Leading redirections are not the program: options belong
	// after ssh, with the operator and its quoted target kept
	// in place (inserting after `2>` would redirect stderr to
	// a file named -o and break the transport). Auto-detection
	// likewise sees through them to the ssh basename, and the
	// same holds behind wrappers and after assignments.
	testing.expect_value(t, tap_ssh_command_transform(`2> "$SSH_LOG" ssh`, "ssh"), `2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`2> "$SSH_LOG" ssh`, ""), `2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`2>"$SSH_LOG" ssh -o BatchMode=no`, ""), `2>"$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`>out.log 2>&1 ssh`, ""), `>out.log 2>&1 ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`FOO=bar 2> "$SSH_LOG" ssh`, ""), `FOO=bar 2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`2> "$SSH_LOG" FOO=bar ssh`, ""), `2> "$SSH_LOG" FOO=bar ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env 2> "$SSH_LOG" ssh`, ""), `env 2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`exec 2> "$SSH_LOG" ssh`, ""), `exec 2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`command 2> "$SSH_LOG" ssh`, ""), `command 2> "$SSH_LOG" ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`2> "$SSH_LOG" plink -i key.ppk`, ""), `2> "$SSH_LOG" plink -i key.ppk -batch`)
	// Setup commands before the SSH invocation: options belong at
	// SSH, never before the setup command's expandable operand
	// (`cd -o BatchMode=yes "$HOME"` would fail before SSH starts).
	// Embedded in a shell -c wrapper, forwarding after $0 carries
	// the option to SSH; an embedded BatchMode=no or expandable
	// option word after SSH is still handled inside the script.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME" && exec ssh "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME" && exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME" && exec ssh -o BatchMode=no "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME" && exec ssh -o BatchMode=yes "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME" && exec ssh $SSH_OPTS "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME" && exec ssh -o BatchMode=yes $SSH_OPTS "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && exec ssh -o BatchMode=no`, "ssh"),
		`cd "$HOME" && exec ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"; ssh`, "ssh"),
		`cd "$HOME" ; ssh -o BatchMode=yes`,
	)
	// Shell wrapper after a setup command: the wrapper is found
	// past the setup segment, so options forward after $0
	// instead of landing on cd (`cd -o BatchMode=yes "$HOME"`).
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && sh -c 'exec ssh "$@"' --`, "ssh"),
		`cd "$HOME" && sh -c 'exec ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && sh -c 'exec plink "$@"' --`, "plink"),
		`cd "$HOME" && sh -c 'exec plink "$@"' -- -batch`,
	)
	// env's split-string option is a boundary, not an unrecognized
	// option falling back to env as the program: with an explicit
	// variant the operand names the transport, so the enforced
	// option goes after the operand (`env -o BatchMode=yes -S ...`
	// would be rejected by env before SSH starts). Attached,
	// long-option, and clustered spellings behave the same, a
	// BatchMode=no after the operand is still rewritten, and
	// auto-detection still preserves the command because what the
	// split string expands to proves no variant.
	testing.expect_value(t, tap_ssh_command_transform(`env -S "$MY_SSH_COMMAND"`, "ssh"), `env -S "$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S "$MY_SSH_COMMAND"`, ""), `env -S "$MY_SSH_COMMAND"`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S"$MY_SSH_COMMAND"`, "ssh"), `env -S"$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --split-string "$MY_SSH_COMMAND"`, "ssh"), `env --split-string "$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env --split-string="$MY_SSH_COMMAND"`, "ssh"), `env --split-string="$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -iS "$MY_SSH_COMMAND"`, "ssh"), `env -iS "$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S "$MY_SSH_COMMAND" -o BatchMode=no`, "ssh"), `env -S "$MY_SSH_COMMAND" -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform("env -S ssh -o BatchMode=no", "ssh"), "env -S ssh -o BatchMode=yes")
	testing.expect_value(t, tap_ssh_command_transform(`env -S "$MY_PLINK"`, "plink"), `env -S "$MY_PLINK" -batch`)
	// A split body ending in an operand-awaiting option keeps that
	// option attached to the following word: the enforced option
	// must never become the identity operand.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -i' "$REVIEW_KEY"`, "ssh"), `env -S ssh -o BatchMode=yes -i "$REVIEW_KEY"`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S'ssh -i' "$REVIEW_KEY"`, "ssh"), `env -Sssh -o BatchMode=yes -i "$REVIEW_KEY"`)
	testing.expect_value(t, tap_ssh_command_transform(`env --split-string='ssh -vi' "$REVIEW_KEY"`, "ssh"), `env --split-string=ssh -o BatchMode=yes -vi "$REVIEW_KEY"`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -o' BatchMode=no`, "ssh"), `env -S ssh -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -i' key`, "ssh"), `env -S ssh -i key -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'plink -i' "$REVIEW_KEY"`, "plink"), `env -S plink -i "$REVIEW_KEY" -batch`)
	// Redirection or shell-metacharacter tokens stay inside the split
	// string rather than moving unquoted into the outer command.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh >' file`, "ssh"), `env -S 'ssh >' file -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -;i' file`, "ssh"), `env -S 'ssh -;i' file -o BatchMode=yes`)
	// Internally quoted option letters (env -S removes quotes) still
	// expose the decoded option so BatchMode=no is enforced.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -"v"o' BatchMode=no`, "ssh"), `env -S ssh -vo BatchMode=yes`)
	// Expandable split body: the enforced option is inserted
	// inside the body ahead of the expansion (which could itself
	// introduce BatchMode=no, and OpenSSH keeps the first value),
	// never between the pending -i and its operand.
	testing.expect_value(t, tap_ssh_command_transform(`env -S "ssh $OPTS -i" "$REVIEW_KEY"`, "ssh"), `env -S "ssh -o BatchMode=yes $OPTS -i" "$REVIEW_KEY"`)
	// A BatchMode=no inside the split-string body precedes anything
	// appended after the operand and OpenSSH keeps the first
	// value, so it is rewritten inside the body and no option is
	// appended after it. Attached, separate, whitespace-separated
	// (quoted as one env argument), clustered, and any keyword
	// case all count; attached and long split spellings alike.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -oBatchMode=no'`, "ssh"), `env -S 'ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -o BatchMode=no'`, "ssh"), `env -S 'ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -o "BatchMode no"'`, "ssh"), `env -S 'ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -o "BatchMode = no"'`, "ssh"), `env -S 'ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -obatchmode=no'`, "ssh"), `env -S 'ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -vo BATCHMODE=no'`, "ssh"), `env -S 'ssh -vo BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S'ssh -oBatchMode=no'`, "ssh"), `env -S'ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env --split-string='ssh -o BatchMode=no'`, "ssh"), `env --split-string='ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -oBatchMode=yes'`, "ssh"), `env -S 'ssh -oBatchMode=yes'`)
	// Words after the operand keep their place, a following
	// BatchMode=no is still rewritten, and a body setting ahead
	// of a pending option keeps that option on its operand.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -oBatchMode=no' -i key`, "ssh"), `env -S 'ssh -oBatchMode=yes' -i key`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -oBatchMode=no' -o BatchMode=no`, "ssh"), `env -S 'ssh -oBatchMode=yes' -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -oBatchMode=no -i' "$REVIEW_KEY"`, "ssh"), `env -S 'ssh -oBatchMode=yes' -i "$REVIEW_KEY"`)
	// Env assignments and options in the body precede the program;
	// an option operand in the body that merely looks like a
	// setting is a config filename, not a setting.
	testing.expect_value(t, tap_ssh_command_transform(`env -S '-i ssh -oBatchMode=no'`, "ssh"), `env -S '-i ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'FOO=bar ssh -o BatchMode=no'`, "ssh"), `env -S 'FOO=bar ssh -o BatchMode=yes'`)
	// Assignments after the body's `--` are still env's, not
	// the program: selecting FOO=bar inserted the enforced
	// option before BAR, which env then tried to execute.
	testing.expect_value(t, tap_ssh_command_transform(`env -S '-- FOO=bar BAR=${VALUE} ssh'`, "ssh"), `env -S '-- FOO=bar BAR=${VALUE} ssh' -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S '-- FOO=bar ssh -o BatchMode=no'`, "ssh"), `env -S '-- FOO=bar ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S '-- FOO=bar env ssh -o BatchMode=no'`, "ssh"), `env -S '-- FOO=bar env ssh -o BatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -F -oBatchMode=no'`, "ssh"), `env -S 'ssh -F -oBatchMode=no' -o BatchMode=yes`)
	// Known wrappers inside the split body resolve before the
	// SSH option scan: timeout keeps its (expandable) duration
	// and the enforced option lands after ssh, not before the
	// duration timeout would reject.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'timeout ${SSH_TIMEOUT} ssh'`, "ssh"), `env -S 'timeout ${SSH_TIMEOUT} ssh' -o BatchMode=yes`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'timeout 5 ssh -oBatchMode=no'`, "ssh"), `env -S 'timeout 5 ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'sudo -u root ssh -oBatchMode=no'`, "ssh"), `env -S 'sudo -u root ssh -oBatchMode=yes'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'timeout 5 env FOO=bar ssh -oBatchMode=no'`, "ssh"), `env -S 'timeout 5 env FOO=bar ssh -oBatchMode=yes'`)
	// A terminator in the body bounds the option list: the
	// enforced option goes inside, before it, and a setting after
	// it is the destination, not a setting to rewrite.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -- -oBatchMode=no'`, "ssh"), `env -S 'ssh -o BatchMode=yes -- -oBatchMode=no'`)
	// An expandable argument in the body could introduce
	// BatchMode=no ahead of anything appended after the operand:
	// env's own ${VARNAME} expansion and a shell expansion alike
	// get the enforced option inserted inside the body, ahead of
	// the expansion and of any later explicit setting, while an
	// explicit setting already ahead of the expansion only needs
	// its rewrite.
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh ${OPTS}'`, "ssh"), `env -S 'ssh -o BatchMode=yes ${OPTS}'`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S "ssh $OPTS -oBatchMode=no"`, "ssh"), `env -S "ssh -o BatchMode=yes $OPTS -oBatchMode=yes"`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S "ssh -oBatchMode=no $OPTS"`, "ssh"), `env -S "ssh -oBatchMode=yes $OPTS"`)
	testing.expect_value(t, tap_ssh_command_transform(`env -S 'ssh -i ${KEY}'`, "ssh"), `env -S 'ssh -o BatchMode=yes -i ${KEY}'`)
	// The same body inside a shell -c script: the rewrite lands
	// inside the split body, ahead of the forwarded arguments.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "ssh -oBatchMode=no" "$@"' --`, "ssh"),
		`sh -c 'exec env -S "ssh -oBatchMode=yes" "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "ssh -o BatchMode=no" "$@"' --`, "ssh"),
		`sh -c 'exec env -S "ssh -o BatchMode=yes" "$@"' --`,
	)
	// An expandable split body whose operand is unquoted in the
	// script (`ssh\ ${OPTS}`, OPTS=-oBatchMode=no): the enforced
	// option inserted inside the body is single-quoted for the
	// operand's context, and those generated quotes must be
	// encoded for the script word's single quotes too — left
	// bare they would terminate the script word, splitting it
	// and moving ${OPTS} out of the inner shell's expansion.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S ssh\ ${OPTS} "$@"' --`, "ssh"),
		`sh -c 'exec env -S ssh\ '\''-o BatchMode=yes '\''${OPTS} "$@"' --`,
	)
	// In a double-quoted script the generated single quotes are
	// literal as they stand, and \${OPTS} stays the inner
	// shell's expansion.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c "exec env -S ssh\\ \${OPTS} \"\$@\"" --`, "ssh"),
		`sh -c "exec env -S ssh\\ '-o BatchMode=yes '\${OPTS} \"\$@\"" --`,
	)
	// A redirection glued to the embedded BatchMode word stays
	// a redirection inside the script, as at the top level:
	// deleting the operator would leave its target as SSH's
	// destination ahead of the forwarded arguments.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec ssh -oBatchMode=no>& 1 "$@"' --`, "ssh"),
		`sh -c 'exec ssh -oBatchMode=yes>& 1 "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec ssh -o BatchMode=no>ssh.log "$@"' --`, "ssh"),
		`sh -c 'exec ssh -o BatchMode=yes>ssh.log "$@"' --`,
	)
	// The split-string boundary also locates the transport behind
	// a setup command, and insertion stops at a following
	// separator instead of landing on the next command.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && env -S "$MY_SSH_COMMAND"`, "ssh"),
		`cd "$HOME" && env -S "$MY_SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -S "$MY_SSH_COMMAND" && echo done`, "ssh"),
		`env -S "$MY_SSH_COMMAND" -o BatchMode=yes && echo done`,
	)
	// Unquoted shell separators are tokens however they are
	// spaced: gluing `"$HOME"&&exec` into one word hid the ssh
	// invocation and put the option on cd, which rejects -o.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"&&exec ssh`, "ssh"),
		`cd "$HOME" && exec ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"||exec ssh -o BatchMode=no`, "ssh"),
		`cd "$HOME" || exec ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME";exec ssh`, "ssh"),
		`cd "$HOME" ; exec ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"&exec ssh`, "ssh"),
		`cd "$HOME" & exec ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cd \"$HOME\"\nexec ssh", "ssh"),
		"cd \"$HOME\" \n exec ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"&&exec plink -i key.ppk`, "plink"),
		`cd "$HOME" && exec plink -i key.ppk -batch`,
	)
	// Both boundaries together, and inside a shell -c script,
	// where the embedded rewrite must still map its edits back
	// onto the raw script word.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME"&&env -S "$MY_SSH_COMMAND"`, "ssh"),
		`cd "$HOME" && env -S "$MY_SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME"&&exec ssh -o BatchMode=no "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME"&&exec ssh -o BatchMode=yes "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME"&&exec ssh $SSH_OPTS "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME"&&exec ssh -o BatchMode=yes $SSH_OPTS "$@"' --`,
	)
	// Quoted and escaped separators stay argument content, the &
	// in a redirection spelling is not a separator, and words
	// after a separator belong to the next command: its
	// BatchMode=no is not SSH's setting and must not suppress or
	// receive the enforced option.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`ssh -o 'ProxyCommand=echo a&&b'`, ""),
		`ssh -o 'ProxyCommand=echo a&&b' -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`ssh host\&&echo done`, "ssh"),
		`ssh host\& -o BatchMode=yes & echo done`,
	)
	testing.expect_value(t, tap_ssh_command_transform("ssh 2>&1", ""), "ssh 2>&1 -o BatchMode=yes")
	testing.expect_value(
		t,
		tap_ssh_command_transform("ssh; echo -o BatchMode=no", "ssh"),
		"ssh -o BatchMode=yes ; echo -o BatchMode=no",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("ssh -i key|tee log", ""),
		"ssh -i key -o BatchMode=yes | tee log",
	)
	// A split-string setup command never outranks a named SSH
	// invocation after it, the last split-string transport wins
	// over an earlier one, and the boundary unwraps behind exec
	// and inside a shell -c script (where a following
	// BatchMode=no is rewritten in place, and forwarding after
	// $0 otherwise carries the enforced option to the operand's
	// program).
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -S 'cd /tmp' && ssh`, "ssh"),
		`env -S 'cd /tmp' && ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -S 'cd /tmp' && env -S "$MY_SSH_COMMAND"`, "ssh"),
		`env -S 'cd /tmp' && env -S "$MY_SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`exec env -S "$MY_SSH_COMMAND"`, "ssh"),
		`exec env -S "$MY_SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "$MY_SSH_COMMAND" -o BatchMode=no "$@"' --`, "ssh"),
		`sh -c 'exec env -S "$MY_SSH_COMMAND" -o BatchMode=yes "$@"' --`,
	)
	// Boundary: the pending split option's expandable operand is
	// the script's last word, with no "$@" forwarding after it
	// (the control above forwards). The enforced option is
	// appended at the end of the script, past the operand, rather
	// than indexing past the inner words; SSH still gets no
	// destination and fails with its ordinary usage error.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "ssh -i" "$KEY"' --`, "ssh"),
		`sh -c 'exec env -S "ssh -i" "$KEY" -o BatchMode=yes' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "ssh -i" "$KEY" "$@"' --`, "ssh"),
		`sh -c 'exec env -S "ssh -i" "$KEY" -o BatchMode=yes "$@"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'cd "$HOME"&&env -S "$MY_SSH_COMMAND" "$@"' --`, "ssh"),
		`sh -c 'cd "$HOME"&&env -S "$MY_SSH_COMMAND" "$@"' -- -o BatchMode=yes`,
	)
	// A $0 the script only logs is not forwarded to SSH: the
	// placeholder is still injected ahead of the options, or -o
	// becomes $0 and BatchMode=yes shifts into SSH's arguments.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'echo "$0"; exec ssh "$@"'`, "ssh"),
		`sh -c 'echo "$0"; exec ssh "$@"' -- -o BatchMode=yes`,
	)
	// An unquoted # at the start of a word comments out the rest
	// of the line: appended options must land before it, not
	// inside the comment, while an embedded # stays argument
	// content and the command after the newline is untouched.
	testing.expect_value(t, tap_ssh_command_transform(`ssh # comment`, "ssh"), `ssh -o BatchMode=yes`)
	testing.expect_value(
		t,
		tap_ssh_command_transform("ssh host#tag # comment\necho done", "ssh"),
		"ssh host#tag -o BatchMode=yes \n echo done",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec ssh "$@" # comment'`, "ssh"),
		`sh -c 'exec ssh "$@" # comment' -- -o BatchMode=yes`,
	)
	// A comment inside the script does not hide the embedded
	// setting before it, and the raw edit leaves it untouched.
	testing.expect_value(
		t,
		tap_ssh_command_transform("sh -c 'exec ssh -o BatchMode=no # note\necho done' --", "ssh"),
		"sh -c 'exec ssh -o BatchMode=yes # note\necho done' --",
	)
	// Split-body replacement crossing the operand's quote
	// boundary inside a double-quoted script: the operand's
	// closing quote is escaped for the outer double quotes, so
	// the script word stays terminated.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c "exec env -S \"ssh -oBatchMode=\"no \"\$@\"" --`, "ssh"),
		`sh -c "exec env -S \"ssh -oBatchMode=yes\" \"\$@\"" --`,
	)
	// A glued redirection in the embedded setting keeps its raw
	// spelling: re-encoding the whole word escaped the outer
	// shell's $LOG and moved its expansion into the inner shell.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c "exec ssh -oBatchMode=no>$LOG \"\$@\"" --`, "ssh"),
		`sh -c "exec ssh -oBatchMode=yes>$LOG \"\$@\"" --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c "exec ssh -o BatchMode=no>$LOG \"\$@\"" --`, "ssh"),
		`sh -c "exec ssh -o BatchMode=yes>$LOG \"\$@\"" --`,
	)
	// An expandable redirection target ahead of a pending split
	// option's operand: insertion goes after that operand, never
	// before the split string (env would consume -o as its split
	// operand) and never between the pending option and its key.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -S "$BODY -i" 2> "$LOG" "$KEY"`, "ssh"),
		`env -S "$BODY -i" 2> "$LOG" "$KEY" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "$BODY -i" 2> "$LOG" "$KEY" "$@"' --`, "ssh"),
		`sh -c 'exec env -S "$BODY -i" 2> "$LOG" "$KEY" -o BatchMode=yes "$@"' --`,
	)
	// plink's -pw consumes the following word, so a $0 there is
	// the password, not a forwarded argument: the placeholder is
	// still injected, or -batch becomes the password.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec plink -pw "$0" "$@"'`, "plink"),
		`sh -c 'exec plink -pw "$0" "$@"' -- -batch`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec plink -pw "$0" "$@"' --`, "plink"),
		`sh -c 'exec plink -pw "$0" "$@"' -- -batch`,
	)
	// Same when the split string names plink: its trailing -pw
	// still consumes the $0 word as the password.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'exec env -S "plink -pw" "$0" "$@"'`, "plink"),
		`sh -c 'exec env -S "plink -pw" "$0" "$@"' -- -batch`,
	)
	// An unsupported wrapper around SSH (`timeout "$SSH_TIMEOUT"
	// ssh` with an explicit ssh variant): ssh is timeout's
	// argument, not a program in command position, so the
	// invocation search misses it. Treating timeout as the
	// transport inserted -o BatchMode=yes before its expandable
	// operand, which timeout rejects; the options belong at the
	// ssh boundary instead, ahead of any expandable SSH argument
	// and with an explicit BatchMode=no after it still rewritten.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout "$SSH_TIMEOUT" ssh`, "ssh"),
		`timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout "$SSH_TIMEOUT" ssh -o BatchMode=no`, "ssh"),
		`timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout "$SSH_TIMEOUT" ssh $SSH_OPTS`, "ssh"),
		`timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes $SSH_OPTS`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 /usr/bin/ssh -i "$REVIEW_KEY"`, "ssh"),
		`timeout 10 /usr/bin/ssh -o BatchMode=yes -i "$REVIEW_KEY"`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout -- "$SSH_TIMEOUT" ssh`, "ssh"),
		`timeout -- "$SSH_TIMEOUT" ssh -o BatchMode=yes`,
	)
	// Setup before the wrapper, and the wrapper inside a shell -c
	// script, resolve to the same boundary; auto-detection still
	// preserves the command, as timeout proves no variant to Git.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && timeout "$SSH_TIMEOUT" ssh`, "ssh"),
		`cd "$HOME" && timeout "$SSH_TIMEOUT" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'timeout "$SSH_TIMEOUT" ssh "$@"' --`, "ssh"),
		`sh -c 'timeout "$SSH_TIMEOUT" ssh "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(t, tap_ssh_command_transform(`timeout 10 ssh`, ""), `timeout 10 ssh`)
	// A transparent prefix inside the wrapper is not the
	// executable boundary: `timeout 10 env ASSIGN "$MY_SSH"`
	// must place options after the expandable executable (env
	// rejects -o), assignments preserved; a named program and
	// a split-string operand behind env resolve the same way,
	// for plink's -batch too.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" "$MY_SSH"`, "ssh"),
		`timeout 10 env SSH_AUTH_SOCK="$SSH_AUTH_SOCK" "$MY_SSH" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env FOO=bar ssh -o BatchMode=no`, "ssh"),
		`timeout 10 env FOO=bar ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env -S "$MY_SSH_COMMAND"`, "ssh"),
		`timeout 10 env -S "$MY_SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo env FOO=bar "$MY_SSH"`, "ssh"),
		`sudo env FOO=bar "$MY_SSH" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env FOO=bar plink -i key.ppk`, "plink"),
		`timeout 10 env FOO=bar plink -i key.ppk -batch`,
	)
	// A known wrapper behind the transparent prefix keeps the
	// walk going with its grammar; stopping at sudo landed the
	// enforced option on timeout.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env sudo -u root ssh host`, "ssh"),
		`timeout 10 env sudo -u root ssh host -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 env sudo -u root "$MY_SSH" host`, "ssh"),
		`timeout 10 env sudo -u root "$MY_SSH" host -o BatchMode=yes`,
	)
	// The same wrapper around plink: -batch belongs on plink,
	// never on the wrapper at its `--`, and an existing -batch
	// behind the wrapper still suppresses the append.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout "$SSH_TIMEOUT" plink -i key.ppk`, "plink"),
		`timeout "$SSH_TIMEOUT" plink -i key.ppk -batch`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout -- "$SSH_TIMEOUT" plink -i key.ppk`, "plink"),
		`timeout -- "$SSH_TIMEOUT" plink -i key.ppk -batch`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout "$SSH_TIMEOUT" plink -batch -i key.ppk`, "plink"),
		`timeout "$SSH_TIMEOUT" plink -batch -i key.ppk`,
	)
	// A heredoc's bytes are preserved exactly — space-joining the
	// tokenized words would indent the delimiter line (` EOF `),
	// which no longer terminates the heredoc, swallowing the SSH
	// command after it — but the command after the delimiter is
	// ordinary shell text and still gets the enforced option,
	// glued and tab-stripping spellings alike, for plink's -batch
	// as well as ssh's BatchMode.
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<EOF >/dev/null\nsetup\nEOF\nexec ssh", "ssh"),
		"cat <<EOF >/dev/null\nsetup\nEOF\nexec ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<EOF >/dev/null\nsetup\nEOF\nexec plink -i key.ppk", "plink"),
		"cat <<EOF >/dev/null\nsetup\nEOF\nexec plink -i key.ppk -batch",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<-EOF\n\tsetup\n\tEOF\nssh -o BatchMode=no", "ssh"),
		"cat <<-EOF\n\tsetup\n\tEOF\nssh -o BatchMode=yes",
	)
	// Multiple heredocs on one line consume their bodies in
	// operator order before the SSH command; a quoted delimiter
	// matches its unquoted line. A suffix naming no transport
	// (`done`, `echo done`) is left exactly as written, as is an
	// unterminated heredoc.
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<'A' <<B\none\nA\ntwo\nB\nssh", "ssh"),
		"cat <<'A' <<B\none\nA\ntwo\nB\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("while read -r x; do cat <<EOF\n$x\nEOF\ndone", "ssh"),
		"while read -r x; do cat <<EOF\n$x\nEOF\ndone",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<EOF\nsetup\nEOF\necho done", "ssh"),
		"cat <<EOF\nsetup\nEOF\necho done",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<EOF\nsetup\nexec ssh", "ssh"),
		"cat <<EOF\nsetup\nexec ssh",
	)
	// A heredoc inside a quoted sh -c script is data too: the
	// body spelling `ssh -oBatchMode=no` must not be selected
	// as the invocation or rewritten, while the real transport
	// after the delimiter still gets BatchMode enforced.
	testing.expect_value(
		t,
		tap_ssh_command_transform("sh -c 'read -r line <<EOF\nssh -oBatchMode=no\nEOF\n[ \"$line\" = \"ssh -oBatchMode=no\" ] && exec ssh \"$@\"' --", "ssh"),
		"sh -c 'read -r line <<EOF\nssh -oBatchMode=no\nEOF\n[ \"$line\" = \"ssh -oBatchMode=no\" ] && exec ssh \"$@\"' -- -o BatchMode=yes",
	)
	// An explicit BatchMode=no on the real transport after the
	// delimiter is rewritten inside the script, body intact.
	testing.expect_value(
		t,
		tap_ssh_command_transform("sh -c 'read -r line <<EOF\nssh -oBatchMode=no\nEOF\nexec ssh -oBatchMode=no \"$@\"' --", "ssh"),
		"sh -c 'read -r line <<EOF\nssh -oBatchMode=no\nEOF\nexec ssh -oBatchMode=yes \"$@\"' --",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("flock /tmp/lock -c 'cat <<EOF\nplink -batch\nEOF\nexec plink host'", "plink"),
		"flock /tmp/lock -c 'cat <<EOF\nplink -batch\nEOF\nexec plink -batch host'",
	)
	// `<<` that is not a heredoc operator keeps the normal
	// rewriting: quoted, inside a substitution, in a comment, or
	// a <<< herestring with no delimiter line to break.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`ssh -o 'ProxyCommand=cat <<EOF'`, "ssh"),
		`ssh -o 'ProxyCommand=cat <<EOF' -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`FOO=$((1<<2)) ssh`, "ssh"),
		`FOO=$((1<<2)) ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("ssh # <<EOF\necho done", "ssh"),
		"ssh -o BatchMode=yes \n echo done",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cat <<<word; ssh`, "ssh"),
		`cat <<<word ; ssh -o BatchMode=yes`,
	)
	// A bare shift in an arithmetic command is not a heredoc
	// operator: the SSH command after it still gets BatchMode,
	// in a standalone, conditional, and for-loop arithmetic
	// command alike.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`((1<<2)); ssh`, "ssh"),
		`((1<<2)) ; ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`if ((x<<2)); then ssh; fi`, "ssh"),
		`if ((x<<2)) ; then ssh -o BatchMode=yes ; fi`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`for ((i=1<<2;i<3;i++)); do ssh; done`, "ssh"),
		`for ((i=1<<2 ; i<3 ; i++)) ; do ssh -o BatchMode=yes ; done`,
	)
	// An ANSI-C quoted heredoc delimiter is matched against the
	// body by its decoded spelling: <<$'E\x4fF' terminates at the
	// EOF line, not at a line spelling the raw escapes, so the
	// SSH command after it is not swallowed as heredoc text.
	// Hex, octal, and unicode escapes, concatenation with plain
	// text, tab-stripping, an unrecognized escape staying
	// literal, and an escaped quote all decode the same way,
	// for plink's -batch as well as ssh's BatchMode.
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'E\\x4fF' >/dev/null\nsetup\nEOF\nexec ssh", "ssh"),
		"cat <<$'E\\x4fF' >/dev/null\nsetup\nEOF\nexec ssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'\\105\\117\\106'\nsetup\nEOF\nssh", "ssh"),
		"cat <<$'\\105\\117\\106'\nsetup\nEOF\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'E\\u004fF'\nsetup\nEOF\nssh -o BatchMode=no", "ssh"),
		"cat <<$'E\\u004fF'\nsetup\nEOF\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<E$'\\x4f'F\nsetup\nEOF\nssh", "ssh"),
		"cat <<E$'\\x4f'F\nsetup\nEOF\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<-$'E\\x4fF'\n\tsetup\n\tEOF\nssh", "ssh"),
		"cat <<-$'E\\x4fF'\n\tsetup\n\tEOF\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'E\\qF'\nsetup\nE\\qF\nssh", "ssh"),
		"cat <<$'E\\qF'\nsetup\nE\\qF\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'E\\'F'\nsetup\nE'F\nssh", "ssh"),
		"cat <<$'E\\'F'\nsetup\nE'F\nssh -o BatchMode=yes",
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<$'E\\x4fF'\nsetup\nEOF\nexec plink -i key.ppk", "plink"),
		"cat <<$'E\\x4fF'\nsetup\nEOF\nexec plink -i key.ppk -batch",
	)
	// flock/runuser -c takes a shell command string: the SSH
	// inside it is a nested command, so BatchMode is enforced
	// inside the string (ahead of the destination it names, and
	// rewriting an embedded BatchMode=no), never appended after
	// the string where flock/runuser reject it as an extra
	// argument. Separate, attached, cluster, and long forms,
	// behind setup segments and other wrappers, and inside a
	// shell -c script all resolve to the same nested rewrite;
	// the command-name form (`flock file ssh`) still puts the
	// option on ssh as a wrapped command word.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock /tmp/lock -c 'ssh host'`, "ssh"),
		`flock /tmp/lock -c 'ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock -n -w 5 /tmp/lock --command 'ssh -oBatchMode=no host'`, "ssh"),
		`flock -n -w 5 /tmp/lock --command 'ssh -oBatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock /tmp/lock -c "ssh -i $KEY host"`, "ssh"),
		`flock /tmp/lock -c "ssh -o BatchMode=yes -i $KEY host"`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock /tmp/lock ssh`, "ssh"),
		`flock /tmp/lock ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser -l alice -c 'ssh host'`, "ssh"),
		`runuser -l alice -c 'ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser alice --command='ssh host'`, "ssh"),
		`runuser alice --command='ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser --session-command 'ssh host' alice`, "ssh"),
		`runuser --session-command 'ssh -o BatchMode=yes host' alice`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser -lc 'ssh host' alice`, "ssh"),
		`runuser -lc 'ssh -o BatchMode=yes host' alice`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser -c'ssh host' alice`, "ssh"),
		`runuser -c'ssh -o BatchMode=yes host' alice`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo flock /tmp/lock -c 'ssh host'`, "ssh"),
		`sudo flock /tmp/lock -c 'ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd /tmp && flock /tmp/lock -c 'ssh host'`, "ssh"),
		`cd /tmp && flock /tmp/lock -c 'ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'flock /tmp/lock -c "ssh host"' --`, "ssh"),
		`sh -c 'flock /tmp/lock -c "ssh -o BatchMode=yes host"' --`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 flock /tmp/lock -c 'ssh host'`, "ssh"),
		`timeout 10 flock /tmp/lock -c 'ssh -o BatchMode=yes host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform("cat <<EOF\nsetup\nEOF\nflock /tmp/lock -c 'ssh host'", "ssh"),
		"cat <<EOF\nsetup\nEOF\nflock /tmp/lock -c 'ssh -o BatchMode=yes host'",
	)
	// The plink analogue: -batch lands inside the command
	// string, an existing -batch there suppresses it, and a
	// flock string inside a shell -c script is rewritten rather
	// than forwarding -batch to flock after the placeholder.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock /tmp/lock -c 'plink -i key.ppk host'`, "plink"),
		`flock /tmp/lock -c 'plink -batch -i key.ppk host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`runuser alice -c 'plink host'`, "plink"),
		`runuser alice -c 'plink -batch host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`flock /tmp/lock -c 'plink -batch host'`, "plink"),
		`flock /tmp/lock -c 'plink -batch host'`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sh -c 'flock /tmp/lock -c "plink host"' --`, "plink"),
		`sh -c 'flock /tmp/lock -c "plink -batch host"' --`,
	)
	// A wrapper option's operand that spells ssh is not the
	// transport: `sudo -u ssh` runs the expandable command as
	// user ssh, so the enforced option belongs after that
	// command, never on sudo. Known wrappers' options and
	// leading operands are walked to the real command word.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo -u ssh "$SSH_COMMAND"`, "ssh"),
		`sudo -u ssh "$SSH_COMMAND" -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo -u root ssh`, "ssh"),
		`sudo -u root ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo --user=root -- ssh`, "ssh"),
		`sudo --user=root -- ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout -s TERM -k 5 10 ssh`, "ssh"),
		`timeout -s TERM -k 5 10 ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout -v 10 ssh`, "ssh"),
		`timeout -v 10 ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`nice -n 10 ssh`, "ssh"),
		`nice -n 10 ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo timeout 10 ssh`, "ssh"),
		`sudo timeout 10 ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`sudo -u ssh plink -i key.ppk`, "plink"),
		`sudo -u ssh plink -i key.ppk -batch`,
	)
	// A program path that merely contains '=' is still the
	// transport, while an assignment value spelling ssh is not
	// the boundary.
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 /opt/key=prod/ssh`, "ssh"),
		`timeout 10 /opt/key=prod/ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`mywrap FOO=/usr/bin/ssh ssh`, "ssh"),
		`mywrap FOO=/usr/bin/ssh ssh -o BatchMode=yes`,
	)
}

// Setup plus a known wrapper around a shell -c transport
// (`cd "$HOME" && timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"'
// --`): the shell-boundary check must resolve through timeout
// to sh, or no boundary is found and the enforced options land
// on the setup command (`cd -o BatchMode=yes ...`), which cd
// rejects. Setup plus a plain shell and a bare timeout wrapper
// keep their existing boundaries.
@(test)
test_ssh_setup_timeout_shell_boundary :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' --`, "ssh"),
		`cd "$HOME" && timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && sh -c 'exec "$REVIEW_SSH" "$@"' --`, "ssh"),
		`cd "$HOME" && sh -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' --`, "ssh"),
		`timeout 10 sh -c 'exec "$REVIEW_SSH" "$@"' -- -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`cd "$HOME" && timeout 10 sh -c 'exec plink "$@"' --`, "plink"),
		`cd "$HOME" && timeout 10 sh -c 'exec plink "$@"' -- -batch`,
	)
}

@(test)
test_ssh_glued_redirection_on_wrapper :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env>log ssh`, "ssh"),
		`env>log ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env> "$LOG" ssh`, "ssh"),
		`env> "$LOG" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`command>log ssh`, "ssh"),
		`command>log ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`exec>log ssh`, "ssh"),
		`exec>log ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -u> "$LOG" ssh /opt/simple-wrapper`, "auto"),
		`env -u> "$LOG" ssh /opt/simple-wrapper`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -iu> "$LOG" ssh /opt/simple-wrapper`, "auto"),
		`env -iu> "$LOG" ssh /opt/simple-wrapper`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -u NAME ssh`, "ssh"),
		`env -u NAME ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`exec -a> "$LOG" ssh /opt/simple-wrapper`, "auto"),
		`exec -a> "$LOG" ssh /opt/simple-wrapper`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`exec -a myssh env ssh`, "ssh"),
		`exec -a myssh env ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -u FOO> "$LOG" ssh`, "ssh"),
		`env -u FOO> "$LOG" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -iu FOO> "$LOG" ssh`, "ssh"),
		`env -iu FOO> "$LOG" ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`env -u > "$LOG" FOO ssh`, "ssh"),
		`env -u > "$LOG" FOO ssh -o BatchMode=yes`,
	)
	testing.expect_value(
		t,
		tap_ssh_command_transform(`exec -a myssh> "$LOG" env ssh`, "ssh"),
		`exec -a myssh> "$LOG" env ssh -o BatchMode=yes`,
	)
}
