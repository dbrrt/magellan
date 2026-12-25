//! What the GraphQL editor knows beyond the text in it: the schema of the
//! server, suggestions, problems and the docs.

const std = @import("std");
const zui = @import("zui");
const request = @import("request.zig");
const query = @import("graphql_query.zig");
const insertion = @import("graphql_insert.zig");
const completion = @import("graphql_complete.zig");
const checking = @import("graphql_check.zig");
const theme = @import("theme.zig");
const Schema = @import("graphql_schema.zig").Schema;
const Docs = @import("graphql_docs.zig").Docs;
const Allocator = std.mem.Allocator;
const Rect = zui.Rect;

/// Longer queries are not colored or checked, to keep typing fast.
const max_text = 256 * 1024;
const popup_rows = 8;

pub const Workspace = struct {
    gpa: Allocator,
    io: std.Io,

    /// Says which server the schema is from, and how it was asked. Null before
    /// the first time.
    source: ?u64 = null,
    job: ?*request.Job = null,
    schema_arena: std.heap.ArenaAllocator,
    schema: ?Schema = null,
    /// Why there is no schema, or an empty text.
    message: []const u8 = "",
    message_buffer: [96]u8 = undefined,

    docs: Docs,
    show_docs: bool = false,

    popup_arena: std.heap.ArenaAllocator,
    popup: ?Popup = null,
    /// Where the suggestions were drawn, without the border, and the first one.
    popup_area: Rect = .{},
    popup_first: usize = 0,

    check_arena: std.heap.ArenaAllocator,
    problems: []const query.Problem = &.{},
    /// Of what the problems are about.
    checked: u64 = 0,

    const Popup = struct {
        from: usize,
        items: []const completion.Item,
        selected: usize = 0,
        /// Enter only picks an item after choosing it, so it still starts a
        /// new line while typing.
        chosen: bool = false,
    };

    pub fn init(gpa: Allocator, io: std.Io) Workspace {
        return .{
            .gpa = gpa,
            .io = io,
            .schema_arena = .init(gpa),
            .docs = .init(gpa),
            .popup_arena = .init(gpa),
            .check_arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Workspace) void {
        if (self.job) |job| job.destroy();
        self.docs.deinit();
        self.schema_arena.deinit();
        self.popup_arena.deinit();
        self.check_arena.deinit();
    }

    // --- schema -----------------------------------------------------------

    /// Asks the server for its schema, unless that was done already for the
    /// same URL, headers and credentials.
    pub fn fetch(self: *Workspace, draft: request.Draft, context: request.Context) void {
        const source = sourceOf(draft, context);
        if (self.source == source) return;
        self.source = source;
        if (self.job) |job| job.destroy();
        self.job = null;
        self.forget();
        var question = context;
        question.raw_schema = true;
        self.job = request.Job.start(self.gpa, self.io, .{
            .method = .GRAPHQL,
            .url = draft.url,
            .headers = draft.headers,
            .auth = draft.auth,
        }, question) catch |err| {
            self.message = request.describe(err);
            return;
        };
    }

    /// Asks again the next time the schema is needed.
    pub fn reload(self: *Workspace) void {
        self.source = null;
    }

    fn sourceOf(draft: request.Draft, context: request.Context) u64 {
        var hash: std.hash.Wyhash = .init(0);
        for ([_][]const u8{ draft.url, draft.headers, @tagName(draft.auth.type) }) |part| addPart(&hash, part);
        inline for (@TypeOf(draft.auth).texts) |field| addPart(&hash, @field(draft.auth, field));
        for (context.variables) |v| {
            addPart(&hash, v.name);
            addPart(&hash, v.value);
        }
        return hash.final();
    }

    fn addPart(hash: *std.hash.Wyhash, part: []const u8) void {
        hash.update(std.mem.asBytes(&part.len));
        hash.update(part);
    }

    fn forget(self: *Workspace) void {
        self.docs.show(null);
        self.closePopup();
        self.schema = null;
        self.message = "";
        _ = self.schema_arena.reset(.free_all);
        self.checked = 0;
    }

    /// Picks up a schema that has arrived.
    pub fn collect(self: *Workspace) void {
        const job = self.job orelse return;
        if (!job.isDone()) return;
        defer {
            job.destroy();
            self.job = null;
            self.checked = 0;
        }
        const response = job.outcome catch |err| {
            self.message = request.describe(err);
            return;
        };
        if (response.status >= 300 or response.truncated) {
            self.message = if (response.truncated)
                "The schema is too large."
            else
                std.fmt.bufPrint(&self.message_buffer, "The server answered with status {d}.", .{response.status}) catch unreachable;
            return;
        }
        self.schema = Schema.parse(self.schema_arena.allocator(), response.body) catch |err| {
            self.message = switch (err) {
                error.OutOfMemory => "Out of memory.",
                error.NoSchema => "The server does not share its schema.",
            };
            return;
        };
        self.docs.show(&self.schema.?);
    }

    // --- problems ---------------------------------------------------------

    pub fn check(self: *Workspace, text: []const u8, variables: []const u8, operation: []const u8) void {
        var hash: std.hash.Wyhash = .init(1);
        for ([_][]const u8{ text, variables, operation }) |part| addPart(&hash, part);
        const now = hash.final();
        if (now == self.checked) return;
        self.checked = now;
        self.problems = &.{};
        _ = self.check_arena.reset(.retain_capacity);
        if (text.len > max_text) return;
        self.problems = checking.check(self.check_arena.allocator(), if (self.schema) |*s| s else null, text, variables, operation) catch &.{};
    }

    /// The one at the cursor, or else the first.
    pub fn problemAt(self: *const Workspace, cursor: usize) ?query.Problem {
        for (self.problems) |p| if (cursor >= p.at and cursor <= p.at + p.len) return p;
        return if (self.problems.len > 0) self.problems[0] else null;
    }

    // --- suggestions ------------------------------------------------------

    pub fn closePopup(self: *Workspace) void {
        self.popup = null;
        _ = self.popup_arena.reset(.retain_capacity);
    }

    fn suggest(self: *Workspace, editor: *const zui.TextArea, asked: bool) !void {
        self.closePopup();
        const schema = if (self.schema) |*s| s else return;
        const text = editor.text();
        if (text.len > max_text) return;
        const found = try completion.complete(self.popup_arena.allocator(), schema, text, editor.cursor) orelse return;
        if (found.items.len == 0) return;
        // A word that is finished needs no help.
        const word = text[found.from..editor.cursor];
        if (!asked and found.items.len == 1 and std.mem.eql(u8, found.items[0].label, word)) return;
        self.popup = .{ .from = found.from, .items = found.items };
    }

    /// Edits the query. Returns whether the key was used.
    pub fn queryKey(self: *Workspace, editor: *zui.TextArea, key: zui.Key) !bool {
        if (key.matches(' ', .{ .ctrl = true })) {
            try self.suggest(editor, true);
            return true;
        }
        if (self.popup) |*popup| {
            const last = popup.items.len - 1;
            const down = key.is(.down) or key.matches('n', .{ .ctrl = true });
            const up = key.is(.up) or key.matches('p', .{ .ctrl = true });
            if (down or up) {
                popup.selected = if (down)
                    if (popup.selected == last) 0 else popup.selected + 1
                else if (popup.selected == 0) last else popup.selected - 1;
                popup.chosen = true;
                return true;
            }
            if (key.is(.escape)) {
                self.closePopup();
                return true;
            }
            if ((key.is(.tab) and !key.mods.shift) or (key.is(.enter) and popup.chosen)) {
                try self.accept(editor);
                return true;
            }
        } else if (key.matches('n', .{ .ctrl = true })) {
            try self.suggest(editor, true);
            return true;
        }
        const open = self.popup != null;
        if (!try editor.handleKey(key)) return false;
        const starts = key.is(.char) and !key.mods.ctrl and switch (key.code.char) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '$', '@' => true,
            else => false,
        };
        const shrinks = open and key.is(.backspace) and editor.cursor > 0 and query.isNamePart(editor.text()[editor.cursor - 1]);
        if (starts or shrinks) try self.suggest(editor, false) else self.closePopup();
        return true;
    }

    /// Writes the selected suggestion.
    fn accept(self: *Workspace, editor: *zui.TextArea) !void {
        const popup = self.popup orelse return;
        const item = popup.items[popup.selected];
        const from = popup.from;
        // The cursor can be in the middle of a word, which goes as a whole.
        var end = editor.cursor;
        while (end < editor.text().len and query.isNamePart(editor.text()[end])) end += 1;
        // An argument that has its colon already keeps that one.
        const rest = std.mem.trimStart(u8, editor.text()[end..], " ");
        const new = if (std.mem.startsWith(u8, rest, ":")) std.mem.trimEnd(u8, item.text(), ": ") else item.text();
        try editor.value.replaceRange(editor.allocator, from, end - from, new);
        editor.cursor = from + new.len - item.back;
        self.closePopup();
    }

    /// Takes the suggestion that is clicked. Returns whether there is one.
    pub fn clickPopup(self: *Workspace, editor: *zui.TextArea, at: zui.Position) !bool {
        const popup = if (self.popup) |*p| p else return false;
        if (!self.popup_area.contains(at)) return false;
        popup.selected = self.popup_first + (at.y - self.popup_area.y);
        try self.accept(editor);
        return true;
    }

    /// Opens the docs, on the field at the cursor if there is one.
    pub fn openDocs(self: *Workspace, editor: *const zui.TextArea) !void {
        self.closePopup();
        self.show_docs = true;
        const schema = if (self.schema) |*s| s else return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        if (try insertion.fieldAt(arena.allocator(), schema, editor.text(), editor.cursor)) |place| try self.docs.openField(place);
    }

    /// Writes the field that is picked in the docs into the query.
    pub fn insertPicked(self: *Workspace, editor: *zui.TextArea) ![]const u8 {
        const schema = if (self.schema) |*s| s else return error.NoFieldPicked;
        const place = self.docs.picked() orelse return error.NoFieldPicked;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const edit = try insertion.insert(arena.allocator(), schema, editor.text(), editor.cursor, place.on, place.field);
        try editor.setText(edit.text);
        editor.cursor = edit.cursor;
        return place.field.name;
    }

    // --- view -------------------------------------------------------------

    /// What the title of the query says about the schema.
    pub fn status(self: *const Workspace) []const u8 {
        if (self.job != null) return " query (loading schema) ";
        if (self.message.len > 0) return " query (no schema) ";
        return " query ";
    }

    pub fn viewQuery(self: *Workspace, editor: *zui.TextArea, frame: *zui.Frame, area: Rect) void {
        const problem = if (self.popup == null and area.height > 2) self.problemAt(editor.cursor) else null;
        const text_area = Rect.init(area.x, area.y, area.width, area.height - @intFromBool(problem != null));
        editor.scrollToCursor(text_area.height);
        editor.render(text_area, frame.buffer);
        if (editor.focused) frame.setCursor(editor.cursorPosition(text_area));
        const text = editor.text();
        if (text.len == 0 or text.len > max_text) return;

        var painter: Painter = .{ .text = text, .area = text_area, .scroll = editor.scroll, .buf = frame.buffer };
        var lexer: query.Lexer = .{ .text = text };
        var last: ?query.Token = null;
        while (lexer.next()) |token| {
            defer last = token;
            const style = styleOf(token, last, text) orelse continue;
            painter.paint(token.at, token.text.len, style);
        }
        painter = .{ .text = text, .area = text_area, .scroll = editor.scroll, .buf = frame.buffer };
        for (self.problems) |p| painter.paint(p.at, p.len, theme.query_problem);
        if (problem) |p| {
            var buf: [256]u8 = undefined;
            const line = std.mem.count(u8, text[0..p.at], "\n") + 1;
            const shown = if (self.problems.len == 1)
                std.fmt.bufPrint(&buf, "Line {d}: {s}", .{ line, p.message })
            else
                std.fmt.bufPrint(&buf, "Line {d}: {s} ({d} problems)", .{ line, p.message, self.problems.len });
            _ = frame.buffer.setString(area.x, area.bottom() - 1, shown catch p.message, area.width, theme.flash_error);
        }
    }

    fn styleOf(token: query.Token, last: ?query.Token, text: []const u8) ?zui.Style {
        switch (token.kind) {
            .comment => return theme.hint,
            .string => return theme.query_string,
            .number => return theme.query_value,
            .template => return theme.query_variable,
            .spread => return theme.query_keyword,
            .punctuation => return if (token.is('$')) theme.query_variable else if (token.is('@')) theme.query_keyword else null,
            .name => {},
        }
        if (last) |before| {
            if (before.is('$')) return theme.query_variable;
            if (before.is('@')) return theme.query_keyword;
            if (before.kind == .spread and token.isName("on")) return theme.query_keyword;
        }
        for ([_][]const u8{ "query", "mutation", "subscription", "fragment" }) |word|
            // Fields can have these names too.
            if (token.isName(word) and (last == null or last.?.is('}')) and (token.at == 0 or text[token.at - 1] == '\n')) return theme.query_keyword;
        for ([_][]const u8{ "true", "false", "null" }) |word| if (token.isName(word)) return theme.query_value;
        const rest = std.mem.trimStart(u8, text[token.end()..], " ");
        return if (std.mem.startsWith(u8, rest, ":")) theme.query_argument else null;
    }

    /// Draws the suggestions below the word they are for, or above it if there
    /// is more room. `area` is where the query is.
    pub fn viewPopup(self: *Workspace, editor: *const zui.TextArea, area: Rect, screen: Rect, buf: *zui.Buffer) void {
        self.popup_area = .{};
        const popup = self.popup orelse return;
        const at = editor.cursorPosition(area) orelse return;
        const below = screen.bottom() -| (at.y + 1);
        const above = at.y -| screen.y;
        const under = below >= above or below >= popup_rows + 3;
        const item = popup.items[popup.selected];
        const has_text = item.description.len > 0 or item.deprecated;
        const room = (if (under) below else above) -| 2 -| @intFromBool(has_text);
        const count: u16 = @intCast(@min(popup.items.len, popup_rows, room));
        if (count == 0) return;

        const first = @min(popup.selected -| count / 2, popup.items.len - count);
        const shown = popup.items[first..][0..count];
        var labels: u16 = 0;
        var details: u16 = 0;
        for (shown) |i| {
            labels = @max(labels, @min(zui.text.width(i.label), 40));
            details = @max(details, @min(zui.text.width(i.detail), 30));
        }
        const wanted: u16 = labels + details + 4 + @as(u16, if (has_text) 20 else 0);
        const width = @min(wanted, screen.width);
        const height = count + 2 + @intFromBool(has_text);
        const word = zui.text.width(editor.text()[popup.from..editor.cursor]);
        const x = @min(at.x -| (word + 1), screen.right() - width);
        const box = Rect.init(x, if (under) at.y + 1 else at.y - height, width, height);

        buf.fill(box, " ", .{});
        const block: zui.Block = .{ .style = theme.border_focused };
        block.render(box, buf);
        const inner = block.innerArea(box);
        self.popup_area = .init(inner.x, inner.y, inner.width, count);
        self.popup_first = first;
        for (shown, 0..) |i, n| {
            const y = inner.y + @as(u16, @intCast(n));
            const selected = first + n == popup.selected;
            const base = if (i.deprecated) theme.hint else theme.row_ok;
            const style = if (selected) theme.cursor(base) else base;
            if (selected) buf.fill(.init(inner.x, y, inner.width, 1), " ", style);
            _ = buf.setString(inner.x, y, i.label, @min(labels, inner.width), style);
            const left = labels + 2;
            if (left < inner.width) _ = buf.setString(inner.x + left, y, i.detail, inner.width - left, if (selected) style else theme.menu_text);
        }
        if (has_text) {
            const line = std.mem.sliceTo(item.description, '\n');
            _ = buf.setString(inner.x, inner.bottom() - 1, if (item.deprecated) "Deprecated" else line, inner.width, theme.hint);
        }
    }

    pub fn viewDocs(self: *Workspace, area: Rect, buf: *zui.Buffer, focused: bool) void {
        if (self.schema != null) return self.docs.render(area, buf, focused) catch {
            _ = buf.setString(area.x, area.y, "Out of memory.", area.width, theme.flash_error);
        };
        if (self.job != null) {
            _ = buf.setString(area.x, area.y, "Loading the schema.", area.width, theme.row_sending);
            return;
        }
        _ = buf.setString(area.x, area.y, if (self.message.len > 0) self.message else "No schema yet.", area.width, theme.flash_error);
        if (area.height > 1) _ = buf.setString(area.x, area.y + 1, "Press r to ask the server again.", area.width, theme.hint);
    }
};

