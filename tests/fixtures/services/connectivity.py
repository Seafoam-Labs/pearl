#!/usr/bin/env python3
"""Private NetworkManager/BlueZ peers. Logs record outcomes, never secret values."""
import argparse, json, os, sys
from pathlib import Path
from gi.repository import Gio, GLib
assert os.environ['DBUS_SYSTEM_BUS_ADDRESS'].startswith('unix:path=/tmp/pearl-dev-')
parser=argparse.ArgumentParser(); parser.add_argument('service',choices=['network','bluetooth','systemd']); args=parser.parse_args()
bus=Gio.bus_get_sync(Gio.BusType.SYSTEM,None); loop=GLib.MainLoop()
log=Path(os.environ['PEARL_TEST_CONNECTIVITY_LOG'])
V=GLib.Variant
NM='org.freedesktop.NetworkManager'; NR='/org/freedesktop/NetworkManager'; ND=NR+'/Devices/1'; AP=NR+'/AccessPoint/1'; SP=NR+'/Settings/1'; ACTIVE=NR+'/ActiveConnection/1'
BA='/org/bluez/hci0'; BD=BA+'/dev_00_11_22_33_44_55'
SD='org.freedesktop.systemd1'; SDP='/org/freedesktop/systemd1'; UNIT=SDP+'/unit/bluetooth_2eservice'
unit_active=True; unit_file='enabled'; unit_present=True; unit_masked=False; unit_loaded=True; unit_gc=False; unit_file_present=True; slow_stop=False; job_id=0
agent=None; delay=150; reject=False; prompt_kind='confirm'; activation_delay=0; attempt=0; pairing=None; saved_retry=False; fail_device=False
objects={}; registrations={}; saved={}; available=[SP]; last_profile=None; next_profile=2
def record(kind,**values):
    with log.open('a') as f: f.write(json.dumps(dict(service=args.service,kind=kind,**values))+'\n')
def later(ms,fn):
    def run(): fn(); return False
    GLib.timeout_add(ms,run)
def unit_signal(method):
    bus.emit_signal(None,SDP,SD+'.Manager',method,V('(so)',('bluetooth.service',UNIT)))
def unload_unit():
    global unit_loaded
    if not unit_present or not unit_loaded or unit_active: return
    unit_loaded=False
    record('unit-gc')
    unit_signal('UnitRemoved')
def changed(path,iface,values):
    if path in objects and iface in objects[path]: objects[path][iface].update(values)
    bus.emit_signal(None,path,'org.freedesktop.DBus.Properties','PropertiesChanged',V('(sa{sv}as)',(iface,values,[])))
def method_xml(name,ins='',outs=''):
    # Signature fields are passed as space-separated complete types.
    return f'<method name="{name}">'+''.join(f'<arg type="{t}" direction="{direction}"/>' for direction,s in [('in',ins),('out',outs)] for t in s.split())+'</method>'
propsxml=method_xml('GetAll','s','a{sv}')+method_xml('Get','s s','v')+method_xml('Set','s s v')
def register(path,iface,props,methods=''):
    objects.setdefault(path,{})[iface]=props
    xml=f'<node><interface name="{iface}">{methods}'+''.join(f'<property name="{k}" type="{v.get_type_string()}" access="read"/>' for k,v in props.items())+'</interface></node>'
    info=Gio.DBusNodeInfo.new_for_xml(xml)
    registrations.setdefault(path,[]).append(bus.register_object(path,info.interfaces[0],method,lambda c,s,p,i,n:objects[p][i][n],None))
    if len(registrations[path])==1:
        info=Gio.DBusNodeInfo.new_for_xml('<node><interface name="org.freedesktop.DBus.Properties">'+propsxml+'</interface></node>')
        registrations[path].append(bus.register_object(path,info.interfaces[0],method,None,None))
