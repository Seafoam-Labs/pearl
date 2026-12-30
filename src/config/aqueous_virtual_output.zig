//! Runtime virtual-display state shared by settings clients and the UI.
pub const Result = enum { none, created, removed };
pub const capability = "virtual_outputs_v1";
pub const create_op = "display.virtual_output.create";
pub const remove_op = "display.virtual_output.remove";
pub const max_name = 64;
