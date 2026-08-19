//! The editor's colours.
//!
//! Built rather than picked from dvui's set, because the one colour the editor
//! cannot choose is the viewport's: that is the game's clear colour, and it is
//! dark. A light chrome around it makes the viewport read as a hole punched in
//! the window rather than the thing the window is for. So the chrome is built
//! outward from the viewport instead — panels a little lighter than the scene,
//! controls lighter again, and the only saturated colour reserved for
//! selection.
//!
//! Greys are near-neutral with a slight blue cast. A perfectly neutral grey
//! next to a coloured scene reads as faintly yellow, and the cast cancels it.

const dvui = @import("dvui");

const Color = dvui.Color;
const Font = dvui.Font;
const Theme = dvui.Theme;

/// The viewport's clear colour. Everything else is placed relative to it, so
/// this is the number to change first.
pub const viewport: Color = .{ .r = 0x1e, .g = 0x1e, .b = 0x22 };

/// Panel interiors: a step lighter than the scene, so the viewport is the
/// darkest thing on screen and therefore the focus.
const surface: Color = .{ .r = 0x26, .g = 0x27, .b = 0x2c };
/// Window background behind the panels, darker than they are, so panels read
/// as raised rather than as holes.
const backdrop: Color = .{ .r = 0x1a, .g = 0x1b, .b = 0x1f };
/// Buttons, entries, dropdowns.
const control: Color = .{ .r = 0x33, .g = 0x35, .b = 0x3c };
const control_hover: Color = .{ .r = 0x3e, .g = 0x41, .b = 0x4a };
const control_press: Color = .{ .r = 0x4a, .g = 0x4e, .b = 0x59 };
const border: Color = .{ .r = 0x3a, .g = 0x3c, .b = 0x44 };

/// Selection. Warm on purpose: the scene is full of arbitrary colours a game
/// author chose, and a blue selection disappears against a blue sprite. Amber
/// is rare enough in scene content to stay legible, and it already matches the
/// viewport's selection outline.
pub const accent: Color = .{ .r = 0xf0, .g = 0xa5, .b = 0x30 };
const accent_press: Color = .{ .r = 0xd8, .g = 0x8f, .b = 0x22 };

pub const text: Color = .{ .r = 0xe4, .g = 0xe6, .b = 0xea };
/// Secondary text: node types, hints, the status bar. Dim enough to stop
/// competing with names, light enough to still read.
pub const muted: Color = .{ .r = 0x8b, .g = 0x8f, .b = 0x9a };
/// Something that would destroy work, and the stop control.
pub const danger: Color = .{ .r = 0xe0, .g = 0x5c, .b = 0x50 };
/// The play control. Green because it is the one place in the editor that
/// starts something rather than changing it.
pub const go: Color = .{ .r = 0x5c, .g = 0xc9, .b = 0x76 };

/// The mode sidebar. Darker than a panel so the edge of the window reads as
/// chrome rather than as another panel competing for attention.
pub const sidebar_fill: Color = .{ .r = 0x15, .g = 0x16, .b = 0x1a };
/// Text on an accent fill. White fails to separate from amber.
pub const on_accent: Color = .{ .r = 0x1a, .g = 0x16, .b = 0x0c };

/// Chrome that floats over the viewport. Darker than a panel and slightly
/// transparent, so it reads as sitting on top of the scene rather than as a
/// hole cut in it, and the scene stays partly visible underneath.
pub const overlay_fill: Color = .{ .r = 0x18, .g = 0x19, .b = 0x1e, .a = 0xe0 };
pub const overlay_border: Color = .{ .r = 0x44, .g = 0x47, .b = 0x50 };

pub const strata: Theme = .{
    .name = "Strata Dark",
    .dark = true,

    // Borrowed from a builtin rather than embedded again: the font lookups
    // below name families, and a theme that names a family it does not carry
    // makes dvui fall back and warn on every start.
    .embedded_fonts = Theme.builtin.adwaita_dark.embedded_fonts,

    .font_body = .find(.{ .family = "Vera Sans" }),
    .font_heading = .find(.{ .family = "Vera Sans", .weight = .bold }),
    .font_title = .find(.{ .family = "Vera Sans", .size = Font.DefaultSize + 2 }),
    .font_mono = .find(.{ .family = "Vera Sans Mono" }),

    .focus = accent,

    // `.content` — the fallback, and what text entries and lists sit on.
    .fill = surface,
    .fill_hover = control_hover,
    .fill_press = control_press,
    .text = text,
    .text_select = .{ .r = 0x5a, .g = 0x45, .b = 0x18 },
    .border = border,

    .control = .{
        .fill = control,
        .fill_hover = control_hover,
        .fill_press = control_press,
        .text = text,
        .border = border,
    },

    .window = .{
        .fill = backdrop,
        .text = text,
        .border = border,
    },

    .highlight = .{
        .fill = accent,
        .fill_hover = accent,
        .fill_press = accent_press,
        // Dark text on amber: white on this fill fails to separate.
        .text = .{ .r = 0x1a, .g = 0x16, .b = 0x0c },
        .border = accent_press,
    },

    .err = .{
        .fill = danger,
        .fill_hover = danger,
        .fill_press = .{ .r = 0xc4, .g = 0x48, .b = 0x3e },
        .text = .{ .r = 0x1a, .g = 0x0e, .b = 0x0c },
        .border = .{ .r = 0xc4, .g = 0x48, .b = 0x3e },
    },
};
