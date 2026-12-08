#!/usr/bin/env python3
"""Appearance bundle export/import round-trip through the real Settings UI.

Exports the committed look to a shareable archive, validates its members, then
imports it into a different draft and confirms the merge lands as a reviewable
draft (never touching committed preferences until Apply). A non-bundle file is
refused without editing the draft.
"""
import argparse
import hashlib
import json
import tarfile
import time
from pathlib import Path
from PIL import Image
from test_settings_app import (ROOT, PrivateSession, IPC, wait_for, ctl, capture,
                               clean, request, probe, keys, resize)
from test_settings_appearance import ready, settled, click, control
from pearl_session import fixture_prefix
from wayland_test_input import configure_output, press_keys, type_text as send_text
from settings_editor import EditorPeer


def share_status(s, ipc):
    c = next((c for c in probe(s, ipc)['controls'] if c['field'] == 'appearance.share_status'), None)
    return (c or {}).get('text') or ''


def open_share(s, ipc):
    request(s, ipc, page='appearance')
    wait_for(lambda: probe(s, ipc)['page'] == 'appearance')
    header = 'appearance.section.share'
    state = next((c for c in probe(s, ipc)['controls'] if c['field'] == header), None)
    assert state is not None, 'share section missing from probe'
    if not state['selected']:
        click(s, ipc, header)
        wait_for(lambda: next(c for c in probe(s, ipc)['controls'] if c['field'] == header)['selected'])


