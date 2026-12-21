//! Root for the Sticky Notes socket loopback tests. The root lives beside
//! `src/notes/` so the socket module can reach the shared CLI/runtime helpers
//! under `src/cli/` and `src/aqueous/`.
test {
    _ = @import("notes/rpc_test.zig");
}
