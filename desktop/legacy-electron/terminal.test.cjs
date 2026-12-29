'use strict';

const { test, afterEach } = require('node:test');
const assert = require('node:assert/strict');
const { createHash, randomBytes } = require('node:crypto');
const { once } = require('node:events');
const { setTimeout: delay } = require('node:timers/promises');
const { Client, utils } = require('ssh2');
const terminal = require(process.env.SYNC_DESK_TERMINAL_TEST_PATH || './terminal.cjs');

const session = randomBytes(32).toString('hex');
const key = utils.generateKeyPairSync('ecdsa', { bits: 256 });
const publicKey = utils.parseKey(key.public).getPublicSSH().toString('base64');
const begin = () => terminal.start({ session, publicKey });
afterEach(terminal.close);

async function connect({ port, fingerprint }, options = {}) {
  const c = new Client();
  const ready = once(c, 'ready');
  c.on('error', () => {});
  c.connect({
    host: '127.0.0.1', port, username: 'syncdesk', privateKey: key.private, readyTimeout: 8000,
    hostVerifier: host => 'SHA256:' + createHash('sha256').update(host).digest('base64').replace(/=+$/, '') === fingerprint,
    ...options,
  });
  await ready;
  return c;
}

const open = client => new Promise((resolve, reject) => {
  client.shell({ cols: 88, rows: 32, term: 'xterm-256color' }, (error, shell) => error ? reject(error) : resolve(shell));
});

async function waitFor(condition) {
  for (let retry = 0; retry < 200; retry++) {
    if (condition()) return;
    await delay(50);
  }
  assert.fail('Expected output did not arrive');
}

test('invalid IDs and key formats do not start a terminal', async () => {
  await assert.rejects(terminal.start({ session: 'xx', publicKey }), /会话/);
  await assert.rejects(terminal.start({ session, publicKey: 'wrong' }), /公钥/);
});

if (process.platform === 'win32') {
  test('loopback SSH requires the exact session key and username', {timeout: 30000}, async () => {
    for (const options of [
      { privateKey: undefined, password: 'unused' },
      { privateKey: utils.generateKeyPairSync('ecdsa', { bits: 256 }).private },
      { username: 'wrong-user' },
    ]) {
      const hint = await begin();
      await assert.rejects(connect(hint, options), /authentication methods failed/);
      terminal.stop({session});
    }
  });

  test('non-interactive exec and forwarding are rejected', {timeout: 15000}, async () => {
    const client = await connect(await begin());
    try {
      await assert.rejects(new Promise((resolve,reject) => {
        client.forwardIn('127.0.0.1', 0, err => err ? reject(err) : resolve());
      }));
      await assert.rejects(new Promise((resolve,reject) => {
        client.exec('echo forbidden', err => err ? reject(err) : resolve());
      }));
    } finally { client.end(); }
  });

  test('shell exit returns the process code and closes the connection', {timeout: 24000}, async () => {
    const client = await connect(await begin());
    try {
      const channel = await open(client);
      let ready = '';
      channel.on('data', data => { ready += data.toString(); });
      await waitFor(() => ready.includes('PS '));
      const closed = once(channel, 'close');
      channel.write('exit 7\r');
      const [code] = await closed;
      assert.equal(code, 7);
    } finally { client.end(); }
  });

  test('Windows ConPTY supports I/O, resize, single connection and termination', {timeout: 30000}, async () => {
    const hint = await begin();
    const client = await connect(hint);
    try {
      await assert.rejects(begin(), /已有终端会话/);
      await assert.rejects(connect(hint), /ECONNREFUSED/);
      terminal.stop({ session: 'b'.repeat(64) });
      const channel = await open(client);
      let output = '';
      channel.setEncoding('utf8');
      channel.on('data', text => { output += text; });
      await waitFor(() => output.includes('PS '));
      channel.setWindow(36, 95, 0, 0);
      await delay(220);
      channel.write("'TERM_' + [Console]::WindowWidth + 'x' + [Console]::WindowHeight + '_' + (6*7) + '_' + $PID\r");
      await waitFor(() => /TERM_95x36_42_\d+/.test(output));
      const pid = Number(/TERM_95x36_42_(\d+)/.exec(output)[1]);
      const closed = once(client,'close');
      terminal.stop({session});
      await closed;
      await waitFor(() => {
        try { process.kill(pid,0); return false; } catch { return true; }
      });
    } finally { client.end(); }
  });

  test('closing a session ends its attached child without a PID lookup helper', {timeout: 30000}, async () => {
    const childProcess = require('node:child_process');
    const original = childProcess.fork;
    let lookups = 0;
    const client = await connect(await begin());
    childProcess.fork = function (module, ...args) {
      if (module.includes('conpty_console_list_agent')) lookups++;
      return original.call(this, module, ...args);
    };
    try {
      const channel = await open(client);
      let output = '';
      channel.setEncoding('utf8');
      channel.on('data', text => { output += text; });
      await waitFor(() => output.includes('PS '));
      channel.write("'PARENT_' + $PID\r");
      await waitFor(() => /PARENT_\d+/.test(output));
      channel.write("powershell.exe -NoProfile -Command { 'CHILD_' + $PID; Start-Sleep 30 }\r");
      await waitFor(() => /CHILD_\d+/.test(output));
      const parent = Number(/PARENT_(\d+)/.exec(output)[1]);
      const child = Number(/CHILD_(\d+)/.exec(output)[1]);
      assert.notEqual(parent, child);
      client.end();
      await waitFor(() => [parent, child].every(pid => {
        try { process.kill(pid, 0); return false; } catch { return true; }
      }));
      assert.equal(lookups, 0);
    } finally {
      childProcess.fork = original;
      client.end();
    }
  });
}
