const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");

const Machine = ir.Machine;
const StateId = ir.StateId;
const TransitionId = ir.TransitionId;
const StringId = ir.StringId;
const GuardExprId = ir.GuardExprId;

pub const max_macrosteps: usize = 64;

pub const SemanticsError = error{
    MacrostepCycleLimit,
    OutOfMemory,
};

pub const Config = struct {
    bits: std.DynamicBitSetUnmanaged,

    pub fn initEmpty(gpa: Allocator, num_states: u32) !Config {
        return .{
            .bits = try std.DynamicBitSetUnmanaged.initEmpty(gpa, num_states),
        };
    }

    pub fn deinit(self: *Config, gpa: Allocator) void {
        self.bits.deinit(gpa);
    }

    pub fn clone(self: *const Config, gpa: Allocator) !Config {
        return .{
            .bits = try self.bits.clone(gpa),
        };
    }

    pub fn isActive(self: *const Config, sid: StateId) bool {
        return self.bits.isSet(sid);
    }

    pub fn setActive(self: *Config, sid: StateId) void {
        self.bits.set(sid);
    }

    pub fn clearActive(self: *Config, sid: StateId) void {
        self.bits.unset(sid);
    }

    pub fn eql(self: *const Config, other: *const Config) bool {
        return self.bits.eql(other.bits);
    }

    pub fn hash(self: *const Config) u64 {
        var h = std.hash.Wyhash.init(0);
        const bit_len = self.bits.bit_length;
        const word_count = (bit_len + @bitSizeOf(usize) - 1) / @bitSizeOf(usize);
        if (word_count > 0) {
            const masks = self.bits.masks[0..word_count];
            h.update(std.mem.sliceAsBytes(masks));
        }
        return h.final();
    }

    /// Appends active leaf states (atomic or final) in document declaration order.
    pub fn activeLeaves(self: *const Config, machine: *const Machine, gpa: Allocator, out: *std.ArrayList(StateId)) !void {
        for (1..machine.stateCount()) |i| {
            const sid: StateId = @intCast(i);
            if (!self.isActive(sid)) continue;
            const kind = machine.state_kinds[sid];
            if (kind == .atomic or kind == .final) {
                try out.append(gpa, sid);
            }
        }
    }
};

pub const GuardBinding = struct {
    name: StringId,
    value: bool,
};

pub const GuardEnv = struct {
    bindings: []const GuardBinding = &.{},

    pub fn getOpaque(self: GuardEnv, name: StringId) bool {
        for (self.bindings) |b| {
            if (b.name == name) return b.value;
        }
        return false;
    }
};

pub const ActionPhase = enum(u8) {
    exit,
    transition,
    entry,

    pub fn label(self: ActionPhase) []const u8 {
        return switch (self) {
            .exit => "exit",
            .transition => "transition",
            .entry => "entry",
        };
    }
};

pub const ActionRecord = struct {
    phase: ActionPhase,
    action: StringId,
};

pub const StepResult = struct {
    fired: bool,
    fired_transitions: []TransitionId,
    actions: []ActionRecord,

    pub fn deinit(self: *StepResult, gpa: Allocator) void {
        gpa.free(self.fired_transitions);
        gpa.free(self.actions);
    }
};

pub fn evalGuard(machine: *const Machine, guard_id: GuardExprId, config: *const Config, env: GuardEnv) bool {
    return switch (machine.guards[guard_id]) {
        .opaque_name => |op| env.getOpaque(op.name),
        .in_state => |ins| if (ins.resolved) |sid| config.isActive(sid) else false,
        .not => |inner| !evalGuard(machine, inner, config, env),
        .and_op => |op| evalGuard(machine, op.lhs, config, env) and evalGuard(machine, op.rhs, config, env),
    };
}

pub fn properLCA(machine: *const Machine, a: StateId, b: StateId) StateId {
    var cur: ?StateId = machine.state_parents[a];
    while (cur) |anc| {
        if (machine.state_kinds[anc] == .compound and machine.isStrictDescendant(b, anc)) {
            return anc;
        }
        cur = machine.state_parents[anc];
    }
    return 0;
}

pub fn initConfigUnsettled(
    gpa: Allocator,
    machine: *const Machine,
    actions: *std.ArrayList(ActionRecord),
) Allocator.Error!Config {
    var config = try Config.initEmpty(gpa, machine.stateCount());
    errdefer config.deinit(gpa);

    config.setActive(0);
    for (machine.stateEntryActions(0)) |act| {
        try actions.append(gpa, .{ .phase = .entry, .action = act });
    }
    try enterInitialChildren(machine, 0, &config, actions, gpa);
    return config;
}

