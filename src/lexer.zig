const std = @import("std");
const Span = @import("ir.zig").Span;

pub const TokenTag = enum {
    kw_machine,
    kw_initial,
    kw_state,
    kw_parallel,
    kw_region,
    kw_final,
    kw_entry,
    kw_exit,
    kw_on,
    kw_always,
    kw_in,

    ident,
    string,

    lbrace,
    rbrace,
    lbracket,
    rbracket,
    lparen,
    rparen,
    arrow,
    slash,
    comma,
    bang,
    amp_amp,
    dot,

    invalid,
    eof,

    pub fn description(self: TokenTag) []const u8 {
        return switch (self) {
            .kw_machine => "'machine'",
            .kw_initial => "'initial'",
            .kw_state => "'state'",
            .kw_parallel => "'parallel'",
            .kw_region => "'region'",
            .kw_final => "'final'",
            .kw_entry => "'entry'",
            .kw_exit => "'exit'",
            .kw_on => "'on'",
            .kw_always => "'always'",
            .kw_in => "'in'",
            .ident => "identifier",
            .string => "string literal",
            .lbrace => "'{'",
            .rbrace => "'}'",
            .lbracket => "'['",
            .rbracket => "']'",
            .lparen => "'('",
            .rparen => "')'",
            .arrow => "'->'",
            .slash => "'/'",
            .comma => "','",
            .bang => "'!'",
            .amp_amp => "'&&'",
            .dot => "'.'",
            .invalid => "invalid token",
            .eof => "end of file",
        };
    }
};

pub const Token = struct {
    tag: TokenTag,
    span: Span,
};

pub const Lexer = struct {
    source: []const u8,
    pos: u32 = 0,

    pub fn init(source: []const u8) Lexer {
        return .{ .source = source };
    }

    pub fn slice(self: *const Lexer, tok: Token) []const u8 {
        return self.source[tok.span.start..tok.span.end];
    }

    pub fn next(self: *Lexer) Token {
        self.skipWhitespaceAndComments();
        if (self.pos >= self.source.len) {
            return .{ .tag = .eof, .span = .{ .start = self.pos, .end = self.pos } };
        }

        const start = self.pos;
        const c = self.source[self.pos];
        self.pos += 1;

        switch (c) {
            '{' => return .{ .tag = .lbrace, .span = .{ .start = start, .end = self.pos } },
            '}' => return .{ .tag = .rbrace, .span = .{ .start = start, .end = self.pos } },
            '[' => return .{ .tag = .lbracket, .span = .{ .start = start, .end = self.pos } },
            ']' => return .{ .tag = .rbracket, .span = .{ .start = start, .end = self.pos } },
            '(' => return .{ .tag = .lparen, .span = .{ .start = start, .end = self.pos } },
            ')' => return .{ .tag = .rparen, .span = .{ .start = start, .end = self.pos } },
            '/' => return .{ .tag = .slash, .span = .{ .start = start, .end = self.pos } },
            ',' => return .{ .tag = .comma, .span = .{ .start = start, .end = self.pos } },
            '!' => return .{ .tag = .bang, .span = .{ .start = start, .end = self.pos } },
            '.' => return .{ .tag = .dot, .span = .{ .start = start, .end = self.pos } },
            '-' => {
                if (self.pos < self.source.len and self.source[self.pos] == '>') {
                    self.pos += 1;
                    return .{ .tag = .arrow, .span = .{ .start = start, .end = self.pos } };
                }
                return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
            },
            '&' => {
                if (self.pos < self.source.len and self.source[self.pos] == '&') {
                    self.pos += 1;
                    return .{ .tag = .amp_amp, .span = .{ .start = start, .end = self.pos } };
                }
                return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
            },
            '"' => return self.lexString(start),
            else => {
                if (isIdentStart(c)) {
                    while (self.pos < self.source.len and isIdentContinue(self.source[self.pos])) {
                        self.pos += 1;
                    }
                    const text = self.source[start..self.pos];
                    const tag = keywordTag(text) orelse .ident;
                    return .{ .tag = tag, .span = .{ .start = start, .end = self.pos } };
                }
                return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
            },
        }
    }

    fn lexString(self: *Lexer, start: u32) Token {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '"') {
                self.pos += 1;
                return .{ .tag = .string, .span = .{ .start = start, .end = self.pos } };
            }
            if (c == '\\') {
                self.pos += 1;
                if (self.pos >= self.source.len) {
                    return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
                }
                self.pos += 1;
                continue;
            }
            if (c == '\n') {
                return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
            }
            self.pos += 1;
        }
        return .{ .tag = .invalid, .span = .{ .start = start, .end = self.pos } };
    }

    fn skipWhitespaceAndComments(self: *Lexer) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
                continue;
            }
            if (c == '/' and self.pos + 1 < self.source.len) {
                const next_c = self.source[self.pos + 1];
                if (next_c == '/') {
                    self.pos += 2;
                    while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                        self.pos += 1;
                    }
                    continue;
                }
                if (next_c == '*') {
                    self.pos += 2;
                    while (self.pos + 1 < self.source.len) {
                        if (self.source[self.pos] == '*' and self.source[self.pos + 1] == '/') {
                            self.pos += 2;
                            break;
                        }
                        self.pos += 1;
                    } else {
                        self.pos = @intCast(self.source.len);
                    }
                    continue;
                }
            }
            break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isIdentContinue(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9');
    }

    fn keywordTag(text: []const u8) ?TokenTag {
        const map = std.StaticStringMap(TokenTag).initComptime(.{
            .{ "machine", .kw_machine },
            .{ "initial", .kw_initial },
            .{ "state", .kw_state },
            .{ "parallel", .kw_parallel },
            .{ "region", .kw_region },
            .{ "final", .kw_final },
            .{ "entry", .kw_entry },
            .{ "exit", .kw_exit },
            .{ "on", .kw_on },
            .{ "always", .kw_always },
            .{ "in", .kw_in },
        });
        return map.get(text);
    }
};

