const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");
const testgen = @import("testgen.zig");

const Machine = ir.Machine;
const StateId = ir.StateId;
const TransitionId = ir.TransitionId;
const StateKind = ir.StateKind;

pub const StateSnapshot = struct {
    qualified_name: []const u8,
    kind: StateKind,
    initial: ?[]const u8,
    entry_actions: [][]const u8,
    exit_actions: [][]const u8,

    pub fn deinit(self: *StateSnapshot, gpa: Allocator) void {
        gpa.free(self.qualified_name);
        if (self.initial) |init_s| gpa.free(init_s);
        for (self.entry_actions) |a| gpa.free(a);
        gpa.free(self.entry_actions);
        for (self.exit_actions) |a| gpa.free(a);
        gpa.free(self.exit_actions);
    }
};

pub const ModifiedState = struct {
    old: StateSnapshot,
    new: StateSnapshot,

    pub fn deinit(self: *ModifiedState, gpa: Allocator) void {
        self.old.deinit(gpa);
        self.new.deinit(gpa);
    }
};

pub const TransitionSnapshot = struct {
    source_state: []const u8,
    event: []const u8,
    guard: []const u8,
    target_state: []const u8,
    actions: [][]const u8,

    pub fn deinit(self: *TransitionSnapshot, gpa: Allocator) void {
        gpa.free(self.source_state);
        gpa.free(self.event);
        gpa.free(self.guard);
        gpa.free(self.target_state);
        for (self.actions) |a| gpa.free(a);
        gpa.free(self.actions);
    }
};

pub const ModifiedTransition = struct {
    old: TransitionSnapshot,
    new: TransitionSnapshot,

    pub fn deinit(self: *ModifiedTransition, gpa: Allocator) void {
        self.old.deinit(gpa);
        self.new.deinit(gpa);
    }
};

pub const ModifiedTestCaseRef = struct {
    old_idx: usize,
    new_idx: usize,
};

pub const DiffResult = struct {
    old_machine_name: []const u8,
    new_machine_name: []const u8,

    added_states: []StateSnapshot,
    removed_states: []StateSnapshot,
    modified_states: []ModifiedState,

    added_transitions: []TransitionSnapshot,
    removed_transitions: []TransitionSnapshot,
    modified_transitions: []ModifiedTransition,

    old_plan: testgen.TestPlan,
    new_plan: testgen.TestPlan,
    new_test_indices: []usize,
    removed_test_indices: []usize,
    modified_test_refs: []ModifiedTestCaseRef,
    unchanged_test_count: usize,

    pub fn deinit(self: *DiffResult, gpa: Allocator) void {
        gpa.free(self.old_machine_name);
        gpa.free(self.new_machine_name);

        for (self.added_states) |*s| s.deinit(gpa);
        gpa.free(self.added_states);
        for (self.removed_states) |*s| s.deinit(gpa);
        gpa.free(self.removed_states);
        for (self.modified_states) |*s| s.deinit(gpa);
        gpa.free(self.modified_states);

        for (self.added_transitions) |*t| t.deinit(gpa);
        gpa.free(self.added_transitions);
        for (self.removed_transitions) |*t| t.deinit(gpa);
        gpa.free(self.removed_transitions);
        for (self.modified_transitions) |*t| t.deinit(gpa);
        gpa.free(self.modified_transitions);

        self.old_plan.deinit(gpa);
        self.new_plan.deinit(gpa);
        gpa.free(self.new_test_indices);
        gpa.free(self.removed_test_indices);
        gpa.free(self.modified_test_refs);
    }

    pub fn hasSemanticChanges(self: *const DiffResult) bool {
        return !std.mem.eql(u8, self.old_machine_name, self.new_machine_name) or
            self.added_states.len > 0 or
            self.removed_states.len > 0 or
            self.modified_states.len > 0 or
            self.added_transitions.len > 0 or
            self.removed_transitions.len > 0 or
            self.modified_transitions.len > 0;
    }
};

