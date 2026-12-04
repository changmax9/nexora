// Drive the installed Windows release through WebView2 on the disposable CI runner.
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import http from 'node:http';
import net from 'node:net';
import { setTimeout as pause } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

const REGISTRY_QUERY_SCRIPT = [
  "$k = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\\Microsoft\\Windows\\CurrentVersion\\Internet Settings', $false)",
  'if ($null -eq $k) { throw "Cannot open Internet Settings key" }',
  'try {',
  "  [ordered]@{ ProxyEnable = $k.GetValue('ProxyEnable', $null); ProxyServer = $k.GetValue('ProxyServer', $null); ProxyOverride = $k.GetValue('ProxyOverride', $null); AutoConfigURL = $k.GetValue('AutoConfigURL', $null) } | ConvertTo-Json -Compress",
  '} finally { $k.Dispose() }',
].join('; ');

export function normalizeProxyState(state) {
  return {
    ProxyEnable: state.ProxyEnable == null ? 0 : Number(state.ProxyEnable),
    ProxyServer: state.ProxyServer ?? null,
    ProxyOverride: state.ProxyOverride ?? null,
    AutoConfigURL: state.AutoConfigURL ?? null,
  };
}

export function readWinInetProxyWindows() {
  const out = execFileSync('powershell.exe', ['-NoProfile', '-Command', REGISTRY_QUERY_SCRIPT], {
    encoding: 'utf8',
    timeout: 15000,
  }).trim();
  return normalizeProxyState(JSON.parse(out));
}

export function countMihomoProcessesWindows() {
  const out = execFileSync(
    'powershell.exe',
    ['-NoProfile', '-Command', '@(Get-Process -Name mihomo -ErrorAction SilentlyContinue).Count'],
    { encoding: 'utf8', timeout: 15000 },
  ).trim();
  return Number.parseInt(out, 10) || 0;
}

export function assertActiveWinInetProxy(state, expectedPort = null) {
  assert.equal(state.ProxyEnable, 1, `Expected ProxyEnable=1 while active, got ${JSON.stringify(state)}`);
  assert.equal(typeof state.ProxyServer, 'string', 'ProxyServer must be set while active');
  if (expectedPort != null) {
    assert.equal(
      state.ProxyServer,
      `127.0.0.1:${expectedPort}`,
      `Expected ProxyServer 127.0.0.1:${expectedPort}, got ${state.ProxyServer}`,
    );
  } else {
    assert.match(state.ProxyServer, /^127\.0\.0\.1:\d+$/, `Unexpected ProxyServer: ${state.ProxyServer}`);
  }
  assert.equal(typeof state.ProxyOverride, 'string', 'ProxyOverride must be populated while active');
  const bypassEntries = state.ProxyOverride.split(';').map(entry => entry.trim().toLowerCase());
  for (const required of ['localhost', '127.*', '<local>']) {
    assert.ok(bypassEntries.includes(required), `ProxyOverride missing ${required}: ${state.ProxyOverride}`);
  }
  assert.equal(state.AutoConfigURL, null, `AutoConfigURL must be cleared while managed: ${state.AutoConfigURL}`);
}

export function buildSmokeFixtureYaml() {
  return [
    'mixed-port: 17890',
    'mode: rule',
    'geo-auto-update: false',
    'geox-url:',
    '  mmdb: http://127.0.0.1:1/disabled-mmdb',
    '  geosite: http://127.0.0.1:1/disabled-geosite',
    '  geoip: http://127.0.0.1:1/disabled-geoip',
    '  asn: http://127.0.0.1:1/disabled-asn',
    'proxy-groups:',
    '  - name: Smoke Group',
    '    type: select',
    '    proxies: [DIRECT, REJECT]',
    'rules:',
    '  - GEOSITE,private,DIRECT',
    '  - GEOIP,PRIVATE,DIRECT',
    '  - GEOIP,CN,DIRECT',
    '  - MATCH,DIRECT',
  ].join('\n');
}

export function formatCdpException(exceptionDetails) {
  const exc = exceptionDetails?.exception;
  if (typeof exc?.description === 'string' && exc.description.length > 0) {
    return exc.description;
  }
  if (exc && 'value' in exc && exc.value != null) {
    return typeof exc.value === 'string' ? exc.value : JSON.stringify(exc.value);
  }
  return exceptionDetails?.text || 'WebView evaluation failed';
}

