'use strict';

// Sandboxed and isolated from the Flutter world. No generic IPC channel,
// File objects or host paths are exposed to page JavaScript.
const { ipcRenderer, webUtils } = require('electron');

if (process.isMainFrame) {
  const publish = data => window.dispatchEvent(new CustomEvent('syncdesk-drop', {
    detail: JSON.stringify(data),
  }));
  // Arm only during a trusted left-button sequence. Keep Flutter in charge
  // of all in-window drops. Electron never receives a renderer-selected path.
  const outgoing = 'syncdesk:export';
  let pointer, items, outside = false, exporting = false;
  function resetSource() {
    pointer = items = null;
    outside = false;
  }
  function checkExit() {
    if (!items || !outside || exporting) return;
    exporting = true;
    ipcRenderer.send(outgoing, { kind: 'start', items });
    resetSource();
  }
  window.addEventListener('pointerdown', event => {
    if (event.isTrusted && event.pointerType === 'mouse' && event.buttons === 1) {
      resetSource();
      pointer = event.pointerId;
    }
  }, true);
  function track(event) {
    if (!event.isTrusted || pointer !== event.pointerId) return;
    if (!(event.buttons & 1)) return resetSource();
    outside = event.clientX < 0 || event.clientX >= innerWidth ||
      event.clientY < 0 || event.clientY >= innerHeight;
    checkExit();
  }
  window.addEventListener('pointermove', track, true);
  window.addEventListener('pointerleave', track, true);
  for (const name of ['pointerup', 'pointercancel']) {
    window.addEventListener(name, event => {
      if (event.isTrusted && pointer === event.pointerId) resetSource();
    }, true);
  }
  window.addEventListener('syncdesk-export', event => {
    if (pointer == null || typeof event.detail !== 'string' || event.detail.length > 2097152) return;
    let request;
    try { request = JSON.parse(event.detail); } catch { return; }
    if (request?.kind !== 'start') return resetSource();
    if (!Array.isArray(request.items) || !request.items.length || request.items.length > 512) return;
    items = request.items;
    ipcRenderer.send(outgoing, { kind: 'arm' });
    checkExit();
  });
  ipcRenderer.on(outgoing, (_event, data) => {
    if (data.kind === 'exportEnded') {
      exporting = false;
      return;
    }
    publish(data);
  });
  let last, pending, tick, leaveTimer, dropSerial = 0;

  function flush() {
    tick = null;
    if (pending && (!last || last.x !== pending.x || last.y !== pending.y ||
        last.count !== pending.count)) {
      last = pending;
      publish({ kind: 'over', ...last });
    }
    pending = null;
  }
  function reset() {
    clearTimeout(tick);
    clearTimeout(leaveTimer);
    last = pending = tick = leaveTimer = null;
  }
  function leave() {
    if (last) publish({ kind: 'leave', ...last });
    reset();
  }
  function capture(event) {
    const data = event.dataTransfer;
    if (!event.isTrusted || !data || !data.types.includes('Files')) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    if (exporting) {
      data.dropEffect = 'none';
      return;
    }
    clearTimeout(leaveTimer);
    data.dropEffect = 'copy';
    const x = event.clientX, y = event.clientY;
    if (event.type !== 'drop') {
      // Windows may cancel a native drag without a final dragleave event.
      // During a live drag Chromium keeps sending dragover, even at rest.
      leaveTimer = setTimeout(leave, 2200);
      pending = { x, y, count: Array.from(data.items).filter(i => i.kind === 'file').length };
      if (!last) flush();
      else tick ??= setTimeout(flush, 16);
      return;
    }
    // Read the protected data store while the trusted drop event is live.
    // Registration only mints a ticket; disk access happens on claim.
    reset();
    const count = data.files.length;
    const fail = error => publish({ kind: 'error', x, y, count, error });
    if (count > 512) return fail('一次最多拖入 512 项，请分批拖入');
    try {
      const paths = Array.from(data.files, file => webUtils.getPathForFile(file));
      if (!paths.length || paths.some(p => !p)) return fail('请选择本地文件或文件夹');
      // Pin the drop destination synchronously. The current conversation can
      // change while the main process is registering its one-use ticket.
      const serial = ++dropSerial;
      publish({ kind: 'prepare', serial, x, y, count });
      ipcRenderer.invoke('syncdesk:register-drop', paths).then(token => {
        if (!token) fail('仅支持本地文件或文件夹，请检查路径');
        else publish({ kind: 'drop', serial, x, y, count, token });
      }, () => fail('无法接收拖入的文件，请重试'));
    } catch {
      fail('无法读取拖入的文件，请重试');
    }
  }
  for (const name of ['dragenter', 'dragover', 'drop']) {
    window.addEventListener(name, capture, true);
  }
  window.addEventListener('dragleave', event => {
    if (!last || !event.isTrusted || event.relatedTarget) return;
    // Moving between descendants can briefly look like leaving the window.
    clearTimeout(leaveTimer);
    leaveTimer = setTimeout(leave, 60);
  }, true);
  window.addEventListener('dragend', leave, true);
  window.addEventListener('blur', leave);
}
