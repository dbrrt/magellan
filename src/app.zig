//! The Magellan screen, laid out like k9s: a header with context and keys,
//! a table of requests to drill into, and `:` and `/` prompts.

const std = @import("std");
const zui = @import("zui");
const request = @import("request.zig");
const http = @import("http.zig");
const graphql = @import("graphql.zig");
const Workspace = @import("graphql_workspace.zig").Workspace;
const theme = @import("theme.zig");
const Entry = @import("entry.zig").Entry;
const Answer = @import("entry.zig").Answer;
const collection = @import("collection.zig");
const Collection = collection.Collection;
const display = @import("display.zig");
const Viewer = display.Viewer;
const AuthForm = @import("auth_form.zig").AuthForm;
const environment = @import("environment.zig");
const history = @import("history.zig");
const Environment = environment.Environment;
const vars = @import("variables.zig");

const Rect = zui.Rect;

pub const version = "0.1.0";

const method_names = std.meta.fieldNames(request.Method);

/// Drawn by ziglet at build time, see build.zig.
const logo = @embedFile("logo");
const logo_width = 37;
const info_width = 32;
const header_height = 6;
/// A GraphQL request and its response need this much to be shown together.
const workspace_width = 100;
const workspace_height = 16;
/// From here on the docs get a column of their own.
const docs_width = 150;

/// `docs` is the schema of a GraphQL server.
const View = enum { collections, requests, request, response, docs, environments, environment };
/// In tab order. Only GraphQL has variables and operations, and only gRPC a
/// .proto file.
const Field = enum { method, url, headers, body, variables, operation, proto };
/// Where something is on screen. Nothing is inside an empty area.
const Tile = struct { box: Rect = .{}, inner: Rect = .{} };
const PromptMode = enum {
    closed,
    command,
    filter,
    // These ask for the name of a collection or an environment.
    create,
    rename,
    move,
    /// Asks what to call a request.
    title,
    /// Asks for a file name for a response.
    save,
    /// Looks for text in a response.
    search,
    /// Looks for a name in the docs.
    lookup,
};

const Command = enum { collections, requests, new, edit, environments, auth, response, docs, send, quit };
const command_names = std.meta.fieldNames(Command);

/// Idle ticks a message stays up, at the default 100 ms per tick.
const flash_ticks = 50;

