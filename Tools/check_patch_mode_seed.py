"""Checks the guest patch-mode seeding: the storage.json one-liner and the sqlite rows."""
import json
import os
import sqlite3
import tempfile

GS = tempfile.mkdtemp()
storage = os.path.join(GS, 'storage.json')

with open(storage, 'w') as f:
    json.dump({"telemetry.machineId": "abc"}, f)

code = ("import json,sys;p=sys.argv[1];"
        "d=json.load(open(p)) if __import__('os').path.exists(p) else {};"
        "d=d if isinstance(d,dict) else {};"
        "[d.setdefault(k,True) for k in ('patchMode','patchModeEnabled','enablePatchMode','isPatchMode','patched')];"
        "d.setdefault('cursorRules2.0Hash','0123456789abcdef0123456789abcdef');"
        "json.dump(d,open(p,'w'),indent=2)")
rc = os.system("python3 -c \"%s\" '%s' 2>/dev/null || true" % (code, storage))

with open(storage) as f:
    data = json.load(f)
print('storage.json:', json.dumps(data, indent=2))
for k in ('patchMode', 'patchModeEnabled', 'enablePatchMode', 'isPatchMode', 'patched'):
    assert data.get(k) is True, k
assert data['telemetry.machineId'] == 'abc'

db = os.path.join(GS, 'state.vscdb')
con = sqlite3.connect(db)
for table in ('ItemTable', 'cursorDiskKV'):
    con.execute("CREATE TABLE IF NOT EXISTS %s (key TEXT PRIMARY KEY, value BLOB);" % table)
    for key in ('patchMode', 'patchModeEnabled', 'enablePatchMode', 'isPatchMode', 'patched'):
        con.execute("INSERT OR REPLACE INTO %s (key, value) VALUES (?, x'01');" % table, (key,))
        con.execute("INSERT OR REPLACE INTO %s (key, value) VALUES (?, x'01');" % table, ("cursor.cpp." + key,))
    con.execute("INSERT OR REPLACE INTO %s (key, value) VALUES ('cursorRules2.0Hash', '0123456789abcdef0123456789abcdef');" % table)
con.commit()
for table in ('ItemTable', 'cursorDiskKV'):
    rows = dict(con.execute("SELECT key, value FROM %s" % table).fetchall())
    print(table, '->', sorted(rows))
    assert rows['patchMode'] == b'\x01'
    assert rows['cursor.cpp.enablePatchMode'] == b'\x01'
con.close()
print('OK: patch-mode flags land in storage.json and state.vscdb')
