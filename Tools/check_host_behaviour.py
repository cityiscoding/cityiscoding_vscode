"""Behaviour checks for the Cityiscoding extension host (v30).

Runs the extracted host script under Node with a fake `vscode`-less extension so that:
  1. a language-model provider that returns an empty list at first (the "model chưa có" case)
     is retried and the models eventually reach the app;
  2. an account switch picks the account the app already signed in to, without opening a picker.

Usage: python3 Tools/check_host_behaviour.py
"""
import json
import os
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
HOST = '/tmp/host.js'


def extract_host():
    src = open(os.path.join(REPO, 'Sources/Services/ExtensionHostScript.swift'), encoding='utf-8').read()
    i = src.index('static let source = #"""')
    start = src.index('\n', i) + 1
    end = src.index('"""#', start)
    body = src[start:end]
    with open(HOST, 'w', encoding='utf-8') as f:
        f.write(body)
    return body


def write_extension(root, main_js):
    ext = os.path.join(root, 'ext')
    os.makedirs(ext, exist_ok=True)
    with open(os.path.join(ext, 'package.json'), 'w') as f:
        json.dump({'name': 'probe', 'publisher': 'test', 'version': '1.0.0', 'main': 'main.js'}, f)
    with open(os.path.join(ext, 'main.js'), 'w') as f:
        f.write(main_js)
    return ext


def run_host(ext, root, extra_args=None, seconds=14):
    cmd = ['node', HOST, '--ext', ext, '--workspace', os.path.join(root, 'ws'),
           '--inbox', os.path.join(root, 'inbox'), '--serve']
    if extra_args:
        cmd += extra_args
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        out, _ = proc.communicate(timeout=seconds)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
    events = []
    for line in (out or '').splitlines():
        line = line.strip()
        if line.startswith('@@3012 '):
            try:
                events.append(json.loads(line[7:]))
            except Exception:
                pass
    return events


def test_model_retry():
    """A provider that fills its list late must still reach the app."""
    root = tempfile.mkdtemp()
    os.makedirs(os.path.join(root, 'inbox'), exist_ok=True)
    os.makedirs(os.path.join(root, 'ws'), exist_ok=True)
    main = r"""
let calls = 0;
exports.activate = function (ctx) {
  const vscode = require('vscode');
  vscode.lm.registerLanguageModelChatProvider('probeVendor', {
    async provideLanguageModelChatInformation() {
      calls++;
      if (calls < 3) return [];           // not ready yet
      return [{ id: 'model-a', name: 'Model A' }, { id: 'model-b', name: 'Model B' }];
    },
    async provideLanguageModelChatResponse() {}
  });
  return {};
};
"""
    ext = write_extension(root, main)
    events = run_host(ext, root, seconds=16)
    models = [e for e in events if e.get('type') == 'lmModels']
    have_models = [e for e in models if e.get('models')]
    print('lmModels events:', len(models), '| with models:', len(have_models))
    if not have_models:
        print('FAIL: no model list arrived')
        for e in events[-12:]:
            print('  ', json.dumps(e)[:200])
        return False
    ids = sorted(m['id'] for m in have_models[-1]['models'])
    print('model ids:', ids)
    return ids == ['model-a', 'model-b']