pub fn computeDiff(gpa: Allocator, old_m: *const Machine, new_m: *const Machine) !DiffResult {
    var added_states: std.ArrayList(StateSnapshot) = .empty;
    errdefer {
        for (added_states.items) |*s| s.deinit(gpa);
        added_states.deinit(gpa);
    }
    var removed_states: std.ArrayList(StateSnapshot) = .empty;
    errdefer {
        for (removed_states.items) |*s| s.deinit(gpa);
        removed_states.deinit(gpa);
    }
    var modified_states: std.ArrayList(ModifiedState) = .empty;
    errdefer {
        for (modified_states.items) |*s| s.deinit(gpa);
        modified_states.deinit(gpa);
    }

    var added_transitions: std.ArrayList(TransitionSnapshot) = .empty;
    errdefer {
        for (added_transitions.items) |*t| t.deinit(gpa);
        added_transitions.deinit(gpa);
    }
    var removed_transitions: std.ArrayList(TransitionSnapshot) = .empty;
    errdefer {
        for (removed_transitions.items) |*t| t.deinit(gpa);
        removed_transitions.deinit(gpa);
    }
    var modified_transitions: std.ArrayList(ModifiedTransition) = .empty;
    errdefer {
        for (modified_transitions.items) |*t| t.deinit(gpa);
        modified_transitions.deinit(gpa);
    }

    // Index new states by qualified_name (excluding root 0, which is matched to root 0).
    var new_by_qname: std.StringHashMapUnmanaged(StateId) = .empty;
    defer new_by_qname.deinit(gpa);
    for (1..new_m.stateCount()) |i| {
        const sid: StateId = @intCast(i);
        try new_by_qname.put(gpa, new_m.stateQualifiedName(sid), sid);
    }

    const matched_new = try gpa.alloc(bool, new_m.stateCount());
    defer gpa.free(matched_new);
    @memset(matched_new, false);
    matched_new[0] = true;

    // Compare root (0) initial/entry/exit/transitions
    try diffMatchedState(gpa, old_m, 0, new_m, 0, &modified_states, &added_transitions, &removed_transitions, &modified_transitions, false);

    // Match old states against new states
    for (1..old_m.stateCount()) |i| {
        const old_sid: StateId = @intCast(i);
        const qname = old_m.stateQualifiedName(old_sid);
        if (new_by_qname.get(qname)) |new_sid| {
            matched_new[new_sid] = true;
            try diffMatchedState(gpa, old_m, old_sid, new_m, new_sid, &modified_states, &added_transitions, &removed_transitions, &modified_transitions, true);
        } else {
            try removed_states.append(gpa, try snapshotState(gpa, old_m, old_sid));
            for (old_m.stateTransitions(old_sid)) |tid| {
                try removed_transitions.append(gpa, try snapshotTransition(gpa, old_m, tid));
            }
        }
    }

    // Remaining unmatched new states -> added
    for (1..new_m.stateCount()) |i| {
        const new_sid: StateId = @intCast(i);
        if (!matched_new[new_sid]) {
            try added_states.append(gpa, try snapshotState(gpa, new_m, new_sid));
            for (new_m.stateTransitions(new_sid)) |tid| {
                try added_transitions.append(gpa, try snapshotTransition(gpa, new_m, tid));
            }
        }
    }

    // Diff generated test plans using stable TC-xxxxxx IDs
    var old_plan = try testgen.generate(gpa, old_m, .{ .include_invalid = true });
    errdefer old_plan.deinit(gpa);
    var new_plan = try testgen.generate(gpa, new_m, .{ .include_invalid = true });
    errdefer new_plan.deinit(gpa);

    var old_by_id: std.StringHashMapUnmanaged(usize) = .empty;
    defer old_by_id.deinit(gpa);
    for (old_plan.cases, 0..) |*tc, idx| {
        try old_by_id.put(gpa, &tc.id, idx);
    }

    const matched_old_tc = try gpa.alloc(bool, old_plan.cases.len);
    defer gpa.free(matched_old_tc);
    @memset(matched_old_tc, false);

    var new_test_indices: std.ArrayList(usize) = .empty;
    errdefer new_test_indices.deinit(gpa);
    var removed_test_indices: std.ArrayList(usize) = .empty;
    errdefer removed_test_indices.deinit(gpa);
    var modified_test_refs: std.ArrayList(ModifiedTestCaseRef) = .empty;
    errdefer modified_test_refs.deinit(gpa);

    var unchanged_count: usize = 0;

    for (new_plan.cases, 0..) |*new_tc, new_idx| {
        if (old_by_id.get(&new_tc.id)) |old_idx| {
            matched_old_tc[old_idx] = true;
            if (testCaseEql(&old_plan.cases[old_idx], new_tc)) {
                unchanged_count += 1;
            } else {
                try modified_test_refs.append(gpa, .{ .old_idx = old_idx, .new_idx = new_idx });
            }
        } else {
            try new_test_indices.append(gpa, new_idx);
        }
    }

    for (0..old_plan.cases.len) |old_idx| {
        if (!matched_old_tc[old_idx]) {
            try removed_test_indices.append(gpa, old_idx);
        }
    }

    const old_mname = try gpa.dupe(u8, old_m.stateName(0));
    errdefer gpa.free(old_mname);
    const new_mname = try gpa.dupe(u8, new_m.stateName(0));
    errdefer gpa.free(new_mname);

    return .{
        .old_machine_name = old_mname,
        .new_machine_name = new_mname,
        .added_states = try added_states.toOwnedSlice(gpa),
        .removed_states = try removed_states.toOwnedSlice(gpa),
        .modified_states = try modified_states.toOwnedSlice(gpa),
        .added_transitions = try added_transitions.toOwnedSlice(gpa),
        .removed_transitions = try removed_transitions.toOwnedSlice(gpa),
        .modified_transitions = try modified_transitions.toOwnedSlice(gpa),
        .old_plan = old_plan,
        .new_plan = new_plan,
        .new_test_indices = try new_test_indices.toOwnedSlice(gpa),
        .removed_test_indices = try removed_test_indices.toOwnedSlice(gpa),
        .modified_test_refs = try modified_test_refs.toOwnedSlice(gpa),
        .unchanged_test_count = unchanged_count,
    };
}