pub fn initConfig(
    gpa: Allocator,
    machine: *const Machine,
    env: GuardEnv,
) SemanticsError!struct { config: Config, result: StepResult } {
    var actions: std.ArrayList(ActionRecord) = .empty;
    errdefer actions.deinit(gpa);
    var fired_transitions: std.ArrayList(TransitionId) = .empty;
    errdefer fired_transitions.deinit(gpa);

    var config = try initConfigUnsettled(gpa, machine, &actions);
    errdefer config.deinit(gpa);

    try settleAlways(gpa, machine, &config, env, &fired_transitions, &actions);

    return .{
        .config = config,
        .result = .{
            .fired = true,
            .fired_transitions = try fired_transitions.toOwnedSlice(gpa),
            .actions = try actions.toOwnedSlice(gpa),
        },
    };
}

pub fn step(
    gpa: Allocator,
    machine: *const Machine,
    config: *Config,
    event_id: StringId,
    env: GuardEnv,
) SemanticsError!StepResult {
    var actions: std.ArrayList(ActionRecord) = .empty;
    errdefer actions.deinit(gpa);
    var fired_transitions: std.ArrayList(TransitionId) = .empty;
    errdefer fired_transitions.deinit(gpa);

    var selected: std.ArrayList(TransitionId) = .empty;
    defer selected.deinit(gpa);

    try selectEnabledTransitions(gpa, machine, config, event_id, env, &selected);
    if (selected.items.len == 0) {
        return .{
            .fired = false,
            .fired_transitions = try fired_transitions.toOwnedSlice(gpa),
            .actions = try actions.toOwnedSlice(gpa),
        };
    }

    try executeMicrostep(gpa, machine, config, selected.items, &fired_transitions, &actions);
    try settleAlways(gpa, machine, config, env, &fired_transitions, &actions);

    return .{
        .fired = true,
        .fired_transitions = try fired_transitions.toOwnedSlice(gpa),
        .actions = try actions.toOwnedSlice(gpa),
    };
}

fn settleAlways(
    gpa: Allocator,
    machine: *const Machine,
    config: *Config,
    env: GuardEnv,
    fired_transitions: *std.ArrayList(TransitionId),
    actions: *std.ArrayList(ActionRecord),
) SemanticsError!void {
    var selected: std.ArrayList(TransitionId) = .empty;
    defer selected.deinit(gpa);

    var iter: usize = 0;
    while (iter < max_macrosteps) : (iter += 1) {
        selected.clearRetainingCapacity();
        try selectEnabledTransitions(gpa, machine, config, null, env, &selected);
        if (selected.items.len == 0) break;
        try executeMicrostep(gpa, machine, config, selected.items, fired_transitions, actions);
    } else {
        return error.MacrostepCycleLimit;
    }
}

pub fn selectEnabledTransitions(
    gpa: Allocator,
    machine: *const Machine,
    config: *const Config,
    event_id: ?StringId,
    env: GuardEnv,
    out: *std.ArrayList(TransitionId),
) !void {
    var leaves: std.ArrayList(StateId) = .empty;
    defer leaves.deinit(gpa);
    try config.activeLeaves(machine, gpa, &leaves);

    var candidates: std.ArrayList(TransitionId) = .empty;
    defer candidates.deinit(gpa);

    for (leaves.items) |leaf| {
        var cur: ?StateId = leaf;
        while (cur) |s| {
            var matched: ?TransitionId = null;
            for (machine.stateTransitions(s)) |tid| {
                const ev = machine.transition_events[tid];
                if (ev != event_id) continue;
                if (machine.transition_guards[tid]) |gid| {
                    if (!evalGuard(machine, gid, config, env)) continue;
                }
                matched = tid;
                break;
            }
            if (matched) |tid| {
                // Deduplicate identical TransitionIds when multiple leaves under a compound/parallel bubble up.
                var dup = false;
                for (candidates.items) |existing| {
                    if (existing == tid) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) try candidates.append(gpa, tid);
                break;
            }
            cur = machine.state_parents[s];
        }
    }

    // Sort candidates deepest-source-first (preserving document order on ties),
    // then greedily accept each candidate that does not conflict with already-accepted ones.
    const SortCtx = struct {
        m: *const Machine,
        pub fn lessThan(ctx: @This(), a: TransitionId, b: TransitionId) bool {
            const da = stateDepth(ctx.m, ctx.m.transition_sources[a]);
            const db = stateDepth(ctx.m, ctx.m.transition_sources[b]);
            if (da != db) return da > db;
            return a < b;
        }
    };
    std.mem.sort(TransitionId, candidates.items, SortCtx{ .m = machine }, SortCtx.lessThan);

    for (candidates.items) |cand| {
        const scope_cand = transitionScope(machine, cand);
        const src_cand = machine.transition_sources[cand];

        var conflicts = false;
        for (out.items) |acc| {
            const scope_acc = transitionScope(machine, acc);
            const src_acc = machine.transition_sources[acc];
            if (transitionsConflict(machine, scope_cand, src_cand, scope_acc, src_acc)) {
                conflicts = true;
                break;
            }
        }
        if (!conflicts) {
            try out.append(gpa, cand);
        }
    }
}

