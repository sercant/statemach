const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const statemach = @import("statemach");

const ir = statemach.ir;
const parser = statemach.parser;
const validate = statemach.validate;
const testgen = statemach.testgen;
const diff = statemach.diff;
const format = statemach.format;
const git = statemach.git;
const viz = statemach.viz;

const max_file_size = 16 * 1024 * 1024;
const skill_doc = @embedFile("skill.md");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buffer);

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_file_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buffer);

    const code = try runCliToFileWriters(gpa, io, args, &stdout_file_writer, &stderr_file_writer);
    if (code != 0) {
        std.process.exit(code);
    }
}

fn isWriterBrokenPipe(fw: *const Io.File.Writer) bool {
    return if (fw.err) |e| e == error.BrokenPipe else false;
}

fn isBrokenPipe(err: anyerror, stdout_fw: *const Io.File.Writer, stderr_fw: *const Io.File.Writer) bool {
    return err == error.WriteFailed and (isWriterBrokenPipe(stdout_fw) or isWriterBrokenPipe(stderr_fw));
}

fn runCliToFileWriters(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdout_file_writer: *Io.File.Writer,
    stderr_file_writer: *Io.File.Writer,
) !u8 {
    const code = runCli(gpa, io, args, &stdout_file_writer.interface, &stderr_file_writer.interface) catch |err| {
        if (isBrokenPipe(err, stdout_file_writer, stderr_file_writer)) return 0;
        return err;
    };
    stdout_file_writer.interface.flush() catch |err| {
        if (isBrokenPipe(err, stdout_file_writer, stderr_file_writer)) return 0;
        return err;
    };
    stderr_file_writer.interface.flush() catch |err| {
        if (isBrokenPipe(err, stdout_file_writer, stderr_file_writer)) return 0;
        return err;
    };
    return code;
}

pub fn runCli(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    return runCliWithStdin(gpa, io, args, null, stdout, stderr);
}

pub fn runCliWithStdin(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdin_reader: ?*Io.Reader,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try printUsage(stdout);
        return if (args.len < 2) 2 else 0;
    }

    const subcmd = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, subcmd, "check")) {
        return cmdCheck(gpa, io, rest, stdout, stderr);
    } else if (std.mem.eql(u8, subcmd, "tests")) {
        return cmdTests(gpa, io, rest, stdout, stderr);
    } else if (std.mem.eql(u8, subcmd, "diff")) {
        return cmdDiff(gpa, io, rest, stdout, stderr);
    } else if (std.mem.eql(u8, subcmd, "viz")) {
        return cmdViz(gpa, io, rest, stdin_reader, stdout, stderr);
    } else if (std.mem.eql(u8, subcmd, "skill")) {
        return cmdSkill(rest, stdout, stderr);
    } else {
        try stderr.print("unknown command '{s}'\n", .{subcmd});
        try printUsage(stderr);
        return 2;
    }
}

fn printUsage(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll(
        \\Usage:
        \\  statemach check <file.sm> [--format text|json]
        \\  statemach tests <file.sm> [--format text|md|json] [--no-invalid]
        \\  statemach diff <old.sm> <new.sm> [--format text|md|json]
        \\  statemach diff --git [rev] <file.sm> [--format text|md|json]
        \\  statemach viz <file.sm|-> [--format mermaid|d2] [--direction td|lr] [--layout dagre|elk|...] [--compact] [--docs]
        \\  statemach skill
        \\
    );
}

fn cmdSkill(
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    if (args.len != 0) {
        try stderr.writeAll("usage: statemach skill\n");
        return 2;
    }
    try stdout.writeAll(skill_doc);
    return 0;
}

const ParsedFlags = struct {
    fmt: format.OutputFormat = .text,
    no_invalid: bool = false,
    use_git: bool = false,
    positional: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *ParsedFlags, gpa: Allocator) void {
        self.positional.deinit(gpa);
    }
};