fn diffMatchedState(
    gpa: Allocator,
    old_m: *const Machine,
    old_sid: StateId,
    new_m: *const Machine,
    new_sid: StateId,
    modified_states: *std.ArrayList(ModifiedState),
    added_transitions: *std.ArrayList(TransitionSnapshot),
    removed_transitions: *std.ArrayList(TransitionSnapshot),
    modified_transitions: *std.ArrayList(ModifiedTransition),
    record_state_meta: bool,
) !void {
    var old_snap = try snapshotState(gpa, old_m, old_sid);
    var old_owned = true;
    defer if (old_owned) old_snap.deinit(gpa);

    var new_snap = try snapshotState(gpa, new_m, new_sid);
    var new_owned = true;
    defer if (new_owned) new_snap.deinit(gpa);

    if (!stateSnapEql(&old_snap, &new_snap)) {
        if (record_state_meta or !optStrEql(old_snap.initial, new_snap.initial) or
            !strListEql(old_snap.entry_actions, new_snap.entry_actions) or
            !strListEql(old_snap.exit_actions, new_snap.exit_actions))
        {
            old_owned = false;
            new_owned = false;
            try modified_states.append(gpa, .{ .old = old_snap, .new = new_snap });
        }
    }

    // Diff outgoing transitions on this matched state.
    const old_tids = old_m.stateTransitions(old_sid);
    const new_tids = new_m.stateTransitions(new_sid);

    var old_snaps = try gpa.alloc(TransitionSnapshot, old_tids.len);
    var old_built: usize = 0;
    defer {
        for (old_snaps[0..old_built]) |*t| t.deinit(gpa);
        gpa.free(old_snaps);
    }
    for (old_tids, 0..) |tid, i| {
        old_snaps[i] = try snapshotTransition(gpa, old_m, tid);
        old_built += 1;
    }

    var new_snaps = try gpa.alloc(TransitionSnapshot, new_tids.len);
    var new_built: usize = 0;
    defer {
        for (new_snaps[0..new_built]) |*t| t.deinit(gpa);
        gpa.free(new_snaps);
    }
    for (new_tids, 0..) |tid, i| {
        new_snaps[i] = try snapshotTransition(gpa, new_m, tid);
        new_built += 1;
    }

    const old_matched = try gpa.alloc(bool, old_snaps.len);
    defer gpa.free(old_matched);
    @memset(old_matched, false);

    const new_matched = try gpa.alloc(bool, new_snaps.len);
    defer gpa.free(new_matched);
    @memset(new_matched, false);

    // Pass 1: exact (event, guard, target) match
    for (0..old_snaps.len) |oi| {
        for (0..new_snaps.len) |ni| {
            if (new_matched[ni]) continue;
            if (std.mem.eql(u8, old_snaps[oi].event, new_snaps[ni].event) and
                std.mem.eql(u8, old_snaps[oi].guard, new_snaps[ni].guard) and
                std.mem.eql(u8, old_snaps[oi].target_state, new_snaps[ni].target_state))
            {
                old_matched[oi] = true;
                new_matched[ni] = true;
                if (!strListEql(old_snaps[oi].actions, new_snaps[ni].actions)) {
                    try modified_transitions.append(gpa, .{
                        .old = try cloneTransitionSnapshot(gpa, &old_snaps[oi]),
                        .new = try cloneTransitionSnapshot(gpa, &new_snaps[ni]),
                    });
                }
                break;
            }
        }
    }

    // Pass 2: match remaining transitions sharing (event, target) (guard/action edits)
    for (0..old_snaps.len) |oi| {
        if (old_matched[oi]) continue;
        for (0..new_snaps.len) |ni| {
            if (new_matched[ni]) continue;
            if (std.mem.eql(u8, old_snaps[oi].event, new_snaps[ni].event) and
                std.mem.eql(u8, old_snaps[oi].target_state, new_snaps[ni].target_state))
            {
                old_matched[oi] = true;
                new_matched[ni] = true;
                try modified_transitions.append(gpa, .{
                    .old = try cloneTransitionSnapshot(gpa, &old_snaps[oi]),
                    .new = try cloneTransitionSnapshot(gpa, &new_snaps[ni]),
                });
                break;
            }
        }
    }

    for (0..old_snaps.len) |oi| {
        if (!old_matched[oi]) {
            try removed_transitions.append(gpa, try cloneTransitionSnapshot(gpa, &old_snaps[oi]));
        }
    }
    for (0..new_snaps.len) |ni| {
        if (!new_matched[ni]) {
            try added_transitions.append(gpa, try cloneTransitionSnapshot(gpa, &new_snaps[ni]));
        }
    }
}

