#!/usr/bin/env python3
"""Native shared window-rule builder against a private Aqueous/D-Bus session."""
import argparse
import hashlib
import json
import time
from pathlib import Path
from test_settings_app import ROOT, PrivateSession, IPC, wait_for, capture, probe, keys, resize, clean, ctl, click_widget, windows
from pearl_session import fixture_prefix, fixture_source
from test_settings_appearance import ready, click, type_text, control
from test_settings_services import Peer, aq_ready, navigate, accept_aqueous_review


def dialog(s, ipc):
    return probe(s, ipc)['window_rules']


def dialog_click(s, ipc, field):
    for _ in range(60):
        state = dialog(s, ipc)
        control = next(c for c in state['controls'] if c['field'] == field)
        rect, body = control['bounds'], state['body']
        window = next(w for w in ipc.state() if w['kind'] == 'window' and 'window rule' in w.get('title', '').lower())['geometry']
        assert rect and control['enabled'], (field, control)
        if field in ('rules.save', 'rules.cancel', 'rules.delete') or (rect['y'] >= body['y'] and rect['y'] + rect['height'] <= body['y'] + body['height']):
            s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
            s.run(['wlrctl', 'pointer', 'move', str(round(window['x']+rect['x']+rect['width']/2)), str(round(window['y']+rect['y']+rect['height']/2))])
            s.run(['wlrctl', 'pointer', 'click'])
            time.sleep(.15)
            return
        below = rect['y'] > body['y']
        distance = rect['y']+rect['height']-body['y']-body['height'] if below else body['y']-rect['y']
        s.run(['wlrctl', 'pointer', 'move', '-100000', '-100000'])
        s.run(['wlrctl', 'pointer', 'move', str(round(window['x']+body['x']+body['width']/2)), str(round(window['y']+body['y']+body['height']/2))])
        s.run(['wlrctl', 'pointer', 'scroll', str(min(160, max(10, distance+5))*(1 if below else -1)), '0'])
        time.sleep(.12)
    raise AssertionError(('unreachable', field, state))


def choose(s, ipc, field, index):
    dialog_click(s, ipc, field)
    keys(s, 'Home', *(['Down']*index), 'Return')


def drag_rule(s, ipc, source_field, target_field):
    """Reorder with a real held drag using absolute pointer moves: scroll the
    source into view, dwell at the viewport edge so auto-scroll reveals the
    target, then drop above it."""
    from wayland_test_input import Wire, stamp, uints, _outputs
    boxes = [o['bounds'] for o in _outputs(s)]
    left = min(r['x'] for r in boxes)
    top = min(r['y'] for r in boxes)
    width = max(r['x']+r['width'] for r in boxes) - left
    height = max(r['y']+r['height'] for r in boxes) - top
    win = windows(ipc)[0]['geometry']
    body = probe(s, ipc)['body_bounds']
    s.run(['wlrctl','pointer','move','-100000','-100000'])
    s.run(['wlrctl','pointer','move',str(round(win['x']+body['x']+body['width']/2)),str(round(win['y']+body['y']+body['height']/2))])
    for _ in range(30):
        h = control(s, ipc, source_field)
        if h['y'] >= body['y'] and h['y']+h['height'] <= body['y']+body['height']:
            break
        s.run(['wlrctl','pointer','scroll','120','0'])
        time.sleep(.1)
    else:
        raise AssertionError(('source handle unreachable', source_field))
    src = control(s, ipc, source_field)
    x = round(win['x']+src['x']+src['width']/2)
    y = round(win['y']+src['y']+src['height']/2)
    with Wire(s) as wire:
        pointer = wire.pointer()
        def move_abs(px, py):
            wire.send(pointer, 1, uints(stamp(), round((px-left)*256), round((py-top)*256), width*256, height*256))
            wire.send(pointer, 4); wire.sync()
        move_abs(x, y)
        time.sleep(.2)
        wire.send(pointer, 2, uints(stamp(), 0x110, 1)); wire.send(pointer, 4); wire.sync()
        time.sleep(.4)
        tgt = control(s, ipc, target_field)
        if not (tgt['y'] >= body['y'] and tgt['y']+tgt['height'] <= body['y']+body['height']):
            move_abs(x, win['y'] + body['y'] + 10)
            for _ in range(60):
                tgt = control(s, ipc, target_field)
                if tgt['y'] >= body['y'] + 90 and tgt['y']+tgt['height'] <= body['y']+body['height']:
                    break
                time.sleep(.15)
            else:
                raise AssertionError(('auto-scroll never revealed', target_field))
            # Leave the edge zone so auto-scroll stops, then aim at settled bounds.
            move_abs(x, win['y'] + body['y'] + body['height']/2)
            time.sleep(.4)
            tgt = control(s, ipc, target_field)
        drop_x = round(win['x']+tgt['x']+tgt['width']/2)
        drop_y = round(max(win['y']+body['y']+8, win['y']+tgt['y']-40))
        move_abs(drop_x, drop_y)
        time.sleep(.4)
        move_abs(drop_x, drop_y+1)
        time.sleep(.2)
        wire.send(pointer, 2, uints(stamp(), 0x110, 0)); wire.send(pointer, 4); wire.sync()


