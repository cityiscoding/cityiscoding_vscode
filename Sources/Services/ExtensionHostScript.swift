import Foundation

/// Node.js host that runs a VS Code extension inside the Alpine terminal.
/// iOS cannot spawn a Node extension host, so 3012 runs the extension's `main` module under Alpine's `node`
/// with a small implementation of the `vscode` API. The script talks to the app through `@@3012 {json}` lines.
enum ExtensionHostScript {
    static let version = 3

    static let source = #"""
'use strict';
// 3012 extension host (shim of the VS Code API). Version: 3
const fs = require('fs');
const path = require('path');
const Module = require('module');

const args = {};
for (let i = 2; i < process.argv.length; i++) {
  const a = process.argv[i];
  if (a.startsWith('--')) {
    const next = process.argv[i + 1];
    if (next !== undefined && !next.startsWith('--')) { args[a.slice(2)] = next; i++; } else { args[a.slice(2)] = true; }
  }
}
const extDir = args.ext;
const workspaceRoot = args.workspace || '/workspace';
const activeFile = args.file || null;

function emit(type, data) {
  try { process.stdout.write('@@3012 ' + JSON.stringify(Object.assign({ type: type }, data || {})) + '\n'); } catch (e) {}
}

class Disposable {
  constructor(fn) { this._fn = fn; }
  dispose() { if (this._fn) { const f = this._fn; this._fn = null; try { f(); } catch (e) {} } }
  static from(...items) { return new Disposable(() => items.forEach(i => i && i.dispose && i.dispose())); }
}
class EventEmitter {
  constructor() { this._l = []; this.event = (listener, thisArg) => { const fn = thisArg ? listener.bind(thisArg) : listener; this._l.push(fn); return new Disposable(() => { this._l = this._l.filter(x => x !== fn); }); }; }
  fire(e) { this._l.slice().forEach(l => { try { l(e); } catch (err) {} }); }
  dispose() { this._l = []; }
}
class Position {
  constructor(line, character) { this.line = line; this.character = character; }
  isEqual(o) { return this.line === o.line && this.character === o.character; }
  isBefore(o) { return this.line < o.line || (this.line === o.line && this.character < o.character); }
  isAfter(o) { return !this.isEqual(o) && !this.isBefore(o); }
  isBeforeOrEqual(o) { return !this.isAfter(o); }
  isAfterOrEqual(o) { return !this.isBefore(o); }
  compareTo(o) { return this.isBefore(o) ? -1 : (this.isEqual(o) ? 0 : 1); }
  translate(dl, dc) { return new Position(this.line + (dl || 0), this.character + (dc || 0)); }
  with(l, c) { return new Position(l === undefined ? this.line : l, c === undefined ? this.character : c); }
}
class Range {
  constructor(a, b, c, d) {
    if (typeof a === 'number') { this.start = new Position(a, b); this.end = new Position(c, d); }
    else { this.start = a; this.end = b; }
  }
  get isEmpty() { return this.start.isEqual(this.end); }
  get isSingleLine() { return this.start.line === this.end.line; }
  contains(x) { const p = x.start ? x : { start: x, end: x }; return !p.start.isBefore(this.start) && !p.end.isAfter(this.end); }
  isEqual(o) { return this.start.isEqual(o.start) && this.end.isEqual(o.end); }
  with(s, e) { return new Range(s || this.start, e || this.end); }
}
class Selection extends Range {
  constructor(a, b, c, d) { super(a, b, c, d); this.anchor = this.start; this.active = this.end; }
  get isReversed() { return false; }
}
class Uri {
  constructor(scheme, p) { this.scheme = scheme; this.path = p; this.authority = ''; this.query = ''; this.fragment = ''; }
  get fsPath() { return this.path; }
  static file(p) { return new Uri('file', p); }
  static parse(s) { const m = /^([a-zA-Z][\w+.-]*):\/\/(.*)$/.exec(s); return m ? new Uri(m[1], m[1] === 'file' ? m[2] : '/' + m[2]) : new Uri('file', s); }
  static joinPath(base, ...segs) { return new Uri(base.scheme, path.posix.join(base.path, ...segs)); }
  with(c) { const u = new Uri(c.scheme || this.scheme, c.path === undefined ? this.path : c.path); return u; }
  toString() { return this.scheme + '://' + this.path; }
  toJSON() { return { scheme: this.scheme, path: this.path, fsPath: this.path }; }
}
class TextEdit {
  constructor(range, newText) { this.range = range; this.newText = newText; }
  static replace(r, t) { return new TextEdit(r, t); }
  static insert(p, t) { return new TextEdit(new Range(p, p), t); }
  static delete(r) { return new TextEdit(r, ''); }
}
class WorkspaceEdit {
  constructor() { this._e = new Map(); }
  _add(uri, edit) { const k = uri.fsPath; if (!this._e.has(k)) this._e.set(k, []); this._e.get(k).push(edit); }
  replace(uri, r, t) { this._add(uri, new TextEdit(r, t)); }
  insert(uri, p, t) { this._add(uri, TextEdit.insert(p, t)); }
  delete(uri, r) { this._add(uri, TextEdit.delete(r)); }
  set(uri, edits) { edits.forEach(e => this._add(uri, e)); }
  get size() { return this._e.size; }
}

function offsetOf(text, pos) {
  const lines = text.split('\n');
  let off = 0;
  for (let i = 0; i < pos.line && i < lines.length; i++) off += lines[i].length + 1;
  return Math.min(off + pos.character, text.length);
}
function positionOf(text, offset) {
  const before = text.slice(0, offset).split('\n');
  return new Position(before.length - 1, before[before.length - 1].length);
}
function applyEdits(text, edits) {
  const sorted = edits.slice().sort((a, b) => offsetOf(text, b.range.start) - offsetOf(text, a.range.start));
  let out = text;
  for (const e of sorted) out = out.slice(0, offsetOf(text, e.range.start)) + e.newText + out.slice(offsetOf(text, e.range.end));
  return out;
}
function guessLanguage(file) {
  const ext = path.extname(file).slice(1).toLowerCase();
  const map = { js: 'javascript', ts: 'typescript', py: 'python', c: 'c', h: 'c', cpp: 'cpp', cc: 'cpp', swift: 'swift', rb: 'ruby', go: 'go', rs: 'rust', java: 'java', json: 'json', md: 'markdown', html: 'html', css: 'css', sh: 'shellscript', yml: 'yaml', yaml: 'yaml', php: 'php', lua: 'lua' };
  return map[ext] || 'plaintext';
}
function makeDocument(file) {
  let text = '';
  try { text = fs.readFileSync(file, 'utf8'); } catch (e) {}
  const lines = text.split('\n');
  return {
    uri: Uri.file(file), fileName: file, languageId: guessLanguage(file), version: 1, isDirty: false, isUntitled: false, eol: 1,
    lineCount: lines.length,
    getText(range) { return range ? text.slice(offsetOf(text, range.start), offsetOf(text, range.end)) : text; },
    lineAt(n) { const i = typeof n === 'number' ? n : n.line; const t = lines[i] || ''; return { text: t, lineNumber: i, range: new Range(i, 0, i, t.length), isEmptyOrWhitespace: t.trim() === '' }; },
    positionAt(o) { return positionOf(text, o); },
    offsetAt(p) { return offsetOf(text, p); },
    save() { return Promise.resolve(true); },
    validateRange(r) { return r; }, validatePosition(p) { return p; }
  };
}
function writeEditsToFile(file, edits) {
  const text = fs.readFileSync(file, 'utf8');
  fs.writeFileSync(file, applyEdits(text, edits));
  emit('fileChanged', { file: file });
}

const commands = new Map();
const configDefaults = {};
let activeEditor;
if (activeFile && fs.existsSync(activeFile)) {
  const doc = makeDocument(activeFile);
  activeEditor = {
    document: doc, selection: new Selection(0, 0, 0, 0), selections: [new Selection(0, 0, 0, 0)], visibleRanges: [], options: {},
    edit(cb) {
      const edits = [];
      const builder = { replace(r, t) { edits.push(new TextEdit(r.start ? r : new Range(r, r), t)); }, insert(p, t) { edits.push(TextEdit.insert(p, t)); }, delete(r) { edits.push(TextEdit.delete(r)); } };
      cb(builder);
      writeEditsToFile(activeFile, edits);
      return Promise.resolve(true);
    },
    insertSnippet() { return Promise.resolve(false); },
    revealRange() {}, setDecorations() {}
  };
}

const never = () => new Disposable();
const noopEvent = () => never();
const vscode = {
  version: '1.90.0',
  Disposable, EventEmitter, Position, Range, Selection, Uri, TextEdit, WorkspaceEdit,
  CancellationTokenSource: class { constructor() { this.token = { isCancellationRequested: false, onCancellationRequested: noopEvent }; } cancel() {} dispose() {} },
  StatusBarAlignment: { Left: 1, Right: 2 },
  ProgressLocation: { SourceControl: 1, Window: 10, Notification: 15 },
  DiagnosticSeverity: { Error: 0, Warning: 1, Information: 2, Hint: 3 },
  ConfigurationTarget: { Global: 1, Workspace: 2, WorkspaceFolder: 3 },
  ViewColumn: { Active: -1, Beside: -2, One: 1, Two: 2, Three: 3 },
  TextEditorRevealType: { Default: 0, InCenter: 1, InCenterIfOutsideViewport: 2, AtTop: 3 },
  EndOfLine: { LF: 1, CRLF: 2 },
  ExtensionMode: { Production: 1, Development: 2, Test: 3 },
  FileType: { Unknown: 0, File: 1, Directory: 2, SymbolicLink: 64 },
  CompletionItemKind: new Proxy({}, { get: (_, k) => k }),
  SymbolKind: new Proxy({}, { get: (_, k) => k }),
  CompletionItem: class { constructor(label, kind) { this.label = label; this.kind = kind; } },
  MarkdownString: class { constructor(v) { this.value = v || ''; } appendMarkdown(s) { this.value += s; return this; } appendText(s) { this.value += s; return this; } },
  ThemeColor: class { constructor(id) { this.id = id; } },
  ThemeIcon: class { constructor(id) { this.id = id; } },
  Diagnostic: class { constructor(range, message, severity) { this.range = range; this.message = message; this.severity = severity; } },
  commands: {
    registerCommand(id, fn) { commands.set(id, fn); return new Disposable(() => commands.delete(id)); },
    registerTextEditorCommand(id, fn) { commands.set(id, (...a) => fn(activeEditor, { replace() {}, insert() {}, delete() {} }, ...a)); return new Disposable(() => commands.delete(id)); },
    executeCommand(id, ...a) {
      const fn = commands.get(id);
      if (!fn) { emit('warn', { message: 'Command not available in 3012 host: ' + id }); return Promise.resolve(undefined); }
      return Promise.resolve(fn(...a));
    },
    getCommands() { return Promise.resolve(Array.from(commands.keys())); }
  },
  window: {
    get activeTextEditor() { return activeEditor; },
    get visibleTextEditors() { return activeEditor ? [activeEditor] : []; },
    showInformationMessage(m, ...items) { emit('info', { message: String(m) }); return Promise.resolve(undefined); },
    showWarningMessage(m, ...items) { emit('warn', { message: String(m) }); return Promise.resolve(undefined); },
    showErrorMessage(m, ...items) { emit('error', { message: String(m) }); return Promise.resolve(undefined); },
    showInputBox(o) { emit('note', { message: 'Input prompt skipped: ' + ((o && (o.prompt || o.placeHolder)) || '') }); return Promise.resolve(o && o.value !== undefined ? o.value : undefined); },
    showQuickPick(items) { emit('note', { message: 'Quick pick skipped (not interactive in 3012 host)' }); return Promise.resolve(undefined); },
    showTextDocument(doc) { const f = doc && (doc.fileName || (doc.uri && doc.uri.fsPath)); if (f) emit('open', { file: f }); return Promise.resolve(activeEditor); },
    createOutputChannel(name) {
      return { name: name, append(t) { emit('output', { channel: name, text: String(t) }); }, appendLine(t) { emit('output', { channel: name, text: String(t) + '\n' }); }, clear() {}, show() {}, hide() {}, dispose() {}, replace(t) { emit('output', { channel: name, text: String(t) + '\n' }); } };
    },
    createStatusBarItem() { return { text: '', tooltip: '', command: undefined, show() {}, hide() {}, dispose() {} }; },
    setStatusBarMessage(t) { emit('note', { message: String(t) }); return new Disposable(); },
    withProgress(o, task) { return Promise.resolve(task({ report() {} }, { isCancellationRequested: false, onCancellationRequested: noopEvent })); },
    createTerminal() { return { sendText(t) { emit('terminal', { text: String(t) }); }, show() {}, hide() {}, dispose() {} }; },
    createWebviewPanel() { emit('warn', { message: 'Webview panels are not supported in the 3012 host' }); return { webview: { html: '', onDidReceiveMessage: noopEvent, postMessage() { return Promise.resolve(false); }, asWebviewUri(u) { return u; } }, reveal() {}, dispose() {}, onDidDispose: noopEvent }; },
    createTextEditorDecorationType() { return { dispose() {} }; },
    registerTreeDataProvider() { return new Disposable(); },
    createTreeView() { return { dispose() {}, reveal() { return Promise.resolve(); } }; },
    registerWebviewViewProvider() { return new Disposable(); },
    onDidChangeActiveTextEditor: noopEvent, onDidChangeTextEditorSelection: noopEvent, onDidChangeVisibleTextEditors: noopEvent,
    onDidOpenTerminal: noopEvent, onDidCloseTerminal: noopEvent, onDidChangeWindowState: noopEvent,
    state: { focused: true }
  },
  workspace: {
    workspaceFolders: [{ uri: Uri.file(workspaceRoot), name: path.basename(workspaceRoot), index: 0 }],
    rootPath: workspaceRoot,
    name: path.basename(workspaceRoot),
    textDocuments: activeEditor ? [activeEditor.document] : [],
    getWorkspaceFolder() { return { uri: Uri.file(workspaceRoot), name: path.basename(workspaceRoot), index: 0 }; },
    asRelativePath(p) { const f = typeof p === 'string' ? p : p.fsPath; return path.relative(workspaceRoot, f); },
    getConfiguration(section) {
      const get = (key, def) => {
        const full = section ? section + '.' + key : key;
        return configDefaults[full] !== undefined ? configDefaults[full] : def;
      };
      return { get, has: k => get(k, undefined) !== undefined, inspect: k => ({ key: k, defaultValue: get(k, undefined) }), update() { return Promise.resolve(); } };
    },
    openTextDocument(arg) { const f = typeof arg === 'string' ? arg : (arg.fsPath || (arg.uri && arg.uri.fsPath)); return Promise.resolve(makeDocument(f)); },
    applyEdit(we) {
      try { we._e.forEach((edits, file) => writeEditsToFile(file, edits)); return Promise.resolve(true); }
      catch (e) { emit('error', { message: String(e.message || e) }); return Promise.resolve(false); }
    },
    findFiles(glob) {
      const ext = /\.([\w]+)\}?$/.exec(String(glob));
      const out = [];
      (function walk(dir, depth) {
        if (depth > 6 || out.length > 500) return;
        let names = [];
        try { names = fs.readdirSync(dir); } catch (e) { return; }
        for (const n of names) {
          if (n === 'node_modules' || n.startsWith('.')) continue;
          const full = path.join(dir, n);
          let st; try { st = fs.statSync(full); } catch (e) { continue; }
          if (st.isDirectory()) walk(full, depth + 1);
          else if (!ext || full.endsWith('.' + ext[1])) out.push(Uri.file(full));
        }
      })(workspaceRoot, 0);
      return Promise.resolve(out);
    },
    fs: {
      readFile(u) { return Promise.resolve(new Uint8Array(fs.readFileSync(u.fsPath))); },
      writeFile(u, data) { fs.writeFileSync(u.fsPath, Buffer.from(data)); emit('fileChanged', { file: u.fsPath }); return Promise.resolve(); },
      readDirectory(u) { return Promise.resolve(fs.readdirSync(u.fsPath).map(n => [n, fs.statSync(path.join(u.fsPath, n)).isDirectory() ? 2 : 1])); },
      createDirectory(u) { fs.mkdirSync(u.fsPath, { recursive: true }); return Promise.resolve(); },
      delete(u) { fs.rmSync(u.fsPath, { recursive: true, force: true }); return Promise.resolve(); },
      stat(u) { const s = fs.statSync(u.fsPath); return Promise.resolve({ type: s.isDirectory() ? 2 : 1, size: s.size, ctime: s.ctimeMs, mtime: s.mtimeMs }); }
    },
    onDidChangeConfiguration: noopEvent, onDidChangeTextDocument: noopEvent, onDidOpenTextDocument: noopEvent,
    onDidCloseTextDocument: noopEvent, onDidSaveTextDocument: noopEvent, onWillSaveTextDocument: noopEvent,
    onDidChangeWorkspaceFolders: noopEvent, onDidCreateFiles: noopEvent, onDidDeleteFiles: noopEvent, onDidRenameFiles: noopEvent,
    createFileSystemWatcher() { return { onDidCreate: noopEvent, onDidChange: noopEvent, onDidDelete: noopEvent, dispose() {} }; },
    registerTextDocumentContentProvider() { return new Disposable(); }
  },
  languages: {
    registerCompletionItemProvider: never, registerHoverProvider: never, registerDefinitionProvider: never,
    registerCodeActionsProvider: never, registerDocumentFormattingEditProvider: never, registerDocumentSymbolProvider: never,
    registerReferenceProvider: never, registerRenameProvider: never, registerSignatureHelpProvider: never,
    registerDocumentRangeFormattingEditProvider: never, registerCodeLensProvider: never, registerDocumentLinkProvider: never,
    registerInlayHintsProvider: never, registerFoldingRangeProvider: never, registerColorProvider: never,
    createDiagnosticCollection(name) {
      return { name: name, set(uri, diags) { emit('diagnostics', { file: uri && uri.fsPath, count: (diags || []).length }); }, delete() {}, clear() {}, forEach() {}, get() { return []; }, has() { return false; }, dispose() {} };
    },
    getLanguages() { return Promise.resolve([]); },
    setTextDocumentLanguage(d) { return Promise.resolve(d); },
    match() { return 0; },
    onDidChangeDiagnostics: noopEvent
  },
  env: {
    appName: '3012', appRoot: '/', language: 'en', machineId: '3012-ios', sessionId: String(Date.now()), uriScheme: 'vscode', shell: '/bin/sh', isTelemetryEnabled: false,
    clipboard: { readText() { return Promise.resolve(''); }, writeText(t) { emit('clipboard', { text: String(t) }); return Promise.resolve(); } },
    openExternal(u) { emit('openExternal', { url: String(u) }); return Promise.resolve(true); }
  },
  extensions: { getExtension() { return undefined; }, all: [], onDidChange: noopEvent },
  debug: { registerDebugConfigurationProvider: never, onDidStartDebugSession: noopEvent, onDidTerminateDebugSession: noopEvent },
  tasks: { registerTaskProvider: never },
  scm: { createSourceControl() { return { dispose() {}, createResourceGroup() { return { dispose() {} }; } }; } },
  authentication: { getSession() { return Promise.resolve(undefined); }, onDidChangeSessions: noopEvent },
  l10n: { t(m) { return typeof m === 'string' ? m : m.message; } }
};