fn parseFlags(gpa: Allocator, args: []const []const u8, stderr: *Io.Writer) !?ParsedFlags {
    var flags: ParsedFlags = .{};
    errdefer flags.deinit(gpa);

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("missing argument for --format\n");
                flags.deinit(gpa);
                return null;
            }
            flags.fmt = format.OutputFormat.parse(args[i]) orelse {
                try stderr.print("invalid --format '{s}'\n", .{args[i]});
                flags.deinit(gpa);
                return null;
            };
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const val = arg["--format=".len..];
            flags.fmt = format.OutputFormat.parse(val) orelse {
                try stderr.print("invalid --format '{s}'\n", .{val});
                flags.deinit(gpa);
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--no-invalid")) {
            flags.no_invalid = true;
        } else if (std.mem.eql(u8, arg, "--git")) {
            flags.use_git = true;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            try stderr.print("unknown option '{s}'\n", .{arg});
            flags.deinit(gpa);
            return null;
        } else {
            try flags.positional.append(gpa, arg);
        }
    }
    return flags;
}

fn readSmFile(gpa: Allocator, io: Io, path: []const u8, stderr: *Io.Writer) !?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_file_size)) catch |err| {
        try stderr.print("error reading '{s}': {s}\n", .{ path, @errorName(err) });
        return null;
    };
}

const LoadedMachine = struct {
    machine: ir.Machine,

    fn deinit(self: *LoadedMachine, gpa: Allocator) void {
        self.machine.deinit(gpa);
    }
};

fn parseAndValidateOrReport(
    gpa: Allocator,
    label: []const u8,
    source: []const u8,
    fmt: format.OutputFormat,
    diag_out: *Io.Writer,
) !?LoadedMachine {
    var parsed = try parser.parse(gpa, source);
    errdefer parsed.deinit(gpa);

    if (parsed.machine == null or parsed.hasErrors()) {
        try format.formatDiagnostics(diag_out, label, source, parsed.diagnostics, fmt);
        parsed.deinit(gpa);
        return null;
    }

    var machine = parsed.machine.?;
    parsed.machine = null;
    parsed.deinit(gpa);
    errdefer machine.deinit(gpa);

    var val = try validate.validate(gpa, &machine);
    defer val.deinit(gpa);

    if (val.hasErrors()) {
        try format.formatDiagnostics(diag_out, label, source, val.diagnostics, fmt);
        machine.deinit(gpa);
        return null;
    }

    return .{ .machine = machine };
}

fn cmdCheck(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    var flags = (try parseFlags(gpa, args, stderr)) orelse return 2;
    defer flags.deinit(gpa);

    if (flags.use_git or flags.no_invalid or flags.fmt == .md or flags.positional.items.len != 1) {
        try stderr.writeAll("usage: statemach check <file.sm> [--format text|json]\n");
        return 2;
    }

    const file_path = flags.positional.items[0];
    const source = (try readSmFile(gpa, io, file_path, stderr)) orelse return 1;
    defer gpa.free(source);

    var parsed = try parser.parse(gpa, source);
    defer parsed.deinit(gpa);

    if (parsed.machine == null or parsed.hasErrors()) {
        try format.formatDiagnostics(stdout, file_path, source, parsed.diagnostics, flags.fmt);
        return 1;
    }

    var val = try validate.validate(gpa, &(parsed.machine.?));
    defer val.deinit(gpa);

    try format.formatDiagnostics(stdout, file_path, source, val.diagnostics, flags.fmt);
    return if (val.hasErrors()) 1 else 0;
}

fn cmdTests(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    var flags = (try parseFlags(gpa, args, stderr)) orelse return 2;
    defer flags.deinit(gpa);

    if (flags.use_git or flags.positional.items.len != 1) {
        try stderr.writeAll("usage: statemach tests <file.sm> [--format text|md|json] [--no-invalid]\n");
        return 2;
    }

    const file_path = flags.positional.items[0];
    const source = (try readSmFile(gpa, io, file_path, stderr)) orelse return 1;
    defer gpa.free(source);

    var loaded = (try parseAndValidateOrReport(gpa, file_path, source, .text, stderr)) orelse return 1;
    defer loaded.deinit(gpa);

    var plan = testgen.generate(gpa, &loaded.machine, .{
        .include_invalid = !flags.no_invalid,
    }) catch |err| switch (err) {
        error.MacrostepCycleLimit => {
            try stderr.print("error: macrostep cycle limit exceeded while exploring '{s}'\n", .{file_path});
            return 1;
        },
        else => |e| return e,
    };
    defer plan.deinit(gpa);

    try format.formatTestPlan(stdout, &plan, flags.fmt);
    return 0;
}

