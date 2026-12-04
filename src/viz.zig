const std = @import("std");
const Io = std.Io;
const ir = @import("ir.zig");

pub const VizFormat = enum {
    mermaid,
    d2,

    pub fn parse(s: []const u8) ?VizFormat {
        if (std.mem.eql(u8, s, "mermaid")) return .mermaid;
        if (std.mem.eql(u8, s, "d2")) return .d2;
        return null;
    }
};

pub const Direction = enum {
    td,
    lr,

    pub fn parse(s: []const u8) ?Direction {
        if (std.mem.eql(u8, s, "td")) return .td;
        if (std.mem.eql(u8, s, "lr")) return .lr;
        return null;
    }
};

pub const Layout = enum {
    dagre,
    elk,
    elk_layered,
    elk_stress,
    elk_force,
    elk_mrtree,
    elk_radial,

    const entries = [_]struct { value: Layout, name: []const u8 }{
        .{ .value = .dagre, .name = "dagre" },
        .{ .value = .elk, .name = "elk" },
        .{ .value = .elk_layered, .name = "elk.layered" },
        .{ .value = .elk_stress, .name = "elk.stress" },
        .{ .value = .elk_force, .name = "elk.force" },
        .{ .value = .elk_mrtree, .name = "elk.mrtree" },
        .{ .value = .elk_radial, .name = "elk.radial" },
    };

    pub fn parse(s: []const u8) ?Layout {
        for (entries) |entry| {
            if (std.mem.eql(u8, s, entry.name)) return entry.value;
        }
        return null;
    }

    pub fn label(self: Layout) []const u8 {
        for (entries) |entry| {
            if (entry.value == self) return entry.name;
        }
        unreachable;
    }
};

pub const Options = struct {
    format: VizFormat = .mermaid,
    direction: Direction = .td,
    layout: Layout = .dagre,
    compact: bool = false,
    include_docs: bool = false,
};

pub fn render(machine: *const ir.Machine, opts: Options, w: *Io.Writer) Io.Writer.Error!void {
    switch (opts.format) {
        .mermaid => try renderMermaid(machine, opts, w),
        .d2 => try renderD2(machine, opts, w),
    }
}

fn stateDepth(machine: *const ir.Machine, sid: ir.StateId) u32 {
    var d: u32 = 0;
    var cur = machine.state_parents[sid];
    while (cur) |p| {
        d += 1;
        cur = machine.state_parents[p];
    }
    return d;
}

fn lca(machine: *const ir.Machine, a_in: ir.StateId, b_in: ir.StateId) ir.StateId {
    var a = a_in;
    var b = b_in;
    var da = stateDepth(machine, a);
    var db = stateDepth(machine, b);

    while (da > db) : (da -= 1) {
        a = machine.state_parents[a].?;
    }
    while (db > da) : (db -= 1) {
        b = machine.state_parents[b].?;
    }
    while (a != b) {
        a = machine.state_parents[a].?;
        b = machine.state_parents[b].?;
    }
    return a;
}

fn transitionScope(machine: *const ir.Machine, src: ir.StateId, dst: ir.StateId) ir.StateId {
    if (src == dst) {
        return machine.state_parents[src] orelse 0;
    }
    const anc = lca(machine, src, dst);
    if (anc == src or anc == dst) {
        return machine.state_parents[anc] orelse 0;
    }
    return anc;
}

fn mermaidTransitionScope(machine: *const ir.Machine, src: ir.StateId, dst: ir.StateId) ir.StateId {
    var scope = transitionScope(machine, src, dst);
    // Mermaid parallel blocks only allow `--`-separated region blocks inside `{ ... }`.
    while (scope != 0 and machine.state_kinds[scope] == .parallel) {
        scope = machine.state_parents[scope] orelse 0;
    }
    return scope;
}

fn writeIndent(w: *Io.Writer, depth: usize) Io.Writer.Error!void {
    for (0..depth) |_| {
        try w.writeAll("  ");
    }
}

