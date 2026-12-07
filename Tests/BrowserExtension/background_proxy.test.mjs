import test from 'node:test';
import assert from 'node:assert/strict';
import { createNativeBroker, initBackground, sha256Hex } from '../../BrowserExtension/background.mjs';

function createEventTarget() {
  const listeners = new Set();
  return {
    addListener(fn) {
      listeners.add(fn);
    },
    removeListener(fn) {
      listeners.delete(fn);
    },
    emit(...args) {
      for (const fn of [...listeners]) {
        fn(...args);
      }
    },
  };
}

function mockBrokerEnv({ hasTabsPermission = false } = {}) {
  const nativePorts = [];
  const popupPorts = [];
  const badges = [];
  let lastBadge = { text: '', color: null, textColor: null };

  const sessionData = {};
  const localData = {};

  const session = {
    async get(keys) {
      if (typeof keys === 'string') {
        return keys in sessionData ? { [keys]: sessionData[keys] } : {};
      }
      if (Array.isArray(keys)) {
        const result = {};
        for (const key of keys) {
          if (key in sessionData) result[key] = sessionData[key];
        }
        return result;
      }
      return { ...sessionData };
    },
    async set(items) {
      Object.assign(sessionData, items);
      Object.assign(session, items);
    },
    async remove(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const key of list) {
        delete sessionData[key];
        delete session[key];
      }
    },
  };

  const local = {
    async get(keys) {
      if (typeof keys === 'string') {
        return keys in localData ? { [keys]: localData[keys] } : {};
      }
      if (Array.isArray(keys)) {
        const result = {};
        for (const key of keys) {
          if (key in localData) result[key] = localData[key];
        }
        return result;
      }
      return { ...localData };
    },
    async set(items) {
      Object.assign(localData, items);
    },
    async remove(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const key of list) {
        delete localData[key];
      }
    },
  };

  const storage = { session, local };

  const action = {
    async setBadgeText({ text, tabId } = {}) {
      lastBadge = { ...lastBadge, text, tabId };
      badges.push({ ...lastBadge });
    },
    async setBadgeBackgroundColor({ color, tabId } = {}) {
      lastBadge = { ...lastBadge, color, tabId };
    },
    async setBadgeTextColor({ color, tabId } = {}) {
      lastBadge = { ...lastBadge, textColor: color, tabId };
    },
  };

  const onConnect = createEventTarget();
  const onMessage = createEventTarget();

  const runtime = {
    lastError: null,
    onConnect,
    onMessage,
    connectNative(hostName) {
      const onPortMessage = createEventTarget();
      const onDisconnect = createEventTarget();
      const sent = [];
      const port = {
        hostName,
        sent,
        disconnected: false,
        onMessage: onPortMessage,
        onDisconnect,
        postMessage(message) {
          if (port.disconnected) throw new Error('Port already disconnected');
          sent.push(message);
        },
        disconnect() {
          if (port.disconnected) return;
          port.disconnected = true;
        },
        emitMessage(message) {
          onPortMessage.emit(message);
        },
        emitDisconnect(errorMessage = null) {
          if (port.disconnected) return;
          port.disconnected = true;
          runtime.lastError = errorMessage ? { message: errorMessage } : null;
          onDisconnect.emit(port);
          runtime.lastError = null;
        },
      };
      nativePorts.push(port);
      return port;
    },
  };

  function connectPopup(name = 'gaze-popup') {
    const onPopupMessage = createEventTarget();
    const onDisconnect = createEventTarget();
    const port = {
      name,
      disconnected: false,
      onMessage: onPopupMessage,
      onDisconnect,
      sent: [],
      postMessage(message) {
        port.sent.push(message);
      },
      disconnect() {
        if (port.disconnected) return;
        port.disconnected = true;
        onDisconnect.emit(port);
      },
      emitMessage(message) {
        onPopupMessage.emit(message);
      },
    };
    popupPorts.push(port);
    onConnect.emit(port);
    return port;
  }

  const permissions = {
    async contains() {
      return hasTabsPermission;
    },
  };

  const broker = createNativeBroker(runtime, storage, action, { permissions });

  return { broker, nativePorts, popupPorts, storage, badges, runtime, connectPopup };
}