fn stateDepth(machine: *const Machine, sid: StateId) u32 {
    var depth: u32 = 0;
    var cur: ?StateId = machine.state_parents[sid];
    while (cur) |p| {
        depth += 1;
        cur = machine.state_parents[p];
    }
    return depth;
}

fn transitionScope(machine: *const Machine, tid: TransitionId) ?StateId {
    const src = machine.transition_sources[tid];
    const tgt = machine.transition_targets[tid] orelse return null; // internal
    return properLCA(machine, src, tgt);
}

fn transitionsConflict(
    machine: *const Machine,
    scope_a: ?StateId,
    src_a: StateId,
    scope_b: ?StateId,
    src_b: StateId,
) bool {
    if (scope_a == null and scope_b == null) {
        return src_a == src_b;
    }
    if (scope_a) |la| {
        if (scope_b) |lb| {
            return machine.isDescendant(la, lb) or machine.isDescendant(lb, la);
        } else {
            return machine.isStrictDescendant(src_b, la);
        }
    } else {
        const lb = scope_b.?;
        return machine.isStrictDescendant(src_a, lb);
    }
}

pub fn executeMicrostep(
    gpa: Allocator,
    machine: *const Machine,
    config: *Config,
    transitions: []const TransitionId,
    fired_transitions: *std.ArrayList(TransitionId),
    actions: *std.ArrayList(ActionRecord),
) !void {
    // 1. Exit phase (reverse order across transitions, bottom-up within each LCA)
    var i = transitions.len;
    while (i > 0) {
        i -= 1;
        const tid = transitions[i];
        const tgt = machine.transition_targets[tid] orelse continue;
        const lca = properLCA(machine, machine.transition_sources[tid], tgt);
        const children = machine.stateChildren(lca);
        var ci = children.len;
        while (ci > 0) {
            ci -= 1;
            const child = children[ci];
            if (config.isActive(child)) {
                try exitSubtree(machine, child, config, actions, gpa);
            }
        }
    }

    // 2. Transition actions phase
    for (transitions) |tid| {
        try fired_transitions.append(gpa, tid);
        for (machine.transitionActions(tid)) |act| {
            try actions.append(gpa, .{ .phase = .transition, .action = act });
        }
    }

    // 3. Entry phase
    for (transitions) |tid| {
        const tgt = machine.transition_targets[tid] orelse continue;
        const lca = properLCA(machine, machine.transition_sources[tid], tgt);
        try enterPath(machine, lca, tgt, config, actions, gpa);
    }
}

fn exitSubtree(
    machine: *const Machine,
    node: StateId,
    config: *Config,
    actions: *std.ArrayList(ActionRecord),
    gpa: Allocator,
) Allocator.Error!void {
    const children = machine.stateChildren(node);
    var i = children.len;
    while (i > 0) {
        i -= 1;
        const child = children[i];
        if (config.isActive(child)) {
            try exitSubtree(machine, child, config, actions, gpa);
        }
    }
    for (machine.stateExitActions(node)) |act| {
        try actions.append(gpa, .{ .phase = .exit, .action = act });
    }
    config.clearActive(node);
}

