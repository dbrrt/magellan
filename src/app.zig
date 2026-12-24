//! The Magellan screen, laid out like k9s: a header with context and keys,
//! a table of requests to drill into, and `:` and `/` prompts.

const std = @import("std");
const zui = @import("zui");
const request = @import("request.zig");
const http = @import("http.zig");
const theme = @import("theme.zig");
const Entry = @import("entry.zig").Entry;
const collection = @import("collection.zig");
const Collection = collection.Collection;
const Viewer = @import("display.zig").Viewer;

const Rect = zui.Rect;

pub const version = "0.1.0";

const method_names = std.meta.fieldNames(request.Method);

/// Drawn by ziglet at build time, see build.zig.
const logo = @embedFile("logo");
const logo_width = 37;
const info_width = 32;
const header_height = 6;

const View = enum { collections, requests, request, response };
/// In tab order. Only GraphQL has variables.
const Field = enum(usize) { method, url, headers, body, variables };
const PromptMode = enum {
    closed,
    command,
    filter,
    // These ask for a collection name.
    create,
    rename,
    move,
};

const Command = enum { collections, requests, new, edit, response, send, quit };
const command_names = std.meta.fieldNames(Command);

/// Idle ticks a message stays up, at the default 100 ms per tick.
const flash_ticks = 50;

