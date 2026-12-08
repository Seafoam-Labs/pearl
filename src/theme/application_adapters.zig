//! Re-export shim: built-in application metadata lives in libpearl-integrations.
const ad = @import("libpearl-integrations").application_adapters;
pub const Application = ad.Application;
pub const Group = ad.Group;
pub const group = ad.group;
pub const commands = ad.commands;
pub const flatpaks = ad.flatpaks;
pub const detected = ad.detected;
pub const managed = ad.managed;
pub const root = ad.root;
pub const name = ad.name;
pub const allowed = ad.allowed;
pub const instructions = ad.instructions;
