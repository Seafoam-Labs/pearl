//! Re-export shim: community repository transport lives in libpearl-integrations.
const r = @import("libpearl-integrations").repository;
pub const c = r.c;
pub const Source = r.Source;
pub const Sources = r.Sources;
pub const default_enabled = r.default_enabled;
pub const default_source = r.default_source;
pub const Release = r.Release;
pub const Index = r.Index;
pub const Page = r.Page;
pub const url = r.url;
pub const sources = r.sources;
pub const saveSources = r.saveSources;
pub const parseIndex = r.parseIndex;
pub const download = r.download;
pub const cachePath = r.cachePath;
pub const refresh = r.refresh;
