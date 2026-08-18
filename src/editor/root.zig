//! Strata editor.
//!
//! Depends on the engine; the engine does not depend on this. `strata_runtime`
//! links the engine alone.

const std = @import("std");

pub const document = @import("document.zig");
pub const ui = @import("ui.zig");
pub const app = @import("app.zig");
pub const layout = @import("layout.zig");
pub const exporter = @import("export.zig");

pub const Document = document.Document;
pub const NodeId = document.NodeId;
pub const Editor = ui.Editor;

test {
    std.testing.refAllDecls(@This());
}
