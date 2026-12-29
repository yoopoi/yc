'use strict';

// node --test desktop/thumbnail.test.cjs. No running Electron instance needed.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs/promises');
const os = require('node:os');
const path = require('node:path');
const createThumbnailer = require('./thumbnail.cjs');
const createPdfReader = require('./pdf.cjs');

function samplePdf() {
  // A landscape first page and portrait second page detect page/rotation errors.
  const content = '0 0 1 rg 20 20 60 40 re f\n';
  const objects = [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Count 2 /Kids [3 0 R 4 0 R] >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] /Resources <<>> /Contents 5 0 R >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 200] /Resources <<>> >>',
    '<< /Length ' + content.length + ' >>\nstream\n' + content + 'endstream',
  ];
  let data = '%PDF-1.4\n';
  let refs = 'xref\n0 6\n0000000000 65535 f \n';
  objects.forEach((obj, i) => {
    refs += String(data.length).padStart(10, '0') + ' 00000 n \n';
    data += (i + 1) + ' 0 obj\n' + obj + '\nendobj\n';
  });
  return data + refs + 'trailer\n<< /Root 1 0 R /Size 6 >>\nstartxref\n' + data.length + '\n%%EOF\n';
}

function checkPng(encoded, width, height) {
  assert.ok(encoded && encoded.length <= 512 * 1024, 'expected a bounded thumbnail');
  const data = Buffer.from(encoded, 'base64');
  assert.equal(data.subarray(0, 8).toString('hex'), '89504e470d0a1a0a');
  assert.deepEqual([data.readUInt32BE(16), data.readUInt32BE(20)], [width, height]);
}

test('Windows offline thumbnail workers', { skip: process.platform !== 'win32' }, async t => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'syncdesk-thumbnail-'));
  const helper = path.join(dir, 'thumbnail.exe');
  const thumbnail = createThumbnailer(helper);
  t.after(async () => {
    await thumbnail.close();
    assert.equal(path.dirname(dir), path.resolve(os.tmpdir()));
    assert.match(path.basename(dir), /^syncdesk-thumbnail-[\w-]{6}$/);
    await fs.rm(dir, { recursive: true, maxRetries: 3 });
  });
  const fx = path.join(process.env.SystemRoot, 'Microsoft.NET', 'Framework64', 'v4.0.30319');
  const winmd = path.join(process.env.SystemRoot, 'System32', 'WinMetadata');
  execFileSync(path.join(fx, 'csc.exe'), [
    '/nologo', '/target:exe', '/platform:x64', '/optimize+', '/out:' + helper,
    '/r:' + path.join(fx, 'System.Runtime.dll'), '/r:' + path.join(fx, 'System.Runtime.WindowsRuntime.dll'),
    ...['Foundation', 'Data', 'Graphics', 'Media', 'Storage', 'UI']
      .map(name => '/r:' + path.join(winmd, 'Windows.' + name + '.winmd')),
    path.join(__dirname, 'Thumbnail.cs'),
  ], { windowsHide: true });

  const pdf = path.join(dir, "两页 ' & 文档.pdf");
  const gif = path.join(dir, '透明.GIF');
  const png = path.join(__dirname, 'icon.png');
  const bad = path.join(dir, 'bad.jpg');
  await fs.writeFile(pdf, samplePdf());
  await fs.writeFile(gif, Buffer.from('R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7', 'base64'));
  await fs.writeFile(bad, 'not an image');
  const [page, pixel, invalid, icon] = await Promise.all(
    [pdf, gif, bad, png].map(file => thumbnail(file, 120)));
  checkPng(page, 120, 60);
  checkPng(pixel, 1, 1);
  assert.equal(invalid, null);
  checkPng(icon, 120, 120);
  assert.equal(await thumbnail(png, -1), null);
  assert.equal(await thumbnail(pdf + '.docm', 160), null);
  checkPng(await thumbnail(png, 2000), 256, 256);

  await t.test('PDF reader keeps a multi-page file open and scales each page independently', async t => {
    const reader = createPdfReader(helper);
    t.after(() => reader.close());
    const session = '1'.repeat(64);
    const next = '2'.repeat(64);
    assert.deepEqual(await reader.open({ session, path: pdf }), { pages: 2 });
    const [portrait, landscape] = await Promise.all([
      reader.page({ session, page: 1, width: 3000 }),
      reader.page({ session, page: 0, width: 600 }),
    ]);
    assert.ok(portrait.height <= 4096 && portrait.width * portrait.height <= 8000000);
    // Fractional Windows scaling rounds destination DIPs to whole pixels.
    assert.ok(portrait.width > 1990 && Math.abs(portrait.width * 2 - portrait.height) <= 8);
    checkPng(portrait.bytes, portrait.width, portrait.height);
    assert.ok(landscape.width > 596 && landscape.width <= 600);
    assert.ok(landscape.height > 296 && landscape.height <= 300);
    checkPng(landscape.bytes, landscape.width, landscape.height);
    for (const [page, width] of [[2, 240], [-1, 240], [0, 239], [0, 3001], [0.1, 640]]) {
      await assert.rejects(reader.page({ session, page, width }), /页码或尺寸/);
    }
    assert.deepEqual(await reader.open({ session: next, path: pdf }), { pages: 2 });
    await reader.close({ session });
    await assert.rejects(reader.page({ session, page: 1, width: 240 }), /已关闭/);
    const small = await reader.page({ session: next, page: 0, width: 240 });
    assert.ok(small.width > 236 && small.width <= 240 && small.height <= 120);
    checkPng(small.bytes, small.width, small.height);
    await reader.close({ session: next });
    await reader.close({ session: next });
    await assert.rejects(reader.page({ session: next, page: 0, width: 500 }), /已关闭/);
  });

  await t.test('PDF reader rejects invalid files and cancels a pending open', async t => {
    const reader = createPdfReader(helper);
    t.after(() => reader.close());
    const session = 'a'.repeat(64);
    for (const file of ['https://example.org/a.pdf', '\\\\server\\a.pdf', pdf + '\n1\t300']) {
      await assert.rejects(reader.open({ session, path: file }), /路径或会话/);
    }
    await assert.rejects(reader.open({ session: '1', path: pdf }), /路径或会话/);
    await assert.rejects(reader.open({ session, path: bad }), /无法打开 PDF/);
    // tests/locked.pdf is a blank PDF generated with pypdf and a test password.
    await assert.rejects(reader.open({ session, path: path.join(__dirname, 'tests', 'locked.pdf') }), /已加密/);
    const opened = assert.rejects(reader.open({ session, path: pdf }), /已关闭|无法打开 PDF/);
    await reader.close({ session });
    await opened;
    assert.deepEqual(await reader.open({ session, path: pdf }), { pages: 2 });
  });

  await fs.unlink(pdf);
  assert.equal(await thumbnail(pdf, 128), null);

  await t.test('H.264 video, generated only for testing', async t => {
    const movie = path.join(dir, '单色测试.mp4');
    try {
      execFileSync('ffmpeg.exe', [
        '-loglevel', 'error', '-f', 'lavfi', '-i', 'color=c=red:size=320x200:rate=15:duration=2',
        '-c:v', 'libx264', '-pix_fmt', 'yuv420p', movie,
      ], { windowsHide: true, timeout: 15000 });
    } catch (error) {
      if (error.code === 'ENOENT') return t.skip('Optional ffmpeg test generator unavailable');
      throw error;
    }
    checkPng(await thumbnail(movie, 128), 128, 80);
    await fs.unlink(movie);
  });
});
