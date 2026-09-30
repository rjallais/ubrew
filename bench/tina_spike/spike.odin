// TINA Phase-0 spike: boot 1 shard, run N jobs, exit via graceful shutdown.
//
// Proves the two load-bearing unknowns for ubrew (a short-lived CLI):
//   1. tina_start() boots inside this repo (vendored src/vendor/tina).
//   2. A run-to-completion CLI can exit: boss SIGTERMs self after N
//      completions -> watchdog -> TAG_SHUTDOWN drain -> process exit.
//
// Build:  odin build bench/tina_spike -out:bench/tina_spike/spike
// Run:    ./bench/tina_spike/spike   (expect exit 0 within ~5s)
// Modeled on upstream examples/example_task_dispatcher.odin (pins: a2e8d4d).
package main

import "core:fmt"
import "core:sys/posix"
import tina "../../src/vendor/tina"

BOSS_TYPE:   tina.Isolate_Type_Id : 0
WORKER_TYPE: tina.Isolate_Type_Id : 1

TAG_JOB:      tina.Message_Tag : tina.USER_MESSAGE_TAG_BASE + 1
TAG_JOB_DONE: tina.Message_Tag : tina.USER_MESSAGE_TAG_BASE + 2
TAG_FINISH:   tina.Message_Tag : tina.USER_MESSAGE_TAG_BASE + 3

N_JOBS :: 4

JobMsg :: struct {
	job_id: u32,
}

JobDoneMsg :: struct {
	job_id:    u32,
	worker_id: u32,
}

WorkerInitArgs :: struct {
	id:   u32,
	boss: tina.Isolate_Handle,
}

SpikeBoss :: struct {
	done_count:  u32,
	workers:     [N_JOBS]tina.Isolate_Handle,
	shutdown_at: bool,
}

SpikeWorker :: struct {
	id:   u32,
	boss: tina.Isolate_Handle,
}

worker_init :: proc(self_raw: rawptr, args: []u8) -> tina.Isolate_Transition {
	self := tina.self_as(SpikeWorker, self_raw)
	init_args := tina.payload_as(WorkerInitArgs, args)
	self.id = init_args.id
	self.boss = init_args.boss
	return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
}

worker_handler :: proc(self_raw: rawptr, message: ^tina.Message) -> tina.Isolate_Transition {
	self := tina.self_as(SpikeWorker, self_raw)
	switch message.tag {
	case tina.TAG_SHUTDOWN:
		return tina.ISOLATE_TRANSITION_DONE
	case TAG_JOB:
		msg := tina.payload_as(JobMsg, message.user.payload[:])
		done := JobDoneMsg{job_id = msg.job_id, worker_id = self.id}
		_ = tina.ctx_send(self.boss, TAG_JOB_DONE, &done)
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	case:
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	}
}

boss_init :: proc(self_raw: rawptr, args: []u8) -> tina.Isolate_Transition {
	self := tina.self_as(SpikeBoss, self_raw)
	self.done_count = 0
	self.shutdown_at = false
	for i in 0 ..< N_JOBS {
		self.workers[i] = tina.ISOLATE_HANDLE_NONE
	}

	// Spawn N workers, one job each. Spawn is shard-local; single shard here.
	boss_handle := tina.ctx_self_handle()
	for i in 0 ..< N_JOBS {
		init_args := WorkerInitArgs{id = u32(i), boss = boss_handle}
		payload, size := tina.init_args_of(&init_args)
		spec := tina.Spawn_Spec{
			args_payload = payload,
			args_size    = size,
			group_id     = tina.ctx_supervision_group_id(),
			type_id      = WORKER_TYPE,
			restart_type = .temporary,
		}
		result := tina.ctx_spawn(spec)
		#partial switch h in result {
		case tina.Isolate_Handle:
			self.workers[i] = h
			job := JobMsg{job_id = u32(i + 1)}
			_ = tina.ctx_send(h, TAG_JOB, &job)
		case tina.Spawn_Error:
			s := fmt.bprintf(tina.ctx_scratch_arena_bytes(), "[SPIKE] spawn %d failed: %v", i, h)
			tina.ctx_log(.ERROR, tina.USER_LOG_TAG_BASE, transmute([]u8)s)
		}
	}
	return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
}

