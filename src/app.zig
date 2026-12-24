//! The Magellan screen, laid out like k9s: a header with context and keys,
//! a table of requests to drill into, and `:` and `/` prompts.

const std = @import("std");
const zui = @import("zui");
const http = @import("http.zig");
const theme = @import("theme.zig");
const Entry = @import("entry.zig").Entry;
const Viewer = @import("display.zig").Viewer;

const Rect = zui.Rect;

pub const version = "0.1.0";

const methods = [_]http.Method{ .GET, .POST, .PUT, .PATCH, .DELETE, .HEAD, .OPTIONS };
const method_names = blk: {
    var names: [methods.len][]const u8 = undefined;
    for (methods, 0..) |m, i| names[i] = @tagName(m);
    break :blk names;
};

const logo = [_][]const u8{
    " __  __              _ _",
    "|  \\/  |__ _ __ _ ___| | |__ _ _ _",
    "| |\\/| / _` / _` / -_) | / _` | ' \\",
    "|_|  |_\\__,_\\__, \\___|_|_\\__,_|_||_|",
    "            |___/",
};
const logo_width = 37;
const info_width = 32;
const header_height = 6;

const View = enum { requests, request, response };
const Field = enum(usize) { method, url, headers, body };
const PromptMode = enum { closed, command, filter };

const Command = enum { requests, new, edit, response, send, quit };
const command_names = std.meta.fieldNames(Command);

