#!/usr/bin/env python3
"""Issue #245: the dock bounces a cold-launched app icon until its window arrives.

Clicking an idle pinned slot must animate the icon while the application is
opening and settle when its window maps. Reduced motion must keep every frame
identical, clicking a running slot must never launch or animate, and an app
that never maps a window must stop bouncing once the grace window passes.
"""
import argparse
import hashlib
import json
import sys
import time
from pathlib import Path
from types import SimpleNamespace
from PIL import ImageChops
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from pearl_session import PrivateSession, wait_for
from pearl_session import fixture_source
from t00 import Session as T00Session
from test_surfaces import IPC, ctl, status, eventually_status, capture, click, clean
from test_desktop import desktop, entries, FIXTURE
from test_preferences import settled, apply

SLOW = 2.5  # seconds the slow fixtures stay un-mapped; the bounce must cover it
TIMEOUT_GRACE = 16.5  # past the 15s dock grace window, plus scheduling margin


def series(s, connector, crop_box, count, gap, tag):
    """Frames of the dock region, `gap` seconds apart, cropped to the dock rect."""
    shots = []
    for i in range(count):
        img = capture(s, 'launch-' + tag + '-' + str(i), connector)
        shots.append(img.crop(crop_box))
        if i + 1 < count:
            time.sleep(gap)
    return shots


def changed(a, b):
    return ImageChops.difference(a, b).getbbox() is not None


