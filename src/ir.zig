const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const StringId = u32;
pub const StateId = u32;
pub const TransitionId = u32;
pub const GuardExprId = u32;

pub const Span = struct {
    start: u32,
    end: u32,
};

pub const Range = struct {
    start: u32,
    len: u32,
};

pub const Ref = struct {
    text: StringId,
    span: Span,
};

pub const StateKind = enum(u8) {
    atomic,
    compound,
    parallel,
    final,

    pub fn label(self: StateKind) []const u8 {
        return switch (self) {
            .atomic => "atomic",
            .compound => "compound",
            .parallel => "parallel",
            .final => "final",
        };
    }
};

pub const GuardNode = union(enum) {
    opaque_name: struct {
        name: StringId,
        span: Span,
    },
    in_state: struct {
        ref: Ref,
        resolved: ?StateId,
    },
    not: GuardExprId,
    and_op: struct {
        lhs: GuardExprId,
        rhs: GuardExprId,
    },
};

pub const Severity = enum(u8) {
    err,
    warn,

    pub fn label(self: Severity) []const u8 {
        return switch (self) {
            .err => "error",
            .warn => "warning",
        };
    }
};

pub const DiagnosticCode = enum {
    syntax_error,
    unknown_target,
    invalid_in_ref,
    invalid_initial,
    missing_initial,
    duplicate_state,
    duplicate_initial,
    empty_machine,
    empty_parallel,
    final_has_children,
    final_has_transitions,
    unreachable_state,
    eventless_cycle,
    non_final_dead_end,
};

pub const Diagnostic = struct {
    severity: Severity,
    code: DiagnosticCode,
    span: Span,
    message: []const u8,
};

pub const StringPool = struct {
    bytes: []const u8,
    spans: []const Span,

    pub fn get(self: *const StringPool, id: StringId) []const u8 {
        const s = self.spans[id];
        return self.bytes[s.start..s.end];
    }

    pub fn deinit(self: *StringPool, gpa: Allocator) void {
        gpa.free(self.bytes);
        gpa.free(self.spans);
    }
};

/// Safe, allocation-stable string interner using byte offsets rather than raw slice keys.
pub const InternTable = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    buckets: std.HashMapUnmanaged(StringId, void, KeyContext, std.hash_map.default_max_load_percentage) = .empty,

    pub const empty: InternTable = .{};

    const KeyContext = struct {
        bytes: *const std.ArrayList(u8),
        spans: *const std.ArrayList(Span),

        pub fn hash(ctx: @This(), id: StringId) u64 {
            const s = ctx.spans.items[id];
            return std.hash.Wyhash.hash(0, ctx.bytes.items[s.start..s.end]);
        }

        pub fn eql(ctx: @This(), a: StringId, b: StringId) bool {
            const sa = ctx.spans.items[a];
            const sb = ctx.spans.items[b];
            return std.mem.eql(u8, ctx.bytes.items[sa.start..sa.end], ctx.bytes.items[sb.start..sb.end]);
        }
    };

    const SliceAdapter = struct {
        bytes: *const std.ArrayList(u8),
        spans: *const std.ArrayList(Span),

        pub fn hash(_: @This(), key: []const u8) u64 {
            return std.hash.Wyhash.hash(0, key);
        }

        pub fn eql(ctx: @This(), key: []const u8, id: StringId) bool {
            const s = ctx.spans.items[id];
            return std.mem.eql(u8, key, ctx.bytes.items[s.start..s.end]);
        }
    };

    pub fn deinit(self: *InternTable, gpa: Allocator) void {
        self.bytes.deinit(gpa);
        self.spans.deinit(gpa);
        self.buckets.deinit(gpa);
    }

    pub fn intern(self: *InternTable, gpa: Allocator, text: []const u8) !StringId {
        const adapter: SliceAdapter = .{ .bytes = &self.bytes, .spans = &self.spans };
        if (self.buckets.getKeyAdapted(text, adapter)) |existing| {
            return existing;
        }
        const id: StringId = @intCast(self.spans.items.len);
        const start: u32 = @intCast(self.bytes.items.len);
        try self.bytes.appendSlice(gpa, text);
        const end: u32 = @intCast(self.bytes.items.len);
        try self.spans.append(gpa, .{ .start = start, .end = end });
        const ctx: KeyContext = .{ .bytes = &self.bytes, .spans = &self.spans };
        try self.buckets.putContext(gpa, id, {}, ctx);
        return id;
    }

    pub fn get(self: *const InternTable, id: StringId) []const u8 {
        const s = self.spans.items[id];
        return self.bytes.items[s.start..s.end];
    }

    pub fn toOwnedPool(self: *InternTable, gpa: Allocator) !StringPool {
        self.buckets.deinit(gpa);
        self.buckets = .empty;
        return .{
            .bytes = try self.bytes.toOwnedSlice(gpa),
            .spans = try self.spans.toOwnedSlice(gpa),
        };
    }
};

