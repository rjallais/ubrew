// Deterministic DAG simulator tests — Phase 1 of the TINA migration.
//
// These pin the completion/skip transition semantics the thread pool
// executes: same (dep_indices, fail set, schedule) must replay the same
// trace, and per-node outcomes must be invariant across schedules (i.e. no
// interleaving can lose a failure notification or submit out of order).
//
// Run with: odin test src -define:SQLITE3_CUSTOM_FTS5=true
// or:       mise run test-unit

package main

import "core:testing"

// ── Helpers ──────────────────────────────────────────────────────────────

// expect_outcomes compares a sim result against an expected outcome slice.
expect_outcomes :: proc(t: ^testing.T, result: ^DAG_Sim_Result, expected: []DAG_Outcome, label: string) {
	testing.expect_value(t, len(result.outcomes), len(expected))
	for i in 0 ..< min(len(result.outcomes), len(expected)) {
		testing.expectf(t, result.outcomes[i] == expected[i], "%s: node %d outcome = %v, want %v", label, i, result.outcomes[i], expected[i])
	}
}

// assert_topo_respected verifies no node started before all of its deps
// finished or were skipped — the invariant the pool relies on for
// correctness (a dependent must observe its parents' final state).
assert_topo_respected :: proc(t: ^testing.T, dep_indices: [][]int, events: [dynamic]DAG_Sim_Event) {
	n := len(dep_indices)
	done_pos := make([]int, n, context.allocator)
	defer delete(done_pos)
	for i in 0 ..< n {
		done_pos[i] = -1
	}
	for e, pos in events {
		if e.kind == .Finished || e.kind == .Skipped {
			done_pos[e.idx] = pos
		}
	}
	for e, pos in events {
		if e.kind != .Started do continue
		for d in dep_indices[e.idx] {
			testing.expectf(
				t,
				done_pos[d] >= 0 && done_pos[d] < pos,
				"node %d started at event %d before dep %d settled (pos %d)",
				e.idx,
				pos,
				d,
				done_pos[d],
			)
		}
	}
}

// ── Graph construction ───────────────────────────────────────────────────

@(test)
test_dag_graph_build_diamond :: proc(t: ^testing.T) {
	// 0 <- 1,2 <- 3  (dep_indices[i] = deps of i)
	dep := make([][]int, 4, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1, 2}

	graph := dag_graph_build(dep, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)

	testing.expect_value(t, graph.nodes[0].dep_remaining, 0)
	testing.expect_value(t, graph.nodes[1].dep_remaining, 1)
	testing.expect_value(t, graph.nodes[2].dep_remaining, 1)
	testing.expect_value(t, graph.nodes[3].dep_remaining, 2)

	// Fill order is deterministic: ascending node, ascending dep order.
	testing.expect_value(t, len(graph.dependents_flat), 4)
	testing.expect_value(t, graph.dependents_flat[0], 1)
	testing.expect_value(t, graph.dependents_flat[1], 2)
	testing.expect_value(t, graph.dependents_flat[2], 3)
	testing.expect_value(t, graph.dependents_flat[3], 3)

	testing.expect_value(t, graph.nodes[0].dependents_start, 0)
	testing.expect_value(t, graph.nodes[0].dependents_count, 2)
	testing.expect_value(t, graph.nodes[1].dependents_start, 2)
	testing.expect_value(t, graph.nodes[1].dependents_count, 1)
	testing.expect_value(t, graph.nodes[2].dependents_start, 3)
	testing.expect_value(t, graph.nodes[2].dependents_count, 1)
	testing.expect_value(t, graph.nodes[3].dependents_start, 4)
	testing.expect_value(t, graph.nodes[3].dependents_count, 0)
}

@(test)
test_dag_graph_build_empty :: proc(t: ^testing.T) {
	dep := make([][]int, 0, context.allocator)
	defer delete(dep)
	graph := dag_graph_build(dep, context.allocator)
	defer dag_graph_destroy(&graph, context.allocator)
	testing.expect_value(t, len(graph.nodes), 0)
	testing.expect_value(t, len(graph.dependents_flat), 0)
}

