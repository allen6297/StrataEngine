//! The scene file syntax: a flat list of node sections.
//!
//!     [node type="Sprite2D" name="Player" parent="."]
//!     transform2d/position = (0, 32)
//!     sprite/texture = asset("a3f9e2c1")
//!
//! Flat, not nested, so reparenting a node changes one line instead of
//! reindenting a block. Sections are written parent-before-child, which lets
//! the loader build the tree in a single pass.
//!
//! Parsing produces a `Document` — the file's contents, not yet a scene. The
//! loader turns that into entities. Keeping the two apart means syntax errors
//! are reported before anything is created, and it gives the saver one place
//! that knows what the format looks like.
//!
//! `#` comments are read and discarded. They do not survive a save; a file
//! that has been through the editor comes back without them.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("../assets.zig");
const value_mod = @import("value.zig");

const Value = value_mod.Value;

pub const Error = error{InvalidScene} || Allocator.Error;

/// Where a parse failed and why. Self-contained, so it stays readable after
/// the partially built document has been thrown away.
pub const Diagnostic = struct {
    line: u32 = 0,
    column: u32 = 0,
    buf: [192]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn format(self: *const Diagnostic, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}:{d}: {s}", .{ self.line, self.column, self.message() });
    }

    /// Records a failure location and message. The loader reports through the
    /// same diagnostic, so a bad scene reads the same whether the problem was
    /// syntax or semantics.
    pub fn set(self: *Diagnostic, line: u32, column: u32, comptime fmt: []const u8, args: anytype) void {
        self.line = line;
        self.column = column;
        var w: std.Io.Writer = .fixed(&self.buf);
        w.print(fmt, args) catch {}; // truncation is fine, the location is the point
        self.len = w.buffered().len;
    }
};

pub const Property = struct {
    component: []const u8,
    field: []const u8,
    value: Value,
    line: u32,
};