const origLoad = Module._load;
Module._load = function (request, parent, isMain) {
  if (request === 'vscode') return vscode;
  return origLoad.apply(this, arguments);
};

function memento(file) {
  let data = {};
  try { data = JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) {}
  return {
    keys() { return Object.keys(data); },
    get(k, d) { return data[k] === undefined ? d : data[k]; },
    update(k, v) { if (v === undefined) delete data[k]; else data[k] = v; try { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, JSON.stringify(data)); } catch (e) {} return Promise.resolve(); },
    setKeysForSync() {}
  };
}

async function main() {
  if (!extDir) { emit('error', { message: 'Missing --ext' }); return 2; }
  const pkg = JSON.parse(fs.readFileSync(path.join(extDir, 'package.json'), 'utf8'));
  const cfg = pkg.contributes && pkg.contributes.configuration;
  [].concat(cfg || []).forEach(c => { const p = c.properties || {}; Object.keys(p).forEach(k => { if (p[k].default !== undefined) configDefaults[k] = p[k].default; }); });

  const entry = pkg.main || pkg.browser;
  if (!entry) { emit('error', { message: 'This extension has no "main" entry (declarative only).' }); return 3; }
  let entryPath = path.resolve(extDir, entry);
  if (!fs.existsSync(entryPath) && fs.existsSync(entryPath + '.js')) entryPath += '.js';

  const stateDir = path.join(extDir, '..', '.state');
  const id = (pkg.publisher || 'local') + '.' + pkg.name;
  const context = {
    subscriptions: [], extensionPath: extDir, extensionUri: Uri.file(extDir), extensionMode: 1,
    globalState: memento(path.join(stateDir, id + '.global.json')), workspaceState: memento(path.join(stateDir, id + '.workspace.json')),
    globalStoragePath: path.join(stateDir, id), storagePath: path.join(stateDir, id), logPath: path.join(stateDir, id),
    storageUri: Uri.file(path.join(stateDir, id)), globalStorageUri: Uri.file(path.join(stateDir, id)),
    asAbsolutePath(rel) { return path.join(extDir, rel); },
    environmentVariableCollection: { replace() {}, append() {}, prepend() {}, clear() {} },
    secrets: { get() { return Promise.resolve(undefined); }, store() { return Promise.resolve(); }, delete() { return Promise.resolve(); } }
  };

  const mod = require(entryPath);
  if (typeof mod.activate === 'function') await mod.activate(context);
  emit('activated', { id: id, commands: Array.from(commands.keys()) });

  if (args.list) return 0;
  if (args.command) {
    const fn = commands.get(args.command);
    if (!fn) { emit('error', { message: 'Command "' + args.command + '" was not registered after activation.' }); return 4; }
    const result = await fn();
    if (result !== undefined) emit('result', { value: typeof result === 'string' ? result : JSON.stringify(result) });
  }
  await new Promise(r => setTimeout(r, 300));
  if (typeof mod.deactivate === 'function') { try { await mod.deactivate(); } catch (e) {} }
  context.subscriptions.forEach(s => { try { s && s.dispose && s.dispose(); } catch (e) {} });
  return 0;
}

main().then(code => { emit('done', { code: code }); setTimeout(() => process.exit(code), 50); },
  err => { emit('error', { message: String((err && err.stack) || err) }); emit('done', { code: 1 }); setTimeout(() => process.exit(1), 50); });
"""#
}
