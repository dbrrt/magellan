//! A schema to walk through, from the entry points into fields and types.

const std = @import("std");
const zui = @import("zui");
const schemas = @import("graphql_schema.zig");
const theme = @import("theme.zig");
const Schema = schemas.Schema;
const Type = schemas.Type;
const Field = schemas.Field;
const Allocator = std.mem.Allocator;

pub const Place = @import("graphql_insert.zig").Place;

const Page = union(enum) { start, type: *const Type, field: Place };

const Row = struct {
    text: []const u8,
    style: zui.Style = theme.docs_text,
    /// Where enter leads. Rows that lead nowhere are only read.
    to: ?Page = null,
};

/// More results than this help nobody.
const max_results = 500;

pub const Docs = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    schema: ?*const Schema = null,
    /// How the user got here. The last one is shown.
    path: std.ArrayList(Step) = .empty,
    search: zui.TextInput,

    /// Lives in `arena`, made for `width` and the text in `searched`.
    rows: []const Row = &.{},
    width: u16 = 0,
    searched: []const u8 = "",
    stale: bool = true,
    height: u16 = 1,
    top: usize = 0,
    cursor: usize = 0,

    const Step = struct { page: Page, cursor: usize = 0, top: usize = 0 };

    pub fn init(gpa: Allocator) Docs {
        return .{ .gpa = gpa, .arena = .init(gpa), .search = .init(gpa) };
    }

    pub fn deinit(self: *Docs) void {
        self.path.deinit(self.gpa);
        self.search.deinit();
        self.arena.deinit();
    }

    /// Starts over with another schema. The old one is not needed any more.
    pub fn show(self: *Docs, schema: ?*const Schema) void {
        self.schema = schema;
        self.path.clearRetainingCapacity();
        self.search.clear();
        self.turn(0, 0);
    }

    /// Opens the page of a field, with its type one step back.
    pub fn openField(self: *Docs, place: Place) !void {
        self.search.clear();
        self.path.clearRetainingCapacity();
        try self.path.appendSlice(self.gpa, &.{ .{ .page = .{ .type = place.on } }, .{ .page = .{ .field = place } } });
        self.turn(0, 0);
    }

    fn turn(self: *Docs, cursor: usize, top: usize) void {
        _ = self.arena.reset(.retain_capacity);
        self.rows = &.{};
        self.searched = "";
        self.stale = true;
        self.cursor = cursor;
        self.top = top;
    }

    fn page(self: *const Docs) Page {
        return if (self.path.getLastOrNull()) |step| step.page else .start;
    }

    /// Goes to the page before this one. Returns whether there was one.
    pub fn back(self: *Docs) bool {
        if (self.search.text().len > 0) {
            self.search.clear();
            self.turn(0, 0);
            return true;
        }
        const left = self.path.pop() orelse return false;
        self.turn(left.cursor, left.top);
        return true;
    }

    fn enter(self: *Docs) !void {
        if (self.cursor >= self.rows.len) return;
        const to = self.rows[self.cursor].to orelse return;
        // Going back from a result leads to where the search began.
        const searching = self.search.text().len > 0;
        try self.path.append(self.gpa, .{
            .page = to,
            .cursor = if (searching) 0 else self.cursor,
            .top = if (searching) 0 else self.top,
        });
        self.search.clear();
        self.turn(0, 0);
    }

    /// The field that is selected, or else the one the page is about.
    pub fn picked(self: *const Docs) ?Place {
        if (self.cursor < self.rows.len) if (self.rows[self.cursor].to) |to| if (to == .field) return to.field;
        return if (self.page() == .field and self.search.text().len == 0) self.page().field else null;
    }

    pub fn handleKey(self: *Docs, key: zui.Key) !bool {
        try self.build(self.width);
        const step: isize = self.height;
        switch (key.code) {
            .enter, .right => try self.enter(),
            .up => self.move(-1),
            .down => self.move(1),
            .page_up => self.move(-step),
            .page_down => self.move(step),
            .home => self.moveToEnd(.first),
            .end => self.moveToEnd(.last),
            .char => |c| if (key.mods.ctrl or key.mods.alt) return false else switch (c) {
                'k' => self.move(-1),
                'j' => self.move(1),
                'g' => self.moveToEnd(.first),
                'G' => self.moveToEnd(.last),
                else => return false,
            },
            else => return false,
        }
        return true;
    }

    /// Moves to a row that leads somewhere, or scrolls if there is none.
    fn move(self: *Docs, by: isize) void {
        if (self.rows.len == 0) return;
        const last: isize = @intCast(self.rows.len - 1);
        var at = std.math.clamp(@as(isize, @intCast(self.cursor)) + by, 0, last);
        const direction: isize = if (by < 0) -1 else 1;
        while (at >= 0 and at <= last) : (at += direction) if (self.rows[@intCast(at)].to != null) {
            self.cursor = @intCast(at);
            // The text above the first one can only be reached this way.
            if (self.isFirst()) self.top = 0;
            return self.reveal();
        };
        self.top = @intCast(std.math.clamp(@as(isize, @intCast(self.top)) + by, 0, @as(isize, @intCast(self.maxTop()))));
    }

    fn moveToEnd(self: *Docs, end: enum { first, last }) void {
        for (self.rows, 0..) |row, i| if (row.to != null) {
            self.cursor = i;
            if (end == .first) break;
        };
        self.top = if (end == .first) 0 else self.maxTop();
    }

    fn isFirst(self: *const Docs) bool {
        for (self.rows[0..self.cursor]) |row| if (row.to != null) return false;
        return true;
    }

    fn maxTop(self: *const Docs) usize {
        return self.rows.len -| self.height;
    }

    fn reveal(self: *Docs) void {
        if (self.cursor < self.top) self.top = self.cursor;
        if (self.cursor >= self.top + self.height) self.top = self.cursor + 1 - self.height;
        self.top = @min(self.top, self.maxTop());
    }

    /// What the title of the panel says.
    pub fn title(self: *const Docs, buf: []u8) []const u8 {
        return switch (self.page()) {
            .start => "schema",
            .type => |t| t.name,
            .field => |f| std.fmt.bufPrint(buf, "{s}.{s}", .{ f.on.name, f.field.name }) catch f.field.name,
        };
    }

    pub fn render(self: *Docs, area: zui.Rect, buf: *zui.Buffer, focused: bool) !void {
        const height = @max(area.height, 1);
        const resized = height != self.height;
        self.height = height;
        try self.build(area.width);
        self.top = @min(self.top, self.maxTop());
        if (resized and self.rows.len > 0 and !self.isFirst()) self.reveal();
        for (self.rows[self.top..], 0..) |row, i| {
            if (i == area.height) break;
            const y = area.y + @as(u16, @intCast(i));
            const selected = focused and row.to != null and self.top + i == self.cursor;
            const style = if (selected) theme.cursor(row.style) else row.style;
            if (selected) buf.fill(.init(area.x, y, area.width, 1), " ", style);
            _ = buf.setString(area.x, y, row.text, area.width, style);
        }
    }

    fn build(self: *Docs, width: u16) !void {
        const typed = self.search.text();
        if (!self.stale and width == self.width and std.mem.eql(u8, typed, self.searched)) return;
        const schema = self.schema orelse return;
        if (!std.mem.eql(u8, typed, self.searched)) {
            self.cursor = 0;
            self.top = 0;
        }
        const resized = width != self.width and !self.stale;
        self.turn(self.cursor, self.top);
        const arena = self.arena.allocator();
        var writer: Rows = .{ .arena = arena, .schema = schema, .width = @max(width, 1) };
        if (typed.len > 0) try writer.results(typed) else switch (self.page()) {
            .start => try writer.start(),
            .type => |t| try writer.aboutType(t),
            .field => |f| try writer.aboutField(f),
        }
        self.searched = try arena.dupe(u8, typed);
        self.rows = writer.rows.items;
        self.width = width;
        self.stale = false;
        self.cursor = @min(self.cursor, self.rows.len -| 1);
        // Texts wrap in other places now, so the row is somewhere else.
        if (resized or (self.rows.len > 0 and self.rows[self.cursor].to == null)) {
            self.cursor = for (self.rows, 0..) |row, i| {
                if (row.to != null) break i;
            } else 0;
        }
    }
};

