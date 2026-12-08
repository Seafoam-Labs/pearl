#!/usr/bin/env python3
"""Private AccountsService/logind fixture with mutable state; no privileged actions.

Every mutation is appended to ACCOUNTS_FIXTURE_LOG as one JSON line so tests can
assert what crossed the D-Bus boundary. Signals drive the Settings reload path.
"""
import gi
from gi.repository import Gio, GLib
import json, os
from pathlib import Path

address = os.environ['DBUS_SYSTEM_BUS_ADDRESS']
assert address.startswith('unix:path=/tmp/pearl-')
bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
log_path = Path(os.environ['ACCOUNTS_FIXTURE_LOG'])

users = {
    1000: {'UserName': 'pearl-demo', 'RealName': 'Pearl Demo', 'AccountType': 1, 'Locked': False, 'PasswordMode': 0, 'IconFile': ''},
    1001: {'UserName': 'mika', 'RealName': 'Mika Tanaka', 'AccountType': 0, 'Locked': False, 'PasswordMode': 0, 'IconFile': ''},
    1002: {'UserName': 'sam', 'RealName': 'Sam Okafor', 'AccountType': 1, 'Locked': False, 'PasswordMode': 0, 'IconFile': ''},
}
logged = {1000, 1002}
next_uid = 1003


def record(name, args):
    with log_path.open('a') as handle:
        handle.write(json.dumps({'method': name, 'args': args}) + '\n')


def path_for(uid):
    return '/org/freedesktop/Accounts/User%d' % uid


def uid_for(path):
    return int(path.rsplit('User', 1)[1])


def props(uid):
    user = users[uid]
    return {
        'UserName': GLib.Variant('s', user['UserName']),
        'RealName': GLib.Variant('s', user['RealName']),
        'IconFile': GLib.Variant('s', user['IconFile']),
        'Uid': GLib.Variant('t', uid),
        'AccountType': GLib.Variant('i', user['AccountType']),
        'Locked': GLib.Variant('b', user['Locked']),
        'PasswordMode': GLib.Variant('u', user['PasswordMode']),
        'SystemAccount': GLib.Variant('b', False),
        'LocalAccount': GLib.Variant('b', True),
    }


def emit(path, interface, signal, params=None):
    bus.emit_signal(None, path, interface, signal, params)


