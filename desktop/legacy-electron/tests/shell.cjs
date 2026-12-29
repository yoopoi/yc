'use strict';
// This module is only loaded by native.test.cjs. The shipped executable does
// not contain the alternate entry point or a destination override.
const cp = require('node:child_process');
const fs = require('node:fs/promises');
const path = require('node:path');
const http = require('node:http');
const { once } = require('node:events');
const { promisify } = require('node:util');
const assert = require('node:assert/strict');

module.exports = async function shellTest(win, native, profile) {
  const target = path.join(profile, 'output');
  const helper = path.join(profile, 'shell-test.exe');
  const csc = path.join(process.env.SystemRoot, 'Microsoft.NET', 'Framework64', 'v4.0.30319', 'csc.exe');
  await fs.mkdir(target);
  await promisify(cp.execFile)(csc, [
    '/nologo', '/platform:x64', '/main:ShellDropTest', '/out:' + helper,
    path.join(__dirname, '..', 'DragOut.cs'), path.join(__dirname, 'ShellDrop.cs'),
  ], { windowsHide: true });
  const spawn = cp.spawn;
  let starts = 0, requests = 0, failure;
  cp.spawn = function(file, args, opts) {
    if (path.basename(file) !== 'drag-out.exe') return spawn(file, args, opts);
    starts++;
    return spawn(helper, [], {
      ...opts, env: { ...process.env, SYNCDESK_TEST_DROP_TARGET: target },
    });
  };
  const secret = 'a'.repeat(64);
  const items = ['文件.txt', '空目录', '内容'].map((name, n) => ({
    device: 'b'.repeat(64), name, path: '上级/' + name,
    size: n ? 0 : 4, time: 42, dir: n > 0, shareId: 'c'.repeat(64),
  }));
  const server = http.createServer(async (req, res) => {
    if (req.method === 'GET') return res.end('<!doctype html><body>Drag source</body>');
    try {
      const body = [];
      for await (const chunk of req) body.push(chunk);
      const { op, args } = JSON.parse(Buffer.concat(body));
      assert.equal(req.url, '/rpc');
      assert.equal(op, 'exportFiles');
      assert.equal(req.headers['x-session'], secret);
      assert.deepEqual(args.items, items);
      assert.match(args.token, /^[a-f0-9-]{36}$/);
      requests++;
      const dest = await native('claimExport', { token: args.token });
      await assert.rejects(native('claimExport', { token: args.token }), /过期/);
      assert.equal(path.dirname(dest), path.join(profile, 'DragExports'));
      await fs.mkdir(path.join(dest, '空目录'));
      await fs.mkdir(path.join(dest, '内容'));
      await fs.writeFile(path.join(dest, '内容', 'a.txt'), 'data');
      await fs.writeFile(path.join(dest, '文件.txt'), 'test');
      res.end(JSON.stringify({ names: items.map(x => x.name) }));
    } catch (e) {
      failure = e;
      res.writeHead(400).end(JSON.stringify({ error: 'mock export failed' }));
    }
  });
  const wc = win.webContents;
  const debug = wc.debugger;
  try {
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
    const url = 'http://127.0.0.1:' + server.address().port + '/#' + secret;
    native.watchExports(win, url);
    // A hidden window can delay its first compositor frame after navigation.
    // Wait for hit testing to move to the new document before pressing.
    wc.setBackgroundThrottling(false);
    await win.loadURL(url);
    debug.attach();
    await wc.executeJavaScript('new Promise(r=>requestAnimationFrame(()=>requestAnimationFrame(()=>r(true))))');
    await wc.executeJavaScript([
      'window.results=[];',
      'window.pressed=false;',
      'window.addEventListener("pointerdown",e=>{if(e.isTrusted && e.buttons===1)window.pressed=true},true);',
      'window.addEventListener("syncdesk-drop",e=>results.push(JSON.parse(e.detail)));',
      'window.arm=()=>window.dispatchEvent(new CustomEvent("syncdesk-export", {detail: JSON.stringify(' +
        JSON.stringify({kind: 'start', items}) + ')}));',
      'window.dispatchEvent(new PointerEvent("pointerdown",{pointerType:"mouse",buttons:1}));',
      'arm();',
      'window.dispatchEvent(new PointerEvent("pointermove",{pointerType:"mouse",buttons:1,clientX:-10}));',
    ].join('\n'));
    assert.equal(starts, 0);
    async function mouse(type, x) {
      await debug.sendCommand('Input.dispatchMouseEvent', {
        type, x, y: 52, buttons: type === 'mouseReleased' ? 0 : 1,
        button: 'left', clickCount: 1,
      });
    }
    await debug.sendCommand('Input.dispatchMouseEvent', {type:'mouseMoved',x:35,y:52,button:'none'});
    await mouse('mousePressed', 50);
    assert.equal(await wc.executeJavaScript('window.pressed'), true, 'trusted mouse press reached the test document');
    await mouse('mouseMoved', 90);
    await wc.executeJavaScript('arm()');
    await mouse('mouseMoved', 100);
    assert.equal(requests, 0);
    await mouse('mouseMoved', -15);
    let results;
    for (let i=0; i<100; i++) {
      await new Promise(resolve => setTimeout(resolve, 50));
      results = await wc.executeJavaScript('results');
      if (failure) throw failure;
      if (results.length >= 3) break;
    }
    await mouse('mouseReleased', -15);
    assert.equal(starts, 1, JSON.stringify(results));
    assert.equal(requests, 1, JSON.stringify(results));
    assert.deepEqual(results.map(r=>r.kind), ['exportStarted', 'exportStatus', 'exportStatus']);
    assert.equal(JSON.stringify(results).includes(profile), false);
    assert.match(results.at(-1).message, /交给 Windows/);
    assert.equal(await fs.readFile(path.join(target, '文件.txt'), 'utf8'), 'test');
    assert.equal(await fs.readFile(path.join(target, '内容', 'a.txt'), 'utf8'), 'data');
    assert.deepEqual(await fs.readdir(path.join(target, '空目录')), []);
  } finally {
    cp.spawn = spawn;
    if (debug.isAttached()) debug.detach();
    server.close();
  }
};