/// Idle ticks a message stays up, at the default 100 ms per tick.
const flash_ticks = 50;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,

    view_kind: View = .requests,
    entries: std.ArrayList(*Entry) = .empty,
    /// Entries matching the filter. Always has room for every entry.
    visible: std.ArrayList(*Entry) = .empty,
    /// Index into `visible`.
    cursor: usize = 0,
    offset: usize = 0,
    page: usize = 1,
    /// The entry under the cursor, or the one a drill-in view shows.
    current: ?*Entry = null,

    // Editor
    focus: zui.Focus = .{ .count = 4 },
    method: zui.Select,
    url: zui.TextInput,
    headers: zui.TextArea,
    body: zui.TextArea,

    // Response
    viewer: Viewer = .{},
    show_headers: bool = false,

    prompt_mode: PromptMode = .closed,
    command: zui.TextInput,
    filter: zui.TextInput,
    confirm: ?zui.Dialog = null,

    flash: []const u8 = "",
    flash_is_error: bool = false,
    flash_left: u32 = 0,
    spinner: zui.Spinner = .{},
    quit: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) App {
        var app: App = .{
            .gpa = gpa,
            .io = io,
            .method = .{
                .options = &method_names,
                .selected = 0,
                .max_popup_height = methods.len,
                .popup_selected_style = theme.cursor(theme.row_ok),
                .focused_style = theme.cursor(theme.row_ok),
            },
            .url = .init(gpa),
            .headers = .init(gpa),
            .body = .init(gpa),
            .command = .init(gpa),
            .filter = .init(gpa),
        };
        app.url.placeholder = "https://api.example.com/users";
        app.headers.placeholder = "Accept: application/json";
        app.body.placeholder = "{\"name\": \"value\"}";
        app.url.placeholder_style = theme.hint;
        app.headers.placeholder_style = theme.hint;
        app.body.placeholder_style = theme.hint;
        return app;
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |entry| entry.destroy(self.gpa);
        self.entries.deinit(self.gpa);
        self.visible.deinit(self.gpa);
        self.viewer.deinit(self.gpa);
        self.url.deinit();
        self.headers.deinit();
        self.body.deinit();
        self.command.deinit();
        self.filter.deinit();
        self.* = undefined;
    }

    /// Adds a request and opens it in the editor.
    pub fn open(self: *App, draft: http.Draft) !void {
        try self.visible.ensureTotalCapacity(self.gpa, self.entries.items.len + 1);
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        const entry = try Entry.create(self.gpa, draft);
        self.entries.appendAssumeCapacity(entry);
        // A filter could hide the new row.
        self.filter.clear();
        self.current = entry;
        try self.edit();
    }

    // --- update -----------------------------------------------------------

    pub fn update(self: *App, event: zui.Event) zui.Cmd {
        for (self.entries.items) |entry| {
            if (entry.collect() and entry == self.current) self.showResponse();
        }
        switch (event) {
            .key => |key| {
                if (key.matches('c', .{ .ctrl = true })) return .quit;
                self.handleKey(key) catch |err| self.flashError(http.describe(err));
            },
            .tick => {
                self.spinner.tick();
                self.flash_left -|= 1;
            },
            .resize => {},
        }
        // While the modal is open the cursor must stay on the request it names,
        // even if that request finishes and stops matching the filter.
        if (self.view_kind == .requests and self.confirm == null) self.refresh();
        self.syncFocus();
        return if (self.quit) .quit else .none;
    }

    fn handleKey(self: *App, key: zui.Key) !void {
        if (self.confirm != null) return self.confirmKey(key);
        if (self.prompt_mode != .closed) return self.promptKey(key);
        switch (self.view_kind) {
            .requests => try self.requestsKey(key),
            .request => try self.editorKey(key),
            .response => try self.responseKey(key),
        }
    }

    fn requestsKey(self: *App, key: zui.Key) !void {
        const last = self.visible.items.len -| 1;
        switch (key.code) {
            .up => self.moveTo(self.cursor -| 1),
            .down => self.moveTo(self.cursor + 1),
            .page_up => self.moveTo(self.cursor -| self.page),
            .page_down => self.moveTo(self.cursor + self.page),
            .home => self.moveTo(0),
            .end => self.moveTo(last),
            .escape => self.filter.clear(),
            .delete => self.askDelete(),
            .enter => {
                const entry = self.current orelse return;
                if (entry.status == .new) try self.edit() else self.showView(.response);
            },
            .char => |c| if (key.mods.ctrl) {
                if (c == 'd') self.askDelete();
            } else switch (c) {
                'k' => self.moveTo(self.cursor -| 1),
                'j' => self.moveTo(self.cursor + 1),
                'g' => self.moveTo(0),
                'G' => self.moveTo(last),
                'n' => try self.run(.new),
                'e' => try self.run(.edit),
                's' => try self.run(.send),
                'd' => if (self.current) |entry| try self.open(entry.draft()),
                'x' => self.cancel(),
                '/' => self.prompt_mode = .filter,
                ':' => self.openCommand(),
                else => {},
            },
            else => {},
        }
    }

    fn editorKey(self: *App, key: zui.Key) !void {
        if (key.matches('r', .{ .ctrl = true })) return self.sendEdited();
        if (self.method.open and self.method.handleKey(key)) return;
        if (key.is(.escape)) return self.showRequests();
        if (self.focus.handleKey(key)) return;
        switch (self.field()) {
            .method => _ = self.method.handleKey(key),
            .url => if (key.is(.enter)) try self.sendEdited() else {
                _ = try self.url.handleKey(key);
            },
            .headers => _ = try self.headers.handleKey(key),
            .body => _ = try self.body.handleKey(key),
        }
    }

    fn responseKey(self: *App, key: zui.Key) !void {
        if (key.is(.escape)) return self.showRequests();
        if (key.matches('h', .{}) or key.is(.left) or key.is(.right)) {
            self.show_headers = !self.show_headers;
            return self.showResponse();
        }
        if (key.matches('e', .{})) return self.run(.edit);
        if (key.matches('s', .{})) return self.run(.send);
        if (key.matches('x', .{})) return self.cancel();
        if (key.matches(':', .{})) return self.openCommand();
        _ = self.viewer.handleKey(key);
    }

    fn promptKey(self: *App, key: zui.Key) !void {
        const input = if (self.prompt_mode == .command) &self.command else &self.filter;
        if (key.is(.escape)) {
            input.clear();
            self.prompt_mode = .closed;
        } else if (key.is(.enter)) {
            const mode = self.prompt_mode;
            self.prompt_mode = .closed;
            if (mode == .command) try self.runTyped();
        } else if (key.is(.backspace) and input.text().len == 0) {
            self.prompt_mode = .closed;
        } else if (key.is(.tab) or (key.is(.right) and input.cursor == input.text().len)) {
            if (self.suggestion()) |name| try input.setText(name);
        } else {
            _ = try input.handleKey(key);
        }
    }

    fn askDelete(self: *App) void {
        if (self.current == null) return;
        self.confirm = .{
            .title = " Delete ",
            .buttons = &.{ "Cancel", "Delete" },
            .style = theme.flash_error,
            .title_style = theme.flash_error.withBold(),
            .message_style = theme.info_value,
            .button_style = theme.menu_text,
            .selected_button_style = theme.cursor(theme.row_redirect),
        };
    }

    fn viewConfirm(self: *const App, screen: Rect, buf: *zui.Buffer) void {
        var dialog = self.confirm orelse return;
        const entry = self.current orelse return;
        const area = zui.centered(screen, 64, 9);
        // One line, so a long URL cannot push the question out of the box.
        const url = if (entry.url.len > 0) entry.url else "(no URL)";
        const room = area.width -| @as(u16, @intCast(2 + @tagName(entry.method).len + 1));
        const shown = zui.text.truncate(url, room);
        var message: [512]u8 = undefined;
        dialog.message = std.fmt.bufPrint(&message, "Delete this request?\n\n{s} {s}", .{
            @tagName(entry.method), shown,
        }) catch "Delete this request?";
        dialog.wrap = false;
        dialog.render(area, buf);
    }

    fn confirmKey(self: *App, key: zui.Key) void {
        const dialog = &self.confirm.?;
        if (key.is(.escape)) {
            self.confirm = null;
        } else if (key.is(.enter)) {
            const accepted = dialog.selected == 1;
            self.confirm = null;
            if (accepted) if (self.current) |entry| self.remove(entry);
        } else if (key.is(.left) or (key.is(.tab) and key.mods.shift)) {
            dialog.selectPrevious();
        } else if (key.is(.right) or key.is(.tab)) {
            dialog.selectNext();
        }
    }

    fn openCommand(self: *App) void {
        self.command.clear();
        self.prompt_mode = .command;
    }

    fn suggestion(self: *const App) ?[]const u8 {
        if (self.prompt_mode != .command) return null;
        return zui.Prompt.complete(self.command.text(), command_names);
    }

    /// Runs what was typed. An unfinished name runs its suggestion.
    fn runTyped(self: *App) !void {
        const typed = std.mem.trim(u8, self.command.text(), " ");
        if (typed.len == 0) return;
        const name = zui.Prompt.complete(typed, command_names) orelse typed;
        const command = std.meta.stringToEnum(Command, name) orelse
            return self.flashError("No such command. Try requests, new, edit, response, send or quit.");
        try self.run(command);
    }

    fn run(self: *App, command: Command) !void {
        switch (command) {
            .requests => try self.showRequests(),
            .new => try self.open(.{ .url = "" }),
            .quit => self.quit = true,
            .edit, .response, .send => {
                const entry = self.current orelse return self.flashError("No request selected.");
                switch (command) {
                    .edit => try self.edit(),
                    .response => self.showView(.response),
                    .send => try self.send(entry),
                    else => unreachable,
                }
            },
        }
    }

    fn moveTo(self: *App, index: usize) void {
        if (self.visible.items.len == 0) return;
        self.cursor = @min(index, self.visible.items.len - 1);
        self.current = self.visible.items[self.cursor];
    }

    /// Reapplies the filter, keeping the cursor on the same request.
    fn refresh(self: *App) void {
        self.visible.clearRetainingCapacity();
        const needle = self.filter.text();
        var found = false;
        for (self.entries.items) |entry| {
            if (!matches(entry, needle)) continue;
            if (entry == self.current) {
                self.cursor = self.visible.items.len;
                found = true;
            }
            self.visible.appendAssumeCapacity(entry);
        }
        if (found) return;
        self.current = null;
        self.cursor = 0;
        self.moveTo(0);
    }

    fn matches(entry: *const Entry, needle: []const u8) bool {
        if (needle.len == 0) return true;
        var buf: [16]u8 = undefined;
        for ([_][]const u8{ @tagName(entry.method), entry.url, entry.statusText(&buf) }) |text| {
            if (std.ascii.indexOfIgnoreCase(text, needle) != null) return true;
        }
        return false;
    }

    fn remove(self: *App, entry: *Entry) void {
        const at = std.mem.indexOfScalar(*Entry, self.entries.items, entry) orelse return;
        _ = self.entries.orderedRemove(at);
        if (self.current == entry) {
            self.viewer.setText("");
            // Leave the cursor on the row that takes this one's place.
            const next = @min(self.cursor + 1, self.visible.items.len -| 1);
            self.current = if (next != self.cursor)
                self.visible.items[next]
            else if (self.cursor > 0)
                self.visible.items[self.cursor - 1]
            else
                null;
        }
        entry.destroy(self.gpa);
    }

    fn edit(self: *App) !void {
        const entry = self.current orelse return;
        self.method.selected = std.mem.indexOfScalar(http.Method, &methods, entry.method);
        self.headers.scroll = 0;
        self.body.scroll = 0;
        try self.url.setText(entry.url);
        try self.headers.setText(entry.headers);
        try self.body.setText(entry.body);
        self.focus.set(@intFromEnum(Field.url));
        self.view_kind = .request;
    }

    fn store(self: *App) !void {
        const entry = self.current orelse return;
        try entry.set(self.gpa, .{
            .method = methods[self.method.selected orelse 0],
            .url = self.url.text(),
            .headers = self.headers.text(),
            .body = self.body.text(),
        });
    }

    fn sendEdited(self: *App) !void {
        self.method.closePopup();
        try self.store();
        const entry = self.current orelse return;
        // A mistake keeps the editor open, with the reason below it.
        try self.send(entry);
        self.showView(.response);
    }

    fn send(self: *App, entry: *Entry) !void {
        // The viewer points into the response that is about to go.
        if (entry == self.current) self.viewer.setText("");
        try entry.send(self.gpa, self.io);
    }

    fn cancel(self: *App) void {
        const entry = self.current orelse return;
        if (entry.status != .sending) return;
        entry.cancel();
        self.flashInfo("Request cancelled.");
    }

    fn showRequests(self: *App) !void {
        if (self.view_kind == .request) {
            try self.store();
            if (self.current) |entry| if (entry.isBlank()) self.remove(entry);
        }
        self.view_kind = .requests;
    }

    fn showView(self: *App, view_kind: View) void {
        self.view_kind = view_kind;
        self.show_headers = false;
        self.showResponse();
    }

    fn showResponse(self: *App) void {
        const entry = self.current orelse return;
        self.viewer.setText(if (self.show_headers) entry.response_headers else entry.response_body);
    }

    fn flashInfo(self: *App, message: []const u8) void {
        self.flash = message;
        self.flash_is_error = false;
        self.flash_left = flash_ticks;
    }

    fn flashError(self: *App, message: []const u8) void {
        self.flashInfo(message);
        self.flash_is_error = true;
    }

    fn field(self: *const App) Field {
        return @enumFromInt(self.focus.index);
    }

    fn syncFocus(self: *App) void {
        const editing = self.view_kind == .request;
        self.method.focused = editing and self.field() == .method;
        self.url.focused = editing and self.field() == .url;
        self.headers.focused = editing and self.field() == .headers;
        self.body.focused = editing and self.field() == .body;
    }

    // --- view -------------------------------------------------------------

    pub fn view(self: *App, frame: *zui.Frame) void {
        const area = frame.area;
        const buf = frame.buffer;
        if (area.width < 40 or area.height < 12) {
            _ = buf.setString(0, 0, "Magellan needs at least 40x12.", area.width, .{});
            return;
        }

        var top: u16 = 0;
        const has_header = area.height >= 20;
        if (has_header) {
            self.viewHeader(.init(0, 0, area.width, header_height), buf);
            top = header_height;
        }
        if (self.prompt_mode != .closed) {
            self.viewPrompt(frame, .init(0, top, area.width, 3));
            top += 3;
        }

        const content = Rect.init(0, top, area.width, area.height - top - 2);
        switch (self.view_kind) {
            .requests => self.viewRequests(content, buf),
            .request => self.viewEditor(frame, content),
            .response => self.viewResponse(content, buf),
        }

        const path: []const []const u8 = switch (self.view_kind) {
            .requests => &.{"requests"},
            .request => &.{ "requests", "request" },
            .response => &.{ "requests", "response" },
        };
        (zui.Breadcrumbs{ .items = path, .style = theme.crumb, .active_style = theme.crumb_active })
            .render(.init(0, area.height - 2, area.width, 1), buf);

        const footer = Rect.init(1, area.height - 1, area.width - 1, 1);
        if (self.flash_left > 0) {
            const style = if (self.flash_is_error) theme.flash_error else theme.flash_info;
            _ = buf.setString(footer.x, footer.y, self.flash, footer.width, style);
        } else if (!has_header) {
            (zui.KeyHints{ .hints = self.hints(), .key_style = theme.menu_key, .description_style = theme.menu_text })
                .render(footer, buf);
        }

        self.viewConfirm(area, buf);
    }

    fn hints(self: *const App) []const zui.Hint {
        return switch (self.view_kind) {
            .requests => &.{
                .{ .key = "enter", .description = "View" },
                .{ .key = "n", .description = "New" },
                .{ .key = "e", .description = "Edit" },
                .{ .key = "s", .description = "Send" },
                .{ .key = "d", .description = "Duplicate" },
                .{ .key = "x", .description = "Cancel" },
                .{ .key = "ctrl-d", .description = "Delete" },
                .{ .key = "/", .description = "Filter" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .request => &.{
                .{ .key = "enter", .description = "Send from URL" },
                .{ .key = "ctrl-r", .description = "Send" },
                .{ .key = "tab", .description = "Next field" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .response => &.{
                .{ .key = "esc", .description = "Back" },
                .{ .key = "h", .description = "Body/Headers" },
                .{ .key = "e", .description = "Edit" },
                .{ .key = "s", .description = "Send again" },
                .{ .key = "x", .description = "Cancel" },
                .{ .key = "g", .description = "Top" },
                .{ .key = "shift-g", .description = "Bottom" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
        };
    }

    fn viewHeader(self: *const App, area: Rect, buf: *zui.Buffer) void {
        var running: usize = 0;
        for (self.entries.items) |entry| running += @intFromBool(entry.status == .sending);

        var bufs: [5][32]u8 = undefined;
        var status: []const u8 = "n/a";
        var time: []const u8 = "n/a";
        var size: []const u8 = "n/a";
        if (self.current) |entry| {
            status = entry.statusText(&bufs[0]);
            if (entry.response()) |r| {
                time = std.fmt.bufPrint(&bufs[1], "{d}ms", .{r.elapsed_ms}) catch time;
                size = std.fmt.bufPrint(&bufs[2], "{Bi:.1}", .{r.body.len}) catch size;
            }
        }
        (zui.KeyValues{
            .entries = &.{
                .{ .label = "Magellan", .value = "v" ++ version },
                .{ .label = "Requests", .value = std.fmt.bufPrint(&bufs[3], "{d}", .{self.entries.items.len}) catch "?" },
                .{ .label = "Running", .value = std.fmt.bufPrint(&bufs[4], "{d}", .{running}) catch "?" },
                .{ .label = "Status", .value = status },
                .{ .label = "Time", .value = time },
                .{ .label = "Size", .value = size },
            },
            .label_style = theme.info_label,
            .value_style = theme.info_value,
        }).render(.init(1, 0, @min(info_width - 2, area.width - 1), area.height), buf);

        const has_logo = area.width >= 112;
        const right = if (has_logo) area.width - logo_width else area.width;
        (zui.KeyMenu{ .hints = self.hints(), .key_style = theme.menu_key, .description_style = theme.menu_text })
            .render(.init(info_width, 0, right - info_width, area.height), buf);
        if (has_logo) for (logo, 0..) |line, y| {
            _ = buf.setString(right, @intCast(y), line, logo_width, theme.logo);
        };
    }

    fn viewPrompt(self: *App, frame: *zui.Frame, area: Rect) void {
        const is_command = self.prompt_mode == .command;
        const input = if (is_command) &self.command else &self.filter;
        const prompt: zui.Prompt = .{
            .input = input,
            .icon = if (is_command) "🧭> " else "🔎> ",
            .suggestion = self.suggestion(),
            .style = theme.prompt,
            .suggestion_style = theme.hint,
        };
        input.scrollToCursor(prompt.inputArea(area).width);
        prompt.render(area, frame.buffer);
        frame.setCursor(prompt.cursorPosition(area));
    }

    /// Draws the bordered panel every view sits in and returns its inside.
    fn panel(spans: []const zui.Span, area: Rect, buf: *zui.Buffer) Rect {
        const block: zui.Block = .{
            .title_spans = spans,
            .title_alignment = .center,
            .style = theme.border,
        };
        block.render(area, buf);
        return block.innerArea(area);
    }

    fn viewRequests(self: *App, area: Rect, buf: *zui.Buffer) void {
        var count_buf: [24]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "[{d}] ", .{self.visible.items.len}) catch "";
        const filter = self.filter.text();
        const inner = panel(&.{
            .{ .text = " requests(", .style = theme.title },
            .{ .text = "all", .style = theme.title_detail },
            .{ .text = ")", .style = theme.title },
            .{ .text = count, .style = theme.title_count },
            .{ .text = if (filter.len > 0) "</" else "", .style = theme.title_filter },
            .{ .text = filter, .style = theme.title_filter },
            .{ .text = if (filter.len > 0) "> " else "", .style = theme.title_filter },
        }, area, buf);
        if (inner.height < 2) return;

        if (self.visible.items.len == 0) {
            const message = if (self.entries.items.len == 0)
                "No requests yet. Press n to create one."
            else
                "Nothing matches. Press Esc to clear the filter.";
            (zui.Paragraph{ .content = message, .alignment = .center, .style = theme.row_new })
                .render(.init(inner.x, inner.y + inner.height / 2, inner.width, 1), buf);
            return;
        }

        // Only the rows on screen are formatted, into fixed buffers.
        const max_rows = 256;
        const height: usize = @min(inner.height - 1, max_rows);
        self.page = height;
        self.offset = @min(self.offset, self.cursor);
        if (self.cursor >= self.offset + height) self.offset = self.cursor - height + 1;
        self.offset = @min(self.offset, self.visible.items.len -| height);

        var text: [max_rows][4][24]u8 = undefined;
        var cells: [max_rows][6][]const u8 = undefined;
        var rows: [max_rows][]const []const u8 = undefined;
        var styles: [max_rows]zui.Style = undefined;
        const shown = self.visible.items[self.offset..@min(self.offset + height, self.visible.items.len)];
        // The URL tells rows apart, so narrow screens give it the space.
        const columns: usize = if (inner.width >= 76) 6 else 3;
        const header = [_][]const u8{ "METHOD", "URL", "STATUS", "TIME", "SIZE", "AGE" };
        const now: std.Io.Timestamp = .now(self.io, .awake);
        for (shown, 0..) |entry, i| {
            const response = entry.response();
            cells[i] = .{
                @tagName(entry.method),
                if (entry.url.len > 0) entry.url else "(no URL)",
                entry.statusText(&text[i][0]),
                if (response) |r| std.fmt.bufPrint(&text[i][1], "{d}ms", .{r.elapsed_ms}) catch "?" else "-",
                if (response) |r| std.fmt.bufPrint(&text[i][2], "{Bi:.1}", .{r.body.len}) catch "?" else "-",
                if (entry.sent_at) |at| age(&text[i][3], @divTrunc(at.durationTo(now).toMilliseconds(), 1000)) else "-",
            };
            rows[i] = cells[i][0..columns];
            styles[i] = rowStyle(entry);
        }
        const selected = self.cursor - self.offset;
        (zui.Table{
            .header = header[0..columns],
            .rows = rows[0..shown.len],
            .row_styles = styles[0..shown.len],
            .widths = &.{
                .{ .length = 8 }, .fill,            .{ .length = 9 },
                .{ .length = 8 }, .{ .length = 9 }, .{ .length = 4 },
            },
            .selected = selected,
            .header_style = theme.table_header,
            .selected_style = theme.cursor(styles[selected]),
        }).render(inner, buf);
    }

    fn rowStyle(entry: *const Entry) zui.Style {
        return switch (entry.status) {
            .new, .cancelled => theme.row_new,
            .sending => theme.row_sending,
            .failed => theme.row_error,
            .done => switch ((entry.response() orelse return theme.row_error).status) {
                0...299 => theme.row_ok,
                300...399 => theme.row_redirect,
                else => theme.row_error,
            },
        };
    }

    fn viewEditor(self: *App, frame: *zui.Frame, area: Rect) void {
        const buf = frame.buffer;
        const method_area = Rect.init(area.x, area.y, 12, 3);
        const url_area = Rect.init(12, area.y, area.width - 12, 3);
        const rest = Rect.init(area.x, area.y + 3, area.width, area.height - 3);
        const wide = area.width >= 80;
        const headers_area = if (wide)
            Rect.init(rest.x, rest.y, rest.width / 2, rest.height)
        else
            Rect.init(rest.x, rest.y, rest.width, rest.height / 2);
        const body_area = if (wide)
            Rect.init(headers_area.right(), rest.y, rest.width - headers_area.width, rest.height)
        else
            Rect.init(rest.x, headers_area.bottom(), rest.width, rest.height - headers_area.height);

        self.method.render(self.fieldBox(.method, " method ", method_area, buf), buf);

        const url_inner = self.fieldBox(.url, " url ", url_area, buf);
        self.url.scrollToCursor(url_inner.width);
        self.url.render(url_inner, buf);
        if (self.url.focused) frame.setCursor(self.url.cursorPosition(url_inner));

        viewTextArea(&self.headers, frame, self.fieldBox(.headers, " headers ", headers_area, buf));
        viewTextArea(&self.body, frame, self.fieldBox(.body, " body ", body_area, buf));

        // Last, so it sits on top of the other fields.
        self.method.popup_style = theme.border_focused;
        self.method.renderPopup(self.method.popupArea(method_area, frame.area), buf);
    }

    fn fieldBox(self: *const App, which: Field, title: []const u8, area: Rect, buf: *zui.Buffer) Rect {
        const focused = self.field() == which;
        const block: zui.Block = .{
            .title = title,
            .title_alignment = .center,
            .style = if (focused) theme.border_focused else theme.border_idle,
            .title_style = if (focused) theme.title else theme.border_idle,
        };
        block.render(area, buf);
        return block.innerArea(area);
    }

    fn viewTextArea(editor: *zui.TextArea, frame: *zui.Frame, area: Rect) void {
        editor.scrollToCursor(area.height);
        editor.render(area, frame.buffer);
        if (editor.focused) frame.setCursor(editor.cursorPosition(area));
    }

    fn viewResponse(self: *App, area: Rect, buf: *zui.Buffer) void {
        const entry = self.current orelse return;
        var status_buf: [16]u8 = undefined;
        const row = rowStyle(entry);
        const inner = panel(&.{
            .{ .text = if (self.show_headers) " headers(" else " body(", .style = theme.title },
            .{ .text = @tagName(entry.method), .style = theme.title_detail },
            .{ .text = ")[", .style = theme.title },
            .{ .text = entry.statusText(&status_buf), .style = row.withBold() },
            .{ .text = if (entry.reason.len > 0) " " else "" },
            .{ .text = entry.reason, .style = row.withBold() },
            .{ .text = "] ", .style = theme.title },
            .{ .text = entry.url, .style = theme.title_count },
            .{ .text = " " },
        }, area, buf);
        if (inner.isEmpty()) return;

        switch (entry.status) {
            .new => _ = buf.setString(inner.x, inner.y, "Not sent yet. Press s to send.", inner.width, theme.row_new),
            .cancelled => _ = buf.setString(inner.x, inner.y, "Cancelled. Press s to send again.", inner.width, theme.row_new),
            .sending => {
                self.spinner.render(.init(inner.x, inner.y, 2, 1), buf);
                _ = buf.setString(inner.x + 2, inner.y, "Sending. Press x to cancel.", inner.width - 2, theme.row_sending);
            },
            .failed => (zui.Paragraph{ .content = entry.message, .style = theme.flash_error, .wrap = true })
                .render(inner, buf),
            .done => {
                self.viewer.layout(self.gpa, inner.width, inner.height) catch {
                    _ = buf.setString(inner.x, inner.y, "Out of memory.", inner.width, theme.flash_error);
                    return;
                };
                self.viewer.render(inner, buf);
            },
        }
    }
};

fn age(buf: []u8, seconds: i64) []const u8 {
    const s: u64 = @intCast(@max(seconds, 0));
    const value, const unit: u8 = if (s < 60)
        .{ s, 's' }
    else if (s < 60 * 60)
        .{ s / 60, 'm' }
    else if (s < 24 * 60 * 60)
        .{ s / (60 * 60), 'h' }
    else
        .{ s / (24 * 60 * 60), 'd' };
    return std.fmt.bufPrint(buf, "{d}{c}", .{ value, unit }) catch "?";
}

const testing = std.testing;
const Harness = zui.testing.Harness(App);

/// Ticks until nothing is being sent, as the runtime would.
fn settle(h: *Harness) !void {
    for (0..500) |_| {
        _ = h.tick();
        for (h.model.entries.items) |entry| {
            if (entry.status == .sending) break;
        } else return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TimedOut;
}

test "create, send, read the response and find it in the table" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 \x1b[2J\r\nX-Evil: \x1b[2J\r\nContent-Length: 11\r\n\r\n{\"ok\":true}");
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();

    try h.expectVisible("No requests yet");
    try h.send("n");
    try h.expectVisible("<requests>   <request>");
    var url_buffer: [64]u8 = undefined;
    try h.send(server.url(&url_buffer));
    // Shift-Tab to the method, choose POST, then type a header and a body.
    try h.send("\x1b[Z\r\x1b[B\r\t\tX-Key: k\t[1]");
    try h.send("\x12");
    try settle(&h);

    try h.expectVisible("body(POST)[200 \u{fffd}[2J]");
    try h.expectVisible("  \"ok\": true");
    const got = server.request();
    try testing.expect(std.mem.startsWith(u8, got, "POST /x "));
    try testing.expect(std.mem.indexOf(u8, got, "X-Key: k\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, got, "[1]"));

    try h.send("h");
    try h.expectVisible("X-Evil: \u{fffd}[2J");
    _ = h.press(.escape);
    try h.expectVisible("requests(all)[1]");
    try h.expectVisible("11B");
}

fn addRequests(app: *App, urls: []const []const u8) !void {
    for (urls) |url| try app.open(.{ .url = url });
    _ = app.update(.{ .key = .{ .code = .escape } });
}

test "the filter narrows the table and escape clears it" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{ "a.test/users", "a.test/orders", "b.test/USERS" });
    try h.send("/users");
    try h.expectVisible("requests(all)[2] </users>");
    try h.expectNotVisible("a.test/orders");
    try h.send("\r");
    try testing.expectEqual(.closed, app.prompt_mode);
    _ = h.press(.escape);
    try h.expectVisible("a.test/orders");
    try h.send("/nothing");
    try h.expectVisible("Nothing matches");
    try testing.expectEqual(null, app.current);
}

test "commands complete, run and report mistakes" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send(":zzz\r");
    try h.expectVisible("No such command");
    try h.send(":send\r");
    try h.expectVisible("No request selected.");
    try h.send(":n\t");
    try testing.expectEqualStrings("new", app.command.text());
    try h.send("\r");
    try testing.expectEqual(.request, app.view_kind);
    // An untouched request leaves nothing behind.
    _ = h.press(.escape);
    try h.expectVisible("No requests yet");
    try h.expectStillRunning();
    try h.send(":q\r");
    try h.expectQuit();
}

test "delete asks first and keeps the cursor in place" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test", "three.test" });
    try h.send("gj\x04");
    try h.expectVisible("Delete this request?");
    try h.send("\r"); // Cancel is the default.
    try testing.expectEqual(3, app.entries.items.len);
    try h.send("\x04\t\r");
    try h.expectNotVisible("two.test");
    try testing.expectEqualStrings("three.test", app.current.?.url);
    try h.send("\x04\t\r\x04\t\r");
    try h.expectVisible("No requests yet");
    try h.send("\x04");
    try testing.expectEqual(null, app.confirm);
}

test "duplicate copies the request into the editor" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{"one.test"});
    try h.send("d/v2");
    _ = h.press(.escape);
    try h.expectVisible("one.test/v2");
    try testing.expectEqual(2, app.entries.items.len);
    try testing.expectEqualStrings("one.test", app.entries.items[0].url);
}

test "a mistake keeps the editor open and says what to fix" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 24);
    defer h.deinit();
    try h.send("n\r");
    try h.expectVisible("Enter a URL first.");
    try h.send("ftp://x\r");
    try h.expectVisible("Only http and https");
    try testing.expectEqual(.request, app.view_kind);
}