fn enterPath(
    machine: *const Machine,
    lca: StateId,
    target: StateId,
    config: *Config,
    actions: *std.ArrayList(ActionRecord),
    gpa: Allocator,
) Allocator.Error!void {
    var path: std.ArrayList(StateId) = .empty;
    defer path.deinit(gpa);

    var cur: ?StateId = target;
    while (cur) |s| {
        if (s == lca) break;
        try path.append(gpa, s);
        cur = machine.state_parents[s];
    }

    // Reverse `path` to top-down order.
    std.mem.reverse(StateId, path.items);
    try enterTopDownPath(machine, path.items, config, actions, gpa);
}

fn enterTopDownPath(
    machine: *const Machine,
    top_down_path: []const StateId,
    config: *Config,
    actions: *std.ArrayList(ActionRecord),
    gpa: Allocator,
) Allocator.Error!void {
    if (top_down_path.len == 0) return;
    const s = top_down_path[0];
    config.setActive(s);
    for (machine.stateEntryActions(s)) |act| {
        try actions.append(gpa, .{ .phase = .entry, .action = act });
    }

    if (top_down_path.len == 1) {
        try enterInitialChildren(machine, s, config, actions, gpa);
        return;
    }

    const next_on_path = top_down_path[1];
    if (machine.state_kinds[s] == .parallel) {
        for (machine.stateChildren(s)) |region| {
            if (region == next_on_path) {
                try enterTopDownPath(machine, top_down_path[1..], config, actions, gpa);
            } else {
                try enterStateAndInitial(machine, region, config, actions, gpa);
            }
        }
    } else {
        try enterTopDownPath(machine, top_down_path[1..], config, actions, gpa);
    }
}

fn enterStateAndInitial(
    machine: *const Machine,
    sid: StateId,
    config: *Config,
    actions: *std.ArrayList(ActionRecord),
    gpa: Allocator,
) Allocator.Error!void {
    config.setActive(sid);
    for (machine.stateEntryActions(sid)) |act| {
        try actions.append(gpa, .{ .phase = .entry, .action = act });
    }
    try enterInitialChildren(machine, sid, config, actions, gpa);
}

fn enterInitialChildren(
    machine: *const Machine,
    sid: StateId,
    config: *Config,
    actions: *std.ArrayList(ActionRecord),
    gpa: Allocator,
) Allocator.Error!void {
    switch (machine.state_kinds[sid]) {
        .compound => {
            if (machine.state_initials[sid]) |init_target| {
                try enterPath(machine, sid, init_target, config, actions, gpa);
            }
        },
        .parallel => {
            for (machine.stateChildren(sid)) |region| {
                try enterStateAndInitial(machine, region, config, actions, gpa);
            }
        },
        .atomic, .final => {},
    }
}

/// Helper to build GuardEnv from string slice pairs for tests/callers.
pub fn findStringId(machine: *const Machine, text: []const u8) ?StringId {
    for (0..machine.strings.spans.len) |i| {
        const id: StringId = @intCast(i);
        if (std.mem.eql(u8, machine.getString(id), text)) return id;
    }
    return null;
}

fn expectActiveLeaves(machine: *const Machine, config: *const Config, expected: []const []const u8) !void {
    const gpa = std.testing.allocator;
    var leaves: std.ArrayList(StateId) = .empty;
    defer leaves.deinit(gpa);
    try config.activeLeaves(machine, gpa, &leaves);
    try std.testing.expectEqual(expected.len, leaves.items.len);
    for (expected, leaves.items) |exp_name, sid| {
        try std.testing.expectEqualStrings(exp_name, machine.stateQualifiedName(sid));
    }
}

fn expectActions(machine: *const Machine, res: *const StepResult, expected: []const struct { ActionPhase, []const u8 }) !void {
    try std.testing.expectEqual(expected.len, res.actions.len);
    for (expected, res.actions) |exp, got| {
        try std.testing.expectEqual(exp[0], got.phase);
        try std.testing.expectEqualStrings(exp[1], machine.getString(got.action));
    }
}

