//! Re-export shim: application-profile rendering lives in pearl-themes.
//! Runtime functions take the narrow Input; callers project Preferences.
const ap = @import("pearl-themes").application_profiles;
pub const Input = ap.Input;
pub const saveRuntime = ap.saveRuntime;
pub const loadRuntime = ap.loadRuntime;
pub const snapshotPath = ap.snapshotPath;
pub const save = ap.save;
pub const load = ap.load;
pub const prune = ap.prune;
pub const Output = ap.Output;
pub const render = ap.render;
pub const renderWithContext = ap.renderWithContext;
pub const Review = ap.Review;
pub const reviewStarship = ap.reviewStarship;
pub const installStarship = ap.installStarship;
pub const installStarshipGuarded = ap.installStarshipGuarded;
pub const reconcile = ap.reconcile;
pub const reconcileGuarded = ap.reconcileGuarded;
pub const verifyPackage = ap.verifyPackage;
