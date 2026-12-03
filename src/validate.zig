const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");

const Machine = ir.Machine;
const StateId = ir.StateId;
const TransitionId = ir.TransitionId;
const GuardExprId = ir.GuardExprId;
const Diagnostic = ir.Diagnostic;
const DiagnosticCode = ir.DiagnosticCode;
const Span = ir.Span;

pub const ValidationResult = struct {
    diagnostics: []Diagnostic,

    pub fn deinit(self: *ValidationResult, gpa: Allocator) void {
        for (self.diagnostics) |d| gpa.free(d.message);
        gpa.free(self.diagnostics);
    }

    pub fn hasErrors(self: *const ValidationResult) bool {
        for (self.diagnostics) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }

    pub fn errorCount(self: *const ValidationResult) usize {
        var count: usize = 0;
        for (self.diagnostics) |d| {
            if (d.severity == .err) count += 1;
        }
        return count;
    }

    pub fn warningCount(self: *const ValidationResult) usize {
        var count: usize = 0;
        for (self.diagnostics) |d| {
            if (d.severity == .warn) count += 1;
        }
        return count;
    }
};

fn addDiag(
    diags: *std.ArrayList(Diagnostic),
    gpa: Allocator,
    severity: ir.Severity,
    code: DiagnosticCode,
    span: Span,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    const msg = try std.fmt.allocPrint(gpa, fmt, args);
    errdefer gpa.free(msg);
    try diags.append(gpa, .{
        .severity = severity,
        .code = code,
        .span = span,
        .message = msg,
    });
}

fn resolveGuardRefs(
    machine: *Machine,
    source_state: StateId,
    guard_id: GuardExprId,
    diags: *std.ArrayList(Diagnostic),
    gpa: Allocator,
) !void {
    switch (machine.guards[guard_id]) {
        .opaque_name => {},
        .in_state => |*ins| {
            const text = machine.getString(ins.ref.text);
            if (machine.resolveRef(source_state, text)) |sid| {
                ins.resolved = sid;
            } else {
                try addDiag(
                    diags,
                    gpa,
                    .err,
                    .invalid_in_ref,
                    ins.ref.span,
                    "unresolved state reference '{s}' in in(...) guard",
                    .{text},
                );
            }
        },
        .not => |inner| try resolveGuardRefs(machine, source_state, inner, diags, gpa),
        .and_op => |op| {
            try resolveGuardRefs(machine, source_state, op.lhs, diags, gpa);
            try resolveGuardRefs(machine, source_state, op.rhs, diags, gpa);
        },
    }
}

