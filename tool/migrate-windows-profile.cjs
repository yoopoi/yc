'use strict';

// Run once, while both clients are closed, using the legacy SDK on Windows:
// desktop\legacy-electron\node_modules\electron\dist\electron.exe tool\migrate-windows-profile.cjs --migrate-syncdesk
// The Flutter app does not load this script or require the old runtime.
const { app, safeStorage } = require('electron');
const { spawn } = require('node:child_process');
const fs = require('node:fs');
const fsp = fs.promises;
const { randomUUID } = require('node:crypto');
const path = require('node:path');

// No profile content travels via arguments, logs, environment or plain files.
// PowerShell's built-in .NET wrapper protects bytes for this Windows account.
const protect = String.raw`
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security
$buffer = [IO.MemoryStream]::new()
[Console]::OpenStandardInput().CopyTo($buffer)
$plain = $buffer.ToArray()
$scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
$cipher = [Security.Cryptography.ProtectedData]::Protect($plain, $null, $scope)
$check = [Security.Cryptography.ProtectedData]::Unprotect($cipher, $null, $scope)
if (![Linq.Enumerable]::SequenceEqual($plain, $check)) { throw 'DPAPI verification failed' }
[Console]::OpenStandardOutput().Write($cipher, 0, $cipher.Length)
`;

function protectForCurrentUser(text) {
  return new Promise((resolve, reject) => {
    const cmd = path.join(process.env.SystemRoot, 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    const child = spawn(cmd, ['-NonInteractive', '-NoProfile', '-NoLogo', '-Command', protect], {
      windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'],
    });
    const chunks = [];
    child.stdout.on('data', chunk => chunks.push(chunk));
    child.on('error', reject);
    child.stdin.on('error', reject);
    child.on('close', code => {
      if (code !== 0 || !chunks.length) return reject(new Error('DPAPI failed'));
      resolve(Buffer.concat(chunks));
    });
    child.stdin.end(text, 'utf8');
  });
}

let stage = 'opening profile';
async function migrate(profile, old, target) {
  if (!(await fsp.lstat(old)).isFile()) throw new Error();
  stage = 'starting safeStorage';
  if (!await safeStorage.isAsyncEncryptionAvailable()) throw new Error();
  stage = 'reading settings';
  const original = await fsp.readFile(old);
  stage = 'loading with safeStorage';
  const { result } = await safeStorage.decryptStringAsync(original);
  stage = 'verifying settings';
  const parsed = JSON.parse(result);
  if (typeof parsed?.cert !== 'string' || typeof parsed?.key !== 'string' ||
      !parsed.cert || !parsed.key || typeof parsed.trusted !== 'object' || !parsed.trusted) {
    throw new Error('Unexpected profile');
  }
  stage = 'protecting with DPAPI';
  const bytes = await protectForCurrentUser(result);
  stage = 'publishing new profile';
  const temp = path.join(profile, 'settings.dpapi.' + randomUUID() + '.part');
  await fsp.writeFile(temp, bytes, { flag: 'wx', flush: true });
  try {
    if (!(await fsp.readFile(old)).equals(original)) throw new Error('Source changed');
    // Publish without overwriting any settings from a newer client.
    await fsp.link(temp, target);
  } finally {
    await fsp.unlink(temp);
  }
}

function run() {
  if (process.platform !== 'win32' || !process.argv.includes('--migrate-syncdesk')) {
    return app.exit(2);
  }
  const profile = path.join(process.env.APPDATA, 'SyncDesk');
  const old = path.join(profile, 'settings.enc');
  const target = path.join(profile, 'settings.dpapi');
  if (!fs.existsSync(old) || fs.existsSync(target)) return app.exit(0);
  app.setPath('userData', profile);
  app.disableHardwareAcceleration();
  if (!app.requestSingleInstanceLock()) return app.exit(3);
  app.whenReady()
    .then(() => migrate(profile, old, target))
    .then(() => app.exit(0))
    .catch(() => {
      console.error('SyncDesk migration failed while ' + stage + '. The original was preserved.');
      app.exit(1);
    });
}

run();
