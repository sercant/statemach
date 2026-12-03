const std = @import("std");
const Io = std.Io;
const ir = @import("ir.zig");
const testgen = @import("testgen.zig");
const diff = @import("diff.zig");

pub const OutputFormat = enum {
    text,
    md,
    json,

    pub fn parse(s: []const u8) ?OutputFormat {
        if (std.mem.eql(u8, s, "text")) return .text;
        if (std.mem.eql(u8, s, "md")) return .md;
        if (std.mem.eql(u8, s, "json")) return .json;
        return null;
    }
};

pub fn writeJsonString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try w.print("\\u00{x:0>2}", .{c});
                } else {
                    try w.writeByte(c);
                }
            },
        }
    }
    try w.writeByte('"');
}

pub fn formatDiagnostics(
    w: *Io.Writer,
    file_path: []const u8,
    source: []const u8,
    diagnostics: []const ir.Diagnostic,
    fmt: OutputFormat,
) Io.Writer.Error!void {
    switch (fmt) {
        .text, .md => {
            if (diagnostics.len == 0) {
                try w.print("OK: {s} (0 errors, 0 warnings)\n", .{file_path});
                return;
            }
            var errors: usize = 0;
            var warnings: usize = 0;
            for (diagnostics) |d| {
                if (d.severity == .err) errors += 1 else warnings += 1;
                const lc = ir.lineCol(source, d.span.start);
                try w.print("{s}:{d}:{d}: {s}[{s}]: {s}\n", .{
                    file_path,
                    lc.line,
                    lc.col,
                    d.severity.label(),
                    @tagName(d.code),
                    d.message,
                });
            }
            try w.print("Summary: {d} error(s), {d} warning(s)\n", .{ errors, warnings });
        },
        .json => {
            var errors: usize = 0;
            var warnings: usize = 0;
            for (diagnostics) |d| {
                if (d.severity == .err) errors += 1 else warnings += 1;
            }
            try w.writeAll("{\"file\":");
            try writeJsonString(w, file_path);
            try w.print(",\"ok\":{},\"errors\":{d},\"warnings\":{d},\"diagnostics\":[", .{
                errors == 0,
                errors,
                warnings,
            });
            for (diagnostics, 0..) |d, i| {
                if (i > 0) try w.writeByte(',');
                const lc = ir.lineCol(source, d.span.start);
                try w.writeAll("{\"severity\":");
                try writeJsonString(w, d.severity.label());
                try w.writeAll(",\"code\":");
                try writeJsonString(w, @tagName(d.code));
                try w.print(",\"line\":{d},\"column\":{d},\"span\":{{\"start\":{d},\"end\":{d}}},\"message\":", .{
                    lc.line,
                    lc.col,
                    d.span.start,
                    d.span.end,
                });
                try writeJsonString(w, d.message);
                try w.writeByte('}');
            }
            try w.writeAll("]}\n");
        },
    }
}

pub fn formatTestPlan(w: *Io.Writer, plan: *const testgen.TestPlan, fmt: OutputFormat) Io.Writer.Error!void {
    switch (fmt) {
        .text => try formatTestPlanText(w, plan),
        .md => try formatTestPlanMd(w, plan),
        .json => try formatTestPlanJson(w, plan),
    }
}

fn writeAssumptions(w: *Io.Writer, assumptions: []const testgen.GuardAssumption) Io.Writer.Error!void {
    if (assumptions.len == 0) return;
    try w.writeAll(" [");
    for (assumptions, 0..) |a, i| {
        if (i > 0) try w.writeAll(", ");
        try w.print("{s}={}", .{ a.name, a.value });
    }
    try w.writeByte(']');
}

pub fn writeGroupedActions(w: *Io.Writer, actions: []const testgen.ActionExpectation) Io.Writer.Error!void {
    if (actions.len == 0) {
        try w.writeAll("none");
        return;
    }
    var first = true;
    var i: usize = 0;
    while (i < actions.len) {
        const phase = actions[i].phase;
        if (!first) try w.writeAll(" -> ");
        first = false;
        try w.print("{s} [", .{phase.label()});
        var j = i;
        while (j < actions.len and actions[j].phase == phase) : (j += 1) {
            if (j > i) try w.writeAll(", ");
            try w.writeAll(actions[j].name);
        }
        try w.writeByte(']');
        i = j;
    }
}

