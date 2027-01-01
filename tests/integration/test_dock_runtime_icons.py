#!/usr/bin/env python3
"""Gate unchanged app catalogs without regressing runtime icon discovery.

Nested icon-only writes remain a no-reload control. A real catalog change must
publish, reload the theme and render new icon references; initial publication
must render icons that already exist in an established nested hierarchy.
"""
import argparse
import hashlib
import json
import sys
import time
from pathlib import Path
from types import SimpleNamespace

from PIL import Image

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from pearl_session import PrivateSession, fixture_source, wait_for
from t00 import Session as T00Session
from test_desktop import FIXTURE, keys
from test_preferences import apply, settled
from test_surfaces import IPC, capture, clean, ctl, eventually_status, status

COLOR = (5, 245, 31)
ALT_COLOR = (245, 80, 5)
FILE_COLOR = (20, 80, 245)
ICON = 'pearl-runtime-fixture'
ALT_ICON = 'pearl-runtime-alternate'
FILE_ICON = 'pearl-runtime-file'
PRIME_ICON = 'pearl-runtime-prime'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pearl', type=Path, required=True)
    parser.add_argument('--ctl', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/dock-runtime-icons/latest')
    args = parser.parse_args()
    for name in ('pearl', 'ctl', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    observations = {}
    report = {'status': 'running', 'checks': checks, 'observations': observations,
        'pearl_sha256': hashlib.sha256(args.pearl.read_bytes()).hexdigest(),
        'ctl_sha256': hashlib.sha256(args.ctl.read_bytes()).hexdigest()}
    try:
        with PrivateSession(args.output / 'session') as s:
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_SECURITY_LOG'] = str(s.output / 'security.jsonl')
            Path(s.env['PEARL_SECURITY_LOG']).write_text('')
            s.child('authority', ['python3', ROOT / 'tests/fixtures/session_security.py'], input_pipe=True).expect('event=ready')
            s.args = SimpleNamespace(aqueous_source=str(fixture_source()))
            T00Session.input_fixture(s)
            user = Path(s.env['XDG_DATA_HOME']) / 'applications'
            user.mkdir(parents=True, exist_ok=True)
            system = s.base / 'system-data'
            (system / 'applications').mkdir(parents=True)
            s.env['XDG_DATA_DIRS'] = str(system)
            # Expose installed icon themes, without exposing installed applications.
            (system / 'icons').symlink_to('/usr/share/icons', target_is_directory=True)
            s.env['PEARL_TEST_LAUNCH_LOG'] = str(s.output / 'launches.jsonl')
            Path(s.env['PEARL_TEST_LAUNCH_LOG']).write_text('')

            desktop = user / 'Runtime.desktop'

            def write_desktop(comment='', icon=ICON, command=None):
                command = command or (f'/usr/bin/python3 {FIXTURE} --id org.pearl.Runtime --mark runtime')
                desktop.write_text('[Desktop Entry]\nType=Application\nName=Runtime App\n'
                    f'Exec={command}\nIcon={icon}\nStartupWMClass=org.pearl.Runtime\n'
                    + (f'Comment={comment}\n' if comment else ''))

            # Pre-create and prime an existing nested hierarchy before Pearl starts.
            theme = Path(s.env['XDG_DATA_HOME']) / 'icons/hicolor/64x64/apps'
            theme.mkdir(parents=True)
            Image.new('RGB', (64, 64), COLOR).save(theme / (PRIME_ICON + '.png'))
            (user / 'Prime.desktop').write_text('[Desktop Entry]\nType=Application\nName=Runtime Prime\n'
                f'Exec=/usr/bin/true\nIcon={PRIME_ICON}\n')
            trigger = Path(s.env['XDG_CONFIG_HOME']) / 'runtime-icon-trigger'
            trigger.write_text('unchanged catalog\n')
            trigger.chmod(0o600)

            ipc = IPC(s)
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings', log_limit=50000)
            app.expect('event=control-ready')
            app.expect('event=app-index-ready')
            eventually_status(s, args.ctl, lambda v: len(v['outputs']) == 2 and v['apps']['ready'])
            first = status(s, args.ctl)['outputs'][0]
            oid = first['id']
            p = settled(s, args.ctl)['preferences']
            p['dock'].update(mode='always', icon_size=40)
            apply(s, args.ctl, p)
            publications = []
            observations['publications'] = publications

            def app_counters(value):
                return {key: value['apps'][key] for key in ('generation', 'icon_reloads', 'sync_requests')}

            def refresh(change):
                offset = len(app.lines)
                before = status(s, args.ctl)
                change()
                eventually_status(s, args.ctl, lambda v: v['apps']['generation'] > before['apps']['generation'])
                wait_for(lambda: any('event=app-index-ready' in line for line in app.lines[offset:]))
                after = eventually_status(s, args.ctl, lambda v: v['apps']['icon_reloads'] > before['apps']['icon_reloads']
                    and v['apps']['sync_requests'] > before['apps']['sync_requests'])
                publications.append({'before': app_counters(before), 'after': app_counters(after),
                    'ready_events': sum('event=app-index-ready' in line for line in app.lines[offset:])})
                return after

            def expect_unchanged(change):
                offset = len(app.lines)
                before = status(s, args.ctl)
                change()
                wait_for(lambda: any('event=app-index-unchanged' in line for line in app.lines[offset:]))
                # Let any incorrectly scheduled downstream work become observable.
                time.sleep(.1)
                after = status(s, args.ctl)
                assert app_counters(after) == app_counters(before), (app_counters(before), app_counters(after))
                ready_events = sum('event=app-index-ready' in line for line in app.lines[offset:])
                assert ready_events == 0, app.lines[offset:]
                return {'before': app_counters(before), 'after': app_counters(after), 'ready_events': ready_events,
                    'unchanged_events': sum('event=app-index-unchanged' in line for line in app.lines[offset:])}

            def pixel_count(name, color, output_id=None):
                output_id = output_id or oid
                out = next(o for o in status(s, args.ctl)['outputs'] if o['id'] == output_id)
                image = capture(s, name, out['connector'])
                r, b = out['dock']['rect'], out['bounds']
                crop = image.crop((r['x'] - b['x'], r['y'] - b['y'],
                    r['x'] - b['x'] + r['width'], r['y'] - b['y'] + r['height']))
                return sum(max(abs(px[i] - color[i]) for i in range(3)) < 12 for px in crop.get_flattened_data())

            def eventually_pixels(name, color, output_id=None):
                output_id = output_id or oid
                ctl(s, args.ctl, 'dock', 'show', '--output', output_id)
                def check():
                    count = pixel_count(name, color, output_id)
                    return count if count >= 1000 else False
                return wait_for(check, timeout=10)

            # Initial lookup renders the pre-existing icon and primes this hierarchy.
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Prime.desktop')
            settled(s, args.ctl)
            eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == oid)['dock']['groups'] == 1)
            assert eventually_pixels('prime-icon', COLOR) >= 1000
            checks['preexisting-nested-icon-primes-theme'] = True
            ctl(s, args.ctl, 'dock', 'unpin', '--output', oid, '--text', 'Prime.desktop')
            settled(s, args.ctl)
            eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == oid)['dock']['groups'] == 0)

            # The app appears mid-session, before its icon exists: placeholder.
            refresh(write_desktop)
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Runtime.desktop')
            settled(s, args.ctl)
            eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == oid)['dock']['groups'] == 1)
            ctl(s, args.ctl, 'dock', 'show', '--output', oid)
            missing = pixel_count('missing-icon', COLOR)
            assert missing < 1000, missing
            checks['missing-icon-uses-placeholder'] = True

            # Write only into the already-loaded nested directory. GTK's lazy
            # root checks do not discover it, and no catalog reload is permitted.
            Image.new('RGB', (64, 64), COLOR).save(theme / (ICON + '.png'))
            time.sleep(5.5)
            ctl(s, args.ctl, 'dock', 'show', '--output', oid)
            nested_missing = pixel_count('nested-icon-without-reload', COLOR)
            assert nested_missing < 1000, nested_missing
            observations['nested-icon-only'] = {'wait_seconds': 5.5, 'color_pixels': nested_missing}
            checks['nested-icon-only-write-remains-missing-without-catalog-change'] = True

            # A real metadata change publishes and explicitly reloads the theme.
            refresh(lambda: write_desktop('installed'))
            assert eventually_pixels('installed-icon', COLOR) >= 1000
            checks['runtime-installed-icon-resolves'] = True

            # Changing only the desktop-file icon reference is also behavioral.
            Image.new('RGB', (64, 64), ALT_COLOR).save(theme / (ALT_ICON + '.png'))
            refresh(lambda: write_desktop('installed', icon=ALT_ICON))
            assert eventually_pixels('alternate-icon', ALT_COLOR) >= 1000
            assert pixel_count('alternate-icon-old-color', COLOR) < 1000
            checks['desktop-icon-reference-change-publishes-and-renders'] = True

            # Absolute paths exercise GFileIcon identity rather than only themed
            # names, and must remain stable across the following no-op scans.
            file_icon = str(theme / (FILE_ICON + '.png'))
            Image.new('RGB', (64, 64), FILE_COLOR).save(file_icon)
            refresh(lambda: write_desktop('installed', icon=file_icon))
            assert eventually_pixels('file-icon', FILE_COLOR) >= 1000
            checks['file-icon-reference-change-publishes-and-renders'] = True

            # Capture a fresh log offset for every no-op ATTRIB event. Generation
            # alone is insufficient: reload and downstream sync counters must stay flat.
            burst = []
            for index in range(3):
                time.sleep(.85)  # GLib coalesces ATTRIB events on one child for ~800 ms.
                burst.append(expect_unchanged(lambda index=index: trigger.chmod(0o644 if index % 2 == 0 else 0o600)))
            observations['noop-attrib-burst'] = burst
            checks['noop-attrib-burst-skips-ready-reload-and-sync-request'] = True

            # Exec is intentionally outside the comparison because activation
            # re-reads DesktopAppInfo. No stale cached Exec may be launched.
            time.sleep(.85)
            exec_probe = s.base / 'exec_probe.py'
            exec_marker = s.output / 'exec-probe'
            exec_probe.write_text(f"from pathlib import Path\nPath({str(exec_marker)!r}).write_text('fresh')\n")
            observations['exec-only-edit'] = expect_unchanged(lambda: write_desktop('installed', icon=file_icon,
                command=f'/usr/bin/python3 {exec_probe}'))
            ctl(s, args.ctl, 'dock', 'show', '--output', oid)
            keys(s, 'space')
            wait_for(lambda: exec_marker.exists() and exec_marker.read_text() == 'fresh')
            checks['exec-only-edit-is-gated-but-activation-rereads-desktop'] = True

            # Fluxer regression: Electron installers generate a NoDisplay desktop
            # file whose ID is the window app_id. The dock must still match it and
            # show its icon instead of the placeholder executable.
            ctl(s, args.ctl, 'dock', 'unpin', '--output', oid, '--text', 'Runtime.desktop')
            settled(s, args.ctl)
            nodisplay = user / 'org.pearl.NoDisplayRuntime.desktop'
            refresh(lambda: nodisplay.write_text('[Desktop Entry]\nType=Application\nName=NoDisplay Runtime\n'
                f'Exec=/usr/bin/python3 {FIXTURE} --id org.pearl.NoDisplayRuntime --mark nodisplay\n'
                f'Icon={ICON}\nNoDisplay=true\n'))
            fixture = s.child('nodisplay-app', ['python3', FIXTURE, '--id', 'org.pearl.NoDisplayRuntime', '--mark', 'nodisplay'])
            fixture.expect('event=fixture-ready nodisplay')
            wo = wait_for(lambda: next((o for o in status(s, args.ctl)['outputs'] if o['dock']['groups'] == 1), None))
            assert eventually_pixels('nodisplay-icon', COLOR, wo['id']) >= 1000
            checks['nodisplay-window-identity-resolves-dock-icon'] = True
            fixture.stop()

            ctl(s, args.ctl, 'quit')
            clean(app)
            checks['clean-exit'] = True

            # Restart with the primed themed icon already present in its nested
            # directory. This is initial loading, not an icon-only refresh guarantee.
            restarted = s.child('pearl-restart', [args.pearl], G_DEBUG='fatal-warnings', log_limit=50000)
            restarted.expect('event=control-ready')
            restarted.expect('event=app-index-ready')
            restarted_status = eventually_status(s, args.ctl, lambda v: len(v['outputs']) == 2 and v['apps']['ready'])
            oid = restarted_status['outputs'][0]['id']
            settled(s, args.ctl)  # Finish restoring preferences before applying a pin.
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Prime.desktop')
            settled(s, args.ctl)
            eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == oid)['dock']['groups'] == 1)
            restart_pixels = eventually_pixels('restart-icon', COLOR)
            assert restart_pixels >= 1000
            observations['restart'] = {'color_pixels': restart_pixels}
            checks['restart-loads-preexisting-nested-icon'] = True
            ctl(s, args.ctl, 'quit')
            clean(restarted)
            checks['restart-clean-exit'] = True
            ipc.close()
        report['status'] = 'passed'
    except Exception as exc:
        report.update(status='failed', error=repr(exc))
        raise
    finally:
        (args.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