fn writeMermaidId(w: *Io.Writer, machine: *const ir.Machine, sid: ir.StateId) Io.Writer.Error!void {
    const qname = machine.stateQualifiedName(sid);
    for (qname) |c| {
        try w.writeByte(if (c == '.') '_' else c);
    }
}

fn writeMermaidSanitized(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| {
        switch (c) {
            '"' => try w.writeByte('\''),
            '\n', '\r' => try w.writeByte(' '),
            else => try w.writeByte(c),
        }
    }
}

fn writeActionList(w: *Io.Writer, machine: *const ir.Machine, actions: []const ir.StringId) Io.Writer.Error!void {
    for (actions, 0..) |act_id, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(machine.getString(act_id));
    }
}

const LabelStyle = enum { mermaid, d2 };

fn writeLabelText(w: *Io.Writer, text: []const u8, style: LabelStyle) Io.Writer.Error!void {
    switch (style) {
        .mermaid => try writeMermaidSanitized(w, text),
        .d2 => try writeD2Escaped(w, text),
    }
}

fn writeTransitionLabel(
    w: *Io.Writer,
    machine: *const ir.Machine,
    tid: ir.TransitionId,
    opts: Options,
    is_internal: bool,
    style: LabelStyle,
) Io.Writer.Error!void {
    if (machine.transition_events[tid]) |ev| {
        if (is_internal) try w.writeAll("on ");
        try writeLabelText(w, machine.getString(ev), style);
    } else {
        try w.writeAll("always");
    }

    if (machine.transition_guards[tid]) |gid| {
        try w.writeAll(" [");
        try machine.formatGuard(gid, w);
        try w.writeByte(']');
    }

    if (!opts.compact) {
        const actions = machine.transitionActions(tid);
        if (actions.len > 0) {
            try w.writeAll(" / ");
            for (actions, 0..) |act_id, i| {
                if (i > 0) try w.writeAll(", ");
                try writeLabelText(w, machine.getString(act_id), style);
            }
        }
    }

    if (opts.include_docs) {
        if (machine.transition_docs[tid]) |doc_id| {
            try w.writeAll(" - ");
            try writeLabelText(w, machine.getString(doc_id), style);
        }
    }
}

fn renderMermaid(machine: *const ir.Machine, opts: Options, w: *Io.Writer) Io.Writer.Error!void {
    if (opts.layout != .dagre) {
        try w.print("---\nconfig:\n  layout: {s}\n---\n", .{opts.layout.label()});
    }
    if (opts.include_docs) {
        if (machine.state_docs[0]) |doc_id| {
            try w.print("%% {s}: ", .{machine.getString(machine.machine_name)});
            try writeMermaidSanitized(w, machine.getString(doc_id));
            try w.writeByte('\n');
        }
    }
    try w.writeAll("stateDiagram-v2\n");
    try writeIndent(w, 1);
    try w.print("direction {s}\n", .{switch (opts.direction) {
        .td => "TB",
        .lr => "LR",
    }});

    try emitMermaidContainer(machine, 0, 1, opts, w);
}

fn writeMermaidGroupLabel(
    w: *Io.Writer,
    machine: *const ir.Machine,
    sid: ir.StateId,
    opts: Options,
) Io.Writer.Error!void {
    try writeMermaidSanitized(w, machine.stateName(sid));

    if (opts.include_docs) {
        if (machine.state_docs[sid]) |doc_id| {
            try w.writeAll("<br/>");
            try writeMermaidSanitized(w, machine.getString(doc_id));
        }
    }

    if (opts.compact) return;

    const entry_acts = machine.stateEntryActions(sid);
    if (entry_acts.len > 0) {
        try w.writeAll("<br/>entry / ");
        try writeActionList(w, machine, entry_acts);
    }

    const exit_acts = machine.stateExitActions(sid);
    if (exit_acts.len > 0) {
        try w.writeAll("<br/>exit / ");
        try writeActionList(w, machine, exit_acts);
    }

    for (machine.stateTransitions(sid)) |tid| {
        if (machine.transition_targets[tid] != null) continue;
        try w.writeAll("<br/>");
        try writeTransitionLabel(w, machine, tid, opts, true, .mermaid);
    }
}