fn writeStringList(w: *Io.Writer, items: []const []const u8) Io.Writer.Error!void {
    try w.writeByte('[');
    for (items, 0..) |s, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(s);
    }
    try w.writeByte(']');
}

fn formatTestPlanText(w: *Io.Writer, plan: *const testgen.TestPlan) Io.Writer.Error!void {
    try w.print("Machine: {s}\nInitial: ", .{plan.machine_name});
    try writeStringList(w, plan.initial_states);
    try w.print("\nTotal Cases: {d}\n\n", .{plan.cases.len});

    for (plan.cases) |tc| {
        try w.print("[{s}] ({s}) {s}", .{ &tc.id, tc.category.label(), tc.source_state });
        if (tc.category == .transition) {
            try w.print(" --{s}", .{tc.event});
            if (tc.guard_desc.len > 0) try w.print(" [{s}]", .{tc.guard_desc});
            try w.print("--> {s}", .{tc.target_state});
        } else {
            try w.print(" --{s}", .{tc.event});
            if (tc.guard_desc.len > 0) try w.print(" [{s}]", .{tc.guard_desc});
            try w.writeAll(" (invalid)");
        }
        if (tc.doc) |d| try w.print("  \"{s}\"", .{d});
        try w.writeByte('\n');

        try w.writeAll("  Setup: ");
        if (tc.setup.len == 0) {
            try w.writeAll("(initial)");
        } else {
            for (tc.setup, 0..) |st, i| {
                if (i > 0) try w.writeAll(" -> ");
                try w.writeAll(st.event);
                try writeAssumptions(w, st.assumptions);
            }
        }
        try w.writeByte('\n');

        try w.print("  Trigger: {s}", .{tc.event});
        try writeAssumptions(w, tc.trigger_assumptions);
        try w.writeByte('\n');

        if (tc.category == .invalid_event) {
            try w.writeAll("  Expected: no state change ");
            try writeStringList(w, tc.expected_states);
            try w.writeAll(", no actions\n\n");
        } else {
            try w.writeAll("  Expected State: ");
            try writeStringList(w, tc.expected_states);
            try w.writeAll("\n  Expected Actions: ");
            try writeGroupedActions(w, tc.expected_actions);
            try w.writeAll("\n\n");
        }
    }
}

fn formatTestPlanMd(w: *Io.Writer, plan: *const testgen.TestPlan) Io.Writer.Error!void {
    try w.print("# Test Plan: `{s}`\n\n", .{plan.machine_name});
    try w.writeAll("- **Initial state(s)**: ");
    try writeStringList(w, plan.initial_states);
    try w.print("\n- **Total cases**: {d}\n\n", .{plan.cases.len});

    for (plan.cases) |tc| {
        try w.print("## `{s}` — `{s}`", .{ &tc.id, tc.event });
        if (tc.guard_desc.len > 0) try w.print(" `[{s}]`", .{tc.guard_desc});
        try w.print(" ({s})\n\n", .{tc.category.label()});
        if (tc.doc) |d| try w.print("> {s}\n\n", .{d});

        try w.print("- **Source**: `{s}`\n", .{tc.source_state});
        try w.writeAll("- **Setup**: ");
        if (tc.setup.len == 0) {
            try w.writeAll("*(initial)*");
        } else {
            for (tc.setup, 0..) |st, i| {
                if (i > 0) try w.writeAll(" -> ");
                try w.print("`{s}`", .{st.event});
                try writeAssumptions(w, st.assumptions);
            }
        }
        try w.print("\n- **Trigger**: `{s}`", .{tc.event});
        try writeAssumptions(w, tc.trigger_assumptions);
        try w.writeByte('\n');

        if (tc.category == .invalid_event) {
            try w.writeAll("- **Expected**: no state change (`");
            try writeStringList(w, tc.expected_states);
            try w.writeAll("`), no actions\n\n");
        } else {
            try w.writeAll("- **Expected state(s)**: `");
            try writeStringList(w, tc.expected_states);
            try w.writeAll("`\n- **Expected actions**: ");
            try writeGroupedActions(w, tc.expected_actions);
            try w.writeAll("\n\n");
        }
    }
}

