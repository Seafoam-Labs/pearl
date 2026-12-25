# Packaging

Manifests for the single `kelpie` package (daemon, app, CLI and desktop
surface). `zig build install` installs the binaries, desktop entry, AppStream
metadata, icon and these manifests under the install prefix:

| Source | Installed path |
| --- | --- |
| `systemd/kelpied.service` | `/usr/lib/systemd/system/kelpied.service` |
| `sysusers/kelpie.conf` | `/usr/lib/sysusers.d/kelpie.conf` |
| `tmpfiles/kelpie.conf` | `/usr/lib/tmpfiles.d/kelpie.conf` |
| `dbus-1/system.d/org.devario.Kelpie1.conf` | `/usr/share/dbus-1/system.d/org.devario.Kelpie1.conf` |
| `dbus-1/system-services/org.devario.Kelpie1.service` | `/usr/share/dbus-1/system-services/org.devario.Kelpie1.service` |
| `kelpie.conf.example` | `/usr/share/doc/kelpie/kelpie.conf.example` |
| `PKGBUILD` | package recipe (not installed) |

`/etc/kelpie.conf` is not created by the package; the example is reference
documentation only. No secret, development or test files are installed.

## Staging install

```sh
cd subprojects/kelpie
DESTDIR=/tmp/kelpie-stage zig build install --prefix /usr \
  -Dsystem-core=true -Doptimize=safe -Dcpu=baseline
```

The staged tree is under `/tmp/kelpie-stage/usr`. `zig build test-package` runs
the offline staging check: it builds from a clean copy against the installed
libpearl source layout (`LIBPEARL_PREFIX`, default `/usr/share/zig/libpearl`),
installs into a temporary `DESTDIR`, validates the manifests and exercises the
installed daemon through D-Bus activation plus the installed CLI.

The Arch recipe (`packaging/PKGBUILD` here) and the Devario recipe
(`packaging/Devario/kelpie/PKGBUILD` in the Pearl checkout) build
`subprojects/kelpie` from the Pearl source archive and link the packaged
`libpearl-1` core with `-Dsystem-core=true`. Both pass `-Dapp-version="$pkgver"`,
keep `_pearlver` in step with the Pearl release tag, and validate the app
version and activation path through `zig build test-package`. They do not
enable services or install configuration at `/etc`.