/// Immutable flat Data-Oriented Statechart IR.
pub const Machine = struct {
    machine_name: StringId,
    strings: StringPool,

    // States (SoA)
    state_names: []const StringId,
    state_qualified_names: []const StringId,
    state_kinds: []const StateKind,
    state_parents: []const ?StateId,
    state_initials: []?StateId,
    state_initial_refs: []const ?Ref,
    state_children: []const Range,
    state_transitions: []const Range,
    state_entry_actions: []const Range,
    state_exit_actions: []const Range,
    state_docs: []const ?StringId,
    state_spans: []const Span,
    state_is_region: []const bool,

    // Transitions (SoA)
    transition_sources: []const StateId,
    transition_targets: []?StateId,
    transition_target_refs: []const ?Ref,
    transition_events: []const ?StringId,
    transition_guards: []const ?GuardExprId,
    transition_actions: []const Range,
    transition_docs: []const ?StringId,
    transition_spans: []const Span,

    // Flat pools & AST
    guards: []GuardNode,
    children_pool: []const StateId,
    state_transitions_pool: []const TransitionId,
    actions_pool: []const StringId,

    pub fn deinit(self: *Machine, gpa: Allocator) void {
        self.strings.deinit(gpa);
        gpa.free(self.state_names);
        gpa.free(self.state_qualified_names);
        gpa.free(self.state_kinds);
        gpa.free(self.state_parents);
        gpa.free(self.state_initials);
        gpa.free(self.state_initial_refs);
        gpa.free(self.state_children);
        gpa.free(self.state_transitions);
        gpa.free(self.state_entry_actions);
        gpa.free(self.state_exit_actions);
        gpa.free(self.state_docs);
        gpa.free(self.state_spans);
        gpa.free(self.state_is_region);

        gpa.free(self.transition_sources);
        gpa.free(self.transition_targets);
        gpa.free(self.transition_target_refs);
        gpa.free(self.transition_events);
        gpa.free(self.transition_guards);
        gpa.free(self.transition_actions);
        gpa.free(self.transition_docs);
        gpa.free(self.transition_spans);

        gpa.free(self.guards);
        gpa.free(self.children_pool);
        gpa.free(self.state_transitions_pool);
        gpa.free(self.actions_pool);
    }

    pub fn stateCount(self: *const Machine) u32 {
        return @intCast(self.state_names.len);
    }

    pub fn transitionCount(self: *const Machine) u32 {
        return @intCast(self.transition_sources.len);
    }

    pub fn getString(self: *const Machine, id: StringId) []const u8 {
        return self.strings.get(id);
    }

    pub fn stateName(self: *const Machine, id: StateId) []const u8 {
        return self.strings.get(self.state_names[id]);
    }

    pub fn stateQualifiedName(self: *const Machine, id: StateId) []const u8 {
        return self.strings.get(self.state_qualified_names[id]);
    }

    pub fn stateChildren(self: *const Machine, id: StateId) []const StateId {
        const r = self.state_children[id];
        return self.children_pool[r.start..][0..r.len];
    }

    pub fn stateTransitions(self: *const Machine, id: StateId) []const TransitionId {
        const r = self.state_transitions[id];
        return self.state_transitions_pool[r.start..][0..r.len];
    }

    pub fn stateEntryActions(self: *const Machine, id: StateId) []const StringId {
        const r = self.state_entry_actions[id];
        return self.actions_pool[r.start..][0..r.len];
    }

    pub fn stateExitActions(self: *const Machine, id: StateId) []const StringId {
        const r = self.state_exit_actions[id];
        return self.actions_pool[r.start..][0..r.len];
    }

    pub fn transitionActions(self: *const Machine, id: TransitionId) []const StringId {
        const r = self.transition_actions[id];
        return self.actions_pool[r.start..][0..r.len];
    }

    pub fn isDescendant(self: *const Machine, maybe_descendant: StateId, ancestor: StateId) bool {
        var cur: ?StateId = maybe_descendant;
        while (cur) |s| {
            if (s == ancestor) return true;
            cur = self.state_parents[s];
        }
        return false;
    }

    pub fn isStrictDescendant(self: *const Machine, maybe_descendant: StateId, ancestor: StateId) bool {
        const p = self.state_parents[maybe_descendant] orelse return false;
        return self.isDescendant(p, ancestor);
    }

    /// Resolves a dotted reference string relative to `context_state`, walking up to root (0).
    pub fn resolveRef(self: *const Machine, context_state: StateId, ref_text: []const u8) ?StateId {
        var scope: ?StateId = context_state;
        while (scope) |s| {
            if (self.matchRelativePath(s, ref_text)) |found| {
                return found;
            }
            scope = self.state_parents[s];
        }
        return null;
    }

    /// Resolves `initial` reference strictly inside `parent_state`'s subtree.
    pub fn resolveInitialRef(self: *const Machine, parent_state: StateId, ref_text: []const u8) ?StateId {
        return self.matchRelativePath(parent_state, ref_text);
    }

    fn matchRelativePath(self: *const Machine, start_parent: StateId, path: []const u8) ?StateId {
        var cur_parent = start_parent;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |seg| {
            if (seg.len == 0) return null;
            var found: ?StateId = null;
            for (self.stateChildren(cur_parent)) |child| {
                if (std.mem.eql(u8, self.stateName(child), seg)) {
                    found = child;
                    break;
                }
            }
            cur_parent = found orelse return null;
        }
        return cur_parent;
    }

    pub fn formatGuard(self: *const Machine, guard_id: GuardExprId, writer: *Io.Writer) Io.Writer.Error!void {
        try self.formatGuardPrec(guard_id, false, writer);
    }

    fn formatGuardPrec(self: *const Machine, guard_id: GuardExprId, need_parens_for_and: bool, writer: *Io.Writer) Io.Writer.Error!void {
        switch (self.guards[guard_id]) {
            .opaque_name => |op| try writer.writeAll(self.getString(op.name)),
            .in_state => |ins| {
                try writer.writeAll("in(");
                if (ins.resolved) |sid| {
                    try writer.writeAll(self.stateQualifiedName(sid));
                } else {
                    try writer.writeAll(self.getString(ins.ref.text));
                }
                try writer.writeByte(')');
            },
            .not => |inner| {
                try writer.writeByte('!');
                try self.formatGuardPrec(inner, true, writer);
            },
            .and_op => |op| {
                if (need_parens_for_and) try writer.writeByte('(');
                try self.formatGuardPrec(op.lhs, false, writer);
                try writer.writeAll(" && ");
                try self.formatGuardPrec(op.rhs, false, writer);
                if (need_parens_for_and) try writer.writeByte(')');
            },
        }
    }

    pub fn formatGuardAlloc(self: *const Machine, gpa: Allocator, guard_id: GuardExprId) ![]u8 {
        var aw: Io.Writer.Allocating = .init(gpa);
        errdefer aw.deinit();
        try self.formatGuard(guard_id, &aw.writer);
        return try aw.toOwnedSlice();
    }
};

pub const LineCol = struct {
    line: u32,
    col: u32,
};

pub fn lineCol(source: []const u8, offset: u32) LineCol {
    const capped = @min(@as(usize, offset), source.len);
    var line: u32 = 1;
    var col: u32 = 1;
    for (source[0..capped]) |c| {
        if (c == '\n') {
            line += 1;
            col = 1;
        } else {
            col += 1;
        }
    }
    return .{ .line = line, .col = col };
}

test "InternTable deduplicates and preserves strings across growth" {
    const gpa = std.testing.allocator;
    var table: InternTable = .empty;
    defer table.deinit(gpa);

    var ids: std.ArrayList(StringId) = .empty;
    defer ids.deinit(gpa);

    for (0..200) |i| {
        var buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "state_name_{d}", .{i % 50});
        const id = try table.intern(gpa, s);
        try ids.append(gpa, id);
    }

    try std.testing.expectEqual(@as(usize, 50), table.spans.items.len);
    try std.testing.expectEqual(ids.items[0], ids.items[50]);
    try std.testing.expectEqualStrings("state_name_12", table.get(ids.items[12]));
}
