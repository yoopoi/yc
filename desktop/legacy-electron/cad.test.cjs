'use strict';

// Build with tool/build-windows-cad.ps1. To include the reference model
// fixtures, set SYNC_DESK_CAD_FIXTURES to YiMap's artifacts/cad-fixtures.
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const os = require('node:os');
const { inflateSync } = require('node:zlib');
const createReader = require('./cad.cjs');
const helper = process.env.SYNC_DESK_CAD_HELPER || path.join(__dirname, 'bin', 'cad', 'SyncDesk.Cad.exe');
const fixtures = process.env.SYNC_DESK_CAD_FIXTURES;
const windows = process.platform === 'win32';
const session = '1'.repeat(64), second = 'b'.repeat(64);
const page = { session, x: 0, y: 0, level: 0 };

function checkPng({ bytes }) {
  const image = Buffer.from(bytes, 'base64');
  assert.equal(image.subarray(0, 8).toString('hex'), '89504e470d0a1a0a');
  assert.equal(image.readUInt32BE(16), 256);
  assert.equal(image.readUInt32BE(20), 256);
}

test('CAD rejects invalid requests and releases a reader even during a pending open', async t => {
  const reader = createReader(helper);
  t.after(() => reader.close());
  for (const bad of ['https://example.org/test.dxf', '\\\\host\\test.dwg', 'C:\\test.dwg:ads.dxf',
    'file.dwg', 'D:\\test.dxf\n1 2 3', 'C:\\unknown.bin']) {
    await assert.rejects(reader.open({ session, path: bad }), /路径或会话/);
  }
  await assert.rejects(reader.open({ session: 'abc', path: 'C:\\test.dxf' }), /路径或会话/);
  if (windows) {
    const opening = assert.rejects(reader.open({ session, path: 'D:\\test.dwg' }), /图纸/);
    await reader.close(session);
    await opening;
  }
  await assert.rejects(reader.tile(page), /重新打开/);
});

test('Windows CAD reader renders a model-space DXF without modifying it', { skip: !windows }, async t => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'syncdesk-cad-'));
  const reader = createReader(helper);
  const file = path.join(dir, '中文 & geometry.DXF');
  t.after(async () => {
    await reader.close();
    await fs.unlink(file);
    await fs.rmdir(dir);
  });
  const source = ['0', 'SECTION', '2', 'HEADER', '9', '$ACADVER', '1', 'AC1018', '0', 'ENDSEC',
    '0', 'SECTION', '2', 'ENTITIES', '0', 'LINE', '5', '10', '100', 'AcDbEntity', '8', '0',
    '100', 'AcDbLine', '10', '0', '20', '0', '30', '0', '11', '20', '21', '10', '31', '0',
    '0', 'ENDSEC', '0', 'EOF', ''].join('\r\n');
  await fs.writeFile(file, source);
  const info = await reader.open({ session, path: file });
  assert.ok(Math.abs(info.widthRatio / info.heightRatio - 2) < 1e-6);
  const [initial, atZoom, repeated] = await Promise.all([
    reader.tile(page), reader.tile({ ...page, x: 1, level: 1 }), reader.tile(page),
  ]);
  checkPng(initial);
  checkPng(atZoom);
  assert.deepEqual(repeated, initial);
  assert.notDeepEqual(initial, atZoom);
  for (const coordinates of [{ x: -1 }, { level: 24 }, { y: 1 }, { x: 0.5 }]) {
    await assert.rejects(reader.tile({ ...page, ...coordinates }), /坐标/);
  }
  await reader.open({ session: second, path: file });
  await reader.close(session);
  await assert.rejects(reader.tile(page), /重新打开/);
  checkPng(await reader.tile({ ...page, session: second }));
  await reader.close(second);
  await reader.close(second);
  assert.equal(await fs.readFile(file, 'utf8'), source);
  // The upstream recursive reader exhausted its stack on long runs of 999
  // group codes. The same DXF with 52,200 comments must render identically.
  const comments = ('999\r\n' + 'c'.repeat(190) + '\r\n').repeat(52200);
  await fs.writeFile(file, source.replace('0\r\nLINE\r\n', comments + '0\r\nLINE\r\n'));
  assert.deepEqual(await reader.open({ session, path: file }), info);
  assert.deepEqual(await reader.tile(page), initial);
  await reader.close(session);
  await fs.writeFile(file, 'not a drawing');
  await assert.rejects(reader.open({ session, path: file }), /图纸/);
});