fn emitMermaidStateBodyLines(
    machine: *const ir.Machine,
    sid: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    if (opts.include_docs) {
        if (machine.state_docs[sid]) |doc_id| {
            try writeIndent(w, indent);
            try writeMermaidId(w, machine, sid);
            try w.writeAll(" : ");
            try writeMermaidSanitized(w, machine.getString(doc_id));
            try w.writeByte('\n');
        }
    }

    if (opts.compact) return;

    const entry_acts = machine.stateEntryActions(sid);
    if (entry_acts.len > 0) {
        try writeIndent(w, indent);
        try writeMermaidId(w, machine, sid);
        try w.writeAll(" : entry / ");
        try writeActionList(w, machine, entry_acts);
        try w.writeByte('\n');
    }

    const exit_acts = machine.stateExitActions(sid);
    if (exit_acts.len > 0) {
        try writeIndent(w, indent);
        try writeMermaidId(w, machine, sid);
        try w.writeAll(" : exit / ");
        try writeActionList(w, machine, exit_acts);
        try w.writeByte('\n');
    }

    for (machine.stateTransitions(sid)) |tid| {
        if (machine.transition_targets[tid] != null) continue;
        try writeIndent(w, indent);
        try writeMermaidId(w, machine, sid);
        try w.writeAll(" : ");
        try writeTransitionLabel(w, machine, tid, opts, true, .mermaid);
        try w.writeByte('\n');
    }
}

fn emitMermaidScopedTransitions(
    machine: *const ir.Machine,
    scope: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const tcount = machine.transitionCount();
    for (0..tcount) |idx| {
        const tid: ir.TransitionId = @intCast(idx);
        const dst = machine.transition_targets[tid] orelse continue;
        const src = machine.transition_sources[tid];
        if (mermaidTransitionScope(machine, src, dst) != scope) continue;

        try writeIndent(w, indent);
        try writeMermaidId(w, machine, src);
        try w.writeAll(" --> ");
        try writeMermaidId(w, machine, dst);
        try w.writeAll(" : ");
        try writeTransitionLabel(w, machine, tid, opts, false, .mermaid);
        try w.writeByte('\n');
    }
}

fn emitMermaidContainer(
    machine: *const ir.Machine,
    container_id: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    if (machine.state_initials[container_id]) |init_id| {
        try writeIndent(w, indent);
        try w.writeAll("[*] --> ");
        try writeMermaidId(w, machine, init_id);
        try w.writeByte('\n');
    }

    for (machine.stateChildren(container_id)) |child| {
        try emitMermaidState(machine, child, indent, opts, w);
    }

    try emitMermaidScopedTransitions(machine, container_id, indent, opts, w);
}

