'use strict';
const { app, BrowserWindow, dialog, session } = require('electron');
const { spawn } = require('node:child_process');
const { createInterface } = require('node:readline');
const path = require('node:path');
const native = require('./native.cjs');

let win, engine, exiting = false;
if (!app.requestSingleInstanceLock()) app.quit();
app.on('second-instance', () => { win?.restore(); win?.focus(); });
app.on('before-quit', () => { exiting = true; engine?.stdin.end(); });
app.on('window-all-closed', () => app.quit());
app.whenReady().then(() => {
  session.defaultSession.setPermissionRequestHandler((_s,_p,cb) => cb(false));
  engine = spawn(path.join(__dirname, 'bin', 'engine.exe'), [path.join(__dirname, 'www')],
    { windowsHide:true, stdio:['pipe','pipe','pipe'] });
  function fail() {
    if(exiting)return;
    exiting=true;
    dialog.showErrorBox('SyncDesk', '同步服务已退出。请检查安装目录与本机加密存储。');
    app.quit();
  }
  engine.on('error', fail);
  engine.on('exit', fail);
  engine.stderr.on('data', data=>console.error(data.toString()));
  engine.stdin.on('error',()=>{});
  createInterface({input:engine.stdout}).on('line', async line=>{
    const {url,seq,op,args}=JSON.parse(line);
    if(url && !win) {
      if(!/^http:\/\/127\.0\.0\.1:\d+\/#[a-f0-9]{64}$/.test(url)) return fail();
      win = new BrowserWindow({
        width:1190,height:802,minWidth:790,minHeight:575,show:false,
        ...native.windowAppearance(),title:'SyncDesk',autoHideMenuBar:true,
        icon:path.join(__dirname,'icon.png'),titleBarStyle:'hidden',
        webPreferences:{nodeIntegration:false,contextIsolation:true,sandbox:true,webSecurity:true,
          preload:path.join(__dirname, 'preload.cjs')}
      });
      native.watchAppearance(win);
      native.watchDrops(win, url);
      native.watchExports(win, url);
      win.setMenu(null);
      win.webContents.setWindowOpenHandler(()=>({action:'deny'}));
      win.webContents.on('will-navigate', ev=>ev.preventDefault());
      win.once('ready-to-show',()=>win.show());
      await win.loadURL(url);
      return;
    }
    const reply = {seq};
    try{reply.value=await native(op,args);}
    catch(e){reply.error=e.message || '本机操作失败';}
    if(!exiting) engine.stdin.write(JSON.stringify(reply)+'\n');
  });
});
