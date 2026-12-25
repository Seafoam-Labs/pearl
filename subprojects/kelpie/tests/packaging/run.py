#!/usr/bin/env python3
"""Stage-install and manifest validation for the Kelpie package.

Builds the package from a clean temporary source tree with the installed
libpearl source layout (LIBPEARL_PREFIX, default /usr/share/zig/libpearl),
installs into a private DESTDIR prefix, validates the manifests and exercises
the installed daemon through D-Bus activation and the installed CLI.

No host installation, system service enablement or network access is needed.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

PACKAGE_ROOT = Path(__file__).resolve().parents[2]
PEARL_VERSION = "1.3.0"
EXPECTED_FILES = {
    "bin/kelpictl": 0o755,
    "bin/kelpie": 0o755,
    "bin/kelpied": 0o755,
    "lib/systemd/system/kelpied.service": 0o644,
    "lib/sysusers.d/kelpie.conf": 0o644,
    "lib/tmpfiles.d/kelpie.conf": 0o644,
    "share/applications/org.devario.Kelpie.desktop": 0o644,
    "share/dbus-1/system.d/org.devario.Kelpie1.conf": 0o644,
    "share/dbus-1/system-services/org.devario.Kelpie1.service": 0o644,
    "share/doc/kelpie/kelpie.conf.example": 0o644,
    "share/icons/hicolor/scalable/apps/org.devario.Kelpie.svg": 0o644,
    "share/metainfo/org.devario.Kelpie.metainfo.xml": 0o644,
}
FORBIDDEN_TEXT = (
    "BEGIN PRIVATE KEY",
    "dev-device.json",
    "fluxer-bot.env",
    "FLUXER_SESSION_TOKEN",
)
IGNORED_COPY_NAMES = {
    ".git",
    ".zig-cache",
    "zig-out",
    "__pycache__",
    ".venv",
    ".ruff_cache",
    ".pytest_cache",
}


def check(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)
    print(f"[PASS] {message}", flush=True)


def run(
    command: list[str],
    *,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
    timeout: float = 120.0,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {' '.join(command)}\n"
            f"stdout: {result.stdout[-2000:]}\nstderr: {result.stderr[-4000:]}"
        )
    return result


def libpearl_source() -> Path:
    configured = Path(os.environ.get("LIBPEARL_PREFIX", "/usr/share/zig/libpearl"))
    if configured.is_dir():
        return configured
    sibling = PACKAGE_ROOT.parents[2] / "libpearl"
    if sibling.is_dir():
        return sibling
    raise AssertionError(f"libpearl source not found at {configured} or {sibling}")


def copy_package_tree(destination: Path) -> None:
    def ignore(_directory: str, names: list[str]) -> set[str]:
        return {name for name in names if name in IGNORED_COPY_NAMES}

    shutil.copytree(PACKAGE_ROOT, destination, ignore=ignore)


def build_stage(work: Path) -> Path:
    source_root = work / "src"
    package_copy = source_root / f"pearl-{PEARL_VERSION}" / "subprojects" / "kelpie"
    package_copy.parent.mkdir(parents=True, exist_ok=True)
    copy_package_tree(package_copy)
    (source_root / "libpearl").symlink_to(libpearl_source())

    stage = work / "stage"
    env = os.environ.copy()
    env["DESTDIR"] = str(stage)
    run(
        [
            "zig",
            "build",
            "install",
            "--prefix",
            "/usr",
            "-Dsystem-core=true",
            "-Doptimize=safe",
            "-Dcpu=baseline",
        ],
        cwd=package_copy,
        env=env,
        timeout=600.0,
    )
    print(
        f"[PASS] staged install built from clean tree with {libpearl_source()}",
        flush=True,
    )
    return stage


def verify_tree(stage: Path) -> None:
    actual: dict[str, tuple[int, bool]] = {}
    for entry in sorted(stage.rglob("*")):
        if entry.is_dir():
            continue
        relative = entry.relative_to(stage).as_posix()
        mode = stat.S_IMODE(entry.lstat().st_mode)
        actual[relative] = (mode, entry.is_symlink())
    expected = {
        f"usr/{relative}": (mode, False) for relative, mode in EXPECTED_FILES.items()
    }
    check(
        actual == expected,
        "staged tree matches the packaged allowlist with exact modes",
    )
    for relative in forbidden_relative_paths(stage):
        raise AssertionError(
            f"unexpected development/secret file in package: {relative}"
        )
    check(True, "package contains no secrets, tests or development files")


def forbidden_relative_paths(stage: Path) -> list[str]:
    bad: list[str] = []
    for entry in stage.rglob("*"):
        if entry.is_dir():
            continue
        relative = entry.relative_to(stage).as_posix()
        lower = relative.lower()
        if (
            any(
                token in lower
                for token in ("test", "dev-", "secret", "fixture", ".env")
            )
            and relative != "usr/share/doc/kelpie/kelpie.conf.example"
        ):
            bad.append(relative)
            continue
        if entry.is_symlink():
            bad.append(relative)
            continue
        data = entry.read_bytes()
        if b"\x00" in data and relative.startswith(("usr/share/", "usr/lib/")):
            bad.append(relative)
            continue
        try:
            text = data.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if any(marker in text for marker in FORBIDDEN_TEXT):
            bad.append(relative)
    return bad


def verify_manifests(stage: Path) -> None:
    usr = stage / "usr"
    unit = (usr / "lib/systemd/system/kelpied.service").read_text(encoding="utf-8")
    for required in (
        "Type=dbus",
        "BusName=org.devario.Kelpie1",
        "User=kelpie",
        "Group=kelpie",
        "StateDirectory=kelpie",
        "StateDirectoryMode=0755",
        "UMask=0077",
        "ExecStart=/usr/bin/kelpied",
        "Restart=on-failure",
        "NoNewPrivileges=yes",
        "ProtectSystem=strict",
        "ReadWritePaths=/var/lib/kelpie",
    ):
        check(required in unit, f"systemd unit declares {required}")
    systemd_analyze = shutil.which("systemd-analyze")
    if systemd_analyze:
        result = subprocess.run(
            [
                systemd_analyze,
                "verify",
                f"--root={stage}",
                "--man=no",
                "--recursive-errors=no",
                "/usr/lib/systemd/system/kelpied.service",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        check(
            result.returncode == 0,
            f"systemd-analyze verify passes: {result.stderr.strip()}",
        )

    sysusers = (usr / "lib/sysusers.d/kelpie.conf").read_text(encoding="utf-8")
    check(
        'u kelpie - "Kelpie support service" /var/lib/kelpie /usr/bin/nologin'
        in sysusers,
        "sysusers entry creates the kelpie service account",
    )
    tmpfiles = (usr / "lib/tmpfiles.d/kelpie.conf").read_text(encoding="utf-8")
    check(
        "d /var/lib/kelpie 0755 kelpie kelpie -" in tmpfiles,
        "tmpfiles entry provisions /var/lib/kelpie",
    )

    policy_path = usr / "share/dbus-1/system.d/org.devario.Kelpie1.conf"
    policy = ET.parse(policy_path).getroot()
    owns = policy.findall("./policy[@user='kelpie']/allow[@own='org.devario.Kelpie1']")
    sends = policy.findall(
        "./policy[@context='default']/allow[@send_destination='org.devario.Kelpie1']"
    )
    receives = policy.findall(
        "./policy[@context='default']/allow[@receive_sender='org.devario.Kelpie1']"
    )
    check(
        bool(owns and sends and receives),
        "D-Bus policy grants ownership and default send/receive",
    )
    xmllint = shutil.which("xmllint")
    if xmllint:
        run([xmllint, "--noout", str(policy_path)])

    activation = (
        usr / "share/dbus-1/system-services/org.devario.Kelpie1.service"
    ).read_text(encoding="utf-8")
    for line in (
        "Name=org.devario.Kelpie1",
        "Exec=/usr/bin/kelpied",
        "User=kelpie",
        "SystemdService=kelpied.service",
    ):
        check(line in activation.splitlines(), f"D-Bus activation declares {line}")

    desktop_path = usr / "share/applications/org.devario.Kelpie.desktop"
    desktop = desktop_path.read_text(encoding="utf-8")
    for line in ("Type=Application", "Exec=kelpie", "Icon=org.devario.Kelpie"):
        check(line in desktop.splitlines(), f"desktop entry declares {line}")
    desktop_validate = shutil.which("desktop-file-validate")
    if desktop_validate:
        run([desktop_validate, str(desktop_path)])
        check(True, "desktop-file-validate passes")

    metainfo_path = usr / "share/metainfo/org.devario.Kelpie.metainfo.xml"
    metainfo = ET.parse(metainfo_path).getroot()
    release = metainfo.find("./releases/release[@version='0.1.0']")
    check(release is not None, "AppStream metadata includes the 0.1.0 release")
    appstreamcli = shutil.which("appstreamcli")
    if appstreamcli:
        run([appstreamcli, "validate", "--no-net", str(metainfo_path)])
        check(True, "appstreamcli validate passes")

    example = (usr / "share/doc/kelpie/kelpie.conf.example").read_text(encoding="utf-8")
    for key in (
        "api_base",
        "ws_url",
        "allow_insecure_http",
        "log_level",
    ):
        check(f"# {key}=" in example, f"config example documents {key}")

    recipes = [
        PACKAGE_ROOT / "packaging/PKGBUILD",
        PACKAGE_ROOT.parents[1] / "packaging/Devario/kelpie/PKGBUILD",
    ]
    for recipe_path in recipes:
        pkgbuild = recipe_path.read_text(encoding="utf-8")
        for line in (
            "pkgver=0.1.0",
            f"_pearlver={PEARL_VERSION}",
            "depends=('gtk4' 'glib2' 'libpearl>=0.1.2' 'curl' 'sqlite' 'systemd')",
            "makedepends=('zig=0.17.1' 'pkgconf' 'libpearl>=0.1.2')",
            'zig build install -Dsystem-core=true -Doptimize=safe -Dcpu=baseline -Dapp-version="$pkgver"',
            'zig build test -Dsystem-core=true -Doptimize=safe -Dapp-version="$pkgver"',
            'ln -sfn "${LIBPEARL_PREFIX:-/usr/share/zig/libpearl}" "$srcdir/libpearl"',
        ):
            check(line in pkgbuild, f"{recipe_path.relative_to(PACKAGE_ROOT.parents[1])} contains {line}")
        run(["bash", "-n", str(recipe_path)])
        check(True, f"{recipe_path.relative_to(PACKAGE_ROOT.parents[1])} parses as bash")


def verify_binaries(stage: Path) -> None:
    usr = stage / "usr"
    versions = {
        "kelpied": "kelpied 0.1.0",
        "kelpie": "kelpie 0.1.0",
        "kelpictl": "kelpictl 0.1.0",
    }
    for binary, marker in versions.items():
        result = run([str(usr / "bin" / binary), "--version"], timeout=20.0)
        check(marker in result.stdout, f"installed {binary} --version reports {marker}")

    readelf = shutil.which("readelf")
    if readelf:
        needed = run([readelf, "-d", str(usr / "bin/kelpie")]).stdout
        check(
            "libpearl-1.so.0" in needed,
            "installed app links the packaged libpearl-1 core",
        )
        daemon_needed = run([readelf, "-d", str(usr / "bin/kelpied")]).stdout
        check(
            "libgtk-4" not in daemon_needed and "libpearl" not in daemon_needed,
            "installed daemon stays free of GTK/libpearl",
        )
        ctl_needed = run([readelf, "-d", str(usr / "bin/kelpictl")]).stdout
        check(
            "libgtk-4" not in ctl_needed and "libpearl" not in ctl_needed,
            "installed CLI stays free of GTK/libpearl",
        )
    objdump = shutil.which("objdump")
    if objdump:
        dynamic = run([objdump, "-p", str(usr / "bin/kelpie")]).stdout
        check("gtk_mcp" not in dynamic, "installed app has no gtk-mcp dependency")


def verify_activation(stage: Path, work: Path) -> None:
    usr = stage / "usr"
    bus_dir = work / "activation"
    bus_dir.mkdir(mode=0o700)
    state_dir = bus_dir / "state"
    state_dir.mkdir(mode=0o700)
    services_dir = bus_dir / "services"
    services_dir.mkdir()
    bus_path = bus_dir / "bus"
    address = f"unix:path={bus_path}"
    config_path = bus_dir / "kelpie.conf"
    config_path.write_text(
        "api_base=https://127.0.0.1:9\nws_url=wss://127.0.0.1:9\nlog_level=info\n",
        encoding="utf-8",
    )
    config_path.chmod(0o600)
    pid_path = bus_dir / "daemon.pid"
    log_path = bus_dir / "daemon.log"
    wrapper_path = bus_dir / "kelpied-wrapper.sh"
    wrapper_path.write_text(
        "#!/bin/sh\n"
        f'echo $$ > "{pid_path}"\n'
        f'exec "{usr / "bin/kelpied"}" --config "{config_path}" --state-dir "{state_dir}"\n',
        encoding="utf-8",
    )
    wrapper_path.chmod(0o755)
    (services_dir / "org.devario.Kelpie1.service").write_text(
        f"[D-BUS Service]\nName=org.devario.Kelpie1\nExec={wrapper_path}\n",
        encoding="utf-8",
    )
    (bus_dir / "bus.conf").write_text(
        '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
        '        "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
        "<busconfig>\n"
        "  <type>session</type>\n"
        f"  <listen>{address}</listen>\n"
        "  <auth>EXTERNAL</auth>\n"
        f"  <servicedir>{services_dir}</servicedir>\n"
        '  <policy context="default">\n'
        '    <allow send_destination="*" eavesdrop="true"/>\n'
        '    <allow eavesdrop="true"/>\n'
        '    <allow own="*"/>\n'
        "  </policy>\n"
        "</busconfig>\n",
        encoding="utf-8",
    )

    env = os.environ.copy()
    env["DBUS_SYSTEM_BUS_ADDRESS"] = address
    log_handle = log_path.open("w", encoding="utf-8")
    bus = subprocess.Popen(
        ["dbus-daemon", "--config-file", str(bus_dir / "bus.conf"), "--nofork"],
        env=env,
        stdout=log_handle,
        stderr=log_handle,
        text=True,
    )
    daemon_pid: int | None = None
    try:
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and not bus_path.exists():
            time.sleep(0.05)
        check(bus_path.exists(), "private activation bus starts")

        result = subprocess.run(
            [str(usr / "bin/kelpictl"), "status", "--json"],
            env=env,
            capture_output=True,
            text=True,
            timeout=15.0,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(
                f"activation call failed rc={result.returncode}: {result.stderr}\n"
                f"log: {log_path.read_text(encoding='utf-8', errors='replace')}"
            )
        status = json.loads(result.stdout)
        check(status.get("version") == 1, "activated daemon answers the first CLI call")
        check(
            status.get("app_version") == "0.1.0",
            "activated daemon reports app version 0.1.0",
        )
        check(
            status.get("state") in ("unregistered", "offline", "connecting"),
            f"activated daemon exposes an offline state ({status.get('state')})",
        )

        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline and not pid_path.exists():
            time.sleep(0.05)
        check(
            pid_path.exists(),
            "activated daemon writes its pid through the staged wrapper",
        )
        daemon_pid = int(pid_path.read_text(encoding="utf-8").strip())
        for name, expected_mode in (
            ("device.key", 0o600),
            ("identity.json", 0o644),
            ("state.db", 0o600),
        ):
            path = state_dir / name
            check(path.is_file(), f"activated daemon creates {name}")
            actual_mode = stat.S_IMODE(path.stat().st_mode)
            check(
                actual_mode == expected_mode,
                f"activated daemon creates {name} with mode {expected_mode:o} (got {actual_mode:o})",
            )

        listed = subprocess.run(
            [str(usr / "bin/kelpictl"), "list", "--json"],
            env=env,
            capture_output=True,
            text=True,
            timeout=15.0,
            check=False,
        )
        check(
            listed.returncode == 0, "installed CLI list works on the activated daemon"
        )
        check(
            json.loads(listed.stdout).get("chats") == [],
            "activated daemon serves an empty cached chat list",
        )

        daemon_pid_sent = daemon_pid
        os.kill(daemon_pid_sent, signal.SIGTERM)
        deadline = time.monotonic() + 5.0
        while time.monotonic() < deadline:
            try:
                os.kill(daemon_pid_sent, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise AssertionError("activated daemon did not stop on SIGTERM")
        daemon_pid = None
        logs = log_path.read_text(encoding="utf-8", errors="replace")
        check("event=daemon.ready" in logs, "activated daemon logs daemon.ready")
        check("event=daemon.stopped" in logs, "activated daemon shuts down cleanly")
        check("level=error" not in logs, "activation run logs no errors")
    finally:
        if daemon_pid is not None:
            try:
                os.kill(daemon_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        if bus.poll() is None:
            bus.terminate()
            try:
                bus.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                bus.kill()
                bus.wait(timeout=3.0)
        log_handle.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--keep-work",
        action="store_true",
        help="Keep the temporary staging directory for inspection",
    )
    args = parser.parse_args(argv)
    with tempfile.TemporaryDirectory(prefix="kelpie-stage-") as temporary:
        work = Path(temporary)
        stage = build_stage(work)
        verify_tree(stage)
        verify_manifests(stage)
        verify_binaries(stage)
        verify_activation(stage, work)
        if args.keep_work:
            kept = Path("/tmp") / f"kelpie-stage-{os.getpid()}"
            if kept.exists():
                shutil.rmtree(kept)
            shutil.copytree(work, kept)
            print(f"[INFO] kept work tree at {kept}")
    print("staging install passed")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as error:
        print(f"[FAIL] {error}", file=sys.stderr)
        sys.exit(1)
