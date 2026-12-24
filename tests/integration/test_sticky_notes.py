#!/usr/bin/env python3
"""Sticky Notes manager/session wiring and standalone board host contracts."""
import argparse
import hashlib
import json
import os
import shutil
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
sys.path.insert(0, str(ROOT / 'tests/integration'))
from pearl_session import PrivateSession, fixture_prefix, wait_for
from test_surfaces import IPC, clean, ctl, status
from wayland_test_input import output_request, pointer_click, pointer_move, press_keys

APP_ID = 'org.aqueous.Pearl.StickyNotes'


def saved_document(store):
    try:
        return json.loads((store / 'notes.json').read_text())
    except (OSError, ValueError):
        return None


def saved_reminder(store, note_id):
    doc = saved_document(store)
    if not doc:
        return None
    return next((note.get('reminder') for note in doc.get('notes', []) if note.get('id') == note_id), None)


def wait_reminder(store, note_id, predicate, timeout=8):
    return wait_for(lambda: (lambda reminder: (reminder,) if predicate(reminder) else None)(saved_reminder(store, note_id)), timeout)[0]


def note_doc(note_id, body, *, due_at=None, color='yellow', output='', x=48, y=96):
    now = int(time.time())
    reminder = None if due_at is None else {'due_at': due_at, 'state': 'scheduled'}
    return {
        'id': note_id,
        'color': color,
        'pinned': False,
        'created_at': now - 60,
        'updated_at': now - 60,
        'geometry': {'output': output, 'x': x, 'y': y, 'w': 320, 'h': 280},
        'reminder': reminder,
        'body': body,
        'images': [],
    }


def write_export(path, notes):
    path.write_text(json.dumps({'format': 'pearlnotes', 'schema': 1, 'exported_at': int(time.time()), 'notes': notes, 'images': []}))
    return path


def session_state(s, ctl_bin):
    value = ctl(s, ctl_bin, 'session', 'status')['result']
    page = value['next_offset']
    while page is not None:
        more = ctl(s, ctl_bin, 'session', 'status', '--offset', str(page))['result']
        value['notifications']['records'].extend(more['notifications']['records'])
        value['media']['players'].extend(more['media']['players'])
        value['tray']['items'].extend(more['tray']['items'])
        page = more['next_offset']
    return value


def notification_ids(s, ctl_bin):
    return {record['id'] for record in session_state(s, ctl_bin)['notifications']['records']}


def wait_notification(s, ctl_bin, summary, before_ids, *, active=True, timeout=15):
    def found():
        for record in session_state(s, ctl_bin)['notifications']['records']:
            if record['id'] in before_ids or record['summary'] != summary:
                continue
            if active and not record['active']:
                continue
            return record
        return None
    return wait_for(found, timeout)


def scene_dot(s):
    result = s.run(['aqueousctl', 'scene', '--dot'], check=False)
    assert result.returncode == 0, result.stderr
    return result.stdout


def note_surface_count(s):
    return scene_dot(s).count('layer surface: pearl:notes')


def note_surfaces(s):
    return [line.strip() for line in scene_dot(s).splitlines() if 'layer surface: pearl:notes' in line]


def windows(ipc):
    return [entity for entity in ipc.state() if entity['kind'] == 'window']


def board_windows(ipc, app_id):
    return [window for window in windows(ipc) if window.get('title') == 'Sticky Notes' and window.get('app_id') == app_id]


def wait_board(ipc, app_id, present=True, timeout=10):
    if present:
        return wait_for(lambda: next(iter(board_windows(ipc, app_id)), None), timeout)
    wait_for(lambda: not board_windows(ipc, app_id), timeout)


def settled_preferences(s, ctl_bin):
    return wait_for(lambda: (lambda value: value if not value['busy'] else None)(ctl(s, ctl_bin, 'preferences', 'status')['result']))


def add_bar_widget(s, ctl_bin):
    current = settled_preferences(s, ctl_bin)
    preferences = current['preferences']
    right = preferences['bar']['groups']['right']
    if 'sticky_notes' not in right.split(','):
        preferences['bar']['groups']['right'] = right + ',sticky_notes'
    ctl(s, ctl_bin, 'preferences', 'apply', '--revision', str(current['revision']), '--text', json.dumps(preferences))
    result = wait_for(lambda: (lambda value: value if not value['busy'] and value['revision'] > current['revision'] else None)(ctl(s, ctl_bin, 'preferences', 'status')['result']))
    assert result['err'] is None, result


