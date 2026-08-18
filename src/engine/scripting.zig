//! The RoseGold boundary.
//!
//! Scripting is optional at compile time. RoseGold is a separate project with
//! its own repo and release cadence, so the engine has to build whether or not
//! it is present — otherwise every Strata build is hostage to the state of a
//! language that is still being written.
//!
//! Availability is decided by `build.zig`: `-Drosegold-path` for a local
//! checkout, otherwise the pinned dependency, otherwise nothing.
//!
//! What is here is the wiring, not the boundary. `Script` as a component, the
//! embed API (`create VM -> load bytecode -> call function -> read/write host
//! struct`) and the type registry that marshals a RoseGold value into a
//! component field are step 6. Today the module exposes only what `zig init`
//! generated, so `smokeTest` checks that the plumbing reaches it and nothing
//! more.

const std = @import("std");

const build_options = @import("build_options");

/// Whether the engine was built with RoseGold linked in.
pub const available = build_options.rosegold;

/// The RoseGold module, or an empty namespace when it was not linked.
pub const vm = if (available) @import("rosegold") else struct {};

/// Proves the module resolved and is callable across the boundary. Returns
/// null when scripting was not built in.
///
/// Deliberately trivial: it calls into whatever RoseGold currently exports, so
/// it verifies the build wiring without pretending an embed API exists.
pub fn smokeTest() ?i32 {
    if (!available) return null;
    return vm.add(2, 3);
}

test "scripting reports its own availability honestly" {
    // Both outcomes are correct; what would be wrong is claiming to be
    // available and then failing to resolve the module.
    if (available) {
        try std.testing.expectEqual(@as(?i32, 5), smokeTest());
    } else {
        try std.testing.expectEqual(@as(?i32, null), smokeTest());
    }
}
