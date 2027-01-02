#!/usr/bin/env python3
"""T09 protocol conversations on private session buses and headless Aqueous."""
import argparse,copy,hashlib,json,os,re,sys,time,zlib,struct
from pathlib import Path
from types import SimpleNamespace
ROOT=Path(__file__).resolve().parents[2];sys.path.insert(0,str(ROOT/'scripts'))
from pearl_session import PrivateSession,wait_for
from pearl_session import fixture_prefix, fixture_source
from test_surfaces import ctl,status,capture,clean,eventually_status,click
from t00 import Session as T00Session
from wayland_test_input import pointer_click, pointer_move
FIX=ROOT/'tests/fixtures/session/desktop.py'
def command(child,**data):
    # Repeated commands must wait for a new acknowledgement, not an old line.
    payload=json.dumps(data,sort_keys=True);reply='command='+payload
    count=sum(reply in line for line in child.lines)
    child.proc.stdin.write(payload+'\n');child.proc.stdin.flush()
    wait_for(lambda:sum(reply in line for line in child.lines)>count)
def state(s,binary):
    value=ctl(s,binary,'session','status')['result'];page=value['next_offset']
    while page is not None:
        more=ctl(s,binary,'session','status','--offset',str(page))['result']
        for part,key in [('notifications','records'),('media','players'),('tray','items')]: value[part][key].extend(more[part][key])
        page=more['next_offset']
    return value
def await_state(s,b,p,timeout=12): return wait_for(lambda:(lambda v:v if p(v) else False)(state(s,b)),timeout)
def record_with(s,b,id): return wait_for(lambda:next((n for n in state(s,b)['notifications']['records'] if n['id']==id),False))
def action(s,b,name,code=0,**kw):
    args=['session','action','--command',name]
    for k,v in kw.items(): args.extend(['--'+k.replace('_','-'),str(v)])
    return ctl(s,b,*args,code=code)
def records(s): return [json.loads(x) for x in Path(s.env['PEARL_TEST_SESSION_LOG']).read_text().splitlines()]
def tray_method(s,method,trigger):
    start=len(records(s))
    trigger()
    return wait_for(lambda:next((r['args'] for r in records(s)[start:] if r.get('method')==method and r.get('path')=='/StatusNotifierItem'),None))
def tray_menu_path(s,binary,fixture,generation,path):
    def item(): return next(i for i in state(s,binary)['tray']['items'] if i['generation']==generation)
    revision=item()['menu_revision']
    command(fixture,tray_menu_path=path)
    wait_for(lambda:item()['menu_revision']>revision)
def tray_pointer(s,x,y):
    # Click off-centre at fractional logical coordinates. A widget centre or an
    # output-local coordinate must not pass for the original pointer position.
    for button,method in ((0x111,'ContextMenu'),(0x112,'SecondaryActivate'),(0x110,'Activate')):
        def click_item():
            pointer_move(s,x+.5,y+.5)
            pointer_click(s,button)
        assert tray_method(s,method,click_item)==[x,y],(method,x,y,records(s)[-3:])
        x+=1
def check_bar_point(s,binary,fixture,generation,output):
    tray_menu_path(s,binary,fixture,generation,'/NO_DBUSMENU')
    def item_rect():
        layout=ctl(s,binary,'aqueous','status','--text','test-bar-layout:'+output['id'])['result']
        return next((part for item in layout['items'] if item['name']=='tray' for part in item['parts'] if part['width']>0),None)
    r=wait_for(item_rect)
    b=output['bounds']
    x=b['x']+(b['width']-output['bar_size'] if output['bar_edge']=='right' else 0)
    y=b['y']+(b['height']-output['bar_size'] if output['bar_edge']=='bottom' else 0)
    tray_pointer(s,int(x+r['x']+r['width']/2)-2,int(y+r['y']+r['height']/2))
    tray_menu_path(s,binary,fixture,generation,'/Menu')
def check_chooser_point(s,binary,fixture,generation,output,rect):
    tray_menu_path(s,binary,fixture,generation,'/NO_DBUSMENU')
    x=output['bounds']['x']+rect['x']+rect['width']//2
    y=output['bounds']['y']+rect['y']+rect['height']//2
    tray_pointer(s,x-3,y-2)
    pointer_move(s,x-19,y-19)
    for method,keys in (('ContextMenu',('-M','shift','-k','F10','-m','shift')),('Activate',('-k','space'))):
        point=tray_method(s,method,lambda:key(s,*keys))
        assert abs(point[0]-x)<=1 and abs(point[1]-y)<=1,(method,point,x,y)
    tray_menu_path(s,binary,fixture,generation,'/Menu')