pub const NodeSection = struct {
    /// Empty when the section names no type of its own, which is the case for
    /// an instance (the type comes from the instanced scene's root) and for an
    /// override of a node an instance already created.
    type_name: []const u8,
    name: []const u8,
    /// Path to the parent, relative to the scene root. Null on the root
    /// section itself; `"."` names the root.
    parent: ?[]const u8,
    /// Scene file to instance here, or null for an ordinary node. The
    /// instanced scene's root becomes this node, renamed to `name`, and this
    /// section's properties are applied on top as overrides.
    instance: ?[]const u8 = null,
    line: u32,
    properties: []const Property,
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const NodeSection,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn parse(gpa: Allocator, source: []const u8, diag: *Diagnostic) Error!Document {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();

    var p: Parser = .{ .src = source, .arena = arena.allocator(), .diag = diag };
    const nodes = try p.parseDocument();

    return .{ .arena = arena, .nodes = nodes };
}

/// Emits `doc` in the canonical form: no comments, one blank line between
/// sections, values shortest-form. Parsing the result yields the same
/// document, so a save/load cycle is byte-stable.
pub fn write(doc: *const Document, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (doc.nodes, 0..) |node, i| {
        if (i != 0) try w.writeByte('\n');

        try w.writeAll("[node");
        // Omitted rather than written empty: a section with no type is one
        // whose type comes from somewhere else, and writing `type=""` would
        // claim otherwise.
        if (node.type_name.len != 0) {
            try w.writeAll(" type=");
            try value_mod.writeQuoted(w, node.type_name);
        }
        try w.writeAll(" name=");
        try value_mod.writeQuoted(w, node.name);
        if (node.parent) |parent| {
            try w.writeAll(" parent=");
            try value_mod.writeQuoted(w, parent);
        }
        if (node.instance) |source| {
            try w.writeAll(" instance=");
            try value_mod.writeQuoted(w, source);
        }
        try w.writeAll("]\n");

        for (node.properties) |prop| {
            try w.print("{s}/{s} = ", .{ prop.component, prop.field });
            try prop.value.format(w);
            try w.writeByte('\n');
        }
    }
}

const Parser = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    line_start: usize = 0,
    arena: Allocator,
    diag: *Diagnostic,

    fn column(self: *const Parser) u32 {
        return @intCast(self.pos - self.line_start + 1);
    }

    fn fail(self: *Parser, comptime fmt: []const u8, args: anytype) Error {
        self.diag.set(self.line, self.column(), fmt, args);
        return error.InvalidScene;
    }

    fn failAt(self: *Parser, line: u32, col: u32, comptime fmt: []const u8, args: anytype) Error {
        self.diag.set(line, col, fmt, args);
        return error.InvalidScene;
    }

    fn atEnd(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Parser) u8 {
        return if (self.atEnd()) 0 else self.src[self.pos];
    }

    fn advance(self: *Parser) u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.line_start = self.pos;
        }
        return c;
    }

    /// Spaces and tabs only — newlines are structural here.
    fn skipInlineSpace(self: *Parser) void {
        while (!self.atEnd() and (self.peek() == ' ' or self.peek() == '\t')) _ = self.advance();
    }

    fn skipToLineEnd(self: *Parser) void {
        while (!self.atEnd() and self.peek() != '\n') _ = self.advance();
    }

    /// Consumes blank lines, comment lines, and the whitespace before content.
    fn skipFiller(self: *Parser) void {
        while (!self.atEnd()) {
            self.skipInlineSpace();
            switch (self.peek()) {
                '\n' => _ = self.advance(),
                '\r' => _ = self.advance(),
                '#' => self.skipToLineEnd(),
                else => return,
            }
        }
    }

    /// Rejects trailing junk so a typo cannot be silently ignored.
    fn expectLineEnd(self: *Parser) Error!void {
        self.skipInlineSpace();
        if (self.peek() == '\r') _ = self.advance();
        if (self.atEnd()) return;
        if (self.peek() == '#') {
            self.skipToLineEnd();
            return;
        }
        if (self.peek() != '\n') {
            return self.fail("unexpected '{c}' after end of entry", .{self.peek()});
        }
        _ = self.advance();
    }

    fn parseDocument(self: *Parser) Error![]const NodeSection {
        var nodes: std.ArrayList(NodeSection) = .empty;

        self.skipFiller();
        while (!self.atEnd()) {
            if (self.peek() != '[') {
                return self.fail("expected a [node ...] header, found '{c}'", .{self.peek()});
            }
            try nodes.append(self.arena, try self.parseSection());
            self.skipFiller();
        }
        return nodes.items;
    }

    fn parseSection(self: *Parser) Error!NodeSection {
        const header_line = self.line;
        _ = self.advance(); // '['

        self.skipInlineSpace();
        const kind = try self.readIdent("section kind");
        if (!std.mem.eql(u8, kind, "node")) {
            return self.fail("unknown section kind '{s}', expected 'node'", .{kind});
        }

        var type_name: ?[]const u8 = null;
        var name: ?[]const u8 = null;
        var parent: ?[]const u8 = null;
        var instance: ?[]const u8 = null;

        while (true) {
            self.skipInlineSpace();
            if (self.peek() == ']') {
                _ = self.advance();
                break;
            }
            if (self.atEnd() or self.peek() == '\n') {
                return self.fail("unterminated [node ...] header", .{});
            }

            const key_line = self.line;
            const key_col = self.column();
            const key = try self.readIdent("attribute name");
            self.skipInlineSpace();
            if (self.peek() != '=') return self.fail("expected '=' after '{s}'", .{key});
            _ = self.advance();
            self.skipInlineSpace();
            const attr = try self.readString();

            if (std.mem.eql(u8, key, "type")) {
                if (type_name != null) return self.failAt(key_line, key_col, "duplicate 'type' attribute", .{});
                type_name = attr;
            } else if (std.mem.eql(u8, key, "name")) {
                if (name != null) return self.failAt(key_line, key_col, "duplicate 'name' attribute", .{});
                name = attr;
            } else if (std.mem.eql(u8, key, "parent")) {
                if (parent != null) return self.failAt(key_line, key_col, "duplicate 'parent' attribute", .{});
                parent = attr;
            } else if (std.mem.eql(u8, key, "instance")) {
                if (instance != null) return self.failAt(key_line, key_col, "duplicate 'instance' attribute", .{});
                if (attr.len == 0) return self.failAt(key_line, key_col, "'instance' cannot be empty", .{});
                instance = attr;
            } else {
                return self.failAt(key_line, key_col, "unknown node attribute '{s}'", .{key});
            }
        }

        try self.expectLineEnd();

        // A type is required only when the section creates a node outright. An
        // instance takes its type from the scene it instances, and a section
        // with neither is an override of a node that already exists — giving
        // either one a type would be stating something the file cannot honour.
        if (instance != null and type_name != null) {
            return self.failAt(header_line, 1, "a node cannot have both 'type' and 'instance'", .{});
        }
        const resolved_type = type_name orelse "";
        const resolved_name = name orelse
            return self.failAt(header_line, 1, "node is missing a 'name' attribute", .{});
        if (resolved_name.len == 0) {
            return self.failAt(header_line, 1, "node name cannot be empty", .{});
        }
        if (std.mem.indexOfScalar(u8, resolved_name, '/') != null) {
            return self.failAt(header_line, 1, "node name '{s}' cannot contain '/'", .{resolved_name});
        }

        const properties = try self.parseProperties();

        // The root of a scene has to create something; an override with no
        // parent has nothing to override.
        if (resolved_type.len == 0 and instance == null and parent == null) {
            return self.failAt(header_line, 1, "node is missing a 'type' attribute", .{});
        }

        return .{
            .type_name = resolved_type,
            .name = resolved_name,
            .parent = parent,
            .instance = instance,
            .line = header_line,
            .properties = properties,
        };
    }

    fn parseProperties(self: *Parser) Error![]const Property {
        var props: std.ArrayList(Property) = .empty;

        while (true) {
            self.skipFiller();
            if (self.atEnd() or self.peek() == '[') break;

            const line = self.line;
            const component = try self.readIdent("component name");
            if (self.peek() != '/') {
                return self.fail("expected '/' after component '{s}'", .{component});
            }
            _ = self.advance();
            const field = try self.readIdent("field name");

            self.skipInlineSpace();
            if (self.peek() != '=') {
                return self.fail("expected '=' after '{s}/{s}'", .{ component, field });
            }
            _ = self.advance();
            self.skipInlineSpace();

            const v = try self.parseValue();
            try self.expectLineEnd();

            try props.append(self.arena, .{
                .component = component,
                .field = field,
                .value = v,
                .line = line,
            });
        }
        return props.items;
    }

    fn readIdent(self: *Parser, what: []const u8) Error![]const u8 {
        const start = self.pos;
        while (!self.atEnd()) {
            const c = self.peek();
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                _ = self.advance();
            } else break;
        }
        if (self.pos == start) {
            if (self.atEnd()) return self.fail("expected {s}, found end of file", .{what});
            return self.fail("expected {s}, found '{c}'", .{ what, self.peek() });
        }
        return self.src[start..self.pos];
    }

    fn readString(self: *Parser) Error![]const u8 {
        if (self.peek() != '"') {
            if (self.atEnd()) return self.fail("expected a quoted string, found end of file", .{});
            return self.fail("expected a quoted string, found '{c}'", .{self.peek()});
        }
        _ = self.advance();

        var out: std.ArrayList(u8) = .empty;
        while (true) {
            if (self.atEnd() or self.peek() == '\n') {
                return self.fail("unterminated string", .{});
            }
            const c = self.advance();
            if (c == '"') break;
            if (c != '\\') {
                try out.append(self.arena, c);
                continue;
            }
            if (self.atEnd()) return self.fail("unterminated escape sequence", .{});
            const esc = self.advance();
            try out.append(self.arena, switch (esc) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                '"' => '"',
                '\\' => '\\',
                else => return self.fail("unknown escape '\\{c}'", .{esc}),
            });
        }
        return out.items;
    }

    fn parseValue(self: *Parser) Error!Value {
        const c = self.peek();

        if (c == '"') return .{ .string = try self.readString() };
        if (c == '(') return self.parseTuple();
        if (c == '-' or std.ascii.isDigit(c)) return self.parseNumber();

        if (std.ascii.isAlphabetic(c)) {
            const word_col = self.column();
            const word = try self.readIdent("value");
            if (std.mem.eql(u8, word, "true")) return .{ .bool = true };
            if (std.mem.eql(u8, word, "false")) return .{ .bool = false };
            if (std.mem.eql(u8, word, "asset")) return self.parseAsset();
            if (std.mem.eql(u8, word, "path")) return self.parsePath();
            return self.failAt(self.line, word_col, "unknown value '{s}'", .{word});
        }

        if (self.atEnd() or c == '\n') return self.fail("expected a value", .{});
        return self.fail("expected a value, found '{c}'", .{c});
    }

    fn parseCall(self: *Parser, name: []const u8) Error![]const u8 {
        self.skipInlineSpace();
        if (self.peek() != '(') return self.fail("expected '(' after '{s}'", .{name});
        _ = self.advance();
        self.skipInlineSpace();
        const inner = try self.readString();
        self.skipInlineSpace();
        if (self.peek() != ')') return self.fail("expected ')' to close '{s}('", .{name});
        _ = self.advance();
        return inner;
    }

    fn parseAsset(self: *Parser) Error!Value {
        const col = self.column();
        const text = try self.parseCall("asset");
        const id = assets.AssetId.parse(text) catch
            return self.failAt(self.line, col, "'{s}' is not a valid asset id", .{text});
        return .{ .asset = id };
    }

    fn parsePath(self: *Parser) Error!Value {
        const col = self.column();
        const text = try self.parseCall("path");
        if (text.len == 0) return self.failAt(self.line, col, "node path cannot be empty", .{});
        return .{ .path = text };
    }

    fn parseTuple(self: *Parser) Error!Value {
        const open_col = self.column();
        _ = self.advance(); // '('

        var items: [4]f64 = @splat(0);
        var count: usize = 0;

        while (true) {
            self.skipInlineSpace();
            if (count == 4) return self.failAt(self.line, open_col, "a tuple holds at most 4 numbers", .{});

            const v = try self.parseNumber();
            items[count] = switch (v) {
                .int => |i| @floatFromInt(i),
                .float => |f| f,
                else => unreachable,
            };
            count += 1;

            self.skipInlineSpace();
            if (self.peek() == ',') {
                _ = self.advance();
                continue;
            }
            if (self.peek() == ')') {
                _ = self.advance();
                break;
            }
            if (self.atEnd() or self.peek() == '\n') {
                return self.failAt(self.line, open_col, "unterminated tuple", .{});
            }
            return self.fail("expected ',' or ')' in tuple, found '{c}'", .{self.peek()});
        }

        if (count < 2) return self.failAt(self.line, open_col, "a tuple needs at least 2 numbers", .{});
        return .{ .tuple = .init(items[0..count]) };
    }

    fn parseNumber(self: *Parser) Error!Value {
        const start = self.pos;
        const start_col = self.column();

        if (self.peek() == '-' or self.peek() == '+') _ = self.advance();

        var is_float = false;
        while (!self.atEnd()) {
            const c = self.peek();
            if (std.ascii.isDigit(c)) {
                _ = self.advance();
            } else if (c == '.') {
                is_float = true;
                _ = self.advance();
            } else if (c == 'e' or c == 'E') {
                is_float = true;
                _ = self.advance();
                if (self.peek() == '-' or self.peek() == '+') _ = self.advance();
            } else break;
        }

        const text = self.src[start..self.pos];
        if (text.len == 0 or (text.len == 1 and (text[0] == '-' or text[0] == '+'))) {
            return self.failAt(self.line, start_col, "expected a number", .{});
        }

        if (!is_float) {
            if (std.fmt.parseInt(i64, text, 10)) |i| {
                return .{ .int = i };
            } else |_| {
                // Falls through to the float path, so a value too large for an
                // i64 still loads rather than failing outright.
            }
        }

        const f = std.fmt.parseFloat(f64, text) catch
            return self.failAt(self.line, start_col, "'{s}' is not a number", .{text});
        return .{ .float = f };
    }
};

