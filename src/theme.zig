//! Colors, after the stock k9s skin. Indexed so they work without truecolor.

const zui = @import("zui");
const Style = zui.Style;

fn fg(index: u8) Style {
    return Style.default.withFg(.{ .indexed = index });
}

fn badge(index: u8) Style {
    return Style.default.withFg(.black).withBg(.{ .indexed = index });
}

pub const logo = fg(214).withBold();
pub const info_label = fg(214);
pub const info_value = fg(255).withBold();
pub const menu_key = fg(33).withBold();
pub const menu_text = fg(246);

pub const border = fg(33);
pub const border_focused = fg(117).withBold();
pub const border_idle = fg(240);
pub const title = fg(51).withBold();
pub const title_detail = fg(201).withBold();
pub const title_count = fg(230).withBold();
pub const title_filter = fg(78).withBold();

pub const table_header = fg(255).withBold();
pub const row_new = fg(246);
pub const row_ok = fg(117);
pub const row_redirect = fg(214);
pub const row_error = fg(202);
pub const row_sending = fg(78);

pub const query_keyword = fg(33).withBold();
pub const query_argument = fg(117);
pub const query_variable = fg(214);
pub const query_string = fg(78);
pub const query_value = fg(201);
pub const query_problem = fg(202).withUnderline();
pub const docs_heading = fg(51).withBold();
pub const docs_link = fg(117);
pub const docs_value = fg(214);
pub const docs_text = fg(246);

pub const crumb = badge(51);
pub const crumb_active = badge(214);
pub const prompt = fg(117);
pub const hint = fg(240);
pub const match = badge(230);
pub const match_current = badge(214).withBold();
pub const flash_info = fg(230);
pub const flash_error = fg(202);

/// The cursor row takes its row's color as the background, like k9s.
pub fn cursor(row: Style) Style {
    return Style.default.withFg(.black).withBg(row.fg).withBold();
}