def create_profile(settings,ssid):
    """Register the persistent profile a create call implies. Pearl sends no id, so name it after the network."""
    global last_profile,next_profile
    path=NR+'/Settings/%d'%next_profile; next_profile+=1
    register(path,NM+'.Settings.Connection',{},method_xml('GetSettings','','a{sa{sv}}')+method_xml('Delete'))
    saved[path]={'connection':{'id':V('s',bytes(ssid).decode('utf-8','replace')),'type':V('s','802-11-wireless'),'autoconnect':V('b',True)},'802-11-wireless':{'ssid':V('ay',ssid)},'802-11-wireless-security':{'key-mgmt':V('s',settings.get('802-11-wireless-security',{}).get('key-mgmt','wpa-psk'))}}
    available.append(path); last_profile=path
    changed(ND,NM+'.Device',{'AvailableConnections':V('ao',list(available))})
    return path
def delete_profile(path,invocation):
    removed=objects.pop(path,{}); saved.pop(path,None)
    if path in available: available.remove(path)
    changed(ND,NM+'.Device',{'AvailableConnections':V('ao',list(available))})
    bus.emit_signal(None,'/org/freedesktop',manager,'InterfacesRemoved',V('(oas)',(path,list(removed))))
    invocation.return_value(V('()',())); record('deleted',path=path)
def invoke_agent(method,params,signature,callback):
    if agent is None: callback(None,'missing-agent'); return
    dest,path,iface=agent
    def done(conn,res):
        try: value=conn.call_finish(res); callback(value,None)
        except GLib.Error as e: callback(None,Gio.DBusError.get_remote_error(e) or 'transport')
    bus.call(dest,path,iface,method,params,GLib.VariantType.new(signature),Gio.DBusCallFlags.NONE,95000,None,done)
def nm_auth(seq,ssid,profile,retry=False):
    global last_profile
    if seq!=attempt: return
    settings={'connection':{'id':V('s','Fixture Wi-Fi'),'type':V('s','802-11-wireless')},'802-11-wireless':{'ssid':V('ay',ssid)},'802-11-wireless-security':{'key-mgmt':V('s','sae' if bytes(ssid)==b'Fixture WPA3' else 'wpa-psk')}}
    def answered(value,error):
        if seq!=attempt: return
        if error:
            record('secret-cancelled',error=error)
            # Hold the failed state so Pearl can observe it; a real daemon does not reset it either.
            if not fail_device: changed(ND,NM+'.Device',{'State':V('u',30)})
            return
        # Compare in memory; never print reply, input, or a hash of the password.
        secret=value.unpack()[0].get('802-11-wireless-security',{}).get('psk')
        valid=secret=='fixture-wifi-password'
        record('secret-answer',accepted=valid)
        if not valid:
            if fail_device: changed(ND,NM+'.Device',{'State':V('u',120)}); return
            later(100,lambda:nm_auth(seq,ssid,profile,True)); return
        changed(ND,NM+'.Device',{'State':V('u',100),'ActiveConnection':V('o',ACTIVE)})
        changed(NR,NM,{'Connectivity':V('u',4)})
    last_profile=profile
    invoke_agent('GetSecrets',V('(a{sa{sv}}osasu)',(settings,profile,'802-11-wireless-security',[],3 if retry else 1)),'(a{sa{sv}})',answered)