const Rows = struct {
    arena: Allocator,
    schema: *const Schema,
    width: u16,
    rows: std.ArrayList(Row) = .empty,

    fn add(self: *Rows, row: Row) Allocator.Error!void {
        try self.rows.append(self.arena, row);
    }

    fn print(self: *Rows, style: zui.Style, to: ?Page, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try self.add(.{ .text = try std.fmt.allocPrint(self.arena, fmt, args), .style = style, .to = to });
    }

    fn paragraph(self: *Rows, text: []const u8, style: zui.Style) Allocator.Error!void {
        if (text.len == 0) return;
        var lines = zui.text.wrap(text, self.width);
        while (lines.next()) |line| try self.add(.{ .text = line, .style = style });
        try self.add(.{ .text = "" });
    }

    fn heading(self: *Rows, text: []const u8) Allocator.Error!void {
        if (self.rows.getLastOrNull()) |last| if (last.text.len > 0) try self.add(.{ .text = "" });
        try self.add(.{ .text = text, .style = theme.docs_heading });
    }

    fn typeRow(self: *Rows, name: []const u8) Allocator.Error!void {
        const t = self.schema.find(name);
        try self.print(theme.docs_link, if (t) |known| .{ .type = known } else null, "  {s}", .{name});
    }

    fn fieldRow(self: *Rows, on: *const Type, field: *const Field) Allocator.Error!void {
        const style = if (field.deprecated != null) theme.hint else theme.docs_link;
        try self.print(style, .{ .field = .{ .on = on, .field = field } }, "  {f}", .{field.*});
    }

    fn start(self: *Rows) Allocator.Error!void {
        try self.heading("Entry points");
        for ([_]?*const Type{ self.schema.query, self.schema.mutation, self.schema.subscription }) |root|
            if (root) |t| try self.typeRow(t.name);
        try self.heading("Types");
        for (self.schema.types) |*t| {
            if (t == self.schema.query or t == self.schema.mutation or t == self.schema.subscription) continue;
            if (!std.mem.startsWith(u8, t.name, "__")) try self.typeRow(t.name);
        }
    }

    fn aboutType(self: *Rows, t: *const Type) Allocator.Error!void {
        try self.print(theme.docs_heading, null, "{s} {s}", .{ switch (t.kind) {
            .SCALAR => "scalar",
            .OBJECT => "type",
            .INTERFACE => "interface",
            .UNION => "union",
            .ENUM => "enum",
            .INPUT_OBJECT => "input",
        }, t.name });
        try self.paragraph(t.description, theme.docs_text);
        if (t.fields.len > 0) try self.heading("Fields");
        for (t.fields) |*f| try self.fieldRow(t, f);
        if (t.inputs.len > 0) try self.heading("Fields");
        try self.inputs(t.inputs);
        if (t.values.len > 0) try self.heading("Values");
        for (t.values) |v| {
            try self.print(if (v.deprecated != null) theme.hint else theme.docs_value, null, "  {s}", .{v.name});
            try self.note(v.description);
            if (v.deprecated) |reason| try self.deprecated(reason);
        }
        if (t.interfaces.len > 0) try self.heading("Implements");
        for (t.interfaces) |name| try self.typeRow(name);
        if (t.possible.len > 0) try self.heading("Can be");
        for (t.possible) |name| try self.typeRow(name);
    }

    fn aboutField(self: *Rows, place: Place) Allocator.Error!void {
        try self.print(theme.docs_heading, null, "{s}", .{place.field.name});
        if (place.field.deprecated) |reason| try self.deprecated(reason);
        try self.paragraph(place.field.description, theme.docs_text);
        try self.heading("Type");
        const t = self.schema.find(place.field.type.base());
        try self.print(theme.docs_link, if (t) |known| .{ .type = known } else null, "  {f}", .{place.field.type.*});
        if (place.field.arguments.len > 0) try self.heading("Arguments");
        try self.inputs(place.field.arguments);
    }

    fn inputs(self: *Rows, known: []const schemas.Input) Allocator.Error!void {
        for (known) |input| {
            const t = self.schema.find(input.type.base());
            try self.print(theme.docs_link, if (t) |found| .{ .type = found } else null, "  {f}", .{input});
            try self.note(input.description);
        }
    }

    /// A description below the row it belongs to.
    fn note(self: *Rows, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        var lines = zui.text.wrap(text, @max(self.width -| 4, 1));
        while (lines.next()) |line| try self.print(theme.docs_text, null, "    {s}", .{line});
    }

    fn deprecated(self: *Rows, reason: []const u8) Allocator.Error!void {
        const text = try std.fmt.allocPrint(self.arena, "Deprecated. {s}", .{reason});
        var lines = zui.text.wrap(text, @max(self.width -| 4, 1));
        while (lines.next()) |line| try self.print(theme.row_redirect, null, "    {s}", .{line});
    }

    fn results(self: *Rows, needle: []const u8) Allocator.Error!void {
        for (self.schema.types) |*t| {
            if (std.mem.startsWith(u8, t.name, "__") or std.ascii.indexOfIgnoreCase(t.name, needle) == null) continue;
            if (self.rows.items.len == max_results) return;
            try self.typeRow(t.name);
        }
        for (self.schema.types) |*t| if (!std.mem.startsWith(u8, t.name, "__")) for (t.fields) |*f| {
            if (std.ascii.indexOfIgnoreCase(f.name, needle) == null) continue;
            if (self.rows.items.len == max_results) return;
            try self.print(theme.docs_link, .{ .field = .{ .on = t, .field = f } }, "  {s}.{f}", .{ t.name, f.* });
        };
        if (self.rows.items.len == 0) try self.add(.{ .text = "Nothing matches.", .style = theme.hint });
    }
};