def method(conn, sender, path, interface, name, args, invocation):
    global next_uid
    values = args.unpack() if args is not None else ()
    if name == 'ListCachedUsers':
        invocation.return_value(GLib.Variant('(ao)', ([path_for(uid) for uid in sorted(users)],)))
    elif name == 'GetAll':
        uid = uid_for(path)
        if uid not in users:
            invocation.return_dbus_error('org.freedesktop.Accounts.Error.Failed', 'No such user')
            return
        invocation.return_value(GLib.Variant('(a{sv})', (props(uid),)))
    elif name == 'CreateUser':
        username, fullname, account_type = values
        record(name, [username, fullname, account_type])
        if any(user['UserName'] == username for user in users.values()):
            invocation.return_dbus_error('org.freedesktop.Accounts.Error.UserExists', 'User exists')
            return
        uid = next_uid
        next_uid += 1
        users[uid] = {'UserName': username, 'RealName': fullname, 'AccountType': account_type, 'Locked': False, 'PasswordMode': 0, 'IconFile': ''}
        register_user(uid)
        emit('/org/freedesktop/Accounts', 'org.freedesktop.Accounts', 'UserAdded', GLib.Variant('(o)', (path_for(uid),)))
        invocation.return_value(GLib.Variant('(o)', (path_for(uid),)))
    elif name == 'DeleteUser':
        uid, remove_files = values
        record(name, [uid, remove_files])
        if uid not in users:
            invocation.return_dbus_error('org.freedesktop.Accounts.Error.Failed', 'No such user')
            return
        del users[uid]
        logged.discard(uid)
        emit('/org/freedesktop/Accounts', 'org.freedesktop.Accounts', 'UserDeleted', GLib.Variant('(o)', (path_for(uid),)))
        invocation.return_value(GLib.Variant('()', ()))
    elif name in ('SetRealName', 'SetIconFile', 'SetPassword', 'SetPasswordHint'):
        uid = uid_for(path)
        # Secrets never enter the fixture log.
        record(name, [uid] + (['<redacted>'] if name == 'SetPassword' else list(values)))
        if name == 'SetRealName':
            users[uid]['RealName'] = values[0]
        elif name == 'SetIconFile':
            users[uid]['IconFile'] = values[0]
        emit(path, 'org.freedesktop.Accounts.User', 'Changed')
        invocation.return_value(GLib.Variant('()', ()))
    elif name == 'SetAccountType':
        uid = uid_for(path)
        record(name, [uid, values[0]])
        users[uid]['AccountType'] = values[0]
        emit(path, 'org.freedesktop.Accounts.User', 'Changed')
        invocation.return_value(GLib.Variant('()', ()))
    elif name == 'SetLocked':
        uid = uid_for(path)
        record(name, [uid, values[0]])
        users[uid]['Locked'] = values[0]
        emit(path, 'org.freedesktop.Accounts.User', 'Changed')
        invocation.return_value(GLib.Variant('()', ()))
    elif name == 'SetPasswordMode':
        uid = uid_for(path)
        record(name, [uid, values[0]])
        users[uid]['PasswordMode'] = values[0]
        emit(path, 'org.freedesktop.Accounts.User', 'Changed')
        invocation.return_value(GLib.Variant('()', ()))
    elif name == 'ListSessions':
        invocation.return_value(GLib.Variant('(a(susso))', ([('c%d' % uid, uid, users[uid]['UserName'], 'seat0', path_for(uid)) for uid in sorted(logged) if uid in users],)))
    else:
        invocation.return_dbus_error('org.freedesktop.DBus.Error.UnknownMethod', 'Unknown fixture method')


def register(path, xml):
    for interface in Gio.DBusNodeInfo.new_for_xml(xml).interfaces:
        bus.register_object(path, interface, method, None, None)


def register_user(uid):
    register(path_for(uid), '<node><interface name="org.freedesktop.DBus.Properties"><method name="GetAll"><arg type="s" direction="in"/><arg type="a{sv}" direction="out"/></method></interface>'
             '<interface name="org.freedesktop.Accounts.User">'
             '<method name="SetRealName"><arg type="s" direction="in"/></method>'
             '<method name="SetIconFile"><arg type="s" direction="in"/></method>'
             '<method name="SetAccountType"><arg type="i" direction="in"/></method>'
             '<method name="SetLocked"><arg type="b" direction="in"/></method>'
             '<method name="SetPassword"><arg type="s" direction="in"/><arg type="s" direction="in"/></method>'
             '<method name="SetPasswordMode"><arg type="i" direction="in"/></method>'
             '<signal name="Changed"/></interface></node>')


register('/org/freedesktop/Accounts', '<node><interface name="org.freedesktop.Accounts">'
         '<method name="ListCachedUsers"><arg type="ao" direction="out"/></method>'
         '<method name="CreateUser"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="i" direction="in"/><arg type="o" direction="out"/></method>'
         '<method name="DeleteUser"><arg type="x" direction="in"/><arg type="b" direction="in"/></method>'
         '<signal name="UserAdded"><arg type="o"/></signal><signal name="UserDeleted"><arg type="o"/></signal>'
         '</interface></node>')
for uid in list(users):
    register_user(uid)
register('/org/freedesktop/login1', '<node><interface name="org.freedesktop.login1.Manager"><method name="ListSessions"><arg type="a(susso)" direction="out"/></method></interface></node>')
owners = [Gio.bus_own_name_on_connection(bus, name, Gio.BusNameOwnerFlags.NONE, None, None) for name in ('org.freedesktop.Accounts', 'org.freedesktop.login1')]
GLib.timeout_add(100, lambda: (print('event=ready', flush=True), False)[1])
GLib.MainLoop().run()