/// Changes the style of text that is drawn already. Goes through the text
/// once, so parts have to come in order.
const Painter = struct {
    text: []const u8,
    area: Rect,
    scroll: usize,
    buf: *zui.Buffer,
    line: usize = 0,
    line_start: usize = 0,

    fn paint(self: *Painter, at: usize, len: usize, style: zui.Style) void {
        while (std.mem.indexOfScalarPos(u8, self.text[0..at], self.line_start, '\n')) |i| {
            self.line += 1;
            self.line_start = i + 1;
        }
        // A string can go over several lines.
        var line = self.line;
        var start = self.line_start;
        var from = at;
        const end = at + len;
        while (from < end) {
            const line_end = std.mem.indexOfScalarPos(u8, self.text, from, '\n') orelse self.text.len;
            const to = @min(end, line_end);
            if (line >= self.scroll + self.area.height) return;
            if (line >= self.scroll) {
                const left = zui.text.width(self.text[start..from]);
                const right = @min(zui.text.width(self.text[start..to]), self.area.width);
                const y = self.area.y + @as(u16, @intCast(line - self.scroll));
                if (left < right) self.buf.setStyle(.init(self.area.x + left, y, right - left, 1), style);
            }
            line += 1;
            start = line_end + 1;
            from = start;
        }
    }
};