test('closing popup disconnects secret-releasing fill/totp ports immediately', async () => {
  const { broker, nativePorts, connectPopup } = mockBrokerEnv();
  const popup = connectPopup();
  const pending = broker.send(
    { command: 'fill', origin: 'https://login.example.com', accountID: 'a1' },
    { popupPort: popup },
  );
  popup.disconnect();
  assert.equal(nativePorts[0].disconnected, true);
  await assert.rejects(pending);
});

test('closing popup disconnects totp and face-mode unlockSite ports immediately, but keeps ownerAuth unlockSite alive', async () => {
  const { broker, nativePorts, connectPopup } = mockBrokerEnv();

  const popup1 = connectPopup();
  const totpPending = broker.send(
    { command: 'totp', origin: 'https://login.example.com', accountID: 'a1' },
    { popupPort: popup1 },
  );
  popup1.disconnect();
  assert.equal(nativePorts[0].disconnected, true);
  await assert.rejects(totpPending);

  const popup2 = connectPopup();
  const faceUnlockPending = broker.send(
    { command: 'unlockSite', origin: 'https://login.example.com', mode: 'face' },
    { popupPort: popup2 },
  );
  popup2.disconnect();
  assert.equal(nativePorts[1].disconnected, true);
  await assert.rejects(faceUnlockPending);

  const popup3 = connectPopup();
  const ownerUnlockPending = broker.send(
    { command: 'unlockSite', origin: 'https://login.example.com', mode: 'ownerAuth' },
    { popupPort: popup3 },
  );
  popup3.disconnect();
  assert.equal(nativePorts[2].disconnected, false);
  nativePorts[2].emitMessage({ unlocked: true, origin: 'https://login.example.com' });
  const result = await ownerUnlockPending;
  assert.equal(result.unlocked, true);
});

test('closing popup keeps Touch-ID-gated save port alive and stores lastActionResult + badge flash', async () => {
  const { broker, nativePorts, storage, badges, connectPopup } = mockBrokerEnv();
  const popup = connectPopup();
  const pending = broker.send(
    { command: 'save', origin: 'https://login.example.com', username: 'alice', password: 'pw', faceID: 'f1' },
    { popupPort: popup },
  );
  popup.disconnect();
  assert.equal(nativePorts[0].disconnected, false);
  nativePorts[0].emitMessage({
    saved: true,
    account: { id: 'a1', host: 'login.example.com', username: 'alice', faceID: 'f1', faceName: 'Alex', matchKind: 'exact', hasTOTP: false },
  });
  const result = await pending;
  assert.equal(result.saved, true);
  assert.equal(storage.session.lastActionResult.ok, true);
  assert.equal(badges.at(-1).text, '✓');
});

test('failed Touch-ID-gated save or mutateLockRule stores structured error in lastActionResult and flashes ! badge', async () => {
  const { broker, nativePorts, storage, badges, connectPopup } = mockBrokerEnv();
  const popup = connectPopup();
  const pending = broker.send(
    { command: 'mutateLockRule', action: 'remove', origin: 'https://mail.google.com' },
    { popupPort: popup },
  );
  popup.disconnect();
  assert.equal(nativePorts[0].disconnected, false);
  nativePorts[0].emitMessage({
    error: 'Owner verification was cancelled.',
    errorCode: 'ownerAuthCancelled',
    settingsTarget: null,
  });
  await assert.rejects(pending, err => err.errorCode === 'ownerAuthCancelled');
  assert.equal(storage.session.lastActionResult.ok, false);
  assert.equal(storage.session.lastActionResult.errorCode, 'ownerAuthCancelled');
  assert.equal(badges.at(-1).text, '!');
});

