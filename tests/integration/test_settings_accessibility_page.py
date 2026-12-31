#!/usr/bin/env python3
"""Standalone Accessibility settings: page placement, drafts and private Speech Dispatcher fixtures."""
import argparse
import ast
import hashlib
import json
import shlex
import sys
import time
from pathlib import Path
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))

from pearl_session import PrivateSession, fixture_prefix, wait_for
from wayland_test_input import configure_output
from test_settings_app import FRAME_WARNINGS, IPC, choose_navigation, clean, click_widget, keys, probe, resize, windows
from test_settings_appearance import click, control, ready, type_text
from test_settings_services import Peer, accept_aqueous_review, aq_ready, navigate

# Compositor/window restarts on this host also emit the inverse frame-timing
# warning pair; record and ignore both benign GDK warnings.
FRAME_WARNINGS = FRAME_WARNINGS + ('gdk_frame_timings_presented() called on discarded frame',)


def write_executable(path, body):
    path.write_text(body)
    path.chmod(0o755)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'pearl', 'ctl'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/settings-app/accessibility-page')
    args = parser.parse_args()
    for name in ('settings', 'pearl', 'ctl', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    report = dict(status='running', checks=checks, binaries={
        name: hashlib.sha256(getattr(args, name).read_bytes()).hexdigest() for name in ('settings', 'pearl', 'ctl')
    })
    try:
        with PrivateSession(args.output / 'session', tool_prefix=fixture_prefix()) as s:
            s.env['GSETTINGS_BACKEND'] = 'memory'
            # Private AT-SPI bus for the standalone page; never the host bus.
            s.child('accessibility-bus', ['/usr/lib/at-spi-bus-launcher', '--launch-immediately'])
            wait_for(lambda: 'org.a11y.Bus' in s.run(['busctl', '--address=' + s.env['DBUS_SESSION_BUS_ADDRESS'], 'list']).stdout)
            a11y_address = ast.literal_eval(s.run(['gdbus', 'call', '--session', '--dest', 'org.a11y.Bus', '--object-path', '/org/a11y/bus', '--method', 'org.a11y.Bus.GetAddress']).stdout)[0]
            s.env['AT_SPI_BUS_ADDRESS'] = a11y_address
            s.child('accessibility-registry', ['/usr/lib/at-spi2-registryd'])
            wait_for(lambda: 'org.a11y.atspi.Registry' in s.run(['busctl', '--address=' + a11y_address, 'list']).stdout)
            ipc = IPC(s)
            output = next(iter(ipc.outputs().values()))
            configure_output(s, output['name'], mode='1600x1100@60')
            rules = Path(s.env['XDG_CONFIG_HOME']) / 'aqueous/rules.toml'
            resize(s, rules, 1040, 940)
            ipc.call('command', action='session.reload', fields={})
            time.sleep(.25)

            # Private command fixtures. The shell's Speech Dispatcher service must
            # never discover or contact the host binaries, daemon, or systemctl.
            fake_bin = s.base / 'speech-bin'
            fake_bin.mkdir()
            events = s.runtime / 'speech-events.log'
            fail_marker = s.runtime / 'fail-spd-say'
            q = shlex.quote
            write_executable(fake_bin / 'speech-dispatcher', f"""#!/bin/sh
printf '%s\\n' "speech-dispatcher $*" >> {q(str(events))}
exit 0
""")
            write_executable(fake_bin / 'spd-say', f"""#!/bin/sh
printf '%s\\n' "spd-say $*" >> {q(str(events))}
case "$1" in
  -O) printf 'espeak-ng\\npiper\\n' ;;
  -L) printf 'en-US\\nde\\n' ;;
  -w)
    if [ -e {q(str(fail_marker))} ]; then
      printf '%s\\n' 'fixture speech failure' >&2
      exit 7
    fi
    ;;
esac
exit 0
""")
            write_executable(fake_bin / 'systemctl', f"""#!/bin/sh
printf '%s\\n' "systemctl $*" >> {q(str(events))}
case " $* " in
  *" is-active "*) printf 'active\\n'; exit 0 ;;
  *" reload "*) exit 0 ;;
  *" kill "*) exit 0 ;;
esac
exit 0
""")
            write_executable(fake_bin / 'orca', f"""#!/bin/sh
printf '%s\\n' "orca $*" >> {q(str(events))}
exit 0
""")

            system_config = s.base / 'system-speechd.conf'
            system_config.write_text('DefaultRate 5\n')
            system_config.chmod(0o644)
            config_dir = Path(s.env['XDG_CONFIG_HOME']) / 'speech-dispatcher'
            config_dir.mkdir(mode=0o700)
            config_dir.chmod(0o700)
            user_config = config_dir / 'speechd.conf'
            original_config = (
                '# keep this comment\n'
                'DefaultModule "espeak-ng"\n'
                'DefaultVoiceType "FEMALE1"\n'
                'DefaultLanguage en-US\n'
                'DefaultRate 10 # rate comment\n'
                'UnknownDirective keep\n'
                'Include "clients/*.conf"\n'
            )
            user_config.write_text(original_config)
            user_config.chmod(0o600)

            s.env.update({
                'PATH': str(fake_bin) + ':' + s.env['PATH'],
                'PEARL_TEST_SPEECH_DISPATCHER': str(fake_bin / 'speech-dispatcher'),
                'PEARL_TEST_SPEECH_SPD_SAY': str(fake_bin / 'spd-say'),
                'PEARL_TEST_SPEECH_SYSTEMCTL': str(fake_bin / 'systemctl'),
                'PEARL_TEST_SPEECH_SYSTEM_CONFIG': str(system_config),
            })
            shell = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings')
            shell.expect('event=control-ready')
            app = s.child('settings', [args.settings, '--page', 'accessibility'], G_DEBUG='fatal-criticals', GTK_A11Y='atspi')
            app.expect('event=settings-window-created')
            peer = Peer(s, ipc)
            ready(s, ipc)
            aq_ready(s, ipc, peer)
            wait_for(lambda: probe(s, ipc)['page'] == 'accessibility')

            def controls():
                return {c['field']: c for c in probe(s, ipc)['controls']}

            def event_lines():
                return events.read_text().splitlines() if events.exists() else []

            def committed_preferences():
                return json.loads(peer.document('committed'))

            def a11y_nodes():
                return json.loads(s.run(['python3', ROOT / 'tests/fixtures/inspect_accessibility.py']).stdout)['nodes']

            def a11y_pairs():
                return {(node['name'], node['role']) for node in a11y_nodes() if node.get('showing') and node.get('name')}

            # Page structure and live screen-reader status from the current Aqueous fixture.
            wait_for(lambda: 'available' in (controls().get('speech.status') or {}).get('text', '').lower())
            page = probe(s, ipc)
            assert page['heading'] == 'Accessibility', page
            assert page['footer_text'] == 'Pearl preferences and compositor accessibility settings save independently.', page
            c = controls()
            for field in ('accessibility.section.colorblind', 'accessibility.section.screen_reader', 'accessibility.section.speech', 'accessibility.section.osk'):
                assert c.get(field, {}).get('visible'), (field, c.get(field))
            assert c['accessibility.color_filter']['visible'] and c['accessibility.color_filter_strength']['visible'], c
            assert c.get('accessibility.screen_reader', {}).get('visible'), c.get('accessibility.screen_reader')
            assert not c['screen_reader.upgrade']['visible'], c['screen_reader.upgrade']
            assert c['screen_reader.status']['text'] == 'Orca unavailable or not installed', c['screen_reader.status']
            assert 'Accessibility manager disabled' in c['screen_reader.secondary']['text'], c['screen_reader.secondary']
            assert c['screen_reader.policy']['text'] == 'Policy: Off', c['screen_reader.policy']
            assert not (fake_bin / 'orca').exists() or not any(line.startswith('orca ') for line in event_lines())
            checks['page-cards-colorblind-fields-and-live-backend-status'] = True

            # The page exposes a real heading/card structure and named form
            # controls where the accessibility tree is enabled.
            wait_for(lambda: any(node['name'] == 'Accessibility' and node['role'] == 'heading' for node in a11y_nodes()))
            pairs = a11y_pairs()
            for title in ('Colorblind filter', 'On-screen keyboard', 'Screen reader', 'Speech'):
                assert (title, 'heading') in pairs, (title, sorted(pairs))
            for name in ('Output module', 'Voice type', 'Language'):
                assert (name, 'combo box') in pairs, (name, sorted(pairs))
            for name in ('Rate', 'Pitch', 'Pitch range', 'Volume'):
                assert (name, 'spin button') in pairs, (name, sorted(pairs))
            for name in ('Apply', 'Test speech', 'Reload', 'Open Orca preferences…'):
                assert (name, 'button') in pairs, (name, sorted(pairs))
            assert ('Orca unavailable or not installed', 'label') in pairs, sorted(pairs)
            assert not any(node['name'] == 'Full Pearl preferences JSON' for node in a11y_nodes())
            checks['accessibility-page-atspi-headings-controls-and-status'] = True

            # Automated test builds expose availability but refuse to launch Orca.
            wait_for(lambda: controls().get('screen_reader.orca_preferences', {}).get('visible'))
            click(s, ipc, 'screen_reader.orca_preferences')
            wait_for(lambda: 'Unsupported' in (controls().get('screen_reader.orca_status') or {}).get('text', ''))
            assert not any(line.startswith('orca ') for line in event_lines()), event_lines()
            checks['orca-preferences-refuses-launch-without-spawning'] = True

            # On-screen keyboard controls live here, disappear on System, and
            # retain their existing disclosure behavior.
            if not controls()['accessibility.section.osk']['selected']:
                click(s, ipc, 'accessibility.section.osk')
                wait_for(lambda: controls()['accessibility.section.osk']['selected'])
            c = controls()
            for field in ('osk_enabled', 'osk_auto_show', 'osk_size', 'osk_number_row', 'osk_follow_layout'):
                assert c[field]['visible'] and c[field]['enabled'], (field, c[field])
            pairs = a11y_pairs()
            for name in ('Enable onscreen keyboard', 'Show automatically when a text field is focused', 'Number row', 'Follow the active keyboard layout'):
                assert (name, 'switch') in pairs, (name, sorted(pairs))

            assert ('Key size', 'combo box') in pairs, sorted(pairs)
            checks['osk-atspi-switch-and-combobox-roles'] = True
            navigate(s, ipc, 'system')
            ready(s, ipc)
            system_controls = controls()
            assert not any(field.startswith('osk_') or field == 'accessibility.section.osk' for field in system_controls), system_controls
            navigate(s, ipc, 'accessibility')
            ready(s, ipc)
            if not controls()['accessibility.section.osk']['selected']:
                click(s, ipc, 'accessibility.section.osk')
                wait_for(lambda: controls()['accessibility.section.osk']['selected'])
            click(s, ipc, 'osk_enabled')
            wait_for(lambda: not controls()['osk_auto_show']['visible'])
            assert committed_preferences()['osk']['enabled'] is True
            wait_for(lambda: json.loads(peer.document())['osk']['enabled'] is False)
            click(s, ipc, 'osk_enabled')
            wait_for(lambda: controls()['osk_auto_show']['visible'])
            # Let the window's own upload finish before an external peer
            # discards the shared draft, or the window can retain a local
            # recovery candidate and block navigation.
            ready(s, ipc)
            # Clear the test draft before draft-isolation checks.
            peer.action('discard')
            wait_for(lambda: not peer.state()['dirty'])
            checks['osk-controls-only-on-accessibility-and-existing-disclosure'] = True

            # Colorblind controls are absent from Aqueous Window appearance.
            navigate(s, ipc, 'aqueous', 'appearance')
            ready(s, ipc)
            aq_ready(s, ipc, peer)
            appearance_fields = controls()
            assert 'accessibility.color_filter' not in appearance_fields, appearance_fields
            assert 'accessibility.color_filter_strength' not in appearance_fields, appearance_fields
            navigate(s, ipc, 'accessibility')
            ready(s, ipc)
            aq_ready(s, ipc, peer)
            wait_for(lambda: controls().get('accessibility.color_filter', {}).get('visible'))
            checks['colorblind-fields-only-on-accessibility'] = True

            # Sidebar and narrow Sections popover expose the route.
            assert choose_navigation(s, ipc, 'system')['heading'] == 'System'
            assert choose_navigation(s, ipc, 'accessibility')['heading'] == 'Accessibility'
            # Placement rules set initial geometry, so restart for each size.
            resize(s, rules, 480, 720)
            ipc.call('command', action='session.reload', fields={})
            app.stop()
            clean(app, allowed_warnings=FRAME_WARNINGS)
            app = s.child('settings-narrow', [args.settings, '--page', 'accessibility'], G_DEBUG='fatal-criticals', GTK_A11Y='atspi')
            app.expect('event=settings-window-created')
            ready(s, ipc)
            wait_for(lambda: probe(s, ipc)['page'] == 'accessibility' and probe(s, ipc)['narrow'])
            ipc.call('command', action='window.activate', fields=dict(id=windows(ipc)[0]['id']))
            wait_for(lambda: probe(s, ipc)['active'])
            aq_ready(s, ipc, peer)
            assert choose_navigation(s, ipc, 'system')['heading'] == 'System'
            assert choose_navigation(s, ipc, 'accessibility')['heading'] == 'Accessibility'
            resize(s, rules, 1040, 940)
            ipc.call('command', action='session.reload', fields={})
            app.stop()
            clean(app, allowed_warnings=FRAME_WARNINGS)
            app = s.child('settings-wide', [args.settings, '--page', 'accessibility'], G_DEBUG='fatal-criticals', GTK_A11Y='atspi')
            app.expect('event=settings-window-created')
            ready(s, ipc)
            wait_for(lambda: probe(s, ipc)['page'] == 'accessibility' and not probe(s, ipc)['narrow'])
            ipc.call('command', action='window.activate', fields=dict(id=windows(ipc)[0]['id']))
            wait_for(lambda: probe(s, ipc)['active'])
            aq_ready(s, ipc, peer)
            checks['sidebar-and-narrow-sections-navigation'] = True

            # Colorblind changes use the Aqueous draft/footer, validate/apply,
            # and round-trip through the helper without touching Pearl prefs.
            committed = peer.aq_document('committed')
            assert next(f for f in committed['fields'] if f['id'] == 'accessibility.color_filter')['value'] == 'off'
            pearl_before = committed_preferences()
            candidate = dict(protocol=1, expected_generation=committed['generation'],
                             changes=[dict(id='accessibility.color_filter', value='deuteranopia')], raw_files={})
            assert peer.aq_keep(candidate)['result']['state'] == 'succeeded'
            # Remote drafts are adopted, not locally dirty; wait for the
            # Aqueous footer controls to render before reading them.
            wait_for(lambda: controls().get('aqueous.apply', {}).get('visible'))
            wait_for(lambda: controls()['aqueous.apply']['enabled'])
            c = controls()
            assert c['aqueous.apply']['visible'], c
            assert not c['apply']['visible'], c['apply']
            click_widget(s, ipc, c['aqueous.apply']['bounds'])
            accept_aqueous_review(s, ipc)
            wait_for(lambda: (v := peer.aqueous())['outcome'] == 'saved' and not v['busy'], 45)
            aq_ready(s, ipc, peer)
            committed = peer.aq_document('committed')
            assert next(f for f in committed['fields'] if f['id'] == 'accessibility.color_filter')['value'] == 'deuteranopia', committed
            assert committed_preferences() == pearl_before, 'Aqueous apply must not write Pearl preferences'
            checks['colorblind-aqueous-validate-apply-draft-scope'] = True

            # Both dirty scopes show independent action rows. Applying Pearl
            # preferences leaves the Aqueous draft untouched.
            if not controls()['accessibility.section.osk']['selected']:
                click(s, ipc, 'accessibility.section.osk')
                wait_for(lambda: controls()['accessibility.section.osk']['selected'])
            click(s, ipc, 'osk_enabled')
            wait_for(lambda: not controls()['osk_auto_show']['visible'])
            wait_for(lambda: json.loads(peer.document())['osk']['enabled'] is False)
            aqueous_draft = dict(protocol=1, expected_generation=committed['generation'],
                                 changes=[dict(id='accessibility.color_filter', value='protanopia')], raw_files={})
            assert peer.aq_keep(aqueous_draft)['result']['state'] == 'succeeded'
            wait_for(lambda: controls().get('aqueous.apply', {}).get('visible'))
            wait_for(lambda: controls()['apply']['enabled'])
            c = controls()
            assert c['apply']['visible'] and c['aqueous.apply']['visible'], (c['apply'], c['aqueous.apply'])
            assert probe(s, ipc)['footer_text'] == 'Pearl preferences and compositor accessibility settings save independently.'
            click_widget(s, ipc, c['apply']['bounds'])
            wait_for(lambda: committed_preferences()['osk']['enabled'] is False, 25)
            draft = peer.aq_document('draft')
            assert any(change['id'] == 'accessibility.color_filter' and change['value'] == 'protanopia' for change in draft['changes']), draft
            assert next(f for f in peer.aq_document('committed')['fields'] if f['id'] == 'accessibility.color_filter')['value'] == 'deuteranopia'
            peer.aq_action('discard')
            aq_ready(s, ipc, peer)
            checks['both-dirty-footers-apply-independently-without-cross-save'] = True

            # Speech Dispatcher defaults: read existing source, update only
            # selected directives, preserve comments/unknown entries/includes,
            # and reload only the active private user service.
            c = controls()
            assert 'Config:' in c['speech.config']['text'] and str(user_config) in c['speech.config']['text'], c['speech.config']
            assert 'Source: User configuration' in c['speech.source']['text'], c['speech.source']
            # Module and language options come from the private `spd-say -O/-L`
            # fixtures; voice type uses the fixed Speech Dispatcher values.
            wait_for(lambda: any(line == 'spd-say -O' for line in event_lines()) and any(line == 'spd-say -L' for line in event_lines()), 25)
            wait_for(lambda: controls()['speech.module']['enabled'], 25)
            wait_for(lambda: controls()['speech.module']['text'] == 'espeak-ng', 25)
            wait_for(lambda: controls()['speech.language']['text'] == 'en-US', 25)
            assert controls()['speech.voice_type']['text'] == 'FEMALE1', controls()['speech.voice_type']
            c = controls()
            for field in ('speech.module', 'speech.voice_type', 'speech.language'):
                assert c[field]['enabled'], c[field]
            click(s, ipc, 'speech.rate', fraction_x=.15)
            type_text(s, '25')
            keys(s, 'Tab')
            wait_for(lambda: controls()['speech.apply']['enabled'])
            click(s, ipc, 'speech.apply')
            wait_for(lambda: user_config.read_text().find('DefaultRate 25 # rate comment') != -1, 25)
            wait_for(lambda: not controls()['speech.apply']['enabled'], 25)
            updated = user_config.read_text()
            for preserved in ('# keep this comment\n', 'DefaultModule "espeak-ng"\n', 'DefaultVoiceType "FEMALE1"\n',
                              'DefaultLanguage en-US\n', 'UnknownDirective keep\n', 'Include "clients/*.conf"\n'):
                assert preserved in updated, (preserved, updated)
            assert user_config.stat().st_mode & 0o777 == 0o600
            assert system_config.read_text() == 'DefaultRate 5\n'
            lines = event_lines()
            assert any(line.startswith('systemctl ') and ' is-active ' in f' {line} ' for line in lines), lines
            assert any(line.startswith('systemctl ') and ' reload ' in f' {line} ' for line in lines), lines
            checks['speech-apply-preserves-source-and-reloads-private-user-service'] = True

            # Dropdown selections commit the selected Speech Dispatcher tokens.
            wait_for(lambda: controls()['speech.module']['text'] == 'espeak-ng', 25)
            click(s, ipc, 'speech.module'); keys(s, 'End', 'Return')
            wait_for(lambda: controls()['speech.module']['text'] == 'piper', 10)
            click(s, ipc, 'speech.language'); keys(s, 'Down', 'Return')
            wait_for(lambda: controls()['speech.language']['text'] == 'de', 10)
            click(s, ipc, 'speech.voice_type'); keys(s, 'Home', 'Return')
            wait_for(lambda: controls()['speech.voice_type']['text'] == 'MALE1', 10)
            wait_for(lambda: controls()['speech.apply']['enabled'], 10)
            click(s, ipc, 'speech.apply')
            wait_for(lambda: 'DefaultModule "piper"' in user_config.read_text() and 'DefaultLanguage de' in user_config.read_text() and 'DefaultVoiceType "MALE1"' in user_config.read_text(), 25)
            wait_for(lambda: not controls()['speech.apply']['enabled'], 25)
            checks['speech-dropdowns-use-options-and-commit-selected-values'] = True

            click(s, ipc, 'speech.test')
            wait_for(lambda: 'completed successfully' in (controls().get('speech.test_status') or {}).get('text', '').lower(), 25)
            assert any(line == 'spd-say -w Pearl speech test.' for line in event_lines()), event_lines()
            checks['speech-test-uses-bounded-private-spd-say'] = True

            # External edit conflicts require Reload and never get overwritten.
            user_config.write_text('# external edit\nDefaultRate 77\n')
            user_config.chmod(0o600)
            click(s, ipc, 'speech.rate', fraction_x=.15)
            type_text(s, '30')
            keys(s, 'Tab')
            wait_for(lambda: controls()['speech.apply']['enabled'])
            click(s, ipc, 'speech.apply')
            wait_for(lambda: 'changed elsewhere' in (controls().get('speech.status') or {}).get('text', '').lower(), 25)
            assert user_config.read_text() == '# external edit\nDefaultRate 77\n'
            assert controls()['speech.reload']['enabled']
            click(s, ipc, 'speech.reload')
            wait_for(lambda: 'available' in (controls().get('speech.status') or {}).get('text', '').lower(), 25)
            try:
                wait_for(lambda: not controls()['speech.apply']['enabled'], 25)
            except TimeoutError:
                c = controls()
                raise AssertionError({k: v for k, v in c.items() if k.startswith('speech.')})
            assert controls()['speech.reload']['enabled']
            checks['speech-external-edit-conflict-and-explicit-reload'] = True

            fail_marker.write_text('1')
            click(s, ipc, 'speech.test')
            wait_for(lambda: 'fixture speech failure' in (controls().get('speech.test_status') or {}).get('text', '').lower(), 25)
            fail_marker.unlink()
            click(s, ipc, 'speech.reload')
            wait_for(lambda: 'available' in (controls().get('speech.status') or {}).get('text', '').lower(), 25)
            checks['speech-test-failure-reports-captured-error'] = True

            # Missing spd-say disables editing/testing and keeps the install hint.
            (fake_bin / 'spd-say').unlink()
            click(s, ipc, 'speech.reload')
            wait_for(lambda: controls()['speech.install_hint']['visible'], 25)
            hint = controls()['speech.install_hint']['text']
            assert 'Install speech-dispatcher and spd-say' in hint, hint
            assert not controls()['speech.rate']['enabled'] and not controls()['speech.test']['enabled']
            assert not controls()['speech.apply']['enabled']
            checks['speech-missing-tool-disables-controls-with-install-hint'] = True

            app.stop()
            clean(app, allowed_warnings=FRAME_WARNINGS)
            peer.close()
            shell.stop()
            clean(shell)
            ipc.close()
        report['status'] = 'passed'
    except Exception as error:
        report.update(status='failed', error=repr(error))
        raise
    finally:
        (args.output / 'report.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
