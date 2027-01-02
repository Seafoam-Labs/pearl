#!/usr/bin/env python3
"""Drive both native sync buttons using a private native writer (no host polkit)."""
import argparse
import copy
import json
from pathlib import Path
import shlex
import time
from PIL import Image
from test_settings_app import ROOT, PrivateSession, IPC, wait_for, capture, probe, resize, keys, clean, FRAME_WARNINGS
from pearl_session import fixture_prefix, fixture_source
from test_settings_appearance import ready, click, type_text
from settings_editor import EditorPeer
from compact_editor import open_editor
from test_session_services import focus_target, key

# Benign on this machine: no UDisks2 on the private session bus, and the
# compositor's frame-timing races (see FRAME_WARNINGS).
ENV_WARNINGS = ('GVFS-RemoteVolumeMonitor-WARNING',
                'gdk_frame_timings_presented() called on discarded frame')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'pearl', 'ctl', 'helper'):
        parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT/'artifacts/greeter-sync/ui')
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    with PrivateSession(args.output/'session', tool_prefix=fixture_prefix()) as s:
        s.env['GSETTINGS_BACKEND'] = 'memory'
        # Keep first-install profile initialization out of the sync-only check.
        legacy = Path(s.env['XDG_CONFIG_HOME'])/'pearl/last-good.json'
        legacy.parent.mkdir(parents=True); legacy.write_text('{}')
        config_dir = s.base/'greeter-config'
        config_dir.mkdir()
        config = config_dir/'greeter.json'
        config.write_text(json.dumps(dict(version=1, theme='material_dark', allow_uwsm=False, power=False)))
        deny = s.base/'deny-sync'
        wrapper = s.base/'sync-native'
        wrapper.write_text('#!/bin/sh\nif [ -f '+shlex.quote(str(deny))+' ]; then exit 126; fi\nexec '+shlex.quote(str(args.helper.resolve()))+' --fixture '+shlex.quote(str(config_dir))+'\n')
        wrapper.chmod(0o700)
        s.env['PEARL_TEST_GREETER_SYNC'] = str(wrapper)
        ipc = IPC(s)
        output = next(iter(ipc.outputs().values()))
        s.run(['wlr-randr', '--output', output['name'], '--custom-mode', '1600x1100@60Hz'])
        rules = Path(s.env['XDG_CONFIG_HOME'])/'aqueous/rules.toml'
        resize(s, rules, 1040, 760)
        # fatal-criticals plus the warning allowlist at teardown: the private
        # session bus has no UDisks2, so GtkFileChooser init emits a benign
        # GVFS-RemoteVolumeMonitor-WARNING, and this machine's compositor
        # emits benign gdk_frame_timings Gdk-WARNINGs.
        shell = s.child('pearl', [args.pearl.resolve()], G_DEBUG='fatal-criticals')
        shell.expect('event=control-ready')
        peer = EditorPeer(s, ipc)
        original = json.loads(peer.document('committed'))
        candidate = copy.deepcopy(original)
        candidate['theme'].update(mode='gtk', gtk_name='Adwaita', variant='dark')
        candidate['wallpaper'].update(mode='solid', color='#123456')
        peer.keep(json.dumps(candidate))
        # fatal-criticals plus the frame-warning allowlist at teardown: this
        # machine's compositor emits benign gdk_frame_timings Gdk-WARNINGs.
        app = s.child('settings', [args.settings.resolve(), '--page', 'appearance'], G_DEBUG='fatal-criticals')
        app.expect('event=settings-window-created')
        ready(s, ipc)
        # The 12-hour switch is draft-only: the preview updates immediately and
        # Apply persists it through the authenticated writer, no image picker.
        click(s, ipc, 'appearance.section.login')
        assert any(c['field'] == 'login.preview' for c in probe(s, ipc)['controls'])
        # Bring the whole preview into view so the capture shows the clock
        # band and the card, not a viewport-clipped slice.
        click(s, ipc, 'login.preview')
        capture(s, 'settings-login-preview', output['name'])
        click(s, ipc, 'login.clock_12h')
        time.sleep(.3)
        assert json.loads(config.read_text()).get('clock_12h') is not True
        click(s, ipc, 'login.apply')
        wait_for(lambda: json.loads(config.read_text()).get('clock_12h') is True, 15)
        click(s, ipc, 'login.clock_12h')
        click(s, ipc, 'login.apply')
        wait_for(lambda: json.loads(config.read_text()).get('clock_12h') is False, 15)
        click(s, ipc, 'greeter_sync')
        wait_for(lambda: probe(s, ipc)['greeter_sync_status'].startswith('Synced.'), 15)
        synced = json.loads(config.read_text())
        assert synced['gtk_theme'] == 'Adwaita:dark' and synced['wallpaper_color'] == '#123456'
        assert synced['allow_uwsm'] is False and synced['power'] is False
        assert json.loads(peer.document('committed')) == original
        capture(s, 'settings-greeter-sync', output['name'])
        # Large user wallpaper is decoded and resized by the unprivileged frontend.
        image = s.base/'wide wallpaper.jpg'
        Image.new('RGB', (7680, 2160), (45, 67, 89)).save(image)
        candidate['wallpaper'].update(mode='contain', path=str(image))
        candidate['theme']['variant'] = 'light'
        peer.keep(json.dumps(candidate))
        wait_for(lambda: '\"contain\"' in peer.document())
        time.sleep(.5)
        ready(s, ipc)
        click(s, ipc, 'greeter_sync')
        wait_for(lambda: json.loads(config.read_text()).get('wallpaper') is not None, 15)
        synced = json.loads(config.read_text())
        assert synced['wallpaper_fit'] == 'contain'
        assert synced['gtk_theme'] == 'Adwaita'
        with Image.open(synced['wallpaper']) as copied:
            assert copied.width <= 4096 and copied.height <= 4096
            with Image.open(image) as source:
                assert copied.getpixel((0, 0))[:3] == source.getpixel((0, 0))[:3]
        # Editor draft: a custom frost percent and an independent theme apply
        # through the same writer without touching the desktop draft. Leaving
        # theme-follow carries the displayed variant (desktop draft is light)
        # into the independent draft.
        click(s, ipc, 'login.follow_opacity')
        click(s, ipc, 'login.opacity', fraction_x=0.25)
        # Theme source: Match desktop -> Material light.
        click(s, ipc, 'login.theme')
        keys(s, 'Home', 'Down', 'Down', 'Return')
        time.sleep(.3)
        state = {c['field']: c for c in probe(s, ipc)['controls'] if c['field'].startswith('login.')}
        assert state['login.follow_opacity']['selected'] is False, state
        assert state['login.theme']['text'] == 'Material light', state['login.theme']
        click(s, ipc, 'login.apply')
        wait_for(lambda: json.loads(config.read_text()).get('theme') == 'material_light', 15)
        synced = json.loads(config.read_text())
        assert synced['gtk_theme'] is None
        assert synced['surface_opacity'] is not None and 5 <= synced['surface_opacity'] <= 45
        assert json.loads(peer.document('committed')) == original
        # Background source: image shows the scaled card schematic over the
        # wallpaper.
        click(s, ipc, 'login.background')
        keys(s, 'Home', 'Down', 'Return')
        time.sleep(.3)
        click(s, ipc, 'login.preview')
        capture(s, 'settings-login-image', output['name'])
        # Background source: solid color writes wallpaper_color, no image.
        click(s, ipc, 'login.background')
        keys(s, 'Home', 'Down', 'Down', 'Return')
        time.sleep(.3)
        click(s, ipc, 'login.color')
        type_text(s, '#abcdef')
        click(s, ipc, 'login.apply')
        wait_for(lambda: json.loads(config.read_text()).get('wallpaper_color') == '#abcdef', 15)
        synced = json.loads(config.read_text())
        assert synced['wallpaper'] is None
        assert json.loads(peer.document('committed')) == original
        capture(s, 'settings-login-editor', output['name'])
        # The one-shot sync shortcut restores the desktop-following draft.
        click(s, ipc, 'greeter_sync')
        wait_for(lambda: json.loads(config.read_text()).get('theme') == 'gtk', 15)
        # Denial must leave the installed greeter appearance alone.
        wait_for(lambda: probe(s, ipc)['greeter_sync_status'].startswith('Synced.'), 15)
        before = config.read_bytes()
        deny.touch()
        click(s, ipc, 'greeter_sync')
        wait_for(lambda: 'not authorized' in probe(s, ipc)['greeter_sync_status'], 15)
        assert config.read_bytes() == before
        deny.unlink()
        # The retained flyout keeps the classic sync chooser: activating it
        # opens the image picker, and cancelling must not write the config.
        app.stop()
        clean(app, allowed_warnings=FRAME_WARNINGS + ENV_WARNINGS)
        candidate['wallpaper'].update(mode='solid', color='#abcdef')
        peer.keep(json.dumps(candidate))
        open_editor(s, args.ctl.resolve())
        time.sleep(.4)
        focus_target(s, shell, 'settings-greeter-sync')
        before = config.read_bytes()
        key(s, '-k', 'space')
        time.sleep(.6)
        key(s, '-k', 'Escape')
        time.sleep(.4)
        assert config.read_bytes() == before
        assert json.loads(peer.document('committed')) == original
        capture(s, 'flyout-greeter-sync', output['name'])
        assert shell.proc.poll() is None
        shell.stop()
        clean(shell, allowed_warnings=FRAME_WARNINGS + ENV_WARNINGS)
    print('Native sync UI passed: Settings editor, flyout chooser, GTK theme, resized image, solid color, denial and unchanged desktop draft.')


if __name__ == '__main__':
    main()