const testing = std.testing;

fn parseOk(source: []const u8) !Document {
    var diag: Diagnostic = .{};
    return parse(testing.allocator, source, &diag) catch |err| {
        std.debug.print("unexpected parse failure: {d}:{d}: {s}\n", .{
            diag.line, diag.column, diag.message(),
        });
        return err;
    };
}

fn expectFailure(source: []const u8, expected_line: u32, needle: []const u8) !void {
    var diag: Diagnostic = .{};
    const result = parse(testing.allocator, source, &diag);
    if (result) |*doc| {
        var d = doc.*;
        d.deinit();
        std.debug.print("expected a parse failure for:\n{s}\n", .{source});
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expectEqual(Error.InvalidScene, err);
        try testing.expectEqual(expected_line, diag.line);
        if (std.mem.indexOf(u8, diag.message(), needle) == null) {
            std.debug.print("message \"{s}\" does not mention \"{s}\"\n", .{ diag.message(), needle });
            return error.TestUnexpectedResult;
        }
        try testing.expect(diag.column > 0);
    }
}

test "a minimal scene parses" {
    var doc = try parseOk(
        \\[node type="Node2D" name="Root"]
    );
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 1), doc.nodes.len);
    try testing.expectEqualStrings("Node2D", doc.nodes[0].type_name);
    try testing.expectEqualStrings("Root", doc.nodes[0].name);
    try testing.expect(doc.nodes[0].parent == null);
    try testing.expectEqual(@as(usize, 0), doc.nodes[0].properties.len);
}

