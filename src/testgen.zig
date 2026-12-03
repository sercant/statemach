const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");
const semantics = @import("semantics.zig");

const Machine = ir.Machine;
const StateId = ir.StateId;
const TransitionId = ir.TransitionId;
const StringId = ir.StringId;
const GuardExprId = ir.GuardExprId;
const Config = semantics.Config;
const GuardBinding = semantics.GuardBinding;
const GuardEnv = semantics.GuardEnv;
const ActionPhase = semantics.ActionPhase;

pub const GenerateOptions = struct {
    include_invalid: bool = true,
    max_configs: u32 = 4096,
    max_depth: u32 = 32,
};

pub const TestCategory = enum(u8) {
    transition,
    invalid_event,

    pub fn label(self: TestCategory) []const u8 {
        return switch (self) {
            .transition => "transition",
            .invalid_event => "invalid_event",
        };
    }
};

pub const GuardAssumption = struct {
    name: []const u8,
    value: bool,
};

pub const SetupStep = struct {
    event: []const u8,
    assumptions: []GuardAssumption,
    resulting_states: [][]const u8,

    pub fn deinit(self: *SetupStep, gpa: Allocator) void {
        gpa.free(self.event);
        for (self.assumptions) |a| gpa.free(a.name);
        gpa.free(self.assumptions);
        for (self.resulting_states) |s| gpa.free(s);
        gpa.free(self.resulting_states);
    }
};

pub const ActionExpectation = struct {
    phase: ActionPhase,
    name: []const u8,
};

pub const TestCase = struct {
    id: [9]u8,
    category: TestCategory,
    source_state: []const u8,
    event: []const u8,
    guard_desc: []const u8,
    target_state: []const u8,
    doc: ?[]const u8,
    setup: []SetupStep,
    trigger_assumptions: []GuardAssumption,
    expected_states: [][]const u8,
    expected_actions: []ActionExpectation,

    pub fn deinit(self: *TestCase, gpa: Allocator) void {
        gpa.free(self.source_state);
        gpa.free(self.event);
        gpa.free(self.guard_desc);
        gpa.free(self.target_state);
        if (self.doc) |d| gpa.free(d);
        for (self.setup) |*s| s.deinit(gpa);
        gpa.free(self.setup);
        for (self.trigger_assumptions) |a| gpa.free(a.name);
        gpa.free(self.trigger_assumptions);
        for (self.expected_states) |s| gpa.free(s);
        gpa.free(self.expected_states);
        for (self.expected_actions) |a| gpa.free(a.name);
        gpa.free(self.expected_actions);
    }
};

pub const TestPlan = struct {
    machine_name: []const u8,
    initial_states: [][]const u8,
    cases: []TestCase,

    pub fn deinit(self: *TestPlan, gpa: Allocator) void {
        gpa.free(self.machine_name);
        for (self.initial_states) |s| gpa.free(s);
        gpa.free(self.initial_states);
        for (self.cases) |*c| c.deinit(gpa);
        gpa.free(self.cases);
    }
};

const BfsNode = struct {
    config: Config,
    parent: ?u32,
    depth: u32,
    via_event: ?StringId,
    via_assumptions: []GuardBinding,
};

const ConfigTable = struct {
    nodes: std.ArrayList(BfsNode) = .empty,
    buckets: std.HashMapUnmanaged(u32, void, NodeContext, std.hash_map.default_max_load_percentage) = .empty,

    const NodeContext = struct {
        nodes: *const std.ArrayList(BfsNode),

        pub fn hash(ctx: @This(), idx: u32) u64 {
            return ctx.nodes.items[idx].config.hash();
        }

        pub fn eql(ctx: @This(), a: u32, b: u32) bool {
            return ctx.nodes.items[a].config.eql(&ctx.nodes.items[b].config);
        }
    };

    const ConfigAdapter = struct {
        nodes: *const std.ArrayList(BfsNode),

        pub fn hash(_: @This(), key: *const Config) u64 {
            return key.hash();
        }

        pub fn eql(ctx: @This(), key: *const Config, idx: u32) bool {
            return key.eql(&ctx.nodes.items[idx].config);
        }
    };

    fn deinit(self: *ConfigTable, gpa: Allocator) void {
        for (self.nodes.items) |*n| {
            n.config.deinit(gpa);
            gpa.free(n.via_assumptions);
        }
        self.nodes.deinit(gpa);
        self.buckets.deinit(gpa);
    }

    fn contains(self: *const ConfigTable, cfg: *const Config) bool {
        const adapter: ConfigAdapter = .{ .nodes = &self.nodes };
        return self.buckets.getKeyAdapted(cfg, adapter) != null;
    }

    fn append(self: *ConfigTable, gpa: Allocator, node: BfsNode) !u32 {
        const idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(gpa, node);
        const ctx: NodeContext = .{ .nodes = &self.nodes };
        try self.buckets.putContext(gpa, idx, {}, ctx);
        return idx;
    }
};

pub fn computeStableId(source_state: []const u8, event: []const u8, guard_desc: []const u8, target_state: []const u8) [9]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(source_state);
    hasher.update("\x00");
    hasher.update(event);
    hasher.update("\x00");
    hasher.update(guard_desc);
    hasher.update("\x00");
    hasher.update(target_state);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    var out: [9]u8 = undefined;
    out[0] = 'T';
    out[1] = 'C';
    out[2] = '-';
    const hex = "0123456789abcdef";
    for (0..3) |i| {
        out[3 + i * 2] = hex[digest[i] >> 4];
        out[3 + i * 2 + 1] = hex[digest[i] & 0x0f];
    }
    return out;
}