async function connectCdp(cdpOrigin, maxAttempts = 90) {
  let tab;
  for (let attempt = 0; attempt < maxAttempts && !tab; attempt++) {
    try {
      const pages = await (await fetch(`${cdpOrigin}/json/list`)).json();
      tab = pages.find(page => page.type === 'page' && /tauri\.localhost/.test(page.url));
    } catch {
      // WebView2 has not opened its debugging socket yet.
    }
    if (!tab) await pause(1000);
  }
  assert.ok(tab, 'The installed app must open its WebView2 window');

  const socket = new WebSocket(tab.webSocketDebuggerUrl);
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Timed out connecting to WebView2 CDP socket')), 15000);
    socket.addEventListener('open', () => { clearTimeout(timer); resolve(); }, { once: true });
    socket.addEventListener('error', err => { clearTimeout(timer); reject(err); }, { once: true });
  });

  let seq = 0;
  const pending = new Map();
  const rejectAll = reason => {
    for (const entry of pending.values()) {
      entry.reject(reason);
    }
    pending.clear();
  };

  socket.addEventListener('message', event => {
    const message = JSON.parse(String(event.data));
    const entry = pending.get(message.id);
    if (entry) {
      pending.delete(message.id);
      message.error ? entry.reject(new Error(message.error.message)) : entry.resolve(message.result);
    }
  });
  socket.addEventListener('close', () => rejectAll(new Error('WebView2 CDP socket closed unexpectedly')));
  socket.addEventListener('error', () => rejectAll(new Error('WebView2 CDP socket errored')));

  async function evaluate(expression) {
    const id = ++seq;
    const response = new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      socket.send(JSON.stringify({
        id,
        method: 'Runtime.evaluate',
        params: { expression, awaitPromise: true, returnByValue: true },
      }));
    });
    const timeout = setTimeout(() => {
      const entry = pending.get(id);
      if (entry) {
        pending.delete(id);
        entry.reject(new Error('WebView command timed out'));
      }
    }, 65000);
    try {
      const result = await response;
      if (result.exceptionDetails) {
        throw new Error(formatCdpException(result.exceptionDetails));
      }
      return result.result?.value;
    } finally {
      clearTimeout(timeout);
    }
  }

  return { socket, evaluate };
}

async function waitForProcessCount(readCount, predicate, label, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  let count = readCount();
  while (!predicate(count) && Date.now() < deadline) {
    await pause(250);
    count = readCount();
  }
  assert.ok(predicate(count), `${label} (observed count: ${count})`);
}

