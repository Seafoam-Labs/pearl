#!/usr/bin/env python3
"""Dock icons for apps installed mid-session resolve after the catalog refresh.

GTK4 scans icon directories once at init; an app that writes its icon later
(Telegram's first launch) must not stay stuck on the placeholder executable.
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
from pearl_session import PrivateSession, wait_for
from pearl_session import fixture_source
from t00 import Session as T00Session
from test_surfaces import IPC, ctl, status, eventually_status, capture, clean
from test_desktop import FIXTURE
from test_preferences import settled, apply

COLOR = (5, 245, 31)
ICON = 'pearl-runtime-fixture'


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
    report = dict(status='running', checks=checks, pearl_sha256=hashlib.sha256(args.pearl.read_bytes()).hexdigest(), ctl_sha256=hashlib.sha256(args.ctl.read_bytes()).hexdigest())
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
            ipc = IPC(s)
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings')
            app.expect('event=control-ready')
            app.expect('event=app-index-ready')
            eventually_status(s, args.ctl, lambda v: len(v['outputs']) == 2 and v['apps']['ready'])
            first = status(s, args.ctl)['outputs'][0]
            oid = first['id']
            p = settled(s, args.ctl)['preferences']
            p['dock'].update(mode='always', icon_size=40)
            apply(s, args.ctl, p)

            desktop = user / 'Runtime.desktop'

            def write_desktop(comment=''):
                desktop.write_text('[Desktop Entry]\nType=Application\nName=Runtime App\n'
                    f'Exec=/usr/bin/python3 {FIXTURE} --id org.pearl.Runtime --mark runtime\n'
                    f'Icon={ICON}\nStartupWMClass=org.pearl.Runtime\n'
                    + (f'Comment={comment}\n' if comment else ''))

            def refresh(change):
                generation = status(s, args.ctl)['apps']['generation']
                change()
                eventually_status(s, args.ctl, lambda v: v['apps']['generation'] > generation)

            def green_pixels(name, output_id=None):
                output_id = output_id or oid
                ctl(s, args.ctl, 'dock', 'show', '--output', output_id)
                time.sleep(.3)
                out = next(o for o in status(s, args.ctl)['outputs'] if o['id'] == output_id)
                image = capture(s, name, out['connector'])
                r, b = out['dock']['rect'], out['bounds']
                crop = image.crop((r['x'] - b['x'], r['y'] - b['y'], r['x'] - b['x'] + r['width'], r['y'] - b['y'] + r['height']))
                return sum(max(abs(px[i] - COLOR[i]) for i in range(3)) < 12 for px in crop.get_flattened_data())

            # The app appears mid-session, before its icon exists: placeholder.
            refresh(write_desktop)
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Runtime.desktop')
            settled(s, args.ctl)
            eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == oid)['dock']['groups'] == 1)
            missing = green_pixels('missing-icon')
            assert missing < 1000, missing
            checks['missing-icon-uses-placeholder'] = True

            # The installer writes the icon, then the desktop file changes again.
            theme = Path(s.env['XDG_DATA_HOME']) / 'icons/hicolor/64x64/apps'
            theme.mkdir(parents=True)
            Image.new('RGB', (64, 64), COLOR).save(theme / (ICON + '.png'))
            refresh(lambda: write_desktop('installed'))
            installed = green_pixels('installed-icon')
            assert installed >= 1000, installed
            checks['runtime-installed-icon-resolves'] = True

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
            nodisplay_pixels = green_pixels('nodisplay-icon', wo['id'])
            assert nodisplay_pixels >= 1000, nodisplay_pixels
            checks['nodisplay-window-identity-resolves-dock-icon'] = True
            fixture.stop()

            ctl(s, args.ctl, 'quit')
            clean(app)
            checks['clean-exit'] = True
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