def moving(shots):
    return sum(1 for x, y in zip(shots, shots[1:]) if changed(x, y))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--pearl', type=Path, required=True)
    parser.add_argument('--ctl', type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/dock-launch-animation/latest')
    args = parser.parse_args()
    args.pearl = args.pearl.resolve(); args.ctl = args.ctl.resolve(); args.output = args.output.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}; report = dict(status='running', checks=checks, pearl_sha256=hashlib.sha256(args.pearl.read_bytes()).hexdigest(), ctl_sha256=hashlib.sha256(args.ctl.read_bytes()).hexdigest())
    try:
        with PrivateSession(args.output / 'session') as s:
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_SECURITY_LOG'] = str(s.output / 'security.jsonl'); Path(s.env['PEARL_SECURITY_LOG']).write_text('')
            authority = s.child('authority', ['python3', ROOT / 'tests/fixtures/session_security.py'], input_pipe=True); authority.expect('event=ready')
            s.args = SimpleNamespace(aqueous_source=str(fixture_source()))
            T00Session.input_fixture(s)
            s.env['XDG_DATA_DIRS'] = str(s.base / 'empty-system-data'); Path(s.env['XDG_DATA_DIRS']).mkdir()
            s.env['PEARL_TEST_LAUNCH_LOG'] = str(s.output / 'launches.jsonl')
            Path(s.env['PEARL_TEST_LAUNCH_LOG']).write_text('')
            slow_command = 'sh -c \'sleep {d}; exec /usr/bin/python3 {f} --id org.pearl.{n} --mark {n} --title "{t}"\''
            desktop(s, 'Slow', 'Slow App', 'StartupWMClass=org.pearl.Slow\n', command=slow_command.format(d=SLOW, f=FIXTURE, n='Slow', t='Slow App'))
            desktop(s, 'Slow2', 'Second Slow App', 'StartupWMClass=org.pearl.Slow2\n', command=slow_command.format(d=SLOW, f=FIXTURE, n='Slow2', t='Second Slow App'))
            # A desktop entry whose process exits without ever mapping a window.
            desktop(s, 'Ghost', 'Ghost App', 'StartupWMClass=org.pearl.Ghost\n', command='/bin/true')
            ipc = IPC(s)
            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings'); app.expect('event=control-ready'); app.expect('event=app-index-ready')
            live = eventually_status(s, args.ctl, lambda v: len(v['outputs']) == 2 and v['apps']['ready'])
            first = live['outputs'][0]; oid = first['id']; connector = first['connector']

            def out():
                return next(o for o in status(s, args.ctl)['outputs'] if o['id'] == oid)

            def crop():
                # Isolate the dock: the bar clock, windows and popovers must not
                # influence a stillness verdict.
                rect = out()['dock']['rect']; bounds = ipc.outputs()[oid]['bounds']
                return (rect['x'] - bounds['x'] - 4, rect['y'] - bounds['y'] - 4, rect['x'] - bounds['x'] + rect['width'] + 4, rect['y'] - bounds['y'] + rect['height'] + 4)

            def click_slot(index, total):
                rect = out()['dock']['rect']
                click(s, rect['x'] + int(rect['width'] * (index + 0.5) / total), rect['y'] + rect['height'] // 2, ipc.outputs())

            p = settled(s, args.ctl)['preferences']; p['dock']['mode'] = 'always'; apply(s, args.ctl, p)
            s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])

            # Check 1: a cold launch bounces until the window maps, then settles.
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Slow.desktop'); settled(s, args.ctl)
            wait_for(lambda: out()['dock']['groups'] == 1)
            time.sleep(.4)
            assert moving(series(s, connector, crop(), 2, .35, 'idle')) == 0, 'idle dock animated'
            before = len(entries(s))
            click_slot(0, 1)
            assert moving(series(s, connector, crop(), 4, .15, 'bounce')) >= 2, 'cold launch did not animate the slot'
            wait_for(lambda: len(entries(s)) > before)
            wait_for(lambda: any(e['kind'] == 'window' and e.get('app_id') == 'org.pearl.Slow' for e in ipc.state()))
            time.sleep(1.2)  # compositor open animation and indicator settle
            assert moving(series(s, connector, crop(), 2, .35, 'settled')) == 0, 'bounce kept running after the window mapped'
            checks['cold-launch-bounces-until-window-then-stops'] = True

            # Check 2: reduced motion keeps every frame identical while launching.
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Slow2.desktop'); settled(s, args.ctl)
            wait_for(lambda: out()['dock']['groups'] == 2)
            p = settled(s, args.ctl)['preferences']; p['reduced_motion'] = True; apply(s, args.ctl, p)
            time.sleep(.4)
            before = len(entries(s))
            click_slot(1, 2)
            assert moving(series(s, connector, crop(), 3, .15, 'reduced')) == 0, 'reduced motion animated the dock'
            wait_for(lambda: len(entries(s)) > before)
            wait_for(lambda: any(e['kind'] == 'window' and e.get('app_id') == 'org.pearl.Slow2' for e in ipc.state()))
            p = settled(s, args.ctl)['preferences']; p['reduced_motion'] = False; apply(s, args.ctl, p)
            time.sleep(.4)
            checks['reduced-motion-launches-quietly'] = True

            # Check 3: clicking a running slot activates; it never launches or bounces.
            before = len(entries(s))
            click_slot(0, 2)
            time.sleep(.6)
            assert moving(series(s, connector, crop(), 2, .35, 'running')) == 0, 'running-slot click animated'
            assert len(entries(s)) == before, 'running-slot click launched a new instance'
            checks['running-slot-click-does-not-bounce-or-launch'] = True

            # Check 4: an app that never maps a window stops bouncing at the deadline.
            ctl(s, args.ctl, 'dock', 'pin', '--output', oid, '--text', 'Ghost.desktop'); settled(s, args.ctl)
            wait_for(lambda: out()['dock']['groups'] == 3)
            before = len(entries(s))
            at_click = time.time()
            click_slot(2, 3)
            assert moving(series(s, connector, crop(), 4, .15, 'ghost-early')) >= 2, 'unmapped launch did not animate'
            time.sleep(max(0, TIMEOUT_GRACE - (time.time() - at_click)))
            assert moving(series(s, connector, crop(), 2, .35, 'ghost-late')) == 0, 'bounce survived the timeout'
            assert len(entries(s)) == before
            checks['launch-timeout-stops-the-bounce'] = True

            s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
            capture(s, 'final-dock', connector)
            ctl(s, args.ctl, 'quit'); clean(app)
            checks['clean-exit-without-css-or-gtk-warnings'] = True
            ipc.close()
        report['status'] = 'passed'
    except Exception as exc:
        report.update(status='failed', error=repr(exc)); raise
    finally:
        (args.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