fn cmdDiff(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    var flags = (try parseFlags(gpa, args, stderr)) orelse return 2;
    defer flags.deinit(gpa);

    if (flags.no_invalid) {
        try stderr.writeAll("--no-invalid is not supported on 'diff'\n");
        return 2;
    }

    var old_source: []u8 = undefined;
    var old_label: []const u8 = undefined;
    var old_label_owned: ?[]u8 = null;
    defer if (old_label_owned) |l| gpa.free(l);

    var new_path: []const u8 = undefined;

    if (flags.use_git) {
        if (flags.positional.items.len == 1) {
            new_path = flags.positional.items[0];
            const rev = "HEAD";
            old_label_owned = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ rev, new_path });
            old_label = old_label_owned.?;
            old_source = git.showFileAtRev(gpa, io, rev, new_path) catch |err| {
                try stderr.print("git error reading '{s}' at '{s}': {s}\n", .{ new_path, rev, @errorName(err) });
                return 1;
            };
        } else if (flags.positional.items.len == 2) {
            const rev = flags.positional.items[0];
            new_path = flags.positional.items[1];
            old_label_owned = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ rev, new_path });
            old_label = old_label_owned.?;
            old_source = git.showFileAtRev(gpa, io, rev, new_path) catch |err| {
                try stderr.print("git error reading '{s}' at '{s}': {s}\n", .{ new_path, rev, @errorName(err) });
                return 1;
            };
        } else {
            try stderr.writeAll("usage: statemach diff --git [rev] <file.sm> [--format text|md|json]\n");
            return 2;
        }
    } else {
        if (flags.positional.items.len != 2) {
            try stderr.writeAll("usage: statemach diff <old.sm> <new.sm> [--format text|md|json]\n");
            return 2;
        }
        old_label = flags.positional.items[0];
        new_path = flags.positional.items[1];
        old_source = (try readSmFile(gpa, io, old_label, stderr)) orelse return 1;
    }
    defer gpa.free(old_source);

    const new_source = (try readSmFile(gpa, io, new_path, stderr)) orelse return 1;
    defer gpa.free(new_source);

    var old_loaded = (try parseAndValidateOrReport(gpa, old_label, old_source, .text, stderr)) orelse return 1;
    defer old_loaded.deinit(gpa);

    var new_loaded = (try parseAndValidateOrReport(gpa, new_path, new_source, .text, stderr)) orelse return 1;
    defer new_loaded.deinit(gpa);

    var d = diff.computeDiff(gpa, &old_loaded.machine, &new_loaded.machine) catch |err| switch (err) {
        error.MacrostepCycleLimit => {
            try stderr.print("error: macrostep cycle limit exceeded while diffing '{s}' and '{s}'\n", .{ old_label, new_path });
            return 1;
        },
        else => |e| return e,
    };
    defer d.deinit(gpa);

    try format.formatDiff(stdout, &d, flags.fmt);
    return 0;
}

const VizFlags = struct {
    opts: viz.Options = .{},
    layout_set: bool = false,
    target: ?[]const u8 = null,
};

const viz_usage = "usage: statemach viz <file.sm|-> [--format mermaid|d2] [--direction td|lr] [--layout dagre|elk|elk.layered|elk.stress|elk.force|elk.mrtree|elk.radial] [--compact] [--docs]\n";

