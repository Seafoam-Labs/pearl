#!/usr/bin/env python3
"""Emoji picker acceptance on private Wayland, D-Bus, clipboard and PAM."""
import argparse
import hashlib
import sys
import time
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from pearl_session import PrivateSession, wait_for, fixture_source
from t00 import Session as T00Session
from test_surfaces import IPC, ctl, status, capture, click


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for arg in ('pearl', 'ctl', 'locker', 'pam-module'):
        parser.add_argument('--' + arg, type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/emoji-picker/latest')
    args = parser.parse_args()
    for key, value in vars(args).items():
        setattr(args, key, value.resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    report = {'status': 'running', 'checks': {}, 'binaries': {
        key: hashlib.sha256(getattr(args, key).read_bytes()).hexdigest()
        for key in ('pearl', 'ctl', 'locker', 'pam_module')}}
    checks = report['checks']
    try:
        with PrivateSession(args.output / 'session') as s:
            s.env['GTK_A11Y'] = 'test'
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_SECURITY_LOG'] = str(s.output / 'security.jsonl')
            Path(s.env['PEARL_SECURITY_LOG']).write_text('')
            s.env['PEARL_TEST_LOCKER'] = str(args.locker)
            pam = s.base / 'pam'
            pam.mkdir()
            (pam / 'pearl').write_text(f'auth required {args.pam_module}\naccount required {args.pam_module}\n')
            s.env['PEARL_TEST_PAM_DIR'] = str(pam)
            s.args = SimpleNamespace(aqueous_source=str(fixture_source()))
            T00Session.input_fixture(s)
            authority = s.child('authority', ['python3', ROOT / 'tests/fixtures/session_security.py'], input_pipe=True)
            authority.expect('event=ready')
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings')
            app.expect('event=control-ready')
            app.expect('event=preferences-applied')
            ipc = IPC(s)
            output = status(s, args.ctl)['outputs'][0]
            oid, connector = output['id'], output['connector']

            def clip():
                return ctl(s, args.ctl, 'clipboard', 'status')['result']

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

            def pane():
                return status(s, args.ctl)['popup']

            def panel():
                return ctl(s, args.ctl, 'aqueous', 'status', '--text', 'test-emoji')['result']

            def control():
                return next(x for x in status(s, args.ctl)['outputs'] if x['id'] == oid)

            def press(*keys):
                s.run(['wtype', '-s', '120', *[arg for key in keys for arg in ('-k', key)], '-s', '120'])

            def point(rect):
                o = control()
                click(s, o['usable']['x'] + rect['x'] + rect['width'] / 2,
                      o['usable']['y'] + rect['y'] + rect['height'] / 2, ipc.outputs())

            def pasted(expected):
                r = s.run(['wl-paste', '--no-newline'], check=False)
                assert r.returncode == 0 and r.stdout == expected, (r.stdout, r.stderr, clip())

            def category(name):
                return next(c for c in panel()['categories'] if c['selection'] == name)

            until(clip, lambda v: v['available'] and not v['locked'])

            # Open the centered, categorized picker.
            assert pane() is None
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            pop = until(pane, lambda v: v and v['pane'] == 'emoji')
            r = pop['rect']
            assert (r['width'], r['height']) == (520, 560), r
            o = control()
            for axis, extent in (('x', 'width'), ('y', 'height')):
                assert abs(r[axis] + o['bounds'][axis] - (o['usable'][axis] + (o['usable'][extent] - r[extent]) // 2)) <= 1, (r, o)
            view = until(panel, lambda v: v['count'] > 0)
            assert view['selection'] == 'Smileys & Emotion' and not view['hint_visible'], view
            assert any(e['name'] == 'grinning face' for e in view['entries']), view
            capture(s, 'emoji-default', connector)
            checks['emoji-toggle-opens-centered-categorized-picker'] = True

            # Search filters across the table; Enter copies the first match and closes.
            s.run(['wtype', '--', 'grin'])
            view = until(panel, lambda v: v['query'] == 'grin' and v['count'] > 0)
            assert view['entries'][0]['name'] == 'grinning face', view
            grin = view['entries'][0]['sequence']
            press('Return')
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            pasted(grin)
            checks['emoji-search-enter-copies-and-closes'] = True

            # The copied emoji is persisted to private state for the next session.
            state_file = Path(s.env['XDG_STATE_HOME']) / 'pearl' / 'emoji-recents.ini'
            assert state_file.is_file() and grin in state_file.read_text(), state_file
            checks['emoji-recents-persist-to-private-state'] = True

            # Search spans categories: a flag is found from the default smiley view.
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(panel, lambda v: v['count'] > 0)
            s.run(['wtype', '--', 'united states'])
            view = until(panel, lambda v: v['query'] == 'united states' and v['count'] > 0)
            assert view['entries'][0]['name'] == 'flag: United States', view
            press('Escape')
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            checks['emoji-search-spans-categories'] = True

            # Reopen and switch to Recent by pointer: the copied emoji leads.
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(panel, lambda v: v['count'] > 0)
            point(until(lambda: category('recent'), lambda c: c['rect'])['rect'])
            view = until(panel, lambda v: v['selection'] == 'recent' and v['count'] > 0)
            assert view['entries'][0]['sequence'] == grin, view
            checks['emoji-recent-category-promotes-copied-emoji'] = True

            # Browse another category by pointer.
            point(until(lambda: category('Flags'), lambda c: c['rect'])['rect'])
            view = until(panel, lambda v: v['selection'] == 'Flags' and v['count'] > 0)
            capture(s, 'emoji-flags', connector)
            checks['emoji-category-browsing-by-pointer'] = True

            # A pointer click on an emoji button publishes that exact sequence.
            point(until(lambda: category('Smileys & Emotion'), lambda c: c['rect'])['rect'])
            view = until(panel, lambda v: v['selection'] == 'Smileys & Emotion' and v['count'] > 1)
            target = view['entries'][1]
            point(until(lambda: next((e for e in panel()['entries'] if e['name'] == target['name']), None), lambda e: e and e['rect'])['rect'])
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            pasted(target['sequence'])
            checks['emoji-pointer-click-copies-exact-sequence'] = True

            # A preferred skin tone substitutes variants while browsing.
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(panel, lambda v: v['count'] > 0)
            point(until(lambda: category('People & Body'), lambda c: c['rect'])['rect'])
            until(panel, lambda v: v['selection'] == 'People & Body' and v['count'] > 0)

            def tone(t):
                return next(x for x in panel()['tones'] if x['tone'] == t)

            point(until(lambda: tone(3), lambda x: x['rect'])['rect'])
            view = until(panel, lambda v: v['tone'] == 3 and v['count'] > 0)
            assert view['entries'][0]['sequence'] == '\U0001F44B\U0001F3FD', view
            capture(s, 'emoji-tone', connector)
            point(until(lambda: tone(0), lambda x: x['rect'])['rect'])
            view = until(panel, lambda v: v['tone'] == 0 and v['count'] > 0)
            assert view['entries'][0]['sequence'] == '\U0001F44B', view
            press('Escape')
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            checks['emoji-skin-tone-selector-substitutes-variants'] = True

            # A filter that matches nothing keeps state and says so; Escape dismisses.
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(panel, lambda v: v['count'] > 0)
            s.run(['wtype', '--', 'zzzznotanemoji'])
            view = until(panel, lambda v: v['query'] == 'zzzznotanemoji' and v['count'] == 0)
            assert view['hint_visible'], view
            press('Escape')
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            checks['emoji-empty-search-hint-and-escape'] = True

            # Toggling replaces another pane and a second toggle closes.
            ctl(s, args.ctl, 'launcher', 'show', '--output', oid)
            until(pane, lambda v: v and v['pane'] == 'launcher')
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(pane, lambda v: v and v['pane'] == 'emoji')
            ctl(s, args.ctl, 'emoji', 'toggle', '--output', oid)
            until(lambda: status(s, args.ctl), lambda v: v['popup'] is None)
            checks['emoji-toggle-arbitration'] = True

            report['status'] = 'passed'
    except BaseException as exc:
        report['status'] = 'failed'
        report['error'] = repr(exc)
        raise
    finally:
        (args.output / 'report.json').write_text(__import__('json').dumps(report, indent=2))
        print(__import__('json').dumps(report['checks'], indent=2))


if __name__ == '__main__':
    main()