pub fn generate(gpa: Allocator, machine: *const Machine, options: GenerateOptions) !TestPlan {
    var cases: std.ArrayList(TestCase) = .empty;
    errdefer {
        for (cases.items) |*c| c.deinit(gpa);
        cases.deinit(gpa);
    }

    const n_states = machine.stateCount();
    const n_trans = machine.transitionCount();

    const coupled_regions = try computeCoupledRegions(gpa, machine);
    defer gpa.free(coupled_regions);

    const covered_trans = try gpa.alloc(bool, n_trans);
    defer gpa.free(covered_trans);
    @memset(covered_trans, false);

    const seen_local = try gpa.alloc(bool, n_states);
    defer gpa.free(seen_local);
    @memset(seen_local, false);

    var table: ConfigTable = .{};
    defer table.deinit(gpa);

    var base_actions: std.ArrayList(semantics.ActionRecord) = .empty;
    defer base_actions.deinit(gpa);
    var base_cfg = try semantics.initConfigUnsettled(gpa, machine, &base_actions);
    defer base_cfg.deinit(gpa);

    var init_outcomes: std.ArrayList(SettledOutcome) = .empty;
    defer {
        for (init_outcomes.items) |*o| o.deinit(gpa);
        init_outcomes.deinit(gpa);
    }
    try settleAlwaysBranches(gpa, machine, &base_cfg, &.{}, &.{}, base_actions.items, 0, &init_outcomes);

    for (init_outcomes.items) |*outcome| {
        for (outcome.fired_transitions) |tid| {
            if (!covered_trans[tid]) {
                covered_trans[tid] = true;
                const tc = try buildTransitionTestCase(
                    gpa,
                    machine,
                    &table,
                    null,
                    tid,
                    "(initial)",
                    outcome.bindings,
                    &outcome.config,
                    outcome.actions,
                );
                try cases.append(gpa, tc);
            }
        }
        if (table.nodes.items.len < options.max_configs and !table.contains(&outcome.config)) {
            markConfigLocalStates(machine, &outcome.config, seen_local);
            var cfg_clone = try outcome.config.clone(gpa);
            errdefer cfg_clone.deinit(gpa);
            const dup_bindings = try gpa.dupe(GuardBinding, outcome.bindings);
            errdefer gpa.free(dup_bindings);
            _ = try table.append(gpa, .{
                .config = cfg_clone,
                .parent = null,
                .depth = 0,
                .via_event = null,
                .via_assumptions = dup_bindings,
            });
        }
    }

    const initial_states = try formatConfigLeaves(gpa, machine, &table.nodes.items[0].config);
    errdefer {
        for (initial_states) |s| gpa.free(s);
        gpa.free(initial_states);
    }

    var queue_idx: usize = 0;
    while (queue_idx < table.nodes.items.len) : (queue_idx += 1) {
        const node_idx: u32 = @intCast(queue_idx);
        const depth = table.nodes.items[node_idx].depth;

        // Collect active transitions (event-triggered) on active states in declaration order.
        var active_trans: std.ArrayList(TransitionId) = .empty;
        defer active_trans.deinit(gpa);
        try collectCandidateTransitions(gpa, machine, &table.nodes.items[node_idx].config, &active_trans);

        for (active_trans.items) |tid| {
            const ev_id = machine.transition_events[tid] orelse continue;

            // Find satisfying guard assignment for `tid` that also falsifies any higher-priority shadowing guards.
            const maybe_bindings = try solveTransitionGuards(gpa, machine, tid, &table.nodes.items[node_idx].config);
            const bindings = maybe_bindings orelse continue;
            defer gpa.free(bindings);

            var mid_cfg = try table.nodes.items[node_idx].config.clone(gpa);
            defer mid_cfg.deinit(gpa);

            var selected: std.ArrayList(TransitionId) = .empty;
            defer selected.deinit(gpa);
            try semantics.selectEnabledTransitions(gpa, machine, &mid_cfg, ev_id, .{ .bindings = bindings }, &selected);
            if (selected.items.len == 0) continue;

            var mid_fired: std.ArrayList(TransitionId) = .empty;
            defer mid_fired.deinit(gpa);
            var mid_actions: std.ArrayList(semantics.ActionRecord) = .empty;
            defer mid_actions.deinit(gpa);
            try semantics.executeMicrostep(gpa, machine, &mid_cfg, selected.items, &mid_fired, &mid_actions);

            var step_outcomes: std.ArrayList(SettledOutcome) = .empty;
            defer {
                for (step_outcomes.items) |*o| o.deinit(gpa);
                step_outcomes.deinit(gpa);
            }
            try settleAlwaysBranches(gpa, machine, &mid_cfg, bindings, mid_fired.items, mid_actions.items, 0, &step_outcomes);

            for (step_outcomes.items) |*outcome| {
                var any_newly_covered = false;
                for (outcome.fired_transitions) |fired_tid| {
                    if (!covered_trans[fired_tid]) {
                        covered_trans[fired_tid] = true;
                        any_newly_covered = true;
                        const tc = try buildTransitionTestCase(
                            gpa,
                            machine,
                            &table,
                            node_idx,
                            fired_tid,
                            machine.getString(ev_id),
                            outcome.bindings,
                            &outcome.config,
                            outcome.actions,
                        );
                        try cases.append(gpa, tc);
                    }
                }

                if (depth < options.max_depth and table.nodes.items.len < options.max_configs and !table.contains(&outcome.config)) {
                    const is_uncoupled_local = isUncoupledLocalStep(machine, coupled_regions, outcome.fired_transitions);
                    const has_new_local = hasUnseenLocalState(machine, &outcome.config, seen_local);
                    if (!is_uncoupled_local or has_new_local or any_newly_covered) {
                        markConfigLocalStates(machine, &outcome.config, seen_local);
                        var cfg_clone = try outcome.config.clone(gpa);
                        errdefer cfg_clone.deinit(gpa);
                        const dup_bindings = try gpa.dupe(GuardBinding, outcome.bindings);
                        errdefer gpa.free(dup_bindings);
                        _ = try table.append(gpa, .{
                            .config = cfg_clone,
                            .parent = node_idx,
                            .depth = depth + 1,
                            .via_event = ev_id,
                            .via_assumptions = dup_bindings,
                        });
                    }
                }
            }
        }
    }

    if (options.include_invalid) {
        try generateInvalidCases(gpa, machine, &table, &cases);
    }

    const machine_name = try gpa.dupe(u8, machine.stateName(0));
    return .{
        .machine_name = machine_name,
        .initial_states = initial_states,
        .cases = try cases.toOwnedSlice(gpa),
    };
}