fn snapshotState(gpa: Allocator, m: *const Machine, sid: StateId) !StateSnapshot {
    const qname = if (sid == 0)
        try gpa.dupe(u8, "(root)")
    else
        try gpa.dupe(u8, m.stateQualifiedName(sid));
    errdefer gpa.free(qname);

    const init_s = if (m.state_initials[sid]) |isid|
        try gpa.dupe(u8, m.stateQualifiedName(isid))
    else
        null;
    errdefer if (init_s) |s| gpa.free(s);

    const entries = try dupStringIdList(gpa, m, m.stateEntryActions(sid));
    errdefer {
        for (entries) |a| gpa.free(a);
        gpa.free(entries);
    }

    const exits = try dupStringIdList(gpa, m, m.stateExitActions(sid));
    errdefer {
        for (exits) |a| gpa.free(a);
        gpa.free(exits);
    }

    return .{
        .qualified_name = qname,
        .kind = m.state_kinds[sid],
        .initial = init_s,
        .entry_actions = entries,
        .exit_actions = exits,
    };
}

fn snapshotTransition(gpa: Allocator, m: *const Machine, tid: TransitionId) !TransitionSnapshot {
    const src_sid = m.transition_sources[tid];
    const src = if (src_sid == 0)
        try gpa.dupe(u8, "(root)")
    else
        try gpa.dupe(u8, m.stateQualifiedName(src_sid));
    errdefer gpa.free(src);

    const ev = if (m.transition_events[tid]) |eid|
        try gpa.dupe(u8, m.getString(eid))
    else
        try gpa.dupe(u8, "(always)");
    errdefer gpa.free(ev);

    const guard = if (m.transition_guards[tid]) |gid|
        try m.formatGuardAlloc(gpa, gid)
    else
        try gpa.dupe(u8, "");
    errdefer gpa.free(guard);

    const tgt = if (m.transition_targets[tid]) |tsid|
        try gpa.dupe(u8, m.stateQualifiedName(tsid))
    else
        try gpa.dupe(u8, "(internal)");
    errdefer gpa.free(tgt);

    const actions = try dupStringIdList(gpa, m, m.transitionActions(tid));

    return .{
        .source_state = src,
        .event = ev,
        .guard = guard,
        .target_state = tgt,
        .actions = actions,
    };
}

