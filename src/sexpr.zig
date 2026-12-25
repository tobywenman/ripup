//! Reads KiCad's S-expressions. Each node remembers its place in the source text, so
//! that a file can be changed without rewriting the parts that stay the same.
const std = @import("std");

pub const Node = struct {
    start: usize,
    end: usize,
    /// Text of an atom, without quotes. Empty for a list.
    text: []const u8 = "",
    items: []const Node = &.{},
    is_list: bool,

    /// First word of a list: "pad" for `(pad "1" smd ...)`.
    pub fn tag(n: Node) []const u8 {
        return if (n.is_list and n.items.len > 0) n.items[0].text else "";
    }
    pub fn is(n: Node, name: []const u8) bool {
        return n.is_list and std.mem.eql(u8, n.tag(), name);
    }
    pub fn child(n: Node, name: []const u8) ?Node {
        for (n.items) |c| if (c.is(name)) return c;
        return null;
    }
    pub fn str(n: Node, i: usize) ?[]const u8 {
        return if (i < n.items.len and !n.items[i].is_list) n.items[i].text else null;
    }
    pub fn num(n: Node, i: usize) !f64 {
        return std.fmt.parseFloat(f64, n.str(i) orelse return error.MissingNumber) catch error.BadNumber;
    }
    /// First value of a child: 0.25 for `width` in `(segment (width 0.25))`.
    pub fn childNum(n: Node, name: []const u8) !?f64 {
        return if (n.child(name)) |c| try c.num(1) else null;
    }
    pub fn childStr(n: Node, name: []const u8) ?[]const u8 {
        return if (n.child(name)) |c| c.str(1) else null;
    }
    pub fn childIs(n: Node, name: []const u8, value: []const u8) bool {
        return if (n.childStr(name)) |s| std.mem.eql(u8, s, value) else false;
    }
};

pub const Error = error{ UnexpectedEnd, UnexpectedText, TooDeep, OutOfMemory };

/// Parses one expression, which must fill the whole source. Atoms point into `src`.
pub fn parse(arena: std.mem.Allocator, src: []const u8) Error!Node {
    var p: Parser = .{ .arena = arena, .src = src };
    p.space();
    const n = try p.node(0);
    p.space();
    if (p.pos != src.len) return error.UnexpectedText;
    return n;
}

const Parser = struct {
    arena: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,

    fn space(p: *Parser) void {
        while (p.pos < p.src.len and std.ascii.isWhitespace(p.src[p.pos])) p.pos += 1;
    }

    fn node(p: *Parser, depth: usize) Error!Node {
        if (depth > 200) return error.TooDeep;
        if (p.pos >= p.src.len) return error.UnexpectedEnd;
        const start = p.pos;
        switch (p.src[p.pos]) {
            '(' => {
                p.pos += 1;
                var items: std.ArrayList(Node) = .empty;
                while (true) {
                    p.space();
                    if (p.pos >= p.src.len) return error.UnexpectedEnd;
                    if (p.src[p.pos] == ')') break;
                    try items.append(p.arena, try p.node(depth + 1));
                }
                p.pos += 1;
                return .{ .start = start, .end = p.pos, .items = items.items, .is_list = true };
            },
            ')' => return error.UnexpectedText,
            '"' => {
                p.pos += 1;
                var escaped = false;
                while (p.pos < p.src.len and p.src[p.pos] != '"') : (p.pos += 1) {
                    if (p.src[p.pos] == '\\') {
                        escaped = true;
                        p.pos += 1;
                    }
                }
                if (p.pos >= p.src.len) return error.UnexpectedEnd;
                p.pos += 1;
                const raw = p.src[start + 1 .. p.pos - 1];
                return .{ .start = start, .end = p.pos, .text = if (escaped) try unescape(p.arena, raw) else raw, .is_list = false };
            },
            else => {
                while (p.pos < p.src.len and !std.ascii.isWhitespace(p.src[p.pos]) and
                    p.src[p.pos] != '(' and p.src[p.pos] != ')') p.pos += 1;
                return .{ .start = start, .end = p.pos, .text = p.src[start..p.pos], .is_list = false };
            },
        }
    }
};

fn unescape(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            i += 1;
            try out.append(arena, switch (raw[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => |c| c,
            });
        } else try out.append(arena, raw[i]);
    }
    return out.items;
}

/// Writes a quoted string.
pub fn quote(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"', '\\' => try w.print("\\{c}", .{c}),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}