def notified(s,fixture,**kw):
    n=sum(x['kind']=='notification' for x in records(s));command(fixture,notify=kw)
    values=[x for x in records(s) if x['kind']=='notification'];assert len(values)==n+1,records(s)[-5:];return values[-1]['id']
def closed(s,id,reason): return any(r['kind']=='notification-signal' and r['signal']=='NotificationClosed' and r['args']==[id,reason] for r in records(s))
def invoked(s,id,key): return any(r['kind']=='notification-signal' and r['signal']=='ActionInvoked' and r['args']==[id,key] for r in records(s))
def refused(s,fixture,**kw):
    errors=sum(x['kind']=='error' for x in records(s));notes=sum(x['kind']=='notification' for x in records(s))
    command(fixture,notify=kw)
    values=[x for x in records(s) if x['kind']=='error']
    assert len(values)==errors+1 and sum(x['kind']=='notification' for x in records(s))==notes,records(s)[-3:]
    return values[-1]['message']
def png(path):
    def chunk(k,v): return struct.pack('>I',len(v))+k+v+struct.pack('>I',zlib.crc32(k+v))
    path.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',96,96,8,6,0,0,0))+chunk(b'IDAT',zlib.compress((b'\0'+bytes([171,150,211,255])*96)*96))+chunk(b'IEND',b''))
def focus(child): return next((line.rsplit('=',1)[-1] for line in reversed(child.lines) if 'event=session-focus target=' in line),'')
def key(s,*args): s.run(['wtype','-s','100',*args,'-s','300'])
def focus_target(s,child,target):
    for _ in range(24):
        if focus(child)==target: return
        key(s,'-k','Tab')
    raise AssertionError(('No keyboard focus',target,child.lines[-15:]))