fn parseVizFlags(args: []const []const u8, stderr: *Io.Writer) !?VizFlags {
    var flags: VizFlags = .{};

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("missing argument for --format\n");
                return null;
            }
            flags.opts.format = viz.VizFormat.parse(args[i]) orelse {
                try stderr.print("invalid --format '{s}'\n", .{args[i]});
                return null;
            };
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            const val = arg["--format=".len..];
            flags.opts.format = viz.VizFormat.parse(val) orelse {
                try stderr.print("invalid --format '{s}'\n", .{val});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--direction")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("missing argument for --direction\n");
                return null;
            }
            flags.opts.direction = viz.Direction.parse(args[i]) orelse {
                try stderr.print("invalid --direction '{s}'\n", .{args[i]});
                return null;
            };
        } else if (std.mem.startsWith(u8, arg, "--direction=")) {
            const val = arg["--direction=".len..];
            flags.opts.direction = viz.Direction.parse(val) orelse {
                try stderr.print("invalid --direction '{s}'\n", .{val});
                return null;
            };
        } else if (std.mem.eql(u8, arg, "--layout")) {
            i += 1;
            if (i >= args.len) {
                try stderr.writeAll("missing argument for --layout\n");
                return null;
            }
            flags.opts.layout = viz.Layout.parse(args[i]) orelse {
                try stderr.print("invalid --layout '{s}'\n", .{args[i]});
                return null;
            };
            flags.layout_set = true;
        } else if (std.mem.startsWith(u8, arg, "--layout=")) {
            const val = arg["--layout=".len..];
            flags.opts.layout = viz.Layout.parse(val) orelse {
                try stderr.print("invalid --layout '{s}'\n", .{val});
                return null;
            };
            flags.layout_set = true;
        } else if (std.mem.eql(u8, arg, "--compact")) {
            flags.opts.compact = true;
        } else if (std.mem.eql(u8, arg, "--docs")) {
            flags.opts.include_docs = true;
        } else if (!std.mem.eql(u8, arg, "-") and std.mem.startsWith(u8, arg, "-")) {
            try stderr.print("unknown option '{s}'\n", .{arg});
            return null;
        } else {
            if (flags.target != null) {
                try stderr.writeAll(viz_usage);
                return null;
            }
            flags.target = arg;
        }
    }

    if (flags.target == null) {
        try stderr.writeAll(viz_usage);
        return null;
    }

    if (flags.layout_set and flags.opts.format != .mermaid) {
        try stderr.writeAll("--layout is only supported with --format mermaid\n");
        return null;
    }

    return flags;
}

fn readStdin(gpa: Allocator, io: Io, stdin_reader: ?*Io.Reader, stderr: *Io.Writer) !?[]u8 {
    if (stdin_reader) |r| {
        return r.allocRemaining(gpa, .limited(max_file_size)) catch |err| {
            try stderr.print("error reading '<stdin>': {s}\n", .{@errorName(err)});
            return null;
        };
    }
    var buf: [4096]u8 = undefined;
    var stdin_fr = Io.File.stdin().readerStreaming(io, &buf);
    return stdin_fr.interface.allocRemaining(gpa, .limited(max_file_size)) catch |err| {
        try stderr.print("error reading '<stdin>': {s}\n", .{@errorName(err)});
        return null;
    };
}

fn cmdViz(
    gpa: Allocator,
    io: Io,
    args: []const []const u8,
    stdin_reader: ?*Io.Reader,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    const flags = (try parseVizFlags(args, stderr)) orelse return 2;
    const target = flags.target.?;
    const is_stdin = std.mem.eql(u8, target, "-");
    const label = if (is_stdin) "<stdin>" else target;

    const source = (if (is_stdin)
        try readStdin(gpa, io, stdin_reader, stderr)
    else
        try readSmFile(gpa, io, target, stderr)) orelse return 1;
    defer gpa.free(source);

    var loaded = (try parseAndValidateOrReport(gpa, label, source, .text, stderr)) orelse return 1;
    defer loaded.deinit(gpa);

    try viz.render(&loaded.machine, flags.opts, stdout);
    return 0;
}

fn runGitCmd(gpa: Allocator, io: Io, dir_path: []const u8, git_args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, "git");
    try argv.append(gpa, "-C");
    try argv.append(gpa, dir_path);
    try argv.appendSlice(gpa, git_args);
    const res = try std.process.run(gpa, io, .{ .argv = argv.items });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    switch (res.term) {
        .exited => |c| if (c != 0) return error.GitHelperFailed,
        else => return error.GitHelperFailed,
    }
}

