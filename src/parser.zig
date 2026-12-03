const std = @import("std");
const Allocator = std.mem.Allocator;
const ir = @import("ir.zig");
const lexer = @import("lexer.zig");

const Lexer = lexer.Lexer;
const Token = lexer.Token;
const TokenTag = lexer.TokenTag;

const StateId = ir.StateId;
const TransitionId = ir.TransitionId;
const StringId = ir.StringId;
const GuardExprId = ir.GuardExprId;
const Span = ir.Span;
const Range = ir.Range;
const Ref = ir.Ref;
const StateKind = ir.StateKind;
const GuardNode = ir.GuardNode;
const Diagnostic = ir.Diagnostic;
const Machine = ir.Machine;

pub const ParseResult = struct {
    machine: ?Machine,
    diagnostics: []Diagnostic,

    pub fn deinit(self: *ParseResult, gpa: Allocator) void {
        if (self.machine) |*m| m.deinit(gpa);
        for (self.diagnostics) |d| gpa.free(d.message);
        gpa.free(self.diagnostics);
    }

    pub fn hasErrors(self: *const ParseResult) bool {
        for (self.diagnostics) |d| {
            if (d.severity == .err) return true;
        }
        return false;
    }
};

const TempLists = struct {
    children: std.ArrayList(StateId) = .empty,
    transitions: std.ArrayList(TransitionId) = .empty,
    entry_actions: std.ArrayList(StringId) = .empty,
    exit_actions: std.ArrayList(StringId) = .empty,

    fn deinit(self: *TempLists, gpa: Allocator) void {
        self.children.deinit(gpa);
        self.transitions.deinit(gpa);
        self.entry_actions.deinit(gpa);
        self.exit_actions.deinit(gpa);
    }
};

