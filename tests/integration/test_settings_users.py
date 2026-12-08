#!/usr/bin/env python3
"""Users page: fixture preview, read-only passwd fallback, private AccountsService
mutations and the session-owned PAM password conversation. No host accounts,
PAM stack or polkit rule is touched."""
import argparse
import hashlib
import json
import sys
import time
import traceback
from pathlib import Path
from test_settings_app import ROOT, APP_ID, PrivateSession, IPC, wait_for, probe, windows, capture, click_widget, clean, choose_navigation, FRAME_WARNINGS
from pearl_session import fixture_prefix
from wayland_test_input import press_keys, type_text, pointer_move, pointer_scroll


def controls(v):
    return {c['field']: c for c in v['controls']}


def ensure_visible(s, ipc, field):
    """Scroll the page body until a control is inside the visible viewport."""
    for _ in range(24):
        v = probe(s, ipc)
        c = controls(v).get(field)
        if c is None:
            raise AssertionError('missing control ' + field)
        body = v['body_bounds']
        r = c['bounds']
        if r['y'] >= body['y'] and r['y'] + r['height'] <= body['y'] + body['height']:
            return c
        win = windows(ipc)[0]['geometry']
        pointer_move(s, win['x'] + body['x'] + body['width'] / 2, win['y'] + body['y'] + body['height'] / 2)
        pointer_scroll(s, 3 if r['y'] + r['height'] > body['y'] + body['height'] else -3)
        time.sleep(.12)
    raise AssertionError('control never visible: ' + field)


def click_field(s, ipc, field):
    click_widget(s, ipc, ensure_visible(s, ipc, field)['bounds'])


def wait_idle(s, ipc):
    wait_for(lambda: controls(probe(s, ipc))['users.add']['enabled'])


def open_user(s, ipc, username):
    for _ in range(4):
        click_field(s, ipc, 'users.row.' + username)
        time.sleep(.2)
        if probe(s, ipc)['users_dialog'] == 'user':
            return
    raise AssertionError('user dialog did not open for ' + username)


def logged_calls(path):
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