test "the README's example parses" {
    var doc = try parseOk(
        \\[node type="Node2D" name="Root"]
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\transform2d/position = (0, 32)
        \\sprite/texture = asset("a3f9e2c1")
    );
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 2), doc.nodes.len);

    const player = doc.nodes[1];
    try testing.expectEqualStrings("Sprite2D", player.type_name);
    try testing.expectEqualStrings("Player", player.name);
    try testing.expectEqualStrings(".", player.parent.?);
    try testing.expectEqual(@as(usize, 2), player.properties.len);

    try testing.expectEqualStrings("transform2d", player.properties[0].component);
    try testing.expectEqualStrings("position", player.properties[0].field);
    try testing.expectEqualSlices(f64, &.{ 0, 32 }, player.properties[0].value.tuple.slice());

    try testing.expectEqualStrings("sprite", player.properties[1].component);
    try testing.expectEqual(
        try assets.AssetId.parse("a3f9e2c1"),
        player.properties[1].value.asset,
    );
}

test "every value kind parses" {
    var doc = try parseOk(
        \\[node type="Node" name="N"]
        \\c/yes = true
        \\c/no = false
        \\c/count = -42
        \\c/ratio = 0.25
        \\c/exp = 1.5e3
        \\c/text = "hi there"
        \\c/two = (1, 2)
        \\c/three = (1, 2, 3)
        \\c/four = (0, 0, 0, 1)
        \\c/tex = asset("ff01")
        \\c/target = path("../Player")
    );
    defer doc.deinit();

    const p = doc.nodes[0].properties;
    try testing.expectEqual(true, p[0].value.bool);
    try testing.expectEqual(false, p[1].value.bool);
    try testing.expectEqual(@as(i64, -42), p[2].value.int);
    try testing.expectEqual(@as(f64, 0.25), p[3].value.float);
    try testing.expectEqual(@as(f64, 1500), p[4].value.float);
    try testing.expectEqualStrings("hi there", p[5].value.string);
    try testing.expectEqual(@as(u8, 2), p[6].value.tuple.len);
    try testing.expectEqual(@as(u8, 3), p[7].value.tuple.len);
    try testing.expectEqual(@as(u8, 4), p[8].value.tuple.len);
    try testing.expectEqual(try assets.AssetId.parse("ff01"), p[9].value.asset);
    try testing.expectEqualStrings("../Player", p[10].value.path);
}