const Parser = struct {
    gpa: Allocator,
    lex: Lexer,
    cur: Token,
    interner: ir.InternTable = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    // State SoA builders
    state_names: std.ArrayList(StringId) = .empty,
    state_qualified_names: std.ArrayList(StringId) = .empty,
    state_kinds: std.ArrayList(StateKind) = .empty,
    state_parents: std.ArrayList(?StateId) = .empty,
    state_initial_refs: std.ArrayList(?Ref) = .empty,
    state_docs: std.ArrayList(?StringId) = .empty,
    state_spans: std.ArrayList(Span) = .empty,
    state_is_region: std.ArrayList(bool) = .empty,
    state_temp: std.ArrayList(TempLists) = .empty,

    // Transition SoA builders
    transition_sources: std.ArrayList(StateId) = .empty,
    transition_target_refs: std.ArrayList(?Ref) = .empty,
    transition_events: std.ArrayList(?StringId) = .empty,
    transition_guards: std.ArrayList(?GuardExprId) = .empty,
    transition_actions: std.ArrayList(Range) = .empty,
    transition_docs: std.ArrayList(?StringId) = .empty,
    transition_spans: std.ArrayList(Span) = .empty,

    guards: std.ArrayList(GuardNode) = .empty,
    actions_pool: std.ArrayList(StringId) = .empty,

    fn init(gpa: Allocator, source: []const u8) Parser {
        var lex = Lexer.init(source);
        const first = lex.next();
        return .{
            .gpa = gpa,
            .lex = lex,
            .cur = first,
        };
    }

    fn deinit(self: *Parser) void {
        self.interner.deinit(self.gpa);
        for (self.diagnostics.items) |d| self.gpa.free(d.message);
        self.diagnostics.deinit(self.gpa);

        self.state_names.deinit(self.gpa);
        self.state_qualified_names.deinit(self.gpa);
        self.state_kinds.deinit(self.gpa);
        self.state_parents.deinit(self.gpa);
        self.state_initial_refs.deinit(self.gpa);
        self.state_docs.deinit(self.gpa);
        self.state_spans.deinit(self.gpa);
        self.state_is_region.deinit(self.gpa);
        for (self.state_temp.items) |*t| t.deinit(self.gpa);
        self.state_temp.deinit(self.gpa);

        self.transition_sources.deinit(self.gpa);
        self.transition_target_refs.deinit(self.gpa);
        self.transition_events.deinit(self.gpa);
        self.transition_guards.deinit(self.gpa);
        self.transition_actions.deinit(self.gpa);
        self.transition_docs.deinit(self.gpa);
        self.transition_spans.deinit(self.gpa);

        self.guards.deinit(self.gpa);
        self.actions_pool.deinit(self.gpa);
    }

    fn advance(self: *Parser) Token {
        const prev = self.cur;
        self.cur = self.lex.next();
        return prev;
    }

    fn addError(self: *Parser, span: Span, comptime fmt: []const u8, args: anytype) !void {
        const msg = try std.fmt.allocPrint(self.gpa, fmt, args);
        errdefer self.gpa.free(msg);
        try self.diagnostics.append(self.gpa, .{
            .severity = .err,
            .code = .syntax_error,
            .span = span,
            .message = msg,
        });
    }

    fn expect(self: *Parser, tag: TokenTag) !?Token {
        if (self.cur.tag == tag) {
            return self.advance();
        }
        try self.addError(self.cur.span, "expected {s}, found {s}", .{ tag.description(), self.cur.tag.description() });
        return null;
    }

    fn parseStringValue(self: *Parser, tok: Token) !StringId {
        const raw = self.lex.slice(tok);
        const unescaped = try lexer.unescapeString(self.gpa, raw);
        defer self.gpa.free(unescaped);
        return try self.interner.intern(self.gpa, unescaped);
    }

    fn addState(
        self: *Parser,
        name: StringId,
        qual_name: StringId,
        kind: StateKind,
        parent: ?StateId,
        doc: ?StringId,
        span: Span,
        is_region: bool,
    ) !StateId {
        const id: StateId = @intCast(self.state_names.items.len);
        try self.state_names.append(self.gpa, name);
        try self.state_qualified_names.append(self.gpa, qual_name);
        try self.state_kinds.append(self.gpa, kind);
        try self.state_parents.append(self.gpa, parent);
        try self.state_initial_refs.append(self.gpa, null);
        try self.state_docs.append(self.gpa, doc);
        try self.state_spans.append(self.gpa, span);
        try self.state_is_region.append(self.gpa, is_region);
        try self.state_temp.append(self.gpa, .{});
        if (parent) |p| {
            try self.state_temp.items[p].children.append(self.gpa, id);
        }
        return id;
    }

    fn makeQualifiedName(self: *Parser, parent: ?StateId, name_str: []const u8) !StringId {
        if (parent) |p| {
            // Root state (0) does not prefix child qualified paths so top-level states are e.g. `Draft`, `Processing.Payment`.
            if (p != 0) {
                const parent_q = self.interner.get(self.state_qualified_names.items[p]);
                const full = try std.fmt.allocPrint(self.gpa, "{s}.{s}", .{ parent_q, name_str });
                defer self.gpa.free(full);
                return try self.interner.intern(self.gpa, full);
            }
        }
        return try self.interner.intern(self.gpa, name_str);
    }

    fn parseMachine(self: *Parser) !?Machine {
        const kw = (try self.expect(.kw_machine)) orelse return null;
        const name_tok = (try self.expect(.ident)) orelse return null;
        const machine_name_str = self.lex.slice(name_tok);
        const machine_name_id = try self.interner.intern(self.gpa, machine_name_str);

        var doc_id: ?StringId = null;
        if (self.cur.tag == .string) {
            doc_id = try self.parseStringValue(self.advance());
        }

        _ = (try self.expect(.lbrace)) orelse return null;

        const root_id = try self.addState(
            machine_name_id,
            machine_name_id,
            .compound,
            null,
            doc_id,
            .{ .start = kw.span.start, .end = name_tok.span.end },
            false,
        );

        try self.parseStateBody(root_id, false, false);

        if (self.cur.tag != .eof) {
            try self.addError(self.cur.span, "unexpected trailing token {s}", .{self.cur.tag.description()});
        }

        if (self.diagnostics.items.len > 0) {
            return null;
        }

        return try self.buildMachine(machine_name_id);
    }

    fn parseStateBody(self: *Parser, state_id: StateId, is_parallel: bool, is_final: bool) anyerror!void {
        while (self.cur.tag != .rbrace and self.cur.tag != .eof) {
            switch (self.cur.tag) {
                .kw_initial => {
                    const tok = self.advance();
                    if (is_parallel) {
                        try self.addError(tok.span, "'initial' is not allowed directly inside a parallel state", .{});
                        self.skipLineOrRecover();
                        continue;
                    }
                    if (is_final) {
                        try self.addError(tok.span, "'initial' is not allowed inside a final state", .{});
                        self.skipLineOrRecover();
                        continue;
                    }
                    const ref = (try self.parseQualifiedRef()) orelse {
                        self.skipLineOrRecover();
                        continue;
                    };
                    if (self.state_initial_refs.items[state_id] != null) {
                        const msg = try std.fmt.allocPrint(self.gpa, "duplicate 'initial' declaration in state '{s}'", .{
                            self.interner.get(self.state_names.items[state_id]),
                        });
                        errdefer self.gpa.free(msg);
                        try self.diagnostics.append(self.gpa, .{
                            .severity = .err,
                            .code = .duplicate_initial,
                            .span = .{ .start = tok.span.start, .end = ref.span.end },
                            .message = msg,
                        });
                    } else {
                        self.state_initial_refs.items[state_id] = ref;
                    }
                },
                .kw_state => {
                    if (is_parallel) {
                        try self.addError(self.cur.span, "parallel state children must be declared with 'region', not 'state'", .{});
                    }
                    try self.parseChildState(state_id, false, false);
                },
                .kw_final => {
                    if (is_parallel) {
                        try self.addError(self.cur.span, "parallel state cannot directly contain a 'final state'", .{});
                    }
                    const fin_tok = self.advance();
                    _ = (try self.expect(.kw_state)) orelse {
                        self.skipLineOrRecover();
                        continue;
                    };
                    try self.parseChildStateAfterKeyword(state_id, fin_tok.span.start, false, true);
                },
                .kw_parallel => {
                    if (is_parallel) {
                        try self.addError(self.cur.span, "parallel state children must be declared with 'region'", .{});
                    }
                    try self.parseParallelState(state_id);
                },
                .kw_region => {
                    if (!is_parallel) {
                        try self.addError(self.cur.span, "'region' is only allowed inside a 'parallel' state", .{});
                    }
                    try self.parseChildState(state_id, true, false);
                },
                .kw_entry => {
                    _ = self.advance();
                    if (try self.expect(.slash) == null) {
                        self.skipLineOrRecover();
                        continue;
                    }
                    try self.parseActionList(&self.state_temp.items[state_id].entry_actions);
                },
                .kw_exit => {
                    _ = self.advance();
                    if (try self.expect(.slash) == null) {
                        self.skipLineOrRecover();
                        continue;
                    }
                    try self.parseActionList(&self.state_temp.items[state_id].exit_actions);
                },
                .kw_on => {
                    try self.parseTransition(state_id, false);
                },
                .kw_always => {
                    try self.parseTransition(state_id, true);
                },
                .invalid => {
                    const bad = self.advance();
                    try self.addError(bad.span, "invalid token '{s}'", .{self.lex.slice(bad)});
                },
                else => {
                    const bad = self.advance();
                    try self.addError(bad.span, "unexpected {s} in state body", .{bad.tag.description()});
                },
            }
        }
        _ = try self.expect(.rbrace);
    }

    fn parseChildState(self: *Parser, parent: StateId, is_region: bool, is_final: bool) anyerror!void {
        const kw = self.advance();
        try self.parseChildStateAfterKeyword(parent, kw.span.start, is_region, is_final);
    }

    fn parseChildStateAfterKeyword(
        self: *Parser,
        parent: StateId,
        start_offset: u32,
        is_region: bool,
        is_final: bool,
    ) anyerror!void {
        const name_tok = (try self.expect(.ident)) orelse {
            self.skipLineOrRecover();
            return;
        };
        const name_str = self.lex.slice(name_tok);
        const name_id = try self.interner.intern(self.gpa, name_str);
        const qual_id = try self.makeQualifiedName(parent, name_str);

        var doc_id: ?StringId = null;
        var end_offset = name_tok.span.end;
        if (self.cur.tag == .string) {
            const doc_tok = self.advance();
            end_offset = doc_tok.span.end;
            doc_id = try self.parseStringValue(doc_tok);
        }

        const initial_kind: StateKind = if (is_final) .final else if (is_region) .compound else .atomic;
        const sid = try self.addState(
            name_id,
            qual_id,
            initial_kind,
            parent,
            doc_id,
            .{ .start = start_offset, .end = end_offset },
            is_region,
        );

        if (self.cur.tag == .lbrace) {
            _ = self.advance();
            try self.parseStateBody(sid, false, is_final);
            // Upgrade atomic -> compound when child states or an initial marker were declared.
            if (!is_final) {
                if (self.state_temp.items[sid].children.items.len > 0 or self.state_initial_refs.items[sid] != null) {
                    self.state_kinds.items[sid] = .compound;
                }
            }
        }
    }

    fn parseParallelState(self: *Parser, parent: StateId) anyerror!void {
        const kw = self.advance();
        const name_tok = (try self.expect(.ident)) orelse {
            self.skipLineOrRecover();
            return;
        };
        const name_str = self.lex.slice(name_tok);
        const name_id = try self.interner.intern(self.gpa, name_str);
        const qual_id = try self.makeQualifiedName(parent, name_str);

        var doc_id: ?StringId = null;
        var end_offset = name_tok.span.end;
        if (self.cur.tag == .string) {
            const doc_tok = self.advance();
            end_offset = doc_tok.span.end;
            doc_id = try self.parseStringValue(doc_tok);
        }

        const sid = try self.addState(
            name_id,
            qual_id,
            .parallel,
            parent,
            doc_id,
            .{ .start = kw.span.start, .end = end_offset },
            false,
        );

        _ = (try self.expect(.lbrace)) orelse return;
        try self.parseStateBody(sid, true, false);
    }

    fn parseTransition(self: *Parser, source_state: StateId, is_always: bool) !void {
        const kw = self.advance();
        var end_offset = kw.span.end;

        var event_id: ?StringId = null;
        if (!is_always) {
            const ev_tok = (try self.expect(.ident)) orelse {
                self.skipLineOrRecover();
                return;
            };
            end_offset = ev_tok.span.end;
            event_id = try self.interner.intern(self.gpa, self.lex.slice(ev_tok));
        }

        var guard_id: ?GuardExprId = null;
        if (self.cur.tag == .lbracket) {
            _ = self.advance();
            guard_id = try self.parseGuardExpr();
            if (try self.expect(.rbracket)) |rb| {
                end_offset = rb.span.end;
            }
        }

        var target_ref: ?Ref = null;
        if (self.cur.tag == .arrow) {
            _ = self.advance();
            target_ref = try self.parseQualifiedRef();
            if (target_ref) |tr| {
                end_offset = tr.span.end;
            }
        } else if (is_always) {
            try self.addError(self.cur.span, "'always' transition requires '-> <Target>'", .{});
        }

        const actions_start: u32 = @intCast(self.actions_pool.items.len);
        var has_actions = false;
        if (self.cur.tag == .slash) {
            has_actions = true;
            _ = self.advance();
            try self.parseActionList(&self.actions_pool);
        }
        const actions_len: u32 = @intCast(self.actions_pool.items.len - actions_start);

        if (!is_always and target_ref == null and !has_actions) {
            try self.addError(self.cur.span, "transition must specify '-> <Target>' or '/ <actions>'", .{});
        }

        var doc_id: ?StringId = null;
        if (self.cur.tag == .string) {
            const doc_tok = self.advance();
            end_offset = doc_tok.span.end;
            doc_id = try self.parseStringValue(doc_tok);
        }

        const tid: TransitionId = @intCast(self.transition_sources.items.len);
        try self.transition_sources.append(self.gpa, source_state);
        try self.transition_target_refs.append(self.gpa, target_ref);
        try self.transition_events.append(self.gpa, event_id);
        try self.transition_guards.append(self.gpa, guard_id);
        try self.transition_actions.append(self.gpa, .{ .start = actions_start, .len = actions_len });
        try self.transition_docs.append(self.gpa, doc_id);
        try self.transition_spans.append(self.gpa, .{ .start = kw.span.start, .end = end_offset });

        try self.state_temp.items[source_state].transitions.append(self.gpa, tid);
    }

    fn parseActionList(self: *Parser, target_list: *std.ArrayList(StringId)) !void {
        const first = (try self.expect(.ident)) orelse return;
        try target_list.append(self.gpa, try self.interner.intern(self.gpa, self.lex.slice(first)));
        while (self.cur.tag == .comma) {
            _ = self.advance();
            const next_tok = (try self.expect(.ident)) orelse return;
            try target_list.append(self.gpa, try self.interner.intern(self.gpa, self.lex.slice(next_tok)));
        }
    }

    fn parseQualifiedRef(self: *Parser) !?Ref {
        const first = (try self.expect(.ident)) orelse return null;
        const start = first.span.start;
        var end = first.span.end;

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.gpa);
        try buf.appendSlice(self.gpa, self.lex.slice(first));

        while (self.cur.tag == .dot) {
            _ = self.advance();
            const seg = (try self.expect(.ident)) orelse return null;
            end = seg.span.end;
            try buf.append(self.gpa, '.');
            try buf.appendSlice(self.gpa, self.lex.slice(seg));
        }

        const id = try self.interner.intern(self.gpa, buf.items);
        return .{ .text = id, .span = .{ .start = start, .end = end } };
    }

    fn parseGuardExpr(self: *Parser) anyerror!?GuardExprId {
        var lhs = (try self.parseGuardUnary()) orelse return null;
        while (self.cur.tag == .amp_amp) {
            _ = self.advance();
            const rhs = (try self.parseGuardUnary()) orelse return null;
            const id: GuardExprId = @intCast(self.guards.items.len);
            try self.guards.append(self.gpa, .{ .and_op = .{ .lhs = lhs, .rhs = rhs } });
            lhs = id;
        }
        return lhs;
    }

    fn parseGuardUnary(self: *Parser) anyerror!?GuardExprId {
        if (self.cur.tag == .bang) {
            _ = self.advance();
            const inner = (try self.parseGuardUnary()) orelse return null;
            const id: GuardExprId = @intCast(self.guards.items.len);
            try self.guards.append(self.gpa, .{ .not = inner });
            return id;
        }
        return self.parseGuardPrimary();
    }

    fn parseGuardPrimary(self: *Parser) anyerror!?GuardExprId {
        if (self.cur.tag == .kw_in) {
            _ = self.advance();
            _ = (try self.expect(.lparen)) orelse return null;
            const ref = (try self.parseQualifiedRef()) orelse return null;
            _ = (try self.expect(.rparen)) orelse return null;
            const id: GuardExprId = @intCast(self.guards.items.len);
            try self.guards.append(self.gpa, .{ .in_state = .{ .ref = ref, .resolved = null } });
            return id;
        }
        if (self.cur.tag == .lparen) {
            _ = self.advance();
            const inner = (try self.parseGuardExpr()) orelse return null;
            _ = (try self.expect(.rparen)) orelse return null;
            return inner;
        }
        if (self.cur.tag == .ident) {
            const tok = self.advance();
            const name_id = try self.interner.intern(self.gpa, self.lex.slice(tok));
            const id: GuardExprId = @intCast(self.guards.items.len);
            try self.guards.append(self.gpa, .{ .opaque_name = .{ .name = name_id, .span = tok.span } });
            return id;
        }
        try self.addError(self.cur.span, "expected guard expression, found {s}", .{self.cur.tag.description()});
        return null;
    }

    fn skipLineOrRecover(self: *Parser) void {
        while (self.cur.tag != .eof and self.cur.tag != .rbrace) {
            switch (self.cur.tag) {
                .kw_initial, .kw_state, .kw_final, .kw_parallel, .kw_region, .kw_entry, .kw_exit, .kw_on, .kw_always => return,
                else => _ = self.advance(),
            }
        }
    }

    fn buildMachine(self: *Parser, machine_name: StringId) !Machine {
        const state_count = self.state_names.items.len;
        const trans_count = self.transition_sources.items.len;

        const state_initials = try self.gpa.alloc(?StateId, state_count);
        errdefer self.gpa.free(state_initials);
        @memset(state_initials, null);

        const transition_targets = try self.gpa.alloc(?StateId, trans_count);
        errdefer self.gpa.free(transition_targets);
        @memset(transition_targets, null);

        var state_children = try self.gpa.alloc(Range, state_count);
        errdefer self.gpa.free(state_children);
        var state_transitions = try self.gpa.alloc(Range, state_count);
        errdefer self.gpa.free(state_transitions);
        var state_entry_actions = try self.gpa.alloc(Range, state_count);
        errdefer self.gpa.free(state_entry_actions);
        var state_exit_actions = try self.gpa.alloc(Range, state_count);
        errdefer self.gpa.free(state_exit_actions);

        var children_pool: std.ArrayList(StateId) = .empty;
        errdefer children_pool.deinit(self.gpa);
        var state_transitions_pool: std.ArrayList(TransitionId) = .empty;
        errdefer state_transitions_pool.deinit(self.gpa);

        for (0..state_count) |i| {
            const temp = &self.state_temp.items[i];

            const c_start: u32 = @intCast(children_pool.items.len);
            try children_pool.appendSlice(self.gpa, temp.children.items);
            state_children[i] = .{ .start = c_start, .len = @intCast(temp.children.items.len) };

            const t_start: u32 = @intCast(state_transitions_pool.items.len);
            try state_transitions_pool.appendSlice(self.gpa, temp.transitions.items);
            state_transitions[i] = .{ .start = t_start, .len = @intCast(temp.transitions.items.len) };

            const en_start: u32 = @intCast(self.actions_pool.items.len);
            try self.actions_pool.appendSlice(self.gpa, temp.entry_actions.items);
            state_entry_actions[i] = .{ .start = en_start, .len = @intCast(temp.entry_actions.items.len) };

            const ex_start: u32 = @intCast(self.actions_pool.items.len);
            try self.actions_pool.appendSlice(self.gpa, temp.exit_actions.items);
            state_exit_actions[i] = .{ .start = ex_start, .len = @intCast(temp.exit_actions.items.len) };
        }

        const strings = try self.interner.toOwnedPool(self.gpa);

        return .{
            .machine_name = machine_name,
            .strings = strings,
            .state_names = try self.state_names.toOwnedSlice(self.gpa),
            .state_qualified_names = try self.state_qualified_names.toOwnedSlice(self.gpa),
            .state_kinds = try self.state_kinds.toOwnedSlice(self.gpa),
            .state_parents = try self.state_parents.toOwnedSlice(self.gpa),
            .state_initials = state_initials,
            .state_initial_refs = try self.state_initial_refs.toOwnedSlice(self.gpa),
            .state_children = state_children,
            .state_transitions = state_transitions,
            .state_entry_actions = state_entry_actions,
            .state_exit_actions = state_exit_actions,
            .state_docs = try self.state_docs.toOwnedSlice(self.gpa),
            .state_spans = try self.state_spans.toOwnedSlice(self.gpa),
            .state_is_region = try self.state_is_region.toOwnedSlice(self.gpa),
            .transition_sources = try self.transition_sources.toOwnedSlice(self.gpa),
            .transition_targets = transition_targets,
            .transition_target_refs = try self.transition_target_refs.toOwnedSlice(self.gpa),
            .transition_events = try self.transition_events.toOwnedSlice(self.gpa),
            .transition_guards = try self.transition_guards.toOwnedSlice(self.gpa),
            .transition_actions = try self.transition_actions.toOwnedSlice(self.gpa),
            .transition_docs = try self.transition_docs.toOwnedSlice(self.gpa),
            .transition_spans = try self.transition_spans.toOwnedSlice(self.gpa),
            .guards = try self.guards.toOwnedSlice(self.gpa),
            .children_pool = try children_pool.toOwnedSlice(self.gpa),
            .state_transitions_pool = try state_transitions_pool.toOwnedSlice(self.gpa),
            .actions_pool = try self.actions_pool.toOwnedSlice(self.gpa),
        };
    }
};