test('hostIndex computes local SHA-256 badge count without spawning native host per tab switch', async () => {
  const { broker, nativePorts } = mockBrokerEnv();
  await broker.seedHostIndex({ salt: 's1', counts: { [await sha256Hex('s1:login.example.com')]: 2 } });
  const count = await broker.lookupHostCount('login.example.com');
  assert.equal(count, 2);
  assert.equal(nativePorts.length, 0);
});

test('message API handles native:request, native:cancel, status:lastActionResult, and badge:refreshHostIndex', async () => {
  const { broker, nativePorts, storage, connectPopup } = mockBrokerEnv({ hasTabsPermission: true });
  const popup = connectPopup();
  popup.emitMessage({ type: 'popup:register', clientId: 'popup-1' });

  // Cancel an active fill via native:cancel
  const fillPromise = broker.handleMessage({
    type: 'native:request',
    requestId: 'req-fill-1',
    clientId: 'popup-1',
    request: { command: 'fill', origin: 'https://login.example.com', accountID: 'a1' },
  });
  assert.equal(nativePorts.length, 1);
  const cancelResp = await broker.handleMessage({ type: 'native:cancel', requestId: 'req-fill-1' });
  assert.equal(cancelResp.cancelled, true);
  assert.equal(nativePorts[0].disconnected, true);
  const fillResp = await fillPromise;
  assert.equal(fillResp.ok, false);
  assert.equal(fillResp.errorCode, 'cancelled');

  // Seed lastActionResult and read via status:lastActionResult
  await storage.session.set({
    lastActionResult: { ok: true, command: 'save', message: 'Saved', timestamp: Date.now() },
  });
  const statusResp = await broker.handleMessage({ type: 'status:lastActionResult' });
  assert.equal(statusResp.ok, true);
  assert.equal(statusResp.lastActionResult.command, 'save');

  // badge:refreshHostIndex fetches hostIndex and computes count
  const hash = await sha256Hex('salt-x:app.example.com');
  const refreshPromise = broker.handleMessage({
    type: 'badge:refreshHostIndex',
    origin: 'https://app.example.com',
  });
  await Promise.resolve();
  assert.equal(nativePorts.length, 2);
  assert.equal(nativePorts[1].sent[0].command, 'hostIndex');
  nativePorts[1].emitMessage({ salt: 'salt-x', revision: 'rev-1', counts: { [hash]: 3 } });
  const refreshResp = await refreshPromise;
  assert.equal(refreshResp.ok, true);
  assert.equal(refreshResp.count, 3);
});

test('badge:refreshHostIndex does not call native host when optional tabs permission is not granted', async () => {
  const { broker, nativePorts } = mockBrokerEnv({ hasTabsPermission: false });
  const resp = await broker.handleMessage({
    type: 'badge:refreshHostIndex',
    origin: 'https://app.example.com',
  });
  assert.equal(resp.ok, true);
  assert.equal(resp.enabled, false);
  assert.equal(resp.count, 0);
  assert.equal(nativePorts.length, 0);
});