fn generateInvalidCases(
    gpa: Allocator,
    machine: *const Machine,
    table: *const ConfigTable,
    cases: *std.ArrayList(TestCase),
) !void {
    const n_states = machine.stateCount();
    const n_trans = machine.transitionCount();

    const covered_neg_guard = try gpa.alloc(bool, n_trans);
    defer gpa.free(covered_neg_guard);
    @memset(covered_neg_guard, false);

    const checked_leaf = try gpa.alloc(bool, n_states);
    defer gpa.free(checked_leaf);
    @memset(checked_leaf, false);

    // Collect distinct events in declaration order.
    var all_events: std.ArrayList(StringId) = .empty;
    defer all_events.deinit(gpa);
    for (0..n_trans) |i| {
        const ev = machine.transition_events[i] orelse continue;
        var seen = false;
        for (all_events.items) |existing| {
            if (existing == ev) {
                seen = true;
                break;
            }
        }
        if (!seen) try all_events.append(gpa, ev);
    }

    var leaves: std.ArrayList(StateId) = .empty;
    defer leaves.deinit(gpa);
    var active_trans: std.ArrayList(TransitionId) = .empty;
    defer active_trans.deinit(gpa);
    var blocked_events: std.ArrayList(StringId) = .empty;
    defer blocked_events.deinit(gpa);

    for (table.nodes.items, 0..) |*node, idx| {
        const node_idx: u32 = @intCast(idx);
        leaves.clearRetainingCapacity();
        try node.config.activeLeaves(machine, gpa, &leaves);

        // 1. Negated guard cases
        active_trans.clearRetainingCapacity();
        try collectCandidateTransitions(gpa, machine, &node.config, &active_trans);
        blocked_events.clearRetainingCapacity();

        for (active_trans.items) |tid| {
            const ev = machine.transition_events[tid] orelse continue;
            const gid = machine.transition_guards[tid] orelse continue;
            if (covered_neg_guard[tid]) continue;

            if (try solveAllGuardsFalseForEvent(gpa, machine, ev, active_trans.items, &node.config)) |false_bindings| {
                defer gpa.free(false_bindings);
                var test_cfg = try node.config.clone(gpa);
                defer test_cfg.deinit(gpa);
                var res = try semantics.step(gpa, machine, &test_cfg, ev, .{ .bindings = false_bindings });
                defer res.deinit(gpa);

                if (!res.fired) {
                    covered_neg_guard[tid] = true;
                    try blocked_events.append(gpa, ev);
                    const tc = try buildInvalidTestCase(
                        gpa,
                        machine,
                        table,
                        node_idx,
                        machine.stateQualifiedName(machine.transition_sources[tid]),
                        machine.getString(ev),
                        false_bindings,
                        gid,
                    );
                    try cases.append(gpa, tc);
                }
            }
        }

        // 2. Unhandled events for newly reached leaf states
        var has_unchecked_leaf = false;
        for (leaves.items) |leaf| {
            if (!checked_leaf[leaf]) {
                has_unchecked_leaf = true;
                break;
            }
        }
        if (!has_unchecked_leaf) continue;

        var leaf_names: std.ArrayList([]const u8) = .empty;
        defer leaf_names.deinit(gpa);
        for (leaves.items) |leaf| {
            checked_leaf[leaf] = true;
            try leaf_names.append(gpa, machine.stateQualifiedName(leaf));
        }
        const joined_leaves = try std.mem.join(gpa, ", ", leaf_names.items);
        defer gpa.free(joined_leaves);

        for (all_events.items) |ev| {
            var already_emitted = false;
            for (blocked_events.items) |be| {
                if (be == ev) {
                    already_emitted = true;
                    break;
                }
            }
            if (already_emitted) continue;

            // Skip events that already have an active unguarded or satisfiable transition here unless all guards fail.
            var has_active_handler = false;
            for (active_trans.items) |tid| {
                if (machine.transition_events[tid] == ev) {
                    has_active_handler = true;
                    break;
                }
            }
            if (has_active_handler) continue;

            var test_cfg = try node.config.clone(gpa);
            defer test_cfg.deinit(gpa);
            var res = try semantics.step(gpa, machine, &test_cfg, ev, .{});
            defer res.deinit(gpa);

            if (!res.fired) {
                const tc = try buildInvalidTestCase(
                    gpa,
                    machine,
                    table,
                    node_idx,
                    joined_leaves,
                    machine.getString(ev),
                    &.{},
                    null,
                );
                try cases.append(gpa, tc);
            }
        }
    }
}

fn buildTransitionTestCase(
    gpa: Allocator,
    machine: *const Machine,
    table: *const ConfigTable,
    setup_node_idx: ?u32,
    tid: TransitionId,
    trigger_event: []const u8,
    trigger_bindings: []const GuardBinding,
    result_config: *const Config,
    actions: []const semantics.ActionRecord,
) !TestCase {
    const src_qname = machine.stateQualifiedName(machine.transition_sources[tid]);
    const ev_str = if (machine.transition_events[tid]) |ev| machine.getString(ev) else "(always)";
    const guard_str = if (machine.transition_guards[tid]) |gid|
        try machine.formatGuardAlloc(gpa, gid)
    else
        try gpa.dupe(u8, "");
    errdefer gpa.free(guard_str);

    const tgt_str = if (machine.transition_targets[tid]) |tgt|
        try gpa.dupe(u8, machine.stateQualifiedName(tgt))
    else
        try gpa.dupe(u8, "(internal)");
    errdefer gpa.free(tgt_str);

    const id = computeStableId(src_qname, ev_str, guard_str, tgt_str);

    const setup = try buildSetupSteps(gpa, machine, table, setup_node_idx);
    errdefer {
        for (setup) |*s| s.deinit(gpa);
        gpa.free(setup);
    }

    const assumptions = try dupAssumptions(gpa, machine, trigger_bindings);
    errdefer {
        for (assumptions) |a| gpa.free(a.name);
        gpa.free(assumptions);
    }

    const expected_states = try formatConfigLeaves(gpa, machine, result_config);
    errdefer {
        for (expected_states) |s| gpa.free(s);
        gpa.free(expected_states);
    }

    const expected_actions = try gpa.alloc(ActionExpectation, actions.len);
    errdefer gpa.free(expected_actions);
    var built_actions: usize = 0;
    errdefer {
        for (expected_actions[0..built_actions]) |a| gpa.free(a.name);
    }
    for (actions, 0..) |act, i| {
        expected_actions[i] = .{
            .phase = act.phase,
            .name = try gpa.dupe(u8, machine.getString(act.action)),
        };
        built_actions += 1;
    }

    const doc = if (machine.transition_docs[tid]) |did|
        try gpa.dupe(u8, machine.getString(did))
    else
        null;

    return .{
        .id = id,
        .category = .transition,
        .source_state = try gpa.dupe(u8, src_qname),
        .event = try gpa.dupe(u8, trigger_event),
        .guard_desc = guard_str,
        .target_state = tgt_str,
        .doc = doc,
        .setup = setup,
        .trigger_assumptions = assumptions,
        .expected_states = expected_states,
        .expected_actions = expected_actions,
    };
}

fn buildInvalidTestCase(
    gpa: Allocator,
    machine: *const Machine,
    table: *const ConfigTable,
    node_idx: u32,
    source_label: []const u8,
    event_name: []const u8,
    trigger_bindings: []const GuardBinding,
    negated_guard: ?GuardExprId,
) !TestCase {
    const guard_str = if (negated_guard) |gid| blk: {
        const raw = try machine.formatGuardAlloc(gpa, gid);
        defer gpa.free(raw);
        break :blk try std.fmt.allocPrint(gpa, "!({s})", .{raw});
    } else try gpa.dupe(u8, "");
    errdefer gpa.free(guard_str);

    const tgt_str = try gpa.dupe(u8, "(unchanged)");
    errdefer gpa.free(tgt_str);

    const id = computeStableId(source_label, event_name, guard_str, "INVALID");

    const setup = try buildSetupSteps(gpa, machine, table, node_idx);
    errdefer {
        for (setup) |*s| s.deinit(gpa);
        gpa.free(setup);
    }

    const assumptions = try dupAssumptions(gpa, machine, trigger_bindings);
    errdefer {
        for (assumptions) |a| gpa.free(a.name);
        gpa.free(assumptions);
    }

    const expected_states = try formatConfigLeaves(gpa, machine, &table.nodes.items[node_idx].config);
    errdefer {
        for (expected_states) |s| gpa.free(s);
        gpa.free(expected_states);
    }

    return .{
        .id = id,
        .category = .invalid_event,
        .source_state = try gpa.dupe(u8, source_label),
        .event = try gpa.dupe(u8, event_name),
        .guard_desc = guard_str,
        .target_state = tgt_str,
        .doc = null,
        .setup = setup,
        .trigger_assumptions = assumptions,
        .expected_states = expected_states,
        .expected_actions = try gpa.alloc(ActionExpectation, 0),
    };
}

