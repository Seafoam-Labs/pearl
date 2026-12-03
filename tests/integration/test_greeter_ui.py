#!/usr/bin/env python3
"""Real GTK/layer surfaces against fake greetd in private Aqueous. No real PAM."""
import argparse
import hashlib
import struct
import zlib
import json
import os
import subprocess
from pathlib import Path
import socket
import sys
import threading
import time
from types import SimpleNamespace

ROOT=Path(__file__).resolve().parents[2]
sys.path.insert(0,str(ROOT/'scripts'))
from pearl_session import PrivateSession, wait_for
from pearl_session import fixture_prefix, fixture_source
from t00 import Session as T00Session
from test_surfaces import IPC,capture
from test_greeter_ipc import receive,send
from test_lock import metrics


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--greeter',type=Path,required=True)
    parser.add_argument('--idle-seconds',type=int,default=65)
    parser.add_argument('--output',type=Path,default=ROOT/'artifacts/greeter/latest/ui')
    args=parser.parse_args();args.output.mkdir(parents=True,exist_ok=True)
    report={'binary_sha256':hashlib.sha256(args.greeter.read_bytes()).hexdigest(),'evidence':'private Aqueous and fake greetd only','checks':[]}
    with PrivateSession(args.output/'session') as session:
        session.args=SimpleNamespace(aqueous_source=str(fixture_source()));T00Session.input_fixture(session)
        ipc=IPC(session);outputs=list(ipc.outputs().values());primary=outputs[0]['name'];secondary=outputs[1]['name']
        root=session.base/'sessions';root.mkdir()
        # A tiny opaque PNG fixture exercises bounded asset loading on every output.
        def chunk(kind,data):return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
        wallpaper=session.base/'wallpaper.png'
        wallpaper.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',1,1,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b'\x00\x1c\x1a\x22'))+chunk(b'IEND',b''))
        bright=session.base/'bright.png'
        bright.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>IIBBBBB',64,64,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(b''.join(b'\x00'+b'\xff'*192 for _ in range(64))))+chunk(b'IEND',b''))
        report['aqueous']={'path':str(session.aqueous),'sha256':hashlib.sha256(session.aqueous.read_bytes()).hexdigest()}
        (root/'pearl.desktop').write_text('[Desktop Entry]\nType=Application\nName=Pearl (Aqueous)\nExec=/usr/bin/true\nDesktopNames=Aqueous;\n')
        (root/'other.desktop').write_text('[Desktop Entry]\nType=Application\nName=Other desktop\nExec=/usr/bin/true\nDesktopNames=Other;\n')
        config=session.base/'greeter.json'
        passwd=session.base/'passwd'
        # Deliberately non-alphabetical: first discovered user must win.
        passwd.write_text('root:x:0:0::/root:/bin/sh\n'
                          'fixture-user:x:1001:1001::/home/fixture-user:/bin/sh\n'
                          'another-user:x:1002:1002::/home/another-user:/bin/sh\n'
                          'service:x:999:999::/:/bin/sh\n')
        empty_passwd=session.base/'empty-passwd';empty_passwd.write_text('')
        report['screenshots']=[]
        def key(*keys):session.run(['wtype','-s','120',*keys,'-s','120'])
        for theme in ('material_dark','material_light','gtk','solid','contain','bright','light-on-dark','twelve','contrast','small','stale','fingerprint','fingerprint_cancel','accounts-switch','accounts-other','accounts-empty','accounts-disabled','power'):
            accounts_enabled=theme not in ('contrast','accounts-disabled')
            known_accounts=accounts_enabled and theme!='accounts-empty'
            expected_user='another-user' if theme=='accounts-switch' else 'fixture-user'
            config.write_text(json.dumps({'theme':'material_light' if theme=='light-on-dark' else theme if theme in ('material_dark','material_light','gtk') else 'material_dark','roots':[{'path':str(root),'type':'wayland'}],'default_session':'wayland:pearl.desktop','accounts':accounts_enabled,'password_first':False,'handoff_hold':False,'power':theme=='power','remember_session':theme=='material_light','fingerprint_hint':theme=='fingerprint','font_size':24 if theme=='fingerprint' else 16,'wallpaper':str(bright) if theme=='bright' else str(wallpaper) if theme in ('material_light','contain','light-on-dark') else None,'wallpaper_fit':'contain' if theme=='contain' else 'cover','wallpaper_color':'#123456' if theme in ('solid','contain') else None,'clock_12h':theme=='twelve'}))
            if theme=='small':session.run(['wlr-randr','--output',primary,'--scale','2'])
            server=socket.socket(socket.AF_UNIX);path=str(session.base/f'greetd-{theme}.sock');server.bind(path);server.listen();server.settimeout(args.idle_seconds+30)
            errors=[];requests=[];info_ack=threading.Event();allow_success=threading.Event();scan_ready=threading.Event();continue_scan=threading.Event()
            def daemon():
                try:
                    conn,_=server.accept()
                    with conn:
                        conn.settimeout(args.idle_seconds+30)
                        create=receive(conn);requests.append(create)
                        assert create=={'type':'create_session','username':expected_user},create
                        for kind,text in [('info','Touch the fingerprint reader'),('error','Remove finger and retry'),('info','指をセンサーに置いてください · Touch the reader')]:
                            send(conn,{'type':'auth_message','auth_message_type':kind,'auth_message':text})
                            assert receive(conn)=={'type':'post_auth_message_response','response':None}
                        scan_ready.set()
                        assert continue_scan.wait(10)
                        if theme=='fingerprint_cancel':
                            cancel,_=server.accept()
                            with cancel:
                                assert receive(cancel)=={'type':'cancel_session'}
                                send(cancel,{'type':'success'})
                            return
                        if theme!='fingerprint':
                            send(conn,{'type':'auth_message','auth_message_type':'secret','auth_message':'Fixture password:'})
                            answer=receive(conn)
                            assert answer=={'type':'post_auth_message_response','response':'fixture-secret'},answer
                        send(conn,{'type':'auth_message','auth_message_type':'info','auth_message':'Fixture authentication complete'})
                        assert receive(conn)=={'type':'post_auth_message_response','response':None}
                        info_ack.set()
                        assert allow_success.wait(10),'test did not release authentication result'
                        send(conn,{'type':'success'})
                        if theme=='stale':
                            second,_=server.accept()
                            with second:
                                assert receive(second)=={'type':'cancel_session'}
                                send(second,{'type':'success'})
                            return
                        start=receive(conn);requests.append(start)
                        assert start['type']=='start_session' and start['cmd']==['/usr/lib/pearl/pearl-greeter-session']
                        assert 'PEARL_SESSION_ID=wayland:pearl.desktop' in start['env']
                        assert 'XDG_SESSION_TYPE=wayland' in start['env']
                        send(conn,{'type':'success'})
                except Exception as e:errors.append(e)
            thread=threading.Thread(target=daemon,daemon=True);thread.start()
            child=session.child('greeter-'+theme,[args.greeter.resolve()],GREETD_SOCK=path,PEARL_TEST_GREETER_CONFIG=str(config),PEARL_TEST_GREETER_STATE=str(session.base/'selections.json'),PEARL_TEST_GREETER_PASSWD=str(empty_passwd if theme=='accounts-empty' else passwd),GTK_A11Y='test',G_DEBUG='fatal-warnings',**({'PEARL_TEST_GREETER_POWER':'1'} if theme=='power' else {}))
            child.expect('event=greeter-ready')
            if theme in ('bright','material_light','light-on-dark'):
                expected='true' if theme=='bright' else 'false'
                wait_for(lambda:any('event=greeter-clock-shadow enabled='+expected in line for line in child.lines))
            if theme=='light-on-dark':
                wait_for(lambda:any('event=greeter-clock-shadow enabled=false light=true' in line for line in child.lines))
            if theme=='twelve':
                wait_for(lambda:any('event=greeter-clock-format twelve=true' in line for line in child.lines))
            if known_accounts:
                child.expect('event=greeter-account count=2 selected=0 manual=false')
                if theme in ('accounts-switch','accounts-other'):
                    key('-k','space')
                    time.sleep(.3);capture(session,'greeter-'+theme+'-menu',primary)
                    report['screenshots'].append('session/greeter-'+theme+'-menu.png')
                    key('-k','Down',*(['-k','Down'] if theme=='accounts-other' else []),'-k','Return')
                    child.expect('event=greeter-account count=2 selected='+('2 manual=true' if theme=='accounts-other' else '1 manual=false'))
                if theme=='accounts-switch':
                    # Refresh through the real button, preserving the chosen user.
                    key('-k','Tab','-k','Tab','-k','space')
                    wait_for(lambda:sum('event=greeter-ready' in line for line in child.lines)==2)
                    assert sum('count=2 selected=1 manual=false' in line for line in child.lines)==2
            else:
                child.expect('event=greeter-account count=0 selected=0 manual=true')
            if theme=='contrast':
                # Sign in is disabled until the manual username is valid.
                key(*(['-k','Tab']*2),'-k','space')
                child.expect('event=greeter-contrast enabled=true')
                for _ in range(2):key('-M','shift','-k','ISO_Left_Tab','-m','shift')
            if theme=='material_dark':
                time.sleep(2); before=metrics(child.proc.pid);host_before=metrics(session.compositor.proc.pid);time.sleep(args.idle_seconds);after=metrics(child.proc.pid);host_after=metrics(session.compositor.proc.pid)
                report['compositor_idle']={'pss_bytes':host_after['pss_bytes'],'cpu_ticks':host_after['cpu_ticks']-host_before['cpu_ticks'],'interval_seconds':args.idle_seconds}
                report['idle']={'pss_bytes':after['pss_bytes'],'cpu_ticks':after['cpu_ticks']-before['cpu_ticks'],'interval_seconds':args.idle_seconds}
                assert after['pss_bytes']<=150*1024*1024
                assert (after['cpu_ticks']-before['cpu_ticks'])/os.sysconf('SC_CLK_TCK')/args.idle_seconds<.005,report['idle']
            if theme=='material_light':
                session.run(['wlr-randr','--output',secondary,'--off'])
                wait_for(lambda: secondary not in ipc.outputs())
                session.run(['wlr-randr','--output',secondary,'--on'])
                wait_for(lambda: secondary in ipc.outputs())
                capture(session,'greeter-wallpaper-hotplug',secondary)
                from PIL import Image
                assert Image.open(session.output/'greeter-wallpaper-hotplug.png').convert('RGB').getpixel((0,0))==(28,26,34)
            time.sleep(.3);capture(session,'greeter-'+theme,primary)
            report['screenshots'].append('session/greeter-'+theme+'.png')
            if theme in ('solid','contain'):
                from PIL import Image
                with Image.open(session.output/('greeter-'+theme+'.png')) as screenshot:
                    pixels=screenshot.convert('RGB')
                    assert pixels.getpixel((0,0))==(18,52,86)
                    if theme=='contain':assert pixels.getpixel((pixels.width//2,0))==(28,26,34)
            if theme=='bright':
                from PIL import Image
                with Image.open(session.output/'greeter-bright.png') as screenshot:
                    pixels=screenshot.convert('RGB')
                    assert pixels.getpixel((0,0))==(255,255,255)
                    # The white clock must carry a dark drop shadow on white.
                    # Stay above the login card so only clock ink is sampled.
                    band=pixels.crop((pixels.width//5,0,pixels.width*4//5,pixels.height//4))
                    assert any(sum(p)<640 for p in band.getdata()),'no clock shadow pixels on bright wallpaper'
            if theme=='light-on-dark':
                from PIL import Image
                with Image.open(session.output/'greeter-light-on-dark.png') as screenshot:
                    pixels=screenshot.convert('RGB')
                    assert pixels.getpixel((0,0))==(28,26,34)
                    # The floating clock adapts to light text on dark wallpapers.
                    band=pixels.crop((pixels.width//5,0,pixels.width*4//5,pixels.height//4))
                    assert any(sum(p)>600 for p in band.getdata()),'clock did not adapt to light text on dark wallpaper'
            if theme=='power':
                # The cluster hosts restart/power off inline, mirroring the lock
                # (a lock surface cannot map a popup). Never activate Confirm:
                # logind would act on this machine.
                capture(session,'greeter-power-cluster',primary)
                report['screenshots'].append('session/greeter-power-cluster.png')
                key(*(['-k','Tab']*6),'-k','space')
                child.expect('event=greeter-power asking=reboot')
                capture(session,'greeter-power-confirm',primary)
                report['screenshots'].append('session/greeter-power-confirm.png')
                key('-k','Escape')
                child.expect('event=greeter-power asking=none')
                report['checks'].append('power cluster confirms inline and escape backs out')
            if known_accounts and theme!='accounts-other':
                # Account -> desktop -> refresh -> Sign in. No username typing.
                key('-k','Tab','-k','Tab','-k','Tab','-k','Return')
            else:
                key('fixture-user','-k','Return')
            assert scan_ready.wait(5),'scan messages did not advance automatically'
            time.sleep(.3);capture(session,'greeter-scan-'+theme,primary)
            if theme=='fingerprint_cancel':
                key('-k','Escape');continue_scan.set()
                assert child.wait()!=0
                thread.join(3);server.close();assert not errors and len(requests)==1,(errors,requests)
                report['checks'].append('cancel in-flight scan returns to daemon recovery without start');continue
            continue_scan.set()
            if theme!='fingerprint':
                wait_for(lambda:sum('event=greeter-state state=prompt' in line for line in child.lines)>=4)
            if theme=='material_dark':
                # Secondary monitor changes cannot create another prompt controller.
                key('discard-on-output-loss')
                session.run(['wlr-randr','--output',primary,'--off'])
                wait_for(lambda: primary not in ipc.outputs())
                # The card moves to the remaining monitor and clears the unsent response.
                session.run(['wlr-randr','--output',primary,'--on'])
                wait_for(lambda: primary in ipc.outputs())
                capture(session,'greeter-secret-prompt',primary)
            if theme!='fingerprint':
                if known_accounts:
                    time.sleep(.2);capture(session,'greeter-password-'+theme,primary)
                    report['screenshots'].append('session/greeter-password-'+theme+'.png')
                key('fixture-secret','-k','Return')
            assert info_ack.wait(5),'passive message required user input'
            if theme=='stale':
                with (root/'pearl.desktop').open('a') as f:f.write('Comment=changed during authentication\n')
            allow_success.set()
            if theme=='stale':
                child.expect('event=greeter-state state=idle');child.stop()
                thread.join(3);server.close();assert not errors and len(requests)==1,(errors,requests)
                report['checks'].append('changed selection cancels without a start');continue
            assert child.wait()==0,child.lines[-20:]
            thread.join(3);server.close();assert not thread.is_alive() and not errors,(theme,errors)
            assert len(requests)==2
            if theme=='material_light':
                state=json.loads((session.base/'selections.json').read_text());assert state==[{'username':'fixture-user','session':'wayland:pearl.desktop'}]
            if theme=='small':session.run(['wlr-randr','--output',primary,'--scale','1'])
            assert not any('fixture-secret' in line for line in child.lines)
            if theme.startswith('accounts-'):report['checks'].append(theme+' selected username verified by mock greetd; one session start')
            report['checks'].append(theme+' passive scan, '+('no password input' if theme=='fingerprint' else 'password fallback')+' and single handoff')
    report['status']='passed';(args.output/'report.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(report))


if __name__=='__main__':main()