test('concurrent refreshHostIndex calls coalesce into a single hostIndex native spawn and compute per-origin counts', async () => {
  const { broker, nativePorts } = mockBrokerEnv({ hasTabsPermission: true });
  let p1;
  let p2;
  let p3;
  let p4;
  try {
    p1 = broker.refreshHostIndex({ origin: 'https://alpha.example.com' });
    p2 = broker.refreshHostIndex({ origin: 'https://beta.example.com' });
    p3 = broker.refreshHostIndex({ origin: 'https://alpha.example.com', force: true });

    await Promise.resolve();
    await Promise.resolve();
    assert.equal(nativePorts.length, 1);
    assert.equal(nativePorts[0].sent[0].command, 'hostIndex');

    const alphaHash = await sha256Hex('salt-1:alpha.example.com');
    const betaHash = await sha256Hex('salt-1:beta.example.com');
    nativePorts[0].emitMessage({
      salt: 'salt-1',
      revision: 'rev-1',
      counts: { [alphaHash]: 2, [betaHash]: 5 },
    });

    const [r1, r2, r3] = await Promise.all([p1, p2, p3]);
    assert.deepEqual(r1, { enabled: true, count: 2, revision: 'rev-1' });
    assert.deepEqual(r2, { enabled: true, count: 5, revision: 'rev-1' });
    assert.deepEqual(r3, { enabled: true, count: 2, revision: 'rev-1' });

    // Clears in-flight coalescing state once settled so later refreshes spawn normally
    p4 = broker.refreshHostIndex({ origin: 'https://beta.example.com' });
    await Promise.resolve();
    assert.equal(nativePorts.length, 2);
    nativePorts[1].emitMessage({
      salt: 'salt-1',
      revision: 'rev-2',
      counts: { [betaHash]: 7 },
    });
    const r4 = await p4;
    assert.deepEqual(r4, { enabled: true, count: 7, revision: 'rev-2' });
  } finally {
    for (const p of [p1, p2, p3, p4]) {
      p?.catch?.(() => {});
    }
    for (const port of nativePorts) {
      port.emitDisconnect('cleanup');
    }
    await Promise.allSettled([p1, p2, p3, p4].filter(Boolean));
  }
});

function mockBackgroundEnv({ hasTabsPermission = false, openTabs = [] } = {}) {
  const nativePorts = [];
  const popupPorts = [];
  const badgeCalls = [];
  const timers = [];

  const sessionData = {};
  const session = {
    async get(keys) {
      if (typeof keys === 'string') {
        return keys in sessionData ? { [keys]: sessionData[keys] } : {};
      }
      if (Array.isArray(keys)) {
        const result = {};
        for (const key of keys) {
          if (key in sessionData) result[key] = sessionData[key];
        }
        return result;
      }
      return { ...sessionData };
    },
    async set(items) {
      Object.assign(sessionData, items);
      Object.assign(session, items);
    },
    async remove(keys) {
      const list = Array.isArray(keys) ? keys : [keys];
      for (const key of list) {
        delete sessionData[key];
        delete session[key];
      }
    },
  };

  const action = {
    async setBadgeText(details = {}) {
      badgeCalls.push({ type: 'text', ...details });
    },
    async setBadgeBackgroundColor(details = {}) {
      badgeCalls.push({ type: 'bg', ...details });
    },
    async setBadgeTextColor(details = {}) {
      badgeCalls.push({ type: 'fg', ...details });
    },
  };

  let tabsGranted = hasTabsPermission;
  const onAdded = createEventTarget();
  const onRemoved = createEventTarget();
  const permissions = {
    onAdded,
    onRemoved,
    async contains() {
      return tabsGranted;
    },
    setGranted(next) {
      tabsGranted = next;
    },
  };

  const onActivated = createEventTarget();
  const onUpdated = createEventTarget();
  const onTabRemoved = createEventTarget();
  const tabs = {
    onActivated,
    onUpdated,
    onRemoved: onTabRemoved,
    async get(tabId) {
      return openTabs.find(t => t.id === tabId) || null;
    },
    async query(queryInfo = {}) {
      if (queryInfo.active) {
        return openTabs.filter(t => t.active);
      }
      return [...openTabs];
    },
  };

  const onConnect = createEventTarget();
  const onMessage = createEventTarget();
  const runtime = {
    id: 'hoheimnlobcbodibboojfkingiloblmf',
    lastError: null,
    onConnect,
    onMessage,
    connectNative(hostName) {
      const onPortMessage = createEventTarget();
      const onDisconnect = createEventTarget();
      const sent = [];
      const port = {
        hostName,
        sent,
        disconnected: false,
        onMessage: onPortMessage,
        onDisconnect,
        postMessage(message) {
          if (port.disconnected) throw new Error('Port already disconnected');
          sent.push(message);
        },
        disconnect() {
          if (port.disconnected) return;
          port.disconnected = true;
        },
        emitMessage(message) {
          onPortMessage.emit(message);
        },
        emitDisconnect(errorMessage = null) {
          if (port.disconnected) return;
          port.disconnected = true;
          runtime.lastError = errorMessage ? { message: errorMessage } : null;
          onDisconnect.emit(port);
          runtime.lastError = null;
        },
      };
      nativePorts.push(port);
      return port;
    },
  };

  function connectPopup(name = 'gaze-popup') {
    const onPopupMessage = createEventTarget();
    const onDisconnect = createEventTarget();
    const port = {
      name,
      disconnected: false,
      onMessage: onPopupMessage,
      onDisconnect,
      sent: [],
      postMessage(message) {
        port.sent.push(message);
      },
      disconnect() {
        if (port.disconnected) return;
        port.disconnected = true;
        onDisconnect.emit(port);
      },
      emitMessage(message) {
        onPopupMessage.emit(message);
      },
    };
    popupPorts.push(port);
    onConnect.emit(port);
    return port;
  }

  const chromeApi = {
    runtime,
    storage: { session },
    action,
    permissions,
    tabs,
  };

  const controller = initBackground(chromeApi, {
    setTimer(fn, delay) {
      const entry = { fn, delay, cleared: false };
      timers.push(entry);
      return entry;
    },
    clearTimer(entry) {
      if (entry) entry.cleared = true;
    },
  });

  return {
    ...controller,
    nativePorts,
    popupPorts,
    storage: { session },
    chromeApi,
    badgeCalls,
    timers,
    permissions,
    tabs,
    connectPopup,
  };
}

