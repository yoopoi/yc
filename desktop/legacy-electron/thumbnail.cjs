'use strict';

const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');
const path = require('node:path');

function mediaType(file) {
  const ext = path.extname(file).toLowerCase();
  if (ext === '.pdf') return 'pdf';
  if (/^\.(png|apng|jpg|jpeg|jfif|webp|gif|avif|heic|heif|bmp|tiff?|ico)$/.test(ext)) return 'image';
  if (/^\.(mp4|m4v|mov|mkv|webm|avi|3gp|3gpp|wmv|mpeg|mpg|ts|m2ts)$/.test(ext)) return 'video';
  return null;
}

// Keep codecs warm while scrolling. Serialize requests inside each process
// so an abnormally slow file never consumes both slots or mixes replies.
class Decoder {
  pending = 0;
  tail = Promise.resolve();

  constructor(helper) { this.helper = helper; }

  stop(child) {
    if (!child || this.child !== child) return;
    clearTimeout(this.idle);
    this.child = null;
    this.lines = null;
    child.kill();
  }

  start() {
    const child = spawn(this.helper, [], {
      windowsHide: true, shell: false, stdio: ['pipe', 'pipe', 'ignore'],
    });
    this.child = child;
    this.count = 0;
    this.lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    for (const stream of [child, child.stdin, child.stdout]) {
      stream.on('error', () => this.stop(child));
    }
    child.once('close', () => this.stop(child));
    return child;
  }

  async read(request) {
    clearTimeout(this.idle);
    const child = this.child || this.start();
    const deadline = setTimeout(() => this.stop(child), 8000);
    try {
      child.stdin.write(request);
      const { value } = await this.lines.next();
      if (!value || !value.startsWith('iVBORw0KGgo') || value.length > 512 * 1024) return null;
      return value;
    } catch {
      this.stop(child);
      return null;
    } finally {
      clearTimeout(deadline);
      if (++this.count >= 32) this.stop(child);
      else if (child === this.child) this.idle = setTimeout(() => this.stop(child), 10000);
    }
  }

  enqueue(request) {
    this.pending++;
    this.tail = this.tail.then(() => this.read(request)).catch(() => null)
      .finally(() => { this.pending--; });
    return this.tail;
  }
}

module.exports = function createThumbnailer(helper) {
  const workers = [new Decoder(helper), new Decoder(helper)];
  function thumbnail(file, size) {
    const kind = mediaType(file);
    if (!kind || /[\r\n\t]/.test(file) || !Number.isInteger(size) || size < 1) return null;
    const worker = workers.reduce((a, b) => a.pending <= b.pending ? a : b);
    if (worker.pending >= 8) return null;
    return worker.enqueue(kind + '\t' + Math.min(size, 256) + '\t' + file + '\n');
  }
  thumbnail.close = () => Promise.all(workers.map(worker => {
    const child = worker.child;
    if (!child) return;
    return new Promise(resolve => {
      child.once('close', resolve);
      worker.stop(child);
    });
  }));
  return thumbnail;
};
