# C binding shims

Translation units for the system C libraries used by the daemon and the app.
No library implementation is copied; `translate-c` generates the Zig
declarations from the installed headers at build time.

- `curl.h` includes the system `curl/curl.h` (which exposes the native
  WebSocket declarations) plus the POSIX headers used by libcurl callbacks.
- `sqlite.h` includes the system `sqlite3.h`.