test('tab listeners do not set per-tab empty-string badge overrides when optional tabs permission is not granted', async () => {
  const openTabs = [{ id: 11, active: true, url: 'https://login.example.com' }];
  const env = mockBackgroundEnv({ hasTabsPermission: false, openTabs });

  env.tabs.onActivated.emit({ tabId: 11 });
  env.tabs.onUpdated.emit(11, { status: 'complete' }, openTabs[0]);
  await new Promise(resolve => setImmediate(resolve));

  const textCalls = env.badgeCalls.filter(call => call.type === 'text');
  assert.equal(textCalls.length, 0);

  const popup = env.connectPopup();
  const pending = env.broker.send(
    { command: 'save', origin: 'https://login.example.com', username: 'alice', password: 'pw', faceID: 'f1' },
    { popupPort: popup },
  );
  popup.disconnect();
  env.nativePorts[0].emitMessage({
    saved: true,
    account: { id: 'a1', host: 'login.example.com', username: 'alice', faceID: 'f1', faceName: 'Alex', matchKind: 'exact', hasTOTP: false },
  });
  await pending;

  const afterSaveTexts = env.badgeCalls.filter(call => call.type === 'text');
  assert.deepEqual(afterSaveTexts.at(-1), { type: 'text', text: '✓' });
  assert.equal(afterSaveTexts.some(call => call.tabId !== undefined && call.text === ''), false);
});