fn formatTestPlanJson(w: *Io.Writer, plan: *const testgen.TestPlan) Io.Writer.Error!void {
    try w.writeAll("{\"machine\":");
    try writeJsonString(w, plan.machine_name);
    try w.writeAll(",\"initial_states\":[");
    for (plan.initial_states, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, s);
    }
    try w.writeAll("],\"cases\":[");
    for (plan.cases, 0..) |tc, i| {
        if (i > 0) try w.writeByte(',');
        try writeTestCaseJson(w, &tc);
    }
    try w.writeAll("]}\n");
}

pub fn writeTestCaseJson(w: *Io.Writer, tc: *const testgen.TestCase) Io.Writer.Error!void {
    try w.writeAll("{\"id\":");
    try writeJsonString(w, &tc.id);
    try w.writeAll(",\"category\":");
    try writeJsonString(w, tc.category.label());
    try w.writeAll(",\"source_state\":");
    try writeJsonString(w, tc.source_state);
    try w.writeAll(",\"event\":");
    try writeJsonString(w, tc.event);
    try w.writeAll(",\"guard\":");
    try writeJsonString(w, tc.guard_desc);
    try w.writeAll(",\"target_state\":");
    try writeJsonString(w, tc.target_state);
    try w.writeAll(",\"doc\":");
    if (tc.doc) |d| try writeJsonString(w, d) else try w.writeAll("null");

    try w.writeAll(",\"setup\":[");
    for (tc.setup, 0..) |st, si| {
        if (si > 0) try w.writeByte(',');
        try w.writeAll("{\"event\":");
        try writeJsonString(w, st.event);
        try w.writeAll(",\"assumptions\":[");
        try writeAssumptionsJson(w, st.assumptions);
        try w.writeAll("],\"resulting_states\":[");
        for (st.resulting_states, 0..) |rs, ri| {
            if (ri > 0) try w.writeByte(',');
            try writeJsonString(w, rs);
        }
        try w.writeAll("]}");
    }
    try w.writeAll("],\"trigger\":{\"event\":");
    try writeJsonString(w, tc.event);
    try w.writeAll(",\"assumptions\":[");
    try writeAssumptionsJson(w, tc.trigger_assumptions);
    try w.writeAll("]},\"expected_states\":[");
    for (tc.expected_states, 0..) |es, ei| {
        if (ei > 0) try w.writeByte(',');
        try writeJsonString(w, es);
    }
    try w.writeAll("],\"expected_actions\":[");
    for (tc.expected_actions, 0..) |act, ai| {
        if (ai > 0) try w.writeByte(',');
        try w.writeAll("{\"phase\":");
        try writeJsonString(w, act.phase.label());
        try w.writeAll(",\"name\":");
        try writeJsonString(w, act.name);
        try w.writeByte('}');
    }
    try w.writeAll("]}");
}

fn writeAssumptionsJson(w: *Io.Writer, assumptions: []const testgen.GuardAssumption) Io.Writer.Error!void {
    for (assumptions, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"name\":");
        try writeJsonString(w, a.name);
        try w.print(",\"value\":{}}}", .{a.value});
    }
}

pub fn formatDiff(w: *Io.Writer, d: *const diff.DiffResult, fmt: OutputFormat) Io.Writer.Error!void {
    switch (fmt) {
        .text => try formatDiffText(w, d),
        .md => try formatDiffMd(w, d),
        .json => try formatDiffJson(w, d),
    }
}

fn writeTransitionSig(w: *Io.Writer, t: *const diff.TransitionSnapshot) Io.Writer.Error!void {
    try w.print("{s}: {s}", .{ t.source_state, t.event });
    if (t.guard.len > 0) try w.print(" [{s}]", .{t.guard});
    try w.print(" -> {s}", .{t.target_state});
    if (t.actions.len > 0) {
        try w.writeAll(" / ");
        try writeStringList(w, t.actions);
    }
}

