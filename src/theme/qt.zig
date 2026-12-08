//! Re-export shim: Qt appearance policy lives in libpearl-integrations.
const q = @import("libpearl-integrations").qt;
pub const Config = q.Config;
pub const Target = q.Target;
pub const Status = q.Status;
pub const fontPoints = q.fontPoints;
pub const serializeEngine = q.serializeEngine;
pub const selected = q.selected;
pub const roles = q.roles;
pub const serialize = q.serialize;