fn buildSetupSteps(gpa: Allocator, machine: *const Machine, table: *const ConfigTable, target_node_idx: ?u32) ![]SetupStep {
    const start_idx = target_node_idx orelse return try gpa.alloc(SetupStep, 0);

    var chain: std.ArrayList(u32) = .empty;
    defer chain.deinit(gpa);

    var cur: ?u32 = start_idx;
    while (cur) |idx| {
        const node = &table.nodes.items[idx];
        if (node.parent == null) {
            if (node.via_assumptions.len > 0) {
                try chain.append(gpa, idx);
            }
            break;
        }
        try chain.append(gpa, idx);
        cur = node.parent;
    }

    const steps = try gpa.alloc(SetupStep, chain.items.len);
    errdefer gpa.free(steps);
    var built: usize = 0;
    errdefer {
        for (steps[0..built]) |*s| s.deinit(gpa);
    }

    var out_i: usize = 0;
    var i = chain.items.len;
    while (i > 0) {
        i -= 1;
        const n = &table.nodes.items[chain.items[i]];
        const ev_name = if (n.via_event) |ev| machine.getString(ev) else "(initial)";
        steps[out_i] = .{
            .event = try gpa.dupe(u8, ev_name),
            .assumptions = try dupAssumptions(gpa, machine, n.via_assumptions),
            .resulting_states = try formatConfigLeaves(gpa, machine, &n.config),
        };
        built += 1;
        out_i += 1;
    }
    return steps;
}

fn dupAssumptions(gpa: Allocator, machine: *const Machine, bindings: []const GuardBinding) ![]GuardAssumption {
    const out = try gpa.alloc(GuardAssumption, bindings.len);
    errdefer gpa.free(out);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |a| gpa.free(a.name);
    }
    for (bindings, 0..) |b, i| {
        out[i] = .{
            .name = try gpa.dupe(u8, machine.getString(b.name)),
            .value = b.value,
        };
        built += 1;
    }
    return out;
}

fn formatConfigLeaves(gpa: Allocator, machine: *const Machine, cfg: *const Config) ![][]const u8 {
    var leaves: std.ArrayList(StateId) = .empty;
    defer leaves.deinit(gpa);
    try cfg.activeLeaves(machine, gpa, &leaves);

    const out = try gpa.alloc([]const u8, leaves.items.len);
    errdefer gpa.free(out);
    var built: usize = 0;
    errdefer {
        for (out[0..built]) |s| gpa.free(s);
    }
    for (leaves.items, 0..) |sid, i| {
        out[i] = try gpa.dupe(u8, machine.stateQualifiedName(sid));
        built += 1;
    }
    return out;
}

fn collectCandidateTransitions(
    gpa: Allocator,
    machine: *const Machine,
    cfg: *const Config,
    out: *std.ArrayList(TransitionId),
) !void {
    for (0..machine.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        if (!cfg.isActive(sid)) continue;
        for (machine.stateTransitions(sid)) |tid| {
            if (machine.transition_events[tid] != null) {
                try out.append(gpa, tid);
            }
        }
    }
}

fn collectOpaqueVars(
    machine: *const Machine,
    gid: GuardExprId,
    gpa: Allocator,
    vars: *std.ArrayList(StringId),
) !void {
    switch (machine.guards[gid]) {
        .opaque_name => |op| {
            for (vars.items) |existing| {
                if (existing == op.name) return;
            }
            try vars.append(gpa, op.name);
        },
        .in_state => {},
        .not => |inner| try collectOpaqueVars(machine, inner, gpa, vars),
        .and_op => |op| {
            try collectOpaqueVars(machine, op.lhs, gpa, vars);
            try collectOpaqueVars(machine, op.rhs, gpa, vars);
        },
    }
}

const max_macrostep_branches: usize = 64;

const SettledOutcome = struct {
    config: Config,
    bindings: []GuardBinding,
    fired_transitions: []TransitionId,
    actions: []semantics.ActionRecord,

    fn deinit(self: *SettledOutcome, gpa: Allocator) void {
        self.config.deinit(gpa);
        gpa.free(self.bindings);
        gpa.free(self.fired_transitions);
        gpa.free(self.actions);
    }
};

fn appendSettledOutcome(
    gpa: Allocator,
    config: *const Config,
    bindings: []const GuardBinding,
    fired_transitions: []const TransitionId,
    actions: []const semantics.ActionRecord,
    outcomes: *std.ArrayList(SettledOutcome),
) Allocator.Error!void {
    var cfg_clone = try config.clone(gpa);
    errdefer cfg_clone.deinit(gpa);
    const bindings_clone = try gpa.dupe(GuardBinding, bindings);
    errdefer gpa.free(bindings_clone);
    const fired_clone = try gpa.dupe(TransitionId, fired_transitions);
    errdefer gpa.free(fired_clone);
    const actions_clone = try gpa.dupe(semantics.ActionRecord, actions);
    errdefer gpa.free(actions_clone);
    try outcomes.append(gpa, .{
        .config = cfg_clone,
        .bindings = bindings_clone,
        .fired_transitions = fired_clone,
        .actions = actions_clone,
    });
}

fn collectActiveAlwaysTransitions(
    gpa: Allocator,
    machine: *const Machine,
    cfg: *const Config,
    out: *std.ArrayList(TransitionId),
) Allocator.Error!void {
    for (0..machine.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        if (!cfg.isActive(sid)) continue;
        for (machine.stateTransitions(sid)) |tid| {
            if (machine.transition_events[tid] == null) {
                try out.append(gpa, tid);
            }
        }
    }
}

fn bindingContains(bindings: []const GuardBinding, name: StringId) bool {
    for (bindings) |b| {
        if (b.name == name) return true;
    }
    return false;
}

fn guardHasFreeOpaqueVar(machine: *const Machine, gid: GuardExprId, fixed: []const GuardBinding) bool {
    return switch (machine.guards[gid]) {
        .opaque_name => |op| !bindingContains(fixed, op.name),
        .in_state => false,
        .not => |inner| guardHasFreeOpaqueVar(machine, inner, fixed),
        .and_op => |op| guardHasFreeOpaqueVar(machine, op.lhs, fixed) or guardHasFreeOpaqueVar(machine, op.rhs, fixed),
    };
}

fn hasFreeOpaqueAlways(machine: *const Machine, active_always: []const TransitionId, fixed: []const GuardBinding) bool {
    for (active_always) |tid| {
        const gid = machine.transition_guards[tid] orelse continue;
        if (guardHasFreeOpaqueVar(machine, gid, fixed)) return true;
    }
    return false;
}

