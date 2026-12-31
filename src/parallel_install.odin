// DAG-aware parallel formula install
//
// Uses core:thread.Pool with dynamic task submission.  Each formula node
// starts with dep_remaining = number of dependencies (in this batch).  When a
// task finishes, it decrements its DEPENDENTS' remaining-dep counts; any that
// reach 0 are submitted to the pool.
//
// Thread-safety:
//   - install_bottle / install_source use filesystem paths unique per
//     package (different keg dirs, different store entries), so they
//     don't clobber each other.
//   - Symlinks under PREFIX/bin are per binary name — no two packages
//     share a binary name, so there is no race on the link target.
//     HOMEBREW_PREFIX file links (link_keg_files) are per-package file
//     sets; two formulae rarely ship the same top-level file name, but
//     if they do the `overwrite=false` conflict path in link_one
//     serialises via filesystem atomicity (os.remove+symlink) — a lost
//     race would be retried on next `ubrew link`.
//   - history.json is mutated ONLY through History_Writer
//     (history_writer.odin), the single-writer façade. The file is a
//     single JSON blob, so every mutation is a load → record → save
//     applied synchronously through the writer — no worker touches
//     history.load/save directly.
//   - The error flag is set under a mutex and checked once after the pool
//     finishes.

package main

import "core:fmt"
import "base:intrinsics"
import "core:sync"
import "core:sys/info"
import "core:thread"
import "formula"

// ── DAG node ─────────────────────────────────────────────────────────────

Formula_DAG_Node :: struct {
	dep_remaining:    i32,  // atomic; dep count that must reach 0 before this can run
	skipped:          i32,  // atomic; 1 = a dependency failed, do not install
	dependents_start: int,  // first index in dependents_flat
	dependents_count: int,  // number of dependent entries
}

// Per-run state threaded into every task.
DAG_State :: struct {
	formulas:          []formula.Formula,
	force_flags:       []bool,
	on_request_flags:  []bool,
	nodes:             []Formula_DAG_Node,
	dependents_flat:   []int,
	pool:              ^thread.Pool,
	error_flag:        bool,
	completed:         int, // tasks that ran (installed, no-op, failed, or skipped)
	error_mutex:       sync.Mutex, // guards error_flag and completed
	history_writer:    ^History_Writer, // single writer for history.json
	build_from_source: bool,
}

// ── Pure graph construction (shared by pool path and simulator) ────────
//
// dep_indices[i] lists i's dependencies by index in the batch. The inverted
// adjacency (each node knows its dependents) is built here so the pool path
// and the deterministic simulator (dag_sim.odin) cannot diverge.

DAG_Graph :: struct {
	nodes:           []Formula_DAG_Node,
	dependents_flat: []int,
}

dag_graph_build :: proc(dep_indices: [][]int, allocator := context.allocator) -> DAG_Graph {
	graph: DAG_Graph
	n := len(dep_indices)
	if n == 0 do return graph

	total_deps := 0
	for i in 0 ..< n do total_deps += len(dep_indices[i])

	graph.nodes = make([]Formula_DAG_Node, n, allocator)
	graph.dependents_flat = make([]int, total_deps, allocator)

	// Pass 1: count deps per node (for dep_remaining) and dependent count.
	for i in 0 ..< n {
		graph.nodes[i].dep_remaining = i32(len(dep_indices[i]))
	}
	for i in 0 ..< n {
		for d in dep_indices[i] {
			graph.nodes[d].dependents_count += 1
		}
	}

	// Pass 2: assign start offsets using the counts from pass 1.
	cursor := 0
	for i in 0 ..< n {
		graph.nodes[i].dependents_start = cursor
		cursor += graph.nodes[i].dependents_count
		graph.nodes[i].dependents_count = 0  // reset to use as fill cursor below
	}

	// Pass 3: fill the dependent lists.  dependents_count doubles as fill
	// cursor during this pass.  Fill order is deterministic: ascending node
	// index, ascending dep order within each node.
	for i in 0 ..< n {
		for d in dep_indices[i] {
			pos := graph.nodes[d].dependents_start + graph.nodes[d].dependents_count
			graph.dependents_flat[pos] = i
			graph.nodes[d].dependents_count += 1
		}
	}

	return graph
}

dag_graph_destroy :: proc(graph: ^DAG_Graph, allocator := context.allocator) {
	delete(graph.nodes, allocator)
	delete(graph.dependents_flat, allocator)
	graph.nodes = nil
	graph.dependents_flat = nil
}

// dag_dep_completed applies one completion edge (a finished parent notifying
// dependent dep_idx). It propagates the skip flag when the parent failed or
// was itself skipped, then decrements the dependent's remaining counter.
// Returns true when the dependent became ready (counter reached 0).
//
// Atomics are used (not plain ops) so the pool path — many threads
// notifying concurrently — and the single-threaded simulator share
// identical transition semantics. The skip-store-before-decrement ordering
// is what makes the flag visible to the dependent when it starts.
dag_dep_completed :: proc(nodes: []Formula_DAG_Node, dep_idx: int, parent_failed_or_skipped: bool) -> bool {
	if parent_failed_or_skipped {
		intrinsics.atomic_store(&nodes[dep_idx].skipped, i32(1))
	}
	old := intrinsics.atomic_sub(&nodes[dep_idx].dep_remaining, i32(1))
	return old == 1
}