pub const App = struct {
    gpa: std.mem.Allocator,
    io: std.Io,

    view_kind: View = .requests,
    entries: std.ArrayList(*Entry) = .empty,

    /// Where collections are saved. Without it they cannot be created.
    storage: ?collection.Storage = null,
    /// Sorted by name.
    collections: std.ArrayList(*Collection) = .empty,
    /// The collection the table shows, or null for every request.
    scope: ?*Collection = null,
    /// Row in the collections view. Row 0 is `all`.
    collection_cursor: usize = 0,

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
    variables: zui.TextArea,

    // Response
    viewer: Viewer = .{},
    show_headers: bool = false,

    prompt_mode: PromptMode = .closed,
    command: zui.TextInput,
    filter: zui.TextInput,
    name: zui.TextInput,
    confirm: ?zui.Dialog = null,

    flash: []const u8 = "",
    flash_buffer: [256]u8 = undefined,
    flash_is_error: bool = false,
    flash_left: u32 = 0,
    spinner: zui.Spinner = .{},
    quit: bool = false,
    /// Set after warning that quitting would lose changes.
    warned: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) App {
        var app: App = .{
            .gpa = gpa,
            .io = io,
            .method = .{
                .options = method_names,
                .selected = 0,
                .max_popup_height = method_names.len,
                .popup_selected_style = theme.cursor(theme.row_ok),
                .focused_style = theme.cursor(theme.row_ok),
            },
            .url = .init(gpa),
            .headers = .init(gpa),
            .body = .init(gpa),
            .variables = .init(gpa),
            .command = .init(gpa),
            .filter = .init(gpa),
            .name = .init(gpa),
        };
        app.variables.placeholder = "{\"name\": \"value\"}";
        app.url.placeholder_style = theme.hint;
        app.headers.placeholder_style = theme.hint;
        app.body.placeholder_style = theme.hint;
        app.variables.placeholder_style = theme.hint;
        return app;
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |entry| entry.destroy(self.gpa);
        self.entries.deinit(self.gpa);
        for (self.collections.items) |c| c.destroy(self.gpa);
        self.collections.deinit(self.gpa);
        if (self.storage) |*storage| storage.close();
        self.visible.deinit(self.gpa);
        self.viewer.deinit(self.gpa);
        self.url.deinit();
        self.headers.deinit();
        self.body.deinit();
        self.variables.deinit();
        self.command.deinit();
        self.filter.deinit();
        self.name.deinit();
        self.* = undefined;
    }

    /// Takes ownership of `storage` and reads every collection in it.
    pub fn load(self: *App, storage: collection.Storage) !void {
        self.storage = storage;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        for (try storage.list(arena.allocator())) |name| {
            const c = try Collection.create(self.gpa, name);
            const drafts = storage.load(arena.allocator(), c) catch {
                c.destroy(self.gpa);
                self.flashErrorFmt("Could not read {s}.json, so it was left alone.", .{name});
                continue;
            };
            {
                errdefer c.destroy(self.gpa);
                try self.collections.append(self.gpa, c);
            }
            for (drafts) |draft| _ = try self.add(draft, c);
        }
        std.mem.sort(*Collection, self.collections.items, {}, Collection.lessThan);
        self.refresh();
    }

    fn add(self: *App, draft: request.Draft, c: ?*Collection) !*Entry {
        try self.visible.ensureTotalCapacity(self.gpa, self.entries.items.len + 1);
        try self.entries.ensureUnusedCapacity(self.gpa, 1);
        const entry = try Entry.create(self.gpa, draft);
        entry.collection = c;
        self.entries.appendAssumeCapacity(entry);
        return entry;
    }

    /// Adds a request to the shown collection and opens it in the editor.
    pub fn open(self: *App, draft: request.Draft) !void {
        try self.openIn(draft, self.scope);
    }

    fn openIn(self: *App, draft: request.Draft, c: ?*Collection) !void {
        const entry = try self.add(draft, c);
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
                if (key.matches('c', .{ .ctrl = true })) {
                    self.askQuit();
                } else {
                    // `:quit` asks again too, so only its Enter keeps the warning.
                    if (self.prompt_mode != .command and !key.matches(':', .{})) self.warned = false;
                    self.handleKey(key) catch |err| self.flashError(collection.describe(err));
                }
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
            .collections => try self.collectionsKey(key),
            .requests => try self.requestsKey(key),
            .request => try self.editorKey(key),
            .response => try self.responseKey(key),
        }
    }

    fn requestsKey(self: *App, key: zui.Key) !void {
        if (self.step(key, self.cursor, self.visible.items.len)) |to| return self.moveTo(to);
        switch (key.code) {
            .escape => if (self.filter.text().len > 0) self.filter.clear() else try self.showCollections(),
            .delete => self.askDelete(),
            .enter => {
                const entry = self.current orelse return;
                if (entry.status == .new) try self.edit() else self.showView(.response);
            },
            .char => |c| if (key.mods.ctrl) {
                if (c == 'd') self.askDelete();
            } else switch (c) {
                'n' => try self.run(.new),
                'e' => try self.run(.edit),
                's' => try self.run(.send),
                'd' => if (self.current) |entry| try self.openIn(entry.draft(), entry.collection),
                'm' => if (self.current != null) try self.askName(.move, ""),
                'x' => self.cancel(),
                '/' => self.prompt_mode = .filter,
                ':' => self.openCommand(),
                else => {},
            },
            else => {},
        }
    }

    /// Where a movement key takes a list cursor, or null for other keys.
    fn step(self: *const App, key: zui.Key, from: usize, len: usize) ?usize {
        const last = len -| 1;
        const to = switch (key.code) {
            .up => from -| 1,
            .down => from + 1,
            .page_up => from -| self.page,
            .page_down => from + self.page,
            .home => 0,
            .end => last,
            .char => |c| if (key.mods.ctrl or key.mods.alt) return null else switch (c) {
                'k' => from -| 1,
                'j' => from + 1,
                'g' => 0,
                'G' => last,
                else => return null,
            },
            else => return null,
        };
        return @min(to, last);
    }

    fn collectionsKey(self: *App, key: zui.Key) !void {
        if (self.step(key, self.collection_cursor, self.collections.items.len + 1)) |to| {
            self.collection_cursor = to;
        } else if (key.is(.enter)) {
            self.scope = self.selectedCollection();
            self.filter.clear();
            self.view_kind = .requests;
        } else if (key.matches('n', .{})) {
            try self.askName(.create, "");
        } else if (key.matches('r', .{})) {
            if (self.selectedCollection()) |c| try self.askName(.rename, c.name);
        } else if (key.matches('d', .{ .ctrl = true }) or key.is(.delete)) {
            self.askDelete();
        } else if (key.matches(':', .{})) {
            self.openCommand();
        }
    }

    /// The collection under the cursor, or null on the `all` row.
    fn selectedCollection(self: *const App) ?*Collection {
        if (self.collection_cursor == 0) return null;
        return self.collections.items[self.collection_cursor - 1];
    }

    fn findCollection(self: *const App, name: []const u8) ?*Collection {
        for (self.collections.items) |c| {
            if (std.ascii.eqlIgnoreCase(c.name, name)) return c;
        }
        return null;
    }

    fn selectCollection(self: *App, c: ?*Collection) void {
        self.collection_cursor = 0;
        for (self.collections.items, 1..) |other, row| {
            if (other == c) self.collection_cursor = row;
        }
    }

    fn createCollection(self: *App, name: []const u8) !*Collection {
        try collection.checkName(name);
        if (self.findCollection(name) != null) return error.NameTaken;
        const storage = self.storage orelse return error.NoStorage;
        try self.collections.ensureUnusedCapacity(self.gpa, 1);
        const c = try Collection.create(self.gpa, name);
        errdefer c.destroy(self.gpa);
        try storage.save(c, &.{});
        self.collections.appendAssumeCapacity(c);
        std.mem.sort(*Collection, self.collections.items, {}, Collection.lessThan);
        return c;
    }

    fn renameCollection(self: *App, c: *Collection, name: []const u8) !void {
        try collection.checkName(name);
        if (self.findCollection(name)) |other| if (other != c) return error.NameTaken;
        const storage = self.storage orelse return error.NoStorage;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try storage.rename(c, owned);
        self.gpa.free(c.name);
        c.name = owned;
        std.mem.sort(*Collection, self.collections.items, {}, Collection.lessThan);
        self.selectCollection(c);
    }

    fn deleteCollection(self: *App, c: *Collection) !void {
        const storage = self.storage orelse return error.NoStorage;
        try storage.delete(c);
        // These may point at the requests about to go.
        self.viewer.setText("");
        self.visible.clearRetainingCapacity();
        self.current = null;
        self.cursor = 0;
        var kept: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.collection == c) {
                entry.destroy(self.gpa);
            } else {
                self.entries.items[kept] = entry;
                kept += 1;
            }
        }
        self.entries.shrinkRetainingCapacity(kept);
        const at = std.mem.indexOfScalar(*Collection, self.collections.items, c).?;
        _ = self.collections.orderedRemove(at);
        self.collection_cursor = @min(self.collection_cursor, self.collections.items.len);
        if (self.scope == c) self.scope = null;
        c.destroy(self.gpa);
    }

    fn moveEntry(self: *App, entry: *Entry, name: []const u8) !void {
        const from = entry.collection;
        const found = self.findCollection(name);
        const to = found orelse try self.createCollection(name);
        if (to == from) return;
        // Written to its new home first, so a failure cannot lose it.
        entry.collection = to;
        self.save(to) catch |err| {
            entry.collection = from;
            return err;
        };
        self.flashInfoFmt("Moved to {s}{s}.", .{ if (found == null) "new collection " else "", to.name });
        if (from) |c| try self.save(c);
    }

    fn save(self: *App, c: *Collection) !void {
        errdefer c.unsaved = true;
        const storage = self.storage orelse return error.NoStorage;
        var drafts: std.ArrayList(request.Draft) = .empty;
        defer drafts.deinit(self.gpa);
        for (self.entries.items) |entry| {
            if (entry.collection == c and !entry.isBlank()) try drafts.append(self.gpa, entry.draft());
        }
        try storage.save(c, drafts.items);
    }

    fn askName(self: *App, mode: PromptMode, initial: []const u8) !void {
        try self.name.setText(initial);
        self.prompt_mode = mode;
    }

    fn runName(self: *App, mode: PromptMode) !void {
        const name = std.mem.trim(u8, self.name.text(), " ");
        if (name.len == 0) return;
        switch (mode) {
            .create => self.selectCollection(try self.createCollection(name)),
            .rename => if (self.selectedCollection()) |c| try self.renameCollection(c, name),
            .move => if (self.current) |entry| try self.moveEntry(entry, name),
            else => unreachable,
        }
    }

    /// Quits, unless changes could not be saved. Asking again quits anyway.
    fn askQuit(self: *App) void {
        if (self.view_kind == .request) self.store() catch {};
        var failed: ?anyerror = null;
        for (self.collections.items) |c| {
            if (c.unsaved) self.save(c) catch |err| {
                failed = err;
            };
        }
        if (failed != null and !self.warned) {
            self.warned = true;
            return self.flashErrorFmt("Not everything is saved. Quit again to lose it. {s}", .{collection.describe(failed.?)});
        }
        self.quit = true;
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
            .variables => _ = try self.variables.handleKey(key),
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
        const input = self.promptInput();
        if (key.is(.escape)) {
            input.clear();
            self.prompt_mode = .closed;
        } else if (key.is(.enter)) {
            const mode = self.prompt_mode;
            self.prompt_mode = .closed;
            switch (mode) {
                .command => try self.runTyped(),
                .filter => {},
                else => try self.runName(mode),
            }
        } else if (key.is(.backspace) and input.text().len == 0) {
            self.prompt_mode = .closed;
        } else if (key.is(.tab) or (key.is(.right) and input.cursor == input.text().len)) {
            if (self.suggestion()) |name| try input.setText(name);
        } else {
            _ = try input.handleKey(key);
        }
    }

    fn promptInput(self: *App) *zui.TextInput {
        return switch (self.prompt_mode) {
            .command => &self.command,
            .filter, .closed => &self.filter,
            .create, .rename, .move => &self.name,
        };
    }

    fn askDelete(self: *App) void {
        if (self.view_kind == .collections) {
            if (self.selectedCollection() == null) return;
        } else if (self.current == null) return;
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
        const area = zui.centered(screen, 64, 9);
        var message: [512]u8 = undefined;
        dialog.wrap = false;
        if (self.view_kind == .collections) {
            const c = self.selectedCollection() orelse return;
            const count = self.countIn(c);
            dialog.message = std.fmt.bufPrint(&message, "Delete this collection and its {d} request{s}?\n\n{s}", .{
                count, if (count == 1) "" else "s", c.name,
            }) catch "Delete this collection?";
            return dialog.render(area, buf);
        }
        const entry = self.current orelse return;
        // One line, so a long URL cannot push the question out of the box.
        const url = if (entry.url.len > 0) entry.url else "(no URL)";
        const room = area.width -| @as(u16, @intCast(2 + @tagName(entry.method).len + 1));
        const shown = zui.text.truncate(url, room);
        dialog.message = std.fmt.bufPrint(&message, "Delete this request?\n\n{s} {s}", .{
            @tagName(entry.method), shown,
        }) catch "Delete this request?";
        dialog.render(area, buf);
    }

    fn countIn(self: *const App, c: ?*Collection) usize {
        var n: usize = 0;
        for (self.entries.items) |entry| n += @intFromBool(c == null or entry.collection == c);
        return n;
    }

    fn confirmKey(self: *App, key: zui.Key) !void {
        const dialog = &self.confirm.?;
        if (key.is(.escape)) {
            self.confirm = null;
        } else if (key.is(.enter)) {
            const accepted = dialog.selected == 1;
            self.confirm = null;
            if (!accepted) return;
            if (self.view_kind == .collections) {
                if (self.selectedCollection()) |c| try self.deleteCollection(c);
            } else if (self.current) |entry| try self.remove(entry);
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
        if (self.prompt_mode == .command) return zui.Prompt.complete(self.command.text(), command_names);
        if (self.prompt_mode != .move) return null;
        for (self.collections.items) |c| {
            if (zui.Prompt.complete(self.name.text(), &.{c.name})) |name| return name;
        }
        return null;
    }

    /// Runs what was typed. An unfinished name runs its suggestion.
    fn runTyped(self: *App) !void {
        const typed = std.mem.trim(u8, self.command.text(), " ");
        if (typed.len == 0) return;
        const name = zui.Prompt.complete(typed, command_names) orelse typed;
        const command = std.meta.stringToEnum(Command, name) orelse
            return self.flashError("No such command. Try collections, requests, new, edit, response, send or quit.");
        try self.run(command);
    }

    fn run(self: *App, command: Command) !void {
        switch (command) {
            .collections => try self.showCollections(),
            .requests => try self.showRequests(),
            .new => try self.open(.{ .url = "" }),
            .quit => self.askQuit(),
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
            if (self.scope != null and entry.collection != self.scope) continue;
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
        const group = if (entry.collection) |c| c.name else "";
        for ([_][]const u8{ @tagName(entry.method), entry.url, entry.statusText(&buf), group }) |text| {
            if (std.ascii.indexOfIgnoreCase(text, needle) != null) return true;
        }
        return false;
    }

    fn remove(self: *App, entry: *Entry) !void {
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
        const c = entry.collection;
        entry.destroy(self.gpa);
        if (c) |changed| try self.save(changed);
    }

    fn edit(self: *App) !void {
        const entry = self.current orelse return;
        self.method.selected = @intFromEnum(entry.method);
        self.headers.scroll = 0;
        self.body.scroll = 0;
        self.variables.scroll = 0;
        try self.url.setText(entry.url);
        try self.headers.setText(entry.headers);
        try self.body.setText(entry.body);
        try self.variables.setText(entry.variables);
        self.focus.set(@intFromEnum(Field.url));
        self.view_kind = .request;
    }

    fn store(self: *App) !void {
        const entry = self.current orelse return;
        try entry.set(self.gpa, .{
            .method = self.editedMethod(),
            .url = self.url.text(),
            .headers = self.headers.text(),
            .body = self.body.text(),
            .variables = self.variables.text(),
        });
        // Editing goes on if the file cannot be written; quitting warns.
        if (entry.collection) |c| self.save(c) catch |err|
            self.flashErrorFmt("Not saved. {s}", .{collection.describe(err)});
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
            if (self.current) |entry| if (entry.isBlank()) try self.remove(entry);
        }
        self.view_kind = .requests;
    }

    fn showCollections(self: *App) !void {
        try self.showRequests();
        self.selectCollection(self.scope);
        self.view_kind = .collections;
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

    fn flashInfoFmt(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.flashInfo(std.fmt.bufPrint(&self.flash_buffer, fmt, args) catch &self.flash_buffer);
    }

    fn flashError(self: *App, message: []const u8) void {
        self.flashInfo(message);
        self.flash_is_error = true;
    }

    fn flashErrorFmt(self: *App, comptime fmt: []const u8, args: anytype) void {
        self.flashInfoFmt(fmt, args);
        self.flash_is_error = true;
    }

    fn field(self: *const App) Field {
        return @enumFromInt(self.focus.index);
    }

    fn editedMethod(self: *const App) request.Method {
        return @enumFromInt(self.method.selected orelse 0);
    }

    fn syncFocus(self: *App) void {
        self.focus.count = if (self.editedMethod() == .GRAPHQL) 5 else 4;
        const editing = self.view_kind == .request;
        self.method.focused = editing and self.field() == .method;
        self.url.focused = editing and self.field() == .url;
        self.headers.focused = editing and self.field() == .headers;
        self.body.focused = editing and self.field() == .body;
        self.variables.focused = editing and self.field() == .variables;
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
            .collections => self.viewCollections(content, buf),
            .requests => self.viewRequests(content, buf),
            .request => self.viewEditor(frame, content),
            .response => self.viewResponse(content, buf),
        }

        const path: []const []const u8 = switch (self.view_kind) {
            .collections => &.{"collections"},
            .requests => &.{ "collections", "requests" },
            .request => &.{ "collections", "requests", "request" },
            .response => &.{ "collections", "requests", "response" },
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
            .collections => &.{
                .{ .key = "enter", .description = "Open" },
                .{ .key = "n", .description = "New" },
                .{ .key = "r", .description = "Rename" },
                .{ .key = "ctrl-d", .description = "Delete" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .requests => &.{
                .{ .key = "enter", .description = "View" },
                .{ .key = "n", .description = "New" },
                .{ .key = "e", .description = "Edit" },
                .{ .key = "s", .description = "Send" },
                .{ .key = "d", .description = "Duplicate" },
                .{ .key = "x", .description = "Cancel" },
                .{ .key = "m", .description = "Move" },
                .{ .key = "ctrl-d", .description = "Delete" },
                .{ .key = "/", .description = "Filter" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "esc", .description = "Collections" },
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
        if (self.view_kind != .collections) if (self.current) |entry| {
            status = entry.statusText(&bufs[0]);
            if (entry.response()) |r| {
                time = std.fmt.bufPrint(&bufs[1], "{d}ms", .{r.elapsed_ms}) catch time;
                size = std.fmt.bufPrint(&bufs[2], "{Bi:.1}", .{r.body.len}) catch size;
            }
        };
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
        if (has_logo) {
            var lines = std.mem.splitScalar(u8, logo, '\n');
            var y: u16 = 0;
            while (lines.next()) |line| : (y += 1)
                _ = buf.setString(right, y, line, logo_width, theme.logo);
        }
    }

    fn viewPrompt(self: *App, frame: *zui.Frame, area: Rect) void {
        const input = self.promptInput();
        const prompt: zui.Prompt = .{
            .input = input,
            .icon = switch (self.prompt_mode) {
                .command => "🧭> ",
                .filter, .closed => "🔎> ",
                .create => "New collection> ",
                .rename => "Rename to> ",
                .move => "Move to collection> ",
            },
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

    fn viewCollections(self: *App, area: Rect, buf: *zui.Buffer) void {
        var count_buf: [24]u8 = undefined;
        const inner = panel(&.{
            .{ .text = " collections", .style = theme.title },
            .{ .text = std.fmt.bufPrint(&count_buf, "[{d}] ", .{self.collections.items.len}) catch "", .style = theme.title_count },
        }, area, buf);
        if (inner.height < 2) return;

        const max_rows = 256;
        const height: usize = @min(inner.height - 1, max_rows);
        self.page = height;
        const len = self.collections.items.len + 1;
        const offset = self.collection_cursor -| (height - 1);
        var numbers: [max_rows][24]u8 = undefined;
        var cells: [max_rows][3][]const u8 = undefined;
        var rows: [max_rows][]const []const u8 = undefined;
        var styles: [max_rows]zui.Style = undefined;
        const shown = @min(height, len - offset);
        for (0..shown) |i| {
            const c = if (offset + i == 0) null else self.collections.items[offset + i - 1];
            const unsaved = if (c) |it| it.unsaved else false;
            cells[i] = .{
                if (c) |it| it.name else "all",
                std.fmt.bufPrint(&numbers[i], "{d}", .{self.countIn(c)}) catch "?",
                if (c == null) "-" else if (unsaved) "Not saved" else "Saved",
            };
            rows[i] = &cells[i];
            styles[i] = if (unsaved) theme.row_error else theme.row_ok;
        }
        const selected = self.collection_cursor - offset;
        (zui.Table{
            .header = &.{ "NAME", "REQUESTS", "STATE" },
            .rows = rows[0..shown],
            .row_styles = styles[0..shown],
            .widths = &.{ .fill, .{ .length = 9 }, .{ .length = 10 } },
            .selected = selected,
            .header_style = theme.table_header,
            .selected_style = theme.cursor(styles[selected]),
        }).render(inner, buf);
        if (self.collections.items.len == 0 and inner.height > 4)
            (zui.Paragraph{
                .content = "No collections yet. Press n to create one.",
                .alignment = .center,
                .style = theme.row_new,
            }).render(.init(inner.x, inner.y + inner.height / 2, inner.width, 1), buf);
    }

    fn viewRequests(self: *App, area: Rect, buf: *zui.Buffer) void {
        var count_buf: [24]u8 = undefined;
        const count = std.fmt.bufPrint(&count_buf, "[{d}] ", .{self.visible.items.len}) catch "";
        const filter = self.filter.text();
        const inner = panel(&.{
            .{ .text = " requests(", .style = theme.title },
            .{ .text = if (self.scope) |c| c.name else "all", .style = theme.title_detail },
            .{ .text = ")", .style = theme.title },
            .{ .text = count, .style = theme.title_count },
            .{ .text = if (filter.len > 0) "</" else "", .style = theme.title_filter },
            .{ .text = filter, .style = theme.title_filter },
            .{ .text = if (filter.len > 0) "> " else "", .style = theme.title_filter },
        }, area, buf);
        if (inner.height < 2) return;

        if (self.visible.items.len == 0) {
            const message = if (filter.len == 0)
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
        var cells: [max_rows][7][]const u8 = undefined;
        var rows: [max_rows][]const []const u8 = undefined;
        var styles: [max_rows]zui.Style = undefined;
        const shown = self.visible.items[self.offset..@min(self.offset + height, self.visible.items.len)];
        // The URL tells rows apart, so narrow screens give it the space.
        const wide = inner.width >= 76;
        const last: usize = if (wide) 7 else 4;
        const first: usize = if (inner.width >= 98 and self.scope == null and self.collections.items.len > 0) 0 else 1;
        const header = [_][]const u8{ "COLLECTION", "METHOD", "URL", "STATUS", "TIME", "SIZE", "AGE" };
        const widths = [_]zui.Constraint{
            .{ .length = 14 }, .{ .length = 8 }, .fill, .{ .length = 9 }, .{ .length = 8 }, .{ .length = 9 }, .{ .length = 4 },
        };
        const now: std.Io.Timestamp = .now(self.io, .awake);
        for (shown, 0..) |entry, i| {
            const response = entry.response();
            cells[i] = .{
                if (entry.collection) |c| c.name else "-",
                @tagName(entry.method),
                if (entry.url.len > 0) entry.url else "(no URL)",
                entry.statusText(&text[i][0]),
                if (response) |r| std.fmt.bufPrint(&text[i][1], "{d}ms", .{r.elapsed_ms}) catch "?" else "-",
                if (response) |r| std.fmt.bufPrint(&text[i][2], "{Bi:.1}", .{r.body.len}) catch "?" else "-",
                if (entry.sent_at) |at| age(&text[i][3], @divTrunc(at.durationTo(now).toMilliseconds(), 1000)) else "-",
            };
            rows[i] = cells[i][first..last];
            styles[i] = rowStyle(entry);
        }
        const selected = self.cursor - self.offset;
        (zui.Table{
            .header = header[first..last],
            .rows = rows[0..shown.len],
            .row_styles = styles[0..shown.len],
            .widths = widths[first..last],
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
            .done => {
                const response = entry.response() orelse return theme.row_error;
                if (response.failed) return theme.row_error;
                return switch (response.status) {
                    0...299 => theme.row_ok,
                    300...399 => theme.row_redirect,
                    else => theme.row_error,
                };
            },
        };
    }

    fn viewEditor(self: *App, frame: *zui.Frame, area: Rect) void {
        const buf = frame.buffer;
        const method_area = Rect.init(area.x, area.y, 12, 3);
        const url_area = Rect.init(12, area.y, area.width - 12, 3);
        const rest = Rect.init(area.x, area.y + 3, area.width, area.height - 3);
        const method = self.editedMethod();
        const left, const body_area = split(rest, area.width >= 80);
        const headers_area, const variables_area = if (method == .GRAPHQL) split(left, false) else .{ left, null };

        self.url.placeholder, self.headers.placeholder, self.body.placeholder = switch (method) {
            .GRAPHQL => .{ "https://api.example.com/graphql", "Authorization: Bearer token", "{ users { name } }, or nothing to see the schema" },
            .GRPC => .{ "localhost:50051/package.Service/Method, or just the host to see them", "authorization: Bearer token", "{\"name\": \"value\"}" },
            else => .{ "https://api.example.com/users", "Accept: application/json", "{\"name\": \"value\"}" },
        };

        self.method.render(self.fieldBox(.method, " method ", method_area, buf), buf);

        const url_inner = self.fieldBox(.url, " url ", url_area, buf);
        self.url.scrollToCursor(url_inner.width);
        self.url.render(url_inner, buf);
        if (self.url.focused) frame.setCursor(self.url.cursorPosition(url_inner));

        viewTextArea(&self.headers, frame, self.fieldBox(.headers, if (method == .GRPC) " metadata " else " headers ", headers_area, buf));
        viewTextArea(&self.body, frame, self.fieldBox(.body, switch (method) {
            .GRAPHQL => " query ",
            .GRPC => " message ",
            else => " body ",
        }, body_area, buf));
        if (variables_area) |variables|
            viewTextArea(&self.variables, frame, self.fieldBox(.variables, " variables ", variables, buf));

        // Last, so it sits on top of the other fields.
        self.method.popup_style = theme.border_focused;
        self.method.renderPopup(self.method.popupArea(method_area, frame.area), buf);
    }

    /// Cuts an area in two, next to each other or one above the other.
    fn split(area: Rect, beside: bool) struct { Rect, Rect } {
        if (beside) {
            const width = area.width / 2;
            return .{
                .init(area.x, area.y, width, area.height),
                .init(area.x + width, area.y, area.width - width, area.height),
            };
        }
        const height = area.height / 2;
        return .{
            .init(area.x, area.y, area.width, height),
            .init(area.x, area.y + height, area.width, area.height - height),
        };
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
    for ([_][]const u8{ ":coll\r", "\r", "/t", "\r\x04", "\r:", "resp\r", "e", "\x1b[Z\r" }) |keys| {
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

/// An app whose collections live in `tmp`, as after a restart.
fn testApp(app: *App, tmp: std.testing.TmpDir) !void {
    app.* = .init(testing.allocator, testing.io);
    errdefer app.deinit();
    try app.load(try collection.testStorage(tmp));
}

fn readFile(tmp: std.testing.TmpDir, name: []const u8, buf: []u8) ![]u8 {
    return tmp.dir.readFile(testing.io, name, buf);
}

test "a collection and its requests survive a restart" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var app: App = undefined;
        try testApp(&app, tmp);
        defer app.deinit();
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        _ = h.press(.escape);
        try h.expectVisible("No collections yet");
        try h.send("npayments\r");
        try h.expectVisible("collections[1]");
        try h.send("\r");
        try h.expectVisible("requests(payments)[0]");
        try h.send("npay.test/charge\tX: 1");
        _ = h.press(.escape);
        try h.expectVisible("requests(payments)[1]");
        // A duplicate stays in the collection. Quitting saves an open edit.
        try h.send("d/2\x03");
        try h.expectQuit();
    }
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.expectVisible("COLLECTION");
    try h.expectVisible("requests(all)[2]");
    try h.expectVisible("pay.test/charge/2");
    try testing.expectEqualStrings("X: 1", app.entries.items[1].headers);
}

test "requests outside a collection are never written" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{"secret.test"});
    try h.send("\x03");
    var it = tmp.dir.iterate();
    try testing.expectEqual(null, try it.next(testing.io));
}

test "move files a request and offers existing names" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var buf: [1024]u8 = undefined;
    try addRequests(&app, &.{ "one.test", "two.test" });
    try h.send("gmusers\r");
    try h.expectVisible("Moved to new collection users.");
    try h.send("Gmus\t\r");
    try h.expectVisible("Moved to users.");
    try testing.expectEqual(1, app.collections.items.len);
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "users.json", &buf), "two.test") != null);

    // Moving on takes it out of the first file.
    try h.send("morders\r");
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "orders.json", &buf), "two.test") != null);
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "users.json", &buf), "two.test") == null);

    // So does deleting it. The filter finds a collection by name.
    try h.send("/orders\r\x04\t\r");
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "orders.json", &buf), "two.test") == null);
}