fn settleAlwaysBranches(
    gpa: Allocator,
    machine: *const Machine,
    config: *const Config,
    fixed_bindings: []const GuardBinding,
    fired_transitions: []const TransitionId,
    actions: []const semantics.ActionRecord,
    depth: usize,
    outcomes: *std.ArrayList(SettledOutcome),
) semantics.SemanticsError!void {
    if (outcomes.items.len >= max_macrostep_branches) return;

    var active_always: std.ArrayList(TransitionId) = .empty;
    defer active_always.deinit(gpa);
    try collectActiveAlwaysTransitions(gpa, machine, config, &active_always);

    if (active_always.items.len == 0) {
        try appendSettledOutcome(gpa, config, fixed_bindings, fired_transitions, actions, outcomes);
        return;
    }

    var selected: std.ArrayList(TransitionId) = .empty;
    defer selected.deinit(gpa);

    if (!hasFreeOpaqueAlways(machine, active_always.items, fixed_bindings)) {
        try semantics.selectEnabledTransitions(gpa, machine, config, null, .{ .bindings = fixed_bindings }, &selected);
        if (selected.items.len == 0) {
            try appendSettledOutcome(gpa, config, fixed_bindings, fired_transitions, actions, outcomes);
            return;
        }
        if (depth >= semantics.max_macrosteps) return error.MacrostepCycleLimit;

        var next_cfg = try config.clone(gpa);
        defer next_cfg.deinit(gpa);
        var next_fired: std.ArrayList(TransitionId) = .empty;
        defer next_fired.deinit(gpa);
        try next_fired.appendSlice(gpa, fired_transitions);
        var next_actions: std.ArrayList(semantics.ActionRecord) = .empty;
        defer next_actions.deinit(gpa);
        try next_actions.appendSlice(gpa, actions);

        try semantics.executeMicrostep(gpa, machine, &next_cfg, selected.items, &next_fired, &next_actions);
        try settleAlwaysBranches(gpa, machine, &next_cfg, fixed_bindings, next_fired.items, next_actions.items, depth + 1, outcomes);
        return;
    }

    var seen_selected: std.ArrayList([]TransitionId) = .empty;
    defer {
        for (seen_selected.items) |s| gpa.free(s);
        seen_selected.deinit(gpa);
    }

    for (active_always.items) |tid| {
        if (outcomes.items.len >= max_macrostep_branches) return;

        const bindings = (try solveTransitionGuardsWithFixed(gpa, machine, tid, config, fixed_bindings)) orelse continue;
        defer gpa.free(bindings);

        selected.clearRetainingCapacity();
        try semantics.selectEnabledTransitions(gpa, machine, config, null, .{ .bindings = bindings }, &selected);
        if (selected.items.len == 0) continue;

        var dup = false;
        for (seen_selected.items) |prev| {
            if (std.mem.eql(TransitionId, prev, selected.items)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        try seen_selected.append(gpa, try gpa.dupe(TransitionId, selected.items));

        if (depth >= semantics.max_macrosteps) return error.MacrostepCycleLimit;

        var next_cfg = try config.clone(gpa);
        defer next_cfg.deinit(gpa);
        var next_fired: std.ArrayList(TransitionId) = .empty;
        defer next_fired.deinit(gpa);
        try next_fired.appendSlice(gpa, fired_transitions);
        var next_actions: std.ArrayList(semantics.ActionRecord) = .empty;
        defer next_actions.deinit(gpa);
        try next_actions.appendSlice(gpa, actions);

        try semantics.executeMicrostep(gpa, machine, &next_cfg, selected.items, &next_fired, &next_actions);
        try settleAlwaysBranches(gpa, machine, &next_cfg, bindings, next_fired.items, next_actions.items, depth + 1, outcomes);
    }

    if (outcomes.items.len < max_macrostep_branches) {
        if (try solveAllAlwaysFalseWithFixed(gpa, machine, active_always.items, config, fixed_bindings)) |false_bindings| {
            defer gpa.free(false_bindings);
            selected.clearRetainingCapacity();
            try semantics.selectEnabledTransitions(gpa, machine, config, null, .{ .bindings = false_bindings }, &selected);
            if (selected.items.len == 0) {
                try appendSettledOutcome(gpa, config, false_bindings, fired_transitions, actions, outcomes);
            }
        }
    }
}

fn solveTransitionGuards(
    gpa: Allocator,
    machine: *const Machine,
    tid: TransitionId,
    cfg: *const Config,
) !?[]GuardBinding {
    return solveTransitionGuardsWithFixed(gpa, machine, tid, cfg, &.{});
}

/// Finds opaque guard bindings extending `fixed_bindings` so `tid` can fire in `cfg` without being shadowed
/// by earlier sibling transitions on `tid.source` or active strict-descendant transitions.
fn solveTransitionGuardsWithFixed(
    gpa: Allocator,
    machine: *const Machine,
    tid: TransitionId,
    cfg: *const Config,
    fixed_bindings: []const GuardBinding,
) !?[]GuardBinding {
    const ev = machine.transition_events[tid];
    const src = machine.transition_sources[tid];

    var must_be_false: std.ArrayList(GuardExprId) = .empty;
    defer must_be_false.deinit(gpa);

    // 1. Earlier sibling transitions on `src` with the same event
    for (machine.stateTransitions(src)) |sib| {
        if (sib == tid) break;
        if (machine.transition_events[sib] != ev) continue;
        const sib_gid = machine.transition_guards[sib] orelse return null; // unguarded earlier sibling always shadows
        try must_be_false.append(gpa, sib_gid);
    }

    // 2. Active strict-descendant transitions on the same event (which would preempt `src`)
    for (1..machine.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        if (!cfg.isActive(sid)) continue;
        if (!machine.isStrictDescendant(sid, src)) continue;
        for (machine.stateTransitions(sid)) |desc_tid| {
            if (machine.transition_events[desc_tid] != ev) continue;
            const desc_gid = machine.transition_guards[desc_tid] orelse return null; // unguarded active descendant preempts
            try must_be_false.append(gpa, desc_gid);
        }
    }

    const must_be_true: []const GuardExprId = if (machine.transition_guards[tid]) |gid| &.{gid} else &.{};
    return solveGuardSystemWithFixed(gpa, machine, must_be_true, must_be_false.items, cfg, fixed_bindings);
}

fn solveAllAlwaysFalseWithFixed(
    gpa: Allocator,
    machine: *const Machine,
    active_always: []const TransitionId,
    cfg: *const Config,
    fixed_bindings: []const GuardBinding,
) !?[]GuardBinding {
    var must_be_false: std.ArrayList(GuardExprId) = .empty;
    defer must_be_false.deinit(gpa);

    for (active_always) |tid| {
        const gid = machine.transition_guards[tid] orelse return null;
        try must_be_false.append(gpa, gid);
    }

    return solveGuardSystemWithFixed(gpa, machine, &.{}, must_be_false.items, cfg, fixed_bindings);
}

/// Finds opaque guard bindings making every active transition for `ev` evaluate to false in `cfg`.
fn solveAllGuardsFalseForEvent(
    gpa: Allocator,
    machine: *const Machine,
    ev: StringId,
    active_trans: []const TransitionId,
    cfg: *const Config,
) !?[]GuardBinding {
    var must_be_false: std.ArrayList(GuardExprId) = .empty;
    defer must_be_false.deinit(gpa);

    for (active_trans) |tid| {
        if (machine.transition_events[tid] != ev) continue;
        const gid = machine.transition_guards[tid] orelse return null; // unguarded transition always fires
        try must_be_false.append(gpa, gid);
    }

    return solveGuardSystemWithFixed(gpa, machine, &.{}, must_be_false.items, cfg, &.{});
}

fn solveGuardSystemWithFixed(
    gpa: Allocator,
    machine: *const Machine,
    must_be_true: []const GuardExprId,
    must_be_false: []const GuardExprId,
    cfg: *const Config,
    fixed_bindings: []const GuardBinding,
) !?[]GuardBinding {
    var all_vars: std.ArrayList(StringId) = .empty;
    defer all_vars.deinit(gpa);

    for (must_be_true) |gid| try collectOpaqueVars(machine, gid, gpa, &all_vars);
    for (must_be_false) |gid| try collectOpaqueVars(machine, gid, gpa, &all_vars);

    var free_vars: std.ArrayList(StringId) = .empty;
    defer free_vars.deinit(gpa);
    for (all_vars.items) |v| {
        if (!bindingContains(fixed_bindings, v)) {
            try free_vars.append(gpa, v);
        }
    }

    const fixed_len = fixed_bindings.len;
    const k = free_vars.items.len;

    if (k > 12) {
        const bindings = try gpa.alloc(GuardBinding, fixed_len + k);
        @memcpy(bindings[0..fixed_len], fixed_bindings);
        for ([_]bool{ true, false }) |val| {
            for (free_vars.items, 0..) |v, i| bindings[fixed_len + i] = .{ .name = v, .value = val };
            if (checkGuardSystem(machine, must_be_true, must_be_false, cfg, .{ .bindings = bindings })) {
                return bindings;
            }
        }
        gpa.free(bindings);
        return null;
    }

    const total: usize = @as(usize, 1) << @intCast(k);
    const trial = try gpa.alloc(GuardBinding, fixed_len + k);
    defer gpa.free(trial);
    @memcpy(trial[0..fixed_len], fixed_bindings);

    for (0..total) |mask| {
        for (free_vars.items, 0..) |v, i| {
            // Try `true` first when mask == 0
            const bit_is_false = ((mask >> @intCast(i)) & 1) == 1;
            trial[fixed_len + i] = .{ .name = v, .value = !bit_is_false };
        }
        if (checkGuardSystem(machine, must_be_true, must_be_false, cfg, .{ .bindings = trial })) {
            var sol_vals: [12]bool = undefined;
            for (0..k) |i| sol_vals[i] = trial[fixed_len + i].value;

            // Prune free variables that are don't-cares under the remaining bindings.
            var kept_mask: u16 = @intCast((@as(usize, 1) << @intCast(k)) - 1);
            for (0..k) |drop_i| {
                const cand_mask = kept_mask & ~(@as(u16, 1) << @intCast(drop_i));
                var dc_indices: [12]usize = undefined;
                var dc_count: usize = 0;
                for (0..k) |j| {
                    if ((cand_mask & (@as(u16, 1) << @intCast(j))) != 0) {
                        trial[fixed_len + j].value = sol_vals[j];
                    } else {
                        dc_indices[dc_count] = j;
                        dc_count += 1;
                    }
                }
                const dc_total: usize = @as(usize, 1) << @intCast(dc_count);
                var all_ok = true;
                for (0..dc_total) |dc_mask| {
                    for (0..dc_count) |d| {
                        trial[fixed_len + dc_indices[d]].value = ((dc_mask >> @intCast(d)) & 1) == 1;
                    }
                    if (!checkGuardSystem(machine, must_be_true, must_be_false, cfg, .{ .bindings = trial })) {
                        all_ok = false;
                        break;
                    }
                }
                if (all_ok) kept_mask = cand_mask;
            }

            const kept_count: usize = @popCount(kept_mask);
            const out = try gpa.alloc(GuardBinding, fixed_len + kept_count);
            @memcpy(out[0..fixed_len], fixed_bindings);
            var out_i = fixed_len;
            for (0..k) |i| {
                if ((kept_mask & (@as(u16, 1) << @intCast(i))) != 0) {
                    out[out_i] = .{ .name = free_vars.items[i], .value = sol_vals[i] };
                    out_i += 1;
                }
            }
            return out;
        }
    }

    return null;
}

fn checkGuardSystem(
    machine: *const Machine,
    must_be_true: []const GuardExprId,
    must_be_false: []const GuardExprId,
    cfg: *const Config,
    env: GuardEnv,
) bool {
    for (must_be_true) |gid| {
        if (!semantics.evalGuard(machine, gid, cfg, env)) return false;
    }
    for (must_be_false) |gid| {
        if (semantics.evalGuard(machine, gid, cfg, env)) return false;
    }
    return true;
}

fn guardHasInRef(machine: *const Machine, gid: GuardExprId, out_refs: *std.ArrayList(StateId), gpa: Allocator) !void {
    switch (machine.guards[gid]) {
        .opaque_name => {},
        .in_state => |ins| {
            if (ins.resolved) |sid| try out_refs.append(gpa, sid);
        },
        .not => |inner| try guardHasInRef(machine, inner, out_refs, gpa),
        .and_op => |op| {
            try guardHasInRef(machine, op.lhs, out_refs, gpa);
            try guardHasInRef(machine, op.rhs, out_refs, gpa);
        },
    }
}

fn enclosingRegion(machine: *const Machine, sid: StateId) ?StateId {
    var cur: ?StateId = sid;
    while (cur) |s| {
        if (machine.state_is_region[s]) return s;
        cur = machine.state_parents[s];
    }
    return null;
}

fn computeCoupledRegions(gpa: Allocator, machine: *const Machine) ![]bool {
    const n_states = machine.stateCount();
    const coupled = try gpa.alloc(bool, n_states);
    @memset(coupled, false);

    // 1. Any region referenced by `in(...)` (or containing a transition with `in(...)`) is coupled.
    var in_refs: std.ArrayList(StateId) = .empty;
    defer in_refs.deinit(gpa);

    for (0..machine.transitionCount()) |i| {
        const tid: TransitionId = @intCast(i);
        const gid = machine.transition_guards[tid] orelse continue;
        in_refs.clearRetainingCapacity();
        try guardHasInRef(machine, gid, &in_refs, gpa);
        if (in_refs.items.len > 0) {
            if (enclosingRegion(machine, machine.transition_sources[tid])) |r| coupled[r] = true;
            for (in_refs.items) |ref_sid| {
                if (enclosingRegion(machine, ref_sid)) |r| coupled[r] = true;
            }
        }
    }

    // 2. Any two sibling regions sharing an event are coupled.
    for (0..n_states) |p_idx| {
        const pid: StateId = @intCast(p_idx);
        if (machine.state_kinds[pid] != .parallel) continue;
        const regions = machine.stateChildren(pid);
        for (regions, 0..) |r1, idx1| {
            for (regions[idx1 + 1 ..]) |r2| {
                if (regionsShareEvent(machine, r1, r2)) {
                    coupled[r1] = true;
                    coupled[r2] = true;
                }
            }
        }
    }

    return coupled;
}

fn regionsShareEvent(machine: *const Machine, r1: StateId, r2: StateId) bool {
    for (0..machine.transitionCount()) |i| {
        const t1: TransitionId = @intCast(i);
        const ev1 = machine.transition_events[t1] orelse continue;
        if (!machine.isDescendant(machine.transition_sources[t1], r1)) continue;
        for (0..machine.transitionCount()) |j| {
            const t2: TransitionId = @intCast(j);
            const ev2 = machine.transition_events[t2] orelse continue;
            if (ev1 != ev2) continue;
            if (machine.isDescendant(machine.transition_sources[t2], r2)) return true;
        }
    }
    return false;
}

fn isUncoupledLocalStep(machine: *const Machine, coupled_regions: []const bool, fired_transitions: []const TransitionId) bool {
    if (fired_transitions.len != 1) return false;
    const tid = fired_transitions[0];
    const src = machine.transition_sources[tid];
    const r_src = enclosingRegion(machine, src) orelse return false;
    if (coupled_regions[r_src]) return false;
    if (machine.transition_targets[tid]) |tgt| {
        if (!machine.isDescendant(tgt, r_src)) return false;
    }
    return true;
}

fn hasUnseenLocalState(machine: *const Machine, cfg: *const Config, seen_local: []const bool) bool {
    for (1..machine.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        if (cfg.isActive(sid) and !seen_local[sid]) return true;
    }
    return false;
}

fn markConfigLocalStates(machine: *const Machine, cfg: *const Config, seen_local: []bool) void {
    for (1..machine.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        if (cfg.isActive(sid)) seen_local[sid] = true;
    }
}

test "testgen covers all OrderCheckout transitions, guard branches, and invalid events" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine OrderCheckout {
        \\  initial Draft
        \\  state Draft "Order is being assembled" {
        \\    on Submit [has_items] -> Processing / reserve_cart
        \\    on Cancel -> Cancelled
        \\  }
        \\  parallel Processing {
        \\    entry / start_timeout
        \\    exit / clear_timeout
        \\    region Payment {
        \\      initial Pending
        \\      state Pending {
        \\        on Pay [card_valid] -> Paid / charge_card
        \\        on Pay [!card_valid] -> Failed / log_decline
        \\      }
        \\      final state Paid
        \\      state Failed {
        \\        on Retry -> Pending
        \\      }
        \\    }
        \\    region Inventory {
        \\      initial Checking
        \\      state Checking {
        \\        on StockReserved -> Reserved
        \\        on OutOfStock -> Unavailable
        \\      }
        \\      final state Reserved
        \\      state Unavailable
        \\    }
        \\    always [in(Payment.Paid) && in(Inventory.Reserved)] -> Completed / emit_receipt
        \\    on Cancel [!in(Payment.Paid)] -> Cancelled / release_stock
        \\  }
        \\  final state Completed
        \\  final state Cancelled
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);

    var plan = try generate(gpa, m, .{ .include_invalid = true });
    defer plan.deinit(gpa);

    var trans_count: usize = 0;
    var invalid_count: usize = 0;
    var found_always_completed = false;
    var found_neg_submit = false;
    var found_cancel_blocked_when_paid = false;

    for (plan.cases) |tc| {
        if (tc.category == .transition) {
            trans_count += 1;
            if (std.mem.eql(u8, tc.target_state, "Completed")) {
                found_always_completed = true;
                try std.testing.expectEqualStrings("Completed", tc.expected_states[0]);
            }
        } else {
            invalid_count += 1;
            if (std.mem.eql(u8, tc.source_state, "Draft") and std.mem.eql(u8, tc.event, "Submit")) {
                found_neg_submit = true;
            }
            if (std.mem.eql(u8, tc.source_state, "Processing") and std.mem.eql(u8, tc.event, "Cancel")) {
                found_cancel_blocked_when_paid = true;
            }
        }
    }

    try std.testing.expectEqual(@as(usize, 9), trans_count);
    try std.testing.expect(invalid_count > 0);
    try std.testing.expect(found_always_completed);
    try std.testing.expect(found_neg_submit);
    try std.testing.expect(found_cancel_blocked_when_paid);
}

test "testgen keeps stable IDs across unrelated edits" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const v1 =
        \\machine M {
        \\  initial A
        \\  state A {
        \\    on Go -> B / act
        \\  }
        \\  final state B
        \\}
    ;
    const v2 =
        \\machine M {
        \\  initial A
        \\  state A {
        \\    on Go -> B / act_changed
        \\    on Skip -> C
        \\  }
        \\  final state B
        \\  final state C
        \\}
    ;

    var p1 = try parser.parse(gpa, v1);
    defer p1.deinit(gpa);
    var val1 = try validate.validate(gpa, &(p1.machine.?));
    defer val1.deinit(gpa);
    var plan1 = try generate(gpa, &(p1.machine.?), .{ .include_invalid = false });
    defer plan1.deinit(gpa);

    var p2 = try parser.parse(gpa, v2);
    defer p2.deinit(gpa);
    var val2 = try validate.validate(gpa, &(p2.machine.?));
    defer val2.deinit(gpa);
    var plan2 = try generate(gpa, &(p2.machine.?), .{ .include_invalid = false });
    defer plan2.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), plan1.cases.len);
    try std.testing.expectEqual(@as(usize, 2), plan2.cases.len);
    // `A --Go--> B` keeps exact same TC-xxxxxx ID even though action changed and state C was added!
    try std.testing.expectEqualStrings(&plan1.cases[0].id, &plan2.cases[0].id);
}

