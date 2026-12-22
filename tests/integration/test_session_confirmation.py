#!/usr/bin/env python3
"""Verify inline session and power confirmation with real compact-menu input."""
import argparse
import hashlib
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from pearl_session import PrivateSession, wait_for
from test_surfaces import ctl, status, capture
from settings_navigation import report

FIX = ROOT / 'tests/fixtures/services'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pearl', type=Path, required=True)
    parser.add_argument('--ctl', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/session-confirmation')
    args = parser.parse_args()
    args.pearl, args.ctl, args.output = args.pearl.resolve(), args.ctl.resolve(), args.output.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    evidence = {}
    result = dict(status='running', checks=checks, pearl_sha256=hashlib.sha256(args.pearl.read_bytes()).hexdigest(), ctl_sha256=hashlib.sha256(args.ctl.read_bytes()).hexdigest())
    try:
        with PrivateSession(args.output / 'session') as s:
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_TEST_POWER_LOG'] = str(s.output / 'power-actions.jsonl')
            Path(s.env['PEARL_TEST_POWER_LOG']).write_text('')
            s.env['PEARL_TEST_BACKLIGHT'] = str(s.base / 'backlight')
            backlight = Path(s.env['PEARL_TEST_BACKLIGHT']) / 'test_panel'
            backlight.mkdir(parents=True)
            (backlight / 'max_brightness').write_text('1000\n')
            (backlight / 'brightness').write_text('420\n')
            power = s.child('power', ['python3', FIX / 'power.py'], input_pipe=True)
            power.expect('event=ready')
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-criticals')
            app.expect('event=control-ready')
            output = wait_for(lambda: (lambda value: value['outputs'][0] if value['outputs'] else None)(status(s, args.ctl)))
            ctl(s, args.ctl, 'control-center', 'show', '--output', output['id'])

            def current_report():
                try:
                    return report(s, args.ctl)
                except Exception:
                    return None

            def wait_report(predicate):
                return wait_for(lambda: (value if (value := current_report()) and predicate(value) else False))

            def press(key):
                s.run(['wtype', '-s', '100', '-k', key, '-s', '300'])

            def focus_button(label):
                for _ in range(80):
                    value = current_report()
                    if value and value['button'] == label:
                        return
                    s.run(['wtype', '-s', '50', '-k', 'Tab', '-s', '50'])
                raise AssertionError('Missing session action: ' + label)

            def lifecycle():
                return ctl(s, args.ctl, 'lifecycle', 'status')['result']

            def power_records():
                return [json.loads(line) for line in Path(s.env['PEARL_TEST_POWER_LOG']).read_text().splitlines()]

            def open_session_menu():
                value = current_report()
                if not value or 'Log out…' not in value['labels']:
                    focus_button('Session and power')
                    press('space')
                wait_report(lambda value: 'Log out…' in value['labels'])

            open_session_menu()
            focus_button('Log out…')
            press('space')
            wait_for(lambda: lifecycle()['pending'] == 'logout')
            logout = wait_report(lambda value: 'Confirm log out' in value['labels'])
            assert logout['button'] == 'Confirm log out', logout
            assert 'Confirm' not in logout['labels'], logout
            assert 'Cancel' in logout['labels'], logout
            evidence['logout-confirm'] = logout
            capture(s, 'logout-confirm', output['connector'])
            checks['logout-confirms-in-its-own-button'] = True

            focus_button('Cancel')
            press('space')
            wait_for(lambda: lifecycle()['pending'] is None)
            wait_report(lambda value: 'Confirm log out' not in value['labels'])
            checks['shared-cancel-clears-logout'] = True

            focus_button('Power off…')
            press('space')
            power_off = wait_report(lambda value: 'Confirm power off' in value['labels'])
            assert power_off['button'] == 'Confirm power off', power_off
            evidence['power-confirm'] = power_off
            capture(s, 'power-confirm', output['connector'])
            focus_button('Cancel')
            press('space')
            wait_report(lambda value: 'Confirm power off' not in value['labels'])
            checks['power-and-logout-use-the-same-inline-flow'] = True

            focus_button('Power off…')
            press('space')
            wait_report(lambda value: 'Confirm power off' in value['labels'])
            assert not any(record['kind'] == 'PowerOff' for record in power_records()), power_records()
            press('space')
            wait_for(lambda: any(record['kind'] == 'PowerOff' and record.get('accepted') for record in power_records()))
            wait_report(lambda value: 'Power off…' in value['labels'])
            checks['power-second-click-confirms'] = True

            focus_button('Log out…')
            press('space')
            wait_for(lambda: lifecycle()['pending'] == 'logout')
            wait_report(lambda value: 'Confirm log out' in value['labels'])
            press('Escape')
            wait_for(lambda: lifecycle()['pending'] is None)
            open_session_menu()
            assert 'Confirm log out' not in current_report()['labels']
            checks['dismissing-menu-cancels-logout'] = True

            open_session_menu()
            focus_button('Log out…')
            press('space')
            wait_for(lambda: lifecycle()['pending'] == 'logout')
            wait_report(lambda value: 'Confirm log out' in value['labels'])
            press('space')
            assert app.wait(timeout=20) == 0, app.lines[-30:]
            assert any('reason=aqueous-logout' in line for line in app.lines), app.lines[-30:]
            checks['second-click-confirms-logout'] = True
            (args.output / 'evidence.json').write_text(json.dumps(evidence, indent=2) + '\n')
        result['status'] = 'passed'
    except BaseException as error:
        result['status'] = 'failed'
        result['error'] = repr(error)
        raise
    finally:
        (args.output / 'results.json').write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    main()