test "end-to-end CLI check, tests, file diff, and git diff in temporary git repo" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir_path);

    const sm_path = try std.fmt.allocPrint(gpa, "{s}/order.sm", .{dir_path});
    defer gpa.free(sm_path);
    const old_path = try std.fmt.allocPrint(gpa, "{s}/old.sm", .{dir_path});
    defer gpa.free(old_path);

    const v1 =
        \\machine Order {
        \\  initial Draft
        \\  state Draft {
        \\    on Submit [has_items] -> Paid / charge
        \\  }
        \\  final state Paid
        \\}
    ;
    const v2 =
        \\machine Order {
        \\  initial Draft
        \\  state Draft {
        \\    on Submit [has_items] -> Paid / charge, audit
        \\    on Cancel -> Cancelled
        \\  }
        \\  final state Paid
        \\  final state Cancelled
        \\}
    ;

    try tmp.dir.writeFile(io, .{ .sub_path = "order.sm", .data = v1 });
    try tmp.dir.writeFile(io, .{ .sub_path = "old.sm", .data = v1 });

    // Initialize git repo and commit v1
    try runGitCmd(gpa, io, dir_path, &.{"init"});
    try runGitCmd(gpa, io, dir_path, &.{ "config", "user.email", "test@example.com" });
    try runGitCmd(gpa, io, dir_path, &.{ "config", "user.name", "Tester" });
    try runGitCmd(gpa, io, dir_path, &.{ "add", "order.sm" });
    try runGitCmd(gpa, io, dir_path, &.{ "commit", "-m", "initial order" });

    // Overwrite working tree order.sm with v2
    try tmp.dir.writeFile(io, .{ .sub_path = "order.sm", .data = v2 });

    // 1. check command (text + json)
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runCli(gpa, io, &.{ "statemach", "check", sm_path, "--format", "json" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        var parsed_json = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
        defer parsed_json.deinit();
        try std.testing.expect(parsed_json.value.object.get("ok").?.bool);
    }

    // 2. tests command (--no-invalid, md)
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runCli(gpa, io, &.{ "statemach", "tests", sm_path, "--format", "md", "--no-invalid" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "# Test Plan: `Order`") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Cancel") != null);
    }

    // 3. file-to-file diff command (json)
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runCli(gpa, io, &.{ "statemach", "diff", old_path, sm_path, "--format", "json" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        var parsed_json = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
        defer parsed_json.deinit();
        const tp = parsed_json.value.object.get("test_plan").?.object;
        try std.testing.expect(tp.get("new").?.array.items.len >= 1);
        try std.testing.expect(tp.get("modified").?.array.items.len >= 1);
    }

    // 4. diff --git HEAD <file.sm>
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runCli(gpa, io, &.{ "statemach", "diff", "--git", "HEAD", sm_path, "--format", "text" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "+ state Cancelled") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "[NEW]") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "[MODIFIED]") != null);
    }

    // 5. diff --git <file.sm> (default rev = HEAD)
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runCli(gpa, io, &.{ "statemach", "diff", "--git", sm_path }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "+ state Cancelled") != null);
    }
}

test "CLI check returns non-zero exit code on invalid statechart" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "bad.sm", .data = "machine Bad { initial Ghost state Real }" });
    const bad_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/bad.sm", .{tmp.sub_path});
    defer gpa.free(bad_path);

    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(gpa);
    defer err.deinit();

    const code = try runCli(gpa, io, &.{ "statemach", "check", bad_path }, &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "invalid_initial") != null);
}

test "CLI skill prints embedded skill doc and rejects extra args" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "skill" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expectEqualStrings(skill_doc, out.written());
        try std.testing.expectEqual(@as(usize, 0), err.written().len);
    }

    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "skill", "extra" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 2), code);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "usage: statemach skill") != null);
    }
}

test "embedded skill doc example parses and validates cleanly" {
    const gpa = std.testing.allocator;
    const start_marker = "```sm\n";
    const start_idx = std.mem.indexOf(u8, skill_doc, start_marker) orelse return error.MissingExample;
    const after_start = skill_doc[start_idx + start_marker.len ..];
    const end_idx = std.mem.indexOf(u8, after_start, "\n```") orelse return error.MissingExampleEnd;
    const example_sm = after_start[0..end_idx];

    var parsed = try parser.parse(gpa, example_sm);
    defer parsed.deinit(gpa);
    try std.testing.expect(!parsed.hasErrors());
    try std.testing.expect(parsed.machine != null);

    var val = try validate.validate(gpa, &(parsed.machine.?));
    defer val.deinit(gpa);
    try std.testing.expect(!val.hasErrors());
}

