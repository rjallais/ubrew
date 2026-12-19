// Deterministic DAG install simulator — Phase 1 of the TINA migration.
//
// Single-threaded, no I/O, no threads, no wall-clock. It replays the exact
// completion/skip transition the thread pool executes (via dag_dep_completed
// on the same Formula_DAG_Node layout built by dag_graph_build) with the
// install itself replaced by an injected fault oracle.
//
// Contract: same (dep_indices, fail set, schedule) -> same event trace,
// every run. Different schedules model different thread interleavings; the
// per-node outcomes must be invariant across them (see dag_sim_test.odin).
//
// Later phases will promote this into TINA isolates (a DagCoordinator owning
// the counters, InstallWorkers as temporary children); the transition and
// oracle interface are kept isolate-shaped on purpose.

package main

// ── Outcome & event model ────────────────────────────────────────────────

DAG_Outcome :: enum u8 {
	Installed, // install attempted and "succeeded"
	Failed,    // install attempted and the fault oracle said "fail"
	Skipped,   // a dependency failed; never attempted (mirrors task early-return)
}

DAG_Sim_Event_Kind :: enum u8 {
	Started,  // node install attempted
	Finished, // attempt done; outcome is Failed or Installed per oracle
	Skipped,  // never attempted because a dependency failed
}

DAG_Sim_Event :: struct {
	kind: DAG_Sim_Event_Kind,
	idx:  int,
}

// Schedules model thread-pool interleavings. Fifo/Lifo are the two
// deterministic extremes; Seeded picks ready nodes via a deterministic PRNG
// to approximate arbitrary interleavings while staying replayable.
DAG_Schedule :: enum u8 {
	Fifo,
	Lifo,
	Seeded,
}

DAG_Sim_Config :: struct {
	fail:     []bool,      // fail[i] injects an install failure at node i; nil = all succeed
	schedule: DAG_Schedule,
	seed:     u64,         // only used for .Seeded
}

DAG_Sim_Result :: struct {
	outcomes: []DAG_Outcome,       // len n; caller must delete with allocator
	events:   [dynamic]DAG_Sim_Event, // caller must delete
}

dag_sim_result_destroy :: proc(result: ^DAG_Sim_Result, allocator := context.allocator) {
	delete(result.outcomes, allocator)
	delete(result.events)
	result.outcomes = nil
	result.events = nil
}

// ── Deterministic PRNG (xorshift64*; no external deps, no wall-clock) ────

@(private)
sim_rand_state_init :: proc(seed: u64) -> u64 {
	if seed == 0 do return 0x9E3779B97F4A7C15
	return seed
}

@(private)
sim_rand_next :: proc(state: ^u64) -> u64 {
	x := state^
	x ~= x >> 12
	x ~= x << 25
	x ~= x >> 27
	state^ = x
	return x * 0x2545F4914F6CDD1D
}

// ── Simulator ────────────────────────────────────────────────────────────

dag_simulate :: proc(
	dep_indices: [][]int,
	config: DAG_Sim_Config,
	allocator := context.allocator,
) -> DAG_Sim_Result {
	result: DAG_Sim_Result
	n := len(dep_indices)
	if n == 0 do return result

	graph := dag_graph_build(dep_indices, allocator)
	defer dag_graph_destroy(&graph, allocator)

	result.outcomes = make([]DAG_Outcome, n, allocator)
	result.events = make([dynamic]DAG_Sim_Event, 0, 2 * n, allocator)
	started := make([]bool, n, allocator)
	defer delete(started, allocator)

	ready := make([dynamic]int, 0, n, allocator)
	defer delete(ready)

	// Seed: nodes whose deps are already zero, ascending (mirrors pool path).
	for i in 0 ..< n {
		if graph.nodes[i].dep_remaining == 0 {
			append(&ready, i)
		}
	}

	rand_state := sim_rand_state_init(config.seed)
	fifo_head := 0
	unfinished := n

	for unfinished > 0 {
		// No ready node but work remains: dependency cycle. The pool path
		// would return with these silently uninstalled (never submitted);
		// the simulator marks them Skipped explicitly instead of hanging.
		fifo_drained := config.schedule == .Fifo && fifo_head >= len(ready)
		if len(ready) == 0 || fifo_drained {
			break
		}

		idx := -1
		switch config.schedule {
		case .Fifo:
			idx = ready[fifo_head]
			fifo_head += 1
		case .Lifo:
			idx = pop(&ready)
		case .Seeded:
			span := len(ready) - fifo_head
			pick := fifo_head + int(sim_rand_next(&rand_state) % u64(span))
			idx = ready[pick]
			ready[pick] = ready[len(ready) - 1]
			_ = pop(&ready)
		}
		unfinished -= 1

		node := &graph.nodes[idx]
		was_skipped := node.skipped != 0
		if was_skipped {
			// Mirrors dag_formula_task's early return: never attempt,
			// still notify dependents so their counters drain.
			result.outcomes[idx] = .Skipped
			append(&result.events, DAG_Sim_Event{kind = .Skipped, idx = idx})
			dag_sim_notify(&graph, idx, true, &ready)
			continue
		}

		append(&result.events, DAG_Sim_Event{kind = .Started, idx = idx})
		started[idx] = true
		failed := len(config.fail) > idx && config.fail[idx]
		if failed {
			// Mirrors the task's .Failed arm: record failure, flag self
			// skipped so dependents observe it via the notify below.
			result.outcomes[idx] = .Failed
			node.skipped = 1
		} else {
			result.outcomes[idx] = .Installed
		}
		append(&result.events, DAG_Sim_Event{kind = .Finished, idx = idx})
		dag_sim_notify(&graph, idx, failed, &ready)
	}

	// Cycle leftovers: explicit Skipped (see above). .Installed is the zero
	// value, so only nodes that never started need rewriting.
	for i in 0 ..< n {
		if !started[i] && result.outcomes[i] == .Installed {
			result.outcomes[i] = .Skipped
			append(&result.events, DAG_Sim_Event{kind = .Skipped, idx = i})
		}
	}

	return result
}

// dag_sim_notify mirrors dag_notify_dependents with "submit to pool"
// replaced by "append to ready list".
@(private)
dag_sim_notify :: proc(graph: ^DAG_Graph, idx: int, parent_failed_or_skipped: bool, ready: ^[dynamic]int) {
	node := &graph.nodes[idx]
	for i in 0 ..< node.dependents_count {
		dep_idx := graph.dependents_flat[node.dependents_start + i]
		if dag_dep_completed(graph.nodes, dep_idx, parent_failed_or_skipped) {
			append(ready, dep_idx)
		}
	}
}
