#!/usr/bin/env python3
"""Launcher dock-pin acceptance: pin/unpin from search results without launching."""
import argparse
import hashlib
import json
import sys
import time
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from pearl_session import PrivateSession, wait_for
from pearl_session import fixture_source
from t00 import Session as T00Session
from test_surfaces import IPC, ctl, status, eventually_status, capture, clean
from test_desktop import desktop, keys, entries
from test_preferences import settled, apply
from wayland_test_input import pointer_move, pointer_click


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pearl', type=Path, required=True)
    parser.add_argument('--ctl', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/launcher-pin/latest')
    args = parser.parse_args()
    for name in ('pearl', 'ctl', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    report = {'status': 'running', 'checks': {}, 'pearl_sha256': hashlib.sha256(args.pearl.read_bytes()).hexdigest()}
    checks = report['checks']
    try:
        with PrivateSession(args.output / 'session') as s:
            s.env['GTK_A11Y'] = 'test'
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_SECURITY_LOG'] = str(s.output / 'security.jsonl')
            Path(s.env['PEARL_SECURITY_LOG']).write_text('')
            s.child('authority', ['python3', ROOT / 'tests/fixtures/session_security.py']).expect('event=ready')
            s.args = SimpleNamespace(aqueous_source=str(fixture_source()))
            T00Session.input_fixture(s)
            system_data = s.base / 'system-data'
            (system_data / 'applications').mkdir(parents=True)
            s.env['XDG_DATA_DIRS'] = str(system_data)
            s.env['PEARL_TEST_LAUNCH_LOG'] = str(s.output / 'launches.jsonl')
            Path(s.env['PEARL_TEST_LAUNCH_LOG']).write_text('')
            desktop(s, 'PinTarget', 'Pin Target')
            fillers = [f'Filler{i:02d}.desktop' for i in range(16)]
            for i in range(16):
                desktop(s, f'Filler{i:02d}', f'Filler {i:02d}', command='/usr/bin/true')
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings')
            app.expect('event=control-ready')
            app.expect('event=app-index-ready')
            app.expect('event=preferences-applied')
            ipc = IPC(s)
            first = status(s, args.ctl)['outputs'][0]
            prefs = settled(s, args.ctl)['preferences']
            prefs['dock']['mode'] = 'always'
            apply(s, args.ctl, prefs)

            def until(fn, pred, timeout=12):
                last = None
                def check():
                    nonlocal last
                    last = fn()
                    return last if pred(last) else False
                try:
                    return wait_for(check, timeout)
                except TimeoutError as exc:
                    raise AssertionError(('condition timed out', last)) from exc

            def probe():
                return ctl(s, args.ctl, 'aqueous', 'status', '--text', 'test-launcher-report')['result']

            def show():
                ctl(s, args.ctl, 'launcher', 'show', '--output', first['id'])
                return until(probe, lambda v: v['fresh'] and not v['pending'])

            def type_query(text):
                s.run(['wtype', '-M', 'ctrl', '-k', 'a', '-m', 'ctrl', '-k', 'BackSpace', '--', text])
                return until(probe, lambda v: v['query'] == text and v['fresh'] and not v['pending'])

            def allocated():
                return until(probe, lambda v: v['rows'] and v['rows'][0]['height'] > 0)

            def popup_origin():
                # Report coordinates are relative to the popup window, which
                # spans the usable area below the bar.
                return ipc.outputs()[first['id']]['usable_bounds']

            def right_click_row(v, i=0):
                rect = popup_origin()
                row = v['rows'][i]
                pointer_move(s, rect['x'] + row['x'] + row['width'] / 2, rect['y'] + row['y'] + row['height'] / 2)
                time.sleep(.1)
                pointer_click(s, 0x111)
                time.sleep(.15)

            def menu_open(pin):
                return until(probe, lambda v: v['menu'] and v['menu']['mapped'] and v['menu']['pin'] == pin and v['menu']['width'] > 0)

            def click_menu(v):
                rect = popup_origin()
                menu = v['menu']
                pointer_move(s, rect['x'] + menu['x'] + menu['width'] / 2, rect['y'] + menu['y'] + menu['height'] / 2)
                time.sleep(.1)
                pointer_click(s)
                time.sleep(.15)

            def wait_pins(expected):
                # Wrap in a dict: an empty pin list is falsy and would never
                # satisfy wait_for's truthiness check.
                return until(lambda: {'pins': settled(s, args.ctl)['preferences']['pinned_apps']}, lambda v: v['pins'] == expected)['pins']

            def dock_groups(count):
                return eventually_status(s, args.ctl, lambda v: next(o for o in v['outputs'] if o['id'] == first['id'])['dock']['groups'] == count)

            def no_launch():
                assert entries(s) == [], entries(s)
                assert not [w for w in ipc.state() if w['kind'] == 'window'], ipc.state()

            show()
            v = type_query('Pin Target')
            assert v['rows'][0]['kind'] == 'app', v
            v = allocated()
            right_click_row(v)
            v = menu_open(True)
            assert v['menu']['id'] == 'PinTarget.desktop', v
            capture(s, 'pin-menu', first['connector'])
            click_menu(v)
            wait_pins(['PinTarget.desktop'])
            no_launch()
            assert status(s, args.ctl)['popup'] is not None
            assert 'Pinned to dock' in probe()['message'], probe()
            dock_groups(1)
            checks['right-click-app-row-pins-without-launching'] = True

            v = type_query('Pin Target')
            right_click_row(allocated())
            v = menu_open(False)
            click_menu(v)
            wait_pins([])
            no_launch()
            assert 'Unpinned from dock' in probe()['message'], probe()
            dock_groups(0)
            checks['second-right-click-offers-unpin-and-removes-the-pin'] = True

            v = type_query('=1+1')
            assert v['rows'][0]['kind'] == 'calculator', v
            right_click_row(allocated())
            time.sleep(.2)
            assert probe()['menu'] is None, probe()
            assert status(s, args.ctl)['popup'] is not None
            checks['non-app-results-have-no-pin-menu'] = True

            type_query('Pin Target')
            allocated()
            keys(s, 'Menu')
            v = menu_open(True)
            keys(s, 'Return')
            wait_pins(['PinTarget.desktop'])
            no_launch()
            keys(s, 'Menu')
            menu_open(False)
            keys(s, 'Escape')
            until(probe, lambda v: not v['menu'] or not v['menu']['mapped'])
            s.run(['wtype', '-M', 'shift', '-k', 'F10', '-m', 'shift'])
            menu_open(False)
            keys(s, 'Return')
            wait_pins([])
            no_launch()
            checks['menu-key-and-shift-f10-pin-from-the-keyboard'] = True

            p = settled(s, args.ctl)['preferences']
            p['pinned_apps'] = fillers
            apply(s, args.ctl, p)
            type_query('Pin Target')
            right_click_row(allocated())
            v = menu_open(True)
            click_menu(v)
            until(probe, lambda v: 'dock is full' in v['message'])
            wait_pins(fillers)
            no_launch()
            checks['full-dock-keeps-pins-and-explains-the-limit'] = True

            ctl(s, args.ctl, 'quit')
            clean(app)
        report['status'] = 'passed'
    finally:
        (args.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