pub fn validate(gpa: Allocator, machine: *Machine) !ValidationResult {
    var diags: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (diags.items) |d| gpa.free(d.message);
        diags.deinit(gpa);
    }

    const n_states = machine.stateCount();

    // 1. Structural checks & duplicate siblings
    if (machine.stateChildren(0).len == 0) {
        try addDiag(&diags, gpa, .err, .empty_machine, machine.state_spans[0], "machine '{s}' has no states", .{
            machine.stateName(0),
        });
    }

    for (0..n_states) |i| {
        const sid: StateId = @intCast(i);
        const kind = machine.state_kinds[sid];
        const children = machine.stateChildren(sid);

        // Duplicate sibling names check
        for (children, 0..) |c1, idx1| {
            const name1 = machine.state_names[c1];
            for (children[idx1 + 1 ..]) |c2| {
                if (machine.state_names[c2] == name1) {
                    try addDiag(&diags, gpa, .err, .duplicate_state, machine.state_spans[c2], "duplicate sibling state '{s}'", .{
                        machine.stateName(c2),
                    });
                }
            }
        }

        switch (kind) {
            .compound => {
                if (children.len > 0 or sid != 0) {
                    if (machine.state_initial_refs[sid]) |ref| {
                        const ref_str = machine.getString(ref.text);
                        if (machine.resolveInitialRef(sid, ref_str)) |target_id| {
                            machine.state_initials[sid] = target_id;
                        } else {
                            try addDiag(&diags, gpa, .err, .invalid_initial, ref.span, "initial target '{s}' is not a descendant of '{s}'", .{
                                ref_str,
                                machine.stateQualifiedName(sid),
                            });
                        }
                    } else if (children.len > 0) {
                        try addDiag(&diags, gpa, .err, .missing_initial, machine.state_spans[sid], "compound state '{s}' is missing an 'initial' declaration", .{
                            machine.stateQualifiedName(sid),
                        });
                    }
                }
            },
            .parallel => {
                if (children.len == 0) {
                    try addDiag(&diags, gpa, .err, .empty_parallel, machine.state_spans[sid], "parallel state '{s}' has no regions", .{
                        machine.stateQualifiedName(sid),
                    });
                }
            },
            .final => {
                if (children.len > 0) {
                    try addDiag(&diags, gpa, .err, .final_has_children, machine.state_spans[sid], "final state '{s}' cannot contain child states", .{
                        machine.stateQualifiedName(sid),
                    });
                }
                if (machine.stateTransitions(sid).len > 0) {
                    try addDiag(&diags, gpa, .err, .final_has_transitions, machine.state_spans[sid], "final state '{s}' cannot have outgoing transitions", .{
                        machine.stateQualifiedName(sid),
                    });
                }
            },
            .atomic => {},
        }
    }

    // 2. Resolve transition targets & guard `in(...)` references
    for (0..machine.transitionCount()) |i| {
        const tid: TransitionId = @intCast(i);
        const src = machine.transition_sources[tid];
        if (machine.transition_target_refs[tid]) |ref| {
            const text = machine.getString(ref.text);
            if (machine.resolveRef(src, text)) |target_id| {
                machine.transition_targets[tid] = target_id;
            } else {
                try addDiag(&diags, gpa, .err, .unknown_target, ref.span, "unknown transition target '{s}'", .{text});
            }
        }
        if (machine.transition_guards[tid]) |gid| {
            try resolveGuardRefs(machine, src, gid, &diags, gpa);
        }
    }

    // 3. Reachability analysis
    const visited = try gpa.alloc(bool, n_states);
    defer gpa.free(visited);
    @memset(visited, false);

    var queue: std.ArrayList(StateId) = .empty;
    defer queue.deinit(gpa);

    try enqueueEntrySubtree(machine, 0, visited, &queue, gpa);

    var head: usize = 0;
    while (head < queue.items.len) : (head += 1) {
        const s = queue.items[head];
        for (machine.stateTransitions(s)) |tid| {
            if (machine.transition_targets[tid]) |tgt| {
                try enqueueEntrySubtree(machine, tgt, visited, &queue, gpa);
            }
        }
    }

    for (1..n_states) |i| {
        const sid: StateId = @intCast(i);
        if (!visited[sid]) {
            try addDiag(&diags, gpa, .err, .unreachable_state, machine.state_spans[sid], "state '{s}' is unreachable", .{
                machine.stateQualifiedName(sid),
            });
        }
    }

    // 4. Eventless (`always`) cycle detection
    try detectEventlessCycles(gpa, machine, &diags);

    // 5. Non-final dead ends (reachable atomic state with no outgoing transitions on self or ancestors)
    for (1..n_states) |i| {
        const sid: StateId = @intCast(i);
        if (!visited[sid]) continue;
        if (machine.state_kinds[sid] != .atomic) continue;

        var has_escape = false;
        var cur: ?StateId = sid;
        while (cur) |s| {
            if (machine.stateTransitions(s).len > 0) {
                has_escape = true;
                break;
            }
            cur = machine.state_parents[s];
        }
        if (!has_escape) {
            try addDiag(&diags, gpa, .warn, .non_final_dead_end, machine.state_spans[sid], "non-final state '{s}' has no outgoing transitions", .{
                machine.stateQualifiedName(sid),
            });
        }
    }

    return .{ .diagnostics = try diags.toOwnedSlice(gpa) };
}

