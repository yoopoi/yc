'use strict';

// Called only by the main process on behalf of the local Dart engine. The
// engine resolves shared paths before they cross this boundary.
const { app, BrowserWindow, dialog, nativeTheme, safeStorage, shell } = require('electron');
const { execFile } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { constants, promises: fs } = require('node:fs');
const { isIPv4 } = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { promisify } = require('node:util');
const exporter = require('./export.cjs');
const terminal = require('./terminal.cjs');
const clipboard = require('./clipboard.cjs')(path.join(__dirname, 'bin', 'clipboard.exe'));
app.once?.('ready', () => {
  // Remove expired paste files if present. This never reads the clipboard.
  const profile = app.getPath('userData');
  fs.lstat(path.join(profile, 'ClipboardFiles')).then(info => {
    if (info.isDirectory() && !info.isSymbolicLink()) return clipboard.cleanup(profile);
  }).catch(() => {});
});
app.once?.('before-quit', terminal.close);
const thumbnail = require('./thumbnail.cjs')(path.join(__dirname, 'bin', 'thumbnail.exe'));
app.once?.('will-quit', thumbnail.close);
const pdf = require('./pdf.cjs')(path.join(__dirname, 'bin', 'thumbnail.exe'));
app.once?.('before-quit', () => pdf.close());
const cad = require('./cad.cjs')(path.join(__dirname, 'bin', 'cad', 'SyncDesk.Cad.exe'));
app.once?.('before-quit', () => cad.close());

const exec = promisify(execFile);
const powerShell = path.join(
  process.env.SystemRoot || 'C:\\Windows', 'System32',
  'WindowsPowerShell', 'v1.0', 'powershell.exe',
);

// The engine sends the saved preference before the first window exists.
// Electron applies the same source to CSS prefers-color-scheme and Flutter.
function windowAppearance() {
  const dark = nativeTheme.shouldUseDarkColors;
  return {
    backgroundColor: dark ? '#101722' : '#ffffff',
    titleBarOverlay: {
      color: dark ? '#141d2b' : '#eff4fc',
      symbolColor: dark ? '#e7effd' : '#253653',
      height: 40,
    },
  };
}

function watchAppearance(win) {
  function refresh() {
    if (win.isDestroyed()) return;
    const { backgroundColor, titleBarOverlay } = windowAppearance();
    win.setBackgroundColor(backgroundColor);
    win.setTitleBarOverlay(titleBarOverlay);
  }
  nativeTheme.on('updated', refresh);
  win.once('closed', () => nativeTheme.off('updated', refresh));
}

// The commands below are constant. Passing file paths in the child environment
// avoids interpolating file names into PowerShell expressions.
async function windows(script, env = {}) {
  const { stdout } = await exec(powerShell, [
    '-NoLogo', '-NoProfile', '-NonInteractive', '-STA', '-Command',
    "$ErrorActionPreference='Stop'; $ProgressPreference='SilentlyContinue'; " +
    '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false); ' + script,
  ], {
    encoding: 'utf8', windowsHide: true, timeout: 8000, shell: false,
    env: { ...process.env, ...env },
  });
  return stdout.trim();
}

function interfaces() {
  const adapters = [];
  for (const [name, addresses] of Object.entries(os.networkInterfaces())) {
    for (const row of addresses || []) {
      if (!row.internal && isIPv4(row.address) && isIPv4(row.netmask)) {
        adapters.push({ name, ip: row.address, mask: row.netmask });
      }
    }
  }
  return adapters;
}