test "a request keeps running in the table until it is cancelled" {
    var server: http.TestServer = undefined;
    try server.start("");
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try h.send("n");
    try h.send(server.url(&url_buffer));
    try h.send("\r");
    try h.expectVisible("Press x to cancel");
    _ = h.press(.escape);
    try h.expectVisible("Sending");
    try h.send("x");
    try h.expectVisible("Cancelled");
}

test "a long table scrolls with the cursor" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 14);
    defer h.deinit();
    for (0..40) |i| {
        var buf: [16]u8 = undefined;
        try app.open(.{ .url = try std.fmt.bufPrint(&buf, "r{d}.test", .{i}) });
    }
    _ = h.press(.escape);
    try h.expectVisible("r39.test");
    try h.send("g");
    try h.expectVisible("r0.test");
    try h.expectNotVisible("r39.test");
    _ = h.press(.page_down);
    try h.expectVisible("r9.test");
}

test "every view draws at every size" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 24);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test" });
    for ([_][]const u8{ "", "/t", "\r\x04", "\r:", "resp\r", "e", "\x1b[Z\r" }) |keys| {
        try h.send(keys);
        var w: u16 = 1;
        while (w < 140) : (w += 9) {
            var height: u16 = 1;
            while (height < 40) : (height += 1) {
                _ = try h.resize(w, height);
                h.render();
            }
        }
    }
    try testing.expect(app.method.open);
    try h.send("\x03");
    try h.expectQuit();
}