test "comments and blank lines are ignored" {
    var doc = try parseOk(
        \\# leading comment
        \\
        \\[node type="Node" name="A"]   # trailing on a header
        \\  # indented comment
        \\c/x = 1  # trailing on a property
        \\
        \\
        \\[node type="Node" name="B" parent="."]
    );
    defer doc.deinit();

    try testing.expectEqual(@as(usize, 2), doc.nodes.len);
    try testing.expectEqual(@as(usize, 1), doc.nodes[0].properties.len);
    try testing.expectEqual(@as(i64, 1), doc.nodes[0].properties[0].value.int);
}

test "string escapes decode" {
    var doc = try parseOk(
        \\[node type="Node" name="N"]
        \\c/s = "a\"b\\c\nd\te"
    );
    defer doc.deinit();
    try testing.expectEqualStrings("a\"b\\c\nd\te", doc.nodes[0].properties[0].value.string);
}

test "line numbers are recorded for nodes and properties" {
    var doc = try parseOk(
        \\
        \\[node type="Node" name="A"]
        \\c/x = 1
        \\c/y = 2
        \\
        \\[node type="Node" name="B" parent="."]
    );
    defer doc.deinit();

    try testing.expectEqual(@as(u32, 2), doc.nodes[0].line);
    try testing.expectEqual(@as(u32, 3), doc.nodes[0].properties[0].line);
    try testing.expectEqual(@as(u32, 4), doc.nodes[0].properties[1].line);
    try testing.expectEqual(@as(u32, 6), doc.nodes[1].line);
}