test "semantics executes OrderCheckout parallel regions, guards, and always cascade" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine OrderCheckout {
        \\  initial Draft
        \\  state Draft {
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
    try std.testing.expect(!val.hasErrors());

    var init_res = try initConfig(gpa, m, .{});
    defer init_res.config.deinit(gpa);
    defer init_res.result.deinit(gpa);

    try expectActiveLeaves(m, &init_res.config, &.{"Draft"});

    // Submit without has_items -> does not fire
    const ev_submit = findStringId(m, "Submit").?;
    var r_fail = try step(gpa, m, &init_res.config, ev_submit, .{});
    defer r_fail.deinit(gpa);
    try std.testing.expect(!r_fail.fired);

    // Submit with has_items -> enters Processing -> Payment.Pending & Inventory.Checking
    const g_has_items = findStringId(m, "has_items").?;
    var r1 = try step(gpa, m, &init_res.config, ev_submit, .{ .bindings = &.{.{ .name = g_has_items, .value = true }} });
    defer r1.deinit(gpa);
    try std.testing.expect(r1.fired);
    try expectActiveLeaves(m, &init_res.config, &.{ "Processing.Payment.Pending", "Processing.Inventory.Checking" });
    try expectActions(m, &r1, &.{
        .{ .transition, "reserve_cart" },
        .{ .entry, "start_timeout" },
    });

    // Pay with card_valid=true -> Payment.Paid
    const ev_pay = findStringId(m, "Pay").?;
    const g_card = findStringId(m, "card_valid").?;
    var r2 = try step(gpa, m, &init_res.config, ev_pay, .{ .bindings = &.{.{ .name = g_card, .value = true }} });
    defer r2.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "Processing.Payment.Paid", "Processing.Inventory.Checking" });

    // Cancel while Payment.Paid is active -> !in(Payment.Paid) is false, so blocked!
    const ev_cancel = findStringId(m, "Cancel").?;
    var r_blocked = try step(gpa, m, &init_res.config, ev_cancel, .{});
    defer r_blocked.deinit(gpa);
    try std.testing.expect(!r_blocked.fired);

    // StockReserved -> Inventory.Reserved -> triggers always -> exits Processing -> Completed!
    const ev_stock = findStringId(m, "StockReserved").?;
    var r3 = try step(gpa, m, &init_res.config, ev_stock, .{});
    defer r3.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{"Completed"});
    try expectActions(m, &r3, &.{
        .{ .exit, "clear_timeout" },
        .{ .transition, "emit_receipt" },
    });
}

test "semantics handles exit ordering on parallel state, internal vs self-transitions, and cross-hierarchy" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine Tricky {
        \\  initial P
        \\  parallel P {
        \\    entry / enter_p
        \\    exit / exit_p
        \\    region R1 {
        \\      entry / enter_r1
        \\      exit / exit_r1
        \\      initial A
        \\      state A {
        \\        entry / enter_a
        \\        exit / exit_a
        \\        on Ping / pong
        \\        on Self -> A / self_act
        \\        on Jump -> Outside / jump_act
        \\      }
        \\    }
        \\    region R2 {
        \\      entry / enter_r2
        \\      exit / exit_r2
        \\      initial B
        \\      state B {
        \\        entry / enter_b
        \\        exit / exit_b
        \\      }
        \\    }
        \\  }
        \\  state Outside {
        \\    entry / enter_out
        \\    on Back -> P.R1.A
        \\  }
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var init_res = try initConfig(gpa, m, .{});
    defer init_res.config.deinit(gpa);
    defer init_res.result.deinit(gpa);

    try expectActions(m, &init_res.result, &.{
        .{ .entry, "enter_p" },
        .{ .entry, "enter_r1" },
        .{ .entry, "enter_a" },
        .{ .entry, "enter_r2" },
        .{ .entry, "enter_b" },
    });

    // Internal transition fires NO entry or exit actions
    var r_ping = try step(gpa, m, &init_res.config, findStringId(m, "Ping").?, .{});
    defer r_ping.deinit(gpa);
    try std.testing.expect(r_ping.fired);
    try expectActions(m, &r_ping, &.{.{ .transition, "pong" }});

    // Self-transition exits A and re-enters A, leaving R2 untouched
    var r_self = try step(gpa, m, &init_res.config, findStringId(m, "Self").?, .{});
    defer r_self.deinit(gpa);
    try expectActions(m, &r_self, &.{
        .{ .exit, "exit_a" },
        .{ .transition, "self_act" },
        .{ .entry, "enter_a" },
    });

    // Jump from P.R1.A to Outside exits all active regions bottom-up in reverse order
    var r_jump = try step(gpa, m, &init_res.config, findStringId(m, "Jump").?, .{});
    defer r_jump.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{"Outside"});
    try expectActions(m, &r_jump, &.{
        .{ .exit, "exit_b" },
        .{ .exit, "exit_r2" },
        .{ .exit, "exit_a" },
        .{ .exit, "exit_r1" },
        .{ .exit, "exit_p" },
        .{ .transition, "jump_act" },
        .{ .entry, "enter_out" },
    });

    // Cross-hierarchy entry from Outside into P.R1.A also initializes sibling region P.R2!
    var r_back = try step(gpa, m, &init_res.config, findStringId(m, "Back").?, .{});
    defer r_back.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "P.R1.A", "P.R2.B" });
}