test "narrow screens keep the URL readable" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 60, 16);
    defer h.deinit();
    try addRequests(&app, &.{"127.0.0.1:18765/users/1234"});
    try h.expectVisible("127.0.0.1:18765/users/1234");
    try h.expectNotVisible("AGE");
    _ = try h.resize(100, 16);
    try h.expectVisible("AGE");
}

test "the delete modal names the request and sticks to it" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 180, 48);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test", "three.test" });
    app.entries.items[1].status = .cancelled;
    app.entries.items[2].status = .cancelled;
    try h.send("/cancelled\rg\x1b[3~");
    try h.expectVisible("Delete this request?");
    try h.expectVisible("GET two.test  ");
    // The request stops matching the filter while the modal is open.
    app.entries.items[1].status = .failed;
    _ = h.tick();
    try h.send("\t\r");
    try testing.expectEqual(2, app.entries.items.len);
    try testing.expectEqualStrings("one.test", app.entries.items[0].url);
    try testing.expectEqualStrings("three.test", app.entries.items[1].url);
}

test "several requests run at once and land on their own rows" {
    var slow: http.TestServer = undefined;
    try slow.start("");
    defer slow.stop();
    var fast: http.TestServer = undefined;
    try fast.start("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n");
    defer fast.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var a: [64]u8 = undefined;
    var b: [64]u8 = undefined;
    try addRequests(&app, &.{ slow.url(&a), fast.url(&b) });
    try h.send("gsjs");
    for (0..500) |_| {
        _ = h.tick();
        if (app.entries.items[1].status != .sending) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(.sending, app.entries.items[0].status);
    try testing.expectEqual(503, app.entries.items[1].response().?.status);
    try h.expectVisible("Running:  1");

    // The filter also matches the status.
    try h.send("/503\r");
    try h.expectVisible("requests(all)[1] </503>");
    try testing.expectEqual(app.entries.items[1], app.current.?);

    // Deleting a request that is still running cancels it.
    _ = h.press(.escape);
    try h.send("g\x04\t\r");
    try testing.expectEqual(1, app.entries.items.len);
    try h.expectVisible("Running:  0");
}

test "sending again from the response replaces it" {
    var first: http.TestServer = undefined;
    try first.start("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nold");
    defer first.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url: [64]u8 = undefined;
    try h.send("n");
    try h.send(first.url(&url));
    try h.send("\r");
    try settle(&h);
    try h.expectVisible("old");

    var second: http.TestServer = undefined;
    try second.start("HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nnew");
    defer second.stop();
    try h.send("e\x15");
    try h.send(second.url(&url));
    try h.send("\x12");
    try h.expectNotVisible("old");
    try settle(&h);
    try h.expectVisible("new");
    try testing.expectEqual(1, app.entries.items.len);
}

test "a failed connection explains itself" {
    // Take a free port, then close it so nothing is listening.
    var server: http.TestServer = undefined;
    try server.start("");
    var url_buffer: [64]u8 = undefined;
    const url = server.url(&url_buffer);
    server.stop();

    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("n");
    try h.send(url);
    try h.send("\r");
    try settle(&h);
    try h.expectVisible("Connection refused.");
    _ = h.press(.escape);
    try h.expectVisible("Error");
}

test "the editor gives back what was typed" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("none.test/:/q\x1b[Z\r\x1b[B\x1b[B\r\t\tA: 1\rB: 2\t{\r}");
    _ = h.press(.escape);
    const entry = app.current.?;
    try testing.expectEqual(.PUT, entry.method);
    // `:`, `/` and `q` are text here, not commands.
    try testing.expectEqualStrings("one.test/:/q", entry.url);
    try testing.expectEqualStrings("A: 1\nB: 2", entry.headers);
    try testing.expectEqualStrings("{\n}", entry.body);

    try h.send("e");
    try h.expectVisible("PUT");
    try h.expectVisible("B: 2");
    // Escape closes the method list before it leaves the editor.
    try h.send("\x1b[Z\r");
    _ = h.press(.escape);
    try testing.expectEqual(.request, app.view_kind);
    _ = h.press(.escape);
    try testing.expectEqual(.requests, app.view_kind);
}

