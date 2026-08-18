//! The RoseGold boundary.
//!
//! Scripting is optional at compile time, and optional in two separate ways.
//! RoseGold may not be linked in at all (`-Dscripting=false`, or an unresolved
//! dependency), and the version that *is* linked may predate the embedding
//! surface the engine needs. Both are ordinary situations for a separate
//! project on its own release cadence, and neither may break the build.
//!
//! So availability is a property of what the module actually exposes, not of
//! whether it resolved: an older RoseGold exports only its own skeleton, and
//! reaching for `module.vm` there is a compile error rather than a runtime
//! one. `status` says which of the three states applies, and the engine
//! reports it rather than failing or pretending.

const std = @import("std");

const build_options = @import("build_options");

/// The RoseGold module, or an empty namespace when it was not linked.
pub const module = if (build_options.rosegold) @import("rosegold") else struct {};

/// Whether the linked RoseGold exposes the embedding surface.
pub const available = build_options.rosegold and
    @hasDecl(module, "vm") and
    @hasDecl(module, "parser");

pub const Status = enum {
    /// Built without RoseGold.
    absent,
    /// Linked, but too old to embed: its module root does not expose `vm` and
    /// `parser`.
    no_embedding_api,
    ready,
};

pub const status: Status = if (!build_options.rosegold)
    .absent
else if (!available)
    .no_embedding_api
else
    .ready;

pub fn describe() []const u8 {
    return switch (status) {
        .absent => "unavailable",
        .no_embedding_api => "linked, but no embedding API",
        .ready => "RoseGold",
    };
}

/// The VM's embedding surface: `Session`, host functions, marshalling,
/// bytecode serialization. See RoseGold's docs/vm-api.md.
pub const rg = if (available) module.vm else struct {};

/// RoseGold's parser, for turning script source into a module the VM compiles.
pub const parser = if (available) module.parser else struct {};

test "scripting reports its own state honestly" {
    // Every state is correct; what would be wrong is claiming to be ready and
    // then failing to resolve the embedding surface.
    switch (status) {
        .ready => {
            try std.testing.expect(available);
            try std.testing.expect(@hasDecl(rg, "Session"));
            try std.testing.expect(@hasDecl(parser, "parse"));
        },
        .absent, .no_embedding_api => try std.testing.expect(!available),
    }
    try std.testing.expect(describe().len > 0);
}