def choose_path(s, ipc, path):
    press_keys(s, 'l', modifiers=('ctrl',))
    send_text(s, str(path))
    press_keys(s, 'Return')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'pearl', 'ctl', 'spike'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/settings-app/share/acceptance')
    args = parser.parse_args()
    for name in ('settings', 'pearl', 'ctl', 'spike', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    report = dict(status='running', checks=checks,
                  binaries={n: hashlib.sha256(getattr(args, n).read_bytes()).hexdigest() for n in ('settings', 'pearl', 'ctl')})

    def passed(name):
        checks[name] = True
        print('PASS', name, flush=True)

    try:
        with PrivateSession(args.output / 'session', tool_prefix=fixture_prefix()) as s:
            s.env['GSETTINGS_BACKEND'] = 'memory'
            # The shared chooser enumerates GVFS volume monitors; this minimal
            # session has no UDisks2, so keep GIO local to avoid a fatal warning.
            s.env['GIO_USE_VFS'] = 'local'
            generator_mode = s.base / 'generator-mode'; generator_mode.write_text('pass')
            calls = s.base / 'generator-calls'; calls.write_text('')
            s.env.update(PATH=str(ROOT / 'tests/fixtures/theme') + ':' + s.env['PATH'],
                         PEARL_TEST_GENERATOR_MODE=str(generator_mode),
                         PEARL_TEST_GENERATOR_LOG=str(calls))
            ipc = IPC(s)
            output = next(iter(ipc.outputs().values()))
            configure_output(s, output['name'], mode='1600x1100@60')
            rules = Path(s.env['XDG_CONFIG_HOME']) / 'aqueous/rules.toml'
            resize(s, rules, 1040, 760)
            legacy = Path(s.env['XDG_CONFIG_HOME']) / 'pearl/last-good.json'
            legacy.parent.mkdir(parents=True, exist_ok=True); legacy.write_text('{}')
            shell = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings'); shell.expect('event=control-ready')
            peer = EditorPeer(s, ipc); settled(peer)
            prefs_path = Path(ctl(s, args.ctl, 'preferences', 'status')['result']['path'])
            app = s.child('settings', [args.settings, '--page', 'appearance'], G_DEBUG='fatal-warnings')
            app.expect('event=settings-window-created'); ready(s, ipc)

            # Seed a distinctive look and commit it.
            wallpaper = s.base / 'look.png'; Image.new('RGB', (1200, 800), (40, 90, 140)).save(wallpaper)
            look = {'font_size': 19, 'font': 'Inter',
                    'wallpaper': {'mode': 'cover', 'path': str(wallpaper)},
                    'bar': {'edge': 'bottom', 'size': 40}, 'dock': {'enabled': False}}
            peer.keep(json.dumps(look)); peer.action('apply')
            wait_for(lambda: not peer.state()['dirty'] and not peer.state()['busy'], 25)
            assert json.loads(peer.document('committed'))['font_size'] == 19

            open_share(s, ipc)
            fields = {c['field'] for c in probe(s, ipc)['controls']}
            assert {'appearance.share_export', 'appearance.share_import'} <= fields
            passed('share-controls-present-on-appearance')

            # Export the current look to a shareable archive.
            out = s.base / 'shared.tar.gz'
            click(s, ipc, 'appearance.share_export')
            wait_for(lambda: probe(s, ipc)['editor']['share_picker'])
            choose_path(s, ipc, out)
            wait_for(lambda: not probe(s, ipc)['editor']['share_picker'], 15)
            wait_for(lambda: out.exists(), 15)
            with tarfile.open(out, 'r:gz') as tar:
                names = tar.getnames()
                assert 'appearance.json' in names and 'wallpaper.png' in names, names
                manifest = json.load(tar.extractfile('appearance.json'))
                assert manifest['schema_version'] == 1
                assert manifest['font_size'] == 19 and manifest['font'] == 'Inter'
                assert manifest['wallpaper']['mode'] == 'cover'
                assert manifest['bar']['edge'] == 'bottom' and manifest['dock']['enabled'] is False
                assert tar.extractfile('wallpaper.png').read() == wallpaper.read_bytes()
            assert not peer.state()['dirty'], 'export must not edit the draft'
            capture(s, 'appearance-share-export')
            passed('export-writes-self-contained-archive')

            # Move committed preferences away so the import is observable.
            peer.keep(json.dumps({'font_size': 12})); peer.action('apply')
            wait_for(lambda: not peer.state()['dirty'] and not peer.state()['busy'], 25)
            assert json.loads(peer.document('committed'))['font_size'] == 12

            # Import lands as a draft; committed stays untouched until Apply.
            click(s, ipc, 'appearance.share_import')
            wait_for(lambda: probe(s, ipc)['editor']['share_picker'])
            choose_path(s, ipc, out)
            wait_for(lambda: not probe(s, ipc)['editor']['share_picker'], 15)
            wait_for(lambda: peer.state()['dirty'], 15)
            draft = json.loads(peer.document())
            assert draft['font_size'] == 19 and draft['font'] == 'Inter'
            assert draft['bar']['edge'] == 'bottom' and draft['dock']['enabled'] is False
            installed = draft['wallpaper']['path']
            assert 'pearl/wallpapers' in installed and installed.endswith('.png'), installed
            assert Path(installed).read_bytes() == wallpaper.read_bytes()
            assert json.loads(peer.document('committed'))['font_size'] == 12, 'import must not commit'
            capture(s, 'appearance-share-import-draft')
            passed('import-merges-into-reviewable-draft')

            peer.action('apply')
            wait_for(lambda: not peer.state()['dirty'] and not peer.state()['busy'], 25)
            committed = json.loads(peer.document('committed'))
            assert committed['font_size'] == 19 and committed['wallpaper']['path'] == installed
            passed('apply-commits-imported-look')

            # A file that is not a bundle is refused without editing the draft.
            bad = s.base / 'bad.tar.gz'; bad.write_bytes(b'this is not an archive')
            before = peer.document()
            click(s, ipc, 'appearance.share_import')
            wait_for(lambda: probe(s, ipc)['editor']['share_picker'])
            choose_path(s, ipc, bad)
            wait_for(lambda: not probe(s, ipc)['editor']['share_picker'], 15)
            wait_for(lambda: 'not a supported' in share_status(s, ipc), 15)
            assert peer.document() == before and not peer.state()['dirty']
            passed('invalid-bundle-refused-without-draft-edit')

            app.stop(); clean(app)
            peer.close(); shell.stop(); clean(shell)
        report['status'] = 'passed'
    finally:
        (args.output / 'results.json').write_text(json.dumps(report, indent=2) + '\n')
    print(f"Appearance share: {len(checks)} groups passed", flush=True)


if __name__ == '__main__':
    main()
