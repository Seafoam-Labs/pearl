#!/usr/bin/env python3
"""Native context menus, target identities and operations in an isolated session."""
import argparse, configparser, hashlib, json, os, sys, tarfile, time
from pathlib import Path
PROJECT = Path(__file__).resolve().parents[1]
PEARL = PROJECT.parents[1]
sys.path[:0] = [str(PEARL / 'scripts'), str(PEARL / 'tests/integration')]
from pearl_session import PrivateSession, wait_for, fixture_prefix
from test_surfaces import IPC

def main():
    p = argparse.ArgumentParser()
    p.add_argument('--binary', type=Path, required=True)
    p.add_argument('--output', type=Path, default=PROJECT / 'artifacts/context-menus/native')
    args = p.parse_args()
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    report = {'status': 'running', 'checks': [], 'binary_sha256': hashlib.sha256(args.binary.read_bytes()).hexdigest()}
    try:
        with PrivateSession(output / 'session', tool_prefix=fixture_prefix()) as s:
            s.env['GSETTINGS_BACKEND'] = 'memory'
            s.env['GVFS_REMOTE_VOLUME_MONITOR_IGNORE'] = '1'
            s.child('gvfs', ['/usr/lib/gvfsd', '--no-fuse'])
            s.child('gvfs-metadata', ['/usr/lib/gvfsd-metadata'])
            wait_for(lambda: 'true' in s.run(['gdbus', 'call', '--session', '--dest', 'org.freedesktop.DBus', '--object-path', '/org/freedesktop/DBus', '--method', 'org.freedesktop.DBus.NameHasOwner', 'org.gtk.vfs.Daemon']).stdout)
            wait_for(lambda: 'true' in s.run(['gdbus', 'call', '--session', '--dest', 'org.freedesktop.DBus', '--object-path', '/org/freedesktop/DBus', '--method', 'org.freedesktop.DBus.NameHasOwner', 'org.gtk.vfs.Metadata']).stdout)
            ipc = IPC(s)
            display = next(iter(ipc.outputs().values()))
            s.run(['wlr-randr', '--output', display['name'], '--custom-mode', '1600x1100@60Hz'])
            home = Path(s.env['HOME'])
            source = home / 'Source'
            dest = home / 'Destination'
            source.mkdir()
            dest.mkdir()
            (source / 'one.txt').write_text('original bytes\n')
            (source / 'two.txt').write_text('second\n')
            (source / 'Folder').mkdir()
            (source / 'Folder/nested.txt').write_text('recursive\n')
            (source / 'Folder/loop').symlink_to('.')
            rules = Path(s.env['XDG_CONFIG_HOME']) / 'aqueous/rules.toml'
            rules.write_text('[[window]]\napp_id = "org.aqueous.Phyto"\nfloating = true\nwidth = 1180\nheight = 760\n')
            ipc.call('command', action='session.reload', fields={})
            templates = home / 'Templates'
            templates.mkdir()
            (templates / 'Letter.txt').write_text('Template content')
            (Path(s.env['XDG_CONFIG_HOME']) / 'user-dirs.dirs').write_text('XDG_TEMPLATES_DIR="$HOME/Templates"\n')
            providers = Path(s.env['XDG_DATA_HOME']) / 'phyto/actions'
            providers.mkdir(parents=True)
            record = home / 'provider-argv.json'
            script = home / 'record.py'
            script.write_text('import json,sys\nfrom pathlib import Path\nPath(' + repr(str(record)) + ').write_text(json.dumps(sys.argv[1:]))\n')
            (providers / 'record.action').write_text('[Phyto Action]\nName=Record arguments\nExec=/usr/bin/python3 "' + str(script) + '" %F\nSelection=single\n')
            (providers / 'unavailable.action').write_text('[Phyto Action]\nName=Unavailable provider\nExec=phyto-test-missing-executable %F\nSelection=single\n')
            app = s.child('phyto-context', [args.binary.resolve(), source], G_DEBUG='fatal-warnings')

            def windows():
                return [w for w in ipc.state() if w['kind'] == 'window' and w.get('app_id') == 'org.aqueous.Phyto']
            win = wait_for(lambda: next(iter(windows()), None))
            ipc.call('command', action='window.activate', fields={'id': win['id']})

            def key(k, *mods):
                cmd = ['wtype', '-s', '80']
                for m in mods:
                    cmd += ['-M', m]
                cmd += ['-k', k]
                for m in reversed(mods):
                    cmd += ['-m', m]
                s.run(cmd)

            def text(t):
                s.run(['wtype', '-s', '100', '--', str(t)])

            def probe():
                assert app.proc.poll() is None, app.lines[-10:]
                start = len(app.lines)
                key('F12')
                return json.loads(wait_for(lambda: next((x.removeprefix('PHYTO_PROBE ') for x in app.lines[start:] if x.startswith('PHYTO_PROBE ')), None), timeout=5))

            def settled():
                return wait_for(lambda: v if not (v := probe())['loading'] and v['write_capable'] else False)

            def navigate(path):
                key('l', 'ctrl')
                text(path)
                key('Return')
                return settled()

            def click(label, kind='file', button='left', menu=False):
                v = probe()
                row = next((x for x in v['widgets'] if x['label'] == label and (x['menu'] if menu else x['kind'] == kind and (not x['menu']))))
                rect = windows()[0]['geometry']
                s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
                s.run(['wlrctl', 'pointer', 'move', str(round(rect['x'] + row['x'] + row['width'] / 2)), str(round(rect['y'] + row['y'] + row['height'] / 2))])
                s.run(['wlrctl', 'pointer', 'click', button])
                time.sleep(0.15)

            def capture(name):
                rect = windows()[0]['geometry']
                s.run(['grim', '-g', f"{rect['x']},{rect['y']} {rect['width']}x{rect['height']}", output / (name + '.png')])

            def archive_names(path):
                try:
                    with tarfile.open(path) as t:
                        return t.getnames()
                except Exception:
                    return None

            def archive_bytes(path, name):
                try:
                    with tarfile.open(path) as t:
                        member = t.extractfile(name)
                        return member.read() if member else None
                except Exception:
                    return None

            def detail_size():
                v = probe()['widgets']
                for i, w in enumerate(v[:-1]):
                    if w['label'] == 'Size' and w['kind'] == 'label' and not w['menu']:
                        return v[i + 1]['label']
                return None

            def spawned_writer_settled():
                # The coalesced post-spawn refresh lands ~500ms after the
                # action; let it fire and finish before opening another menu
                # (a refresh closes open menus and drops the selection).
                time.sleep(0.6)
                wait_for(lambda: not probe()['loading'])

            def dialog_click(title, label):
                row = next(x for x in probe()['operation_dialog_widgets'] if x['label'] == label)
                rect = next(w['geometry'] for w in ipc.state() if w['kind'] == 'window' and w.get('title') == title)
                s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
                s.run(['wlrctl', 'pointer', 'move', str(round(rect['x'] + row['x'] + row['width'] / 2)), str(round(rect['y'] + row['y'] + row['height'] / 2))])
                s.run(['wlrctl', 'pointer', 'click', 'left'])
                time.sleep(0.15)

            def expect_text_clipboard(expected):
                wait_for(lambda: s.run(['wl-paste', '--no-newline'], check=False).stdout == expected)
                wait_for(lambda: (v := probe())['clipboard_count'] == 0 and not v['clipboard_cut'])
                formats = s.run(['wl-paste', '--list-types']).stdout.splitlines()
                assert 'x-special/gnome-copied-files' not in formats and 'text/uri-list' not in formats, formats

            def expect_file_clipboard(paths, cut=False):
                expected = '\n'.join(str(p) for p in paths)
                wait_for(lambda: s.run(['wl-paste', '--no-newline'], check=False).stdout == expected)
                formats = s.run(['wl-paste', '--list-types']).stdout.splitlines()
                assert 'text/plain' in formats and 'text/plain;charset=utf-8' in formats, formats
                assert 'text/uri-list' in formats and 'x-special/gnome-copied-files' in formats, formats
                uris = s.run(['wl-paste', '--type', 'text/uri-list', '--no-newline']).stdout.splitlines()
                assert uris == [p.as_uri() for p in paths], uris
                special = s.run(['wl-paste', '--type', 'x-special/gnome-copied-files', '--no-newline']).stdout.splitlines()
                assert special == [('cut' if cut else 'copy')] + [p.as_uri() for p in paths], special

            def passed(label):
                report['checks'].append(label)
                print('PASS', label, flush=True)
            settled()
            click('one.txt')
            key('c', 'ctrl')
            wait_for(lambda: probe()['clipboard_count'] == 1)
            expect_file_clipboard([source / 'one.txt'])
            navigate(dest)
            key('v', 'ctrl')
            time.sleep(0.5)
            wait_for(lambda: (dest / 'one.txt').exists())
            wait_for(lambda: not probe()['busy'])
            assert (dest / 'one.txt').read_bytes() == (source / 'one.txt').read_bytes()
            passed('System clipboard and explicit-destination copy')
            key('z', 'ctrl')
            wait_for(lambda: not (dest / 'one.txt').exists())
            key('z', 'ctrl', 'shift')
            wait_for(lambda: (dest / 'one.txt').exists())
            passed('Copy undo and redo')
            navigate(source)
            click('one.txt', button='right')
            v = probe()
            assert v['context_open'] and v['context_count'] == 1
            capture('file-menu-dark')
            key('Escape')
            assert not probe()['context_open']
            key('F10', 'shift')
            assert probe()['context_open']
            key('Escape')
            passed('Secondary-click and keyboard context menu')
            click('one.txt', button='right')
            click('Copy path', menu=True)
            expect_text_clipboard(str(source / 'one.txt'))
            click('one.txt', button='right')
            click('Copy name', menu=True)
            expect_text_clipboard('one.txt')
            passed('Copy path and Copy name use plain text for the captured file')
            click('one.txt')
            key('a', 'ctrl')
            v = probe()
            assert v['selected'] == 3
            click('two.txt', button='right')
            v = probe()
            assert v['context_count'] == 3
            capture('multiple-selection')
            click('Copy path', menu=True)
            expect_text_clipboard('\n'.join(str(source / name) for name in ('Folder', 'one.txt', 'two.txt')))
            click('two.txt', button='right')
            click('Copy name', menu=True)
            expect_text_clipboard('Folder\none.txt\ntwo.txt')
            passed('Copy path and Copy name preserve multi-selection in view order')
            key('c', 'ctrl')
            wait_for(lambda: probe()['clipboard_count'] == 3)
            expect_file_clipboard([source / name for name in ('Folder', 'one.txt', 'two.txt')])
            navigate(dest)
            key('v', 'ctrl')
            time.sleep(0.5)
            wait_for(lambda: any((w.get('title') == 'A file with this name already exists' for w in ipc.state())))
            key('Return')
            wait_for(lambda: (dest / 'Folder/nested.txt').exists() and (dest / 'two.txt').exists())
            wait_for(lambda: not probe()['busy'])
            assert (dest / 'Folder/loop').is_symlink()
            passed('Preserved multi-selection, recursive batch copy and collision Skip')
            (source / 'one.txt').write_text('replacement bytes\n')
            navigate(source)
            click('one.txt')
            key('c', 'ctrl')
            wait_for(lambda: probe()['clipboard_count'] == 1)
            navigate(dest)
            key('v', 'ctrl')
            conflict_title = 'A file with this name already exists'
            wait_for(lambda: any((w.get('title') == conflict_title for w in ipc.state())))
            choices = probe()['operation_dialog_widgets']
            labels = [w['label'] for w in choices]
            assert 'Skip' in labels and 'Replace' in labels and 'Keep both' in labels
            assert any(('to Trash first' in w['label'] for w in choices))
            assert (dest / 'one.txt').read_text() == 'original bytes\n'
            s.run(['grim', '-o', display['name'], output / 'conflict-replace.png'])
            dialog_click(conflict_title, 'Replace')
            wait_for(lambda: (dest / 'one.txt').read_text() == 'replacement bytes\n')
            wait_for(lambda: not probe()['busy'])
            assert '1 replaced' in probe()['operation_result']
            assert (source / 'one.txt').read_text() == 'replacement bytes\n'
            trash_files = Path(s.env['XDG_DATA_HOME']) / 'Trash' / 'files'
            assert any((p.name == 'one.txt' and p.read_text() == 'original bytes\n' for p in trash_files.iterdir()))
            passed('Collision Replace overwrites only after moving the previous item to Trash')
            click('Folder')
            key('c', 'ctrl')
            wait_for(lambda: probe()['clipboard_count'] == 1)
            key('v', 'ctrl')
            wait_for(lambda: (dest / 'Folder (2)').is_dir())
            wait_for(lambda: not probe()['busy'])
            assert (dest / 'Folder (2)/nested.txt').read_text() == 'recursive\n'
            assert (dest / 'Folder/nested.txt').read_text() == 'recursive\n'
            passed('Duplicate paste into the source folder creates a numbered copy')
            navigate(source)
            key('2', 'ctrl')
            click('two.txt', button='right')
            assert probe()['context_count'] == 1
            capture('list-menu')
            key('Escape')
            click('two.txt')
            key('x', 'ctrl')
            wait_for(lambda: probe()['clipboard_cut'])
            target = home / 'Moved'
            target.mkdir()
            navigate(target)
            key('v', 'ctrl')
            wait_for(lambda: (target / 'two.txt').exists() and (not (source / 'two.txt').exists()))
            wait_for(lambda: not probe()['busy'])
            passed('Cut/paste moves sources only after successful transfer')
            key('z', 'ctrl')
            wait_for(lambda: (source / 'two.txt').exists() and (not (target / 'two.txt').exists()))
            passed('Move undo restores the original path')
            navigate(source)
            key('1', 'ctrl')
            click('Folder', button='right')
            capture('folder-menu')
            key('Escape')
            click('two.txt')
            key('c', 'ctrl')
            wait_for(lambda: probe()['clipboard_count'] == 1)
            click('Folder', button='right')
            click('Paste into folder', menu=True)
            wait_for(lambda: (source / 'Folder/two.txt').exists())
            wait_for(lambda: not probe()['busy'])
            passed('Paste into folder uses the clicked destination')
            assert probe()['details']
            click('Folder')
            old_size = wait_for(lambda: v if (v := detail_size()) not in (None, 'Calculating…', 'Unavailable') else False)
            (source / 'Folder/external.bin').write_bytes(b'x' * 4096)
            wait_for(lambda: (v := detail_size()) not in (None, old_size, 'Calculating…', 'Unavailable'))
            passed('Details pane re-measures a selected folder after external changes')
            count_before = probe()['count']
            click('one.txt', button='right')
            click('Send to tar.xz', menu=True)
            wait_for(lambda: archive_names(source / 'one.txt.tar.xz') == ['one.txt'])
            wait_for(lambda: archive_bytes(source / 'one.txt.tar.xz', 'one.txt') == (source / 'one.txt').read_bytes())
            wait_for(lambda: any(w['label'] == 'one.txt.tar.xz' and w['kind'] == 'file' for w in probe()['widgets']))
            assert probe()['count'] == count_before + 1
            passed('Send to tar.xz archive appears in the listing without a manual refresh')
            spawned_writer_settled()
            # The incremental refresh must keep the prior selection (a wholesale
            # reload would drop it) and re-bind the new archive with its final
            # on-disk size rather than the creation-time size the monitor saw.
            assert probe()['selected'] == 1
            click('one.txt.tar.xz')
            archive_size = (source / 'one.txt.tar.xz').stat().st_size
            wait_for(lambda: detail_size() not in (None, '0 bytes', 'Unavailable', 'Calculating…'))
            if archive_size < 1024:
                assert detail_size() == f'{archive_size} bytes', detail_size()
            passed('Send to tar.xz refresh updates the archive size and keeps the selection')
            click('one.txt', button='right')
            click('Send to tar.xz', menu=True)
            wait_for(lambda: archive_names(source / 'one.txt (2).tar.xz') == ['one.txt'])
            spawned_writer_settled()
            click('Folder', button='right')
            click('Send to tar.xz', menu=True)
            wait_for(lambda: 'Folder/nested.txt' in (archive_names(source / 'Folder.tar.xz') or []))
            spawned_writer_settled()
            passed('Send to tar.xz writes numbered compressed archives beside the selection')
            rect = windows()[0]['geometry']
            s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
            s.run(['wlrctl', 'pointer', 'move', str(rect['x'] + 700), str(rect['y'] + 620)])
            s.run(['wlrctl', 'pointer', 'click', 'right'])
            v = probe()
            assert v['context_kind'] == 'background' and v['selected'] == 0
            capture('background-menu')
            click('New folder…', menu=True)
            text('Created from menu')
            key('Return')
            wait_for(lambda: (source / 'Created from menu').is_dir())
            wait_for(lambda: not probe()['busy'])
            passed('Background menu clears selection and creates a folder')
            navigate(source / 'Created from menu')
            rect = windows()[0]['geometry']
            s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
            s.run(['wlrctl', 'pointer', 'move', str(rect['x'] + 700), str(rect['y'] + 620)])
            s.run(['wlrctl', 'pointer', 'click', 'right'])
            click('New document', menu=True)
            click('Letter.txt', menu=True)
            wait_for(lambda: (source / 'Created from menu/Letter.txt').exists())
            wait_for(lambda: not probe()['busy'])
            assert (source / 'Created from menu/Letter.txt').read_text() == 'Template content'
            passed('New document template uses the captured destination and preserves content')
            navigate(source)
            click('Folder', button='right')
            click('Add bookmark', menu=True)
            config = Path(s.env['XDG_CONFIG_HOME']) / 'phyto/preferences.ini'
            wait_for(lambda: config.exists() and (source / 'Folder').as_uri() in config.read_text())
            passed('Folder bookmark is persisted')
            interop = home / 'External files'
            interop.mkdir()
            odd = interop / "spaces ü ' $(not-a-command).txt"
            odd.write_text('clipboard interop')
            clipboard = s.child('clipboard', ['wl-copy', '--foreground', '--type', 'x-special/gnome-copied-files'], input_pipe=True)
            clipboard.proc.stdin.write('copy\n' + odd.as_uri() + '\n')
            clipboard.proc.stdin.close()
            wait_for(lambda: odd.as_uri() in s.run(['wl-paste', '--type', 'x-special/gnome-copied-files']).stdout)
            external = home / 'External destination'
            external.mkdir()
            navigate(external)
            wait_for(lambda: probe()['clipboard_count'] == 1)
            key('v', 'ctrl')
            wait_for(lambda: (external / odd.name).exists())
            wait_for(lambda: not probe()['busy'])
            assert (external / odd.name).read_bytes() == odd.read_bytes()
            click(odd.name)
            key('x', 'ctrl')
            wait_for(lambda: probe()['clipboard_cut'])
            expect_file_clipboard([external / odd.name], cut=True)
            from urllib.parse import unquote, urlsplit
            payload = s.run(['wl-paste', '--type', 'x-special/gnome-copied-files']).stdout.splitlines()
            assert payload[0] == 'cut' and unquote(urlsplit(payload[1]).path) == str(external / odd.name)
            report['clipboard_formats'] = s.run(['wl-paste', '--list-types']).stdout.splitlines()
            passed('Cross-process clipboard copy and exported Cut intent preserve quoted Unicode filenames')
            click(odd.name, button='right')
            click('Copy path', menu=True)
            expect_text_clipboard(str(external / odd.name))
            click(odd.name, button='right')
            click('Copy name', menu=True)
            expect_text_clipboard(odd.name)
            passed('Text clipboard preserves literal Unicode and spaces and replaces Cut intent')
            navigate(external)
            click(odd.name, button='right')
            assert not any((w['label'] == 'Unavailable provider' for w in probe()['widgets']))
            click('Record arguments', menu=True)
            wait_for(record.exists)
            assert json.loads(record.read_text()) == [str(external / odd.name)]
            passed('Installed custom provider receives literal Unicode and shell-metacharacter arguments')
            navigate(source)
            trash_file = source / 'Trash fixture.txt'
            trash_file.write_text('recover me')
            wait_for(lambda: any((w['label'] == trash_file.name for w in probe()['widgets'])))
            click(trash_file.name, button='right')
            click('Move to Trash…', menu=True)
            key('Return')
            assert trash_file.exists()
            click(trash_file.name, button='right')
            click('Move to Trash…', menu=True)
            key('Tab')
            key('Return')
            wait_for(lambda: not trash_file.exists())
            wait_for(lambda: not probe()['busy'])
            key('l', 'ctrl')
            text('trash:///')
            key('Return')
            wait_for(lambda: not probe()['loading'])
            wait_for(lambda: any((w['label'] == trash_file.name for w in probe()['widgets'])))
            click(trash_file.name, button='right')
            capture('trash-menu')
            click('Restore', menu=True)
            wait_for(trash_file.exists)
            wait_for(lambda: not probe()['busy'])
            assert trash_file.read_text() == 'recover me'
            passed('Trash confirmation defaults to Cancel; Restore recovers original path and bytes')
            navigate(source)
            click('one.txt', button='right')
            (source / 'one.txt').unlink()
            wait_for(lambda: not probe()['context_open'])
            passed('Directory monitor invalidates stale menu targets')

            def background():
                rect = windows()[0]['geometry']
                s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
                s.run(['wlrctl', 'pointer', 'move', str(rect['x'] + 700), str(rect['y'] + 620)])
                s.run(['wlrctl', 'pointer', 'click', 'right'])
                wait_for(lambda: probe()['context_kind'] == 'background' and probe()['context_open'])

            for label, mode in [('Detailed list', 'list'), ('Icon view', 'grid')]:
                background()
                click('View', menu=True)
                click(label, menu=True)
                assert probe()['list'] == (mode == 'list')
                values = configparser.ConfigParser()
                values.read(config)
                assert values['View']['mode'] == mode
            hidden_file = source / '.hidden-preference.txt'
            hidden_file.write_text('hidden')
            for hidden in [True, False]:
                background()
                click('Show hidden files', menu=True)
                assert probe()['hidden'] == hidden
                assert any(w['label'] == hidden_file.name for w in probe()['widgets']) == hidden
                values = configparser.ConfigParser()
                values.read(config)
                assert values.getboolean('View', 'show-hidden') == hidden
                assert (source / 'Folder').as_uri() in values['Files']['bookmarks']
            passed('Context-menu view and hidden-file choices persist and preserve bookmarks')
            member = home / 'fresh-member.txt'
            member.write_bytes(b'fresh bytes\n')
            with tarfile.open(source / 'Fresh.tar.xz', 'w:xz') as t:
                t.add(member, arcname='fresh.txt')
            # The monitor sees the create event while the archive is still
            # empty and content writes never re-bind the row, so re-navigate
            # to enumerate the finished file before opening its menu.
            navigate(dest)
            navigate(source)
            click('Fresh.tar.xz', button='right')
            click('Extract…', menu=True)
            wait_for(lambda: (source / 'Fresh/fresh.txt').exists())
            spawned_writer_settled()
            assert (source / 'Fresh/fresh.txt').read_bytes() == b'fresh bytes\n'
            assert not (source / 'fresh.txt').exists()
            passed('Extract writes members into a folder named after the archive')
            click('Fresh.tar.xz', button='right')
            click('Extract…', menu=True)
            wait_for(lambda: (source / 'Fresh (2)/fresh.txt').exists())
            spawned_writer_settled()
            assert (source / 'Fresh/fresh.txt').read_bytes() == b'fresh bytes\n'
            passed('Extract beside a taken folder name uses a numbered variant')
            key('w', 'ctrl')
            assert app.wait(timeout=10) == 0, app.lines[-20:]
            assert not any(('CRITICAL' in x or 'WARNING' in x or 'panic:' in x for x in app.lines))
            passed('Clean native teardown with fatal GTK warnings')
            ipc.close()
        report['status'] = 'passed'
    except Exception as e:
        report.update(status='failed', error=str(e))
        raise
    finally:
        (output / 'results.json').write_text(json.dumps(report, indent=2) + '\n')
if __name__ == '__main__':
    main()
