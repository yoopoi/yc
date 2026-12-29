'use strict';

const { spawn } = require('node:child_process');

// This helper owns a single WinRT PDF and only accepts local file paths on
// stdin. Never launch the PDF or an external document handler.
function start(helper, session) {
  const child = spawn(helper, ['--pdf'], { windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'] });
  const done = new Promise(resolve => child.once('close', resolve));
  const chunks = child.stdout[Symbol.asyncIterator]();
  let buffered = Buffer.alloc(0), tail = Promise.resolve(), stopped = false;

  function stop() {
    if (!stopped) {
      stopped = true;
      child.kill();
    }
    return done;
  }
  for (const emitter of [child, child.stdin, child.stdout]) emitter.on('error', stop);

  // Pipe reads have arbitrary boundaries. Only allocate the advertised PNG
  // after checking its size. Convert to base64 once at the Dart JSON boundary.
  async function read(size) {
    const data = Buffer.allocUnsafe(size);
    let offset = 0;
    while (offset < size) {
      if (!buffered.length) {
        const part = await chunks.next();
        if (part.done) throw new Error();
        buffered = part.value;
      }
      const copied = buffered.copy(data, offset, 0, size - offset);
      offset += copied;
      buffered = buffered.subarray(copied);
    }
    return data;
  }

  function request(line, receive, failure) {
    const result = tail.then(async () => {
      if (stopped) throw new Error('PDF 已关闭，请重新打开');
      const timer = setTimeout(stop, 20000);
      try {
        child.stdin.write(line + '\n');
        return await receive();
      } catch {
        const code = await stop();
        if (code === 2) throw new Error('PDF 已加密，请先解除密码保护');
        throw new Error(failure);
      } finally {
        clearTimeout(timer);
      }
    });
    tail = result.catch(() => {});
    return result;
  }

  return {
    session, stop,
    open(file) {
      return request(file, async () => {
        const pages = (await read(4)).readUInt32LE();
        if (!pages) throw new Error();
        return { pages };
      }, '无法打开 PDF，请检查文件是否完整或受到保护');
    },
    page(index, target) {
      return request(index + '\t' + target, async () => {
        const length = (await read(4)).readUInt32LE();
        if (length < 24 || length > 32 * 1024 * 1024) throw new Error();
        const data = await read(length);
        const width = data.readUInt32BE(16), height = data.readUInt32BE(20);
        if (data.readUInt32BE(0) !== 0x89504e47 || !width || !height ||
            width > target || height > 4096 || width * height > 8000000) throw new Error();
        return { bytes: data.toString('base64'), width, height };
      }, 'PDF 页面渲染失败，请重新打开文件');
    },
  };
}

module.exports = function createPdfReader(helper) {
  let active;
  async function close({ session } = {}) {
    if (!active || (session !== undefined && active.session !== session)) return;
    const previous = active;
    active = null;
    await previous.stop();
  }
  return {
    async open({ session, path }) {
      if (typeof session !== 'string' || !/^[a-f0-9]{64}$/.test(session) ||
          typeof path !== 'string' || !/^[a-z]:[\\/]/i.test(path) || /[\x00-\x1f:]/.test(path.slice(2))) {
        throw new Error('PDF 文件路径或会话无效');
      }
      // Revoke the old session synchronously so a late close cannot cancel
      // a newly opened file. The caller may also close during the initial load.
      const previous = close();
      const worker = active = start(helper, session);
      try {
        await previous;
        const info = await worker.open(path);
        if (active !== worker) throw new Error('PDF 已关闭');
        worker.pages = info.pages;
        return info;
      } catch (error) {
        if (active === worker) await close();
        throw error;
      }
    },
    async page({ session, page, width }) {
      if (!active || session !== active.session) throw new Error('PDF 已关闭，请重新打开');
      if (!Number.isInteger(page) || page < 0 || !active.pages || page >= active.pages ||
          !Number.isInteger(width) || width < 240 || width > 3000) throw new Error('PDF 页码或尺寸无效');
      return active.page(page, width);
    },
    close,
  };
};