test('per-tab hostIndex badges use text:null to clear overrides and are cleared/restored around flashBadge', async () => {
  const openTabs = [
    { id: 7, active: true, url: 'https://login.example.com' },
    { id: 8, active: false, url: 'http://insecure.example.com' },
    { id: 9, active: false, url: 'https://zero.example.com' },
  ];
  const env = mockBackgroundEnv({ hasTabsPermission: true, openTabs });
  await env.broker.seedHostIndex({
    salt: 's1',
    counts: { [await sha256Hex('s1:login.example.com')]: 2 },
  });

  await env.updateBadgeForTab(openTabs[0]);
  await env.updateBadgeForTab(openTabs[1]);
  await env.updateBadgeForTab(openTabs[2]);

  const initialTexts = env.badgeCalls.filter(call => call.type === 'text');
  assert.deepEqual(initialTexts, [
    { type: 'text', text: '2', tabId: 7 },
    { type: 'text', text: null, tabId: 8 },
    { type: 'text', text: null, tabId: 9 },
  ]);

  // Trigger a Touch-ID-surviving save while per-tab badge '2' is active on tab 7
  env.badgeCalls.length = 0;
  const popup = env.connectPopup();
  const pending = env.broker.send(
    { command: 'save', origin: 'https://login.example.com', username: 'alice', password: 'pw', faceID: 'f1' },
    { popupPort: popup },
  );
  popup.disconnect();
  env.nativePorts[0].emitMessage({
    saved: true,
    account: { id: 'a1', host: 'login.example.com', username: 'alice', faceID: 'f1', faceName: 'Alex', matchKind: 'exact', hasTOTP: false },
  });
  await pending;

  const flashTexts = env.badgeCalls.filter(call => call.type === 'text');
  assert.deepEqual(flashTexts[0], { type: 'text', text: null, tabId: 7 });
  assert.deepEqual(flashTexts.at(-1), { type: 'text', text: '✓' });

  // Expire the flash timer and verify global badge clears and tab 7 per-tab badge restores
  env.badgeCalls.length = 0;
  const activeTimer = env.timers.find(t => !t.cleared);
  assert.ok(activeTimer);
  await activeTimer.fn();

  const postFlashTexts = env.badgeCalls.filter(call => call.type === 'text');
  assert.equal(postFlashTexts[0].text, '');
  assert.equal(postFlashTexts[0].tabId, undefined);
  assert.deepEqual(
    postFlashTexts.find(call => call.tabId === 7),
    { type: 'text', text: '2', tabId: 7 },
  );

  // Removing optional 'tabs' permission clears per-tab overrides with text:null, never text:''
  env.badgeCalls.length = 0;
  env.permissions.setGranted(false);
  env.permissions.onRemoved.emit({ permissions: ['tabs'] });
  await new Promise(resolve => setImmediate(resolve));

  const removedTexts = env.badgeCalls.filter(call => call.type === 'text');
  assert.ok(removedTexts.some(call => call.tabId === 7 && call.text === null));
  assert.equal(removedTexts.some(call => call.tabId !== undefined && call.text === ''), false);
});

test('clearAllTabOverrides clears tracked per-tab badges without querying all browser tabs', async () => {
  const openTabs = [
    { id: 1, active: true, url: 'https://a.example.com' },
    { id: 2, active: false, url: 'https://b.example.com' },
    { id: 99, active: false, url: 'https://c.example.com' },
  ];
  const env = mockBackgroundEnv({ hasTabsPermission: true, openTabs });
  let queryCalls = 0;
  const origQuery = env.tabs.query;
  env.tabs.query = async (...args) => {
    queryCalls += 1;
    return origQuery(...args);
  };

  await env.broker.setTabBadge(1, 2);
  env.badgeCalls.length = 0;
  await env.broker.handleMessage({ type: 'badge:refreshHostIndex', enabled: false, tabId: 2 });
  assert.equal(queryCalls, 0);
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 1 && c.text === null));
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 2 && c.text === null));
  assert.equal(env.badgeCalls.some(c => c.tabId === 99), false);

  await env.broker.setTabBadge(1, 3);
  env.badgeCalls.length = 0;
  await env.broker.flashBadge(true, 10);
  assert.equal(queryCalls, 0);
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 1 && c.text === null));
  assert.equal(env.badgeCalls.some(c => c.tabId === 2 || c.tabId === 99), false);
});