fn enqueueState(sid: StateId, visited: []bool, queue: *std.ArrayList(StateId), gpa: Allocator) !void {
    if (!visited[sid]) {
        visited[sid] = true;
        try queue.append(gpa, sid);
    }
}

fn enqueueEntrySubtree(
    machine: *const Machine,
    target: StateId,
    visited: []bool,
    queue: *std.ArrayList(StateId),
    gpa: Allocator,
) Allocator.Error!void {
    // Mark ancestors up to root and enter parallel sibling regions if crossing into a parallel state.
    var path: std.ArrayList(StateId) = .empty;
    defer path.deinit(gpa);

    var cur: ?StateId = target;
    while (cur) |s| {
        try path.append(gpa, s);
        cur = machine.state_parents[s];
    }

    // Walk top-down along path
    var idx = path.items.len;
    while (idx > 0) {
        idx -= 1;
        const s = path.items[idx];
        const already_visited = visited[s];
        try enqueueState(s, visited, queue, gpa);
        if (!already_visited and idx > 0 and machine.state_kinds[s] == .parallel) {
            const next_on_path = path.items[idx - 1];
            for (machine.stateChildren(s)) |region| {
                if (region != next_on_path and !visited[region]) {
                    try enqueueInitialClosure(machine, region, visited, queue, gpa);
                }
            }
        }
    }

    // Enter target's initial closure
    try enqueueInitialClosure(machine, target, visited, queue, gpa);
}

fn enqueueInitialClosure(
    machine: *const Machine,
    sid: StateId,
    visited: []bool,
    queue: *std.ArrayList(StateId),
    gpa: Allocator,
) Allocator.Error!void {
    try enqueueState(sid, visited, queue, gpa);
    switch (machine.state_kinds[sid]) {
        .compound => {
            if (machine.state_initials[sid]) |init_target| {
                try enqueueEntrySubtree(machine, init_target, visited, queue, gpa);
            }
        },
        .parallel => {
            for (machine.stateChildren(sid)) |region| {
                try enqueueInitialClosure(machine, region, visited, queue, gpa);
            }
        },
        .atomic, .final => {},
    }
}

const VisitColor = enum(u8) { unvisited, visiting, done };

fn detectEventlessCycles(gpa: Allocator, machine: *const Machine, diags: *std.ArrayList(Diagnostic)) !void {
    const n = machine.stateCount();
    const color = try gpa.alloc(VisitColor, n);
    defer gpa.free(color);
    @memset(color, .unvisited);

    const reported = try gpa.alloc(bool, machine.transitionCount());
    defer gpa.free(reported);
    @memset(reported, false);

    for (0..n) |i| {
        const sid: StateId = @intCast(i);
        if (color[sid] == .unvisited) {
            try dfsAlways(machine, sid, color, reported, diags, gpa);
        }
    }
}

fn dfsAlways(
    machine: *const Machine,
    u: StateId,
    color: []VisitColor,
    reported: []bool,
    diags: *std.ArrayList(Diagnostic),
    gpa: Allocator,
) !void {
    color[u] = .visiting;

    // 1. Entry edges from compound initial / parallel regions
    switch (machine.state_kinds[u]) {
        .compound => {
            if (machine.state_initials[u]) |init_s| {
                if (color[init_s] == .unvisited) {
                    try dfsAlways(machine, init_s, color, reported, diags, gpa);
                }
            }
        },
        .parallel => {
            for (machine.stateChildren(u)) |region| {
                if (color[region] == .unvisited) {
                    try dfsAlways(machine, region, color, reported, diags, gpa);
                }
            }
        },
        .atomic, .final => {},
    }

    // 2. Always transitions on `u` and its ancestors
    var cur: ?StateId = u;
    while (cur) |anc| {
        for (machine.stateTransitions(anc)) |tid| {
            if (machine.transition_events[tid] != null) continue;
            const tgt = machine.transition_targets[tid] orelse continue;
            if (color[tgt] == .visiting) {
                if (!reported[tid]) {
                    reported[tid] = true;
                    try addDiag(
                        diags,
                        gpa,
                        .err,
                        .eventless_cycle,
                        machine.transition_spans[tid],
                        "eventless ('always') transition forms a potential cycle to '{s}'",
                        .{machine.stateQualifiedName(tgt)},
                    );
                }
            } else if (color[tgt] == .unvisited) {
                try dfsAlways(machine, tgt, color, reported, diags, gpa);
            }
        }
        cur = machine.state_parents[anc];
    }

    color[u] = .done;
}