pub fn unescapeString(gpa: std.mem.Allocator, raw_quoted: []const u8) ![]u8 {
    std.debug.assert(raw_quoted.len >= 2 and raw_quoted[0] == '"' and raw_quoted[raw_quoted.len - 1] == '"');
    const inner = raw_quoted[1 .. raw_quoted.len - 1];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) {
            i += 1;
            switch (inner[i]) {
                'n' => try out.append(gpa, '\n'),
                't' => try out.append(gpa, '\t'),
                'r' => try out.append(gpa, '\r'),
                '"' => try out.append(gpa, '"'),
                '\\' => try out.append(gpa, '\\'),
                else => |other| try out.append(gpa, other),
            }
        } else {
            try out.append(gpa, inner[i]);
        }
    }
    return try out.toOwnedSlice(gpa);
}

test "lexer tokenizes keywords, operators, strings, comments, and spans" {
    const src =
        \\// header comment
        \\machine Demo {
        \\  initial A
        \\  state A "desc \"1\"" {
        \\    /* block */
        \\    on Go [!in(P.Q) && ok] -> B.C / a1, a2
        \\  }
        \\}
    ;
    var lex = Lexer.init(src);
    const expected = [_]TokenTag{
        .kw_machine, .ident,   .lbrace,
        .kw_initial, .ident,   .kw_state,
        .ident,      .string,  .lbrace,
        .kw_on,      .ident,   .lbracket,
        .bang,       .kw_in,   .lparen,
        .ident,      .dot,     .ident,
        .rparen,     .amp_amp, .ident,
        .rbracket,   .arrow,   .ident,
        .dot,        .ident,   .slash,
        .ident,      .comma,   .ident,
        .rbrace,     .rbrace,  .eof,
    };

    for (expected) |exp| {
        const tok = lex.next();
        try std.testing.expectEqual(exp, tok.tag);
    }
}

test "lexer reports invalid tokens for unclosed string and stray symbols" {
    var lex1 = Lexer.init("\"unterminated\n");
    try std.testing.expectEqual(TokenTag.invalid, lex1.next().tag);

    var lex2 = Lexer.init("& -");
    try std.testing.expectEqual(TokenTag.invalid, lex2.next().tag);
    try std.testing.expectEqual(TokenTag.invalid, lex2.next().tag);
}