// Re-query immediately on adapter changes, while coalescing polling calls.
const adapterQueries = new Map();
function tethered(kind) {
  const adapters = interfaces();
  const key = JSON.stringify(adapters);
  const cached = adapterQueries.get(kind);
  if (cached?.key === key && cached.until > Date.now()) {
    return cached.pending;
  }
  const match = kind === 'bluetooth'
    ? '$_.InterfaceDescription -match "Bluetooth|蓝牙|BTHPAN" -or ' +
      '$_.PnPDeviceID -match "BTHPAN" -or $_.DriverName -match "BTHPAN"'
    : '$_.InterfaceDescription -match ' +
      '"RNDIS|Remote\\s*NDIS|远程\\s*NDIS|\\bNCM\\b|USB.*(Tether|共享)|Mobile Device Ethernet"';
  const pending = windows(
    '$ids = @(Get-NetAdapter | Where-Object { ' +
    '$_.Status -eq "Up" -and (' + match + ')' +
    ' } | Select-Object -ExpandProperty ifIndex); ' +
    'if ($ids.Count) { Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $ids ' +
    '| Select-Object -ExpandProperty IPAddress }',
  ).then((text) => {
    const matches = new Set(text.split(/\s+/));
    return adapters.map(({ ip }) => ip).filter(ip => matches.has(ip));
  }).catch(() => []);
  adapterQueries.set(kind, { key, until: Date.now() + 8000, pending });
  return pending;
}

function cpuTimes(cpus) {
  let idle = 0, total = 0;
  for (const { times } of cpus) {
    idle += times.idle;
    for (const value of Object.values(times)) total += value;
  }
  return { idle, total, at: Date.now() };
}

let previous = cpuTimes(os.cpus());
let load = null;
let model;

async function stats(root) {
  const cpus = os.cpus();
  const current = cpuTimes(cpus);
  if (current.at - previous.at >= 400) {
    const elapsed = current.total - previous.total;
    load = elapsed > 0
      ? Math.min(1, Math.max(0, 1 - (current.idle - previous.idle) / elapsed))
      : null;
    previous = current;
  }
  model ??= windows(
    '$pc=Get-CimInstance -ClassName Win32_ComputerSystem -Property Manufacturer,Model; ' +
    'Write-Output ($pc.Manufacturer + " " + $pc.Model)',
  ).catch(() => os.machine());
  const disk = await fs.statfs(root).catch(() => null);
  return {
    memory: os.totalmem(), available: os.freemem(),
    total: disk ? disk.blocks * disk.bsize : 0,
    free: disk ? disk.bavail * disk.bsize : 0,
    model: (await model) || os.machine(),
    cpu: cpus[0]?.model.trim() || os.machine(),
    os: os.version() + ' ' + os.release(), load,
  };
}

