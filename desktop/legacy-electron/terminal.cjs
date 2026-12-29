'use strict';

// One desktop approval opens one short-lived loopback handoff. The Dart
// engine carries SSH inside its authenticated connection to the paired peer.
// No system sshd configuration, OS usernames or authorized_keys are involved.
const { execFile } = require('node:child_process');
const { createHash } = require('node:crypto');
const { createServer } = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { promisify } = require('node:util');
const { Server, utils } = require('ssh2');

const algorithm = 'ecdsa-sha2-nistp256';
const program = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32',
  'WindowsPowerShell', 'v1.0', 'powershell.exe');
let active;

function validateKey(text) {
  if (typeof text !== 'string' || text.length !== 140) throw new Error('终端公钥格式无效');
  const key = utils.parseKey(algorithm + ' ' + text);
  if (key instanceof Error || key.type !== algorithm ||
      key.getPublicSSH().toString('base64') !== text || key.getPublicSSH()[39] !== 4) {
    throw new Error('终端公钥格式无效');
  }
  return key;
}

async function checkUser() {
  if (process.platform !== 'win32' || Number(os.release().split('.')[2]) < 18309) {
    throw new Error('此终端需要支持 ConPTY 的 Windows 10 或更新版本');
  }
  // Refuse elevated processes even if the user launched Electron as admin.
  const { stdout } = await promisify(execFile)(program, [
    '-NoProfile', '-NonInteractive', '-Command',
    '([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)',
  ], { windowsHide: true, timeout: 6000, shell: false });
  if (stdout.trim() !== 'False') throw new Error('请先以普通用户身份启动电脑客户端');
}

function dimensions(info) {
  const bound = (n, max, fallback) => Math.min(max, Math.max(1, n || fallback));
  return { cols: bound(info.cols, 500, 80), rows: bound(info.rows, 250, 24) };
}

function createSession(session, key) {
  const host = utils.generateKeyPairSync('ecdsa', { bits: 256 });
  const fingerprint = 'SHA256:' + createHash('sha256')
    .update(utils.parseKey(host.public).getPublicSSH()).digest('base64').replace(/=+$/, '');
  const ssh = new Server({ hostKeys: [host.private], keepaliveInterval: 15000, keepaliveCountMax: 3 });
  const listener = createServer({ pauseOnConnect: true });
  let socket, terminal, timer, ended = false;
  function stop() {
    if (ended) return;
    ended = true;
    clearTimeout(timer);
    if (listener.listening) listener.close();
    socket?.destroy();
    try { terminal?.kill(); } catch { /* Already closed by ConPTY. */ }
    if (active === api) active = null;
  }

  function shell(channel, size) {
    const env = { ...process.env, TERM: 'xterm-256color' };
    delete env.ELECTRON_RUN_AS_NODE;
    const pty = terminal = require('node-pty').spawn(program, ['-NoLogo', '-NoProfile'], {
      ...size, cwd: os.homedir(), env, useConpty: true,
    });
    // node-pty 1.1.0 races a forked PID lookup against ClosePseudoConsole.
    // The helper can only attach after the console has disappeared and then
    // tries to kill a stale PID five seconds later. Scope this workaround to
    // our ConPTY and let Windows close its attached processes by handle.
    if (pty._agent?._useConpty && !pty._agent._useConptyDll) {
      pty._agent._getConsoleProcessList = async () => [];
    }
    clearTimeout(timer);
    timer = setTimeout(stop, 30 * 60 * 1000).unref();
    channel.setEncoding('utf8');
    channel.on('error', stop).once('close', stop).once('end', stop);
    channel.on('data', text => {
      if (!ended && terminal) {
        timer.refresh();
        try { pty.write(text); } catch { stop(); }
      }
    });
    pty.on('error', stop);
    pty.onData(text => {
      if (!ended && terminal && !channel.write(text)) pty.pause();
    });
    channel.on('drain', () => { if (!ended && terminal) pty.resume(); });
    pty.onExit(({ exitCode }) => {
      // node-pty 1.1.0 disposes this worker in kill() but not when the
      // shell exits on its own. Never signal a PID that has already exited.
      pty._agent?._conoutSocketWorker?.dispose();
      if (ended) return;
      terminal = null;
      clearTimeout(timer);
      timer = setTimeout(stop, 1500).unref();
      channel.exit(exitCode >>> 0);
      channel.end();
    });
  }

  ssh.on('connection', client => {
    client.on('error', stop).once('close', stop);
    client.on('authentication', ctx => {
      if (ctx.method === 'publickey' && ctx.username === 'syncdesk' &&
          ctx.key.algo === algorithm && ctx.key.data.equals(key.getPublicSSH())) {
        // ssh2 sends PK_OK for probes. Only a verified signature can cause ready.
        if (!ctx.signature || key.verify(ctx.blob, ctx.signature, ctx.hashAlgo) === true) {
          return ctx.accept();
        }
      }
      ctx.reject(['publickey']);
    });
    client.once('ready', () => {
      // ssh2 rejects all unhandled channels and requests, including forwarding,
      // exec, SFTP, environment changes, and additional shell sessions.
      client.once('session', accept => {
        const request = accept();
        let size;
        request.on('error', stop).once('close', stop);
        request.once('pty', (allow, deny, info) => {
          size = dimensions(info);
          allow?.();
        });
        request.on('window-change', (allow, deny, info) => {
          if (!size || ended) return deny?.();
          size = dimensions(info);
          try { terminal?.resize(size.cols, size.rows); } catch { return stop(); }
          allow?.();
        });
        request.once('shell', (allow, deny) => {
          if (!size || ended) return deny?.();
          try { shell(allow(), size); } catch { stop(); }
        });
      });
    });
  });
  listener.on('connection', incoming => {
    if (ended || socket || incoming.remoteAddress !== '127.0.0.1') return incoming.destroy();
    listener.close();
    socket = incoming;
    socket.on('error', stop).once('close', stop);
    ssh.injectSocket(incoming);
  });
  const api = {
    session, stop,
    async listen() {
      await checkUser();
      if (ended) throw new Error('终端请求已取消');
      return new Promise((resolve, reject) => {
        listener.on('error', error => { stop(); reject(error); });
        listener.listen({ host: '127.0.0.1', port: 0, exclusive: true }, () => {
          if (ended) {
            listener.close();
            reject(new Error('终端请求已取消'));
            return;
          }
          timer = setTimeout(stop, 30000).unref();
          resolve({ port: listener.address().port, fingerprint });
        });
      });
    },
  };
  return api;
}

exports.start = async ({ session, publicKey }) => {
  if (typeof session !== 'string' || !/^[a-f0-9]{64}$/.test(session)) {
    throw new Error('终端会话无效');
  }
  if (active) throw new Error('已有终端会话，请先断开');
  const next = active = createSession(session, validateKey(publicKey));
  try { return await next.listen(); }
  catch (e) { next.stop(); throw e; }
};
exports.stop = ({ session }) => {
  if (active?.session === session) active?.stop();
  return null;
};
exports.close = () => active?.stop();