// ── Task proc ────────────────────────────────────────────────────────────

dag_formula_task :: proc(t: thread.Task) {
	ctx := cast(^DAG_State)t.data
	idx := cast(int)t.user_index
	defer {
		sync.guard(&ctx.error_mutex)
		ctx.completed += 1
	}

	f := &ctx.formulas[idx]
	force := ctx.force_flags[idx]
	on_request := ctx.on_request_flags[idx]

	node := &ctx.nodes[idx]

	// If a dependency failed, skip this formula entirely.
	if intrinsics.atomic_load(&node.skipped) != 0 {
		dag_notify_dependents(ctx, idx)
		return
	}

	// Force removal happens inside install_formula_kernel under the
	// formula lock: exact-match rack removal, parked bottle backups
	// (deleted on success, restored on failure), and source old-keg
	// cleanup. Deleting the rack here, before the lock, could destroy
	// another process's parked backup and marker mid-install.
	// Install the formula. The kernel re-reads the prior version under
	// the formula lock; its report is authoritative for the history
	// decision because any pre-lock snapshot can be stale (a competitor
	// may complete an install, or deferred recovery may restore a parked
	// keg, while this task waits for the lock).
	kernel_report: Install_Kernel_Report
	result := install_formula_kernel(f^, ctx.build_from_source, force, on_request, true, &kernel_report)

	did_install := false
	switch result {
	case .Failed:
		sync.guard(&ctx.error_mutex)
		ctx.error_flag = true
		intrinsics.atomic_store(&node.skipped, i32(1))  // dependents will skip themselves
	case .NoOp:
		// Already installed — skip history.
	case .Success:
		did_install = true
	}

	// Settle the kernel's pending-history obligation under the
	// formula lock: the kernel suppresses its own removal-history
	// write because a report was passed, and submitting here,
	// after it released the lock, would let a competing install
	// record its Install before this attempt's earlier Uninstall.
	// Whoever takes the lock next drains the obligation first;
	// this ack is that drain when nobody beat us to it. Direct
	// submission below is only the fallback for when no
	// obligation could be retained. A completed removal is
	// recorded even when the replacement then fails;
	// Install/Upgrade records stay conditional on success.
	history_handled := false
	if result != .NoOp {
		// Reconcile a kernel-set history_failed against the
		// ack, as the standalone path does: a later payload
		// write may have carried the removal facts, letting
		// the ack record both owed events and clear the flag.
		// Confirm durability before the ack consumes the
		// payload; a settled ack without durable facts may
		// have settled the Uninstall as not owed, unrecorded.
		removal_owed := kernel_report.removed_existing && kernel_report.removed_ubrew_owned && len(kernel_report.removed_version) > 0
		removal_facts_durable := false
		if kernel_report.history_failed && removal_owed {
			removal_facts_durable = removal_facts_durable_for_ack(f.name, &kernel_report)
		}
		handled, settled := ack_kernel_history_obligation(f.name, &kernel_report)
		history_handled = handled
		kernel_report.history_failed = reconcile_history_failed_after_ack(f.name, &kernel_report, handled, settled, removal_owed, removal_facts_durable)
		if handled && !settled {
			sync.guard(&ctx.error_mutex)
			ctx.error_flag = true
		}
	}
	if kernel_report.history_failed {
		sync.guard(&ctx.error_mutex)
		ctx.error_flag = true
	}
	if !history_handled && force && kernel_report.removed_existing && kernel_report.removed_ubrew_owned && len(kernel_report.removed_version) > 0 {
		// Name the version actually removed: removed_existing may be
		// an older keg while the prior version was retained.
		uninstall_ver := kernel_report.removed_version
		if len(uninstall_ver) > 0 {
			dag_submit_history(ctx, History_Op{kind = .Uninstall, name = f.name, version = uninstall_ver, event_id = uninstall_event_id(kernel_report.history_event_id, uninstall_ver) if len(kernel_report.history_event_id) > 0 else ""})
		}
	}
	if !history_handled && did_install {
		if len(kernel_report.prior_version) > 0 && kernel_report.prior_version != f.version && !(force && report_removed_prior(kernel_report, kernel_report.prior_version)) {
			dag_submit_history(ctx, History_Op{kind = .Upgrade, name = f.name, version = f.version, old_version = kernel_report.prior_version, event_id = fmt.tprintf("%s:install", kernel_report.history_event_id) if len(kernel_report.history_event_id) > 0 else ""})
		} else {
			dag_submit_history(ctx, History_Op{kind = .Install, name = f.name, version = f.version, event_id = fmt.tprintf("%s:install", kernel_report.history_event_id) if len(kernel_report.history_event_id) > 0 else ""})
		}
	}

	// Notify dependents: decrement dep_remaining; submit if zero.
	dag_notify_dependents(ctx, idx)
}