test "testgen avoids Cartesian explosion on independent parallel regions" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    // 4 independent regions of 6 states each = 6^4 = 1296 full configurations,
    // yet only 20 transitions and ~21 explored configs!
    const src =
        \\machine BigParallel {
        \\  initial P
        \\  parallel P {
        \\    region R1 {
        \\      initial S0
        \\      state S0 { on R1_1 -> S1 }
        \\      state S1 { on R1_2 -> S2 }
        \\      state S2 { on R1_3 -> S3 }
        \\      state S3 { on R1_4 -> S4 }
        \\      state S4 { on R1_5 -> S5 }
        \\      final state S5
        \\    }
        \\    region R2 {
        \\      initial S0
        \\      state S0 { on R2_1 -> S1 }
        \\      state S1 { on R2_2 -> S2 }
        \\      state S2 { on R2_3 -> S3 }
        \\      state S3 { on R2_4 -> S4 }
        \\      state S4 { on R2_5 -> S5 }
        \\      final state S5
        \\    }
        \\    region R3 {
        \\      initial S0
        \\      state S0 { on R3_1 -> S1 }
        \\      state S1 { on R3_2 -> S2 }
        \\      state S2 { on R3_3 -> S3 }
        \\      state S3 { on R3_4 -> S4 }
        \\      state S4 { on R3_5 -> S5 }
        \\      final state S5
        \\    }
        \\    region R4 {
        \\      initial S0
        \\      state S0 { on R4_1 -> S1 }
        \\      state S1 { on R4_2 -> S2 }
        \\      state S2 { on R4_3 -> S3 }
        \\      state S3 { on R4_4 -> S4 }
        \\      state S4 { on R4_5 -> S5 }
        \\      final state S5
        \\    }
        \\  }
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var plan = try generate(gpa, m, .{ .include_invalid = false, .max_configs = 200 });
    defer plan.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 20), plan.cases.len);
}