fn formatDiffText(w: *Io.Writer, d: *const diff.DiffResult) Io.Writer.Error!void {
    try w.print("Semantic Diff: {s} -> {s}\n", .{ d.old_machine_name, d.new_machine_name });
    if (!d.hasSemanticChanges()) {
        try w.writeAll("No structural or behavioral changes.\n");
    } else {
        try w.writeAll("\nStates:\n");
        for (d.added_states) |s| {
            try w.print("  + state {s} ({s})\n", .{ s.qualified_name, s.kind.label() });
        }
        for (d.removed_states) |s| {
            try w.print("  - state {s} ({s})\n", .{ s.qualified_name, s.kind.label() });
        }
        for (d.modified_states) |ms| {
            try w.print("  ~ state {s}:\n", .{ms.new.qualified_name});
            if (ms.old.kind != ms.new.kind) {
                try w.print("      kind: {s} -> {s}\n", .{ ms.old.kind.label(), ms.new.kind.label() });
            }
            if (!optStrEql(ms.old.initial, ms.new.initial)) {
                try w.print("      initial: {s} -> {s}\n", .{ ms.old.initial orelse "(none)", ms.new.initial orelse "(none)" });
            }
            if (!strListEql(ms.old.entry_actions, ms.new.entry_actions)) {
                try w.writeAll("      entry: ");
                try writeStringList(w, ms.old.entry_actions);
                try w.writeAll(" -> ");
                try writeStringList(w, ms.new.entry_actions);
                try w.writeByte('\n');
            }
            if (!strListEql(ms.old.exit_actions, ms.new.exit_actions)) {
                try w.writeAll("      exit: ");
                try writeStringList(w, ms.old.exit_actions);
                try w.writeAll(" -> ");
                try writeStringList(w, ms.new.exit_actions);
                try w.writeByte('\n');
            }
        }

        try w.writeAll("\nTransitions:\n");
        for (d.added_transitions) |*t| {
            try w.writeAll("  + ");
            try writeTransitionSig(w, t);
            try w.writeByte('\n');
        }
        for (d.removed_transitions) |*t| {
            try w.writeAll("  - ");
            try writeTransitionSig(w, t);
            try w.writeByte('\n');
        }
        for (d.modified_transitions) |*mt| {
            try w.writeAll("  ~ ");
            try writeTransitionSig(w, &mt.old);
            try w.writeAll("\n      -> ");
            try writeTransitionSig(w, &mt.new);
            try w.writeByte('\n');
        }
    }

    try w.print("\nDiff-Scoped Test Plan (NEW: {d}, MODIFIED: {d}, REMOVED: {d}, unchanged: {d}):\n", .{
        d.new_test_indices.len,
        d.modified_test_refs.len,
        d.removed_test_indices.len,
        d.unchanged_test_count,
    });

    for (d.new_test_indices) |idx| {
        const tc = &d.new_plan.cases[idx];
        try w.print("  [NEW] [{s}] {s} --{s}--> {s} | actions: ", .{
            &tc.id,
            tc.source_state,
            tc.event,
            tc.target_state,
        });
        try writeGroupedActions(w, tc.expected_actions);
        try w.writeByte('\n');
    }
    for (d.modified_test_refs) |pair| {
        const old_tc = &d.old_plan.cases[pair.old_idx];
        const new_tc = &d.new_plan.cases[pair.new_idx];
        try w.print("  [MODIFIED] [{s}] {s} --{s}--> {s}\n", .{
            &new_tc.id,
            new_tc.source_state,
            new_tc.event,
            new_tc.target_state,
        });
        try w.writeAll("      old actions: ");
        try writeGroupedActions(w, old_tc.expected_actions);
        try w.writeAll(" | expected: ");
        try writeStringList(w, old_tc.expected_states);
        try w.writeAll("\n      new actions: ");
        try writeGroupedActions(w, new_tc.expected_actions);
        try w.writeAll(" | expected: ");
        try writeStringList(w, new_tc.expected_states);
        try w.writeByte('\n');
    }
    for (d.removed_test_indices) |idx| {
        const tc = &d.old_plan.cases[idx];
        try w.print("  [REMOVED] [{s}] {s} --{s}--> {s}\n", .{
            &tc.id,
            tc.source_state,
            tc.event,
            tc.target_state,
        });
    }
}