fn cloneTransitionSnapshot(gpa: Allocator, t: *const TransitionSnapshot) !TransitionSnapshot {
    const src = try gpa.dupe(u8, t.source_state);
    errdefer gpa.free(src);
    const ev = try gpa.dupe(u8, t.event);
    errdefer gpa.free(ev);
    const guard = try gpa.dupe(u8, t.guard);
    errdefer gpa.free(guard);
    const tgt = try gpa.dupe(u8, t.target_state);
    errdefer gpa.free(tgt);

    const actions = try gpa.alloc([]const u8, t.actions.len);
    errdefer gpa.free(actions);
    var built: usize = 0;
    errdefer for (actions[0..built]) |a| gpa.free(a);
    for (t.actions, 0..) |a, i| {
        actions[i] = try gpa.dupe(u8, a);
        built += 1;
    }

    return .{
        .source_state = src,
        .event = ev,
        .guard = guard,
        .target_state = tgt,
        .actions = actions,
    };
}

fn dupStringIdList(gpa: Allocator, m: *const Machine, ids: []const ir.StringId) ![][]const u8 {
    const out = try gpa.alloc([]const u8, ids.len);
    errdefer gpa.free(out);
    var built: usize = 0;
    errdefer for (out[0..built]) |s| gpa.free(s);
    for (ids, 0..) |id, i| {
        out[i] = try gpa.dupe(u8, m.getString(id));
        built += 1;
    }
    return out;
}

fn optStrEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a != null and b != null) return std.mem.eql(u8, a.?, b.?);
    return false;
}

fn strListEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |sa, sb| {
        if (!std.mem.eql(u8, sa, sb)) return false;
    }
    return true;
}

fn stateSnapEql(a: *const StateSnapshot, b: *const StateSnapshot) bool {
    return a.kind == b.kind and
        optStrEql(a.initial, b.initial) and
        strListEql(a.entry_actions, b.entry_actions) and
        strListEql(a.exit_actions, b.exit_actions);
}

fn assumptionsEql(a: []const testgen.GuardAssumption, b: []const testgen.GuardAssumption) bool {
    if (a.len != b.len) return false;
    for (a, b) |aa, ab| {
        if (aa.value != ab.value or !std.mem.eql(u8, aa.name, ab.name)) return false;
    }
    return true;
}

fn testCaseEql(a: *const testgen.TestCase, b: *const testgen.TestCase) bool {
    if (a.category != b.category) return false;
    if (!std.mem.eql(u8, a.event, b.event)) return false;
    if (!std.mem.eql(u8, a.guard_desc, b.guard_desc)) return false;
    if (!assumptionsEql(a.trigger_assumptions, b.trigger_assumptions)) return false;
    if (!strListEql(a.expected_states, b.expected_states)) return false;

    if (a.setup.len != b.setup.len) return false;
    for (a.setup, b.setup) |sa, sb| {
        if (!std.mem.eql(u8, sa.event, sb.event)) return false;
        if (!assumptionsEql(sa.assumptions, sb.assumptions)) return false;
        if (!strListEql(sa.resulting_states, sb.resulting_states)) return false;
    }

    if (a.expected_actions.len != b.expected_actions.len) return false;
    for (a.expected_actions, b.expected_actions) |aa, ab| {
        if (aa.phase != ab.phase or !std.mem.eql(u8, aa.name, ab.name)) return false;
    }
    return true;
}