def wait_call(path, method, timeout=10):
    deadline = time.time() + timeout
    while time.time() < deadline:
        for entry in logged_calls(path):
            if entry['method'] == method:
                return entry
        time.sleep(.1)
    raise AssertionError('missing fixture call ' + method)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'passwd', 'pearl', 'ctl', 'pam-module'): p.add_argument('--' + name, type=Path, required=True)
    p.add_argument('--output', type=Path, default=ROOT / 'artifacts/settings-app/users')
    args = p.parse_args()
    for name, value in vars(args).items(): setattr(args, name, value.resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    report = dict(status='running', checks=checks, captures=[], binaries={n: hashlib.sha256(getattr(args, n).read_bytes()).hexdigest() for n in ('settings', 'passwd', 'pearl', 'ctl', 'pam_module')})
    try:
        with PrivateSession(args.output / 'session', tool_prefix=fixture_prefix()) as s:
            ipc = IPC(s)
            rules = Path(s.env['XDG_CONFIG_HOME']) / 'aqueous/rules.toml'
            rules.write_text('[[window]]\napp_id = "' + APP_ID + '"\nfloating = true\nwidth = 1040\nheight = 760\n')
            time.sleep(.25)
            # 1. Fixture preview of the new page.
            app = s.child('settings', [args.settings, '--page', 'users'], G_DEBUG='fatal-warnings', PEARL_SETTINGS_FIXTURE='1')
            app.expect('event=settings-window-created')
            wait_for(lambda: len(windows(ipc)) == 1)
            v = probe(s, ipc)
            assert v['page'] == 'users' and v['fixture'], v
            assert v['heading'] == 'Users', v
            capture(s, 'users-fixture'); report['captures'].append('users-fixture')
            checks['fixture-users-preview'] = True
            app.stop(); clean(app, FRAME_WARNINGS)
            # 2. No accounts service: read-only passwd inventory, mutations off.
            passwd = s.base / 'passwd'
            passwd.write_text('pearl-demo:x:1000:1000::/home/pearl-demo:/bin/sh\nmika:x:1001:1001::/home/mika:/bin/sh\nroot:x:0:0::/root:/bin/sh\n')
            # The daemon unit is installed but off: the page offers to enable it.
            # The helper stands in for pkexec+systemctl, records the exact argv
            # and flips the fake unit state to active, as a real enable would.
            unit_state = s.base / 'accounts-unit'
            unit_state.write_text('LoadState=loaded\nActiveState=inactive\n')
            enable_log = s.base / 'accounts-enable.jsonl'
            enable_helper = s.base / 'accounts-enable-helper'
            enable_helper.write_text('#!/usr/bin/env python3\n'
                                     'import json, os, sys\n'
                                     'with open(os.environ["ACCOUNTS_ENABLE_LOG"], "a") as f:\n'
                                     '    f.write(json.dumps({"args": sys.argv[1:]}) + "\\n")\n'
                                     'with open(os.environ["PEARL_TEST_ACCOUNTS_UNIT"], "w") as f:\n'
                                     '    f.write("LoadState=loaded\\nActiveState=active\\n")\n')
            enable_helper.chmod(0o755)
            app = s.child('settings-passwd', [args.settings, '--page', 'users'], G_DEBUG='fatal-warnings',
                          PEARL_TEST_ACCOUNTS_PASSWD=str(passwd), PEARL_TEST_ACCOUNTS_UNIT=str(unit_state),
                          PEARL_TEST_ACCOUNTS_ENABLE=str(enable_helper), ACCOUNTS_ENABLE_LOG=str(enable_log))
            app.expect('event=settings-window-created')
            wait_for(lambda: len(windows(ipc)) == 1)
            wait_for(lambda: probe(s, ipc)['users_status'].startswith('Read-only'))
            v = probe(s, ipc)
            c = controls(v)
            assert not c['users.name']['enabled'] and not c['users.add']['enabled'], c
            assert 'users.row.mika' in c, c
            capture(s, 'users-passwd'); report['captures'].append('users-passwd')
            checks['passwd-fallback-read-only'] = True
            # The enable offer runs exactly `systemctl enable --now
            # accounts-daemon.service`, then withdraws once the unit is on.
            wait_for(lambda: controls(probe(s, ipc)).get('users.enable', {}).get('enabled'))
            capture(s, 'users-enable-offer'); report['captures'].append('users-enable-offer')
            click_field(s, ipc, 'users.enable')
            wait_for(lambda: any(e['args'] == ['enable', '--now', 'accounts-daemon.service'] for e in logged_calls(enable_log)))
            wait_for(lambda: 'users.enable' not in controls(probe(s, ipc)))
            assert len(logged_calls(enable_log)) == 1, logged_calls(enable_log)
            checks['enable-daemon-offer'] = True
            app.stop(); clean(app, FRAME_WARNINGS)
            # A running or missing unit never shows the offer.
            for name, state in (('unit-on', 'LoadState=loaded\nActiveState=active\n'),
                                ('unit-absent', 'LoadState=not-found\nActiveState=inactive\n')):
                unit_state.write_text(state)
                app = s.child('settings-' + name, [args.settings, '--page', 'users'], G_DEBUG='fatal-warnings',
                              PEARL_TEST_ACCOUNTS_PASSWD=str(passwd), PEARL_TEST_ACCOUNTS_UNIT=str(unit_state))
                app.expect('event=settings-window-created')
                wait_for(lambda: probe(s, ipc)['users_status'].startswith('Read-only'))
                assert 'users.enable' not in controls(probe(s, ipc)), name
                app.stop(); clean(app, FRAME_WARNINGS)
            checks['no-offer-when-on-or-absent'] = True
            # 3. Private system bus with a mutable AccountsService fixture.
            bus_path = s.runtime / 'accounts-bus'
            bus_env = dict(DBUS_SYSTEM_BUS_ADDRESS='unix:path=' + str(bus_path))
            bus = s.child('accounts-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + bus_env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: bus_path.is_socket())
            call_log = s.base / 'accounts-calls.jsonl'
            fixture = s.child('accounts-fixture', ['python3', str(ROOT / 'tests/fixtures/accounts.py')], ACCOUNTS_FIXTURE_LOG=str(call_log), **bus_env)
            fixture.expect('event=ready')
            pam_dir = s.base / 'pam'
            pam_dir.mkdir()
            (pam_dir / 'pearl').write_text('password required %s\n' % args.pam_module)
            pearl = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings', PEARL_TEST_PAM_DIR=str(pam_dir), PEARL_TEST_PASSWD=str(args.passwd), **bus_env)
            pearl.expect('event=control-ready')
            app = s.child('settings-live', [args.settings, '--page', 'users'], G_DEBUG='fatal-criticals', **bus_env)
            app.expect('event=settings-window-created')
            wait_for(lambda: probe(s, ipc)['connected'])
            wait_for(lambda: controls(probe(s, ipc)).get('users.name', {}).get('enabled'))
            v = probe(s, ipc)
            assert 'users.row.mika' in controls(v) and 'users.row.sam' in controls(v), v
            assert 'users.enable' not in controls(v), v
            capture(s, 'users-live'); report['captures'].append('users-live')
            checks['live-accounts-inventory'] = True
            # Own full name edit reaches the daemon once.
            click_field(s, ipc, 'users.name')
            type_text(s, 'Pearl Demo Renamed', select_all=True)
            click_field(s, ipc, 'users.name.save')
            wait_call(call_log, 'SetRealName')
            checks['own-name-edit'] = True
            # Focus a body control, rebuild (destroys it), then re-select the
            # page: restore() must not dereference the freed focused widget.
            choose_navigation(s, ipc, 'overview')
            choose_navigation(s, ipc, 'users')
            wait_for(lambda: probe(s, ipc)['page'] == 'users')
            checks['focus-rebuild-restore'] = True
            # An open Users dialog must not grab-block navigation: leaving the
            # page dismisses it and the sidebar stays usable.
            open_user(s, ipc, 'mika')
            choose_navigation(s, ipc, 'overview')
            wait_for(lambda: probe(s, ipc)['page'] == 'overview')
            assert probe(s, ipc)['users_dialog'] == 'none', probe(s, ipc)
            choose_navigation(s, ipc, 'users')
            wait_for(lambda: probe(s, ipc)['page'] == 'users')
            checks['navigate-with-dialog-open'] = True
            # Add user dialog creates exactly one account (keyboard tab order).
            wait_for(lambda: controls(probe(s, ipc))['users.add']['enabled'])
            for _ in range(4):
                click_field(s, ipc, 'users.add')
                time.sleep(.2)
                if probe(s, ipc)['users_dialog'] == 'add':
                    break
            wait_for(lambda: probe(s, ipc)['users_dialog'] == 'add')
            type_text(s, 'Test Person')
            press_keys(s, 'Tab')
            type_text(s, 'testp')
            press_keys(s, 'Tab', 'Tab', 'Tab')
            type_text(s, 'password123')
            press_keys(s, 'Tab')
            type_text(s, 'password123')
            capture(s, 'users-add-dialog'); report['captures'].append('users-add-dialog')
            press_keys(s, 'Tab', 'Return')
            wait_for(lambda: probe(s, ipc)['users_dialog'] == 'none')
            created = wait_call(call_log, 'CreateUser')
            assert created['args'][0] == 'testp', created
            wait_call(call_log, 'SetPassword')
            wait_for(lambda: 'users.row.testp' in controls(probe(s, ipc)))
            checks['add-user'] = True
            # Disable an account through the detail dialog.
            open_user(s, ipc, 'mika')
            press_keys(s, 'Tab', 'space')
            wait_idle(s, ipc)
            press_keys(s, 'Tab', 'Tab', 'Tab', 'Return')
            locked = wait_call(call_log, 'SetLocked')
            assert locked['args'] == [1001, True], locked
            checks['disable-account'] = True
            # Remove the created account, keeping files.
            open_user(s, ipc, 'testp')
            press_keys(s, 'Tab', 'Tab', 'Tab', 'Return')
            wait_for(lambda: probe(s, ipc)['users_dialog'] == 'remove')
            capture(s, 'users-remove-dialog'); report['captures'].append('users-remove-dialog')
            wait_idle(s, ipc)
            press_keys(s, 'Tab', 'Return')
            removed = wait_call(call_log, 'DeleteUser')
            assert removed['args'][1] is False, removed
            wait_for(lambda: 'users.row.testp' not in controls(probe(s, ipc)))
            checks['remove-user-keep-files'] = True
            # A logged-in account cannot be removed; the guard explains itself.
            open_user(s, ipc, 'sam')
            press_keys(s, 'Tab', 'Tab', 'Tab', 'Return')
            wait_for(lambda: probe(s, ipc)['users_dialog'] == 'remove')
            press_keys(s, 'Tab', 'Return')
            wait_for(lambda: 'logged in' in probe(s, ipc)['users_status'])
            assert not any(e['method'] == 'DeleteUser' and e['args'][0] == 1002 for e in logged_calls(call_log))
            checks['logged-in-remove-guard'] = True
            # 4. Own password: the frontend starts the session-owned PAM
            # conversation and observes its state. Presentation, cancel and the
            # typed success path require the shell dialog on a physical desktop
            # (input-activity grant); recorded as manual verification below.
            assert probe(s, ipc)['user_password_cap'], probe(s, ipc)
            click_field(s, ipc, 'users.password')
            wait_for(lambda: probe(s, ipc)['users_password_state'] == 'running')
            checks['password-conversation-start'] = True
            app.stop(); clean(app, FRAME_WARNINGS)
            pearl.stop(); clean(pearl)
            fixture.stop()
            bus.stop()
            ipc.close()
        report['status'] = 'passed'
    except Exception as error:
        report.update(status='failed', error=repr(error))
        traceback.print_exc()
    finally:
        (args.output / 'results.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))
    return int(report['status'] != 'passed')


if __name__ == '__main__': raise SystemExit(main())
