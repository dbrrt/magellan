//! The modal that asks for a request's credentials.

const std = @import("std");
const zui = @import("zui");
const theme = @import("theme.zig");
const auth = @import("auth.zig");
const Auth = auth.Auth;
const Rect = zui.Rect;

const types = std.enums.values(auth.Type);
const label_width = 15;

pub const AuthForm = struct {
    type: auth.Type = .none,
    /// In the order of `Auth.texts`.
    inputs: [Auth.texts.len]zui.TextInput,
    row: Row = .type,

    /// The type, then the fields in the order of `Auth.texts`.
    const Row = enum(usize) { type, name, secret, token, region, service };
    pub const Result = enum { open, cancel, save };

    pub fn init(gpa: std.mem.Allocator, from: Auth) !AuthForm {
        var form: AuthForm = .{ .inputs = @splat(.init(gpa)) };
        errdefer form.deinit();
        form.setMask('•');
        inline for (&form.inputs, Auth.texts) |*field, text| try field.setText(@field(from, text));
        // Bearer is the usual choice, so a token can be pasted right away.
        form.type = if (from.type == .none) .bearer else from.type;
        form.row = form.rows()[1];
        form.syncFocus();
        return form;
    }

    pub fn deinit(self: *AuthForm) void {
        for (&self.inputs) |*field| field.deinit();
    }

    fn input(self: *AuthForm, row: Row) *zui.TextInput {
        return &self.inputs[@intFromEnum(row) - 1];
    }

    fn setMask(self: *AuthForm, mask: ?u21) void {
        self.input(.secret).mask = mask;
        self.input(.token).mask = mask;
    }

    fn isHidden(self: *AuthForm) bool {
        return self.input(.secret).mask != null;
    }

    /// What was entered, without fields the type does not show.
    pub fn value(self: *const AuthForm) Auth {
        var result: Auth = .{ .type = self.type };
        inline for (Auth.texts, 1..) |text, row| {
            if (std.mem.indexOfScalar(Row, self.rows(), @enumFromInt(row)) != null)
                @field(result, text) = self.inputs[row - 1].text();
        }
        return result;
    }

    fn rows(self: *const AuthForm) []const Row {
        return switch (self.type) {
            .none => &.{.type},
            .bearer => &.{ .type, .secret },
            .basic, .header, .query => &.{ .type, .name, .secret },
            .aws => &.{ .type, .name, .secret, .token, .region, .service },
        };
    }

    fn label(self: *const AuthForm, row: Row) []const u8 {
        return switch (row) {
            .type => "Type",
            .name => switch (self.type) {
                .basic => "User",
                .aws => "Access key",
                else => "Name",
            },
            .secret => switch (self.type) {
                .bearer => "Token",
                .basic => "Password",
                .aws => "Secret key",
                else => "Key",
            },
            .token => "Session token",
            .region => "Region",
            .service => "Service",
        };
    }

    pub fn handleKey(self: *AuthForm, key: zui.Key) !Result {
        defer self.syncFocus();
        if (key.is(.escape)) return .cancel;
        if (key.is(.enter)) return .save;
        if (key.matches('o', .{ .ctrl = true })) {
            self.setMask(if (self.isHidden()) null else '•');
        } else if (key.is(.up) or (key.is(.tab) and key.mods.shift)) {
            self.move(-1);
        } else if (key.is(.down) or key.is(.tab)) {
            self.move(1);
        } else if (self.row == .type) {
            const step: usize = if (key.is(.left)) types.len - 1 else if (key.is(.right) or key.matches(' ', .{})) 1 else 0;
            self.type = types[(@intFromEnum(self.type) + step) % types.len];
        } else _ = try self.input(self.row).handleKey(key);
        return .open;
    }

    fn move(self: *AuthForm, by: isize) void {
        const all = self.rows();
        const at: isize = @intCast(std.mem.indexOfScalar(Row, all, self.row) orelse 0);
        self.row = all[@intCast(@mod(at + by, @as(isize, @intCast(all.len))))];
    }

    fn syncFocus(self: *AuthForm) void {
        for (&self.inputs, 1..) |*field, row| field.focused = @intFromEnum(self.row) == row;
    }

    pub fn render(self: *AuthForm, frame: *zui.Frame) void {
        const buf = frame.buffer;
        // Leaves the last line of the smallest screen free for messages.
        const area = zui.centered(frame.area, 64, @intCast(@max(9, self.rows().len + 5)));
        (zui.Clear{}).render(area, buf);
        const block: zui.Block = .{
            .title = " authentication ",
            .title_alignment = .center,
            .style = theme.border_focused,
            .title_style = theme.title,
        };
        block.render(area, buf);
        const inner = block.innerArea(area);
        if (inner.height < self.rows().len + 3 or inner.width < label_width + 10) return;

        frame.setCursor(null);
        for (self.rows(), 0..) |row, i| {
            // A blank line sets the type apart.
            const y = inner.y + 1 + @as(u16, @intCast(if (i == 0) 0 else i + 1));
            const focused = row == self.row;
            _ = buf.setString(inner.x + 1, y, self.label(row), label_width - 1, if (focused) theme.title else theme.menu_text);
            const field = Rect.init(inner.x + label_width, y, inner.width - label_width - 1, 1);
            if (row == .type) {
                var text: [48]u8 = undefined;
                const shown = std.fmt.bufPrint(&text, "‹ {s} ›", .{self.type.label()}) catch self.type.label();
                _ = buf.setString(field.x, y, shown, field.width, if (focused) theme.cursor(theme.row_ok) else theme.info_value);
            } else viewInput(self.input(row), switch (row) {
                .token => "(only for temporary keys)",
                .region => "eu-de",
                .service => "s3",
                else => "(empty)",
            }, field, frame);
        }
        const hints = [_]zui.Hint{
            .{ .key = "enter", .description = "Save" },
            .{ .key = "esc", .description = "Cancel" },
            .{ .key = "‹ ›", .description = "Type" },
            .{ .key = "ctrl-o", .description = if (self.isHidden()) "Show" else "Hide" },
        };
        (zui.KeyHints{
            .hints = if (self.row == .type) &hints else &.{ hints[0], hints[1], hints[3] },
            .key_style = theme.menu_key,
            .description_style = theme.menu_text,
            .alignment = .center,
        }).render(.init(inner.x, inner.bottom() - 1, inner.width, 1), buf);
    }

    fn viewInput(field: *zui.TextInput, placeholder: []const u8, area: Rect, frame: *zui.Frame) void {
        field.placeholder = placeholder;
        field.placeholder_style = theme.hint;
        field.style = theme.info_value;
        field.scrollToCursor(area.width);
        field.render(area, frame.buffer);
        if (field.focused) frame.setCursor(field.cursorPosition(area));
    }
};
