//! Re-export shim: the generic widget constructors live in libpearl. The two
//! RTL-mirrored navigation icons stay shell-side because they depend on the
//! shell translation runtime's direction; they move with i18n in Phase 3.
const w = @import("libpearl").widgets;
pub const readable = w.readable;
pub const label = w.label;
pub const column = w.column;
pub const row = w.row;
pub const wrappingButton = w.wrappingButton;
pub const SessionTile = w.SessionTile;
pub const SessionContent = w.SessionContent;
pub const sessionContent = w.sessionContent;
pub const sessionTile = w.sessionTile;
pub const name = w.name;
pub const expander = w.expander;
pub const tagExpanderArrow = w.tagExpanderArrow;
pub const icon = w.icon;
pub const iconButton = w.iconButton;
pub const MenuItem = w.MenuItem;
pub const menuItem = w.menuItem;
pub const card = w.card;
pub const Disclosure = w.Disclosure;
pub const disclosure = w.disclosure;
pub const appendStacked = w.appendStacked;
pub const disclosureStack = w.disclosureStack;
pub const clamp = w.clamp;
pub const actionFlow = w.actionFlow;
pub const formRow = w.formRow;
pub const formLine = w.formLine;
pub const describeRow = w.describeRow;
pub const rowDescription = w.rowDescription;
pub const flow = w.flow;
pub const section = w.section;
pub const Tile = w.Tile;
pub const tile = w.tile;
pub const pill = w.pill;
pub const slider = w.slider;
pub const volumeSymbol = w.volumeSymbol;
pub const Status = w.Status;
pub const status = w.status;
pub const listSetup = w.listSetup;
pub const listBind = w.listBind;

/// Mirrored for right-to-left languages.
pub fn backIcon() [*:0]const u8 {
    return if (@import("i18n").rtl()) "pearl-go-next-symbolic" else "pearl-go-previous-symbolic";
}
pub fn forwardIcon() [*:0]const u8 {
    return if (@import("i18n").rtl()) "pearl-go-previous-symbolic" else "pearl-go-next-symbolic";
}