fn emitMermaidState(
    machine: *const ir.Machine,
    sid: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const kind = machine.state_kinds[sid];

    switch (kind) {
        .parallel => {
            try writeIndent(w, indent);
            try w.writeAll("state \"");
            try writeMermaidGroupLabel(w, machine, sid, opts);
            try w.writeAll("\" as ");
            try writeMermaidId(w, machine, sid);
            try w.writeAll(" {\n");

            const children = machine.stateChildren(sid);
            for (children, 0..) |region, i| {
                if (i > 0) {
                    try writeIndent(w, indent + 1);
                    try w.writeAll("--\n");
                }
                try emitMermaidState(machine, region, indent + 1, opts, w);
            }

            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
        .compound => {
            try writeIndent(w, indent);
            try w.writeAll("state \"");
            try writeMermaidGroupLabel(w, machine, sid, opts);
            try w.writeAll("\" as ");
            try writeMermaidId(w, machine, sid);
            try w.writeAll(" {\n");

            try emitMermaidContainer(machine, sid, indent + 1, opts, w);

            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
        .atomic, .final => {
            const name = machine.stateName(sid);
            try writeIndent(w, indent);
            try w.writeAll("state \"");
            try writeMermaidSanitized(w, name);
            try w.writeAll("\" as ");
            try writeMermaidId(w, machine, sid);
            try w.writeByte('\n');

            try emitMermaidStateBodyLines(machine, sid, indent, opts, w);

            if (kind == .final) {
                try writeIndent(w, indent);
                try writeMermaidId(w, machine, sid);
                try w.writeAll(" --> [*]\n");
            }
        },
    }
}

fn isD2Keyword(name: []const u8) bool {
    const keywords = [_][]const u8{
        "direction",
        "style",
        "shape",
        "label",
        "near",
        "tooltip",
        "link",
        "icon",
        "width",
        "height",
        "class",
        "classes",
        "vars",
        "layers",
        "scenarios",
        "steps",
        "constraint",
        "grid-rows",
        "grid-columns",
        "grid-gap",
        "vertical-gap",
        "horizontal-gap",
        "sql_table",
        "sequence_diagram",
    };
    for (keywords) |kw| {
        if (std.mem.eql(u8, name, kw)) return true;
    }
    return false;
}

fn writeD2Key(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    if (isD2Keyword(name)) {
        try w.print("\"{s}\"", .{name});
    } else {
        try w.writeAll(name);
    }
}

fn writeD2QualifiedPath(w: *Io.Writer, machine: *const ir.Machine, sid: ir.StateId) Io.Writer.Error!void {
    const qname = machine.stateQualifiedName(sid);
    var it = std.mem.splitScalar(u8, qname, '.');
    var first = true;
    while (it.next()) |seg| {
        if (!first) try w.writeByte('.');
        first = false;
        try writeD2Key(w, seg);
    }
}

fn writeD2Escaped(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| {
        switch (c) {
            '\\' => try w.writeAll("\\\\"),
            '"' => try w.writeAll("\\\""),
            '\n' => try w.writeAll("\\n"),
            '\r' => {},
            '$' => try w.writeAll("\\$"),
            else => try w.writeByte(c),
        }
    }
}

fn writeD2StateLabel(w: *Io.Writer, machine: *const ir.Machine, sid: ir.StateId, opts: Options) Io.Writer.Error!void {
    try w.writeByte('"');
    try writeD2Escaped(w, machine.stateName(sid));

    if (opts.include_docs) {
        if (machine.state_docs[sid]) |doc_id| {
            try w.writeAll("\\n");
            try writeD2Escaped(w, machine.getString(doc_id));
        }
    }

    if (!opts.compact) {
        const entry_acts = machine.stateEntryActions(sid);
        if (entry_acts.len > 0) {
            try w.writeAll("\\nentry / ");
            for (entry_acts, 0..) |act_id, i| {
                if (i > 0) try w.writeAll(", ");
                try writeD2Escaped(w, machine.getString(act_id));
            }
        }

        const exit_acts = machine.stateExitActions(sid);
        if (exit_acts.len > 0) {
            try w.writeAll("\\nexit / ");
            for (exit_acts, 0..) |act_id, i| {
                if (i > 0) try w.writeAll(", ");
                try writeD2Escaped(w, machine.getString(act_id));
            }
        }

        for (machine.stateTransitions(sid)) |tid| {
            if (machine.transition_targets[tid] != null) continue;
            try w.writeAll("\\n");
            try writeTransitionLabel(w, machine, tid, opts, true, .d2);
        }
    }

    try w.writeByte('"');
}

fn writeD2RelativePath(
    w: *Io.Writer,
    machine: *const ir.Machine,
    container_id: ir.StateId,
    target_id: ir.StateId,
) Io.Writer.Error!void {
    if (container_id == 0) {
        try writeD2QualifiedPath(w, machine, target_id);
        return;
    }
    const container_q = machine.stateQualifiedName(container_id);
    const target_q = machine.stateQualifiedName(target_id);
    const rel = if (target_q.len > container_q.len + 1 and
        std.mem.startsWith(u8, target_q, container_q) and
        target_q[container_q.len] == '.')
        target_q[container_q.len + 1 ..]
    else
        machine.stateName(target_id);

    var it = std.mem.splitScalar(u8, rel, '.');
    var first = true;
    while (it.next()) |seg| {
        if (!first) try w.writeByte('.');
        first = false;
        try writeD2Key(w, seg);
    }
}

fn renderD2(machine: *const ir.Machine, opts: Options, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("# {s}\n", .{machine.getString(machine.machine_name)});
    if (opts.include_docs) {
        if (machine.state_docs[0]) |doc_id| {
            try w.writeAll("# ");
            for (machine.getString(doc_id)) |c| {
                try w.writeByte(if (c == '\n' or c == '\r') ' ' else c);
            }
            try w.writeByte('\n');
        }
    }
    try w.print("direction: {s}\n\n", .{switch (opts.direction) {
        .td => "down",
        .lr => "right",
    }});

    try emitD2Container(machine, 0, 0, opts, w);

    const tcount = machine.transitionCount();
    var wrote_edge = false;
    for (0..tcount) |idx| {
        const tid: ir.TransitionId = @intCast(idx);
        const dst = machine.transition_targets[tid] orelse continue;
        const src = machine.transition_sources[tid];
        if (!wrote_edge) {
            try w.writeByte('\n');
            wrote_edge = true;
        }
        try writeD2QualifiedPath(w, machine, src);
        try w.writeAll(" -> ");
        try writeD2QualifiedPath(w, machine, dst);
        try w.writeAll(": \"");
        try writeTransitionLabel(w, machine, tid, opts, false, .d2);
        try w.writeAll("\"\n");
    }
}

fn emitD2Container(
    machine: *const ir.Machine,
    container_id: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    if (machine.state_initials[container_id]) |init_id| {
        try writeIndent(w, indent);
        try w.writeAll("__init: \"\" { shape: circle; width: 14; height: 14; style.fill: \"#333333\" }\n");
        try writeIndent(w, indent);
        try w.writeAll("__init -> ");
        try writeD2RelativePath(w, machine, container_id, init_id);
        try w.writeByte('\n');
    }

    for (machine.stateChildren(container_id)) |child| {
        try emitD2State(machine, child, indent, opts, w);
    }
}

fn emitD2State(
    machine: *const ir.Machine,
    sid: ir.StateId,
    indent: usize,
    opts: Options,
    w: *Io.Writer,
) Io.Writer.Error!void {
    const kind = machine.state_kinds[sid];
    const name = machine.stateName(sid);

    try writeIndent(w, indent);
    try writeD2Key(w, name);
    try w.writeAll(": ");
    try writeD2StateLabel(w, machine, sid, opts);

    switch (kind) {
        .parallel, .compound => {
            try w.writeAll(" {\n");
            if (machine.state_is_region[sid]) {
                try writeIndent(w, indent + 1);
                try w.writeAll("style.stroke-dash: 4\n");
            }
            try emitD2Container(machine, sid, indent + 1, opts, w);
            try writeIndent(w, indent);
            try w.writeAll("}\n");
        },
        .final => {
            try w.writeAll(" { style.double-border: true }\n");
        },
        .atomic => {
            try w.writeByte('\n');
        },
    }
}

const parser = @import("parser.zig");
const validate = @import("validate.zig");

fn renderTestMachine(gpa: std.mem.Allocator, source: []const u8, opts: Options) ![]u8 {
    var parsed = try parser.parse(gpa, source);
    defer parsed.deinit(gpa);
    try std.testing.expect(!parsed.hasErrors());
    const machine = &(parsed.machine.?);

    var val = try validate.validate(gpa, machine);
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());

    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    try render(machine, opts, &aw.writer);
    return try aw.toOwnedSlice();
}

test "Mermaid renders parallel regions, duplicate leaf names, entry/exit, internal transitions, and LCA scoping" {
    const gpa = std.testing.allocator;
    const src =
        \\machine Pipeline "Top doc" {
        \\  initial BuildGate
        \\  parallel BuildGate "Parallel build" {
        \\    entry / start_timer
        \\    exit / stop_timer
        \\    region Build {
        \\      initial Running
        \\      state Running "Compiling" {
        \\        on Log / write_log "Internal log"
        \\        on Fail -> Failed / collect_logs
        \\        on Pass -> Done
        \\      }
        \\      state Failed
        \\      final state Done
        \\    }
        \\    region Test {
        \\      initial Running
        \\      state Running {
        \\        on Fail -> Failed
        \\        on Pass -> Done
        \\      }
        \\      state Failed
        \\      final state Done
        \\    }
        \\    always [in(Build.Done) && in(Test.Done)] -> Release / promote
        \\  }
        \\  state Release {
        \\    initial Soak
        \\    entry / enter_release
        \\    exit / leave_release
        \\    on Ping / ping_release
        \\    state Soak {
        \\      on Rollback -> RolledBack
        \\    }
        \\  }
        \\  final state RolledBack
        \\}
    ;

    const out = try renderTestMachine(gpa, src, .{ .format = .mermaid, .direction = .td });
    defer gpa.free(out);

    try std.testing.expect(std.mem.startsWith(u8, out, "stateDiagram-v2\n  direction TB\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "[*] --> BuildGate\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "state \"BuildGate<br/>entry / start_timer<br/>exit / stop_timer\" as BuildGate {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "state \"Release<br/>entry / enter_release<br/>exit / leave_release<br/>on Ping / ping_release\" as Release {\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "--\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "state \"Failed\" as BuildGate_Build_Failed\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "state \"Failed\" as BuildGate_Test_Failed\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BuildGate_Build_Done --> [*]\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BuildGate : entry /") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BuildGate : exit /") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Release : entry /") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Release : on Ping") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BuildGate_Build_Running : on Log / write_log\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "BuildGate --> Release : always [in(BuildGate.Build.Done) && in(BuildGate.Test.Done)] / promote\n") != null);
    // Cross-boundary transition Release.Soak -> RolledBack must be emitted at root, not inside Release
    try std.testing.expect(std.mem.indexOf(u8, out, "\n  Release_Soak --> RolledBack : Rollback\n") != null);
    // Docs omitted by default
    try std.testing.expect(std.mem.indexOf(u8, out, "Top doc") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Compiling") == null);
}

test "Mermaid compact and docs flags behave as specified" {
    const gpa = std.testing.allocator;
    const src =
        \\machine M "Machine doc" {
        \\  initial A
        \\  state A "State A doc" {
        \\    entry / enter_a
        \\    on Ping / handle_ping
        \\    on Go [ready] -> B / do_go "Transition doc"
        \\  }
        \\  final state B
        \\}
    ;

    const compact_out = try renderTestMachine(gpa, src, .{
        .format = .mermaid,
        .direction = .lr,
        .compact = true,
    });
    defer gpa.free(compact_out);

    try std.testing.expect(std.mem.indexOf(u8, compact_out, "direction LR\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "entry /") == null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "on Ping") == null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "do_go") == null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "A --> B : Go [ready]\n") != null);

    const docs_out = try renderTestMachine(gpa, src, .{
        .format = .mermaid,
        .include_docs = true,
    });
    defer gpa.free(docs_out);

    try std.testing.expect(std.mem.indexOf(u8, docs_out, "%% M: Machine doc\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, docs_out, "A : State A doc\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, docs_out, "A --> B : Go [ready] / do_go - Transition doc\n") != null);
}

test "D2 renders hierarchy, parallel regions, final states, compact, and docs" {
    const gpa = std.testing.allocator;
    const src =
        \\machine Order "Order flow" {
        \\  initial Draft
        \\  state Draft "Draft doc" {
        \\    entry / init_draft
        \\    on Edit / save_draft
        \\    on Submit -> Processing / submit_order
        \\  }
        \\  parallel Processing {
        \\    region Pay {
        \\      initial Pending
        \\      state Pending {
        \\        on Paid -> Done
        \\      }
        \\      final state Done
        \\    }
        \\    region Ship {
        \\      initial Wait
        \\      state Wait {
        \\        on Shipped -> Done
        \\      }
        \\      final state Done
        \\    }
        \\    always [in(Pay.Done) && in(Ship.Done)] -> Complete
        \\  }
        \\  final state Complete
        \\}
    ;

    const out = try renderTestMachine(gpa, src, .{
        .format = .d2,
        .direction = .lr,
        .include_docs = true,
    });
    defer gpa.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "direction: right\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "# Order flow\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__init: \"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "__init -> Draft\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Draft: \"Draft\\nDraft doc\\nentry / init_draft\\non Edit / save_draft\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "style.stroke-dash: 4\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "style.double-border: true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Processing.Pay.Pending -> Processing.Pay.Done: \"Paid\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Processing -> Complete: \"always [in(Processing.Pay.Done) && in(Processing.Ship.Done)]\"") != null);

    const compact_out = try renderTestMachine(gpa, src, .{
        .format = .d2,
        .direction = .td,
        .compact = true,
    });
    defer gpa.free(compact_out);

    try std.testing.expect(std.mem.indexOf(u8, compact_out, "direction: down\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "Draft: \"Draft\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, compact_out, "Draft -> Processing: \"Submit\"\n") != null);
}

test "viz renders real example files cleanly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const files = [_][]const u8{
        "examples/order_checkout.sm",
        "examples/release_pipeline/release_pipeline.sm",
    };

    for (files) |path| {
        const source = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024));
        defer gpa.free(source);

        const mermaid_out = try renderTestMachine(gpa, source, .{ .format = .mermaid });
        defer gpa.free(mermaid_out);
        try std.testing.expect(std.mem.startsWith(u8, mermaid_out, "stateDiagram-v2\n"));

        const d2_out = try renderTestMachine(gpa, source, .{ .format = .d2 });
        defer gpa.free(d2_out);
        try std.testing.expect(std.mem.indexOf(u8, d2_out, "direction: down\n") != null);
    }
}