def method(connection,sender,path,iface,name,params,invocation):
    global agent,attempt,pairing,unit_active,unit_file,unit_loaded,job_id
    values=params.unpack()
    if iface=='org.freedesktop.DBus.ObjectManager':
        invocation.return_value(V('(a{oa{sa{sv}}})',(objects,))); return
    if iface=='org.freedesktop.DBus.Properties':
        if path==UNIT and not unit_loaded: invocation.return_dbus_error(SD+'.NoSuchUnit','No such unit'); return
        target=objects[path][values[0]]
        if name=='GetAll': invocation.return_value(V('(a{sv})',(target,))); return
        if name=='Get': invocation.return_value(V('(v)',(target[values[1]],))); return
        if name=='Set':
            interface,key,value=values
            def apply():
                if reject: invocation.return_dbus_error('org.freedesktop.DBus.Error.AccessDenied','Denied by fixture'); record('property-denied'); return
                changed(path,interface,{key:V('b',value)}); invocation.return_value(V('()',())); record('property',key=key,value=value)
            later(delay,apply); return
    if iface==SD+'.Manager':
        if name=='Subscribe': invocation.return_value(V('()',())); return
        if name=='GetUnitFileState':
            # Real systemd reports an absent unit file as FileNotFound, while GetUnit uses NoSuchUnit for unloaded units.
            if not unit_present or not unit_file_present: invocation.return_dbus_error('org.freedesktop.DBus.Error.FileNotFound','No such file or directory'); return
            invocation.return_value(V('(s)',('masked' if unit_masked else unit_file,))); return
        if name=='GetUnit':
            if not unit_present or not unit_loaded: invocation.return_dbus_error(SD+'.NoSuchUnit','No such unit'); return
            invocation.return_value(V('(o)',(UNIT,))); return
        if name=='LoadUnit':
            record('LoadUnit',unit=values[0])
            if not unit_present: invocation.return_dbus_error(SD+'.NoSuchUnit','No such unit'); return
            if not unit_loaded:
                unit_loaded=True
                unit_signal('UnitNew')
            invocation.return_value(V('(o)',(UNIT,)))
            if unit_gc and not unit_active: later(20,unload_unit)
            return
        if name in ('StartUnit','StopUnit'):
            if reject: invocation.return_dbus_error('org.freedesktop.DBus.Error.AccessDenied','Denied by fixture'); record('service-denied',method=name); return
            if name=='StartUnit' and unit_masked: invocation.return_dbus_error(SD+'.UnitMasked','Unit is masked'); return
            if name=='StartUnit' and not unit_loaded:
                unit_loaded=True
                unit_signal('UnitNew')
            job_id+=1; job=SDP+'/job/%d'%job_id; jid=job_id; record(name)
            invocation.return_value(V('(o)',(job,)))
            def apply():
                global unit_active
                if name=='StopUnit' and slow_stop:
                    # Hold a deactivating state so a reload mid-stop can be tested.
                    changed(UNIT,SD+'.Unit',{'ActiveState':V('s','deactivating'),'SubState':V('s','deactivating')})
                    def finish_stop():
                        global unit_active
                        unit_active=False
                        changed(UNIT,SD+'.Unit',{'ActiveState':V('s','inactive'),'SubState':V('s','dead')})
                        bus.emit_signal(None,SDP,SD+'.Manager','JobRemoved',V('(uoss)',(jid,job,'bluetooth.service','done')))
                        if unit_gc: later(20,unload_unit)
                    later(delay*3,finish_stop); return
                unit_active=name=='StartUnit'
                changed(UNIT,SD+'.Unit',{'ActiveState':V('s','active' if unit_active else 'inactive'),'SubState':V('s','running' if unit_active else 'dead')})
                bus.emit_signal(None,SDP,SD+'.Manager','JobRemoved',V('(uoss)',(jid,job,'bluetooth.service','done')))
                if unit_gc and not unit_active: later(20,unload_unit)
            later(delay,apply); return
        if name in ('EnableUnitFiles','DisableUnitFiles'):
            if reject: invocation.return_dbus_error('org.freedesktop.DBus.Error.AccessDenied','Denied by fixture'); record('service-denied',method=name); return
            if not unit_present: invocation.return_dbus_error(SD+'.NoSuchUnit','No such unit'); return
            if name=='EnableUnitFiles' and unit_masked: invocation.return_dbus_error(SD+'.UnitMasked','Unit is masked'); return
            unit_file='enabled' if name=='EnableUnitFiles' else 'disabled'
            changed(UNIT,SD+'.Unit',{'UnitFileState':V('s',unit_file)}); record(name)
            invocation.return_value(V('(ba(sss))',(True,[])) if name=='EnableUnitFiles' else V('(a(sss))',([],))); return
        invocation.return_dbus_error('org.freedesktop.DBus.Error.UnknownMethod','Unknown method'); return
    if name in ('RegisterWithCapabilities','RegisterAgent'):
        agent=(sender, NR+'/SecretAgent' if args.service=='network' else values[0], NM+'.SecretAgent' if args.service=='network' else 'org.bluez.Agent1')
        record('agent-registered',destination=sender); invocation.return_value(V('()',())); return
    if name=='GetSettings': invocation.return_value(V('(a{sa{sv}})',(saved[path],))); return
    if name=='Delete': delete_profile(path,invocation); return
    if name=='RequestScan':
        record('scan'); later(delay,lambda:invocation.return_value(V('()',()))); return
    if name in ('ActivateConnection','AddAndActivateConnection2'):
        attempt+=1; seq=attempt
        if name=='AddAndActivateConnection2':
            settings,device,ap,options=values
            assert 'persist' not in options and settings['connection']['autoconnect'] is True
            if ap!=NR+'/AccessPoint/3': assert 'psk-flags' not in settings['802-11-wireless-security']
            ssid=objects[ap][NM+'.AccessPoint']['Ssid'].unpack(); profile=create_profile(settings,ssid)
            record('activate-new',persisted=True,autoconnect=True,profile=profile)
        else:
            profile,device,ap=values; ssid=b'Fixture Secure'; record('activate-saved')
        changed(ND,NM+'.Device',{'State':V('u',40),'ActiveConnection':V('o',ACTIVE)})
        def reply():
            invocation.return_value(V('(ooa{sv})',(profile,ACTIVE,{})) if name=='AddAndActivateConnection2' else V('(o)',(ACTIVE,)))
            if seq==attempt:
                if name=='AddAndActivateConnection2' and ap==NR+'/AccessPoint/3': changed(ND,NM+'.Device',{'State':V('u',100)})
                else: later(80,lambda:nm_auth(seq,ssid,profile))
        later(activation_delay,reply); return
    if args.service=='network' and name in ('Disconnect','DeactivateConnection'):
        attempt+=1
        invoke_agent('CancelGetSecrets',V('(os)',(last_profile or SP,'802-11-wireless-security')),'()',lambda v,e:None)
        changed(ND,NM+'.Device',{'State':V('u',30),'ActiveConnection':V('o','/')}); invocation.return_value(V('()',())); record('disconnect'); return
    if name in ('StartDiscovery','StopDiscovery'):
        def apply():
            changed(BA,'org.bluez.Adapter1',{'Discovering':V('b',name=='StartDiscovery')}); invocation.return_value(V('()',())); record(name)
        later(delay,apply); return
    if name=='Pair':
        pairing=invocation; record('pair-started')
        def answered(value,error):
            global pairing
            if pairing is None: return
            current=pairing; pairing=None
            valid=error is None and not reject
            if value is not None and prompt_kind=='passkey': valid=value.unpack()[0]==42
            if value is not None and prompt_kind=='pin': valid=value.unpack()[0]=='000042'
            if valid:
                if path in objects: changed(path,'org.bluez.Device1',{'Paired':V('b',True)})
                current.return_value(V('()',())); record('pair-accepted')
            else: current.return_dbus_error('org.bluez.Error.AuthenticationRejected','Rejected'); record('pair-rejected')
        def ask():
            if pairing is None: return
            spec={'confirm':('RequestConfirmation',V('(ou)',(path,42)),'()'), 'passkey':('RequestPasskey',V('(o)',(path,)),'(u)'), 'pin':('RequestPinCode',V('(o)',(path,)),'(s)'), 'authorize':('RequestAuthorization',V('(o)',(path,)),'()'), 'display':('DisplayPasskey',V('(ouq)',(path,42,0)),'()')}
            m,p,sig=spec[prompt_kind]; invoke_agent(m,p,sig,answered)
        later(delay,ask); return
    if name=='CancelPairing':
        current=pairing; pairing=None
        invoke_agent('Cancel',None,'()',lambda v,e:None)
        if current: current.return_dbus_error('org.bluez.Error.AuthenticationCanceled','Cancelled')
        invocation.return_value(V('()',())); record('pair-cancelled'); return
    if args.service=='bluetooth' and name in ('Connect','Disconnect'):
        def apply():
            if path in objects: changed(path,'org.bluez.Device1',{'Connected':V('b',name=='Connect')})
            invocation.return_value(V('()',())); record(name)
        later(delay,apply); return
    invocation.return_dbus_error('org.freedesktop.DBus.Error.UnknownMethod','Unknown method')

