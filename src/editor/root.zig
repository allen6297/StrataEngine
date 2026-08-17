//! Strata editor.
//!
//! Depends on the engine; the engine does not depend on this. `strata_runtime`
//! links the engine alone.

const std = @import("std");

pub const document = @import("document.zig");

pub const Document = document.Document;
pub const NodeId = document.NodeId;

test {
    std.testing.refAllDecls(@This());
}