/// Responses are written at most this often, because every one of a collection
/// is written again.
const keep_interval_ms = 3000;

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

    /// Where the last responses are kept. Without it they are lost on quitting.
    response_storage: ?collection.Storage = null,
    /// Something changed since they were written.
    responses_changed: bool = false,
    responses_kept_at: ?std.Io.Timestamp = null,
    /// Where a response body is cut off.
    max_body: usize = http.max_body,

    /// Where environments are saved. Without it they cannot be created.
    environment_storage: ?collection.Storage = null,
    /// Sorted by name.
    environments: std.ArrayList(*Environment) = .empty,
    /// Fills in the variables of every request that is sent.
    active: ?*Environment = null,
    /// Row in the environments view. Row 0 is `none`.
    environment_cursor: usize = 0,
    /// The variables being edited, one per line.
    environment_text: zui.TextArea,
    environment_area: Rect = .{},
    /// Where `~` leads in a file name.
    home: []const u8 = "",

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
    operation: zui.TextInput,
    proto: zui.TextInput,
    gql: Workspace,
    /// Off in tests with a server that answers only once.
    fetches_schema: bool = true,
    /// Whether the last screen had room for the GraphQL editor and the
    /// response next to each other.
    wide: bool = false,
    /// Whether it had room for the docs as well.
    docs_fit: bool = false,
    /// What the last screen had, for the mouse.
    fields: std.EnumArray(Field, Tile) = .initFill(.{}),
    response_tile: Tile = .{},
    docs_tile: Tile = .{},
    method_popup: Rect = .{},

    // Response
    viewer: Viewer = .{},
    show_headers: bool = false,
    search: zui.TextInput,

    prompt_mode: PromptMode = .closed,
    command: zui.TextInput,
    filter: zui.TextInput,
    name: zui.TextInput,
    confirm: ?zui.Dialog = null,
    /// Edits the credentials of `current`.
    auth_form: ?AuthForm = null,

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
            .operation = .init(gpa),
            .proto = .init(gpa),
            .gql = .init(gpa, io),
            .environment_text = .init(gpa),
            .command = .init(gpa),
            .filter = .init(gpa),
            .name = .init(gpa),
            .search = .init(gpa),
        };
        app.variables.placeholder = "{\"name\": \"value\"}";
        app.url.placeholder_style = theme.hint;
        app.headers.placeholder_style = theme.hint;
        app.body.placeholder_style = theme.hint;
        app.variables.placeholder_style = theme.hint;
        app.operation.placeholder = "Its name, if the query has several";
        app.operation.placeholder_style = theme.hint;
        app.proto.placeholder = "~/project/service.proto, or nothing to ask the server";
        app.proto.placeholder_style = theme.hint;
        app.environment_text.placeholder = "base_url = https://api.example.com";
        app.environment_text.placeholder_style = theme.hint;
        return app;
    }

    pub fn deinit(self: *App) void {
        for (self.entries.items) |entry| entry.destroy(self.gpa);
        self.entries.deinit(self.gpa);
        for (self.collections.items) |c| c.destroy(self.gpa);
        self.collections.deinit(self.gpa);
        if (self.storage) |*storage| storage.close();
        if (self.response_storage) |*storage| storage.close();
        for (self.environments.items) |env| env.destroy(self.gpa);
        self.environments.deinit(self.gpa);
        if (self.environment_storage) |*storage| storage.close();
        self.visible.deinit(self.gpa);
        self.viewer.deinit(self.gpa);
        self.url.deinit();
        self.headers.deinit();
        self.body.deinit();
        self.variables.deinit();
        self.operation.deinit();
        self.proto.deinit();
        self.gql.deinit();
        self.environment_text.deinit();
        self.command.deinit();
        self.filter.deinit();
        self.name.deinit();
        self.search.deinit();
        self.closeAuth();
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

    /// Takes ownership of `storage` and gives the requests, which have to be
    /// loaded by now, their last responses back.
    pub fn loadResponses(self: *App, storage: collection.Storage) !void {
        self.response_storage = storage;
        const from = self.storage orelse return;
        for (self.collections.items) |c| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            // What cannot be read is replaced on quitting.
            const items = history.read(arena.allocator(), self.io, storage.dir, c.name) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => continue,
            };
            // The items of one request share an index.
            var found: std.AutoHashMapUnmanaged(usize, *Entry) = .empty;
            for (items) |item| {
                const entry = found.get(item.index) orelse try self.findSent(arena.allocator(), c, item) orelse continue;
                try found.put(arena.allocator(), item.index, entry);
                try entry.restore(self.gpa, self.io, item.response, item.location, item.sent);
            }
            c.responses = history.fingerprint(items);
        }
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const names = from.list(arena.allocator()) catch return;
        history.prune(arena.allocator(), self.io, storage.dir, names) catch {};
    }

    /// The request that a response belongs to. It can have moved, if the
    /// collection was changed outside Magellan.
    fn findSent(self: *const App, arena: std.mem.Allocator, c: *Collection, item: history.Item) !?*Entry {
        var index: usize = 0;
        var found: ?*Entry = null;
        for (self.entries.items) |entry| if (entry.collection == c) {
            defer index += 1;
            if (entry.status != .new or try history.keyOf(arena, entry.draft()) != item.key) continue;
            if (index == item.index) return entry;
            found = found orelse entry;
        };
        return found;
    }

    /// Writes the responses of every collection where they changed.
    fn keepResponses(self: *App) !void {
        const storage = self.response_storage orelse return;
        for (self.collections.items) |c| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(history.Item) = .empty;
            var older: std.ArrayList(history.Item) = .empty;
            var index: usize = 0;
            for (self.entries.items) |entry| if (entry.collection == c and !entry.isBlank()) {
                defer index += 1;
                if (entry.response() == null and entry.past.items.len == 0) continue;
                const key = try history.keyOf(a, entry.draft());
                if (entry.response()) |response| try items.append(a, itemOf(&entry.last, response, index, key));
                for (entry.past.items) |*answer|
                    if (answer.response()) |response| try older.append(a, itemOf(answer, response, index, key));
            };
            try items.appendSlice(a, older.items);
            const now = history.fingerprint(items.items);
            if (now == c.responses) continue;
            try history.write(a, self.io, storage.dir, c.name, items.items);
            c.responses = now;
        }
    }

    fn itemOf(answer: *const Answer, response: request.Response, index: usize, key: u64) history.Item {
        return .{ .index = index, .key = key, .sent = answer.sent_ms, .location = answer.location, .response = response };
    }

    /// Writes the responses while Magellan runs, so that not many are lost if
    /// it is killed.
    fn keepSoon(self: *App) void {
        if (!self.responses_changed) return;
        const now: std.Io.Timestamp = .now(self.io, .awake);
        if (self.responses_kept_at) |at| if (at.durationTo(now).toMilliseconds() < keep_interval_ms) return;
        self.responses_changed = false;
        self.keepResponses() catch |err| self.flashErrorFmt("The responses are not saved. {s}", .{collection.describe(err)});
        self.responses_kept_at = .now(self.io, .awake);
    }

    /// Takes ownership of `storage`, reads every environment in it, and goes
    /// back to the one that was in use.
    pub fn loadEnvironments(self: *App, storage: collection.Storage) !void {
        self.environment_storage = storage;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        for (try storage.list(arena.allocator())) |name| {
            try self.environments.ensureUnusedCapacity(self.gpa, 1);
            const env = try Environment.create(self.gpa, name);
            env.load(self.gpa, storage) catch {
                env.destroy(self.gpa);
                self.flashErrorFmt("Could not read the environment {s}.json, so it was left alone.", .{name});
                continue;
            };
            self.environments.appendAssumeCapacity(env);
        }
        self.active = self.findEnvironment(environment.readActive(arena.allocator(), storage));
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
            if (!entry.collect()) continue;
            self.responses_changed = true;
            if (entry == self.current and entry.shown == 0) self.showResponse();
        }
        switch (event) {
            .key => |pressed| if (readable(pressed)) |key| {
                if (key.matches('c', .{ .ctrl = true })) {
                    self.askQuit();
                } else {
                    // `:quit` asks again too, so only its Enter keeps the warning.
                    if (self.prompt_mode != .command and !key.matches(':', .{})) self.warned = false;
                    self.handleKey(key) catch |err| self.explain(err);
                }
            },
            .mouse => |mouse| self.handleMouse(mouse) catch |err| self.explain(err),
            .tick => {
                self.spinner.tick();
                self.flash_left -|= 1;
                self.keepSoon();
            },
            .resize => {},
        }
        // While a modal is open the cursor must stay on the request it is about,
        // even if that request finishes and stops matching the filter.
        if (self.view_kind == .requests and self.confirm == null and self.auth_form == null) self.refresh();
        self.syncFocus();
        self.syncWorkspace();
        return if (self.quit) .quit else .none;
    }

    /// Control characters must not end up in a text, where nobody sees them.
    /// Terminals send ctrl-space as one of them.
    fn readable(key: zui.Key) ?zui.Key {
        if (!key.is(.char)) return key;
        const c = key.code.char;
        if (c == 0) return .{ .code = .{ .char = ' ' }, .mods = .{ .ctrl = true, .alt = key.mods.alt } };
        return if (c < 0x20 or (c >= 0x7f and c < 0xa0)) null else key;
    }

    fn explain(self: *App, err: anyerror) void {
        if (err == error.UnfilledVariable) if (self.current) |entry| if (entry.draft().missing(self.activeVariables())) |name| {
            return if (self.active) |env|
                self.flashErrorFmt("{{{{{s}}}}} has no value in {s}. Set it with :environments.", .{ name, env.file.name })
            else
                self.flashErrorFmt("{{{{{s}}}}} has no value. Pick an environment with :environments.", .{name});
        };
        self.flashError(collection.describe(err));
    }

    fn handleKey(self: *App, key: zui.Key) !void {
        if (self.confirm != null) return self.confirmKey(key);
        if (self.auth_form != null) return self.authKey(key);
        if (self.prompt_mode != .closed) return self.promptKey(key);
        switch (self.view_kind) {
            .collections => try self.collectionsKey(key),
            .requests => try self.requestsKey(key),
            .request => try self.editorKey(key),
            .response => try self.responseKey(key),
            .docs => try self.docsKey(key),
            .environments => try self.environmentsKey(key),
            .environment => try self.environmentKey(key),
        }
    }

    fn handleMouse(self: *App, mouse: zui.MouseEvent) !void {
        if (self.confirm != null or self.auth_form != null) return;
        switch (mouse.action) {
            .scroll_up => try self.scroll(mouse.position(), .{ .code = .up }),
            .scroll_down => try self.scroll(mouse.position(), .{ .code = .down }),
            .press => if (mouse.button == .left and self.prompt_mode == .closed) try self.click(mouse.position()),
            .release, .drag => {},
        }
    }

    /// Scrolls what is under the mouse, without going there. Lists and texts
    /// move their cursor, as the arrow keys do.
    fn scroll(self: *App, at: zui.Position, key: zui.Key) !void {
        for (0..zui.MouseEvent.scroll_step) |_| {
            if (self.method.open) {
                _ = self.method.handleKey(key);
                continue;
            }
            switch (self.view_kind) {
                .request, .response, .docs => if (self.response_tile.box.contains(at)) {
                    _ = self.viewer.handleKey(key);
                } else if (self.docs_tile.box.contains(at)) {
                    _ = try self.gql.docs.handleKey(key);
                } else if (self.view_kind == .request and self.prompt_mode == .closed) switch (self.field()) {
                    .headers, .body, .variables => |which| if (self.fields.get(which).box.contains(at)) try self.editorKey(key),
                    else => {},
                },
                else => if (self.prompt_mode == .closed) try self.handleKey(key),
            }
        }
    }

    /// Goes to the tile that is clicked, and to the place in its text.
    fn click(self: *App, at: zui.Position) !void {
        switch (self.view_kind) {
            .request, .response, .docs => {},
            .environment => return clickText(&self.environment_text, self.environment_area, at),
            else => return,
        }
        // Lists on top of the tiles go first.
        const was_open = self.method.open;
        if (was_open) {
            const inner = (zui.Block{}).innerArea(self.method_popup);
            if (inner.contains(at)) {
                self.method.highlight = self.method.offset + (at.y - inner.y);
                _ = self.method.handleKey(.{ .code = .enter });
                return;
            }
            self.method.closePopup();
        }
        if (self.view_kind == .request and self.editedMethod() == .GRAPHQL and try self.gql.clickPopup(&self.body, at)) return;

        for (std.enums.values(Field)) |which| {
            const tile = self.fields.get(which);
            if (!tile.box.contains(at)) continue;
            self.focusEditor(which);
            self.gql.closePopup();
            switch (which) {
                .method => if (!was_open) self.method.openPopup(),
                .url => clickInput(&self.url, tile.inner, at),
                .headers => clickText(&self.headers, tile.inner, at),
                .body => clickText(&self.body, tile.inner, at),
                .variables => clickText(&self.variables, tile.inner, at),
                .operation => clickInput(&self.operation, tile.inner, at),
                .proto => clickInput(&self.proto, tile.inner, at),
            }
            return;
        }
        const to: View = if (self.response_tile.box.contains(at)) .response else if (self.docs_tile.box.contains(at)) .docs else return;
        // Everything outside the editor works with what is stored.
        if (self.view_kind == .request) try self.store();
        self.view_kind = to;
    }

    fn clickText(editor: *zui.TextArea, area: Rect, at: zui.Position) void {
        if (!area.contains(at)) return;
        const text = editor.text();
        var start: usize = 0;
        for (0..@as(usize, editor.scroll) + (at.y - area.y)) |_|
            start = (std.mem.indexOfScalarPos(u8, text, start, '\n') orelse {
                editor.cursor = text.len;
                return;
            }) + 1;
        const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
        editor.cursor = start + zui.text.truncate(text[start..end], at.x - area.x).len;
    }

    fn clickInput(input: *zui.TextInput, area: Rect, at: zui.Position) void {
        if (area.contains(at)) input.cursor = zui.text.truncate(input.text(), input.offset + (at.x - area.x)).len;
    }

    fn requestsKey(self: *App, key: zui.Key) !void {
        if (self.step(key, self.cursor, self.visible.items.len)) |to| return self.moveTo(to);
        switch (key.code) {
            .escape => if (self.filter.text().len > 0) self.filter.clear() else try self.showCollections(),
            .delete => self.askDelete(),
            .enter => {
                const entry = self.current orelse return;
                if (entry.status == .new) try self.edit() else try self.showSaved(entry);
            },
            .char => |c| if (key.mods.ctrl) {
                if (c == 'd') self.askDelete();
            } else switch (c) {
                'n' => try self.run(.new),
                'e' => try self.run(.edit),
                'a' => try self.run(.auth),
                's' => try self.run(.send),
                'd' => if (self.current) |entry| try self.openIn(entry.draft(), entry.collection),
                'm' => if (self.current != null) try self.askName(.move, ""),
                'r' => if (self.current) |entry| try self.askName(.title, entry.name),
                'v' => self.showEnvironments(),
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
        if (self.response_storage) |responses| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            // If this fails, they are written again on quitting.
            history.rename(arena.allocator(), self.io, responses.dir, c.name, owned) catch {
                c.responses = 0;
            };
        }
        self.gpa.free(c.name);
        c.name = owned;
        std.mem.sort(*Collection, self.collections.items, {}, Collection.lessThan);
        self.selectCollection(c);
    }

    fn deleteCollection(self: *App, c: *Collection) !void {
        const storage = self.storage orelse return error.NoStorage;
        try storage.delete(c);
        if (self.response_storage) |responses| {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            // If this fails, the next start tries again.
            history.delete(arena.allocator(), self.io, responses.dir, c.name) catch {};
        }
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

    // --- environments -----------------------------------------------------

    fn environmentsKey(self: *App, key: zui.Key) !void {
        if (self.step(key, self.environment_cursor, self.environments.items.len + 1)) |to| {
            self.environment_cursor = to;
        } else if (key.is(.enter)) {
            try self.useEnvironment(self.selectedEnvironment());
            self.view_kind = .requests;
        } else if (key.is(.escape)) {
            self.view_kind = .requests;
        } else if (key.matches('n', .{})) {
            try self.askName(.create, "");
        } else if (key.matches('e', .{})) {
            if (self.selectedEnvironment()) |env| try self.editEnvironment(env);
        } else if (key.matches('r', .{})) {
            if (self.selectedEnvironment()) |env| try self.askName(.rename, env.file.name);
        } else if (key.matches('d', .{ .ctrl = true }) or key.is(.delete)) {
            self.askDelete();
        } else if (key.matches(':', .{})) {
            self.openCommand();
        }
    }

    fn environmentKey(self: *App, key: zui.Key) !void {
        if (!key.is(.escape)) {
            _ = try self.environment_text.handleKey(key);
            return;
        }
        // A mistake keeps the editor open, with the reason below it.
        try self.storeEnvironment();
        self.view_kind = .environments;
    }

    fn editEnvironment(self: *App, env: *Environment) !void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        try self.environment_text.setText(try vars.format(arena.allocator(), env.variables));
        self.environment_text.scroll = 0;
        self.view_kind = .environment;
    }

    fn storeEnvironment(self: *App) !void {
        const env = self.selectedEnvironment() orelse return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        try env.set(self.gpa, try vars.parse(arena.allocator(), self.environment_text.text()));
        // As with requests, the change counts even if the file cannot be written.
        self.saveEnvironment(env) catch |err| self.flashErrorFmt("Not saved. {s}", .{collection.describe(err)});
    }

    fn saveEnvironment(self: *App, env: *Environment) !void {
        errdefer env.file.unsaved = true;
        try env.save(self.gpa, self.environment_storage orelse return error.NoStorage);
    }

    /// The environment under the cursor, or null on the `none` row.
    fn selectedEnvironment(self: *const App) ?*Environment {
        if (self.environment_cursor == 0) return null;
        return self.environments.items[self.environment_cursor - 1];
    }

    fn selectEnvironment(self: *App, env: ?*Environment) void {
        self.environment_cursor = 0;
        for (self.environments.items, 1..) |other, row| {
            if (other == env) self.environment_cursor = row;
        }
    }

    fn findEnvironment(self: *const App, name: []const u8) ?*Environment {
        for (self.environments.items) |env| {
            if (std.ascii.eqlIgnoreCase(env.file.name, name)) return env;
        }
        return null;
    }

    fn checkEnvironmentName(self: *const App, name: []const u8, own: ?*Environment) !void {
        try collection.checkName(name);
        // `none` is the row that stops using one.
        if (std.ascii.eqlIgnoreCase(name, "none")) return error.BadName;
        if (self.findEnvironment(name)) |other| if (other != own) return error.NameTaken;
    }

    fn createEnvironment(self: *App, name: []const u8) !void {
        try self.checkEnvironmentName(name, null);
        const storage = self.environment_storage orelse return error.NoStorage;
        try self.environments.ensureUnusedCapacity(self.gpa, 1);
        const env = try Environment.create(self.gpa, name);
        {
            errdefer env.destroy(self.gpa);
            try env.save(self.gpa, storage);
        }
        self.environments.appendAssumeCapacity(env);
        std.mem.sort(*Environment, self.environments.items, {}, Environment.lessThan);
        self.selectEnvironment(env);
        try self.editEnvironment(env);
    }

    fn renameEnvironment(self: *App, env: *Environment, name: []const u8) !void {
        try self.checkEnvironmentName(name, env);
        const storage = self.environment_storage orelse return error.NoStorage;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try storage.rename(env.file, owned);
        self.gpa.free(env.file.name);
        env.file.name = owned;
        std.mem.sort(*Environment, self.environments.items, {}, Environment.lessThan);
        self.selectEnvironment(env);
        if (self.active == env) self.rememberActive();
    }

    fn deleteEnvironment(self: *App, env: *Environment) !void {
        const storage = self.environment_storage orelse return error.NoStorage;
        try storage.delete(env.file);
        const at = std.mem.indexOfScalar(*Environment, self.environments.items, env).?;
        _ = self.environments.orderedRemove(at);
        self.environment_cursor = @min(self.environment_cursor, self.environments.items.len);
        if (self.active == env) {
            self.active = null;
            self.rememberActive();
        }
        env.destroy(self.gpa);
    }

    fn useEnvironment(self: *App, env: ?*Environment) !void {
        self.active = env;
        if (env) |e| self.flashInfoFmt("Using {s}.", .{e.file.name}) else self.flashInfo("Using no environment.");
        self.rememberActive();
    }

    /// Only a convenience for the next start, so a failure is just mentioned.
    fn rememberActive(self: *App) void {
        const storage = self.environment_storage orelse return;
        environment.writeActive(storage, if (self.active) |env| env.file.name else "") catch
            self.flashError("The choice of environment could not be saved for the next start.");
    }

    fn activeVariables(self: *const App) []const vars.Variable {
        return if (self.active) |env| env.variables else &.{};
    }

    fn showEnvironments(self: *App) void {
        self.selectEnvironment(self.active);
        self.view_kind = .environments;
    }

    // --- requests ---------------------------------------------------------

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
        // Responses are found again by what was sent, and where that is.
        self.responses_changed = true;
    }

    fn askName(self: *App, mode: PromptMode, initial: []const u8) !void {
        try self.name.setText(initial);
        self.prompt_mode = mode;
    }

    fn runName(self: *App, mode: PromptMode) !void {
        const name = std.mem.trim(u8, self.name.text(), " ");
        if (mode == .save) return if (name.len > 0) self.saveResponse(name);
        if (mode == .title) {
            // Without a name, the request goes by its URL again.
            const entry = self.current orelse return;
            var draft = entry.draft();
            draft.name = name;
            return self.change(entry, draft);
        }
        if (name.len == 0) return;
        const environments = self.view_kind == .environments;
        switch (mode) {
            .create => if (environments) try self.createEnvironment(name) else self.selectCollection(try self.createCollection(name)),
            .rename => if (environments) {
                if (self.selectedEnvironment()) |env| try self.renameEnvironment(env, name);
            } else if (self.selectedCollection()) |c| try self.renameCollection(c, name),
            .move => if (self.current) |entry| try self.moveEntry(entry, name),
            else => unreachable,
        }
    }

    /// Quits, unless changes could not be saved. Asking again quits anyway.
    fn askQuit(self: *App) void {
        if (self.view_kind == .request) self.store() catch {};
        var failed: ?anyerror = null;
        if (self.view_kind == .environment) self.storeEnvironment() catch |err| {
            failed = err;
        };
        for (self.environments.items) |env| {
            if (env.file.unsaved) self.saveEnvironment(env) catch |err| {
                failed = err;
            };
        }
        for (self.collections.items) |c| {
            if (c.unsaved) self.save(c) catch |err| {
                failed = err;
            };
        }
        self.keepResponses() catch |err| {
            failed = err;
        };
        if (failed != null and !self.warned) {
            self.warned = true;
            return self.flashErrorFmt("Not everything is saved. Quit again to lose it. {s}", .{collection.describe(failed.?)});
        }
        self.quit = true;
    }

    fn editorKey(self: *App, key: zui.Key) !void {
        if (key.matches('r', .{ .ctrl = true })) return self.sendEdited();
        if (key.matches('t', .{ .ctrl = true })) return self.openAuth();
        if (key.matches('x', .{ .ctrl = true })) return self.cancel();
        if (!self.method.open and self.editedMethod() == .GRAPHQL) {
            if (key.matches('g', .{ .ctrl = true })) return self.openDocs();
            if (self.field() == .body and try self.gql.queryKey(&self.body, key)) {
                if (key.matches(' ', .{ .ctrl = true }) and self.gql.popup == null)
                    self.flashInfo(if (self.gql.schema != null)
                        "There is nothing to suggest here."
                    else if (self.gql.job != null)
                        "The schema is still loading."
                    else
                        "There are no suggestions without a schema.");
                return;
            }
            if (self.workspace() and key.is(.tab) and !key.mods.shift and self.focus.isLast()) {
                try self.store();
                self.view_kind = .response;
                return;
            }
        }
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
            .operation => _ = try self.operation.handleKey(key),
            .proto => _ = try self.proto.handleKey(key),
        }
    }

    fn openDocs(self: *App) !void {
        // Everything outside the editor works with what is stored.
        try self.store();
        try self.gql.openDocs(&self.body);
        self.view_kind = .docs;
    }

    fn docsKey(self: *App, key: zui.Key) !void {
        if (key.is(.escape) or key.is(.backspace) or key.is(.left)) {
            if (self.gql.docs.back() or !key.is(.escape)) return;
            self.gql.show_docs = false;
            return self.focusEditor(.body);
        }
        // The panel stays open next to the query.
        if (key.is(.tab)) return self.focusEditor(.body);
        if (key.matches('g', .{ .ctrl = true })) {
            self.gql.show_docs = false;
            return self.focusEditor(.body);
        }
        if (key.matches('r', .{ .ctrl = true })) return self.sendEdited();
        if (key.matches('r', .{})) return self.gql.reload();
        if (key.matches('/', .{})) {
            self.prompt_mode = .lookup;
            return;
        }
        if (key.matches('i', .{})) {
            const name = try self.gql.insertPicked(&self.body);
            try self.store();
            return self.flashInfoFmt("Inserted {s}.", .{zui.text.truncate(name, 60)});
        }
        if (key.matches(':', .{})) return self.openCommand();
        _ = try self.gql.docs.handleKey(key);
    }

    /// Goes back to the editor, which still has the text of this request.
    fn focusEditor(self: *App, which: Field) void {
        // The last field of gRPC is where GraphQL has its variables.
        self.focus.set(if (which == .proto) 4 else @intFromEnum(which));
        self.view_kind = .request;
    }

    /// Whether the GraphQL editor and the response are shown together.
    fn workspace(self: *const App) bool {
        return self.wide and self.editedMethod() == .GRAPHQL;
    }

    fn syncWorkspace(self: *App) void {
        self.gql.collect();
        const editing = self.view_kind == .request and self.field() == .body;
        if (!editing) self.gql.closePopup();
        switch (self.view_kind) {
            .request, .response, .docs => {},
            else => return,
        }
        if (self.editedMethod() != .GRAPHQL) return;
        const entry = self.current orelse return;
        const asks = self.view_kind == .docs or (self.view_kind == .request and switch (self.field()) {
            .body, .variables, .operation => true,
            // The URL and the headers may be half typed.
            else => false,
        });
        if (asks and self.fetches_schema and self.auth_form == null)
            self.gql.fetch(self.edited(entry), self.context());
        self.gql.check(self.body.text(), self.variables.text(), self.operation.text());
    }

    fn responseKey(self: *App, key: zui.Key) !void {
        if (self.workspace()) {
            if (key.is(.tab)) return self.focusEditor(if (key.mods.shift) .operation else .method);
            if (key.matches('e', .{})) return self.focusEditor(.body);
            if (key.matches('g', .{ .ctrl = true })) return self.openDocs();
        }
        if (key.is(.escape)) return if (self.search.text().len > 0) self.search.clear() else self.showRequests();
        if (key.matches('/', .{})) {
            self.search.clear();
            self.prompt_mode = .search;
            return;
        }
        if (key.matches('n', .{})) return self.find(.next);
        if (key.code == .char and key.code.char == 'N') return self.find(.previous);
        if (key.matches('f', .{})) return self.follow();
        if (key.matches('[', .{})) return self.showOlder();
        if (key.matches(']', .{})) return self.showNewer();
        if (key.matches('p', .{})) return self.turnPart(true);
        if (key.code == .char and key.code.char == 'P') return self.turnPart(false);
        if (key.matches('w', .{})) {
            if (self.finishedResponse() == null) return self.flashError("There is no response to save.");
            return self.askName(.save, "");
        }
        if (key.matches('h', .{}) or key.is(.left) or key.is(.right)) {
            self.show_headers = !self.show_headers;
            return self.showResponse();
        }
        if (key.matches('e', .{})) return self.run(.edit);
        if (key.matches('a', .{})) return self.run(.auth);
        if (key.matches('s', .{})) return self.run(.send);
        if (key.matches('x', .{})) return self.cancel();
        if (key.matches(':', .{})) return self.openCommand();
        _ = self.viewer.handleKey(key);
    }

    /// The response that is looked at, if there is one.
    fn finishedResponse(self: *const App) ?request.Response {
        return (self.current orelse return null).viewed().response();
    }

    fn showOlder(self: *App) void {
        const entry = self.current orelse return;
        if (entry.shown == entry.past.items.len) return self.flashError("There is no earlier response.");
        entry.shown += 1;
        self.showResponse();
    }

    fn showNewer(self: *App) void {
        const entry = self.current orelse return;
        if (entry.shown == 0) return self.flashError("This is the last response.");
        entry.shown -= 1;
        self.showResponse();
    }

    fn turnPart(self: *App, forward: bool) void {
        const response = self.finishedResponse() orelse return;
        const answer = self.current.?.viewed();
        const count = display.partCount(response);
        if (self.show_headers or count == 1) return self.flashError("All of it is shown.");
        if (forward and answer.part + 1 == count) return self.flashError("This is the last part.");
        if (!forward and answer.part == 0) return self.flashError("This is the first part.");
        self.showPart(if (forward) answer.part + 1 else answer.part - 1);
    }

    fn showPart(self: *App, part: usize) void {
        // The viewer points into the text that is about to go.
        self.viewer.setText("");
        self.current.?.viewed().turnTo(part);
        self.showResponse();
    }

    fn find(self: *App, direction: Viewer.Direction) void {
        const needle = self.search.text();
        if (needle.len == 0) return self.flashError("Press / to say what to look for.");
        if (!self.findInParts(needle, direction)) self.flashErrorFmt("Nothing matches {s}.", .{zui.text.truncate(needle, 60)});
    }

    /// Looks through the other parts of a long body too, before it goes around.
    fn findInParts(self: *App, needle: []const u8, direction: Viewer.Direction) bool {
        const response = self.finishedResponse() orelse return self.viewer.find(needle, direction, true);
        const count = if (self.show_headers) 1 else display.partCount(response);
        if (count == 1) return self.viewer.find(needle, direction, true);
        if (self.viewer.find(needle, direction, false)) return true;
        const answer = self.current.?.viewed();
        const start = answer.part;
        for (1..count + 1) |turn| {
            const part = (if (direction == .previous) start + count - turn else start + turn) % count;
            if (!display.partContains(response, part, needle)) continue;
            if (part != answer.part) self.showPart(part);
            if (self.viewer.find(needle, if (direction == .previous) .bottom else .top, false)) return true;
        }
        return false;
    }

    fn follow(self: *App) !void {
        const entry = self.current orelse return;
        if (entry.shown > 0) return self.flashError("Only the last response can be followed. Press ] to go back to it.");
        try entry.follow(self.gpa, self.io);
        // The viewer pointed into the response that is gone now.
        self.viewer.setText("");
    }

    /// Writes the body as it was received, not as it is shown.
    fn saveResponse(self: *App, typed: []const u8) !void {
        const response = self.finishedResponse() orelse return self.flashError("There is no response to save.");
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const path = try request.expandHome(arena.allocator(), typed, self.home);
        self.writeNew(path, response.body) catch |err| return self.flashErrorFmt("Not saved. {s}", .{switch (err) {
            error.PathAlreadyExists => "That file already exists.",
            error.FileNotFound, error.NotDir => "That folder does not exist.",
            else => collection.describe(err),
        }});
        self.flashInfoFmt("Saved {Bi:.1} to {s}.{s}", .{
            response.body.len, zui.text.truncate(path, 120), if (response.truncated) " The rest was cut off." else "",
        });
    }

    fn writeNew(self: *App, path: []const u8, bytes: []const u8) !void {
        const dir = std.Io.Dir.cwd();
        // Responses can hold tokens, so as with collections only the owner may
        // read the file.
        const file = try dir.createFile(self.io, path, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer file.close(self.io);
        errdefer dir.deleteFile(self.io, path) catch {};
        try file.writeStreamingAll(self.io, bytes);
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
                .filter, .lookup => {},
                .search => if (input.text().len > 0) self.find(.first),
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
            .create, .rename, .move, .title, .save => &self.name,
            .search => &self.search,
            .lookup => &self.gql.docs.search,
        };
    }

    fn askDelete(self: *App) void {
        if (self.view_kind == .collections) {
            if (self.selectedCollection() == null) return;
        } else if (self.view_kind == .environments) {
            if (self.selectedEnvironment() == null) return;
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
        if (self.view_kind == .environments) {
            const env = self.selectedEnvironment() orelse return;
            const count = env.variables.len;
            dialog.message = std.fmt.bufPrint(&message, "Delete this environment and its {d} variable{s}?\n\n{s}", .{
                count, if (count == 1) "" else "s", env.file.name,
            }) catch "Delete this environment?";
            return dialog.render(area, buf);
        }
        const entry = self.current orelse return;
        // One line, so a long URL cannot push the question out of the box.
        const url = if (entry.name.len > 0) entry.name else if (entry.url.len > 0) entry.url else "(no URL)";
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
            } else if (self.view_kind == .environments) {
                if (self.selectedEnvironment()) |env| try self.deleteEnvironment(env);
            } else if (self.current) |entry| try self.remove(entry);
        } else if (key.is(.left) or (key.is(.tab) and key.mods.shift)) {
            dialog.selectPrevious();
        } else if (key.is(.right) or key.is(.tab)) {
            dialog.selectNext();
        }
    }

    fn openAuth(self: *App) !void {
        const entry = self.current orelse return;
        self.method.closePopup();
        self.closeAuth();
        self.auth_form = try .init(self.gpa, entry.auth);
    }

    fn closeAuth(self: *App) void {
        if (self.auth_form) |*form| form.deinit();
        self.auth_form = null;
    }

    fn authKey(self: *App, key: zui.Key) !void {
        const form = &self.auth_form.?;
        switch (try form.handleKey(key)) {
            .open => {},
            .cancel => self.closeAuth(),
            .save => {
                const entry = self.current orelse return self.closeAuth();
                // A mistake keeps the modal open, with the reason below it.
                try form.value().check();
                var draft = if (self.view_kind == .request) self.edited(entry) else entry.draft();
                draft.auth = form.value();
                try self.change(entry, draft);
                self.closeAuth();
            },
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
            return self.flashError("No such command. Try collections, requests, new, edit, environments, auth, response, docs, send or quit.");
        try self.run(command);
    }

    fn run(self: *App, command: Command) !void {
        switch (command) {
            .collections => try self.showCollections(),
            .environments => {
                try self.showRequests();
                self.showEnvironments();
            },
            .requests => try self.showRequests(),
            .new => try self.open(.{ .url = "" }),
            .quit => self.askQuit(),
            .edit, .auth, .response, .docs, .send => {
                const entry = self.current orelse return self.flashError("No request selected.");
                switch (command) {
                    .edit => try self.edit(),
                    .auth => try self.openAuth(),
                    .response => try self.showSaved(entry),
                    .docs => {
                        if (entry.method != .GRAPHQL) return self.flashError("Only GraphQL requests have docs.");
                        if (self.view_kind == .docs) return;
                        try self.edit();
                        try self.openDocs();
                    },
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
        for ([_][]const u8{ @tagName(entry.method), entry.url, entry.name, entry.statusText(&buf), group }) |text| {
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
        try self.fillEditor(entry);
        self.focus.set(@intFromEnum(Field.url));
        self.showView(.request);
    }

    /// Shows the last response, with the request next to it for GraphQL.
    fn showSaved(self: *App, entry: *Entry) !void {
        try self.fillEditor(entry);
        self.showView(.response);
    }

    fn fillEditor(self: *App, entry: *const Entry) !void {
        self.gql.show_docs = false;
        self.gql.closePopup();
        self.method.selected = @intFromEnum(entry.method);
        self.headers.scroll = 0;
        self.body.scroll = 0;
        self.variables.scroll = 0;
        try self.url.setText(entry.url);
        try self.headers.setText(entry.headers);
        try self.body.setText(entry.body);
        try self.variables.setText(entry.variables);
        try self.operation.setText(entry.operation);
        try self.proto.setText(entry.proto);
    }

    fn store(self: *App) !void {
        const entry = self.current orelse return;
        try self.change(entry, self.edited(entry));
    }

    fn edited(self: *const App, entry: *const Entry) request.Draft {
        return .{
            .method = self.editedMethod(),
            .url = self.url.text(),
            .headers = self.headers.text(),
            .body = self.body.text(),
            .variables = self.variables.text(),
            .operation = self.operation.text(),
            .proto = self.proto.text(),
            .name = entry.name,
            .auth = entry.auth,
        };
    }

    fn change(self: *App, entry: *Entry, draft: request.Draft) !void {
        try entry.set(self.gpa, draft);
        // Editing goes on if the file cannot be written; quitting warns.
        if (entry.collection) |c| self.save(c) catch |err|
            self.flashErrorFmt("Not saved. {s}", .{collection.describe(err)});
    }

    fn sendEdited(self: *App) !void {
        self.method.closePopup();
        self.gql.closePopup();
        try self.store();
        const entry = self.current orelse return;
        // A mistake keeps the editor open, with the reason below it.
        try self.send(entry);
        if (!self.workspace()) return self.showView(.response);
        // The response is in view already, so writing goes on.
        if (self.docsCoverResponse()) {
            self.gql.show_docs = false;
            if (self.view_kind == .docs) self.focusEditor(.body);
        }
        self.showView(self.view_kind);
    }

    fn send(self: *App, entry: *Entry) !void {
        // The viewer points into the response that is about to go.
        if (entry == self.current) self.viewer.setText("");
        try entry.send(self.gpa, self.io, self.context());
    }

    fn context(self: *const App) request.Context {
        return .{ .variables = self.activeVariables(), .home = self.home, .max_body = self.max_body };
    }

    fn cancel(self: *App) void {
        const entry = self.current orelse return;
        if (entry.status != .sending) return;
        if (entry.events() > 0) {
            entry.last.job.?.stop();
            entry.shown = 0;
            if (entry.collect()) self.showResponse();
            self.responses_changed = true;
            return self.flashInfo("Stopped listening.");
        }
        entry.cancel();
        self.flashInfo("Request cancelled.");
    }

    fn showRequests(self: *App) !void {
        if (self.view_kind == .request) try self.store();
        switch (self.view_kind) {
            .request, .response, .docs => if (self.current) |entry| if (entry.isBlank()) try self.remove(entry),
            else => {},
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
        self.search.clear();
        if (self.current) |entry| entry.shown = 0;
        self.showResponse();
    }

    fn showResponse(self: *App) void {
        const entry = self.current orelse return;
        const answer = entry.viewed();
        // An answer that did not arrive yet has no text.
        answer.format() catch |err| self.explain(err);
        self.viewer.setText(if (self.show_headers) answer.headers else answer.body);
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
        if (self.focus.index < 4) return @enumFromInt(self.focus.index);
        if (self.editedMethod() == .GRPC) return .proto;
        return if (self.focus.index == 4) .variables else .operation;
    }

    fn editedMethod(self: *const App) request.Method {
        return @enumFromInt(self.method.selected orelse 0);
    }

    fn syncFocus(self: *App) void {
        self.focus.count = switch (self.editedMethod()) {
            .GRAPHQL => 6,
            .GRPC => 5,
            else => 4,
        };
        const editing = self.view_kind == .request and self.auth_form == null;
        self.method.focused = editing and self.field() == .method;
        self.url.focused = editing and self.field() == .url;
        self.headers.focused = editing and self.field() == .headers;
        self.body.focused = editing and self.field() == .body;
        self.variables.focused = editing and self.field() == .variables;
        self.operation.focused = editing and self.field() == .operation;
        self.proto.focused = editing and self.field() == .proto;
        self.environment_text.focused = self.view_kind == .environment;
    }

    // --- view -------------------------------------------------------------

    pub fn view(self: *App, frame: *zui.Frame) void {
        const area = frame.area;
        const buf = frame.buffer;
        self.fields = .initFill(.{});
        self.response_tile = .{};
        self.docs_tile = .{};
        self.method_popup = .{};
        self.environment_area = .{};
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
        self.wide = content.width >= workspace_width and content.height >= workspace_height;
        self.docs_fit = content.width >= docs_width;
        switch (self.view_kind) {
            .collections => self.viewCollections(content, buf),
            .requests => self.viewRequests(content, buf),
            .request => self.viewEditor(frame, content),
            .response => if (self.workspace()) self.viewEditor(frame, content) else self.viewResponse(content, buf),
            .docs => if (self.workspace()) self.viewEditor(frame, content) else self.viewDocs(content, buf),
            .environments => self.viewEnvironments(content, buf),
            .environment => self.viewEnvironment(frame, content),
        }

        const path: []const []const u8 = switch (self.view_kind) {
            .collections => &.{"collections"},
            .requests => &.{ "collections", "requests" },
            .request => &.{ "collections", "requests", "request" },
            .response => &.{ "collections", "requests", "response" },
            .docs => &.{ "collections", "requests", "request", "docs" },
            .environments => &.{ "collections", "requests", "environments" },
            .environment => &.{ "collections", "requests", "environments", "environment" },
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
        if (self.auth_form) |*form| form.render(frame);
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
                .{ .key = "a", .description = "Auth" },
                .{ .key = "d", .description = "Duplicate" },
                .{ .key = "x", .description = "Cancel" },
                .{ .key = "m", .description = "Move" },
                .{ .key = "r", .description = "Rename" },
                .{ .key = "v", .description = "Environments" },
                .{ .key = "ctrl-d", .description = "Delete" },
                .{ .key = "/", .description = "Filter" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
                .{ .key = "esc", .description = "Collections" },
            },
            .request => if (self.editedMethod() == .GRAPHQL) &.{
                .{ .key = "ctrl-r", .description = "Send" },
                .{ .key = "ctrl-x", .description = "Cancel" },
                .{ .key = "ctrl-space", .description = "Suggest" },
                .{ .key = "ctrl-g", .description = "Docs" },
                .{ .key = "ctrl-t", .description = "Auth" },
                .{ .key = "tab", .description = "Next field" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "ctrl-c", .description = "Quit" },
            } else &.{
                .{ .key = "enter", .description = "Send from URL" },
                .{ .key = "ctrl-r", .description = "Send" },
                .{ .key = "ctrl-t", .description = "Auth" },
                .{ .key = "tab", .description = "Next field" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .response => &.{
                .{ .key = "esc", .description = "Back" },
                .{ .key = "h", .description = "Body/Headers" },
                .{ .key = "/", .description = "Search" },
                .{ .key = "n", .description = "Next match" },
                .{ .key = "shift-n", .description = "Previous match" },
                .{ .key = "w", .description = "Save to a file" },
                .{ .key = "f", .description = "Follow redirect" },
                .{ .key = "[", .description = "Older response" },
                .{ .key = "]", .description = "Newer response" },
                .{ .key = "e", .description = "Edit" },
                .{ .key = "s", .description = "Send again" },
                .{ .key = "a", .description = "Auth" },
                .{ .key = "x", .description = "Cancel" },
                .{ .key = "g", .description = "Top" },
                .{ .key = "shift-g", .description = "Bottom" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .docs => &.{
                .{ .key = "enter", .description = "Open" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = "i", .description = "Insert in query" },
                .{ .key = "/", .description = "Search" },
                .{ .key = "r", .description = "Reload" },
                .{ .key = "tab", .description = "To the query" },
                .{ .key = "ctrl-g", .description = "Close" },
                .{ .key = "ctrl-r", .description = "Send" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .environments => &.{
                .{ .key = "enter", .description = "Use" },
                .{ .key = "n", .description = "New" },
                .{ .key = "e", .description = "Edit" },
                .{ .key = "r", .description = "Rename" },
                .{ .key = "ctrl-d", .description = "Delete" },
                .{ .key = "esc", .description = "Back" },
                .{ .key = ":", .description = "Command" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
            .environment => &.{
                .{ .key = "esc", .description = "Save and go back" },
                .{ .key = "ctrl-c", .description = "Quit" },
            },
        };
    }

    fn viewHeader(self: *const App, area: Rect, buf: *zui.Buffer) void {
        var running: usize = 0;
        for (self.entries.items) |entry| running += @intFromBool(entry.status == .sending);

        var bufs: [4][32]u8 = undefined;
        var status: []const u8 = "n/a";
        var time: []const u8 = "n/a";
        var size: []const u8 = "n/a";
        if (self.view_kind != .collections) if (self.current) |entry| {
            const looking = self.view_kind != .requests and self.view_kind != .environments and self.view_kind != .environment;
            status = if (looking) entry.viewedStatusText(&bufs[0]) else entry.statusText(&bufs[0]);
            if (if (looking) entry.viewed().response() else entry.response()) |r| {
                time = std.fmt.bufPrint(&bufs[1], "{d}ms", .{r.elapsed_ms}) catch time;
                size = std.fmt.bufPrint(&bufs[2], "{Bi:.1}", .{r.body.len}) catch size;
            }
        };
        (zui.KeyValues{
            .entries = &.{
                .{ .label = "Magellan", .value = "v" ++ version },
                .{ .label = "Env", .value = if (self.active) |env| env.file.name else "none" },
                .{ .label = "Running", .value = std.fmt.bufPrint(&bufs[3], "{d}", .{running}) catch "?" },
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
                .filter, .search, .lookup, .closed => "🔎> ",
                .create => if (self.view_kind == .environments) "New environment> " else "New collection> ",
                .title => "Name this request> ",
                .save => "Save the body to> ",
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
        return panelIn(theme.border, spans, area, buf);
    }

    fn panelIn(style: zui.Style, spans: []const zui.Span, area: Rect, buf: *zui.Buffer) Rect {
        const block: zui.Block = .{
            .title_spans = spans,
            .title_alignment = .center,
            .style = style,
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

    fn viewEnvironments(self: *App, area: Rect, buf: *zui.Buffer) void {
        var count_buf: [24]u8 = undefined;
        const inner = panel(&.{
            .{ .text = " environments", .style = theme.title },
            .{ .text = std.fmt.bufPrint(&count_buf, "[{d}] ", .{self.environments.items.len}) catch "", .style = theme.title_count },
        }, area, buf);
        if (inner.height < 2) return;

        const max_rows = 256;
        const height: usize = @min(inner.height - 1, max_rows);
        self.page = height;
        const len = self.environments.items.len + 1;
        const offset = self.environment_cursor -| (height - 1);
        var numbers: [max_rows][24]u8 = undefined;
        var cells: [max_rows][3][]const u8 = undefined;
        var rows: [max_rows][]const []const u8 = undefined;
        var styles: [max_rows]zui.Style = undefined;
        const shown = @min(height, len - offset);
        for (0..shown) |i| {
            const env = if (offset + i == 0) null else self.environments.items[offset + i - 1];
            const unsaved = if (env) |it| it.file.unsaved else false;
            cells[i] = .{
                if (env) |it| it.file.name else "none",
                if (env) |it| std.fmt.bufPrint(&numbers[i], "{d}", .{it.variables.len}) catch "?" else "-",
                if (unsaved) "Not saved" else if (env == self.active) "In use" else "",
            };
            rows[i] = &cells[i];
            styles[i] = if (unsaved) theme.row_error else if (env == self.active) theme.row_sending else theme.row_ok;
        }
        const selected = self.environment_cursor - offset;
        (zui.Table{
            .header = &.{ "NAME", "VARIABLES", "STATE" },
            .rows = rows[0..shown],
            .row_styles = styles[0..shown],
            .widths = &.{ .fill, .{ .length = 9 }, .{ .length = 10 } },
            .selected = selected,
            .header_style = theme.table_header,
            .selected_style = theme.cursor(styles[selected]),
        }).render(inner, buf);
        if (self.environments.items.len == 0 and inner.height > 4)
            (zui.Paragraph{
                .content = "No environments yet. Press n to create one.",
                .alignment = .center,
                .style = theme.row_new,
            }).render(.init(inner.x, inner.y + inner.height / 2, inner.width, 1), buf);
    }

    fn viewEnvironment(self: *App, frame: *zui.Frame, area: Rect) void {
        const env = self.selectedEnvironment() orelse return;
        const inner = panel(&.{
            .{ .text = " environment(", .style = theme.title },
            .{ .text = env.file.name, .style = theme.title_detail },
            .{ .text = ") ", .style = theme.title },
        }, area, frame.buffer);
        self.environment_area = inner;
        if (!inner.isEmpty()) viewTextArea(&self.environment_text, frame, inner);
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
            // Where requests go matters most, so it is here on small screens too.
            .{ .text = if (self.active) |env| env.file.name else "", .style = theme.title_filter },
            .{ .text = if (self.active != null) " " else "" },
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
        var cells: [max_rows][8][]const u8 = undefined;
        var rows: [max_rows][]const []const u8 = undefined;
        var styles: [max_rows]zui.Style = undefined;
        const shown = self.visible.items[self.offset..@min(self.offset + height, self.visible.items.len)];
        // The URL tells rows apart, so narrow screens give it the space.
        const wide = inner.width >= 76;
        const named = for (self.visible.items) |entry| {
            if (entry.name.len > 0) break true;
        } else false;
        const grouped = self.scope == null and self.collections.items.len > 0;
        const columns = [8]bool{
            grouped and inner.width >= @as(u16, if (named) 120 else 98),
            named and inner.width >= 98,
            true,
            true,
            true,
            wide,
            wide,
            wide,
        };
        const header = [8][]const u8{ "COLLECTION", "NAME", "METHOD", "URL", "STATUS", "TIME", "SIZE", "AGE" };
        const widths = [8]zui.Constraint{
            .{ .length = 14 }, .{ .length = 24 }, .{ .length = 8 }, .fill, .{ .length = 9 }, .{ .length = 8 }, .{ .length = 9 }, .{ .length = 4 },
        };
        var shown_header: [8][]const u8 = undefined;
        var shown_widths: [8]zui.Constraint = undefined;
        const count_shown = pick([]const u8, &columns, &header, &shown_header);
        _ = pick(zui.Constraint, &columns, &widths, &shown_widths);
        const now: std.Io.Timestamp = .now(self.io, .awake);
        for (shown, 0..) |entry, i| {
            const response = entry.response();
            const all = [8][]const u8{
                if (entry.collection) |c| c.name else "-",
                if (entry.name.len > 0) entry.name else "-",
                @tagName(entry.method),
                if (entry.url.len > 0) entry.url else "(no URL)",
                entry.statusText(&text[i][0]),
                if (response) |r| std.fmt.bufPrint(&text[i][1], "{d}ms", .{r.elapsed_ms}) catch "?" else "-",
                if (response) |r| std.fmt.bufPrint(&text[i][2], "{Bi:.1}", .{r.body.len}) catch "?" else "-",
                if (entry.last.sent_at) |at| age(&text[i][3], @divTrunc(at.durationTo(now).toMilliseconds(), 1000)) else "-",
            };
            rows[i] = cells[i][0..pick([]const u8, &columns, &all, &cells[i])];
            styles[i] = rowStyle(entry);
        }
        const selected = self.cursor - self.offset;
        (zui.Table{
            .header = shown_header[0..count_shown],
            .rows = rows[0..shown.len],
            .row_styles = styles[0..shown.len],
            .widths = shown_widths[0..count_shown],
            .selected = selected,
            .header_style = theme.table_header,
            .selected_style = theme.cursor(styles[selected]),
        }).render(inner, buf);
    }

    /// Copies the columns that are on, and returns how many there are.
    fn pick(comptime T: type, on: *const [8]bool, from: *const [8]T, to: *[8]T) usize {
        var n: usize = 0;
        for (on, from) |keep, item| if (keep) {
            to[n] = item;
            n += 1;
        };
        return n;
    }

    fn rowStyle(entry: *const Entry) zui.Style {
        return statusStyle(entry.status, entry.response());
    }

    fn statusStyle(status: Entry.Status, received: ?request.Response) zui.Style {
        return switch (status) {
            .new, .cancelled => theme.row_new,
            .sending => theme.row_sending,
            .failed => theme.row_error,
            .done => {
                const response = received orelse return theme.row_error;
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
        const together = self.workspace();
        var left, var body_area = split(rest, area.width >= 80);
        if (together) {
            // The query is on the left, above the other fields.
            const docs_apart = self.gql.show_docs and !self.docsCoverResponse();
            const column = if (docs_apart) rest.width / 3 else rest.width / 2;
            const lower = std.math.clamp(rest.height / 3, 4, 9) + 3;
            body_area = .init(rest.x, rest.y, column, rest.height - lower);
            left = .init(rest.x, body_area.bottom(), column, lower);
            const side = Rect.init(rest.x + column, rest.y, rest.width - column, rest.height);
            if (docs_apart) {
                const response_area, const docs_area = split(side, true);
                self.viewResponse(response_area, buf);
                self.viewDocs(docs_area, buf);
            } else if (self.gql.show_docs) self.viewDocs(side, buf) else self.viewResponse(side, buf);
        }
        // The last field of GraphQL and gRPC takes one line.
        const has_line = method == .GRAPHQL or method == .GRPC;
        const upper = Rect.init(left.x, left.y, left.width, if (has_line) left.height -| 3 else left.height);
        const line_area = Rect.init(left.x, left.bottom() -| 3, left.width, @min(3, left.height));
        const headers_area, const variables_area = if (method == .GRAPHQL) split(upper, together) else .{ upper, null };

        self.url.placeholder, self.headers.placeholder, self.body.placeholder = switch (method) {
            .GRAPHQL => .{ "https://api.example.com/graphql", "Authorization: Bearer token", "{ users { name } }, or nothing to see the schema" },
            .GRPC => .{ "localhost:50051/package.Service/Method, or just the host to see them", "authorization: Bearer token", "{\"name\": \"value\"}" },
            else => .{ "https://api.example.com/users", "Accept: application/json", "{\"name\": \"value\"}" },
        };

        self.method.render(self.fieldBox(.method, " method ", method_area, buf), buf);

        const name = if (self.current) |entry| entry.name else "";
        var name_buf: [170]u8 = undefined;
        viewInput(&self.url, frame, self.fieldBox(.url, if (name.len == 0)
            " url "
        else
            std.fmt.bufPrint(&name_buf, " {s} ", .{zui.text.truncate(name, 40)}) catch " url ", url_area, buf));

        var title_buf: [64]u8 = undefined;
        const headers_name = if (method == .GRPC) "metadata" else "headers";
        const auth = if (self.current) |entry| entry.auth.type else .none;
        const headers_title = (if (auth == .none)
            std.fmt.bufPrint(&title_buf, " {s} ", .{headers_name})
        else
            std.fmt.bufPrint(&title_buf, " {s} + {s} ", .{ headers_name, auth.label() })) catch headers_name;
        viewTextArea(&self.headers, frame, self.fieldBox(.headers, headers_title, headers_area, buf));
        const body_inner = self.fieldBox(.body, switch (method) {
            .GRAPHQL => self.gql.status(),
            .GRPC => " message ",
            else => " body ",
        }, body_area, buf);
        if (method == .GRAPHQL) self.gql.viewQuery(&self.body, frame, body_inner) else viewTextArea(&self.body, frame, body_inner);
        if (variables_area) |variables|
            viewTextArea(&self.variables, frame, self.fieldBox(.variables, " variables ", variables, buf));
        switch (method) {
            .GRAPHQL => viewInput(&self.operation, frame, self.fieldBox(.operation, " operation ", line_area, buf)),
            .GRPC => viewInput(&self.proto, frame, self.fieldBox(.proto, " .proto file ", line_area, buf)),
            else => {},
        }

        // Last, so they sit on top of the other fields.
        if (method == .GRAPHQL) self.gql.viewPopup(&self.body, body_inner, area, buf);
        self.method.popup_style = theme.border_focused;
        self.method_popup = self.method.popupArea(method_area, frame.area);
        self.method.renderPopup(self.method_popup, buf);
    }

    /// Whether the docs are where the response would be.
    fn docsCoverResponse(self: *const App) bool {
        return self.gql.show_docs and !self.docs_fit;
    }

    fn viewDocs(self: *App, area: Rect, buf: *zui.Buffer) void {
        var title_buf: [160]u8 = undefined;
        const search = self.gql.docs.search.text();
        const focused = self.view_kind == .docs;
        const inner = panelIn(self.paneStyle(.docs), &.{
            .{ .text = " docs(", .style = theme.title },
            .{ .text = self.gql.docs.title(&title_buf), .style = theme.title_detail },
            .{ .text = ") ", .style = theme.title },
            .{ .text = if (search.len > 0) "</" else "", .style = theme.title_filter },
            .{ .text = search, .style = theme.title_filter },
            .{ .text = if (search.len > 0) "> " else "", .style = theme.title_filter },
        }, area, buf);
        self.docs_tile = .{ .box = area, .inner = inner };
        if (!inner.isEmpty()) self.gql.viewDocs(inner, buf, focused);
    }

    /// The border of a view that can be next to others.
    fn paneStyle(self: *const App, which: View) zui.Style {
        if (!self.workspace()) return theme.border;
        return if (self.view_kind == which) theme.border_focused else theme.border_idle;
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

    fn fieldBox(self: *App, which: Field, title: []const u8, area: Rect, buf: *zui.Buffer) Rect {
        const focused = self.view_kind == .request and self.field() == which;
        const block: zui.Block = .{
            .title = title,
            .title_alignment = .center,
            .style = if (focused) theme.border_focused else theme.border_idle,
            .title_style = if (focused) theme.title else theme.border_idle,
        };
        block.render(area, buf);
        const inner = block.innerArea(area);
        self.fields.set(which, .{ .box = area, .inner = inner });
        return inner;
    }

    fn viewInput(input: *zui.TextInput, frame: *zui.Frame, area: Rect) void {
        input.scrollToCursor(area.width);
        input.render(area, frame.buffer);
        if (input.focused) frame.setCursor(input.cursorPosition(area));
    }

    fn viewTextArea(editor: *zui.TextArea, frame: *zui.Frame, area: Rect) void {
        editor.scrollToCursor(area.height);
        editor.render(area, frame.buffer);
        if (editor.focused) frame.setCursor(editor.cursorPosition(area));
    }

    fn viewResponse(self: *App, area: Rect, buf: *zui.Buffer) void {
        const entry = self.current orelse return;
        const answer = entry.viewed();
        var status_buf: [16]u8 = undefined;
        const row = statusStyle(entry.viewedStatus(), answer.response());
        var age_buf: [24]u8 = undefined;
        var place_buf: [64]u8 = undefined;
        const place = if (entry.past.items.len == 0)
            ""
        else if (entry.shown == 0)
            std.fmt.bufPrint(&place_buf, "1 of {d} ", .{entry.past.items.len + 1}) catch ""
        else
            std.fmt.bufPrint(&place_buf, "{d} of {d}, {s} ago ", .{
                entry.shown + 1,
                entry.past.items.len + 1,
                if (answer.sent_at) |at| age(&age_buf, @divTrunc(at.durationTo(.now(self.io, .awake)).toMilliseconds(), 1000)) else "?",
            }) catch "";
        const search = self.search.text();
        const inner = panelIn(self.paneStyle(.response), &.{
            .{ .text = if (self.show_headers) " headers(" else " body(", .style = theme.title },
            .{ .text = @tagName(entry.method), .style = theme.title_detail },
            .{ .text = ")[", .style = theme.title },
            .{ .text = entry.viewedStatusText(&status_buf), .style = row.withBold() },
            .{ .text = if (answer.reason.len > 0) " " else "" },
            .{ .text = answer.reason, .style = row.withBold() },
            .{ .text = "] ", .style = theme.title },
            .{ .text = place, .style = theme.title },
            .{ .text = entry.name, .style = theme.title_detail },
            .{ .text = if (entry.name.len > 0) " " else "" },
            .{ .text = if (answer.location.len > 0) answer.location else entry.url, .style = theme.title_count },
            .{ .text = " " },
            .{ .text = if (search.len > 0) "</" else "", .style = theme.title_filter },
            .{ .text = search, .style = theme.title_filter },
            .{ .text = if (search.len > 0) "> " else "", .style = theme.title_filter },
        }, area, buf);
        self.response_tile = .{ .box = area, .inner = inner };
        if (inner.isEmpty()) return;

        // The keys of the response only work while it has the focus.
        const focused = self.view_kind == .response;
        switch (entry.viewedStatus()) {
            .new => _ = buf.setString(inner.x, inner.y, if (focused) "Not sent yet. Press s to send." else "Not sent yet. Press ctrl-r to send.", inner.width, theme.row_new),
            .cancelled => _ = buf.setString(inner.x, inner.y, if (focused) "Cancelled. Press s to send again." else "Cancelled. Press ctrl-r to send again.", inner.width, theme.row_new),
            .sending => {
                self.spinner.render(.init(inner.x, inner.y, 2, 1), buf);
                var text_buf: [80]u8 = undefined;
                const events = entry.events();
                const text = if (events == 0)
                    if (focused) "Sending. Press x to cancel." else "Sending. Press ctrl-x to cancel."
                else
                    std.fmt.bufPrint(&text_buf, "{d} event{s} so far. Press {s} to stop and see {s}.", .{
                        events,
                        if (events == 1) "" else "s",
                        if (focused) "x" else "ctrl-x",
                        if (events == 1) "it" else "them",
                    }) catch "Listening.";
                _ = buf.setString(inner.x + 2, inner.y, text, inner.width -| 2, theme.row_sending);
            },
            .failed => (zui.Paragraph{ .content = entry.message, .style = theme.flash_error, .wrap = true })
                .render(inner, buf),
            .done => {
                self.viewer.layout(self.gpa, inner.width, inner.height) catch {
                    _ = buf.setString(inner.x, inner.y, "Out of memory.", inner.width, theme.flash_error);
                    return;
                };
                self.viewer.render(inner, buf, search);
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
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testEnvironments(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 24);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test" });
    try app.open(.{ .method = .GRAPHQL, .url = "g" });
    try app.open(.{ .method = .GRPC, .url = "a", .name = "Named", .auth = .{ .type = .aws } });
    _ = app.update(.{ .key = .{ .code = .escape } });
    for ([_][]const u8{ "ge", "\x1b", "Ge", "\x1b", "a", "\x1b", "v", "nx\r", "a = 1", "\x1b", "\x04", "\r", "\rg", ":coll\r", "\r", "/t", "\r\x04", "\r:", "resp\r", "/x\r", "w", "\x1b", "\x1b", "a", "\x1b", "e", "\x14\x1b[Z\x1b[C", "\x1b", "\x1b[Z\r" }) |keys| {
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

test "a response is searched and saved as it was received" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = "{\"id\":1,\"name\":\"Ada\",\"list\":[" ++ "0," ** 60 ++ "7],\"NAME\":2}";
    var server: http.TestServer = undefined;
    try server.start(std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url: [64]u8 = undefined;
    try h.send("n");
    try h.send(server.url(&url));
    try h.send("\r");
    try h.send("w");
    try h.expectVisible("There is no response to save.");
    try settle(&h);

    try h.send("n");
    try h.expectVisible("Press / to say");
    try h.send("/name\r");
    try h.expectVisible("</name>");
    try h.expectVisible("\"name\": \"Ada\"");
    try h.send("n");
    try h.expectVisible("\"NAME\": 2");
    try h.expectNotVisible("\"Ada\"");
    try h.send("N");
    try h.expectVisible("\"Ada\"");
    try h.send("/zzz\r");
    try h.expectVisible("Nothing matches zzz.");
    // Escape first ends the search, then goes back.
    _ = h.press(.escape);
    try testing.expectEqual(.response, app.view_kind);
    try h.expectNotVisible("</zzz");

    var path_buffer: [128]u8 = undefined;
    app.home = try std.fmt.bufPrint(&path_buffer, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try h.send("w~/out.json\r");
    try h.expectVisible("Saved ");
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(body, try readFile(tmp, "out.json", &buf));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "mine", .data = "keep" });
    try h.send("w~/mine\r");
    try h.expectVisible("That file already exists.");
    try testing.expectEqualStrings("keep", try readFile(tmp, "mine", &buf));
    try h.send("w~/no/such\r");
    try h.expectVisible("That folder does not exist.");
    _ = h.press(.escape);
    try testing.expectEqual(.requests, app.view_kind);
}

test "a redirect is followed on request and the request stays the same" {
    var second: http.TestServer = undefined;
    try second.start("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nhere");
    defer second.stop();
    var target: [64]u8 = undefined;
    var reply: [160]u8 = undefined;
    var first: http.TestServer = undefined;
    try first.start(try std.fmt.bufPrint(&reply, "HTTP/1.1 302 Found\r\nLocation: http://{s}\r\nContent-Length: 0\r\n\r\n", .{second.url(&target)}));
    defer first.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url: [64]u8 = undefined;
    const typed = first.url(&url);
    try h.send("n");
    try h.send(typed);
    try h.send("\tCookie: secret\x12");
    try settle(&h);
    try h.expectVisible("[302 Found]");
    try h.send("f");
    try settle(&h);
    try h.expectVisible("[200 OK]");
    try h.expectVisible("here");
    try h.expectVisible(second.url(&target));
    try testing.expect(std.mem.indexOf(u8, second.request(), "secret") == null);
    try testing.expectEqualStrings(typed, app.current.?.url);

    // Not a redirect any more, so the response stays.
    try h.send("f");
    try h.expectVisible("Only an HTTP redirect");
    try h.expectVisible("here");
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
    for ([_][]const u8{ "", "n", ":", "/x", "\x04", "e", ":resp\r", "a", "e\x14", "v", "r" }) |keys| {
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
    app.fetches_schema = false;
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

test "a subscription is stopped by hand and keeps its events" {
    var server: graphql.TestSocketServer = undefined;
    const event = "{\"id\":\"1\",\"type\":\"next\",\"payload\":{\"data\":{\"n\":1}}}";
    try server.start(&.{ event, event });
    server.stay = true;
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    app.fetches_schema = false;
    try app.open(.{ .method = .GRAPHQL, .url = server.url(&url_buffer), .body = "query A { a } subscription B { n }" });
    _ = h.tick();
    h.render();
    try h.expectVisible("operation");
    try h.send("\x12");
    try h.expectVisible("The query has several operations.");
    try h.send("\t\t\t\tB\x12");
    try testing.expectEqualStrings("B", app.current.?.operation);
    for (0..500) |_| {
        if (app.current.?.events() == 2) break;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    _ = h.tick();
    h.render();
    try h.expectVisible("2 events so far. Press ctrl-x to stop and see them.");
    try h.send("\x18");
    try h.expectVisible("Stopped listening.");
    try h.expectVisible("body(GRAPHQL)[101 Switching Protocols]");
    try h.expectVisible("\"n\": 1");
    try testing.expect(!app.current.?.response().?.failed);
}

const test_schema = @import("graphql_schema.zig").test_body;

fn testGraphql(app: *App, body: []const u8) !void {
    app.* = .init(testing.allocator, testing.io);
    errdefer app.deinit();
    app.fetches_schema = false;
    app.gql.schema = try .parse(app.gql.schema_arena.allocator(), test_schema);
    app.gql.docs.show(&app.gql.schema.?);
    try app.open(.{ .method = .GRAPHQL, .url = "g.test", .body = body });
    app.focusEditor(.body);
    _ = app.update(.tick);
}

test "the schema is loaded for the query, and again for another server" {
    var server: http.TestServer = undefined;
    const reply = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ test_schema.len, test_schema });
    try server.start(reply);
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try app.open(.{ .method = .GRAPHQL, .url = server.url(&url_buffer), .headers = "X-Key: k", .body = "{ nope }" });
    _ = h.tick();
    // The URL could still be half typed.
    try testing.expectEqual(null, app.gql.job);
    try h.send("\t\t");
    try h.expectVisible("query (loading schema)");
    for (0..500) |_| {
        if (app.gql.job == null) break;
        _ = h.tick();
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try h.expectNotVisible("(loading schema)");
    try h.expectVisible("Line 1: Query has no field nope.");
    try testing.expect(std.mem.indexOf(u8, server.request(), "X-Key: k\r\n") != null);
    // The request itself was not sent.
    try testing.expectEqual(.new, app.current.?.status);

    try app.url.setText("ftp://x");
    _ = h.tick();
    h.render();
    try h.expectVisible("query (no schema)");
    try testing.expectEqual(null, app.gql.schema);
    try testing.expectEqual(0, app.gql.problems.len);
    try h.send("\x07");
    try h.expectVisible("Only http and https URLs are supported.");
}

test "suggestions are picked while typing a query" {
    var app: App = undefined;
    try testGraphql(&app, "");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    try h.send("{\nus");
    try h.expectVisible("[User!]!");
    // Enter starts a new line until an item is chosen.
    try h.send("\r");
    try testing.expectEqualStrings("{\nus\n", app.body.text());
    try h.send("\x7fe");
    _ = h.press(.down);
    try h.send("\r");
    try testing.expectEqualStrings("{\nusers", app.body.text());
    try h.send("(\x0e");
    try h.expectVisible("Role");
    try h.send("ro\tA\t) { n");
    try h.expectVisible("name");
    // Escape only closes the suggestions.
    _ = h.press(.escape);
    try testing.expectEqual(.request, app.view_kind);
    try h.send("ame } }");
    try testing.expectEqualStrings("{\nusers(role: ADMIN) { name } }", app.body.text());
    try testing.expectEqual(0, app.gql.problems.len);
    // An argument that has a colon does not get another one.
    app.body.cursor = std.mem.indexOf(u8, app.body.text(), "le:").?;
    try h.send("\x0e\t");
    try testing.expectEqualStrings("{\nusers(role: ADMIN) { name } }", app.body.text());
    // Without suggestions, tab goes on.
    try h.send("\t");
    try testing.expectEqual(.variables, app.field());
}

test "ctrl-space suggests, and control characters are never typed" {
    var app: App = undefined;
    try testGraphql(&app, "{ ");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    try h.send("\x00");
    try h.expectVisible("[User!]!");
    try h.send("\x1b");
    try h.send("\x1c\x1f");
    try testing.expectEqualStrings("{ ", app.body.text());
    // The other fields have nothing to suggest.
    for ([_]Field{ .url, .headers, .variables, .operation }) |which| {
        app.focusEditor(which);
        _ = h.tick();
        try h.send("\x00");
    }
    try testing.expectEqualStrings("g.test", app.url.text());
    for ([_][]const u8{ app.headers.text(), app.variables.text(), app.operation.text() }) |text| try testing.expectEqualStrings("", text);
}

test "a query can start with a suggested field" {
    var app: App = undefined;
    try testGraphql(&app, "");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    try h.send("\x00\t");
    try testing.expectEqualStrings("{\n  user\n}", app.body.text());
    try testing.expectEqual("{\n  user".len, app.body.cursor);
    try app.body.setText("{\n  user(id: 1) {\n    \n  }\n}");
    app.body.cursor = "{\n  user(id: 1) {\n    ".len;
    try h.send("\x00");
    try h.expectVisible("nick");
    _ = h.press(.escape);
    try app.body.setText("# ");
    try h.send("\x00");
    try h.expectVisible("There is nothing to suggest here.");
}

/// The middle of a tile.
fn middle(tile: Tile) zui.Position {
    return .{ .x = tile.box.x + tile.box.width / 2, .y = tile.box.y + tile.box.height / 2 };
}

test "a click goes to a tile and to a place in its text" {
    var app: App = undefined;
    try testGraphql(&app, "{\n  users { name }\n}");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 160, 40);
    defer h.deinit();
    h.render();
    for ([_]Field{ .url, .headers, .variables, .operation, .body }) |which| {
        const at = middle(app.fields.get(which));
        _ = h.click(at.x, at.y);
        try testing.expectEqual(.request, app.view_kind);
        try testing.expectEqual(which, app.field());
    }
    const query = app.fields.get(.body).inner;
    _ = h.click(query.x + 4, query.y + 1);
    try testing.expectEqual("{\n  us".len, app.body.cursor);
    _ = h.click(query.x + 40, query.y + 1);
    try testing.expectEqual("{\n  users { name }".len, app.body.cursor);
    try h.send("!");
    // What was typed is stored on the way to the response.
    var at = middle(app.response_tile);
    _ = h.click(at.x, at.y);
    try testing.expectEqual(.response, app.view_kind);
    try testing.expectEqualStrings("{\n  users { name }!\n}", app.current.?.body);
    // The docs, next to the response.
    try h.send("\x07");
    h.render();
    at = middle(app.response_tile);
    _ = h.click(at.x, at.y);
    try testing.expectEqual(.response, app.view_kind);
    at = middle(app.docs_tile);
    _ = h.click(at.x, at.y);
    try testing.expectEqual(.docs, app.view_kind);
    // A click next to every tile changes nothing.
    _ = h.click(0, 39);
    try testing.expectEqual(.docs, app.view_kind);
}

test "a click picks a method or a suggestion" {
    var app: App = undefined;
    try testGraphql(&app, "{ ");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    try h.send("\x00");
    h.render();
    _ = h.click(app.gql.popup_area.x, app.gql.popup_area.y + 1);
    try testing.expectEqualStrings("{ users", app.body.text());
    try testing.expectEqual(.body, app.field());

    const at = middle(app.fields.get(.method));
    _ = h.click(at.x, at.y);
    try testing.expect(app.method.open);
    _ = h.click(at.x, at.y);
    try testing.expect(!app.method.open);
    _ = h.click(at.x, at.y);
    h.render();
    const grpc: u16 = @intFromEnum(request.Method.GRPC);
    _ = h.click(app.method_popup.x + 1, app.method_popup.y + 1 + grpc);
    try testing.expect(!app.method.open);
    try testing.expectEqual(.GRPC, app.editedMethod());
    h.render();
    const proto = middle(app.fields.get(.proto));
    _ = h.click(proto.x, proto.y);
    try testing.expectEqual(.proto, app.field());
}

test "the wheel scrolls what is under the mouse" {
    var app: App = undefined;
    try testGraphql(&app, "a\nb\nc\nd\ne");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    app.body.cursor = 0;
    app.current.?.status = .done;
    app.viewer.setText("1\n" ** 100);
    h.render();
    var at = middle(app.response_tile);
    _ = h.sendMouse(.{ .col = at.x, .row = at.y, .button = .none, .action = .scroll_down });
    try testing.expectEqual(3, app.viewer.top);
    try testing.expectEqual(.request, app.view_kind);
    try testing.expectEqual(0, app.body.cursor);
    at = middle(app.fields.get(.body));
    _ = h.sendMouse(.{ .col = at.x, .row = at.y, .button = .none, .action = .scroll_down });
    try testing.expectEqual(6, app.body.cursor);
    app.current.?.status = .new;

    try addRequests(&app, &.{ "a.test", "b.test", "c.test", "d.test" });
    try app.showRequests();
    app.moveTo(0);
    _ = h.sendMouse(.{ .col = 5, .row = 10, .button = .none, .action = .scroll_down });
    try testing.expectEqual(3, app.cursor);
}

test "the docs lead to a field that is written into the query" {
    var app: App = undefined;
    try testGraphql(&app, "");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    try h.send("\x07");
    try h.expectVisible("docs(schema)");
    try h.expectVisible("Entry points");
    try h.send("\r");
    try h.expectVisible("docs(Query)");
    try h.send("\r");
    try h.expectVisible("docs(Query.user)");
    try h.expectVisible("by ID.");
    try h.send("i");
    try h.expectVisible("Inserted user.");
    try testing.expectEqualStrings("query {\n  user(id: \"\") {\n    id\n    name\n    role\n  }\n}\n", app.current.?.body);
    try h.send("i");
    try h.expectVisible("The query has this field already.");
    try h.send("/nick\r");
    try h.expectVisible("User.nick: String");
    try h.send("\r");
    try h.expectVisible("Deprecated. Use name.");
    try h.send("i");
    try testing.expect(std.mem.indexOf(u8, app.body.text(), "    role\n    nick\n  }") != null);
    // The panel stays open while writing, and opens where the cursor is.
    try h.send("\t");
    try testing.expectEqual(.request, app.view_kind);
    try h.expectVisible("docs(User.nick)");
    try h.send("\x07");
    try h.expectVisible("docs(User.nick)");
    for (0..3) |_| _ = h.press(.escape);
    try testing.expectEqual(.request, app.view_kind);
    try h.expectNotVisible("docs(");
    try h.expectVisible("Not sent yet. Press ctrl-r to send.");
}

test "the GraphQL workspace stays in the editor and shows the response" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 16\r\n\r\n{\"data\":{\"a\":1}}");
    defer server.stop();
    var app: App = undefined;
    try testGraphql(&app, "{ search { __typename } }");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 40);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try app.url.setText(server.url(&url_buffer));
    h.render();
    // Sending makes room for the response.
    try h.send("\x07\x12");
    try settle(&h);
    try testing.expectEqual(.request, app.view_kind);
    try h.expectVisible("\"a\": 1");
    try h.expectVisible("{ search { __typename } }");
    try h.send("\t\t\t");
    try testing.expectEqual(.response, app.view_kind);
    try h.send("h");
    try h.expectVisible("Content-Length: 16");
    try h.send("e");
    try testing.expectEqual(.body, app.field());
    _ = h.press(.escape);
    try h.send("\r");
    // From the table, the query comes back with the response.
    try h.expectVisible("{ search { __typename } }");
    try h.expectVisible("\"a\": 1");
    // A narrow screen shows one at a time.
    _ = try h.resize(80, 40);
    try h.expectNotVisible("{ search { __typename } }");
    try h.expectVisible("\"a\": 1");
}

test "the GraphQL workspace draws at every size" {
    var app: App = undefined;
    try testGraphql(&app, "query A($a: Int) {\n  user { id nme }\n  s: \"\"\"a\nb\"\"\"\n}\n");
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 24);
    defer h.deinit();
    for ([_][]const u8{ "", "\x0e", "\x1b", "\x07", "\r", "\r", "G", "/e", "\r", "/zzz\r", "\x1b", "\t" }) |keys| {
        try h.send(keys);
        var w: u16 = 1;
        while (w < 200) : (w += 9) {
            var height: u16 = 1;
            while (height < 50) : (height += 1) {
                _ = try h.resize(w, height);
                h.render();
            }
        }
    }
}

test "responses survive a restart, for requests that are still the same" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var kept = testing.tmpDir(.{ .iterate = true });
    defer kept.cleanup();
    var url_buffer: [64]u8 = undefined;
    {
        var server: http.TestServer = undefined;
        try server.start("HTTP/1.1 302 Found \x1b[2J\r\nLocation: /y\r\nContent-Length: 11\r\n\r\n{\"ok\":true}");
        defer server.stop();
        var app: App = undefined;
        try testApp(&app, tmp);
        defer app.deinit();
        try app.loadResponses(try collection.testStorage(kept));
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        try h.send(":coll\rnapi\r\r");
        try app.open(.{ .url = "other.test" });
        try app.open(.{ .url = server.url(&url_buffer) });
        try h.send("\x12");
        try settle(&h);
        // A name changes nothing about the response.
        _ = h.press(.escape);
        try h.send("rMine\r\x03");
        try h.expectQuit();
    }
    for (0..2) |_| {
        var app: App = undefined;
        try testApp(&app, tmp);
        defer app.deinit();
        try app.loadResponses(try collection.testStorage(kept));
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        try testing.expectEqual(.new, app.entries.items[0].status);
        try h.expectVisible("302");
        try h.expectVisible("11B");
        try h.send("G\r");
        try h.expectVisible("[302 Found \u{fffd}[2J]");
        try h.expectVisible("\"ok\": true");
        try h.send("h");
        try h.expectVisible("Location: /y");
        try h.send("f");
        try h.expectVisible("Send the request again to follow it.");
        try h.send("\x03");
        try h.expectQuit();
    }
    // Renaming the collection takes them along. A changed request keeps its
    // old response until it is sent again, also over a restart.
    {
        var app: App = undefined;
        try testApp(&app, tmp);
        defer app.deinit();
        try app.loadResponses(try collection.testStorage(kept));
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        try h.send(":coll\rjr\x15new\r");
        try kept.dir.access(testing.io, "new.responses", .{});
        try h.send("\rGe/z");
        _ = h.press(.escape);
        try h.send("\x03");
        try h.expectQuit();
    }
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    try app.loadResponses(try collection.testStorage(kept));
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try testing.expectEqual(302, app.entries.items[1].response().?.status);
    try h.send(":coll\rj\x04\t\r");
    try testing.expectError(error.FileNotFound, kept.dir.access(testing.io, "new.responses", .{}));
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

test "a token is set up in a modal, hidden, saved and sent" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try h.send("n");
    try h.send(server.url(&url_buffer));
    try h.send("\x14");
    try h.expectVisible("Bearer token");
    try h.send("\r");
    try h.expectVisible("Enter a token");
    try h.send("hunter2");
    try h.expectNotVisible("hunter2");
    try h.expectVisible("•••••••");
    try h.send("\x0f");
    try h.expectVisible("hunter2");
    try h.send("\r");
    try testing.expectEqual(null, app.auth_form);
    // What was typed in the editor is kept, and the token stays out of sight.
    try h.expectVisible("127.0.0.1:");
    try h.expectVisible("headers + Bearer token");
    try h.expectNotVisible("hunter2");

    _ = h.press(.escape);
    try h.send("mapi\r");
    var buf: [1024]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "api.json", &buf), "\"secret\": \"hunter2\"") != null);
    try h.send("s");
    try settle(&h);
    try testing.expect(std.mem.indexOf(u8, server.request(), "authorization: Bearer hunter2\r\n") != null);
}

test "the auth modal switches type, cancels and removes" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("a");
    try testing.expectEqual(null, app.auth_form);
    try addRequests(&app, &.{"one.test"});
    // Shift-Tab to the type, then right to Basic.
    try h.send("a\x1b[Z\x1b[C\tann\tpw");
    try h.expectVisible("Password");
    try h.send("\r");
    const entry = app.current.?;
    try testing.expectEqual(.basic, entry.auth.type);
    try testing.expectEqualStrings("ann", entry.auth.name);
    try testing.expectEqualStrings("pw", entry.auth.secret);

    try h.send("axyz");
    _ = h.press(.escape);
    try testing.expectEqualStrings("ann", entry.auth.name);

    // Left twice from Basic is None.
    try h.send(":auth\r\x1b[Z\x1b[D\x1b[D\r");
    try testing.expectEqual(.none, entry.auth.type);
    try testing.expectEqualStrings("", entry.auth.secret);
}

/// An app with its environments in `tmp`, as after a restart.
fn testEnvironments(app: *App, tmp: std.testing.TmpDir) !void {
    app.* = .init(testing.allocator, testing.io);
    errdefer app.deinit();
    try app.loadEnvironments(try collection.testStorage(tmp));
}

test "an environment fills in requests and is remembered" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    {
        var app: App = undefined;
        try testEnvironments(&app, tmp);
        defer app.deinit();
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        try h.expectVisible("none");
        try addRequests(&app, &.{"{{base}}"});
        try h.send("s");
        try h.expectVisible("{{base}} has no value. Pick an environment");

        try h.send("v");
        try h.expectVisible("No environments yet");
        try h.send("nstaging\r");
        try h.expectVisible("environment(staging)");
        try h.send("oops");
        _ = h.press(.escape);
        try h.expectVisible("as name = value");
        try testing.expectEqual(.environment, app.view_kind);
        try h.send("\x15\x7f\x7f\x7f\x7fbase = ");
        _ = h.press(.escape);
        try h.send("\r");
        try h.expectVisible("Using staging.");
        try h.send("s");
        try h.expectVisible("{{base}} has no value in staging.");

        var url_buffer: [64]u8 = undefined;
        // The cursor starts on a line of its own, below the last variable.
        try h.send(":env\re\x7f");
        try h.send(server.url(&url_buffer));
        // Quitting saves an open edit.
        try h.send("\x03");
        try h.expectQuit();
    }
    var app: App = undefined;
    try testEnvironments(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.expectVisible("requests(all)[0] staging");
    try addRequests(&app, &.{"{{base}}"});
    try h.send("s");
    try settle(&h);
    try testing.expectEqual(200, app.current.?.response().?.status);
    // The request itself keeps the variable.
    try testing.expectEqualStrings("{{base}}", app.current.?.url);

    try h.send("v");
    try h.expectVisible("In use");
    try h.send("r\x15STAGING\r");
    try testing.expectEqualStrings("STAGING", app.active.?.file.name);
    try h.send("nnone\r");
    try h.expectVisible("Pick a name");
    try h.send("\x04");
    try h.expectVisible("Delete this environment and its 1 variable?");
    try h.send("\t\r");
    try testing.expectEqual(null, app.active);
    try testing.expectEqual(0, app.environments.items.len);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("", try readFile(tmp, "active", &buf));
}

test "a mistake in an environment is not lost by quitting" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testEnvironments(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("vndev\ra = 1\rb\x03");
    try h.expectStillRunning();
    try h.expectVisible("Quit again to lose it.");
    try h.send("\x03");
    try h.expectQuit();
}

test "an environment changed elsewhere is kept" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testEnvironments(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("vndev\ra = 1");
    const theirs = "{\"variables\": {\"a\": \"2\"}}";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "dev.json", .data = theirs });
    _ = h.press(.escape);
    try h.expectVisible("changed outside Magellan");
    try h.expectVisible("Not saved");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(theirs, try readFile(tmp, "dev.json", &buf));
}

test "a request can be named, found by its name and unnamed" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 140, 30);
    defer h.deinit();
    try addRequests(&app, &.{ "one.test", "two.test" });
    try h.expectNotVisible("NAME");
    try h.send("grList users\rmapi\r");
    try h.expectVisible("NAME");
    try h.expectVisible("COLLECTION");
    try h.expectVisible("List users");
    var buf: [1024]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, try readFile(tmp, "api.json", &buf), "\"name\": \"List users\"") != null);
    try h.send("/list\r");
    try h.expectVisible("requests(all)[1]");
    // Editing keeps the name, and shows it.
    try h.send("e/v2");
    try h.expectVisible(" List users ");
    _ = h.press(.escape);
    try testing.expectEqualStrings("List users", app.current.?.name);
    try testing.expectEqualStrings("one.test/v2", app.current.?.url);
    try h.send("r\x15\r");
    _ = h.press(.escape);
    try h.expectNotVisible("NAME");
    try testing.expectEqual(2, app.visible.items.len);
}

test "a gRPC request can point to a .proto file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "x.proto", .data = "package t; message M {} service Greeter { rpc Hello(M) returns (M); }" });
    var home: [64]u8 = undefined;
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    app.home = try std.fmt.bufPrint(&home, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var h = try Harness.init(testing.allocator, &app, 140, 30);
    defer h.deinit();
    try app.open(.{ .method = .GRPC, .url = "localhost:1" });
    _ = h.tick();
    // URL, metadata, message, then the file.
    try h.send("\t\t\t~/x.proto");
    try h.expectVisible(".proto file");
    try h.send("\x12");
    try settle(&h);
    try h.expectVisible("rpc Hello(t.M) returns (t.M);");
    try testing.expectEqualStrings("~/x.proto", app.current.?.proto);
    try h.send("e\t\t\tnope\x12");
    try settle(&h);
    try h.expectVisible("x.protonope does not exist.");
}

test "AWS keys are set up in the modal and sign the request" {
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
    defer server.stop();
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 80, 12);
    defer h.deinit();
    var url_buffer: [64]u8 = undefined;
    try addRequests(&app, &.{server.url(&url_buffer)});
    // Left twice from bearer goes past None to the last type.
    try h.send("a\x1b[Z\x1b[D\x1b[D");
    try h.expectVisible("AWS signature");
    try h.send("\tAKID\thunter2\ttemp\teu-de\r");
    try h.expectVisible("Enter the region and the service");
    try h.expectNotVisible("hunter2");
    try h.expectNotVisible("temp ");
    try h.send("\ts3\r");
    try testing.expectEqual(null, app.auth_form);
    try h.send("s");
    try settle(&h);
    const got = server.request();
    try testing.expect(std.mem.indexOf(u8, got, "authorization: AWS4-HMAC-SHA256 Credential=AKID/") != null);
    try testing.expect(std.mem.indexOf(u8, got, "/eu-de/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-security-token, Signature=") != null);
    try testing.expect(std.mem.indexOf(u8, got, "x-amz-security-token: temp\r\n") != null);
    try testing.expectEqual(1, std.mem.count(u8, got, "host: "));

    // Another type leaves nothing of it behind.
    try h.send("a\x1b[Z\x1b[C\x1b[C\tt\r");
    try testing.expectEqual(.bearer, app.current.?.auth.type);
    try testing.expectEqualStrings("", app.current.?.auth.region);
}

test "earlier responses are kept as they come, and can be looked at" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var kept = testing.tmpDir(.{ .iterate = true });
    defer kept.cleanup();
    {
        var server: http.TestServer = undefined;
        try server.start("HTTP/1.1 302 First\r\nLocation: /y\r\nContent-Length: 3\r\n\r\none");
        defer server.stop();
        server.second = "HTTP/1.1 200 Second\r\nContent-Length: 3\r\n\r\ntwo";
        var app: App = undefined;
        try testApp(&app, tmp);
        defer app.deinit();
        try app.loadResponses(try collection.testStorage(kept));
        var h = try Harness.init(testing.allocator, &app, 120, 30);
        defer h.deinit();
        try h.send(":coll\rnapi\r\r");
        var url: [64]u8 = undefined;
        try app.open(.{ .url = server.url(&url) });
        try h.send("\x12");
        try settle(&h);
        try h.send("[");
        try h.expectVisible("There is no earlier response.");
        try h.send("s");
        try settle(&h);
        try h.expectVisible("[200 Second] 1 of 2 ");
        try h.expectVisible("two");
        try h.send("[");
        try h.expectVisible("[302 First] 2 of 2, ");
        try h.expectVisible("one");
        try h.send("f");
        try h.expectVisible("Only the last response can be followed.");
        try h.send("h");
        try h.expectVisible("Location: /y");
        try h.send("h]");
        try h.expectVisible("two");
        try h.send("]");
        try h.expectVisible("This is the last response.");
        // The table is about the last one, whatever was looked at.
        try h.send("[");
        _ = h.press(.escape);
        try h.expectVisible("200");
        // Not quitting stands for being killed.
        app.responses_kept_at = null;
        _ = h.tick();
        try testing.expect(!app.responses_changed);
    }
    var app: App = undefined;
    try testApp(&app, tmp);
    defer app.deinit();
    try app.loadResponses(try collection.testStorage(kept));
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try h.send("\r");
    try h.expectVisible("[200 Second] 1 of 2 ");
    try h.send("[");
    try h.expectVisible("[302 First] 2 of 2, ");
    try h.expectVisible("one");
    // What failed since does not hide what there was.
    _ = h.press(.escape);
    app.current.?.last.job.?.outcome = error.Unexpected;
    try app.current.?.set(testing.allocator, .{ .url = "ftp://x" });
    try h.send("s\r[");
    try h.expectVisible("[302 First] 2 of 2, ");
}

test "a long body is shown in parts and searched as a whole" {
    const size = 2 * display.max_shown + 100;
    const body = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(body);
    for (body, 0..) |*c, i| c.* = if (i % 64 == 63) '\n' else '.';
    @memcpy(body[0..5], "Alpha");
    @memcpy(body[display.max_shown + 64 ..][0..4], "Beta");
    @memcpy(body[size - 30 ..][0..5], "ALPHA");
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    try app.open(.{ .url = "a.test" });
    try app.current.?.restore(testing.allocator, testing.io, .{ .status = 200, .reason = "OK", .headers = &.{}, .body = body, .truncated = false, .elapsed_ms = 1 }, "", 0);
    _ = h.press(.escape);
    try h.send("\r");
    try h.expectVisible("Alpha");
    try h.send("P");
    try h.expectVisible("This is the first part.");
    try h.send("G");
    try h.expectVisible("[part 1 of 3, press p for the next one]");
    try h.send("p");
    try h.expectVisible("Beta");
    try h.send("ppG");
    try h.expectVisible("This is the last part.");
    try h.expectVisible("[part 3 of 3, press shift-p for the one before]");

    const answer = app.current.?.viewed();
    try h.send("PP/beta\r");
    try testing.expectEqual(1, answer.part);
    try h.expectVisible("Beta");
    // Around the end and back, over a part without a match.
    try h.send("/alpha\r");
    try testing.expectEqual(2, answer.part);
    try h.expectVisible("ALPHA");
    try h.send("n");
    try testing.expectEqual(0, answer.part);
    try h.send("N");
    try testing.expectEqual(2, answer.part);
    try h.send("N");
    try testing.expectEqual(0, answer.part);
    try h.send("/gamma\r");
    try h.expectVisible("Nothing matches gamma.");
    try h.send("hp");
    try h.expectVisible("All of it is shown.");
}

test "a body is cut off where the user says" {
    var app: App = .init(testing.allocator, testing.io);
    defer app.deinit();
    app.max_body = 3;
    var server: http.TestServer = undefined;
    try server.start("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabcde");
    defer server.stop();
    var h = try Harness.init(testing.allocator, &app, 120, 30);
    defer h.deinit();
    var url: [64]u8 = undefined;
    try app.open(.{ .url = server.url(&url) });
    try h.send("\x12");
    try settle(&h);
    try h.expectVisible("[cut off after 3B]");
}