test "CLI exits quietly on broken stdout pipe during write and flush" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // 1. Small output -> BrokenPipe happens on flush()
    {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.posix.system.pipe(&fds));
        std.Io.File.close(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }, io);
        const write_file: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer write_file.close(io);

        var out_buf: [4096]u8 = undefined;
        var out_fw: Io.File.Writer = .init(write_file, io, &out_buf);
        var err_buf: [4096]u8 = undefined;
        var err_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);

        const code = try runCliToFileWriters(gpa, io, &.{ "statemach", "--help" }, &out_fw, &err_fw);
        try std.testing.expectEqual(@as(u8, 0), code);
    }

    // 2. Large output -> BrokenPipe happens mid-write inside runCli()
    {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(@as(usize, 0), std.posix.system.pipe(&fds));
        std.Io.File.close(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }, io);
        const write_file: Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer write_file.close(io);

        var out_buf: [64]u8 = undefined;
        var out_fw: Io.File.Writer = .init(write_file, io, &out_buf);
        var err_buf: [4096]u8 = undefined;
        var err_fw: Io.File.Writer = .init(.stderr(), io, &err_buf);

        const code = try runCliToFileWriters(gpa, io, &.{ "statemach", "skill" }, &out_fw, &err_fw);
        try std.testing.expectEqual(@as(u8, 0), code);
    }
}

test "CLI viz supports files, stdin (-), formats, direction, compact, docs, and errors" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const sample =
        \\machine Demo "Sample doc" {
        \\  initial Idle
        \\  state Idle "Waiting" {
        \\    entry / enter_idle
        \\    on Start -> Active / go "Start work"
        \\  }
        \\  final state Active
        \\}
    ;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.sm", .data = sample });
    const demo_path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/demo.sm", .{tmp.sub_path});
    defer gpa.free(demo_path);

    // 1. Default mermaid from file
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "viz", demo_path }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "stateDiagram-v2\n  direction TB\n"));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Idle --> Active : Start / go\n") != null);
    }

    // 2. D2 with --direction lr, --compact, --docs
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--format", "d2", "--direction=lr", "--compact", "--docs" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "direction: right\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "# Sample doc\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "entry /") == null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Idle -> Active: \"Start - Start work\"\n") != null);
    }

    // 3. Stdin (-) with mermaid --direction lr
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        var in_reader = Io.Reader.fixed(sample);

        const code = try runCliWithStdin(gpa, io, &.{ "statemach", "viz", "-", "--direction", "lr" }, &in_reader, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "stateDiagram-v2\n  direction LR\n"));
    }

    // 4. Invalid .sm from stdin returns exit code 1 with diagnostic on stderr
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        var in_reader = Io.Reader.fixed("machine Bad { initial Ghost state Real }");

        const code = try runCliWithStdin(gpa, io, &.{ "statemach", "viz", "-" }, &in_reader, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 1), code);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "<stdin>:") != null);
        try std.testing.expect(std.mem.indexOf(u8, err.written(), "invalid_initial") != null);
    }

    // 5. Invalid flags / missing args return exit code 2
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        try std.testing.expectEqual(@as(u8, 2), try runCli(gpa, io, &.{ "statemach", "viz" }, &out.writer, &err.writer));
        try std.testing.expectEqual(@as(u8, 2), try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--format", "svg" }, &out.writer, &err.writer));
        try std.testing.expectEqual(@as(u8, 2), try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--direction", "up" }, &out.writer, &err.writer));
        try std.testing.expectEqual(@as(u8, 2), try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--layout", "bogus" }, &out.writer, &err.writer));
        try std.testing.expectEqual(@as(u8, 2), try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--format", "d2", "--layout", "elk" }, &out.writer, &err.writer));
    }

    // 6. Mermaid --layout elk and --layout=elk.layered
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--layout", "elk" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "---\nconfig:\n  layout: elk\n---\nstateDiagram-v2\n"));
    }
    {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(gpa);
        defer err.deinit();

        const code = try runCli(gpa, io, &.{ "statemach", "viz", demo_path, "--layout=elk.layered" }, &out.writer, &err.writer);
        try std.testing.expectEqual(@as(u8, 0), code);
        try std.testing.expect(std.mem.startsWith(u8, out.written(), "---\nconfig:\n  layout: elk.layered\n---\nstateDiagram-v2\n"));
    }
}
