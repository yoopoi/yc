'use strict';

// Run via node --test desktop/native.test.cjs. Set SYNC_DESK_TEST_ELECTRON=1
// for a real isolated Chromium drop. Windows clipboard and dialogs stay mocked.
const { test, before, after } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const childProcess = require('node:child_process');
const { EventEmitter, once } = require('node:events');
const { promisify } = require('node:util');

async function exerciseNativeDrop(win, bridge, profile) {
  const contents = win.webContents;
  bridge.watchDrops(win, contents.getURL());
  const folder = path.join(profile, '目录 & 123');
  const file = path.join(profile, "数据 ' $(text).md");
  await fs.mkdir(folder);
  await fs.writeFile(file, 'hello');
  const readEvents = () => contents.executeJavaScript('window.dropEvents.splice(0)');
  await contents.executeJavaScript(`
    window.dropEvents = [];
    window.addEventListener("syncdesk-drop", e => window.dropEvents.push(JSON.parse(e.detail)));
    const data = new DataTransfer();
    data.items.add(new File(["fake"], "test.txt"));
    window.dispatchEvent(new DragEvent("drop", { dataTransfer: data }));
  `);
  assert.deepEqual(await readEvents(), []);
  assert.equal(await contents.executeJavaScript('typeof window.ipcRenderer'), 'undefined');
  const debuggerApi = contents.debugger;
  debuggerApi.attach();
  let lastSerial = 0;
  async function drop(files) {
    const data = { items: [], files, dragOperationsMask: 1 };
    for (const type of ['dragEnter', 'dragOver', 'drop']) {
      await debuggerApi.sendCommand('Input.dispatchDragEvent', {
        type, data, x: type === 'dragEnter' ? 36 : 101, y: 108,
      });
    }
    const events = [];
    for (let i = 0; i < 20; i++) {
      events.push(...await readEvents());
      if (events.some(e => e.kind === 'drop' || e.kind === 'error')) break;
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    assert.ok(events.some(e => e.kind === 'over'), 'no drag-over feedback from preload');
    const info = events.find(e => e.kind === 'drop');
    assert.ok(info, 'no drop ticket: ' + JSON.stringify(events));
    const serial = info.serial;
    assert.ok(Number.isSafeInteger(serial) && serial > lastSerial);
    lastSerial = serial;
    const target = { serial, x: 101, y: 108, count: files.length };
    const prepared = events.filter(e => e.kind === 'prepare');
    assert.deepEqual(prepared, [{ kind: 'prepare', ...target }]);
    assert.ok(events.indexOf(prepared[0]) < events.indexOf(info));
    assert.deepEqual(info, { kind: 'drop', ...target, token: info.token });
    assert.match(info.token, /^[0-9a-f-]{36}$/);
    assert.equal(JSON.stringify(events).includes(path.basename(profile)), false);
    return info.token;
  }
  try {
    for (const type of ['dragEnter', 'dragOver', 'dragCancel']) {
      await debuggerApi.sendCommand('Input.dispatchDragEvent', {
        type, data: { items: [], files: [file], dragOperationsMask: 1 }, x: 50, y: 65,
      });
    }
    const cancelled = [];
    for (let i = 0; i < 80; i++) {
      cancelled.push(...await readEvents());
      if (cancelled.some(e => e.kind === 'leave')) break;
      await new Promise(resolve => setTimeout(resolve, 50));
    }
    assert.deepEqual(cancelled.map(e => e.kind), ['over', 'leave']);
    const single = await drop([folder]);
    assert.deepEqual(await bridge('claimDrop', { token: single }), [folder]);
    const token = await drop([file, folder]);
    const claimed = bridge('claimDrop', { token });
    await assert.rejects(bridge('claimDrop', { token }), /失效/);
    assert.deepEqual(await claimed, [file, folder]);
  } finally {
    debuggerApi.detach();
  }
}

// Use a throwaway profile and a hidden, isolated window for the native test.
if (process.versions.electron) {
  const { app, BrowserWindow, nativeTheme } = require('electron');
  const profile = process.env.SYNC_DESK_TEST_PROFILE;
  app.setPath('userData', profile);
  app.setPath('sessionData', profile);
  app.whenReady().then(async () => {
    const bridge = require('./native.cjs');
    assert.equal(await bridge('load'), null);
    await bridge('save', { data: '测试加密設定' });
    assert.equal(await bridge('load'), '测试加密設定');
    assert.equal((await fs.readFile(path.join(profile, 'settings.enc')))
      .includes(Buffer.from('测试加密設定')), false);
    await bridge('appearance', { theme: 'dark', eink: false });
    const win = new BrowserWindow({
      show: false, titleBarStyle: 'hidden', ...bridge.windowAppearance(),
      webPreferences: {
        sandbox: true, contextIsolation: true, nodeIntegration: false,
        preload: path.join(__dirname, 'preload.cjs'),
      },
    });
    bridge.watchAppearance(win);
    // Exercise the actual startup CSS without booting the Dart application.
    const html = await fs.readFile(path.join(__dirname, '..', 'web', 'index.html'), 'utf8');
    const style = html.match(/<style>[\s\S]*?<\/style>/)[0];
    await win.loadURL('data:text/html;charset=utf-8,' + encodeURIComponent(
      style + '<div id="loading"><header>SyncDesk</header></div>',
    ));
    const colors = () => win.webContents.executeJavaScript(
      '[document.body, document.querySelector("header")].map(el => getComputedStyle(el).backgroundColor)',
    );
    assert.equal(win.getBackgroundColor().toLowerCase(), '#101722');
    assert.deepEqual(await colors(), ['rgb(16, 23, 34)', 'rgb(20, 29, 43)']);
    const repaint = once(nativeTheme, 'updated');
    await bridge('appearance', { theme: 'dark', eink: true });
    await repaint;
    assert.equal(nativeTheme.themeSource, 'light');
    assert.equal(win.getBackgroundColor().toLowerCase(), '#ffffff');
    assert.deepEqual(await colors(), ['rgb(255, 255, 255)', 'rgb(239, 244, 252)']);
    await bridge('appearance', { theme: 'system', eink: false });
    assert.equal(nativeTheme.themeSource, 'system');
    await exerciseNativeDrop(win, bridge, profile);
    await require('./tests/shell.cjs')(win, bridge, profile);
    win.destroy();
    app.exit(0);
  }).catch(error => {
    console.error(error);
    app.exit(1);
  });
  return;
}

let workspace, imports, file, native;
const commands = [];
const opened = [];
const settings = [];
let clipboard = [];
let selections = [];
let available = true;
let usbAddress = '192.168.11.2';
const nativeTheme = new class extends EventEmitter {
  source = 'system';
  systemDark = false;
  get themeSource() { return this.source; }
  set themeSource(source) { this.source = source; this.emit('updated'); }
  get shouldUseDarkColors() {
    return this.source === 'system' ? this.systemDark : this.source === 'dark';
  }
}();

before(async () => {
  workspace = await fs.mkdtemp(path.join(os.tmpdir(), 'syncdesk-native-'));
  imports = path.join(workspace, '导入');
  file = path.join(workspace, "文件' & $测试.txt");
  await fs.mkdir(imports);
  await fs.writeFile(file, 'data');
  const electronId = require.resolve('electron');
  const previous = require.cache[electronId];
  require.cache[electronId] = { exports: {
    app: { getPath: () => workspace },
    nativeTheme,
    BrowserWindow: { getAllWindows: () => [] },
    dialog: { showOpenDialog: async () => ({
      canceled: !selections.length, filePaths: selections,
    }) },
    safeStorage: {
      isAsyncEncryptionAvailable: async () => available,
      encryptStringAsync: async value => Buffer.from('mock:' + value),
      decryptStringAsync: async bytes => ({ result: bytes.toString().slice(5) }),
    },
    shell: {
      openPath: async path => { opened.push(path); return ''; },
      showItemInFolder: path => opened.push(path),
      openExternal: async url => settings.push(url),
    },
  } };
  const original = childProcess.execFile;
  function stub() { throw new Error('Unexpected command'); }
  stub[promisify.custom] = async (program, args, options) => {
    const script = args.at(-1);
    commands.push({ program, script, options });
    assert.equal(options.windowsHide, true);
    assert.equal(options.shell, false);
    assert.ok(program.endsWith('powershell.exe'));
    if (script.includes('GetFileDropList')) return { stdout: JSON.stringify(clipboard) };
    if (script.includes('SetFileDropList')) return { stdout: '' };
    if (script.includes('BTHPAN')) return { stdout: '192.168.44.10\r\n' };
    if (script.includes('Get-NetAdapter')) return { stdout: usbAddress + '\r\n' };
    if (script.includes('Get-CimInstance')) return { stdout: 'PC 型号' };
    throw new Error('Unexpected command');
  };
  childProcess.execFile = stub;
  try {
    native = require('./native.cjs');
  } finally {
    childProcess.execFile = original;
    if (previous) require.cache[electronId] = previous;
    else delete require.cache[electronId];
  }
});

after(async () => {
  const tmp = path.resolve(os.tmpdir());
  const target = path.resolve(workspace);
  assert.equal(path.dirname(target), tmp);
  assert.match(path.basename(target), /^syncdesk-native-[\w-]{6}$/);
  await fs.rm(target, { recursive: true });
});

test('metadata and storage use host paths and the encrypted async API', async () => {
  assert.deepEqual(await native('info'), {
    platform: 'Windows', name: os.hostname(), root: path.join(workspace, 'SyncDesk'),
    chatRoot: path.join(workspace, 'Chats'),
    thumbRoot: path.join(workspace, 'Thumbnails'),
    syncRoot: path.join(workspace, 'FolderSync'),
  });
  assert.equal(await native('load'), null);
  await native('save', { data: '第一次' });
  assert.equal(await native('load'), '第一次');
  await native('save', { data: '第二次' });
  assert.equal(await native('load'), '第二次');
  available = false;
  await assert.rejects(native('save', { data: '无效' }), /加密/);
  assert.equal(await native('load'), '第二次');
  const result = await native('stats', { root: workspace });
  assert.ok(result.memory > 0 && result.memory >= result.available);
  assert.ok(result.total >= result.free && result.total > 0);
  assert.equal(result.model, 'PC 型号');
  assert.ok(result.load === null || (result.load >= 0 && result.load <= 1));
});

test('thumbnail refuses non-local paths, unsupported files and directories', async () => {
  for (const input of [file, workspace, 'relative.png', '\\\\remote\\share\\test.mp4',
    'https://example.org/a.pdf', file + ':hidden.jpg', 'C:\\folder\\bad\nname.png']) {
    assert.equal(await native('thumbnail', { path: input, size: 160 }), null);
  }
});

test('isolated Electron storage, appearance, inbound drops, cancellation and native shell export', {
  skip: process.platform !== 'win32' || process.env.SYNC_DESK_TEST_ELECTRON !== '1',
}, async () => {
  const profile = path.join(workspace, 'profile');
  await fs.mkdir(profile);
  const env = { ...process.env, SYNC_DESK_TEST_PROFILE: profile };
  delete env.ELECTRON_RUN_AS_NODE;
  await promisify(childProcess.execFile)(require('electron'), [
    '--user-data-dir=' + profile, __filename,
  ], { env, windowsHide: true, timeout: 35000 });
});

test('drop tickets reject foreign frames, UNC, ADS, reserved names, traversal and expired requests', async t => {
  const url = 'http://127.0.0.1:9999/#test';
  const mainFrame = { url };
  let register;
  const sender = Object.assign(new EventEmitter(), {
    mainFrame,
    ipc: { handle(channel, handler) {
      assert.equal(channel, 'syncdesk:register-drop');
      register = handler;
    } },
  });
  native.watchDrops({ webContents: sender }, url);
  const origin = { sender, senderFrame: mainFrame };
  const paths = ['C:\\work\\valid.txt'];
  assert.equal(register({ ...origin, sender: {} }, paths), null);
  assert.equal(register({ ...origin, senderFrame: { url } }, paths), null);
  mainFrame.url = 'http://127.0.0.1:1234/#test';
  assert.equal(register(origin, paths), null);
  mainFrame.url = url;
  assert.equal(register(origin, []), null);
  assert.equal(register(origin, Array(513).fill(paths[0])), null);
  for (const p of ['C:\\', 'C:abc', '..\\bad', '\\\\srv\\file', '\\\\?\\C:\\unsafe',
    'C:\\a.txt:ads', 'C:\\a\\..\\b', 'C:\\a\\.syncdesk-hidden', 'C:\\NUL.txt',
    'C:\\test\\aux', 'C:\\test.\\root', 'C:\\a\\\\b', 15, null]) {
    assert.equal(register(origin, [...paths, p]), null);
  }
  const ticket = () => register(origin, paths);
  const accepted = ticket();
  assert.deepEqual(await native('claimDrop', { token: accepted, paths: ['C:\\other'] }), paths);
  await assert.rejects(native('claimDrop', { token: accepted }), /失效/);
  const stale = ticket();
  assert.match(stale, /^[\da-f-]{36}$/);
  const now = Date.now();
  t.mock.method(Date, 'now', () => now + 60001);
  await assert.rejects(native('claimDrop', { token: stale }), /失效/);
  const navigated = ticket();
  sender.emit('did-start-navigation', { isMainFrame: true, isSameDocument: false });
  await assert.rejects(native('claimDrop', { token: navigated }), /失效/);
  const closed = ticket();
  sender.emit('destroyed');
  await assert.rejects(native('claimDrop', { token: closed }), /失效/);
});

test('startup, system changes, explicit themes and e-ink keep the Windows frame in sync', async () => {
  const light = {
    backgroundColor: '#ffffff',
    titleBarOverlay: { color: '#eff4fc', symbolColor: '#253653', height: 40 },
  };
  const dark = {
    backgroundColor: '#101722',
    titleBarOverlay: { color: '#141d2b', symbolColor: '#e7effd', height: 40 },
  };
  await native('appearance', { theme: 'dark', eink: false });
  const frame = native.windowAppearance();
  assert.deepEqual(frame, dark);
  const win = Object.assign(new EventEmitter(), {
    isDestroyed: () => false,
    setBackgroundColor: color => { frame.backgroundColor = color; },
    setTitleBarOverlay: overlay => { frame.titleBarOverlay = overlay; },
  });
  native.watchAppearance(win);
  await native('appearance', { theme: 'system', eink: false });
  assert.deepEqual(frame, light);
  nativeTheme.systemDark = true;
  nativeTheme.emit('updated');
  assert.deepEqual(frame, dark);
  await native('appearance', { theme: 'dark', eink: true });
  nativeTheme.emit('updated');
  assert.deepEqual(frame, light);
  await native('appearance', { theme: 'light', eink: false });
  assert.deepEqual(frame, light);
  await native('appearance', { theme: 'system', eink: false });
  assert.deepEqual(frame, dark);
  await assert.rejects(native('appearance', { theme: 'other' }), /主题/);
  assert.deepEqual(frame, dark);
  win.emit('closed');
  assert.equal(nativeTheme.listenerCount('updated'), 0);
});

test('IPv4 multi-adapter list and invalidation of USB cache on changes', async t => {
  const mask = '255.255.255.0';
  const entry = (address, internal = false) => ({ address, netmask: mask, internal });
  t.mock.method(os, 'networkInterfaces', () => ({
    Loopback: [entry('127.0.0.1', true)],
    '无线网络': [entry('fe80::11'), entry('10.1.2.3')],
    RNDIS: [entry(usbAddress)],
    PAN: [entry('192.168.44.10')],
  }));
  assert.deepEqual(await native('interfaces'), [
    { name: '无线网络', ip: '10.1.2.3', mask },
    { name: 'RNDIS', ip: usbAddress, mask },
    { name: 'PAN', ip: '192.168.44.10', mask },
  ]);
  const before = commands.length;
  assert.deepEqual(await native('usb'), [usbAddress]);
  assert.deepEqual(await native('usb'), [usbAddress]);
  assert.equal(commands.length - before, 1);
  usbAddress = '192.168.11.3';
  assert.deepEqual(await native('usb'), [usbAddress]);
  assert.equal(commands.length - before, 2);
  assert.deepEqual(await native('bluetooth'), ['192.168.44.10']);
  assert.deepEqual(await native('bluetooth'), ['192.168.44.10']);
  assert.equal(commands.length - before, 3);
  assert.equal(await native('bluetoothSettings'), null);
  assert.deepEqual(settings, ['ms-settings:bluetooth']);
});

test('folder selection, file clipboard and no-overwrite imports', async () => {
  assert.equal(await native('pickRoot'), null);
  selections = [imports];
  assert.equal(await native('pickRoot'), await fs.realpath(imports));
  selections = [file];
  await native('copy', { path: file });
  const { script, options } = commands.at(-1);
  assert.equal(script.includes(path.basename(file)), false);
  assert.equal(options.env.SYNC_DESK_FILE, await fs.realpath(file));
  assert.equal(await native('import', { dir: imports }), 1);
  await fs.writeFile(file, 'new data');
  clipboard = [file, imports, 'not-local', '..\\unsafe', file + ':stream'];
  assert.equal(await native('paste', { dir: imports }), 1);
  assert.equal(await fs.readFile(path.join(imports, path.basename(file)), 'utf8'), 'data');
  assert.equal(await fs.readFile(path.join(imports, path.parse(file).name + ' (2).txt'), 'utf8'), 'new data');
});

test('only documents and media are passed to shell.openPath', async () => {
  await native('open', { path: file });
  await native('reveal', { path: imports });
  for (const ext of ['exe', 'com', 'lnk', 'bat', 'js', 'svg', 'html', 'url', 'ps1']) {
    const unsafe = file + '.' + ext;
    await fs.writeFile(unsafe, '');
    await assert.rejects(native('open', { path: unsafe }), /仅允许/);
  }
  await assert.rejects(native('open', { path: file + ':hidden.txt' }), /路径/);
  await assert.rejects(native('open', { path: imports + path.sep + '..' + path.sep + path.basename(file) }), /路径/);
  await assert.rejects(native('open', { path: '\\\\remote\\example\\a.txt' }));
  await assert.rejects(native('unknown'), /不支持/);
  assert.deepEqual(opened, [await fs.realpath(file), await fs.realpath(imports)]);
});

test('the file opener accepts private chat attachments and refuses the database', async () => {
  const { chatRoot } = await native('info');
  const attachment = path.join(chatRoot, 'Files', '设备', '文档.pdf');
  const db = path.join(chatRoot, 'messages.sqlite');
  await fs.mkdir(path.dirname(attachment), { recursive: true });
  await fs.writeFile(attachment, '');
  await fs.writeFile(db, '');
  await native('open', { path: attachment });
  assert.equal(opened.at(-1), await fs.realpath(attachment));
  await assert.rejects(native('open', { path: db }), /仅允许/);
  assert.equal(opened.at(-1), await fs.realpath(attachment));
});

test('file picker imports to the private per-request chat directory', async () => {
  const { chatRoot } = await native('info');
  const dir = path.join(chatRoot, 'Files', 'Import', 'a'.repeat(64));
  await fs.mkdir(dir, { recursive: true });
  selections = [file];
  assert.equal(await native('import', { dir }), 1);
  assert.deepEqual(await fs.readFile(path.join(dir, path.basename(file))), await fs.readFile(file));
});