// ── Single transition ────────────────────────────────────────────────────

@(test)
test_dag_dep_completed_transition :: proc(t: ^testing.T) {
	nodes := make([]Formula_DAG_Node, 2, context.allocator)
	defer delete(nodes)
	nodes[1].dep_remaining = 2

	// First completion: counter 2 -> 1, not ready, no skip.
	testing.expect(t, !dag_dep_completed(nodes, 1, false), "counter 2->1 must not be ready")
	testing.expect_value(t, nodes[1].dep_remaining, 1)
	testing.expect_value(t, nodes[1].skipped, 0)

	// Second completion with parent failure: skip propagates, now ready.
	testing.expect(t, dag_dep_completed(nodes, 1, true), "counter 1->0 must be ready")
	testing.expect_value(t, nodes[1].dep_remaining, 0)
	testing.expect_value(t, nodes[1].skipped, 1)
}

// ── Simulator: success & failure propagation ─────────────────────────────

@(test)
test_dag_sim_chain_success :: proc(t: ^testing.T) {
	dep := make([][]int, 3, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{1}

	result := dag_simulate(dep, DAG_Sim_Config{schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)

	expect_outcomes(t, &result, []DAG_Outcome{.Installed, .Installed, .Installed}, "chain")
	// Strict order: 0 starts/finishes before 1 starts, etc.
	testing.expect_value(t, len(result.events), 6)
	start_order := make([dynamic]int, context.allocator)
	defer delete(start_order)
	for e in result.events {
		if e.kind == .Started do append(&start_order, e.idx)
	}
	testing.expect_value(t, len(start_order), 3)
	if len(start_order) == 3 {
		testing.expect_value(t, start_order[0], 0)
		testing.expect_value(t, start_order[1], 1)
		testing.expect_value(t, start_order[2], 2)
	}
	assert_topo_respected(t, dep, result.events)
}

@(test)
test_dag_sim_leaf_failure_skips_all :: proc(t: ^testing.T) {
	// The core regression test for the skipped-propagation class: a failed
	// root must transitively skip the whole diamond, never attempting them.
	dep := make([][]int, 4, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1, 2}

	fail := make([]bool, 4, context.allocator)
	defer delete(fail)
	fail[0] = true

	result := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)

	expect_outcomes(t, &result, []DAG_Outcome{.Failed, .Skipped, .Skipped, .Skipped}, "leaf-fail")
	for e in result.events {
		testing.expect(t, e.kind != .Started || e.idx == 0, "only node 0 may start")
	}
	assert_topo_respected(t, dep, result.events)
}

@(test)
test_dag_sim_mid_failure_partial :: proc(t: ^testing.T) {
	dep := make([][]int, 4, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1, 2}

	fail := make([]bool, 4, context.allocator)
	defer delete(fail)
	fail[1] = true

	result := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)

	// 0 and 2 install fine; 1 fails; 3 skips (one failed dep is enough).
	expect_outcomes(t, &result, []DAG_Outcome{.Installed, .Failed, .Installed, .Skipped}, "mid-fail")
	assert_topo_respected(t, dep, result.events)
}

@(test)
test_dag_sim_independent_unaffected :: proc(t: ^testing.T) {
	dep := make([][]int, 5, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1, 2}
	// Node 4: no deps, unrelated to the failure.

	fail := make([]bool, 5, context.allocator)
	defer delete(fail)
	fail[0] = true

	result := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)

	expect_outcomes(
		t,
		&result,
		[]DAG_Outcome{.Failed, .Skipped, .Skipped, .Skipped, .Installed},
		"independent",
	)
	assert_topo_respected(t, dep, result.events)
}