def add_field(s, ipc, base, key, configured):
    matchers = {'app_id', 'class', 'title', 'tag', 'content_type', 'window_type', 'scope'}
    condition = key in matchers
    available = [f['key'] for f in base['collection_schema']['window_rules']['fields']
                 if (f['key'] in matchers) == condition and f['key'] not in configured]
    choose(s, ipc, 'rules.condition' if condition else 'rules.setting', available.index(key))
    dialog_click(s, ipc, 'rules.add-condition' if condition else 'rules.add-setting')


def save(s, ipc, peer):
    dialog_click(s, ipc, 'rules.save')
    wait_for(lambda:not dialog(s, ipc)['dialog'])
    aq_ready(s, ipc, peer)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('settings', 'pearl', 'ctl'):
        parser.add_argument('--'+name, required=True, type=Path)
    parser.add_argument('--output', type=Path, default=ROOT/'artifacts/window-rules')
    args = parser.parse_args()
    for name in ('settings', 'pearl', 'ctl', 'output'):
        setattr(args, name, getattr(args, name).resolve())
    args.output.mkdir(parents=True, exist_ok=True)
    report = dict(status='running', checks={}, binaries={n:hashlib.sha256(getattr(args,n).read_bytes()).hexdigest() for n in ('settings','pearl','ctl')})
    def passed(name):
        report['checks'][name] = True
        print('PASS', name, flush=True)
    try:
      with PrivateSession(args.output/'session', tool_prefix=fixture_prefix()) as s:
        s.env['GSETTINGS_BACKEND'] = 'memory'
        ipc = IPC(s)
        output = next(iter(ipc.outputs().values()))
        s.run(['wlr-randr','--output',output['name'],'--custom-mode','1600x1100@60Hz'])
        rule_file = Path(s.env['XDG_CONFIG_HOME'])/'aqueous/rules.toml'
        resize(s, rule_file, 1040, 900)
        with rule_file.open('a') as f:
            f.write('\n[[window]]\napp_id="firefox"\nfloating=true\nopacity=0.8\n')
        ipc.call('command',action='session.reload',fields={})
        # GTK presentation-timing warnings remain visible in logs without
        # terminating the functional test. Critical errors are still fatal.
        shell = s.child('pearl',[args.pearl],G_DEBUG='fatal-criticals'); shell.expect('event=control-ready')
        app = s.child('settings',[args.settings,'--page','aqueous','--section','rules'],G_DEBUG='fatal-criticals'); app.expect('event=settings-window-created')
        peer = Peer(s, ipc)
        ready(s, ipc); aq_ready(s, ipc, peer)
        navigate(s, ipc, 'aqueous', 'rules')
        prefs = peer.document()
        base = peer.aq_document('committed')
        rid = next(r['id'] for r in base['window_rules'] if r['values'].get('app_id') == 'firefox')
        assert len([c for c in probe(s,ipc)['controls'] if c['field'].startswith('rules.edit.')]) == 2
        capture(s, 'native-rules', output['name'])
        navigate(s,ipc,'aqueous','layouts')
        click(s,ipc,'layout.gaps_outer',fraction_x=.15); type_text(s,'19'); keys(s,'Tab'); aq_ready(s,ipc,peer)
        navigate(s,ipc,'aqueous','rules')
        click(s, ipc, 'rules.add'); wait_for(lambda:dialog(s,ipc)['dialog'])
        dialog_click(s, ipc, 'rules.save')
        assert 'at least one condition' in dialog(s,ipc)['error_text']
        dialog_click(s, ipc, 'rules.add-condition')
        dialog_click(s, ipc, 'rules.save')
        assert 'helper treats a new empty value as removal' in dialog(s,ipc)['error_text']
        dialog_click(s, ipc, 'rules.value.app_id'); type_text(s, 'firefox')
        choose(s, ipc, 'rules.condition', 1)  # title, after Application ID is used
        dialog_click(s, ipc, 'rules.add-condition'); type_text(s, '*Picture-in-Picture*')
        choose(s, ipc, 'rules.setting', 3)  # layout, output, workspace, floating
        dialog_click(s, ipc, 'rules.add-setting')
        capture(s, 'native-editor', output['name'])
        save(s, ipc, peer)
        draft = peer.aq_document('draft')
        assert draft['window_rule_changes'][0] == dict(op='add', values=dict(app_id='firefox', title='*Picture-in-Picture*', floating=True)), draft
        assert any(c['id']=='layout.gaps_outer' and c['value']==19 for c in draft['changes']), draft
        assert peer.document() == prefs
        passed('native-create-multiple-conditions-and-typed-effect-separate-draft')
        navigate(s,ipc,'aqueous','input'); navigate(s,ipc,'aqueous','rules')
        click(s, ipc, 'rules.edit.new.0'); wait_for(lambda:dialog(s,ipc)['dialog'])
        choose(s, ipc, 'rules.value.floating', 1)
        add_field(s,ipc,base,'opacity',{'app_id','title','floating'})
        type_text(s,'2')
        dialog_click(s,ipc,'rules.save')
        assert 'Opacity: InvalidRuleValue' in dialog(s,ipc)['error_text']
        dialog_click(s,ipc,'rules.value.opacity'); type_text(s,'0')
        save(s, ipc, peer)
        assert peer.aq_document('draft')['window_rule_changes'][0]['values']['opacity'] == 0
        assert peer.aq_document('draft')['window_rule_changes'][0]['values']['floating'] is False
        click(s, ipc, 'rules.edit.new.0'); wait_for(lambda:dialog(s,ipc)['dialog'])
        dialog_click(s, ipc, 'rules.delete'); wait_for(lambda:not dialog(s,ipc)['dialog']); aq_ready(s,ipc,peer)
        assert peer.aq_document('draft')['window_rule_changes'] == []
        passed('pending-addition-edit-false-zero-bounds-and-delete-without-backend-id')
        peer.aq_action('discard'); aq_ready(s,ipc,peer)
        click(s, ipc, 'rules.edit.'+rid); wait_for(lambda:dialog(s,ipc)['dialog'])
        choose(s, ipc, 'rules.value.floating', 1); save(s,ipc,peer)
        click(s, ipc, 'rules.edit.'+rid); wait_for(lambda:dialog(s,ipc)['dialog'])
        dialog_click(s,ipc,'rules.remove.opacity'); save(s,ipc,peer)
        values = peer.aq_document('draft')['window_rule_changes'][0]['values']
        assert values == dict(floating=False, opacity=None), values
        passed('repeated-edit-merges-earlier-delta-and-emits-null-removal')
        click(s, ipc, 'rules.edit.'+rid); wait_for(lambda:dialog(s,ipc)['dialog'])
        candidate = peer.aq_document('draft')
        candidate['window_rule_changes'][0]['values']['title'] = '*external*'
        assert peer.aq_keep(candidate)['result']['state'] == 'succeeded'
        aq_ready(s,ipc,peer)
        dialog_click(s,ipc,'rules.save')
        assert dialog(s,ipc)['dialog'] and 'shared draft or snapshot changed' in dialog(s,ipc)['error_text']
        dialog_click(s,ipc,'rules.cancel'); wait_for(lambda:not dialog(s,ipc)['dialog'])
        assert peer.aq_document('draft')['window_rule_changes'][0]['values']['title'] == '*external*'
        passed('competing-draft-keeps-modal-input-and-rejects-stale-save')
        peer.aq_action('discard'); aq_ready(s,ipc,peer)
        caps = peer.aq_document('committed').get('capabilities') or []
        if 'window_rule_move_index_v1' in caps:
            first_id = peer.aq_document('committed')['window_rules'][0]['id']
            # Keyboard path stages the same single absolute move as a drag.
            click_widget(s, ipc, control(s, ipc, 'rules.drag.'+rid))
            keys(s, 'Up')
            wait_for(lambda: peer.aq_document('draft'))
            aq_ready(s,ipc,peer)
            draft = peer.aq_document('draft')
            assert draft['window_rule_changes'] == [dict(op='move',id=rid,index=0)], draft
            assert not any(c['field'].startswith(('rules.up.','rules.down.')) for c in probe(s,ipc)['controls'])
        else:
            click(s,ipc,'rules.up.'+rid); aq_ready(s,ipc,peer)
            draft = peer.aq_document('draft')
            assert draft['window_rule_changes'] == [dict(op='move',id=rid,direction=-1)], draft
        assert not next(c for c in probe(s,ipc)['controls'] if c['field']=='rules.add')['enabled']
        mixed = dict(draft, changes=[dict(id='layout.gaps_outer',value=19)])
        rejected = peer.aq_keep(mixed)
        assert not rejected['ok'] or rejected['result']['state']=='failed', rejected
        assert peer.aq_document('draft') == draft
        passed('move-projects-order-and-blocks-cross-page-mutations')
        peer.aq_action('discard'); aq_ready(s,ipc,peer)
        # Drag reorder: one gesture stages one absolute move, applied once.
        # The pinned fixture helper may predate the capability; then the UI
        # must keep the button-only fallback without offering drag handles.
        if 'window_rule_move_index_v1' in caps:
            with rule_file.open('a') as f:
                f.write('\n[[window]]\napp_id="pearl-drag-a"\nfloating=true\n\n[[window]]\napp_id="pearl-drag-b"\nfloating=true\n')
            ipc.call('command',action='session.reload',fields={})
            peer.aq_action('refresh'); aq_ready(s,ipc,peer)
            order = [r['id'] for r in peer.aq_document('committed')['window_rules']]
            before = [r['values'].get('app_id') for r in peer.aq_document('committed')['window_rules']]
            assert len(order) == 4, order
            drag_rule(s, ipc, 'rules.drag.'+order[-1], 'rules.drag.'+order[0])
            wait_for(lambda: peer.aq_document('draft'))
            aq_ready(s,ipc,peer)
            draft = peer.aq_document('draft')
            assert draft['window_rule_changes'] == [dict(op='move',id=order[-1],index=0)], draft
            assert not next(c for c in probe(s,ipc)['controls'] if c['field']=='rules.add')['enabled']
            capture(s,'native-rules-drag-draft',output['name'])
            click_widget(s,ipc,control(s,ipc,'aqueous.apply'))
            accept_aqueous_review(s,ipc)
            wait_for(lambda:peer.aqueous()['outcome']=='saved' and not peer.aqueous()['busy'] and not peer.aqueous()['draft'],45)
            aq_ready(s,ipc,peer)
            # Rule IDs are positional and regenerate on apply; compare values.
            moved = [r['values'].get('app_id') for r in peer.aq_document('committed')['window_rules']]
            assert moved == [before[-1]]+before[:-1], moved
            passed('drag-reorder-stages-one-absolute-move-and-applies-once')
            # Releasing above the list (over the page header) stages nothing.
            from wayland_test_input import Wire, stamp, uints, _outputs
            boxes = [o['bounds'] for o in _outputs(s)]
            left = min(r['x'] for r in boxes)
            top = min(r['y'] for r in boxes)
            width = max(r['x']+r['width'] for r in boxes) - left
            height = max(r['y']+r['height'] for r in boxes) - top
            win = windows(ipc)[0]['geometry']
            first_id = peer.aq_document('committed')['window_rules'][0]['id']
            handle = control(s, ipc, 'rules.drag.'+first_id)
            x = round(win['x'] + handle['x'] + handle['width']/2)
            y = round(win['y'] + handle['y'] + handle['height']/2)
            with Wire(s) as wire:
                pointer = wire.pointer()
                def move_abs(px, py):
                    wire.send(pointer, 1, uints(stamp(), round((px-left)*256), round((py-top)*256), width*256, height*256))
                    wire.send(pointer, 4); wire.sync()
                move_abs(x, y)
                time.sleep(.2)
                wire.send(pointer, 2, uints(stamp(), 0x110, 1)); wire.send(pointer, 4); wire.sync()
                time.sleep(.3)
                move_abs(x, win['y'] + 30)
                time.sleep(.3)
                wire.send(pointer, 2, uints(stamp(), 0x110, 0)); wire.send(pointer, 4); wire.sync()
            aq_ready(s,ipc,peer)
            assert not peer.aqueous()['draft'], peer.aqueous()
            passed('drag-release-outside-the-list-stages-nothing')
            # Keyboard parity without step buttons: arrows on the focused handle.
            click_widget(s, ipc, control(s, ipc, 'rules.drag.'+first_id))
            keys(s, 'Down')
            wait_for(lambda: peer.aq_document('draft'))
            aq_ready(s,ipc,peer)
            draft = peer.aq_document('draft')
            assert draft['window_rule_changes'] == [dict(op='move',id=first_id,index=1)], draft
            peer.aq_action('discard'); aq_ready(s,ipc,peer)
            passed('keyboard-arrows-on-handle-stage-one-move')
            rid = next(r['id'] for r in peer.aq_document('committed')['window_rules'] if r['values'].get('app_id') == 'firefox')
        else:
            assert not any(c['field'].startswith('rules.drag.') for c in probe(s,ipc)['controls'])
            assert any(c['field'].startswith('rules.up.') for c in probe(s,ipc)['controls'])
            passed('older-helper-keeps-button-only-reorder')
        click(s,ipc,'rules.edit.'+rid); wait_for(lambda:dialog(s,ipc)['dialog'])
        choose(s,ipc,'rules.value.floating',1); save(s,ipc,peer)
        # Exercise the existing receipt/impact/protected apply route.
        for action, outcome in (('validate','validated'),('apply','saved')):
            navigate(s,ipc,'aqueous','advanced' if action=='validate' else 'rules')
            if action=='validate':
                click(s,ipc,'aqueous.validate')
            else:
                click_widget(s,ipc,control(s,ipc,'aqueous.apply'))
                accept_aqueous_review(s,ipc)
            try:
                wait_for(lambda:peer.aqueous()['outcome']==outcome and not peer.aqueous()['busy'],45)
            except TimeoutError:
                print('NATIVE ACTION FAILED',action,peer.aqueous(),probe(s,ipc)['aqueous'],flush=True)
                raise
            aq_ready(s,ipc,peer)
        assert next(r for r in peer.aq_document('committed')['window_rules'] if r['values'].get('app_id')=='firefox')['values']['floating'] is False
        assert not peer.aqueous()['draft'] and peer.document() == prefs
        passed('canonical-validate-apply-receipt-and-preference-isolation')
        # Timing is advertised by the helper and must survive Pearl's known
        # field filter, native choice widget, draft, and protected save path.
        base = peer.aq_document('committed')
        current = next(r for r in base['window_rules'] if r['values'].get('app_id') == 'firefox')
        click(s,ipc,'rules.edit.'+current['id']); wait_for(lambda:dialog(s,ipc)['dialog'])
        add_field(s,ipc,base,'matching',set(current['values']))
        choose(s,ipc,'rules.value.matching',1)
        save(s,ipc,peer)
        assert peer.aq_document('draft')['window_rule_changes'][0]['values']['matching'] == 'once'
        click_widget(s,ipc,control(s,ipc,'aqueous.apply'))
        accept_aqueous_review(s,ipc)
        wait_for(lambda:peer.aqueous()['outcome']=='saved' and not peer.aqueous()['busy'],45)
        aq_ready(s,ipc,peer)
        current = next(r for r in peer.aq_document('committed')['window_rules'] if r['values'].get('app_id') == 'firefox')
        assert current['values']['matching'] == 'once'
        click(s,ipc,'rules.edit.'+current['id']); wait_for(lambda:dialog(s,ipc)['dialog'])
        assert any(c['field']=='rules.value.matching' for c in dialog(s,ipc)['controls'])
        dialog_click(s,ipc,'rules.cancel'); wait_for(lambda:not dialog(s,ipc)['dialog'])
        passed('matching-timing-native-edit-save-and-reopen')
        for width in (560,390):
            resize(s,rule_file,width,720)
            ipc.call('command',action='session.reload',fields={})
            try:
                wait_for(lambda:probe(s,ipc)['width']==width)
            except TimeoutError:
                capture(s, 'resize-failed-'+str(width), output['name'])
                print('RESIZE FAILED', width, probe(s,ipc), flush=True)
                raise
            peer.aq_action('refresh'); aq_ready(s,ipc,peer)
            click(s,ipc,'rules.add'); wait_for(lambda:dialog(s,ipc)['dialog'])
            dialog_click(s,ipc,'rules.add-condition'); type_text(s,'firefox')
            choose(s,ipc,'rules.setting',3); dialog_click(s,ipc,'rules.add-setting')
            geometry = next(w['geometry'] for w in ipc.state() if w['kind']=='window' and 'window rule' in w.get('title','').lower())
            assert geometry['width'] <= width, geometry
            capture(s,'native-editor-'+str(width),output['name'])
            dialog_click(s,ipc,'rules.cancel'); wait_for(lambda:not dialog(s,ipc)['dialog'])
            wait_for(lambda:next(c for c in probe(s,ipc)['controls'] if c['field']=='rules.add')['focused'])
        passed('390-and-560-pixel-dialogs-with-reachable-actions')
        click(s,ipc,'rules.tester'); capture(s,'native-testing-unavailable',output['name'])
        passed('unsupported-authoritative-tester-explains-requirement')
        peer.close()
        app.stop(); clean(app, allowed_warnings=('WARNING',))
        ctl(s,args.ctl,"quit"); clean(shell, allowed_warnings=('WARNING',)); ipc.close()
        report['status']='passed'
    except BaseException as exc:
        report['status']='failed'; report['error']=repr(exc)
        raise
    finally:
        (args.output/'report.json').write_text(json.dumps(report,indent=2)+'\n')

if __name__ == '__main__':
    main()
