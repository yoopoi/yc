'use strict';

const { execFile } = require('node:child_process');
const maxMessage = 18 * 1024 * 1024;

// Only the local main process can launch the STA helper. File bytes and text
// travel over stdin/stdout, never in a command line, profile or error log.
module.exports = function createClipboard(helper) {
  let busy = false;
  async function invoke(args, payload) {
    if (busy) throw new Error('剪贴板正在使用，请稍后重试');
    busy = true;
    try {
      const data = payload ? JSON.stringify(payload) : '';
      if (Buffer.byteLength(data) > maxMessage) throw new Error('剪贴板内容过大，请直接发送文件');
      const result = await new Promise((resolve, reject) => {
        const child = execFile(helper, args, {
          encoding: 'utf8', windowsHide: true, shell: false, timeout: 20000, maxBuffer: maxMessage,
        }, (error, stdout) => {
          if (!error) {
            try { return resolve(JSON.parse(stdout)); } catch { /* invalid reply */ }
          }
          reject(new Error('无法访问 Windows 剪贴板，请重试'));
        });
        // Exiting before the last write can yield EPIPE. The callback above
        // reports the actual helper result regardless of stream ordering.
        child.stdin?.on('error', () => {});
        child.stdin?.end(data);
      });
      if (result?.error) throw new Error(result.error);
      return result;
    } finally {
      busy = false;
    }
  }
  return {
    cleanup: profile => invoke(['cleanup', profile]),
    read: () => invoke(['read']),
    write: async (payload, profile) => {
      let item;
      switch (payload?.kind) {
        case 'text': item = { kind: 'text', text: payload.text }; break;
        case 'image': item = { kind: 'image', data: payload.data }; break;
        case 'files':
          if (!Array.isArray(payload.files) || !payload.files.length || payload.files.length > 16) {
            throw new Error('剪贴板一次支持 1 至 16 个文件');
          }
          item = { kind: 'files', files: payload.files.map(f => ({ name: f?.name, data: f?.data })) };
          break;
        default: throw new Error('无法识别该剪贴板内容');
      }
      await invoke(['write', profile], item);
      return null;
    },
  };
};