// dag_submit_history records one history event for a DAG task. A
// submission failure (corrupt/unreadable history.json, save failure)
// must fail the batch instead of vanishing behind a successful
// install, matching the supervised backend. The installed node is
// NOT marked skipped: the installation completed, so dependents may
// still use it; only the batch result reports the lost event.
dag_submit_history :: proc(ctx: ^DAG_State, op: History_Op) {
	if !history_writer_submit(ctx.history_writer, op) {
		sync.guard(&ctx.error_mutex)
		ctx.error_flag = true
	}
}

// dag_notify_dependents marks dependents skipped when idx failed and
// submits any that became ready to the pool.
dag_notify_dependents :: proc(ctx: ^DAG_State, idx: int) {
	node := &ctx.nodes[idx]
	for i in 0 ..< node.dependents_count {
		dep_idx := ctx.dependents_flat[node.dependents_start + i]
		// A failed dependency: this dependent must not install either.
		// The flag is set before the counter decrement so it is visible
		// when the dependent is submitted (atomic ordering guarantees it).
		parent_bad := intrinsics.atomic_load(&node.skipped) != 0
		if dag_dep_completed(ctx.nodes, dep_idx, parent_bad) {
			// All dependencies satisfied — submit to pool.
			thread.pool_add_task(ctx.pool, context.allocator, dag_formula_task, ctx, dep_idx)
		}
	}
}

// ── Entry point ──────────────────────────────────────────────────────────

run_parallel_formula_install :: proc(
	formulas: []formula.Formula,
	force_flags: []bool,
	on_request_flags: []bool,
	dep_indices: [][]int,   // dep_indices[i] lists deps by their *index in formulas*
	build_from_source: bool,
) -> bool {
	n := len(formulas)
	if n == 0 do return true

	// Fast path for single package: avoid thread pool initialization and thread spawning overhead
	if n == 1 {
		dummy_nodes := [1]Formula_DAG_Node{}
		writer: History_Writer
		ctx := DAG_State {
			formulas          = formulas,
			force_flags       = force_flags,
			on_request_flags  = on_request_flags,
			nodes             = dummy_nodes[:],
			dependents_flat   = nil,
			pool              = nil,
			history_writer    = &writer,
			build_from_source = build_from_source,
		}
		// Synchronous fast path: dag_formula_task runs inside this scope, so
		// the local ctx is valid for the whole call. Cast the address to
		// rawptr to acknowledge it does not escape (dev-2026-12 escape analysis).
		t := thread.Task {
			data = cast(rawptr)&ctx,
			user_index = 0,
		}
		dag_formula_task(t)
		return !ctx.error_flag
	}

	// TINA-supervised child-process batch (default; UBREW_TINA_INSTALLS=0
	// selects the legacy in-process thread pool below). Singles stay
	// in-process via the fast path above regardless of the flag. If nothing
	// was started (event loop unavailable, or prep failed before spawning),
	// the batch falls through to the thread pool.
	if tina_installs_enabled() {
		ok, backend_available := run_parallel_install_tina(formulas, force_flags, on_request_flags, dep_indices, build_from_source)
		if backend_available {
			return ok
		}
	}

	// Size the worker pool.
	cores := 4
	if _, logical, ok := info.cpu_core_count(); ok {
		cores = logical
	}
	num_workers := max(1, min(cores, n))

	// ── Build inverted adjacency: dependents lists ──
	//
	// dep_indices[i] = [d_0, d_1, ...] means "i depends on d_0, d_1".
	// We invert so that each node d knows which nodes depend on it.
	// Shared with the deterministic simulator (dag_sim.odin).

	graph := dag_graph_build(dep_indices, context.allocator)
	nodes := graph.nodes
	dependents_flat := graph.dependents_flat

	// Prepare pool.
	pool: thread.Pool
	writer: History_Writer
	ctx := DAG_State {
		formulas          = formulas,
		force_flags       = force_flags,
		on_request_flags  = on_request_flags,
		nodes             = nodes,
		dependents_flat   = dependents_flat,
		pool              = &pool,
		history_writer    = &writer,
		build_from_source = build_from_source,
	}

	thread.pool_init(&pool, context.allocator, num_workers)
	thread.pool_start(&pool)

	// Seed: nodes whose deps are already zero.
	for i in 0 ..< n {
		if nodes[i].dep_remaining == 0 {
			thread.pool_add_task(&pool, context.allocator, dag_formula_task, &ctx, i)
		}
	}

	thread.pool_finish(&pool)
	thread.pool_destroy(&pool)

	// Nodes in (or downstream of) a dependency cycle are never seeded, so
	// no task runs for them and error_flag stays false. Report the batch as
	// failed instead of success-with-nothing-installed, matching the TINA
	// supervisor's .Skipped handling.
	if ctx.completed < n {
		for i in 0 ..< n {
			if intrinsics.atomic_load(&nodes[i].dep_remaining) > 0 {
				fmt.eprintf("Error: %s was not installed (dependency cycle)\n", formulas[i].name)
			}
		}
		ctx.error_flag = true
	}

	dag_graph_destroy(&graph, context.allocator)

	return !ctx.error_flag
}