test "rename and delete a collection" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test" });
    try h.send("gmbeta\r:coll\rnalpha\r");
    try h.send("n../x\r");
    try h.expectVisible("Pick a name");
    try h.send("nBETA\r");
    try h.expectVisible("already exists");

    // `alpha` is selected. Renaming re-sorts and keeps it selected.
    try h.send("r\x15gamma\r");
    try testing.expectEqualStrings("gamma", app.selectedCollection().?.name);
    try tmp.dir.access(testing.io, "gamma.json", .{});

    try h.send("k\x04");
    try h.expectVisible("Delete this collection and its 1 request?");
    try h.send("\r");
    try testing.expectEqual(2, app.collections.items.len);
    try h.send("\x04\t\r");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "beta.json", .{}));
    try testing.expectEqual(1, app.entries.items.len);

    // `all` is not a collection.
    try h.send("g\x04r");
    try testing.expectEqual(null, app.confirm);
    try testing.expectEqual(.closed, app.prompt_mode);
    try h.send("\r");
    try h.expectVisible("two.test");
}

test "a change made elsewhere is kept, and quitting warns once" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try addRequests(&app, &.{"one.test"});
    try h.send("mapi\r");
    const theirs = "{\"requests\": []}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "api.json", .data = theirs });
    try h.send("e/v2");
    _ = h.press(.escape);
    try h.expectVisible("changed outside Magellan");
    _ = h.press(.escape);
    try h.expectVisible("Not saved");
    try h.send("\x03");
    try h.expectStillRunning();
    try h.expectVisible("Quit again to lose it.");
    // Doing anything else first warns again.
    try h.send("j\x03");
    try h.expectStillRunning();
    try h.send(":quit\r");
    try h.expectQuit();
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(theirs, try readFile(tmp, "api.json", &buf));
}