test "semantics stops infinite always macrostep cascades with MacrostepCycleLimit" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine Loop {
        \\  initial A
        \\  state A {
        \\    always -> B
        \\  }
        \\  state B {
        \\    always -> A
        \\  }
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);
    // validate detects eventless_cycle, and runtime semantics enforces MacrostepCycleLimit.
    try std.testing.expect(val.hasErrors());
    try std.testing.expectError(error.MacrostepCycleLimit, initConfig(gpa, m, .{}));
}

test "semantics LCCA skips parallel ancestor on region self-transition and cross-region transition" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine ParallelLcca {
        \\  initial P
        \\  parallel P {
        \\    entry / enter_p
        \\    exit / exit_p
        \\    region R1 {
        \\      initial A
        \\      entry / enter_r1
        \\      exit / exit_r1
        \\      on ResetRegion -> R1 / reset_r1
        \\      state A {
        \\        on Move -> B
        \\        on Cross -> R2.Y / cross_act
        \\      }
        \\      state B
        \\    }
        \\    region R2 {
        \\      initial X
        \\      entry / enter_r2
        \\      exit / exit_r2
        \\      state X {
        \\        on Step2 -> Y
        \\      }
        \\      state Y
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

    var init_res = try initConfig(gpa, m, .{});
    defer init_res.config.deinit(gpa);
    defer init_res.result.deinit(gpa);

    // Move R2 to Y and R1 to B
    var s1 = try step(gpa, m, &init_res.config, findStringId(m, "Step2").?, .{});
    defer s1.deinit(gpa);
    var s2 = try step(gpa, m, &init_res.config, findStringId(m, "Move").?, .{});
    defer s2.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "P.R1.B", "P.R2.Y" });

    // Self-transition on region R1 skips parallel P -> LCCA is root -> exits P (all regions) and re-enters P (both R1.A and R2.X).
    var r_reset = try step(gpa, m, &init_res.config, findStringId(m, "ResetRegion").?, .{});
    defer r_reset.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "P.R1.A", "P.R2.X" });
    try expectActions(m, &r_reset, &.{
        .{ .exit, "exit_r2" },
        .{ .exit, "exit_r1" },
        .{ .exit, "exit_p" },
        .{ .transition, "reset_r1" },
        .{ .entry, "enter_p" },
        .{ .entry, "enter_r1" },
        .{ .entry, "enter_r2" },
    });

    // Cross-region transition P.R1.A -> P.R2.Y skips parallel P -> exits P and re-enters R1 via initial A and R2 into Y.
    var r_cross = try step(gpa, m, &init_res.config, findStringId(m, "Cross").?, .{});
    defer r_cross.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "P.R1.A", "P.R2.Y" });
}

test "semantics does not let a preempted candidate falsely preempt non-conflicting orthogonal transitions" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine Preempt3 {
        \\  initial P
        \\  parallel P {
        \\    region R1 {
        \\      initial S1
        \\      state S1 { on Go -> D1 / act1 }
        \\      final state D1
        \\    }
        \\    region R2 {
        \\      initial S2
        \\      state S2 { on Go -> P.R3.D3 / act2_cross }
        \\    }
        \\    region R3 {
        \\      initial S3
        \\      state S3 { on Go -> D3 / act3 }
        \\      final state D3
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

    var init_res = try initConfig(gpa, m, .{});
    defer init_res.config.deinit(gpa);
    defer init_res.result.deinit(gpa);

    // R1.S1->D1 (scope R1) preempts R2's cross-region transition (scope root).
    // Because R2's transition is preempted, it must NOT falsely preempt R3.S3->D3 (scope R3).
    var r_go = try step(gpa, m, &init_res.config, findStringId(m, "Go").?, .{});
    defer r_go.deinit(gpa);
    try expectActiveLeaves(m, &init_res.config, &.{ "P.R1.D1", "P.R2.S2", "P.R3.D3" });
    try expectActions(m, &r_go, &.{
        .{ .transition, "act1" },
        .{ .transition, "act3" },
    });
}