fn formatDiffMd(w: *Io.Writer, d: *const diff.DiffResult) Io.Writer.Error!void {
    try w.print("# Semantic Diff: `{s}` -> `{s}`\n\n", .{ d.old_machine_name, d.new_machine_name });
    try w.writeAll("## Model Changes\n\n");
    if (!d.hasSemanticChanges()) {
        try w.writeAll("No structural or behavioral changes.\n\n");
    } else {
        for (d.added_states) |s| {
            try w.print("- **+ Added state** `{s}` ({s})\n", .{ s.qualified_name, s.kind.label() });
        }
        for (d.removed_states) |s| {
            try w.print("- **- Removed state** `{s}` ({s})\n", .{ s.qualified_name, s.kind.label() });
        }
        for (d.modified_states) |ms| {
            try w.print("- **~ Modified state** `{s}`\n", .{ms.new.qualified_name});
        }
        for (d.added_transitions) |*t| {
            try w.writeAll("- **+ Added transition** `");
            try writeTransitionSig(w, t);
            try w.writeAll("`\n");
        }
        for (d.removed_transitions) |*t| {
            try w.writeAll("- **- Removed transition** `");
            try writeTransitionSig(w, t);
            try w.writeAll("`\n");
        }
        for (d.modified_transitions) |*mt| {
            try w.writeAll("- **~ Modified transition** `");
            try writeTransitionSig(w, &mt.old);
            try w.writeAll("` -> `");
            try writeTransitionSig(w, &mt.new);
            try w.writeAll("`\n");
        }
        try w.writeByte('\n');
    }

    try w.print("## Diff-Scoped Test Plan (NEW: {d}, MODIFIED: {d}, REMOVED: {d}, unchanged: {d})\n\n", .{
        d.new_test_indices.len,
        d.modified_test_refs.len,
        d.removed_test_indices.len,
        d.unchanged_test_count,
    });
    for (d.new_test_indices) |idx| {
        const tc = &d.new_plan.cases[idx];
        try w.print("- **NEW** `{s}`: `{s}` --`{s}`--> `{s}`\n", .{ &tc.id, tc.source_state, tc.event, tc.target_state });
    }
    for (d.modified_test_refs) |pair| {
        const new_tc = &d.new_plan.cases[pair.new_idx];
        try w.print("- **MODIFIED** `{s}`: `{s}` --`{s}`--> `{s}`\n", .{ &new_tc.id, new_tc.source_state, new_tc.event, new_tc.target_state });
    }
    for (d.removed_test_indices) |idx| {
        const tc = &d.old_plan.cases[idx];
        try w.print("- **REMOVED** `{s}`: `{s}` --`{s}`--> `{s}`\n", .{ &tc.id, tc.source_state, tc.event, tc.target_state });
    }
}

fn formatDiffJson(w: *Io.Writer, d: *const diff.DiffResult) Io.Writer.Error!void {
    try w.writeAll("{\"old_machine\":");
    try writeJsonString(w, d.old_machine_name);
    try w.writeAll(",\"new_machine\":");
    try writeJsonString(w, d.new_machine_name);
    try w.writeAll(",\"states\":{\"added\":[");
    for (d.added_states, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try writeStateSnapshotJson(w, &s);
    }
    try w.writeAll("],\"removed\":[");
    for (d.removed_states, 0..) |s, i| {
        if (i > 0) try w.writeByte(',');
        try writeStateSnapshotJson(w, &s);
    }
    try w.writeAll("],\"modified\":[");
    for (d.modified_states, 0..) |ms, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"old\":");
        try writeStateSnapshotJson(w, &ms.old);
        try w.writeAll(",\"new\":");
        try writeStateSnapshotJson(w, &ms.new);
        try w.writeByte('}');
    }
    try w.writeAll("]},\"transitions\":{\"added\":[");
    for (d.added_transitions, 0..) |*t, i| {
        if (i > 0) try w.writeByte(',');
        try writeTransitionSnapshotJson(w, t);
    }
    try w.writeAll("],\"removed\":[");
    for (d.removed_transitions, 0..) |*t, i| {
        if (i > 0) try w.writeByte(',');
        try writeTransitionSnapshotJson(w, t);
    }
    try w.writeAll("],\"modified\":[");
    for (d.modified_transitions, 0..) |*mt, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"old\":");
        try writeTransitionSnapshotJson(w, &mt.old);
        try w.writeAll(",\"new\":");
        try writeTransitionSnapshotJson(w, &mt.new);
        try w.writeByte('}');
    }
    try w.print("]}},\"test_plan\":{{\"unchanged\":{d},\"new\":[", .{d.unchanged_test_count});
    for (d.new_test_indices, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        try writeTestCaseJson(w, &d.new_plan.cases[idx]);
    }
    try w.writeAll("],\"modified\":[");
    for (d.modified_test_refs, 0..) |pair, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeAll("{\"old\":");
        try writeTestCaseJson(w, &d.old_plan.cases[pair.old_idx]);
        try w.writeAll(",\"new\":");
        try writeTestCaseJson(w, &d.new_plan.cases[pair.new_idx]);
        try w.writeByte('}');
    }
    try w.writeAll("],\"removed\":[");
    for (d.removed_test_indices, 0..) |idx, i| {
        if (i > 0) try w.writeByte(',');
        try writeTestCaseJson(w, &d.old_plan.cases[idx]);
    }
    try w.writeAll("]}}\n");
}