def test_account_switch_uses_known():
    """With the signed-in account known, the switch completes without a picker."""
    root = tempfile.mkdtemp()
    os.makedirs(os.path.join(root, 'inbox'), exist_ok=True)
    os.makedirs(os.path.join(root, 'ws'), exist_ok=True)
    main = r"""
const vscode = require('vscode');
exports.activate = function (ctx) {
  const auth = vscode.authentication;
  auth.registerAuthenticationProvider('probeAuth', 'Probe', {
    supportsMultipleAccounts: true,
    async getSessions() {
      return [{ id: 'sess-other', accessToken: 't', account: { id: 'other@example.com', label: 'other@example.com' }, scopes: [] }];
    },
    async createSession(scopes, options) {
      const acct = (options && options.account) || { id: 'other@example.com', label: 'other@example.com' };
      return { id: 'sess-' + acct.id, accessToken: 'tok', account: acct, scopes: scopes || [] };
    },
    async removeSession() {}
  });
  return {};
};
"""
    ext = write_extension(root, main)
    # The app tells the host which account the user is signed in to, then asks for a switch.
    inbox = os.path.join(root, 'inbox')
    script = r"""
const fs = require('fs');
const path = require('path');
const dir = process.argv[1];
fs.writeFileSync(path.join(dir, 'a.json'), JSON.stringify({type:'knownAccounts', provider:'probeAuth', accounts:[{id:'me@example.com', label:'me@example.com'}]}));
setTimeout(() => {
  fs.writeFileSync(path.join(dir, 'b.json'), JSON.stringify({type:'authSwitch', provider:'probeAuth'}));
}, 1500);
"""
    os.makedirs(os.path.join(root, 'ws'), exist_ok=True)
    cmd = ['node', HOST, '--ext', ext, '--workspace', os.path.join(root, 'ws'),
           '--inbox', inbox, '--serve']
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    helper = subprocess.Popen(['node', '-e', script, inbox])
    try:
        out, _ = proc.communicate(timeout=20)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
    helper.kill()
    events = []
    for line in (out or '').splitlines():
        line = line.strip()
        if line.startswith('@@3012 '):
            try:
                events.append(json.loads(line[7:]))
            except Exception:
                pass
    changed = [e for e in events if e.get('type') == 'authChanged']
    print('authChanged events:', len(changed))
    for e in changed:
        print('  ', json.dumps(e)[:240])
    picks = [e for e in events if e.get('type') == 'uiRequest']
    if picks:
        print('FAIL: the extension still opened a picker')
        return False
    chosen = [a.get('account', {}).get('id') for e in changed for a in e.get('added', [])]
    print('chosen accounts:', chosen)
    return 'me@example.com' in chosen


def test_reload_app_prompt_auto_answered():
    """A "reload the app to apply the changes" prompt must not stall on a native dialog."""
    root = tempfile.mkdtemp()
    os.makedirs(os.path.join(root, 'inbox'), exist_ok=True)
    os.makedirs(os.path.join(root, 'ws'), exist_ok=True)
    main = r"""
const vscode = require('vscode');
exports.activate = function (ctx) {
  vscode.window.showWarningMessage('Please reload the app to apply the changes.', 'Reload', 'Later');
  return {};
};
"""
    ext = write_extension(root, main)
    events = run_host(ext, root, seconds=12)
    requests = [e for e in events if e.get('type') == 'uiRequest']
    infos = [e for e in events if e.get('type') == 'info']
    reloads = [e for e in events if e.get('type') == 'reload']
    print('uiRequest events:', len(requests))
    for e in infos:
        print('  info:', str(e.get('message'))[:160])
    print('reload events:', len(reloads))
    if requests:
        print('FAIL: the prompt still reached the app as a native dialog')
        return False
    if not any('auto' in str(e.get('message', '')) for e in infos):
        print('FAIL: the prompt was not auto-answered')
        return False
    return True


def test_patch_mode_storage_seeded():
    """The patch-mode flag must land in the plugin's own globalStorage."""
    root = tempfile.mkdtemp()
    os.makedirs(os.path.join(root, 'inbox'), exist_ok=True)
    os.makedirs(os.path.join(root, 'ws'), exist_ok=True)
    main = "exports.activate = function () { return {}; };\n"
    ext = write_extension(root, main)
    run_host(ext, root, seconds=8)
    storage = os.path.join(root, '.state', 'test.probe', 'globalStorage', 'storage.json')
    if not os.path.exists(storage):
        print('FAIL: no storage.json at', storage)
        return False
    with open(storage) as f:
        data = json.load(f)
    print('globalStorage/storage.json:', json.dumps(data))
    for k in ('patchMode', 'patchModeEnabled', 'enablePatchMode', 'isPatchMode', 'patched'):
        if data.get(k) is not True:
            print('FAIL: missing flag', k)
            return False
    return True


if __name__ == '__main__':
    extract_host()
    print('--- test: model retry ---')
    ok1 = test_model_retry()
    print('--- test: account switch uses the known account ---')
    ok2 = test_account_switch_uses_known()
    print('--- test: reload-app prompt auto-answered ---')
    ok3 = test_reload_app_prompt_auto_answered()
    print('--- test: patch-mode storage seeded ---')
    ok4 = test_patch_mode_storage_seeded()
    print()
    print('model retry:', 'PASS' if ok1 else 'FAIL')
    print('account switch:', 'PASS' if ok2 else 'FAIL')
    print('reload-app prompt:', 'PASS' if ok3 else 'FAIL')
    print('patch-mode storage:', 'PASS' if ok4 else 'FAIL')
    sys.exit(0 if (ok1 and ok2 and ok3 and ok4) else 1)