manager='org.freedesktop.DBus.ObjectManager'
register('/org/freedesktop' if args.service=='network' else '/',manager,{},method_xml('GetManagedObjects','','a{oa{sa{sv}}}'))
if args.service=='network':
    register(NR,NM,{'WirelessEnabled':V('b',True),'WirelessHardwareEnabled':V('b',True),'Connectivity':V('u',1)},method_xml('AddAndActivateConnection2','a{sa{sv}} o o a{sv}','o o a{sv}')+method_xml('ActivateConnection','o o o','o')+method_xml('DeactivateConnection','o'))
    register(NR+'/AgentManager',NM+'.AgentManager',{},method_xml('RegisterWithCapabilities','s u'))
    register(ND,NM+'.Device',{'DeviceType':V('u',2),'Interface':V('s','test_wlan0'),'Managed':V('b',True),'State':V('u',30),'ActiveConnection':V('o','/'),'AvailableConnections':V('ao',list(available))},method_xml('Disconnect'))
    ap_paths=[NR+'/AccessPoint/'+str(i) for i in range(1,5)]
    register(ND,NM+'.Device.Wireless',{'AccessPoints':V('ao',ap_paths),'ActiveAccessPoint':V('o','/')},method_xml('RequestScan','a{sv}'))
    for path,ssid,bits in zip(ap_paths,[b'Fixture Secure',b'Fixture WPA3',b'Guest Wi-Fi',b'Enterprise'],[0x100,0x400,0,0x200]):
        register(path,NM+'.AccessPoint',{'Ssid':V('ay',ssid),'Flags':V('u',int(bits!=0)),'WpaFlags':V('u',0),'RsnFlags':V('u',bits),'Strength':V('y',78)})
    register(SP,NM+'.Settings.Connection',{},method_xml('GetSettings','','a{sa{sv}}'))
    saved[SP]={'connection':{'id':V('s','Saved secure network'),'type':V('s','802-11-wireless')},'802-11-wireless':{'ssid':V('ay',b'Fixture Secure')},'802-11-wireless-security':{'key-mgmt':V('s','wpa-psk')}}
