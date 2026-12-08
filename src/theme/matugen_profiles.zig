//! Re-export shim: the application-profile contract lives in libpearl-integrations.
const m = @import("libpearl-integrations").matugen_profiles;
pub const Application = m.Application;
pub const count = m.count;
pub const displayName = m.displayName;
pub const legacy_applications = m.legacy_applications;
pub const defaults_revision = m.defaults_revision;
pub const Descriptor = m.Descriptor;
pub const Selection = m.Selection;
pub const Config = m.Config;
pub const Target = m.Target;
pub const Status = m.Status;
pub const effective = m.effective;
pub const template = m.template;
