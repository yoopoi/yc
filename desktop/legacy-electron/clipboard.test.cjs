'use strict';

// The helper is compiled with /main:ClipboardTest and only uses an in-memory
// DataObject. Never call the real clipboard entry point from this suite.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const createClipboard = require('./clipboard.cjs');

test('Windows clipboard uses a single in-memory STA for each explicit pull', {
  skip: process.platform !== 'win32',
}, async t => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'syncdesk-clip-'));
  const file = name => path.join(dir, name);
  const helper = file('test-sta.exe');
  t.after(async () => {
    assert.equal(path.dirname(dir), path.resolve(os.tmpdir()));
    assert.match(path.basename(dir), /^syncdesk-clip-[\w-]{6}$/);
    await fs.rm(dir, { recursive: true, maxRetries: 3 });
  });
  const csc = path.join(process.env.SystemRoot, 'Microsoft.NET', 'Framework64', 'v4.0.30319', 'csc.exe');
  execFileSync(csc, [
    '/nologo', '/target:exe', '/platform:x64', '/optimize+', '/codepage:65001',
    '/r:System.Web.Extensions.dll', '/main:ClipboardTest', '/out:' + helper,
    path.join(__dirname, 'Clipboard.cs'), path.join(__dirname, 'tests', 'ClipboardTest.cs'),
  ], { windowsHide: true });
  const clip = createClipboard(helper);
  const sample = (...lines) => fs.writeFile(file('sample.txt'), lines.join('\n'));
  async function roundTrip(data) {
    assert.equal(await clip.write(data, dir), null);
    return JSON.parse(await fs.readFile(file('received.json'), 'utf8'));
  }

  await t.test('preserves text whitespace, emoji, CRLF and plain-text HTML fallback', async () => {
    const text = { kind: 'text', text: '  🌳 你好 & "\'\r\n第二行\t\n末尾\n ' };
    assert.deepEqual(await roundTrip(text), text);
    await sample('rich');
    assert.deepEqual(await clip.read(), { kind: 'text', text: '中文 #1\n中文 #2' });
    await sample('html');
    assert.deepEqual(await clip.read(), { kind: 'text', text: '跨设备 & 文字\r\n保留换行' });
    for (const payload of ['', 'ab\0cd', '文'.repeat(180000)]) {
      await assert.rejects(clip.write({ kind: 'text', text: payload }, dir), /剪贴板/);
    }
    await sample('empty');
    await assert.rejects(clip.read(), /为空/);
    await sample('other');
    await assert.rejects(clip.read(), /没有支持/);
  });

  await t.test('converts WinForms bitmap to PNG and back, retaining alpha, with bounded decoding', async () => {
    await sample('bitmap');
    const image = await clip.read();
    assert.equal(image.kind, 'image');
    const value = await roundTrip(image);
    const bytes = Buffer.from(value.data, 'base64');
    assert.equal(bytes.subarray(0, 8).toString('hex'), '89504e470d0a1a0a');
    assert.equal(bytes.readUInt32BE(16), 4);
    assert.equal(bytes.readUInt32BE(20), 5);
    for (const [width, height] of [[8193, 1], [4097, 4096]]) {
      bytes.writeUInt32BE(width, 16);
      bytes.writeUInt32BE(height, 20);
      await assert.rejects(clip.write({ kind: 'image', data: bytes.toString('base64') }, dir), /像素/);
    }
    await assert.rejects(clip.write({ kind: 'image', data: 'YWJj' }, dir), /图片/);
  });

  await t.test('round trips files without disclosing absolute paths or overwriting a previous paste', async () => {
    const name = "名称 $& '.txt";
    await fs.writeFile(file(name), '📥');
    await fs.writeFile(file('empty'), '');
    await sample('files', file(name), file('empty'));
    const expected = { kind: 'files', files: [
      { name, data: Buffer.from('📥').toString('base64') }, { name: 'empty', data: '' },
    ] };
    assert.deepEqual(await clip.read(), expected);
    assert.deepEqual(await roundTrip(expected), expected);
    const paths = async () => (await fs.readFile(file('paths.txt'), 'utf8')).replace(/^\ufeff/, '').trim().split(/\r?\n/);
    const [first, empty] = await paths();
    assert.equal(path.dirname(path.dirname(first)), file('ClipboardFiles'));
    assert.equal(path.dirname(first), path.dirname(empty));
    assert.equal(await fs.readFile(first, 'utf8'), '📥');
    assert.equal((await fs.stat(empty)).size, 0);
    const updated = { kind: 'files', files: [{ name, data: 'YQ==' }] };
    assert.deepEqual(await roundTrip(updated), updated);
    assert.notEqual((await paths())[0], first);
    assert.equal(await fs.readFile(first, 'utf8'), '📥');
    const old = new Date(Date.now() - 48 * 3600 * 1000);
    await fs.utimes(path.dirname(first), old, old);
    const other = path.join(file('ClipboardFiles'), 'not-ours');
    await fs.mkdir(other);
    await fs.utimes(other, old, old);
    await clip.cleanup(dir);
    await assert.rejects(fs.stat(first), /ENOENT/);
    assert.ok((await fs.stat(other)).isDirectory());
    assert.equal(await fs.readFile((await paths())[0], 'utf8'), 'a');
  });

  await t.test('rejects invalid, linked or oversize sources and never publishes a partial selection', async () => {
    const link = file('alias');
    await fs.link(file('empty'), link);
    const real = file('real');
    await fs.mkdir(real);
    await fs.writeFile(path.join(real, 'small'), '123');
    const junction = file('junction');
    await fs.symlink(real, junction, 'junction');
    const huge = file('large');
    await fs.writeFile(huge, '');
    await fs.truncate(huge, 12 * 1024 * 1024 + 1);
    for (const source of [link, path.join(junction, 'small'), real, huge, 'relative', '\\\\host\\share\\test', file('empty') + ':stream']) {
      await sample('files', source);
      await assert.rejects(clip.read(), /剪贴板/);
    }
    const cache = file('ClipboardFiles');
    const previous = await fs.readdir(cache);
    const good = { name: 'Valid', data: 'eA==' };
    for (const name of ['valid', 'CON.txt', 'a/b', '..', 'a:b', '..\\evil', 'bad.lnk', 'x.']) {
      await assert.rejects(clip.write({ kind: 'files', files: [good, { name, data: '' }] }, dir), /剪贴板/);
    }
    await assert.rejects(clip.write({ kind: 'files', files: Array(17).fill(good) }, dir), /16/);
    await fs.writeFile(file('busy'), '');
    await assert.rejects(clip.write({ kind: 'files', files: [good] }, dir), /剪贴板/);
    assert.deepEqual(await fs.readdir(cache), previous);
  });
});