@(test)
test_dag_sim_empty :: proc(t: ^testing.T) {
	dep := make([][]int, 0, context.allocator)
	defer delete(dep)
	result := dag_simulate(dep, DAG_Sim_Config{schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)
	testing.expect_value(t, len(result.outcomes), 0)
	testing.expect_value(t, len(result.events), 0)
}

@(test)
test_dag_sim_cycle_documented :: proc(t: ^testing.T) {
	// 0 <-> 1: neither ever becomes ready. The pool path returns with these
	// silently uninstalled (never submitted); the simulator marks them
	// Skipped explicitly instead of hanging. Pinned so a future fix changes
	// this test deliberately, not accidentally.
	dep := make([][]int, 2, context.allocator)
	defer delete(dep)
	dep[0] = []int{1}
	dep[1] = []int{0}

	result := dag_simulate(dep, DAG_Sim_Config{schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&result, context.allocator)

	expect_outcomes(t, &result, []DAG_Outcome{.Skipped, .Skipped}, "cycle")
	for e in result.events {
		testing.expect(t, e.kind == .Skipped, "cyclic nodes must never start")
	}
}

// ── Determinism & schedule invariance ─────────────────────────────────────

@(test)
test_dag_sim_schedule_invariance :: proc(t: ^testing.T) {
	// Fan-out/fan-in with an independent node: rich enough that Fifo, Lifo
	// and Seeded visit different orders.
	dep := make([][]int, 7, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1}
	dep[4] = []int{2}
	dep[5] = []int{3, 4}
	// Node 6: independent.

	fail := make([]bool, 7, context.allocator)
	defer delete(fail)
	fail[2] = true

	fifo := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Fifo}, context.allocator)
	defer dag_sim_result_destroy(&fifo, context.allocator)
	lifo := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Lifo}, context.allocator)
	defer dag_sim_result_destroy(&lifo, context.allocator)
	seeded := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Seeded, seed = 7}, context.allocator)
	defer dag_sim_result_destroy(&seeded, context.allocator)

	// Outcomes invariant across interleavings: failure notification is
	// never lost and no schedule installs what another skips.
	testing.expect_value(t, len(lifo.outcomes), len(fifo.outcomes))
	testing.expect_value(t, len(seeded.outcomes), len(fifo.outcomes))
	for i in 0 ..< len(fifo.outcomes) {
		testing.expectf(t, lifo.outcomes[i] == fifo.outcomes[i], "lifo vs fifo differ at %d", i)
		testing.expectf(t, seeded.outcomes[i] == fifo.outcomes[i], "seeded vs fifo differ at %d", i)
	}

	// Expected outcome: 2 fails; 4 and 5 skip transitively; rest install.
	expect_outcomes(
		t,
		&fifo,
		[]DAG_Outcome{.Installed, .Installed, .Failed, .Installed, .Skipped, .Skipped, .Installed},
		"invariance",
	)

	assert_topo_respected(t, dep, fifo.events)
	assert_topo_respected(t, dep, lifo.events)
	assert_topo_respected(t, dep, seeded.events)
}

@(test)
test_dag_sim_seeded_replay :: proc(t: ^testing.T) {
	// Same seed + same config = same trace. The DST replay contract.
	dep := make([][]int, 7, context.allocator)
	defer delete(dep)
	dep[1] = []int{0}
	dep[2] = []int{0}
	dep[3] = []int{1}
	dep[4] = []int{2}
	dep[5] = []int{3, 4}

	fail := make([]bool, 7, context.allocator)
	defer delete(fail)
	fail[0] = true

	first := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Seeded, seed = 12345}, context.allocator)
	defer dag_sim_result_destroy(&first, context.allocator)
	second := dag_simulate(dep, DAG_Sim_Config{fail = fail[:], schedule = .Seeded, seed = 12345}, context.allocator)
	defer dag_sim_result_destroy(&second, context.allocator)

	testing.expect_value(t, len(second.events), len(first.events))
	for i in 0 ..< min(len(first.events), len(second.events)) {
		testing.expectf(
			t,
			second.events[i] == first.events[i],
			"replay diverged at event %d: %v vs %v",
			i,
			second.events[i],
			first.events[i],
		)
	}
}