test "messages go away and prompts close" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send(":zzz\r");
    try h.expectVisible("No such command");
    for (0..flash_ticks) |_| _ = h.tick();
    try h.expectNotVisible("No such command");
    try h.send(":a\x7f\x7f");
    try testing.expectEqual(.closed, app.prompt_mode);
    try h.send(":\r");
    try h.expectNotVisible("No such command");
}

test "ctrl-c quits from every view" {
    for ([_][]const u8{ "", "n", ":", "/x", "\x04", "e", ":resp\r" }) |keys| {
        var app: App = .init(testing.allocator, testing.io);
        defer app.deinit();
        var h = try Harness.init(testing.allocator, &app, 80, 24);
        defer h.deinit();
        try addRequests(&app, &.{"one.test"});
        try h.send(keys);
        try h.expectStillRunning();
        try h.send("\x03");
        try h.expectQuit();
    }
}

test "age picks the largest whole unit" {
    var buf: [24]u8 = undefined;
    const cases = [_]struct { i64, []const u8 }{
        .{ -5, "0s" },     .{ 59, "59s" },  .{ 60, "1m" },
        .{ 3599, "59m" },  .{ 3600, "1h" }, .{ 86_399, "23h" },
        .{ 86_400, "1d" },
    };
    for (cases) |case| try testing.expectEqualStrings(case[1], age(&buf, case[0]));
}
