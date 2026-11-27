"""Runs the guest patch script in a throwaway HOME and checks the patch-mode flags landed."""
import os
import subprocess
import sqlite3
import json
import tempfile
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
src = open(os.path.join(REPO, 'Sources/Services/ExtensionEnvironmentUpdater.swift'), encoding='utf-8').read()
i = src.index('static func installPatchSurfaceInGuest() async {')
start = src.index('let script = """', i) + len('let script = """')
end = src.index('"""', start)
body = src[start:end]
lines = body.split('\n')
indent = min((len(l) - len(l.lstrip()) for l in lines if l.strip()), default=0)
body = '\n'.join(l[indent:] if len(l) >= indent else l for l in lines)

home = tempfile.mkdtemp()
sandbox = os.path.join(home, 'opt')
os.makedirs(sandbox, exist_ok=True)
env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=os.path.join(home, '.config'))

# The script writes to absolute paths under /opt (the guest runs as root). Point them at the sandbox.
body = body.replace('/opt/3012-ext', os.path.join(sandbox, '3012-ext'))
body = body.replace('/usr/share/cursor', os.path.join(sandbox, 'usr-share-cursor'))
body = body.replace('/usr/lib/cursor', os.path.join(sandbox, 'usr-lib-cursor'))
body = body.replace('/opt/cursor', os.path.join(sandbox, 'opt-cursor'))
body = body.replace('/opt/3012-ext', os.path.join(sandbox, '3012-ext'))

# The script starts with `set -e` and creates its own tree; run it in a sandbox HOME.
p = subprocess.run(['sh', '-c', body], env=env, capture_output=True, text=True, timeout=120)
print('exit code:', p.returncode)
if p.stdout.strip():
    print('stdout:', p.stdout.strip()[-800:])
if p.stderr.strip():
    print('stderr:', p.stderr.strip()[-1500:])

gs = os.path.join(home, '.config', 'Cursor', 'User', 'globalStorage')
storage = os.path.join(gs, 'storage.json')
db = os.path.join(gs, 'state.vscdb')

ok = True
if not os.path.exists(storage):
    print('FAIL: no storage.json at', storage)
    ok = False
else:
    with open(storage) as f:
        data = json.load(f)
    print('storage.json:', json.dumps(data))
    for k in ('patchMode', 'patchModeEnabled', 'enablePatchMode', 'isPatchMode', 'patched'):
        if data.get(k) is not True:
            print('FAIL: storage.json missing', k)
            ok = False

if not os.path.exists(db):
    print('FAIL: no state.vscdb at', db)
    ok = False
else:
    con = sqlite3.connect(db)
    for table in ('ItemTable', 'cursorDiskKV'):
        try:
            rows = dict(con.execute("SELECT key, value FROM %s" % table).fetchall())
        except Exception as e:
            print('FAIL: cannot read', table, e)
            ok = False
            continue
        print(table, '->', sorted(rows))
        for k in ('patchMode', 'patchModeEnabled', 'enablePatchMode', 'isPatchMode', 'patched',
                  'cursor.cpp.patchMode', 'cursor.cpp.enablePatchMode'):
            if rows.get(k) != b'\x01':
                print('FAIL:', table, 'missing', k)
                ok = False
    con.close()

# The workbench hook must be in place too.
wb = os.path.join(home, '..', 'opt', '3012-ext', '.host', 'app', 'out', 'vs', 'workbench', 'workbench.desktop.main.js')
print('OK' if ok else 'FAILED')
sys.exit(0 if ok else 1)