elif args.service=='bluetooth':
    register('/org/bluez','org.bluez.AgentManager1',{},method_xml('RegisterAgent','o s'))
    register(BA,'org.bluez.Adapter1',{'Alias':V('s','Desktop Bluetooth'),'Powered':V('b',True),'Discovering':V('b',False)},method_xml('StartDiscovery')+method_xml('StopDiscovery'))
    register(BD,'org.bluez.Device1',{'Adapter':V('o',BA),'Alias':V('s','Fixture headphones'),'Address':V('s','00:11:22:33:44:55'),'Paired':V('b',False),'Trusted':V('b',False),'Connected':V('b',False),'Blocked':V('b',False)},''.join(method_xml(x) for x in ('Pair','CancelPairing','Connect','Disconnect')))
if args.service=='systemd':
    register(SDP,SD+'.Manager',{},method_xml('Subscribe')+method_xml('LoadUnit','s','o')+method_xml('GetUnit','s','o')+method_xml('GetUnitFileState','s','s')+method_xml('StartUnit','s s','o')+method_xml('StopUnit','s s','o')+method_xml('EnableUnitFiles','as b b','b a(sss)')+method_xml('DisableUnitFiles','as b','a(sss)'))
    register(UNIT,SD+'.Unit',{'ActiveState':V('s','active'),'SubState':V('s','running'),'UnitFileState':V('s','enabled')})