def lock_cycle(s, locker, ipc, action):
    locker.proc.stdin.write(action + '\n')
    locker.proc.stdin.flush()
    locker.expect('T00 event=' + ('locked' if action == 'lock' else 'unlocked'))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('pearl', 'ctl', 'notes', 'locker'):
        parser.add_argument('--' + name, type=Path, required=True)
    installed = Path('/usr/bin/aqueous')
    default_aqueous = None if fixture_prefix().exists() or not installed.is_file() else installed
    parser.add_argument('--aqueous', type=Path, default=default_aqueous)
    parser.add_argument('--output', type=Path, default=ROOT / 'artifacts/sticky-notes')
    args = parser.parse_args()
    for name in ('pearl', 'ctl', 'notes', 'locker', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    if args.aqueous:
        args.aqueous = args.aqueous.resolve()
    args.output.mkdir(parents=True, exist_ok=True)
    checks = {}
    report = {
        'status': 'running',
        'checks': checks,
        'binaries': {name: hashlib.sha256(getattr(args, name).read_bytes()).hexdigest() for name in ('pearl', 'ctl', 'notes', 'locker')},
    }
    prefix = fixture_prefix()
    tool_prefix = prefix if prefix.exists() else None
    try:
        with PrivateSession(args.output / 'session', aqueous=args.aqueous, tool_prefix=tool_prefix) as s:
            s.env['GSETTINGS_BACKEND'] = 'memory'
            bin_dir = s.base / 'bin'
            bin_dir.mkdir()
            shutil.copy2(args.ctl, bin_dir / 'pearlctl')
            shutil.copy2(args.notes, bin_dir / 'pearl-notes')
            ctl_bin = bin_dir / 'pearlctl'
            notes_bin = bin_dir / 'pearl-notes'
            s.env['PATH'] = str(bin_dir) + os.pathsep + s.env.get('PATH', '/usr/bin:/bin')
            apps = Path(s.env['XDG_DATA_HOME']) / 'applications'
            apps.mkdir(parents=True, exist_ok=True)
            shutil.copy2(
                ROOT / 'packaging/applications/org.aqueous.Pearl.StickyNotes.desktop',
                apps / f'{APP_ID}.desktop',
            )

            # Private login1/polkit authority keeps lifecycle active without touching the host system bus.
            s.env['DBUS_SYSTEM_BUS_ADDRESS'] = 'unix:path=' + str(s.runtime / 'system-bus')
            s.child('system-bus', ['dbus-daemon', '--session', '--nofork', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS']])
            wait_for(lambda: s.run(['busctl', '--address=' + s.env['DBUS_SYSTEM_BUS_ADDRESS'], 'list'], check=False).returncode == 0)
            s.env['PEARL_SECURITY_LOG'] = str(s.output / 'security.jsonl')
            Path(s.env['PEARL_SECURITY_LOG']).write_text('')
            s.env['PEARL_TEST_SESSION_DISCOVERY'] = 'direct'
            authority = s.child('authority', ['python3', str(ROOT / 'tests/fixtures/session_security.py')], input_pipe=True)
            authority.expect('event=ready')

            store = s.base / 'notes'
            store.mkdir()
            now = int(time.time())
            recovered = {
                'schema': 1,
                'notes': [
                    note_doc('a' * 32, '<p>First due reminder</p>', due_at=now - 5, color='pink'),
                    note_doc('b' * 32, '<p>Second due reminder</p>', due_at=now - 2, color='blue', y=400),
                ],
            }
            (store / 'notes.json').write_text(json.dumps(recovered))
            (store / 'notes.json.bak').write_bytes((store / 'notes.json').read_bytes())
            (store / 'notes.json').write_text('{not valid json')
            s.env['PEARL_NOTES_DIR'] = str(store)

            ipc = IPC(s)
            spool = s.runtime / 'pearl' / ipc.session / 'notes-spool'
            for directory in (s.runtime / 'pearl', s.runtime / 'pearl' / ipc.session, spool):
                directory.mkdir(mode=0o700, exist_ok=True)
                os.chmod(directory, 0o700)
            stale = spool / ('1' * 32)
            stale.write_text('stale')

            app = s.child('pearl', [args.pearl], G_DEBUG='fatal-warnings')
            app.expect('event=control-ready', timeout=20)
            wait_for(lambda: not stale.exists(), 8)
            checks['manager-startup-sweeps-stale-spool-and-holds-active-session'] = True

            add_bar_widget(s, ctl_bin)
            assert status(s, ctl_bin)['availability'] == 'ready'
            checks['manager-wires-opt-in-bar-widget-through-preferences'] = True

            # Catch-up coalescing from a recovered store: one notification for both due notes.
            catchup = wait_notification(s, ctl_bin, 'Sticky Notes', set())
            assert catchup['actions'] == 4 and catchup['toast'] and catchup['active'], catchup
            wait_reminder(store, 'a' * 32, lambda reminder: reminder is not None and reminder['state'] == 'fired')
            wait_reminder(store, 'b' * 32, lambda reminder: reminder is not None and reminder['state'] == 'fired')
            assert list(store.glob('notes.corrupt-*.json')), list(store.iterdir())
            assert status(s, ctl_bin)['notification']
            checks['manager-session-wiring-recovers-store-and-coalesces-catchup-reminders'] = True

            # Open on a coalesced reminder presents the board.
            ctl(s, ctl_bin, 'session', 'action', '--command', 'invoke', '--notification', str(catchup['id']), '--text', 'open')
            board = wait_board(ipc, 'pearl')
            wait_for(lambda: session_state(s, ctl_bin)['notifications']['active'] == 0, 5)
            wait_for(lambda: status(s, ctl_bin)['notification'] is False, 5)
            assert note_surface_count(s) >= 2, note_surfaces(s)
            checks['manager-wiring-reminder-open-presents-board-and-notes'] = True

            # The shell owns the store lock; explicit offline access is rejected with NotesBusy.
            offline = s.run([str(ctl_bin), 'notes', 'new', '--store', str(store), 'blocked'], check=False)
            assert offline.returncode == 4, (offline.returncode, offline.stdout, offline.stderr)
            assert json.loads(offline.stdout)['err']['code'] == 'NotesBusy'
            checks['manager-service-sole-writer-locks-store'] = True

            # Live routed new/open/board and recovery warning summary.
            routed = ctl(s, ctl_bin, 'notes', 'new', 'Routed note', '--color', 'pink')
            routed_id = routed['result']['id']
            assert routed['result']['summary']['warning'] is True, routed
            wait_for(lambda: any(note['id'] == routed_id for note in saved_document(store)['notes']), 5)
            wait_for(lambda: note_surface_count(s) >= 3, 5)

            window_close = board_windows(ipc, 'pearl')[0]
            ipc.call('command', action='window.close', fields={'id': window_close['id']})
            wait_board(ipc, 'pearl', present=False)
            opened_board = ctl(s, ctl_bin, 'notes', 'board')
            assert opened_board['result'] == {'opened': True}
            wait_board(ipc, 'pearl')
            opened = ctl(s, ctl_bin, 'notes', 'open', routed_id)
            assert opened['result'] == {'opened': 'note', 'id': routed_id}
            assert board_windows(ipc, 'pearl'), 'board stays open while opening a note'
            checks['manager-control-routing-new-open-board-and-recovery-summary'] = True

            # Large new and import payloads travel by one-shot spool and leave nothing behind.
            large_text = 'spooled text ' * 800
            large = ctl(s, ctl_bin, 'notes', 'new', large_text)
            assert len(large_text) > 8192 and large['result']['id']
            wait_for(lambda: not any(spool.iterdir()), 5)
            import_file = write_export(s.base / 'import.json', [note_doc('e' * 32, '<p>Imported through spool</p>', color='green')])
            imported = ctl(s, ctl_bin, 'notes', 'import', str(import_file))
            assert imported['result']['added'] == 1 and imported['result']['total'] >= 4, imported
            wait_for(lambda: not any(spool.iterdir()), 5)
            checks['manager-live-spool-staging-consumption-and-cleanup'] = True

            # Output hot-unplug re-homes a note on the secondary output and persists it.
            outputs = status(s, ctl_bin)['outputs']
            assert len(outputs) == 2, outputs
            secondary = next(output for output in outputs if output['id'] != outputs[0]['id'])
            primary = next(output for output in outputs if output['id'] != secondary['id'])
            placed = ctl(s, ctl_bin, 'notes', 'new', 'Secondary output note', '--output', secondary['connector'])
            placed_id = placed['result']['id']
            wait_for(lambda: next((note['geometry']['output'] for note in saved_document(store)['notes'] if note['id'] == placed_id), '') == secondary['connector'], 5)
            reply = output_request(s, {'op': 'set', 'changes': [{'name': secondary['connector'], 'enabled': False}]})
            assert reply.get('ok') and reply.get('applied') == 1 and not reply.get('rejected'), reply
            wait_for(lambda: len(status(s, ctl_bin)['outputs']) == 1, 10)
            wait_for(lambda: next((note['geometry']['output'] for note in saved_document(store)['notes'] if note['id'] == placed_id), '') == primary['connector'], 10)
            reply = output_request(s, {'op': 'set', 'changes': [{'name': secondary['connector'], 'enabled': True}]})
            assert reply.get('ok') and reply.get('applied') == 1 and not reply.get('rejected'), reply
            wait_for(lambda: len(status(s, ctl_bin)['outputs']) == 2, 10)
            assert next(note['geometry']['output'] for note in saved_document(store)['notes'] if note['id'] == placed_id) == primary['connector']
            checks['output-hot-unplug-rehomes-and-persists-note-geometry'] = True

            # Lock hides board/note surfaces, rejects mutations and defers due reminders.
            locker = s.child('locker', [args.locker], input_pipe=True, PEARL_T00_ISOLATED='1', WLR_BACKENDS='headless', PEARL_T00_MODE='plain')
            locker.expect('T00 event=ready')
            deferred_id = 'f' * 32
            deferred_due = int(time.time()) + 5
            lock_file = write_export(s.base / 'deferred.json', [note_doc(deferred_id, '<p>Deferred until unlock</p>', due_at=deferred_due, color='purple')])
            ctl(s, ctl_bin, 'notes', 'import', str(lock_file))
            before_lock_notifications = notification_ids(s, ctl_bin)
            wait_board(ipc, 'pearl')
            assert note_surface_count(s) >= 4
            lock_cycle(s, locker, ipc, 'lock')
            wait_for(lambda: next(entity for entity in ipc.state() if entity['kind'] == 'session')['locked'])
            wait_board(ipc, 'pearl', present=False)
            wait_for(lambda: note_surface_count(s) == 0, 5)
            locked_new = s.run([str(ctl_bin), 'notes', 'new', 'blocked while locked'], check=False)
            assert locked_new.returncode == 4 and json.loads(locked_new.stdout)['err']['code'] == 'Locked'
            time.sleep(max(0, deferred_due + 0.5 - time.time()))
            assert saved_reminder(store, deferred_id)['state'] == 'scheduled', saved_reminder(store, deferred_id)
            assert notification_ids(s, ctl_bin) == before_lock_notifications
            lock_cycle(s, locker, ipc, 'unlock')
            wait_for(lambda: not next(entity for entity in ipc.state() if entity['kind'] == 'session')['locked'])
            wait_board(ipc, 'pearl')
            wait_for(lambda: note_surface_count(s) >= 4, 5)
            unlocked_reminder = wait_notification(s, ctl_bin, 'Sticky Notes reminder', before_lock_notifications)
            assert unlocked_reminder['actions'] == 4 and unlocked_reminder['toast'], unlocked_reminder
            wait_reminder(store, deferred_id, lambda reminder: reminder is not None and reminder['state'] == 'fired')
            checks['manager-lock-hides-surfaces-blocks-mutations-and-defers-reminders'] = True
            locker.proc.stdin.write('quit\n')
            locker.proc.stdin.flush()
            clean(locker)

            # A board hidden before locking stays hidden after unlock.
            ipc.call('command', action='window.close', fields={'id': board_windows(ipc, 'pearl')[0]['id']})
            wait_board(ipc, 'pearl', present=False)
            locker = s.child('locker-hidden-board', [args.locker], input_pipe=True, PEARL_T00_ISOLATED='1', WLR_BACKENDS='headless', PEARL_T00_MODE='plain')
            locker.expect('T00 event=ready')
            lock_cycle(s, locker, ipc, 'lock')
            wait_for(lambda: next(entity for entity in ipc.state() if entity['kind'] == 'session')['locked'])
            lock_cycle(s, locker, ipc, 'unlock')
            wait_for(lambda: not next(entity for entity in ipc.state() if entity['kind'] == 'session')['locked'])
            time.sleep(.6)
            assert not board_windows(ipc, 'pearl')
            assert note_surface_count(s) >= 4
            locker.proc.stdin.write('quit\n')
            locker.proc.stdin.flush()
            clean(locker)
            checks['manager-unlock-restores-only-previously-visible-surfaces'] = True

            # Toast lifetime and reminder actions: snooze, dismiss, and DND suppression without replay.
            snooze_id = '9' * 32
            snooze_file = write_export(s.base / 'snooze.json', [note_doc(snooze_id, '<p>Snooze action</p>', due_at=int(time.time()) + 1, color='peach')])
            before_snooze = notification_ids(s, ctl_bin)
            ctl(s, ctl_bin, 'notes', 'import', str(snooze_file))
            snooze_record = wait_notification(s, ctl_bin, 'Sticky Notes reminder', before_snooze)
            assert snooze_record['actions'] == 4 and status(s, ctl_bin)['notification']
            ctl(s, ctl_bin, 'session', 'action', '--command', 'invoke', '--notification', str(snooze_record['id']), '--text', 'snooze-short')
            wait_reminder(store, snooze_id, lambda reminder: reminder is not None and reminder['state'] == 'snoozed' and reminder['due_at'] > int(time.time()) + 500)
            wait_for(lambda: status(s, ctl_bin)['notification'] is False, 5)
            assert not next(record for record in session_state(s, ctl_bin)['notifications']['records'] if record['id'] == snooze_record['id'])['active']
            checks['manager-reminder-action-snooze-reschedules-and-closes-record'] = True

            toast_id = '8' * 32
            toast_file = write_export(s.base / 'toast.json', [note_doc(toast_id, '<p>Toast timing</p>', due_at=int(time.time()) + 1, color='slate')])
            before_toast = notification_ids(s, ctl_bin)
            ctl(s, ctl_bin, 'notes', 'import', str(toast_file))
            toast_record = wait_notification(s, ctl_bin, 'Sticky Notes reminder', before_toast)
            assert toast_record['toast'] and status(s, ctl_bin)['notification']
            wait_for(lambda: not next(record for record in session_state(s, ctl_bin)['notifications']['records'] if record['id'] == toast_record['id'])['toast'], 12)
            wait_for(lambda: status(s, ctl_bin)['notification'] is False, 5)
            assert next(record for record in session_state(s, ctl_bin)['notifications']['records'] if record['id'] == toast_record['id'])['active']
            ctl(s, ctl_bin, 'session', 'action', '--command', 'dismiss', '--notification', str(toast_record['id']))
            checks['manager-reminder-toast-expires-while-notification-stays-listed'] = True

            dismiss_id = '7' * 32
            dismiss_file = write_export(s.base / 'dismiss.json', [note_doc(dismiss_id, '<p>Dismiss action</p>', due_at=int(time.time()) + 1, color='yellow')])
            before_dismiss = notification_ids(s, ctl_bin)
            ctl(s, ctl_bin, 'notes', 'import', str(dismiss_file))
            dismiss_record = wait_notification(s, ctl_bin, 'Sticky Notes reminder', before_dismiss)
            ctl(s, ctl_bin, 'session', 'action', '--command', 'invoke', '--notification', str(dismiss_record['id']), '--text', 'dismiss')
            wait_reminder(store, dismiss_id, lambda reminder: reminder is None)
            assert not next(record for record in session_state(s, ctl_bin)['notifications']['records'] if record['id'] == dismiss_record['id'])['active']
            checks['manager-reminder-action-dismiss-clears-reminder'] = True

            ctl(s, ctl_bin, 'session', 'action', '--command', 'dnd_on')
            dnd_id = '6' * 32
            dnd_file = write_export(s.base / 'dnd.json', [note_doc(dnd_id, '<p>Quiet reminder</p>', due_at=int(time.time()) + 1, color='pink')])
            before_dnd = notification_ids(s, ctl_bin)
            ctl(s, ctl_bin, 'notes', 'import', str(dnd_file))
            dnd_record = wait_notification(s, ctl_bin, 'Sticky Notes reminder', before_dnd)
            assert dnd_record['toast'] is False and dnd_record['active']
            time.sleep(.5)
            assert status(s, ctl_bin)['notification'] is False
            wait_reminder(store, dnd_id, lambda reminder: reminder is not None and reminder['state'] == 'fired')
            ctl(s, ctl_bin, 'session', 'action', '--command', 'dnd_off')
            time.sleep(.5)
            assert status(s, ctl_bin)['notification'] is False
            wait_for(lambda: not next(record for record in session_state(s, ctl_bin)['notifications']['records'] if record['id'] == dnd_record['id'])['toast'], 2)
            ctl(s, ctl_bin, 'session', 'action', '--command', 'dismiss', '--notification', str(dnd_record['id']))
            checks['manager-dnd-suppresses-toast-without-replay'] = True

            # Desktop entry launch through the live shell opens the shell board.
            gtk_launch = s.child('gtk-launch', ['gtk-launch', APP_ID])
            wait_board(ipc, 'pearl')
            assert gtk_launch.wait(timeout=5) == 0
            checks['desktop-entry-launch-routes-board-through-shell'] = True

            ctl(s, ctl_bin, 'quit')
            clean(app, allowed_warnings=('GtkLabel',))
            checks['shell-quits-cleanly-releasing-store-lock'] = True

            # Standalone host startup through the desktop entry, close and lock release.
            standalone_store = s.base / 'standalone-notes'
            s.env['PEARL_NOTES_DIR'] = str(standalone_store)
            s.child('desktop-standalone', ['gtk-launch', APP_ID])
            standalone_board = wait_board(ipc, APP_ID, timeout=15)
            assert standalone_board['title'] == 'Sticky Notes'
            geometry = standalone_board['geometry']
            pointer_move(s, geometry['x'] + geometry['width'] / 2, geometry['y'] + geometry['height'] / 2)
            pointer_click(s)
            time.sleep(.2)
            press_keys(s, 'Escape')
            wait_board(ipc, APP_ID, present=False, timeout=10)
            def bus_name_gone():
                result = s.run(['busctl', '--address=' + s.env['DBUS_SESSION_BUS_ADDRESS'], 'status', APP_ID], check=False)
                return result.returncode != 0
            wait_for(bus_name_gone, 10)
            offline = ctl(s, ctl_bin, 'notes', 'new', '--store', str(standalone_store), 'offline after standalone')
            assert offline['result']['id']
            checks['desktop-entry-launch-standalone-startup-close-and-lock-release'] = True

            # Direct standalone host: single instance forwarding and store mismatch rejection.
            standalone_store2 = s.base / 'standalone-forward'
            s.env['PEARL_NOTES_DIR'] = str(standalone_store2)
            host = s.child('notes-host', [notes_bin, '--board', '--store', str(standalone_store2)], G_DEBUG='fatal-warnings')
            wait_board(ipc, APP_ID, timeout=15)
            forwarded_new = s.run([notes_bin, '--new', '--text', 'Forwarded note', '--color', 'green', '--store', str(standalone_store2)])
            forwarded = json.loads(forwarded_new.stdout)
            assert forwarded['ok'] and forwarded['result']['id'], forwarded
            forwarded_id = forwarded['result']['id']
            cli_forwarded = ctl(s, ctl_bin, 'notes', 'new', '--store', str(standalone_store2), 'CLI forwarded')
            wait_for(lambda: sum(note['id'] == cli_forwarded['result']['id'] for note in saved_document(standalone_store2)['notes']) == 1, 5)
            import_file2 = write_export(s.base / 'standalone-import.json', [note_doc('5' * 32, '<p>Standalone import</p>', color='blue')])
            forwarded_import = ctl(s, ctl_bin, 'notes', 'import', '--store', str(standalone_store2), str(import_file2))
            assert forwarded_import['result']['added'] == 1, forwarded_import
            other_store = s.base / 'other-notes'
            mismatch = s.run([notes_bin, '--board', '--store', str(other_store)], check=False)
            assert mismatch.returncode == 4, (mismatch.returncode, mismatch.stdout, mismatch.stderr)
            assert json.loads(mismatch.stdout)['err']['code'] == 'StoreMismatch', mismatch.stdout
            assert 'already open for a different store' in mismatch.stderr, mismatch.stderr
            assert not other_store.exists()
            opened = s.run([notes_bin, '--board', '--store', str(standalone_store2), '--open', forwarded_id], check=False)
            assert opened.returncode == 0, (opened.returncode, opened.stdout, opened.stderr)
            wait_for(lambda: note_surface_count(s) >= 1, 5)
            # Hiding the board while a note remains visible keeps the host resident and reopenable.
            ipc.call('command', action='window.close', fields={'id': wait_board(ipc, APP_ID)['id']})
            wait_board(ipc, APP_ID, present=False)
            assert host.proc.poll() is None
            reopened = s.run([notes_bin, '--board', '--store', str(standalone_store2)], check=False)
            assert reopened.returncode == 0, (reopened.returncode, reopened.stdout, reopened.stderr)
            wait_board(ipc, APP_ID)
            assert host.proc.poll() is None
            host.stop()
            checks['standalone-single-instance-forwarding-open-board-and-store-mismatch'] = True

            report['status'] = 'passed'
    except Exception as error:
        report.update(status='failed', error=repr(error))
        raise
    finally:
        (args.output / 'results.json').write_text(json.dumps(report, indent=2) + '\n')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