function validName(name) {
  return name && name.length <= 245 && !name.toLowerCase().startsWith('.syncdesk-')
    && !/[<>:"/\\|?*\x00-\x1f\u202a-\u202e]|[. ]$/.test(name)
    && !/^(con|prn|aux|nul|com[\d¹²³]|lpt[\d¹²³]) *(?:\.|$)/i.test(name);
}

async function localPath(input, kind) {
  // Exclude UNC paths, drive-relative paths, alternate data streams and
  // access through links or reparse points.
  if (typeof input !== 'string' || !path.isAbsolute(input)
      || (process.platform === 'win32' && !/^[a-z]:[\\/]/i.test(input))
      || input.slice(path.parse(input).root.length).split(/[\\/]/)
        .some(part => part && !validName(part))) {
    throw new Error('路径无效，请选择本地文件或文件夹');
  }
  const resolved = await fs.realpath(input);
  const item = await fs.lstat(input);
  if (path.relative(resolved, input) !== '' || item.isSymbolicLink()
      || (kind === 'dir' && !item.isDirectory())
      || (kind === 'file' && !item.isFile())) {
    throw new Error('无法访问链接或文件类型不匹配');
  }
  return resolved;
}

const drops = new Map();
function revokeDrop(token) {
  clearTimeout(drops.get(token)?.timer);
  drops.delete(token);
}

function watchDrops(win, url) {
  const contents = win.webContents;
  const channel = 'syncdesk:register-drop';
  const location = url.split('#')[0];
  const revokeAll = () => {
    for (const token of drops.keys()) revokeDrop(token);
  };
  contents.ipc.handle(channel, (event, paths) => {
    if (event.sender !== contents || !event.senderFrame ||
        event.senderFrame !== contents.mainFrame ||
        event.senderFrame.url.split('#')[0] !== location ||
        !Array.isArray(paths) || !paths.length || paths.length > 512) return null;
    const selection = [];
    for (const input of paths) {
      if (typeof input !== 'string' || input.length > 32767) return null;
      const full = input.replaceAll('/', '\\').replace(/\\$/, '');
      if (!/^[a-z]:\\/i.test(full) || /[\u2066-\u2069]/.test(full) ||
          !full.slice(3).split('\\').every(validName)) return null;
      selection.push(full);
    }
    // Register synchronously to preserve drop coordinates. Resolve and check
    // actual files only when the transfer engine accepts this exact ticket.
    while (drops.size >= 16) revokeDrop(drops.keys().next().value);
    const token = randomUUID();
    const ttl = 60000;
    const timer = setTimeout(() => revokeDrop(token), ttl).unref();
    drops.set(token, { selection, expires: Date.now() + ttl, timer });
    return token;
  });
  contents.on('did-start-navigation', details => {
    if (details.isMainFrame && !details.isSameDocument) revokeAll();
  });
  contents.on('render-process-gone', revokeAll);
  contents.once('destroyed', revokeAll);
}

function claimDrop(token) {
  const ticket = drops.get(token);
  revokeDrop(token);
  if (!ticket || ticket.expires <= Date.now()) throw new Error('拖入已失效，请重新拖入');
  // Do not stat or follow anything here. The engine's DropSource checks
  // drive type and each ancestor for reparse points before accessing data,
  // including on a later resume. Only the local engine consumes this reply.
  return ticket.selection;
}

async function choose(properties) {
  const owner = BrowserWindow.getAllWindows()[0];
  const options = { properties, dontAddToRecent: true };
  const result = owner ? await dialog.showOpenDialog(owner, options)
    : await dialog.showOpenDialog(options);
  return result.canceled ? [] : result.filePaths;
}

async function copyUnique(file, directory) {
  const { name, ext } = path.parse(file);
  for (let i = 1; i <= 10000; i++) {
    const suffix = i === 1 ? '' : ' (' + i + ')';
    const leaf = name.slice(0, 245 - suffix.length - ext.length) + suffix + ext;
    const destination = path.join(directory, leaf);
    if (!validName(leaf) || path.dirname(destination) !== directory) {
      throw new Error('文件名无效或过长');
    }
    try {
      await fs.copyFile(file, destination, constants.COPYFILE_EXCL);
      return;
    } catch (error) {
      if (error.code !== 'EEXIST') throw error;
    }
  }
  throw new Error('同名文件过多');
}

async function importFiles(dir, files) {
  const directory = await localPath(dir, 'dir');
  let count = 0;
  for (const entry of files) {
    // Clipboard selections can contain folders, broken links or ejected media.
    const file = await localPath(entry, 'file').catch(() => null);
    if (!file) continue;
    await copyUnique(file, directory);
    count++;
  }
  return count;
}

const openable = new Set((
  'txt md csv pdf doc docx xls xlsx ppt pptx odt ods odp rtf dwg dxf ' +
  'png jpg jpeg jfif heic heif avif bmp gif webp ico tif tiff apng ' +
  'mp4 m4v webm mov mkv avi mpeg mpg 3gp 3gpp mp3 aac m4a wav ogg opus flac'
).split(' '));

async function save(target, data) {
  if (typeof data !== 'string' || !await safeStorage.isAsyncEncryptionAvailable()) {
    throw new Error('无法加密本机配置');
  }
  const encrypted = await safeStorage.encryptStringAsync(data);
  const temp = target + '.' + randomUUID() + '.part';
  try {
    await fs.writeFile(temp, encrypted, { flag: 'wx', mode: 0o600 });
    await fs.rename(temp, target);
  } finally {
    await fs.rm(temp, { force: true });
  }
}

module.exports = async function native(op, args = {}) {
  const target = path.join(app.getPath('userData'), 'settings.enc');
  switch (op) {
    case 'claimDrop':
      return claimDrop(args.token);
    case 'claimExport':
      return exporter.claimExport(args.token);
    case 'appearance': {
      const source = args.eink === true ? 'light' : args.theme;
      if (!['system', 'light', 'dark'].includes(source)) {
        throw new Error('无效的显示主题');
      }
      if (nativeTheme.themeSource !== source) nativeTheme.themeSource = source;
      return null;
    }
    case 'info': {
      const root = path.join(app.getPath('downloads'), 'SyncDesk');
      const chatRoot = path.join(app.getPath('userData'), 'Chats');
      const thumbRoot = path.join(app.getPath('userData'), 'Thumbnails');
      const syncRoot = path.join(app.getPath('userData'), 'FolderSync');
      return { platform: 'Windows', name: os.hostname(), root, chatRoot, thumbRoot, syncRoot };
    }
    case 'thumbnail': {
      const file = await localPath(args.path, 'file').catch(() => null);
      return file ? thumbnail(file, args.size ?? 160) : null;
    }
    case 'pdfOpen':
      return pdf.open(args);
    case 'pdfPage':
      return pdf.page(args);
    case 'pdfClose':
      if (typeof args.session === 'string') await pdf.close(args);
      return null;
    case 'cadOpen':
      return cad.open(args);
    case 'cadTile':
      return cad.tile(args);
    case 'cadClose':
      if (typeof args.session === 'string') await cad.close(args.session);
      return null;
    case 'load': {
      const bytes = await fs.readFile(target).catch(error => {
        if (error.code === 'ENOENT') return null;
        throw error;
      });
      return bytes ? (await safeStorage.decryptStringAsync(bytes)).result : null;
    }
    case 'save':
      await save(target, args.data);
      return null;
    case 'stats':
      return stats(args.root);
    case 'terminalStart':
      return terminal.start(args);
    case 'terminalStop':
      return terminal.stop(args);
    case 'interfaces':
      return interfaces();
    case 'usb':
    case 'bluetooth':
      return tethered(op);
    case 'bluetoothSettings':
      await shell.openExternal('ms-settings:bluetooth');
      return null;
    case 'pickRoot': {
      const [choice] = await choose(['openDirectory', 'createDirectory']);
      return choice ? localPath(choice, 'dir') : null;
    }
    case 'import':
      return importFiles(args.dir, await choose(['openFile', 'multiSelections']));
    case 'clipboardRead':
      return clipboard.read();
    case 'clipboardWrite':
      return clipboard.write(args, app.getPath('userData'));
    case 'paste': {
      const json = await windows(
        'Add-Type -AssemblyName System.Windows.Forms; ' +
        '$items=[Windows.Forms.Clipboard]::GetFileDropList(); ' +
        'ConvertTo-Json -InputObject @($items) -Compress',
      );
      const files = JSON.parse(json);
      return Array.isArray(files) ? importFiles(args.dir, files) : 0;
    }
    case 'copy': {
      const file = await localPath(args.path, 'file');
      await windows(
        'Add-Type -AssemblyName System.Windows.Forms; ' +
        '$items=[Collections.Specialized.StringCollection]::new(); ' +
        '$null=$items.Add($env:SYNC_DESK_FILE); ' +
        '[Windows.Forms.Clipboard]::SetFileDropList($items)',
        { SYNC_DESK_FILE: file },
      );
      return null;
    }
    case 'open': {
      const file = await localPath(args.path, 'file');
      if (!openable.has(path.extname(file).slice(1).toLowerCase())) {
        throw new Error('仅允许通过系统应用打开常用文档和媒体文件');
      }
      const error = await shell.openPath(file);
      if (error) throw new Error('无法打开文件，请检查系统默认应用');
      return null;
    }
    case 'reveal':
      shell.showItemInFolder(await localPath(args.path));
      return null;
    default:
      throw new Error('不支持的本机操作');
  }
};

module.exports.windowAppearance = windowAppearance;
module.exports.watchAppearance = watchAppearance;
module.exports.watchDrops = watchDrops;
module.exports.watchExports = (win, url) => exporter.watchExports(win, url, validName);