name=NM if args.service=='network' else 'org.bluez' if args.service=='bluetooth' else SD
bus.call_sync('org.freedesktop.DBus','/org/freedesktop/DBus','org.freedesktop.DBus','RequestName',V('(su)',(name,0)),GLib.VariantType.new('(u)'),Gio.DBusCallFlags.NONE,2000,None)
def command(channel,condition):
    global delay,reject,prompt_kind,activation_delay,agent,fail_device,unit_active,unit_file,unit_present,unit_masked,unit_loaded,unit_gc,unit_file_present,slow_stop
    line=sys.stdin.readline()
    if not line: loop.quit(); return False
    data=json.loads(line)
    if 'delay' in data: delay=data['delay']
    if 'reject' in data: reject=data['reject']
    if 'prompt' in data: prompt_kind=data['prompt']
    if 'activation_delay' in data: activation_delay=data['activation_delay']
    if 'fail_device' in data: fail_device=data['fail_device']
    if 'paired' in data: changed(BD,'org.bluez.Device1',{'Paired':V('b',data['paired'])})
    if 'remove' in data:
        path=data['remove']; removed=objects.pop(path,{})
        bus.emit_signal(None,'/org/freedesktop' if args.service=='network' else '/',manager,'InterfacesRemoved',V('(oas)',(path,list(removed))))
        record('removed')
    if 'owner' in data:
        op='RequestName' if data['owner'] else 'ReleaseName'; sig='(su)' if data['owner'] else '(s)'; val=(name,0) if data['owner'] else (name,)
        bus.call_sync('org.freedesktop.DBus','/org/freedesktop/DBus','org.freedesktop.DBus',op,V(sig,val),GLib.VariantType.new('(u)'),Gio.DBusCallFlags.NONE,2000,None)
    if 'cancel_agent' in data:
        if args.service=='network': invoke_agent('CancelGetSecrets',V('(os)',(last_profile or SP,'802-11-wireless-security')),'()',lambda v,e:None)
        else: invoke_agent('Cancel',None,'()',lambda v,e:None)
    if 'saved_label' in data:
        saved[SP]['connection']['id']=V('s',data['saved_label'])
        bus.emit_signal(None,SP,NM+'.Settings.Connection','Updated',None)
    if 'hardware' in data: changed(NR,NM,{'WirelessHardwareEnabled':V('b',data['hardware'])})
    if 'extra_adapter' in data:
        dev=NR+'/Devices/2'; ap=NR+'/AccessPoint/extra'
        register(dev,NM+'.Device',{'DeviceType':V('u',2),'Interface':V('s','usb_wifi'),'Managed':V('b',True),'State':V('u',30),'ActiveConnection':V('o','/'),'AvailableConnections':V('ao',[])},method_xml('Disconnect'))
        register(dev,NM+'.Device.Wireless',{'AccessPoints':V('ao',[ap]),'ActiveAccessPoint':V('o','/')},method_xml('RequestScan','a{sv}'))
        register(ap,NM+'.AccessPoint',{'Ssid':V('ay',b'Fixture Secure'),'Flags':V('u',1),'WpaFlags':V('u',0),'RsnFlags':V('u',0x100),'Strength':V('y',90)})
        changed(NR,NM,{'Connectivity':V('u',1)})
    if 'extra_aps' in data:
        paths=list(objects[ND][NM+'.Device.Wireless']['AccessPoints'].unpack())
        for i in range(data['extra_aps']):
            ap=NR+'/AccessPoint/more'+str(i);paths.append(ap)
            register(ap,NM+'.AccessPoint',{'Ssid':V('ay',('Nearby network %02d'%i).encode()),'Flags':V('u',1),'WpaFlags':V('u',0),'RsnFlags':V('u',0x100),'Strength':V('y',45+i%45)})
        changed(ND,NM+'.Device.Wireless',{'AccessPoints':V('ao',paths)})
    if 'bssid_mesh' in data:
        paths=list(objects[ND][NM+'.Device.Wireless']['AccessPoints'].unpack())
        spec=data['bssid_mesh']; networks=spec.get('networks',8); bssids=spec.get('bssids',10)
        for i in range(networks*bssids):
            ap=NR+'/AccessPoint/mesh'+str(i); paths.append(ap)
            register(ap,NM+'.AccessPoint',{'Ssid':V('ay',('Mesh network %02d'%(i%networks)).encode()),'Flags':V('u',1),'WpaFlags':V('u',0),'RsnFlags':V('u',0x100),'Strength':V('y',30+i%40)})
        guest=NR+'/AccessPoint/guest-portal'; paths.append(guest)
        register(guest,NM+'.AccessPoint',{'Ssid':V('ay',b'Guest Portal'),'Flags':V('u',0),'WpaFlags':V('u',0),'RsnFlags':V('u',0),'Strength':V('y',55)})
        changed(ND,NM+'.Device.Wireless',{'AccessPoints':V('ao',paths)})
    if 'duplicate_ap' in data:
        ap=NR+'/AccessPoint/duplicate'
        register(ap,NM+'.AccessPoint',{'Ssid':V('ay',b'Fixture Secure'),'Flags':V('u',1),'WpaFlags':V('u',0),'RsnFlags':V('u',0x100),'Strength':V('y',98)})
        paths=list(objects[ND][NM+'.Device.Wireless']['AccessPoints'].unpack());paths.append(ap)
        changed(ND,NM+'.Device.Wireless',{'AccessPoints':V('ao',paths)})
    if 'ethernet' in data:
        dev=NR+'/Devices/wired'
        register(dev,NM+'.Device',{'DeviceType':V('u',1),'Interface':V('s','enp3s0'),'Managed':V('b',True),'State':V('u',100),'ActiveConnection':V('o',NR+'/ActiveConnection/wired'),'AvailableConnections':V('ao',[])},method_xml('Disconnect'))
        changed(NR,NM,{'Connectivity':V('u',4)})
    if 'active_ap' in data:
        changed(ND,NM+'.Device.Wireless',{'ActiveAccessPoint':V('o',data['active_ap'])})
        changed(ND,NM+'.Device',{'State':V('u',100),'ActiveConnection':V('o',ACTIVE)})
        register(ACTIVE,NM+'.Connection.Active',{'Connection':V('o',SP)})
        changed(NR,NM,{'Connectivity':V('u',4)})
    if 'overflow' in data:
        for i in range(data['overflow']): objects[f'/fixture/extra_{i}']={'org.fixture.Empty':{}}
        changed(NR,NM,{'Connectivity':V('u',1)})
    if 'refresh' in data:
        changed(NR,NM,{'Connectivity':V('u',data['refresh'])})
    if 'unit_active' in data:
        unit_active=data['unit_active']
        changed(UNIT,SD+'.Unit',{'ActiveState':V('s','active' if unit_active else 'inactive'),'SubState':V('s','running' if unit_active else 'dead')})
    if 'unit_file' in data:
        unit_file=data['unit_file']
        changed(UNIT,SD+'.Unit',{'UnitFileState':V('s',unit_file)})
    if 'unit_masked' in data:
        unit_masked=data['unit_masked']
        changed(UNIT,SD+'.Unit',{'UnitFileState':V('s','masked' if unit_masked else unit_file)})
    if 'unit_gc' in data:
        unit_gc=data['unit_gc']
    if 'slow_stop' in data:
        slow_stop=data['slow_stop']
    if 'unit_file_present' in data:
        unit_file_present=data['unit_file_present']
        changed(UNIT,SD+'.Unit',{'UnitFileState':V('s',unit_file if unit_file_present else '')})
    if 'daemon_reload' in data:
        bus.emit_signal(None,SDP,SD+'.Manager','Reloading',V('(b)',(True,)))
        def finish_reload():
            global unit_loaded
            if data.get('reload_unload') and not unit_active:
                unit_loaded=False
                unit_signal('UnitRemoved')
            bus.emit_signal(None,SDP,SD+'.Manager','Reloading',V('(b)',(False,)))
        later(delay,finish_reload)
    if 'unit_loaded' in data:
        unit_loaded=data['unit_loaded']
        if not unit_loaded:
            unit_active=False
            changed(UNIT,SD+'.Unit',{'ActiveState':V('s','inactive'),'SubState':V('s','dead')})
        unit_signal('UnitNew' if unit_loaded else 'UnitRemoved')
    if 'unit_present' in data:
        unit_present=data['unit_present']
        unit_loaded=unit_present
        unit_signal('UnitNew' if unit_present else 'UnitRemoved')
    print('command='+json.dumps(data,sort_keys=True),flush=True); return True
GLib.io_add_watch(sys.stdin,GLib.IO_IN|GLib.IO_HUP,command)
print('event=ready',flush=True); loop.run()