pub fn parse(gpa: Allocator, source: []const u8) !ParseResult {
    var p = Parser.init(gpa, source);
    defer p.deinit();

    const maybe_machine = try p.parseMachine();
    const diags = try p.diagnostics.toOwnedSlice(gpa);
    return .{
        .machine = maybe_machine,
        .diagnostics = diags,
    };
}

test "parser parses OrderCheckout example cleanly" {
    const gpa = std.testing.allocator;
    const src =
        \\machine OrderCheckout {
        \\  initial Draft
        \\
        \\  state Draft "Order is being assembled" {
        \\    on Submit [has_items] -> Processing / reserve_cart
        \\    on Cancel -> Cancelled
        \\  }
        \\
        \\  parallel Processing {
        \\    entry / start_timeout
        \\    exit / clear_timeout
        \\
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
        \\
        \\    region Inventory {
        \\      initial Checking
        \\      state Checking {
        \\        on StockReserved -> Reserved
        \\        on OutOfStock -> Unavailable
        \\      }
        \\      final state Reserved
        \\      state Unavailable
        \\    }
        \\
        \\    always [in(Payment.Paid) && in(Inventory.Reserved)] -> Completed / emit_receipt
        \\    on Cancel [!in(Payment.Paid)] -> Cancelled / release_stock
        \\  }
        \\
        \\  final state Completed
        \\  final state Cancelled
        \\}
    ;

    var res = try parse(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    const m = &(res.machine.?);
    try std.testing.expectEqualStrings("OrderCheckout", m.getString(m.machine_name));
    try std.testing.expectEqual(@as(u32, 13), m.stateCount());
    try std.testing.expectEqual(@as(u32, 9), m.transitionCount());
}

test "parser supports internal transitions, multi-actions, and parenthesized guards" {
    const gpa = std.testing.allocator;
    const src =
        \\machine Conn {
        \\  initial Idle
        \\  state Idle {
        \\    on Ping [!(dead && closed)] / send_pong, inc_metric "Keepalive"
        \\  }
        \\}
    ;

    var res = try parse(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.diagnostics.len);
    const m = &(res.machine.?);
    try std.testing.expectEqual(@as(u32, 1), m.transitionCount());
    try std.testing.expectEqual(@as(?ir.Ref, null), m.transition_target_refs[0]);
    try std.testing.expectEqual(@as(usize, 2), m.transitionActions(0).len);
    try std.testing.expectEqualStrings("Keepalive", m.getString(m.transition_docs[0].?));
    const g_str = try m.formatGuardAlloc(gpa, m.transition_guards[0].?);
    defer gpa.free(g_str);
    try std.testing.expectEqualStrings("!(dead && closed)", g_str);
}

test "parser reports syntax errors with accurate line and column spans" {
    const gpa = std.testing.allocator;
    const src =
        \\machine Broken {
        \\  initial A
        \\  state A {
        \\    on Go ->
        \\  }
        \\}
    ;
    var res = try parse(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expect(res.machine == null);
    try std.testing.expect(res.diagnostics.len >= 1);
    const lc = ir.lineCol(src, res.diagnostics[0].span.start);
    try std.testing.expectEqual(@as(u32, 5), lc.line);
}
