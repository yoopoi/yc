'use strict';

const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');

// One process per drawing. The first line is the engine-validated local
// file. After that, only bounded tile coordinates can cross this channel.
function launch(helper, session) {
  const child = spawn(helper, [], { windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'] });
  const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
  const done = new Promise(resolve => child.once('close', resolve));
  let stopped = false, tail = Promise.resolve();
  function stop() {
    if (!stopped) {
      stopped = true;
      child.kill();
    }
    return done;
  }
  for (const source of [child, child.stdin, child.stdout]) source.on('error', stop);
  function request(value, timeout) {
    const result = tail.then(async () => {
      if (stopped) throw new Error('图纸已关闭');
      const timer = setTimeout(stop, timeout);
      try {
        child.stdin.write(value + '\n');
        const line = await lines.next();
        if (!line.done && !stopped) return line.value;
      } finally {
        clearTimeout(timer);
      }
      const code = await stop();
      if (code === 2) throw new Error('暂不支持此版本的 CAD 图纸');
      if (code === 3) throw new Error('内存不足，无法预览此图纸');
      throw new Error('无法读取图纸，请检查文件是否完整且包含模型空间内容');
    });
    tail = result.catch(() => {});
    return result;
  }
  return { session, stop, request };
}

module.exports = function createCadReader(helper) {
  let active;
  async function close(session) {
    if (!active || (session !== undefined && active.session !== session)) return;
    const previous = active;
    active = null;
    await previous.stop();
  }
  return {
    async open({ session, path }) {
      if (typeof session !== 'string' || !/^[a-f0-9]{64}$/.test(session) ||
          typeof path !== 'string' || !/^[a-z]:[\\/][^\x00-\x1f:]+\.d(wg|xf)$/i.test(path)) {
        throw new Error('图纸路径或会话无效');
      }
      const previous = close();
      const worker = active = launch(helper, session);
      try {
        await previous;
        const info = JSON.parse(await worker.request(path, 120000));
        if (active !== worker) throw new Error('图纸已关闭');
        if (![info.widthRatio, info.heightRatio, info.centerX, info.centerY]
          .every(value => Number.isFinite(value) && value >= 0 && value <= 1)) {
          throw new Error('图纸范围无效');
        }
        worker.ready = true;
        return info;
      } catch (error) {
        if (active === worker) await close();
        throw error;
      }
    },
    async tile({ session, level, x, y }) {
      if (!active?.ready || session !== active.session) throw new Error('请重新打开图纸');
      if (![level, x, y].every(Number.isInteger) || level < 0 || level > 23 ||
          x < 0 || y < 0 || x >= 2 ** level || y >= 2 ** level) throw new Error('图纸分块坐标无效');
      const bytes = await active.request(x + ' ' + y + ' ' + level, 30000);
      if (!bytes) return {};
      if (bytes.length > 512 * 1024 || !bytes.startsWith('iVBORw0KGgo')) throw new Error('图纸分块损坏');
      return { bytes };
    },
    close,
  };
};