test "testgen covers shadowed multi-branch guards by falsifying earlier sibling negated guards" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const src =
        \\machine GuardShadow {
        \\  initial Idle
        \\  state Idle {
        \\    on Ev [!a] -> A / act_a
        \\    on Ev [b] -> B / act_b
        \\  }
        \\  final state A
        \\  final state B
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var plan = try generate(gpa, m, .{ .include_invalid = true });
    defer plan.deinit(gpa);

    var reached_a = false;
    var reached_b = false;
    var found_invalid = false;
    for (plan.cases) |tc| {
        if (tc.category == .transition) {
            if (std.mem.eql(u8, tc.target_state, "A")) reached_a = true;
            if (std.mem.eql(u8, tc.target_state, "B")) {
                reached_b = true;
                var has_a_true = false;
                var has_b_true = false;
                for (tc.trigger_assumptions) |as| {
                    if (std.mem.eql(u8, as.name, "a") and as.value == true) has_a_true = true;
                    if (std.mem.eql(u8, as.name, "b") and as.value == true) has_b_true = true;
                }
                try std.testing.expect(has_a_true and has_b_true);
            }
        } else if (std.mem.eql(u8, tc.event, "Ev")) {
            found_invalid = true;
        }
    }

    try std.testing.expect(reached_a);
    try std.testing.expect(reached_b);
    try std.testing.expect(found_invalid);
}