test('lookupHostCount caches SHA-256 digests per salt with FIFO eviction and clears on salt change', async () => {
  const { broker } = mockBrokerEnv();
  const s1LoginHash = await sha256Hex('s1:login.example.com');
  const s2LoginHash = await sha256Hex('s2:login.example.com');

  const origDigest = globalThis.crypto.subtle.digest;
  let digestCalls = 0;
  globalThis.crypto.subtle.digest = async (...args) => {
    digestCalls += 1;
    return origDigest.apply(globalThis.crypto.subtle, args);
  };

  try {
    await broker.seedHostIndex({
      salt: 's1',
      counts: { [s1LoginHash]: 2 },
    });

    assert.equal(await broker.lookupHostCount('login.example.com'), 2);
    assert.equal(await broker.lookupHostCount('https://login.example.com/account'), 2);
    assert.equal(digestCalls, 1);

    // Seeding a new salt invalidates cached digests
    await broker.seedHostIndex({
      salt: 's2',
      counts: { [s2LoginHash]: 5 },
    });
    assert.equal(await broker.lookupHostCount('login.example.com'), 5);
    assert.equal(digestCalls, 2);

    // Bounded FIFO cache (max 256 entries)
    digestCalls = 0;
    for (let i = 0; i < 260; i += 1) {
      await broker.lookupHostCount(`host-${i}.example.com`);
    }
    assert.equal(digestCalls, 260);

    // Recent entry (host-259) hits cache; oldest evicted entry (host-0) recomputes
    await broker.lookupHostCount('host-259.example.com');
    assert.equal(digestCalls, 260);
    await broker.lookupHostCount('host-0.example.com');
    assert.equal(digestCalls, 261);
  } finally {
    delete globalThis.crypto.subtle.digest;
  }
});

test('tabs.onUpdated caches tabs permission checks and short-circuits when denied with no locked hosts', async () => {
  const openTabs = [
    { id: 11, active: true, url: 'https://login.example.com' },
    { id: 12, active: false, url: 'https://other.example.com' },
  ];
  const env = mockBackgroundEnv({ hasTabsPermission: false, openTabs });

  let permCalls = 0;
  const origContains = env.permissions.contains;
  env.permissions.contains = async (...args) => {
    permCalls += 1;
    return origContains(...args);
  };

  async function waitFor(predicate) {
    for (let i = 0; i < 50; i += 1) {
      if (predicate()) return;
      await new Promise(resolve => setTimeout(resolve, 2));
    }
  }

  env.tabs.onUpdated.emit(11, { status: 'complete' }, openTabs[0]);
  env.tabs.onUpdated.emit(12, { status: 'complete' }, openTabs[1]);
  await new Promise(resolve => setImmediate(resolve));
  env.tabs.onUpdated.emit(11, { url: 'https://login.example.com/next' }, { id: 11, url: 'https://login.example.com/next' });
  await new Promise(resolve => setImmediate(resolve));

  assert.equal(permCalls, 1);
  assert.equal(env.badgeCalls.length, 0);

  // Granting permission via permissions.onAdded refreshes cache and sets count badges without re-checking on every tab update
  await env.broker.seedHostIndex({
    salt: 's1',
    counts: { [await sha256Hex('s1:login.example.com')]: 4 },
  });
  env.permissions.setGranted(true);
  env.permissions.onAdded.emit({ permissions: ['tabs'] });
  await waitFor(() => env.badgeCalls.some(c => c.type === 'text' && c.tabId === 12));
  const afterGrantPermCalls = permCalls;
  env.badgeCalls.length = 0;

  env.tabs.onUpdated.emit(11, { status: 'complete' }, openTabs[0]);
  await waitFor(() => env.badgeCalls.some(c => c.type === 'text' && c.tabId === 11 && c.text === '4'));
  assert.equal(permCalls, afterGrantPermCalls);
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 11 && c.text === '4'));

  // Removing permission invalidates cached grant immediately
  env.badgeCalls.length = 0;
  env.permissions.setGranted(false);
  env.permissions.onRemoved.emit({ permissions: ['tabs'] });
  await waitFor(() => env.badgeCalls.some(c => c.type === 'text' && c.tabId === 11 && c.text === null));
  const afterRemovePermCalls = permCalls;

  env.tabs.onUpdated.emit(11, { status: 'complete' }, openTabs[0]);
  await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal(permCalls, afterRemovePermCalls);
  assert.equal(env.badgeCalls.some(c => c.tabId === 11 && c.text === '4'), false);
});