test "syntax errors report a useful line and message" {
    try expectFailure("c/x = 1\n", 1, "expected a [node ...] header");
    try expectFailure("[thing name=\"A\"]\n", 1, "unknown section kind");
    try expectFailure("[node name=\"A\"]\n", 1, "missing a 'type'");
    try expectFailure("[node type=\"Node\"]\n", 1, "missing a 'name'");
    try expectFailure("[node type=\"Node\" name=\"\"]\n", 1, "cannot be empty");
    try expectFailure("[node type=\"Node\" name=\"a/b\"]\n", 1, "cannot contain '/'");
    try expectFailure("[node type=\"Node\" name=\"A\" colour=\"red\"]\n", 1, "unknown node attribute");
    try expectFailure("[node type=\"Node\" type=\"Node\" name=\"A\"]\n", 1, "duplicate 'type'");
    try expectFailure("[node type=\"Node\" name=\"A\"\n", 1, "unterminated");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nx = 1\n", 2, "expected '/'");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x 1\n", 2, "expected '='");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = \n", 2, "expected a value");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = nope\n", 2, "unknown value");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = \"oops\n", 2, "unterminated string");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = \"a\\q\"\n", 2, "unknown escape");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = (1)\n", 2, "at least 2");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = (1, 2, 3, 4, 5)\n", 2, "at most 4");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = (1, 2\n", 2, "unterminated tuple");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = asset(\"zz\")\n", 2, "not a valid asset id");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = path(\"\")\n", 2, "cannot be empty");
    try expectFailure("[node type=\"Node\" name=\"A\"]\nc/x = 1 junk\n", 2, "unexpected 'j'");
}

test "errors on later lines report the later line" {
    try expectFailure(
        \\[node type="Node" name="A"]
        \\c/x = 1
        \\
        \\[node type="Node" name="B" parent="."]
        \\c/y = %
        \\
    , 5, "expected a value");
}

test "writing then parsing gives the same document" {
    const source =
        \\[node type="Node2D" name="Root"]
        \\transform2d/position = (1.5, -2)
        \\
        \\[node type="Sprite2D" name="Player" parent="."]
        \\sprite/texture = asset("a3f9e2c1")
        \\sprite/visible = false
        \\label/text = "with \"quotes\" and \\ slashes"
        \\follow/target = path("../Root")
        \\
    ;

    var first = try parseOk(source);
    defer first.deinit();

    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&first, &w);
    const printed = w.buffered();

    // The canonical form is exactly what was written by hand here.
    try testing.expectEqualStrings(source, printed);

    // And it survives another round.
    var second = try parseOk(printed);
    defer second.deinit();

    try testing.expectEqual(first.nodes.len, second.nodes.len);
    for (first.nodes, second.nodes) |a, b| {
        try testing.expectEqualStrings(a.type_name, b.type_name);
        try testing.expectEqualStrings(a.name, b.name);
        try testing.expectEqual(a.parent == null, b.parent == null);
        try testing.expectEqual(a.properties.len, b.properties.len);
    }
}

test "an empty file is a valid empty document" {
    for ([_][]const u8{ "", "\n\n", "# just a comment\n", "   \n\t\n" }) |source| {
        var doc = try parseOk(source);
        defer doc.deinit();
        try testing.expectEqual(@as(usize, 0), doc.nodes.len);
    }
}

test "CRLF line endings parse" {
    var doc = try parseOk("[node type=\"Node\" name=\"A\"]\r\nc/x = 1\r\n");
    defer doc.deinit();
    try testing.expectEqual(@as(usize, 1), doc.nodes.len);
    try testing.expectEqual(@as(i64, 1), doc.nodes[0].properties[0].value.int);
}
