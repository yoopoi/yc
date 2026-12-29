'use strict';

// All disk paths and the local RPC secret stay in the main process. The
// renderer can arm a drag with share-relative metadata, never a destination.
const childProcess = require('node:child_process');
const { randomUUID } = require('node:crypto');
const fs = require('node:fs/promises');
const http = require('node:http');
const path = require('node:path');
const { createInterface } = require('node:readline');

const pending = new Map();
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const id = /^[a-f0-9]{64}$/;
const ttl = 24 * 60 * 60 * 1000;

function claimExport(token) {
  const root = pending.get(token);
  pending.delete(token);
  if (!root) throw new Error('拖出凭据已过期，请重新拖出');
  return root;
}

function selection(items, validName) {
  if (!Array.isArray(items) || !items.length || items.length > 512) return null;
  const result = [];
  const names = new Set();
  for (const item of items) {
    if (!item || typeof item.device !== 'string' || !id.test(item.device)
        || item.device !== items[0].device
        || (item.shareId != null && (typeof item.shareId !== 'string' || !id.test(item.shareId)))
        || typeof item.dir !== 'boolean' || typeof item.path !== 'string'
        || item.path.length > 32767 || !item.path.split('/').every(validName)
        || /[\u2066-\u2069]/.test(item.path)
        || typeof item.name !== 'string' || item.name !== path.posix.basename(item.path)
        || !Number.isSafeInteger(item.time) || !Number.isSafeInteger(item.size) || item.size < 0) {
      return null;
    }
    const name = item.name.toLowerCase();
    if (names.has(name)) return null;
    names.add(name);
    const { device, path: relative, name: leaf, dir, time, size, shareId } = item;
    result.push({ device, path: relative, name: leaf, dir, time, size, shareId });
  }
  return result;
}

async function checkedDir(dir) {
  const stat = await fs.lstat(dir);
  if (!stat.isDirectory() || stat.isSymbolicLink() ||
      path.relative(dir, await fs.realpath(dir)) !== '') {
    throw new Error('拖出临时目录不可用');
  }
  return stat;
}

// A shell target may open its own handles to a CF_HDROP path after the
// gesture has completed. Never delete on mouse-up, even on multi-GB copies.
async function discard(root, token, minimumAge = 0) {
  const dir = path.join(root, token);
  if (!uuid.test(token) || path.dirname(dir) !== root || pending.has(token)) return;
  await checkedDir(root);
  const stat = await checkedDir(dir);
  if (Date.now() - stat.mtimeMs < minimumAge) return;
  await fs.rm(dir, { recursive: true, force: true });
}

async function cleanOld(root) {
  await checkedDir(root);
  for (const token of await fs.readdir(root)) {
    await discard(root, token, ttl).catch(() => {});
  }
}

async function stagedPaths(dir, items, reply) {
  await checkedDir(dir);
  if (!Array.isArray(reply?.names) || items.length !== reply.names.length ||
      items.some((item, i) => item.name !== reply.names[i])) throw new Error('导出内容不完整');
  const paths = [];
  for (const item of items) {
    const filename = path.join(dir, item.name);
    const stat = await fs.lstat(filename);
    if (path.dirname(filename) !== dir || stat.isSymbolicLink() ||
        (item.dir ? !stat.isDirectory() : !stat.isFile() || stat.size !== item.size) ||
        path.relative(filename, await fs.realpath(filename)) !== '') {
      throw new Error('导出内容已更改，请重新拖出');
    }
    paths.push(filename);
  }
  return paths;
}