fn writeStateSnapshotJson(w: *Io.Writer, s: *const diff.StateSnapshot) Io.Writer.Error!void {
    try w.writeAll("{\"qualified_name\":");
    try writeJsonString(w, s.qualified_name);
    try w.writeAll(",\"kind\":");
    try writeJsonString(w, s.kind.label());
    try w.writeAll(",\"initial\":");
    if (s.initial) |init_s| try writeJsonString(w, init_s) else try w.writeAll("null");
    try w.writeAll(",\"entry_actions\":[");
    for (s.entry_actions, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, a);
    }
    try w.writeAll("],\"exit_actions\":[");
    for (s.exit_actions, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, a);
    }
    try w.writeAll("]}");
}

fn writeTransitionSnapshotJson(w: *Io.Writer, t: *const diff.TransitionSnapshot) Io.Writer.Error!void {
    try w.writeAll("{\"source_state\":");
    try writeJsonString(w, t.source_state);
    try w.writeAll(",\"event\":");
    try writeJsonString(w, t.event);
    try w.writeAll(",\"guard\":");
    try writeJsonString(w, t.guard);
    try w.writeAll(",\"target_state\":");
    try writeJsonString(w, t.target_state);
    try w.writeAll(",\"actions\":[");
    for (t.actions, 0..) |a, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(w, a);
    }
    try w.writeAll("]}");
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

test "format renders test plan in text, markdown, and valid JSON" {
    const gpa = std.testing.allocator;
    const parser = @import("parser.zig");
    const validate = @import("validate.zig");
    const src =
        \\machine Light {
        \\  initial Off
        \\  state Off {
        \\    on Toggle [powered] -> On / turn_on "Turn light on"
        \\  }
        \\  state On {
        \\    exit / turn_off
        \\    on Toggle -> Off
        \\  }
        \\}
    ;
    var parsed = try parser.parse(gpa, src);
    defer parsed.deinit(gpa);
    const m = &(parsed.machine.?);
    var val = try validate.validate(gpa, m);
    defer val.deinit(gpa);

    var plan = try testgen.generate(gpa, m, .{ .include_invalid = true });
    defer plan.deinit(gpa);

    var aw_text: Io.Writer.Allocating = .init(gpa);
    defer aw_text.deinit();
    try formatTestPlan(&aw_text.writer, &plan, .text);
    try std.testing.expect(std.mem.indexOf(u8, aw_text.written(), "Turn light on") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw_text.written(), "transition [turn_on]") != null);

    var aw_md: Io.Writer.Allocating = .init(gpa);
    defer aw_md.deinit();
    try formatTestPlan(&aw_md.writer, &plan, .md);
    try std.testing.expect(std.mem.indexOf(u8, aw_md.written(), "# Test Plan: `Light`") != null);

    var aw_json: Io.Writer.Allocating = .init(gpa);
    defer aw_json.deinit();
    try formatTestPlan(&aw_json.writer, &plan, .json);
    var parsed_json = try std.json.parseFromSlice(std.json.Value, gpa, aw_json.written(), .{});
    defer parsed_json.deinit();
    try std.testing.expectEqualStrings("Light", parsed_json.value.object.get("machine").?.string);
}