test "Mermaid layout frontmatter is emitted before doc comments when non-dagre" {
    const gpa = std.testing.allocator;
    const src =
        \\machine M "Machine doc" {
        \\  initial A
        \\  state A {
        \\    on Go -> B
        \\  }
        \\  final state B
        \\}
    ;

    const dagre_out = try renderTestMachine(gpa, src, .{
        .format = .mermaid,
        .layout = .dagre,
        .include_docs = true,
    });
    defer gpa.free(dagre_out);
    try std.testing.expect(std.mem.startsWith(u8, dagre_out, "%% M: Machine doc\nstateDiagram-v2\n"));

    const elk_out = try renderTestMachine(gpa, src, .{
        .format = .mermaid,
        .layout = .elk,
        .include_docs = true,
    });
    defer gpa.free(elk_out);
    try std.testing.expect(std.mem.startsWith(u8, elk_out, "---\nconfig:\n  layout: elk\n---\n%% M: Machine doc\nstateDiagram-v2\n"));

    const layered_out = try renderTestMachine(gpa, src, .{
        .format = .mermaid,
        .layout = .elk_layered,
    });
    defer gpa.free(layered_out);
    try std.testing.expect(std.mem.startsWith(u8, layered_out, "---\nconfig:\n  layout: elk.layered\n---\nstateDiagram-v2\n"));
}
