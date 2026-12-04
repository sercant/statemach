pub const ir = @import("ir.zig");
pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");
pub const validate = @import("validate.zig");
pub const semantics = @import("semantics.zig");
pub const testgen = @import("testgen.zig");
pub const diff = @import("diff.zig");
pub const format = @import("format.zig");
pub const git = @import("git.zig");
pub const viz = @import("viz.zig");

test {
    _ = ir;
    _ = lexer;
    _ = parser;
    _ = validate;
    _ = semantics;
    _ = testgen;
    _ = diff;
    _ = format;
    _ = git;
    _ = viz;
}
