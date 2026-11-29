#!/usr/bin/env python3
"""About page: fixture preview, navigation shortcut row and live system facts."""
import argparse
import hashlib
import json
import sys
import time
import traceback
from pathlib import Path
from test_settings_app import ROOT, APP_ID, PrivateSession, IPC, wait_for, probe, windows, capture, click_widget, clean, choose_navigation
from pearl_session import fixture_prefix


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'pearl', 'ctl'): p.add_argument('--' + name, type=Path, required=True)
    p.add_argument('--output', type=Path, default=ROOT / 'artifacts/settings-app/about')
    args = p.parse_args()
    for name, value in vars(args).items(): setattr(args, name, value.resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    report = dict(status='running', checks=checks, captures=[], binaries={n: hashlib.sha256(getattr(args, n).read_bytes()).hexdigest() for n in ('settings', 'pearl', 'ctl')})
    try:
        with PrivateSession(args.output / 'session', tool_prefix=fixture_prefix()) as s:
            ipc = IPC(s)
            rules = Path(s.env['XDG_CONFIG_HOME']) / 'aqueous/rules.toml'
            rules.write_text('[[window]]\napp_id = "' + APP_ID + '"\nfloating = true\nwidth = 1040\nheight = 760\n')
            time.sleep(.25)
            app = s.child('settings', [args.settings, '--page', 'about'], G_DEBUG='fatal-warnings', PEARL_SETTINGS_FIXTURE='1')
            app.expect('event=settings-window-created')
            wait_for(lambda: len(windows(ipc)) == 1)
            v = probe(s, ipc)
            assert v['page'] == 'about' and v['fixture'], v
            assert v['heading'] == 'About', v
            assert len(v['shortcuts']) == 4 and all(v['shortcuts']), v
            capture(s, 'about-fixture'); report['captures'].append('about-fixture')
            checks['fixture-about-preview'] = True
            # The fourth shortcut returns to About from any other page.
            choose_navigation(s, ipc, 'overview')
            click_widget(s, ipc, probe(s, ipc)['shortcuts'][3])
            wait_for(lambda: probe(s, ipc)['page'] == 'about')
            checks['shortcut-navigates-about'] = True
            # Project shortcuts open links without leaving the current page.
            click_widget(s, ipc, probe(s, ipc)['shortcuts'][0])
            time.sleep(.3)
            assert probe(s, ipc)['page'] == 'about'
            checks['project-shortcut-keeps-page'] = True
            app.stop(); clean(app)
            # Live session: real identity, hardware and version facts render.
            pearl = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings'); pearl.expect('event=control-ready')
            app = s.child('settings-live', [args.settings, '--page', 'about'], G_DEBUG='fatal-criticals')
            app.expect('event=settings-window-created')
            wait_for(lambda: probe(s, ipc)['connected'])
            v = probe(s, ipc)
            assert v['page'] == 'about' and not v['fixture'], v
            assert v['heading'] == 'About', v
            capture(s, 'about-live'); report['captures'].append('about-live')
            checks['live-about-page'] = True
            # Short windows keep the whole page reachable without stray slivers.
            rules.write_text('[[window]]\napp_id = "' + APP_ID + '"\nfloating = true\nwidth = 1040\nheight = 480\n')
            for _ in range(40):
                try:
                    ipc.call('command', action='session.reload', fields={})
                    break
                except AssertionError:
                    time.sleep(.1)
            time.sleep(.5)
            capture(s, 'about-short'); report['captures'].append('about-short')
            app.stop(); clean(app)
            pearl.stop(); clean(pearl)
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