test "testgen covers all eventless always branches guarded by opaque predicates and downstream states" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const src =
        \\machine Gate {
        \\  initial Idle
        \\  state Idle {
        \\    on Submit -> Evaluating
        \\  }
        \\  state Evaluating {
        \\    always [freeze_active && !is_hotfix] -> Frozen / notify_freeze
        \\    always [freeze_active && is_hotfix] -> PendingApproval / request_hotfix_review
        \\    always [!freeze_active && requires_approval] -> PendingApproval / request_review
        \\    always [!freeze_active && !requires_approval] -> Approved / auto_approve
        \\  }
        \\  state Frozen {
        \\    on Unfreeze -> Evaluating
        \\  }
        \\  state PendingApproval {
        \\    on Approve -> Approved
        \\  }
        \\  final state Approved
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var plan = try generate(gpa, m, .{ .include_invalid = false });
    defer plan.deinit(gpa);

    var covered_frozen = false;
    var covered_hotfix_pending = false;
    var covered_review_pending = false;
    var covered_approved = false;
    var covered_unfreeze = false;
    var covered_approve = false;

    for (plan.cases) |tc| {
        if (std.mem.eql(u8, tc.source_state, "Evaluating")) {
            if (std.mem.eql(u8, tc.target_state, "Frozen")) covered_frozen = true;
            if (std.mem.eql(u8, tc.target_state, "PendingApproval") and
                std.mem.indexOf(u8, tc.guard_desc, "is_hotfix") != null) covered_hotfix_pending = true;
            if (std.mem.eql(u8, tc.target_state, "PendingApproval") and
                std.mem.indexOf(u8, tc.guard_desc, "requires_approval") != null) covered_review_pending = true;
            if (std.mem.eql(u8, tc.target_state, "Approved")) covered_approved = true;
        }
        if (std.mem.eql(u8, tc.source_state, "Frozen") and std.mem.eql(u8, tc.event, "Unfreeze")) {
            covered_unfreeze = true;
        }
        if (std.mem.eql(u8, tc.source_state, "PendingApproval") and std.mem.eql(u8, tc.event, "Approve")) {
            covered_approve = true;
        }
    }

    try std.testing.expect(covered_frozen);
    try std.testing.expect(covered_hotfix_pending);
    try std.testing.expect(covered_review_pending);
    try std.testing.expect(covered_approved);
    try std.testing.expect(covered_unfreeze);
    try std.testing.expect(covered_approve);
}

test "testgen covers initial state eventless opaque choice and downstream transitions" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const src =
        \\machine M {
        \\  initial C
        \\  state C {
        \\    always [a] -> X
        \\    always [!a] -> Y
        \\  }
        \\  state X {
        \\    on E -> Z
        \\  }
        \\  final state Y
        \\  final state Z
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var plan = try generate(gpa, m, .{ .include_invalid = false });
    defer plan.deinit(gpa);

    var covered_c_to_x = false;
    var covered_c_to_y = false;
    var covered_x_to_z = false;

    for (plan.cases) |tc| {
        if (std.mem.eql(u8, tc.source_state, "C") and std.mem.eql(u8, tc.target_state, "X")) {
            covered_c_to_x = true;
            try std.testing.expectEqual(@as(usize, 0), tc.setup.len);
            try std.testing.expectEqualStrings("(initial)", tc.event);
            try std.testing.expect(tc.trigger_assumptions.len == 1 and
                std.mem.eql(u8, tc.trigger_assumptions[0].name, "a") and
                tc.trigger_assumptions[0].value == true);
        }
        if (std.mem.eql(u8, tc.source_state, "C") and std.mem.eql(u8, tc.target_state, "Y")) {
            covered_c_to_y = true;
            try std.testing.expectEqual(@as(usize, 0), tc.setup.len);
            try std.testing.expectEqualStrings("(initial)", tc.event);
            try std.testing.expect(tc.trigger_assumptions.len == 1 and
                std.mem.eql(u8, tc.trigger_assumptions[0].name, "a") and
                tc.trigger_assumptions[0].value == false);
        }
        if (std.mem.eql(u8, tc.source_state, "X") and std.mem.eql(u8, tc.event, "E") and std.mem.eql(u8, tc.target_state, "Z")) {
            covered_x_to_z = true;
            try std.testing.expectEqual(@as(usize, 1), tc.setup.len);
            try std.testing.expectEqualStrings("(initial)", tc.setup[0].event);
            try std.testing.expect(tc.setup[0].assumptions.len == 1 and
                std.mem.eql(u8, tc.setup[0].assumptions[0].name, "a") and
                tc.setup[0].assumptions[0].value == true);
        }
    }

    try std.testing.expect(covered_c_to_x);
    try std.testing.expect(covered_c_to_y);
    try std.testing.expect(covered_x_to_z);
}

test "testgen explores staying in state when non-exhaustive always opaque guard is false" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const src =
        \\machine PartialAlways {
        \\  initial C
        \\  state C {
        \\    always [a] -> X
        \\    on E -> Y
        \\  }
        \\  final state X
        \\  final state Y
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var plan = try generate(gpa, m, .{ .include_invalid = false });
    defer plan.deinit(gpa);

    var covered_c_to_x = false;
    var covered_c_to_y = false;
    for (plan.cases) |tc| {
        if (std.mem.eql(u8, tc.source_state, "C") and std.mem.eql(u8, tc.target_state, "X")) covered_c_to_x = true;
        if (std.mem.eql(u8, tc.source_state, "C") and std.mem.eql(u8, tc.event, "E") and std.mem.eql(u8, tc.target_state, "Y")) covered_c_to_y = true;
    }

    try std.testing.expect(covered_c_to_x);
    try std.testing.expect(covered_c_to_y);
}