test "validate accepts OrderCheckout example with zero diagnostics" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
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
    try std.testing.expectEqual(@as(usize, 0), parsed.diagnostics.len);

    var val = try validate(gpa, &(parsed.machine.?));
    defer val.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), val.diagnostics.len);
}

test "validate catches all static analysis error and warning rules" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");

    // 1. Unknown target & invalid in() reference
    {
        const src =
            \\machine M {
            \\  initial A
            \\  state A {
            \\    on Go [in(NoSuch.State)] -> Ghost
            \\  }
            \\}
        ;
        var p = try parser.parse(gpa, src);
        defer p.deinit(gpa);
        var v = try validate(gpa, &(p.machine.?));
        defer v.deinit(gpa);
        try std.testing.expect(v.hasErrors());
        var has_unknown = false;
        var has_in = false;
        for (v.diagnostics) |d| {
            if (d.code == .unknown_target) has_unknown = true;
            if (d.code == .invalid_in_ref) has_in = true;
        }
        try std.testing.expect(has_unknown and has_in);
    }

    // 2. Missing initial in compound state & duplicate sibling state
    {
        const src =
            \\machine M {
            \\  initial A
            \\  state A {
            \\    state Sub1
            \\    state Sub1
            \\  }
            \\}
        ;
        var p = try parser.parse(gpa, src);
        defer p.deinit(gpa);
        var v = try validate(gpa, &(p.machine.?));
        defer v.deinit(gpa);
        var has_missing = false;
        var has_dup = false;
        for (v.diagnostics) |d| {
            if (d.code == .missing_initial) has_missing = true;
            if (d.code == .duplicate_state) has_dup = true;
        }
        try std.testing.expect(has_missing and has_dup);
    }

    // 3. Unreachable state & non-final dead end warning
    {
        const src =
            \\machine M {
            \\  initial A
            \\  state A {
            \\    on Go -> B
            \\  }
            \\  state B
            \\  state Orphan
            \\}
        ;
        var p = try parser.parse(gpa, src);
        defer p.deinit(gpa);
        var v = try validate(gpa, &(p.machine.?));
        defer v.deinit(gpa);
        var has_unreach = false;
        var has_dead_end = false;
        for (v.diagnostics) |d| {
            if (d.code == .unreachable_state) has_unreach = true;
            if (d.code == .non_final_dead_end and d.severity == .warn) has_dead_end = true;
        }
        try std.testing.expect(has_unreach and has_dead_end);
    }

    // 4. Eventless cycle
    {
        const src =
            \\machine M {
            \\  initial A
            \\  state A {
            \\    always -> B
            \\  }
            \\  state B {
            \\    always -> A
            \\  }
            \\}
        ;
        var p = try parser.parse(gpa, src);
        defer p.deinit(gpa);
        var v = try validate(gpa, &(p.machine.?));
        defer v.deinit(gpa);
        var has_cycle = false;
        for (v.diagnostics) |d| {
            if (d.code == .eventless_cycle) has_cycle = true;
        }
        try std.testing.expect(has_cycle);
    }
}