test('YiMap DWG and DXF demo drawings produce matching fit and pixels', {
  skip: !windows || !fixtures,
}, async t => {
  const reader = createReader(helper);
  t.after(() => reader.close());
  const results = [];
  for (const extension of ['dwg', 'dxf']) {
    const file = path.resolve(fixtures, 'YiMap-georeferenced-DEMO-EPSG4549.' + extension);
    const info = await reader.open({ session, path: file });
    const tiles = await Promise.all([reader.tile(page), reader.tile({ session, level: 2, x: 1, y: 2 })]);
    tiles.forEach(checkPng);
    assert.ok(tiles[0].bytes.length > 1500);
    results.push({ info, tiles });
    await reader.close(session);
  }
  for (const key of ['widthRatio', 'heightRatio', 'centerX', 'centerY']) {
    assert.ok(Math.abs(results[0].info[key] - results[1].info[key]) < 1e-6);
  }
  assert.deepEqual(results[0].tiles, results[1].tiles);
});

test('CAD PNG contains Chinese TEXT and both lines of MTEXT, not only anchors', { skip: !windows }, async t => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'syncdesk-labels-'));
  const reader = createReader(helper);
  const file = path.join(dir, '文字标注.dxf');
  t.after(async () => {
    await reader.close();
    await fs.unlink(file);
    await fs.rmdir(dir);
  });
  async function label(text) {
    const source = ['0', 'SECTION', '2', 'HEADER', '9', '$ACADVER', '1', 'AC1021', '0', 'ENDSEC',
      '0', 'SECTION', '2', 'ENTITIES',
      '0', 'TEXT', '5', '20', '8', '0', '10', '10', '20', '70', '40', '6', '1', text,
      '0', 'MTEXT', '5', '21', '8', '0', '10', '10', '20', '60', '40', '6', '41', '70',
      '71', '1', '1', '施工图纸\\P建筑注记', '0', 'ENDSEC', '0', 'EOF', ''].join('\r\n');
    await fs.writeFile(file, source);
    await reader.open({ session, path: file });
    const tile = await reader.tile(page);
    await reader.close(session);
    checkPng(tile);
    const image = Buffer.from(tile.bytes, 'base64'), chunks = [];
    for (let i = 8; i < image.length; ) {
      const length = image.readUInt32BE(i);
      if (image.toString('ascii', i + 4, i + 8) === 'IDAT') {
        chunks.push(image.subarray(i + 8, i + 8 + length));
      }
      i += 12 + length;
    }
    // The renderer encodes vector tiles as unfiltered 8-bit RGBA.
    const pixels = inflateSync(Buffer.concat(chunks));
    const stride = 256 * 4 + 1;
    assert.equal(pixels.length, stride * 256);
    for (const [first, last] of [[36, 90], [113, 148], [159, 195]]) {
      let ink = 0;
      for (let y = first; y < last; ++y) {
        assert.equal(pixels[y * stride], 0);
        for (let x = 0; x < 256; ++x) if (pixels[y * stride + 4 * x + 4]) ++ink;
      }
      assert.ok(ink > 100, 'missing glyphs at rows ' + first + '–' + last);
    }
    return pixels.subarray(0, stride * 100);
  }
  // Equal-width Chinese strings should not both produce missing-glyph boxes.
  const first = await label('测量 中国 123');
  const secondLabel = await label('桩号 道路 123');
  assert.ok(!first.equals(secondLabel));
});
