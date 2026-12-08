//! Re-export shim: log redaction lives in libpearl.
const st = @import("libpearl").safe_text;
pub const limit = st.limit;
pub const SafeText = st.SafeText;
pub const safe = st.safe;
pub const Fingerprint = st.Fingerprint;
pub const fingerprint = st.fingerprint;