test "diff classifies added/removed/modified states, guards, actions, transitions, and test cases" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const v1 =
        \\machine Order {
        \\  initial Draft
        \\  state Draft {
        \\    on Submit -> Paid / charge
        \\    on Cancel -> Cancelled
        \\  }
        \\  state Paid {
        \\    entry / send_receipt
        \\    on Refund -> Cancelled
        \\  }
        \\  final state Cancelled
        \\}
    ;
    const v2 =
        \\machine Order {
        \\  initial Draft
        \\  state Draft {
        \\    on Submit [has_card] -> Paid / charge, log_charge
        \\    on Cancel -> Cancelled
        \\  }
        \\  state Paid {
        \\    entry / send_receipt, audit_log
        \\    on Refund -> Refunded / refund_card
        \\  }
        \\  final state Refunded
        \\  final state Cancelled
        \\}
    ;

    var p1 = try parser.parse(gpa, v1);
    defer p1.deinit(gpa);
    var val1 = try validate.validate(gpa, &(p1.machine.?));
    defer val1.deinit(gpa);

    var p2 = try parser.parse(gpa, v2);
    defer p2.deinit(gpa);
    var val2 = try validate.validate(gpa, &(p2.machine.?));
    defer val2.deinit(gpa);

    var d = try computeDiff(gpa, &(p1.machine.?), &(p2.machine.?));
    defer d.deinit(gpa);

    try std.testing.expect(d.hasSemanticChanges());
    try std.testing.expectEqual(@as(usize, 1), d.added_states.len);
    try std.testing.expectEqualStrings("Refunded", d.added_states[0].qualified_name);

    try std.testing.expectEqual(@as(usize, 1), d.modified_states.len);
    try std.testing.expectEqualStrings("Paid", d.modified_states[0].new.qualified_name);

    // `Draft: on Submit` modified (guard + action added); `Paid: on Refund` removed & added (target changed).
    try std.testing.expectEqual(@as(usize, 1), d.modified_transitions.len);
    try std.testing.expectEqual(@as(usize, 1), d.added_transitions.len);
    try std.testing.expectEqual(@as(usize, 1), d.removed_transitions.len);

    // `Draft -> Cancelled` kept same ID and same behavior -> counted unchanged.
    try std.testing.expect(d.unchanged_test_count >= 1);
    try std.testing.expect(d.new_test_indices.len >= 2);
    try std.testing.expect(d.removed_test_indices.len >= 2);
}

test "diff detects MODIFIED test case when entry action on target changes while ID stays identical" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");

    const v1 =
        \\machine Flow {
        \\  initial A
        \\  state A {
        \\    on Go -> B
        \\  }
        \\  final state B
        \\}
    ;
    const v2 =
        \\machine Flow {
        \\  initial A
        \\  state A {
        \\    on Go -> B
        \\  }
        \\  final state B {
        \\    entry / notify_b
        \\  }
        \\}
    ;

    var p1 = try parser.parse(gpa, v1);
    defer p1.deinit(gpa);
    var val1 = try validate.validate(gpa, &(p1.machine.?));
    defer val1.deinit(gpa);

    var p2 = try parser.parse(gpa, v2);
    defer p2.deinit(gpa);
    var val2 = try validate.validate(gpa, &(p2.machine.?));
    defer val2.deinit(gpa);

    var d = try computeDiff(gpa, &(p1.machine.?), &(p2.machine.?));
    defer d.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), d.modified_test_refs.len);
    const pair = d.modified_test_refs[0];
    try std.testing.expectEqualStrings(&d.old_plan.cases[pair.old_idx].id, &d.new_plan.cases[pair.new_idx].id);
    try std.testing.expectEqual(@as(usize, 0), d.old_plan.cases[pair.old_idx].expected_actions.len);
    try std.testing.expectEqual(@as(usize, 1), d.new_plan.cases[pair.new_idx].expected_actions.len);
}
