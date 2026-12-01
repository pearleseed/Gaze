import test from 'node:test';
import assert from 'node:assert/strict';
import { createNativeBroker, sha256Hex } from '../../BrowserExtension/background.mjs';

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