test "an unreadable collection is reported and left alone" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.json", .data = "{oops" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "" });
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.expectVisible("Could not read bad.json");
    try h.send(":coll\rnbad\r");
    try h.expectVisible("already exists");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("{oops", try readFile(tmp, "bad.json", &buf));
}

test "a GraphQL request has variables and shows errors that come with a 200" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 31\r\n\r\n{\"errors\":[{\"message\":\"nope\"}]}");
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try h.send("n");
    try h.expectNotVisible("variables");
    try h.send(server.url(&url_buffer));
    // GRAPHQL is the last but one method.
    try h.send("\x1b[Z\r\x1b[F\x1b[A\r");
    try h.expectVisible("variables");
    try h.expectVisible("query");
    try h.send("\t\t\t{ a }\t[1]\x12");
    try h.expectVisible("The variables must be a JSON object.");
    try testing.expectEqual(.request, app.view_kind);
    try h.send("\x7f\x7f\x7f{\"n\":1}\x12");
    try settle(&h);
    try h.expectVisible("body(GRAPHQL)[200 with errors]");
    try testing.expect(std.mem.endsWith(u8, server.request(), "{\"query\":\"{ a }\",\"variables\":{\"n\":1}}"));
    _ = h.press(.escape);
    try h.expectVisible("GRAPHQL");
}

test "a gRPC request to something else explains the failure" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try app.open(.{ .method = .GRPC, .url = server.url(&url_buffer) });
    _ = h.tick();
    h.render();
    try h.expectVisible("metadata");
    try h.expectVisible("message");
    try h.send("\x12");
    try settle(&h);
    try h.expectVisible("The server does not speak HTTP/2");
}