def main():
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('--pearl',type=Path,required=True);p.add_argument('--ctl',type=Path,required=True);p.add_argument('--production-pearl',type=Path,required=True);p.add_argument('--spike',type=Path,required=True);p.add_argument('--output',type=Path,default=ROOT/'artifacts/t09/latest');args=p.parse_args()
    args.production_pearl=args.production_pearl.resolve();args.spike=args.spike.resolve();args.pearl=args.pearl.resolve();args.ctl=args.ctl.resolve();args.output=args.output.resolve();args.output.mkdir(parents=True,exist_ok=True)
    checks={};result=dict(status='running',checks=checks,pearl_sha256=hashlib.sha256(args.pearl.read_bytes()).hexdigest(),ctl_sha256=hashlib.sha256(args.ctl.read_bytes()).hexdigest(),production_sha256=hashlib.sha256(args.production_pearl.read_bytes()).hexdigest())
    try:
        with PrivateSession(args.output/'protocols') as s:
            s.env['PEARL_TEST_SESSION_LOG']=str(s.output/'clients.jsonl');Path(s.env['PEARL_TEST_SESSION_LOG']).write_text('')
            art=s.base/'cover.png';png(art);s.env['PEARL_TEST_ART']=art.as_uri()
            s.args=SimpleNamespace(aqueous_source=str(fixture_source()));keyboard=T00Session.input_fixture(s)
            fixture=s.child('clients',['python3',FIX],input_pipe=True);fixture.expect('event=ready')
            pearl=s.child('pearl',[args.pearl],G_DEBUG='fatal-warnings');pearl.expect('event=control-ready')
            await_state(s,args.ctl,lambda v:v['notifications']['available'] and v['tray']['watcher'] and v['media']['count']==1 and v['media']['players'][0]['ready'])
            command(fixture,register=True);initial=await_state(s,args.ctl,lambda v:v['tray']['count']==1 and v['tray']['items'][0]['ready'])
            assert initial['tray']['items'][0]['image'];gen=initial['media']['players'][0]['generation'];traygen=initial['tray']['items'][0]['generation'];output=status(s,args.ctl)['outputs'][0]
            checks['initial-mpris-owner-discovery-and-sni-registration-pixmap']=True
            caps=s.run(['gdbus','call','--session','--dest','org.freedesktop.Notifications','--object-path','/org/freedesktop/Notifications','--method','org.freedesktop.Notifications.GetCapabilities']).stdout
            assert all(x in caps for x in ["'body'","'actions'","'persistence'","'icon-static'"]) and 'markup' not in caps and 'icon-multi' not in caps
            checks['truthful-notification-capabilities']=True
            id=notified(s,fixture,summary='New message',body='Hello <b>world</b>\x1b',resident=True,image_data=(64,64,230))
            assert notified(s,fixture,replaces=id,summary='Updated message',resident=True,image_data=(64,64,230))==id
            assert state(s,args.ctl)['notifications']['active']==1
            wait_for(lambda:status(s,args.ctl)['notification'])
            ctl(s,args.ctl,'notifications','toggle','--output',output['id']);time.sleep(.4);capture(s,'notification-center',output['connector'])
            assert status(s,args.ctl)['notification'] and status(s,args.ctl)['popup']['pane']=='notifications'
            checks['replacement-history-and-toast-popup-coexistence']=True
            focus_target(s,pearl,'notification-action');key(s,'-k','space')
            checks['notification-action-through-gtk-keyboard']=True
            wait_for(lambda:invoked(s,id,'default'))
            assert state(s,args.ctl)['notifications']['active']==1
            action(s,args.ctl,'dismiss',notification=id);wait_for(lambda:closed(s,id,2))
            id=notified(s,fixture,summary='Action closes',actions=['open','Open'])
            focus_target(s,pearl,'notification-action');key(s,'-k','space')
            wait_for(lambda:invoked(s,id,'open'))
            wait_for(lambda:closed(s,id,2) and not record_with(s,args.ctl,id)['active'])
            checks['nonresident-action-invokes-and-closes']=True
            blank=notified(s,fixture,summary='Blank caption pair',actions=['default',' ','open','Open'])
            assert record_with(s,args.ctl,blank)['actions']==1
            dupes=notified(s,fixture,summary='Blank caption hides a repeated key',actions=['a','','a','A'])
            assert record_with(s,args.ctl,dupes)['actions']==1
            keyless=notified(s,fixture,summary='Keyless pair',actions=['',''])
            assert record_with(s,args.ctl,keyless)['actions']==0
            overlong=notified(s,fixture,summary='Over-long key with a blank caption',actions=['k'*97,' '])
            assert record_with(s,args.ctl,overlong)['actions']==0
            capture(s,'notification-center-actions',output['connector'])
            for stale in (blank,dupes,keyless,overlong): action(s,args.ctl,'dismiss',notification=stale)
            for bad in ({'actions':['','Open']},{'actions':['default']},{'actions':['default',' ','default','Go']},{'actions':['k%d'%i for i in range(18)]}):
                assert 'InvalidArgs' in refused(s,fixture,summary='Rejected action list',**bad), bad
            checks['unreadable-captions-drop-and-key-bounds-still-reject']=True
            reserved=notified(s,fixture,summary='Terminal focus request',actions=['default',' '])
            assert record_with(s,args.ctl,reserved)['actions']==0
            action(s,args.ctl,'invoke',notification=reserved,text='default')
            wait_for(lambda:invoked(s,reserved,'default') and closed(s,reserved,2))
            checks['reserved-key-registers-and-invokes-without-a-caption']=True
            geometry={o['id']:o for o in status(s,args.ctl)['outputs']};origin=geometry[output['id']]['usable']
            def press(surface,id,part='rect'):
                row=wait_for(lambda:next((c for c in ctl(s,args.ctl,'aqueous','status','--text','test-notifications:'+surface)['result'] if c['id']==id and c[part]['width']>0),None))
                rect=row[part];dx,dy=(rect['width']/2,rect['height']/2) if part=='dismiss' else (8,6)
                click(s,origin['x']+rect['x']+dx,origin['y']+rect['y']+dy,geometry)
            def uninvoked(id): return not any(r['kind']=='notification-signal' and r['signal']=='ActionInvoked' and r['args'][0]==id for r in records(s))
            toast=notified(s,fixture,summary='Press to focus the terminal',actions=['default',' '])
            wait_for(lambda:status(s,args.ctl)['notification']);time.sleep(.2)
            press('toast',toast)
            wait_for(lambda:invoked(s,toast,'default') and closed(s,toast,2))
            checks['pressing-a-captionless-toast-invokes-the-reserved-key']=True
            dismissed=notified(s,fixture,summary='Dismiss claims the press',actions=['default',' '])
            wait_for(lambda:status(s,args.ctl)['notification']);time.sleep(.2)
            press('toast',dismissed,'dismiss')
            wait_for(lambda:closed(s,dismissed,2));time.sleep(.3);assert uninvoked(dismissed),records(s)[-5:]
            checks['a-pill-press-never-reaches-the-card-gesture']=True
            assert status(s,args.ctl)['popup']['pane']=='notifications'
            centre=notified(s,fixture,summary='Centre card activates too',actions=['default','Open'])
            press('centre',centre)
            wait_for(lambda:invoked(s,centre,'default'));assert status(s,args.ctl)['popup'] is not None
            capture(s,'notification-card-activatable',output['connector'])
            plain=notified(s,fixture,summary='No reserved key registered',actions=['open','Open'])
            press('centre',plain);time.sleep(.3);assert uninvoked(plain),records(s)[-5:]
            capture(s,'notification-card-inactive',output['connector'])
            checks['centre-cards-activate-only-the-reserved-key-and-keep-the-popup']=True
            action(s,args.ctl,'dismiss',notification=plain);action(s,args.ctl,'clear_history')
            id=notified(s,fixture,timeout=150,transient=True);wait_for(lambda:closed(s,id,1));assert all(n['id']!=id for n in state(s,args.ctl)['notifications']['records'])
            id=notified(s,fixture);command(fixture,close=id);wait_for(lambda:closed(s,id,3))
            action(s,args.ctl,'dismiss',notification=id,code=4)
            checks['action-residency-transient-expiry-and-all-closure-reasons']=True
            large=notified(s,fixture,summary='Large site icon',image_data=(160,160,200),timeout=150,transient=True)
            assert large;wait_for(lambda:closed(s,large,1))
            checks['oversized-image-data-still-delivers-and-expires']=True
            site=art.as_uri()
            hint_id=notified(s,fixture,summary='Raw hint beats themed app icon',icon='pearl-notifications-symbolic',image_data=(8,8,7))
            assert record_with(s,args.ctl,hint_id)['image']
            fell=notified(s,fixture,summary='Oversized hint falls through to path',image_path=site,image_data=(2048,1,7))
            assert record_with(s,args.ctl,fell)['image']
            themed=notified(s,fixture,summary='Themed path outranks raw hint',image_path='pearl-notifications-symbolic',icon_data=(8,8,7))
            assert not record_with(s,args.ctl,themed)['image']
            ranked=notified(s,fixture,summary='Themed path outranks app icon path',icon=str(art),image_path='pearl-notifications-symbolic')
            assert not record_with(s,args.ctl,ranked)['image']
            legacy=notified(s,fixture,summary='Legacy icon_data hint',icon_data=(8,8,7))
            assert record_with(s,args.ctl,legacy)['image']
            absolute=notified(s,fixture,summary='Absolute app icon path',icon=str(art))
            assert record_with(s,args.ctl,absolute)['image']
            assert notified(s,fixture,replaces=absolute,summary='Absolute app icon path')==absolute
            await_state(s,args.ctl,lambda v:not next(n for n in v['notifications']['records'] if n['id']==absolute)['image'])
            for stale in (hint_id,fell,themed,ranked,legacy,absolute): command(fixture,close=stale)
            checks['icon-priority-chain-image-bounds-and-atomic-replacement']=True
            action(s,args.ctl,'dnd_on');id=notified(s,fixture,app='Mail',summary='Quiet delivery')
            assert state(s,args.ctl)['notifications']['toasts']==0 and not status(s,args.ctl)['notification']
            action(s,args.ctl,'dnd_off');assert state(s,args.ctl)['notifications']['toasts']==0
            command(fixture,close=id);command(fixture,burst=100)
            assert state(s,args.ctl)['notifications']['count']==64
            action(s,args.ctl,'clear_history');assert state(s,args.ctl)['notifications']['count']==0
            checks['dnd-history-no-replay-and-bounded-bursts']=True
            locker=s.child('locker',[args.spike],input_pipe=True,PEARL_T00_ISOLATED='1',WLR_BACKENDS='headless',PEARL_T00_MODE='plain');locker.expect('T00 event=ready')
            locker.proc.stdin.write('lock\n');locker.proc.stdin.flush();locker.expect('T00 event=locked')
            await_state(s,args.ctl,lambda v:v['notifications']['locked'])
            locked_id=notified(s,fixture,summary='Private locked content')
            locked=state(s,args.ctl);assert locked['notifications']['records'][0]['summary']=='' and locked['notifications']['toasts']==0
            action(s,args.ctl,'dismiss',notification=locked_id,code=4)
            assert status(s,args.ctl)['popup'] is None and not status(s,args.ctl)['notification']
            locker.proc.stdin.write('unlock\n');locker.proc.stdin.flush();locker.expect('T00 event=unlocked');await_state(s,args.ctl,lambda v:not v['notifications']['locked'])
            assert state(s,args.ctl)['notifications']['toasts']==0
            locker.proc.stdin.write('quit\n');locker.proc.stdin.flush();clean(locker)
            command(fixture,close=locked_id);action(s,args.ctl,'clear_history')
            checks['real-aqueous-lock-hides-content-blocks-actions-and-prevents-replay']=True
            ctl(s,args.ctl,'media','toggle','--output',output['id']);wait_for(lambda:status(s,args.ctl)['artwork']);time.sleep(.3);capture(s,'media-card',output['connector'])
            assert status(s,args.ctl)['media_views']==1
            focus_target(s,pearl,'media-play_pause');key(s,'-k','space');await_state(s,args.ctl,lambda v:v['media']['players'][0]['playback']=='Paused' and not v['media']['players'][0]['busy'])
            action(s,args.ctl,'play',generation=gen);await_state(s,args.ctl,lambda v:v['media']['players'][0]['playback']=='Playing' and not v['media']['players'][0]['busy'])
            focus_target(s,pearl,'media-position');key(s,'-k','Home','-k','Right');focus_target(s,pearl,'media-seek');time.sleep(1.2);key(s,'-k','space')
            wait_for(lambda:any(r['kind']=='call' and r['method']=='SetPosition' and r['args'][1]==2400000 for r in records(s)))
            action(s,args.ctl,'pause',generation=gen);await_state(s,args.ctl,lambda v:v['media']['players'][0]['playback']=='Paused' and not v['media']['players'][0]['busy'])
            checks['keyboard-seek-edit-survives-progress-timer-and-focus-change']=True
            action(s,args.ctl,'seek',generation=gen,position=60000000);await_state(s,args.ctl,lambda v:v['media']['players'][0]['position']==60000000 and not v['media']['players'][0]['busy'])
            command(fixture,capability='CanSeek',value=False);await_state(s,args.ctl,lambda v:not v['media']['players'][0]['seek']);action(s,args.ctl,'seek',generation=gen,position=100,code=4)
            command(fixture,deny=True);action(s,args.ctl,'next',generation=gen);await_state(s,args.ctl,lambda v:v['media']['err'] is not None);time.sleep(.3);assert state(s,args.ctl)['media']['err'] is not None;command(fixture,deny=False)
            checks['media-keyboard-controls-position-capabilities-and-rejection']=True
            command(fixture,title='Remote artwork',art='https://127.0.0.1:1/cover.png');await_state(s,args.ctl,lambda v:v['media']['players'][0]['title']=='Remote artwork');wait_for(lambda:not status(s,args.ctl)['artwork'] and not status(s,args.ctl)['artwork_pending'])
            big=s.base/'oversized.png';big.write_bytes(b'X'*(2*1024*1024+1));command(fixture,title='Oversized',art=big.as_uri());await_state(s,args.ctl,lambda v:v['media']['players'][0]['title']=='Oversized');wait_for(lambda:not status(s,args.ctl)['artwork_pending']);assert not status(s,args.ctl)['artwork']
            fifo=s.base/'cover-fifo';os.mkfifo(fifo);command(fixture,title='FIFO',art=fifo.as_uri());await_state(s,args.ctl,lambda v:v['media']['players'][0]['title']=='FIFO');wait_for(lambda:not status(s,args.ctl)['artwork_pending'])
            http_base=next(line.split('url=',1)[1] for line in fixture.lines if line.startswith('event=art-http'))
            command(fixture,title='HTTP artwork',art=http_base+'/cover.png');await_state(s,args.ctl,lambda v:v['media']['players'][0]['title']=='HTTP artwork');wait_for(lambda:status(s,args.ctl)['artwork'])
            capture(s,'media-card-http-art',output['connector'])
            command(fixture,title='HTTP oversized',art=http_base+'/oversized.png');await_state(s,args.ctl,lambda v:v['media']['players'][0]['title']=='HTTP oversized');wait_for(lambda:not status(s,args.ctl)['artwork_pending']);assert not status(s,args.ctl)['artwork']
            ctl(s,args.ctl,'popup','hide');assert status(s,args.ctl)['media_views']==0
            time.sleep(.3);assert not state(s,args.ctl)['media']['timer']
            checks['bounded-cancellable-artwork-local-and-http-and-hidden-view-timers']=True
            other=next(o for o in status(s,args.ctl)['outputs'] if o['id']!=output['id'])
            for host in (other,output):
                check_bar_point(s,args.ctl,fixture,traygen,host)
            checks['tray-bar-sends-desktop-click-coordinates']=True
            command(fixture,release_tray=True)
            await_state(s,args.ctl,lambda v:v['tray']['count']==0)
            command(fixture,extra_trays=True)
            await_state(s,args.ctl,lambda v:v['tray']['count']==4 and all(i['ready'] for i in v['tray']['items']))
            command(fixture,own_tray=True);command(fixture,register=True)
            live=await_state(s,args.ctl,lambda v:v['tray']['count']==5 and all(i['ready'] for i in v['tray']['items']))
            traygen=next(i['generation'] for i in live['tray']['items'] if 'org.test.PearlTray/' in i['registration'])
            from test_preferences import apply,settled
            def tray_parts():
                layout=ctl(s,args.ctl,'aqueous','status','--text','test-bar-layout:'+output['id'])['result']
                return next(v['parts'] for v in layout['items'] if v['name']=='tray')
            def chooser_count():
                start=len(pearl.lines)
                ctl(s,args.ctl,'tray','toggle','--output',output['id'])
                line=wait_for(lambda:next((x for x in pearl.lines[start:] if 'event=tray-choices visible=' in x),None))
                ctl(s,args.ctl,'popup','hide');wait_for(lambda:status(s,args.ctl)['popup'] is None)
                return int(line.rsplit('=',1)[1])
            baseline=settled(s,args.ctl)['preferences']
            for limit,parts,choices in ((0,1,5),(2,3,3),(5,5,0)):
                candidate=copy.deepcopy(baseline);candidate['bar']['tray_max_icons']=limit;apply(s,args.ctl,candidate)
                wait_for(lambda n=parts:len(tray_parts())==n)
                assert chooser_count()==choices,(limit,parts,choices)
            apply(s,args.ctl,baseline);wait_for(lambda:len(tray_parts())==5)
            checks['tray-icon-limit-controls-visible-icons-and-overflow']=True
            ctl(s,args.ctl,'tray','toggle','--output',output['id'])
            focus_target(s,pearl,f'tray-choice-{traygen}')
            wait_for(lambda:any('event=tray-choices visible=1' in line for line in pearl.lines))
            one=eventually_status(s,args.ctl,lambda v:v['popup'] is not None)['popup']['rect']
            assert one['height']<=48, ('single tray icon reserves extra vertical space',one)
            geometry=r'event=tray-choices panel=(\d+)x(\d+) image=(\d+)x(\d+) x=([\d.]+) y=([\d.]+)'
            wait_for(lambda:any(re.search(geometry,line) for line in pearl.lines))
            match=next(re.search(geometry,line) for line in reversed(pearl.lines) if re.search(geometry,line))
            pw,ph,iw,ih,x,y=map(float,match.groups())
            assert abs(2*x+iw-pw)<=1 and abs(2*y+ih-ph)<=1, ('tray image is not centered',match.group(0))
            checks['overflow-image-centered-in-panel']=True
            checks['single-overflow-icon-popup-hugs-content']=True
            check_chooser_point(s,args.ctl,fixture,traygen,output,one)
            checks['overflow-tray-sends-pointer-and-keyboard-anchors']=True
            before=sum(r.get('method')=='Activate' for r in records(s))
            key(s,'-k','space')
            wait_for(lambda:sum(r.get('method')=='Activate' for r in records(s))>before)
            key(s,'-k','space')
            wait_for(lambda:sum(r.get('method')=='Activate' for r in records(s))>before+1)
            assert not next(i for i in state(s,args.ctl)['tray']['items'] if i['generation']==traygen)['menu_ready']
            key(s,'-k','Tab');focus_target(s,pearl,f'tray-choice-{traygen}')
            checks['overflow-left-click-activates-application']=True
            capture(s,'tray-chooser-pixmap',output['connector'])
            for index,(title,icon,pixmap,tooltip,identity,expected) in enumerate([
                ('', 'pearl-notifications-symbolic', True, 'Fixture tray tooltip', 'Fixture ID', 'Fixture tray tooltip'),
                ('Tray — αβγ', 'pearl-missing-tray-icon', True, 'Fixture tray tooltip', 'Fixture ID', 'Tray — αβγ'),
                ('x'*513, '', False, 'Fixture tray tooltip', 'Fixture ID', 'Fixture tray tooltip'),
                ('', '', True, '', 'Fixture ID', 'Fixture ID'),
                ('', '', True, '', '', 'Tray application'),
                ('Pearl fixture', '', True, 'Fixture tray tooltip', '', 'Pearl fixture'),
            ]):
                command(fixture,tray_title=title,tray_icon=icon,tray_pixmap=pixmap,tray_tooltip_title=tooltip,tray_id=identity)
                await_state(s,args.ctl,lambda v:next(i for i in v['tray']['items'] if i['generation']==traygen)['image']==pixmap and next(i for i in v['tray']['items'] if i['generation']==traygen)['title']==('' if len(title.encode())>512 else title))
                time.sleep(.3)
                capture(s,f'tray-chooser-variant-{index}',output['connector'])
                title_start=len(pearl.lines)
                key(s,'-M','shift','-k','F10','-m','shift')
                focus_target(s,pearl,'tray-1')
                wait_for(lambda:any(f'event=tray-choices title={expected}' in line for line in pearl.lines[title_start:]))
                focus_target(s,pearl,'tray-back');key(s,'-k','space')
                focus_target(s,pearl,f'tray-choice-{traygen}')
            checks['tray-menu-name-falls-back-through-tooltip-id-and-generic']=True
            key(s,'-M','shift','-k','F10','-m','shift')
            await_state(s,args.ctl,lambda v:next(i for i in v['tray']['items'] if i['generation']==traygen)['menu_ready'])
            focus_target(s,pearl,'tray-1')
            for cycle in range(5):
                focus_target(s,pearl,'tray-back');key(s,'-k','space')
                focus_target(s,pearl,f'tray-choice-{traygen}')
                live=state(s,args.ctl)
                assert live['tray']['count']==5 and next(i for i in live['tray']['items'] if i['generation']==traygen)['nodes']==9
                capture(s,f'tray-chooser-back-{cycle}',output['connector'])
                if cycle==0:
                    command(fixture,tray_is_menu=True);time.sleep(.3);key(s,'-k','space')
                else: key(s,'-M','shift','-k','F10','-m','shift')
                await_state(s,args.ctl,lambda v:next(i for i in v['tray']['items'] if i['generation']==traygen)['menu_ready'])
                focus_target(s,pearl,'tray-1')
            command(fixture,tray_is_menu=False)
            focus_target(s,pearl,'tray-back');key(s,'-k','space')
            focus_target(s,pearl,f'tray-choice-{traygen}')
            start=len(pearl.lines)
            command(fixture,extra_trays=False)
            await_state(s,args.ctl,lambda v:v['tray']['count']==1)
            wait_for(lambda:any('event=tray-choices visible=0' in line for line in pearl.lines[start:]))
            ctl(s,args.ctl,'popup','hide')
            checks['overflow-excludes-bar-items-and-refreshes-after-owner-loss']=True
            checks['tray-repeated-menu-back-keeps-item-and-node-counts-stable']=True
            checks['tray-icon-chooser-title-variants-and-keyboard-menu-opening']=True
            action(s,args.ctl,'tray_activate',generation=traygen);action(s,args.ctl,'tray_secondary',generation=traygen)
            action(s,args.ctl,'tray_menu',generation=traygen);v=await_state(s,args.ctl,lambda v:v['tray']['items'][0]['menu_ready']);menu_revision=v['tray']['items'][0]['menu_revision'];assert v['tray']['items'][0]['nodes']==9
            ctl(s,args.ctl,'tray','toggle','--output',output['id']);time.sleep(.3);capture(s,'tray-menu',output['connector'])
            wait_for(lambda:any('event=tray-choices back=false parent=0 chooser=false' in line for line in pearl.lines))
            navigation_start=len(pearl.lines)
            focus_target(s,pearl,'tray-2');key(s,'-k','space');focus_target(s,pearl,'tray-4');key(s,'-k','space');focus_target(s,pearl,'tray-5');key(s,'-k','space');capture(s,'tray-nested-menu',output['connector'])
            wait_for(lambda:any('event=tray-choices back=true' in line and 'chooser=false' in line for line in pearl.lines[navigation_start:]))
            v=await_state(s,args.ctl,lambda v:v['tray']['items'][0]['menu_revision']>menu_revision);menu_revision=v['tray']['items'][0]['menu_revision']
            action(s,args.ctl,'tray_click',generation=traygen,revision=menu_revision,menu_id=5)
            action(s,args.ctl,'tray_click',generation=traygen,revision=menu_revision,menu_id=6,code=4)
            action(s,args.ctl,'tray_click',generation=traygen,revision=menu_revision,menu_id=8,code=4)
            wait_for(lambda:any(r['kind']=='call' and r['method']=='Event' and r['args'][0]==5 for r in records(s)))
            checks['tray-activation-secondary-and-nested-dbusmenu-keyboard-actions']=True
            navigation_start=len(pearl.lines)
            focus_target(s,pearl,'tray-back');key(s,'-k','space')
            focus_target(s,pearl,'tray-back');key(s,'-k','space')
            focus_target(s,pearl,'tray-2')
            wait_for(lambda:any('event=tray-choices back=false parent=0 chooser=false' in line for line in pearl.lines[navigation_start:]))
            checks['direct-tray-menu-back-stops-at-root']=True
            command(fixture,menu_overflow=True);await_state(s,args.ctl,lambda v:not v['tray']['items'][0]['menu_ready'] and v['tray']['items'][0]['nodes']==0)
            action(s,args.ctl,'tray_click',generation=traygen,revision=menu_revision,menu_id=5,code=4)
            command(fixture,menu_overflow=False);await_state(s,args.ctl,lambda v:v['tray']['items'][0]['menu_ready'])
            command(fixture,bad_pixmap=True);await_state(s,args.ctl,lambda v:not v['tray']['items'][0]['image'])
            checks['malformed-pixmaps-menu-limits-and-stale-menu-rejection']=True
            command(fixture,delay=1000,title='Obsolete reply');time.sleep(.2);command(fixture,release_player=True);await_state(s,args.ctl,lambda v:v['media']['count']==0)
            action(s,args.ctl,'play',generation=gen,code=4);command(fixture,delay=0,title='New owner',own_player=True)
            live=await_state(s,args.ctl,lambda v:v['media']['count']==1 and v['media']['players'][0]['ready']);assert live['media']['players'][0]['generation']!=gen
            time.sleep(1.2);assert state(s,args.ctl)['media']['players'][0]['title']=='New owner'
            command(fixture,release_tray=True);await_state(s,args.ctl,lambda v:v['tray']['count']==0);action(s,args.ctl,'tray_activate',generation=traygen,code=4)
            command(fixture,own_tray=True);command(fixture,register=True);await_state(s,args.ctl,lambda v:v['tray']['count']==1 and v['tray']['items'][0]['ready'])
            checks['owner-loss-restart-and-stale-replies-clean-cards']=True
            second=s.child('second-player',['python3',FIX],input_pipe=True,PEARL_TEST_SUFFIX='Second');second.expect('event=ready')
            live=await_state(s,args.ctl,lambda v:v['media']['count']==2 and all(p['ready'] for p in v['media']['players']))
            secondgen=next(p['generation'] for p in live['media']['players'] if p['name'].endswith('Second'))
            action(s,args.ctl,'select',generation=secondgen);assert state(s,args.ctl)['media']['selected']==secondgen
            second.stop();live=await_state(s,args.ctl,lambda v:v['media']['count']==1);assert live['media']['selected']!=secondgen
            checks['player-selection-falls-back-after-owner-exit']=True
            command(fixture,delay=2000,title='Pending at shutdown');time.sleep(.2)
            ctl(s,args.ctl,'quit');clean(pearl);checks['clean-shutdown']=True
        with PrivateSession(args.output/'ownership') as s:
            s.env['PEARL_TEST_SESSION_LOG']=str(s.output/'clients.jsonl');Path(s.env['PEARL_TEST_SESSION_LOG']).write_text('')
            fixture=s.child('existing-services',['python3',FIX,'--conflict'],input_pipe=True);fixture.expect('event=ready')
            # gvfs keeps GIO's shared bus connection, which cannot survive this session's
            # bus restart; its teardown AddMatch on the dead connection aborts fatal-warnings.
            pearl=s.child('pearl',[args.production_pearl],G_DEBUG='fatal-warnings',GIO_USE_VFS='local');pearl.expect('event=control-ready')
            live=await_state(s,args.ctl,lambda v:v['tray']['external'] and v['tray']['count']==1 and v['tray']['items'][0]['ready'])
            assert not live['notifications']['available'] and not live['tray']['watcher']
            wait_for(lambda:any(r['kind']=='call' and r['method']=='RegisterStatusNotifierHost' for r in records(s)))
            checks['existing-daemon-respected-and-external-watcher-hosting']=True
            fixture.stop();await_state(s,args.ctl,lambda v:v['notifications']['available'] and v['tray']['watcher'] and v['media']['count']==0 and v['tray']['count']==0)
            checks['queued-names-acquired-after-existing-services-exit']=True
            old_bus=next(c for c in s.children if c.logfile.name=='bus.log');old_bus.stop()
            await_state(s,args.ctl,lambda v:not v['connected'])
            bus=s.child('bus-restarted',['dbus-daemon','--nofork','--config-file='+str(s.base/'bus.conf')]);wait_for(lambda:(s.runtime/'bus').is_socket())
            fixture=s.child('clients-restarted',['python3',FIX],input_pipe=True);fixture.expect('event=ready')
            await_state(s,args.ctl,lambda v:v['notifications']['available'] and v['tray']['watcher'] and v['media']['count']==1 and v['media']['players'][0]['ready'],timeout=20)
            command(fixture,register=True);await_state(s,args.ctl,lambda v:v['tray']['count']==1 and v['tray']['items'][0]['ready'])
            checks['production-session-bus-reconnect-restores-protocols']=True
            ctl(s,args.ctl,'quit');clean(pearl)
        result['status']='passed'
    finally: (args.output/'result.json').write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))
if __name__=='__main__': main()