function watchExports(win, url, validName) {
  const { app } = require('electron');
  const contents = win.webContents;
  const root = path.join(app.getPath('userData'), 'DragExports');
  const channel = 'syncdesk:export';
  const [location, secret] = url.split('#');
  let idle, current, closed = false;
  const owns = event => event.sender === contents && !!event.senderFrame &&
    event.senderFrame === contents.mainFrame &&
    event.senderFrame.url.split('#')[0] === location;
  const send = data => {
    if (!closed && !contents.isDestroyed()) contents.send(channel, data);
  };
  const status = message => send({ kind: 'exportStatus', message });
  async function rpc(op, args) {
    // Staging a large selection can take longer than fetch's headers
    // timeout. The paired engine owns timeouts and retries per stream.
    const body = Buffer.from(JSON.stringify({ op, args }));
    const reply = await new Promise((resolve, reject) => {
      const req = http.request(location + 'rpc', {
        method: 'POST', agent: false,
        headers: { 'Content-Type': 'application/json', 'Content-Length': body.length, 'x-session': secret },
      }, resolve);
      req.once('error', reject);
      req.end(body);
    });
    const chunks = [];
    for await (const chunk of reply) chunks.push(chunk);
    const result = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (reply.statusCode !== 200 || result.error) throw new Error(result.error || '导出失败');
    return result;
  }

  cleanOld(root).catch(() => {});
  function warm() {
    if (closed || idle || current) return;
    const handle = win.getNativeWindowHandle().readBigUInt64LE().toString();
    const child = childProcess.spawn(path.join(__dirname, 'bin', 'drag-out.exe'), [handle], {
      windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'],
    });
    idle = child;
    child.stdin.on('error', () => {});
    child.on('error', () => { if (idle === child) idle = null; });
    child.on('exit', () => { if (idle === child) idle = null; });
  }

  // The helper reads no files while idle. Initializing OLE before the first
  // drag keeps a quick gesture from ending during .NET startup.
  win.once('show', warm);
  contents.ipc.on(channel, (event, payload) => {
    if (!owns(event) || closed || current || !payload) return;
    if (payload.kind === 'arm') return warm();
    if (payload.kind !== 'start') return;
    const items = selection(payload.items, validName);
    if (!items) {
      send({ kind: 'exportEnded' });
      return status('请选择同一设备中 1 至 512 项有效文件，避免重复名称');
    }

    warm();
    const child = idle;
    idle = null;
    current = child;
    const token = randomUUID(), directory = path.join(root, token);
    let work, outcome, error, ready = false;
    async function materialize() {
      status('正在准备拖出的 ' + items.length + ' 项，请保持设备在线');
      await fs.mkdir(root, { recursive: true });
      await checkedDir(root);
      await fs.mkdir(directory);
      if (child !== current || closed) return;
      pending.set(token, directory);
      const result = await rpc('exportFiles', { token, items });
      if (pending.has(token)) throw new Error('导出凭据未确认');
      const paths = await stagedPaths(directory, items, result);
      if (child !== current || closed) return;
      ready = true;
      child.stdin.end(Buffer.from(paths.join('\0')).toString('base64') + '\n');
    }

    createInterface({ input: child.stdout }).on('line', line => {
      if (line === 'started') send({ kind: 'exportStarted' });
      else if (line === 'request' && !work) {
        work = materialize().catch(e => {
          error = e.message || '无法准备拖出的文件';
          child.stdin.end('\n');
        });
      } else if (['cancelled', 'failed', 'done'].includes(line)) outcome = line;
    });
    child.once('close', () => {
      current = null;
      if (child.exitCode === 0 && !closed && win.isVisible()) warm();
      pending.delete(token);
      send({ kind: 'exportEnded' });
      if (work && !ready) {
        rpc('cancelExport', { token }).catch(() => {});
        work.finally(() => discard(root, token).catch(() => {}));
      }
      if (ready) setTimeout(() => discard(root, token, ttl).catch(() => {}), ttl + 1000).unref();
      if (error) status(error);
      else if (outcome === 'done' && ready) status('已将 ' + items.length + ' 项交给 Windows 复制');
      else if (outcome !== 'cancelled') status('无法拖出，请重新拖到 Windows 桌面或资源管理器');
      else status('已取消拖出');
    });
    child.stdin.write('start\n');
  });
  function stop() {
    idle?.kill();
    current?.kill();
  }
  contents.on('render-process-gone', stop);
  contents.on('did-start-navigation', details => {
    if (details.isMainFrame && !details.isSameDocument) stop();
  });
  contents.once('destroyed', () => { closed = true; stop(); });
}

module.exports = { claimExport, watchExports };