export async function runSmoke({
  cdpOrigin = 'http://127.0.0.1:19222',
  readWinInetProxy = readWinInetProxyWindows,
  countMihomoProcesses = countMihomoProcessesWindows,
  beforeProxyJson = process.env.NEXORA_SMOKE_PROXY_BEFORE ?? null,
  maxConnectAttempts = 90,
} = {}) {
  const { socket, evaluate } = await connectCdp(cdpOrigin, maxConnectAttempts);
  const invoke = (action, payload = {}) => {
    const args = JSON.stringify({ action, payload });
    return evaluate("window.__TAURI_INTERNALS__.invoke('command'," + args + ')');
  };

  const site = http.createServer((_, res) => {
    res.writeHead(204);
    res.end();
  });
  await new Promise(resolve => site.listen(0, '127.0.0.1', resolve));

  // Local TCP server that accepts and holds connections open to exercise diagnostics cancellation.
  const hangingSockets = new Set();
  const stallServer = net.createServer(conn => {
    hangingSockets.add(conn);
    conn.on('close', () => hangingSockets.delete(conn));
  });
  await new Promise(resolve => stallServer.listen(0, '127.0.0.1', resolve));

  let importedProfileId = null;
  let quitRequested = false;

  try {
    let rendered = false;
    for (let attempt = 0; attempt < 30 && !rendered; attempt++) {
      rendered = await evaluate(
        "typeof window.__TAURI_INTERNALS__?.invoke === 'function' && " +
        "document.querySelectorAll('button').length >= 2 && " +
        'document.body.innerText.trim().length > 10',
      );
      if (!rendered) await pause(500);
    }
    assert.ok(rendered, 'React dashboard must render interactive controls with Tauri IPC ready');

    const beforeProxy = beforeProxyJson
      ? normalizeProxyState(JSON.parse(beforeProxyJson))
      : normalizeProxyState(readWinInetProxy());
    await invoke('importProfile', { name: 'CI local fixture', yaml: buildSmokeFixtureYaml() });
    const profile = (await invoke('status')).profiles.find(item => item.name === 'CI local fixture');
    assert.ok(profile, 'Imported profile must be visible');
    importedProfileId = profile.id;

    await invoke('selectProfile', { id: profile.id });
    await invoke('start');
    const startedStatus = await invoke('status');
    assert.equal(startedStatus.running, true);
    await waitForProcessCount(countMihomoProcesses, n => n >= 1, 'Mihomo must be running after start');

    const proxies = await invoke('proxies');
    assert.ok(proxies.proxies['Smoke Group'], 'Smoke Group proxy group must be exposed');
    await invoke('selectNode', { group: 'Smoke Group', name: 'DIRECT' });
    await invoke('setMode', { mode: 'direct' });
    assert.equal((await invoke('status')).mode.toLowerCase(), 'direct');

    const compareResult = await invoke('compare', { url: `http://127.0.0.1:${site.address().port}` });
    assert.equal(compareResult.direct.status, 204);
    assert.equal(compareResult.nexora.status, 204);

    // Exercise active diagnostics cancellation against a hanging loopback socket.
    const cancelStart = Date.now();
    const pendingCompare = invoke('compare', { url: `http://127.0.0.1:${stallServer.address().port}` });
    pendingCompare.catch(() => {});
    await pause(120);
    await invoke('cancelCompare');
    await assert.rejects(pendingCompare, /cancelled/i, 'In-flight compare must abort on cancelCompare');
    assert.ok(Date.now() - cancelStart < 4000, 'Diagnostics cancellation must complete promptly');

    await invoke('connections');

    // Enable system proxy and verify actual Windows WinINet registry state WHILE ACTIVE.
    await invoke('setProxy', { enabled: true });
    const proxyStatus = await invoke('status');
    assert.equal(proxyStatus.systemProxy, true);
    const activePort = proxyStatus.proxyPort ?? proxyStatus.mixedPort ?? null;
    assertActiveWinInetProxy(readWinInetProxy(), activePort);

    // Stop engine and verify WinINet restoration + Mihomo exit immediately.
    await invoke('stop');
    const stoppedStatus = await invoke('status');
    assert.equal(stoppedStatus.running, false);
    assert.equal(stoppedStatus.systemProxy, false);
    assert.deepEqual(
      normalizeProxyState(readWinInetProxy()),
      beforeProxy,
      'WinINet must be restored to original state after stop',
    );
    await waitForProcessCount(countMihomoProcesses, n => n === 0, 'Mihomo must exit after stop');

    await invoke('removeProfile', { id: profile.id });
    importedProfileId = null;

    // Exercise clean tray-quit shutdown path; app.exit(0) may close the CDP socket before reply.
    quitRequested = true;
    try {
      await invoke('quit');
    } catch (err) {
      if (!/socket closed/i.test(err?.message ?? '')) {
        throw err;
      }
    }
    console.log(
      'Installed UI, profiles, isolated Mihomo, node/mode selection, diagnostics compare+cancel, active WinINet verification, restoration, and clean quit passed.',
    );
  } finally {
    try {
      if (!quitRequested) {
        try { await invoke('stop'); } catch { /* ignore cleanup error on broken socket */ }
        if (importedProfileId) {
          try { await invoke('removeProfile', { id: importedProfileId }); } catch { /* ignore */ }
        }
      }
    } finally {
      socket.close();
      for (const conn of hangingSockets) {
        conn.destroy();
      }
      stallServer.close();
      site.closeAllConnections();
      site.close();
    }
  }
}

const isDirectEntry = process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href;
if (isDirectEntry) {
  if (process.platform !== 'win32' || process.env.GITHUB_ACTIONS !== 'true') {
    throw new Error('Run smoke.mjs on a disposable GitHub Windows runner via smoke.ps1.');
  }
  await runSmoke();
}