boss_handler :: proc(self_raw: rawptr, message: ^tina.Message) -> tina.Isolate_Transition {
	self := tina.self_as(SpikeBoss, self_raw)
	switch message.tag {
	case tina.TAG_SHUTDOWN:
		s := fmt.bprintf(tina.ctx_scratch_arena_bytes(), "[SPIKE] drain: %d/%d done", self.done_count, N_JOBS)
		tina.ctx_log(.INFO, tina.USER_LOG_TAG_BASE, transmute([]u8)s)
		return tina.ISOLATE_TRANSITION_DONE
	case TAG_JOB_DONE:
		msg := tina.payload_as(JobDoneMsg, message.user.payload[:])
		self.done_count += 1
		s := fmt.bprintf(
			tina.ctx_scratch_arena_bytes(),
			"[SPIKE] job %d done by worker %d (%d/%d)",
			msg.job_id,
			msg.worker_id,
			self.done_count,
			N_JOBS,
		)
		tina.ctx_log(.INFO, tina.USER_LOG_TAG_BASE, transmute([]u8)s)
		if self.done_count >= N_JOBS && !self.shutdown_at {
			self.shutdown_at = true
			// Run-to-completion for a CLI: all work done -> ask the
			// watchdog for graceful shutdown. Deferred via timer so
			// bootstrap has left Shard_Init: a SIGTERM raised while
			// the main thread still polls init_loop is a fatal
			// force-exit(130) by design (bootstrap.odin). Real
			// installs take seconds, so this never races; the
			// 800ms here only covers the instant in-memory spike.
			tina.ctx_register_timer(800 * 1_000_000, TAG_FINISH)
		}
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	case TAG_FINISH:
		// Watchdog polls SIGTERM/SIGINT, drains shards via
		// TAG_SHUTDOWN, then exits.
		_ = posix.kill(posix.getpid(), .SIGTERM)
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	case:
		return tina.ISOLATE_TRANSITION_WAIT_MESSAGE
	}
}

main :: proc() {
	types := [2]tina.IsolateTypeDescriptor{
		{
			id = BOSS_TYPE,
			slot_count = 1,
			stride = size_of(SpikeBoss),
			soa_metadata_size = size_of(tina.Isolate_Metadata),
			init_handler = boss_init,
			handler_fn = boss_handler,
			mailbox_capacity = 64,
			budget_weight = 1,
		},
		{
			id = WORKER_TYPE,
			slot_count = 8,
			stride = size_of(SpikeWorker),
			soa_metadata_size = size_of(tina.Isolate_Metadata),
			init_handler = worker_init,
			handler_fn = worker_handler,
			mailbox_capacity = 16,
			budget_weight = 1,
		},
	}

	children := [1]tina.Child_Spec{
		tina.Static_Child_Spec{type_id = BOSS_TYPE, restart_type = .temporary},
	}

	shard_specs := [1]tina.ShardSpec{
		{
			shard_id = 0,
			target_core = -1, // no pinning: container/CI safe
			root_group = tina.Group_Spec{
				strategy = .One_For_One,
				restart_count_max = 3,
				window_duration_ticks = 1000,
				children = children[:],
				child_count_dynamic_max = 8,
			},
		},
	}

	spec := tina.SystemSpec{
		memory_init_mode = .Development, // lazy commit, no HugePages/pinning
		shard_count = 1,
		types = types[:],
		shard_specs = shard_specs[:],
		timer_resolution_ns = 1_000_000,
		pool_slot_count = 4096,
		timer_entry_count = 64,
		log_ring_size = 4096,
		default_ring_size = 16,
		scratch_memory_size = 65536,
		fd_table_slot_count = 16,
		fd_entry_size = size_of(tina.FD_Entry),
		supervision_groups_max = 4,
		reactor_buffer_slot_count = 16,
		reactor_buffer_slot_size = 4096,
		staging_slot_count = 16,
		staging_slot_size = 1024,
		transfer_slot_count = 16,
		transfer_slot_size = 4096,
		shutdown_timeout_ms = 5_000,
		watchdog = tina.Watchdog_Config{
			check_interval_ms = 200,
			shard_restart_window_ms = 30_000,
			shard_restart_max = 3,
			phase_2_threshold = 2,
		},
	}

	fmt.println("[SPIKE] booting tina (1 shard, 4 jobs, self-SIGTERM on completion)...")
	tina.tina_start(&spec)
	// Unreachable in production mode (watchdog _exits after drain).
	fmt.println("[SPIKE] tina_start returned (sim mode only)")
}
