import test from 'node:test';
import assert from 'node:assert/strict';
import { initBackground, sha256Hex } from '../../BrowserExtension/background.mjs';
import * as backgroundModule from '../../BrowserExtension/background.mjs';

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
    async emitAsync(...args) {
      for (const fn of [...listeners]) {
        await fn(...args);
      }
    },
  };
}

function createDeferred() {
  let resolve;
  let reject;
  const promise = new Promise((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function mockLockWorkerEnv({
  grantedOrigins = [],
  hasTabsPermission = false,
  nativeRules = [],
  lockEnabled = true,
  initialEpoch = 'e1',
  nextEpoch = null,
  initialRevision = 'r1',
  nextRevision = null,
  openTabs = [{ id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' }],
  focusedWindowId = 1,
  initialRegisteredScripts = [],
  nowMs = 100_000,
  rejectSendMessageForTabIds = new Set(),
} = {}) {
  let currentTimeMs = nowMs;
  let currentEpoch = initialEpoch;
  let currentRevision = initialRevision;
  let currentEnabled = lockEnabled;
  let currentRules = nativeRules.map((rule, index) => ({
    id: rule.id ?? `rule-${index + 1}`,
    host: rule.host,
    allowedFaceIDs: rule.allowedFaceIDs ?? null,
    allowedFaceNames: rule.allowedFaceNames ?? [],
    relockPolicy: rule.relockPolicy ?? 'afterFiveMinutes',
  }));
  let currentFocusedWindowId = focusedWindowId;
  let tabsGranted = hasTabsPermission;
  const originsSet = new Set(grantedOrigins);
  const tabsList = openTabs.map(tab => ({ ...tab }));

  const nativePorts = [];
  const nativeCalls = [];
  const popupPorts = [];
  const sentTabMessages = [];
  const executedScripts = [];
  const badgeCalls = [];
  const timers = [];
  const alarms = new Map();
  const registeredScripts = initialRegisteredScripts.map(s => ({ ...s, matches: [...(s.matches || [])], js: [...(s.js || [])] }));
  const removedPermissions = [];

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

  const localData = {};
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

  const permissions = {
    onAdded: createEventTarget(),
    onRemoved: createEventTarget(),
    async getAll() {
      return {
        permissions: tabsGranted ? ['tabs'] : [],
        origins: [...originsSet],
      };
    },
    async contains(query = {}) {
      if (query.permissions?.includes('tabs')) return tabsGranted;
      if (query.origins?.length) {
        return query.origins.every(o => originsSet.has(o));
      }
      return false;
    },
    async remove(query = {}) {
      removedPermissions.push(query);
      let removedAny = false;
      for (const origin of query.origins ?? []) {
        if (originsSet.delete(origin)) removedAny = true;
      }
      if (query.permissions?.includes('tabs') && tabsGranted) {
        tabsGranted = false;
        removedAny = true;
      }
      return removedAny;
    },
  };

  const scripting = {
    async getRegisteredContentScripts() {
      return registeredScripts.map(s => ({ ...s, matches: [...s.matches], js: [...s.js] }));
    },
    async registerContentScripts(scripts) {
      for (const script of scripts) {
        const existingIndex = registeredScripts.findIndex(s => s.id === script.id);
        const copy = { ...script, matches: [...(script.matches || [])], js: [...(script.js || [])] };
        if (existingIndex >= 0) {
          registeredScripts[existingIndex] = copy;
        } else {
          registeredScripts.push(copy);
        }
      }
    },
    async unregisterContentScripts({ ids } = {}) {
      if (!ids) {
        registeredScripts.length = 0;
        return;
      }
      for (let i = registeredScripts.length - 1; i >= 0; i -= 1) {
        if (ids.includes(registeredScripts[i].id)) {
          registeredScripts.splice(i, 1);
        }
      }
    },
    async executeScript(injection) {
      executedScripts.push(injection);
      return [{ result: true }];
    },
  };

  const onAlarm = createEventTarget();
  const alarmsApi = {
    onAlarm,
    async get(name) {
      return alarms.get(name) ?? null;
    },
    async getAll() {
      return [...alarms.values()];
    },
    async create(name, info = {}) {
      alarms.set(name, { name, ...info });
    },
    async clear(name) {
      return alarms.delete(name);
    },
  };

  const idle = {
    onStateChanged: createEventTarget(),
  };

  const commands = {
    onCommand: createEventTarget(),
  };

  const windows = {
    onFocusChanged: createEventTarget(),
    async getLastFocused() {
      if (currentFocusedWindowId === -1) {
        return { id: -1, focused: false };
      }
      return { id: currentFocusedWindowId, focused: true };
    },
  };

  function canReadTabUrl(tab) {
    if (tabsGranted) return true;
    if (typeof tab?.url !== 'string') return false;
    try {
      const parsed = new URL(tab.url);
      return parsed.protocol === 'https:' && (originsSet.has(`${parsed.origin}/*`) || originsSet.has('https://*/*'));
    } catch {
      return false;
    }
  }

  function projectTab(tab) {
    if (!tab) return null;
    if (canReadTabUrl(tab)) return { ...tab };
    const { url: _hiddenUrl, ...withoutUrl } = tab;
    return withoutUrl;
  }

  const tabs = {
    onActivated: createEventTarget(),
    onUpdated: createEventTarget(),
    onRemoved: createEventTarget(),
    async get(tabId) {
      return projectTab(tabsList.find(t => t.id === tabId) || null);
    },
    async query(queryInfo = {}) {
      let result = [...tabsList];
      if (queryInfo.active !== undefined) {
        result = result.filter(t => Boolean(t.active) === Boolean(queryInfo.active));
      }
      if (queryInfo.windowId !== undefined) {
        result = result.filter(t => t.windowId === queryInfo.windowId);
      }
      if (queryInfo.currentWindow) {
        result = result.filter(t => t.windowId === currentFocusedWindowId);
      }
      if (queryInfo.url) {
        const patterns = Array.isArray(queryInfo.url) ? queryInfo.url : [queryInfo.url];
        result = result.filter(t => canReadTabUrl(t) && patterns.some(pat => {
          if (pat.endsWith('/*')) {
            const prefix = pat.slice(0, -1);
            return typeof t.url === 'string' && t.url.startsWith(prefix);
          }
          return t.url === pat;
        }));
      }
      return result.map(projectTab);
    },
    async sendMessage(tabId, message) {
      sentTabMessages.push({ tabId, ...message });
      if (rejectSendMessageForTabIds.has(tabId)) {
        throw new Error('Could not establish connection. Receiving end does not exist.');
      }
      return { ok: true };
    },
  };

  const onConnect = createEventTarget();
  const onMessage = createEventTarget();
  let customNativeResponder = null;
  let manualNativeMode = false;

  const runtime = {
    id: 'hoheimnlobcbodibboojfkingiloblmf',
    lastError: null,
    onConnect,
    onMessage,
    onStartup: createEventTarget(),
    onInstalled: createEventTarget(),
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
          nativeCalls.push(message);
          if (manualNativeMode) return;
          queueMicrotask(() => {
            if (port.disconnected) return;
            if (customNativeResponder) {
              const custom = customNativeResponder(message, port);
              if (custom !== undefined) {
                if (custom !== null) onPortMessage.emit(custom);
                return;
              }
            }
            switch (message.command) {
              case 'lockEpoch': {
                const epochToReturn = nextEpoch ?? currentEpoch;
                const revToReturn = nextRevision ?? currentRevision;
                onPortMessage.emit({
                  enabled: currentEnabled,
                  lockEpoch: epochToReturn,
                  rulesRevision: revToReturn,
                });
                break;
              }
              case 'lockRules':
                onPortMessage.emit({
                  enabled: currentEnabled,
                  lockEpoch: currentEpoch,
                  rulesRevision: currentRevision,
                  defaultRelockPolicy: 'afterFiveMinutes',
                  rules: currentRules,
                });
                break;
              case 'mutateLockRule': {
                const host = new URL(message.origin).hostname;
                if (message.action === 'remove') {
                  currentRules = currentRules.filter(r => r.host !== host);
                  currentRevision = `${currentRevision}-next`;
                  onPortMessage.emit({
                    ok: true,
                    action: 'remove',
                    origin: message.origin,
                    enabled: currentEnabled,
                    lockEpoch: currentEpoch,
                    rulesRevision: currentRevision,
                    rule: null,
                  });
                } else {
                  const rule = {
                    id: 'rule-mutated',
                    host,
                    allowedFaceIDs: message.allowedFaceIDs ?? null,
                    allowedFaceNames: [],
                    relockPolicy: message.relockPolicy ?? 'afterFiveMinutes',
                  };
                  currentRules = [...currentRules.filter(r => r.host !== host), rule];
                  currentEnabled = true;
                  currentRevision = `${currentRevision}-next`;
                  onPortMessage.emit({
                    ok: true,
                    action: message.action,
                    origin: message.origin,
                    enabled: currentEnabled,
                    lockEpoch: currentEpoch,
                    rulesRevision: currentRevision,
                    rule,
                  });
                }
                break;
              }
              case 'unlockSite': {
                const host = new URL(message.origin).hostname;
                const matchedRule = currentRules.find(r => r.host === host);
                const relockPolicy = matchedRule?.relockPolicy ?? 'afterFiveMinutes';
                const ttlSeconds = relockPolicy === 'afterFiveMinutes'
                  ? 300
                  : relockPolicy === 'afterFifteenMinutes'
                    ? 900
                    : null;
                onPortMessage.emit({
                  unlocked: true,
                  origin: message.origin,
                  lockEpoch: currentEpoch,
                  verifiedFaceName: message.mode === 'ownerAuth' ? 'Mac Owner' : 'Nam',
                  relockPolicy,
                  ttlSeconds,
                });
                break;
              }
              default:
                onPortMessage.emit({ error: `Unexpected command: ${message.command}`, errorCode: 'validationFailed' });
            }
          });
        },
        disconnect() {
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
    storage: { session, local },
    action,
    permissions,
    tabs,
    scripting,
    alarms: alarmsApi,
    idle,
    commands,
    windows,
  };

  const bg = initBackground(chromeApi, {
    now: () => currentTimeMs,
    setTimer(fn, delay) {
      const entry = { fn, delay, cleared: false };
      timers.push(entry);
      return entry;
    },
    clearTimer(entry) {
      if (entry) entry.cleared = true;
    },
  });

  async function flushMicrotasks() {
    for (let i = 0; i < 6; i += 1) {
      await Promise.resolve();
    }
    await new Promise(resolve => setImmediate(resolve));
  }

  async function sendRuntimeMessage(message, sender = {}) {
    return new Promise((resolve) => {
      let settled = false;
      const sendResponse = resp => {
        if (!settled) {
          settled = true;
          resolve(resp);
        }
      };
      onMessage.emit(message, sender, sendResponse);
    });
  }

  return {
    controller: bg.lockController,
    broker: bg.broker,
    bg,
    chromeApi,
    permissions,
    storage: { session, local },
    sessionData,
    localData,
    alarms,
    nativeCalls,
    nativePorts,
    popupPorts,
    sentTabMessages,
    executedScripts,
    registeredScripts,
    removedPermissions,
    badgeCalls,
    timers,
    tabsList,
    originsSet,
    connectPopup,
    flushMicrotasks,
    sendRuntimeMessage,
    getNow() {
      return currentTimeMs;
    },
    setNow(ms) {
      currentTimeMs = ms;
    },
    advanceNow(deltaMs) {
      currentTimeMs += deltaMs;
      return currentTimeMs;
    },
    setNativeState({ enabled, epoch, revision, rules } = {}) {
      if (enabled !== undefined) currentEnabled = enabled;
      if (epoch !== undefined) currentEpoch = epoch;
      if (revision !== undefined) currentRevision = revision;
      if (rules !== undefined) currentRules = rules;
    },
    setManualNativeMode(enabled) {
      manualNativeMode = enabled;
    },
    setCustomNativeResponder(fn) {
      customNativeResponder = fn;
    },
    setTabsGranted(granted) {
      tabsGranted = granted;
    },
    async fireIdle(state) {
      idle.onStateChanged.emit(state);
      await flushMicrotasks();
    },
    async fireCommand(command) {
      commands.onCommand.emit(command);
      await flushMicrotasks();
    },
    async fireAlarm(name) {
      onAlarm.emit({ name, scheduledTime: currentTimeMs });
      await flushMicrotasks();
    },
    async fireTabActivated(tabId, windowId = 1) {
      for (const tab of tabsList) {
        if (tab.windowId === windowId) {
          tab.active = tab.id === tabId;
        }
      }
      tabs.onActivated.emit({ tabId, windowId });
      await flushMicrotasks();
    },
    async fireWindowFocusChanged(windowId) {
      currentFocusedWindowId = windowId;
      windows.onFocusChanged.emit(windowId);
      await flushMicrotasks();
    },
    async fireTabRemoved(tabId, removeInfo = { windowId: 1, isWindowClosing: false }) {
      const idx = tabsList.findIndex(t => t.id === tabId);
      if (idx >= 0) tabsList.splice(idx, 1);
      tabs.onRemoved.emit(tabId, removeInfo);
      await flushMicrotasks();
    },
    async fireTabUpdated(tabId, changeInfo, tabOverride = null) {
      const tab = tabsList.find(t => t.id === tabId);
      if (tab && changeInfo.url) tab.url = changeInfo.url;
      tabs.onUpdated.emit(tabId, changeInfo, tabOverride ?? tab ?? { id: tabId });
      await flushMicrotasks();
    },
  };
}

test('createLockController is exported from background.mjs', () => {
  assert.equal(typeof backgroundModule.createLockController, 'function');
});

test('chrome.idle locked event immediately purges all session leases and sends siteLock:relock to open locked tabs', async () => {
  const { controller, storage, sentTabMessages, fireIdle, tabsList } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://example.com/news' },
    ],
  });
  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });
  await fireIdle('locked');
  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
  assert.equal(sentTabMessages.some(m => m.tabId === 11), false);
  assert.equal(tabsList.length, 2);
});

test('syncLockedSites registers document_start shield only for granted origins and reports missing permissions', async () => {
  const { controller, registeredScripts, storage, localData, setNativeState } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [
      { host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' },
      { host: 'www.notion.so', relockPolicy: 'everyTime' },
    ],
  });
  await controller.syncLockedSites();
  assert.deepEqual(
    registeredScripts.map(s => ({ matches: s.matches, runAt: s.runAt, js: s.js, persistAcrossSessions: s.persistAcrossSessions })),
    [{ matches: ['https://mail.google.com/*'], runAt: 'document_start', js: ['shield.js'], persistAcrossSessions: true }],
  );
  assert.deepEqual(storage.session.pendingPermissionHosts, ['www.notion.so']);
  assert.deepEqual(storage.session.lockedHosts, ['mail.google.com', 'www.notion.so']);
  assert.deepEqual(localData, {});

  // Removing or disabling Website Lock unregisters gaze-shield-* scripts cleanly
  setNativeState({ enabled: false, revision: 'r2' });
  await controller.syncLockedSites();
  assert.deepEqual(registeredScripts, []);
  assert.deepEqual(storage.session.pendingPermissionHosts, []);
});

test('Boss Key command lock-all-sites clears all leases and shields open locked tabs immediately', async () => {
  const { controller, storage, sentTabMessages, badgeCalls, timers, fireCommand } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFifteenMinutes' }],
  });
  await controller.syncLockedSites();
  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFifteenMinutes' });
  await fireCommand('lock-all-sites');
  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock'), true);
  const badgeTexts = badgeCalls.filter(c => c.type === 'text');
  assert.equal(badgeTexts.at(-1).text, '✓');

  // After confirmation flash expires, badge restores to LOCK
  const activeTimer = timers.find(t => !t.cleared);
  assert.ok(activeTimer);
  badgeCalls.length = 0;
  await activeTimer.fn();
  assert.ok(badgeCalls.some(c => c.type === 'text' && c.tabId === 10 && c.text === 'LOCK'));
});

test('epoch polling alarm runs only while at least one lease is active and uses lightweight lockEpoch command', async () => {
  const { controller, alarms, nativeCalls, fireAlarm } = mockLockWorkerEnv({ nextEpoch: 'e2' });
  await controller.reconcileAlarms();
  assert.equal(alarms.has('gaze-epoch-check'), false);
  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });
  await controller.reconcileAlarms();
  assert.equal(alarms.has('gaze-epoch-check'), true);
  await fireAlarm('gaze-epoch-check');
  assert.deepEqual(nativeCalls.map(c => c.command), ['lockEpoch']);
  assert.equal(alarms.has('gaze-epoch-check'), false);
});

test('epoch check triggers syncLockedSites when rulesRevision changes and lockAllSites when disabled', async () => {
  const { controller, alarms, nativeCalls, storage, sentTabMessages, fireAlarm, setNativeState } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
  });
  await controller.syncLockedSites();
  nativeCalls.length = 0;

  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });
  await controller.reconcileAlarms();
  assert.equal(alarms.has('gaze-epoch-check'), true);

  // rulesRevision bump triggers lockRules sync without dropping valid lease when rule is unchanged
  setNativeState({
    revision: 'r2',
    rules: [
      { id: 'rule-1', host: 'mail.google.com', allowedFaceIDs: null, allowedFaceNames: [], relockPolicy: 'afterFiveMinutes' },
      { id: 'rule-2', host: 'www.notion.so', allowedFaceIDs: null, allowedFaceNames: [], relockPolicy: 'everyTime' },
    ],
  });
  await fireAlarm('gaze-epoch-check');
  assert.deepEqual(nativeCalls.map(c => c.command), ['lockEpoch', 'lockRules']);
  assert.deepEqual(storage.session.pendingPermissionHosts, ['www.notion.so']);
  assert.ok(storage.session.siteLeases['https://mail.google.com']);

  // Tightening relockPolicy on existing rule revokes its lease and sends siteLock:relock
  nativeCalls.length = 0;
  setNativeState({
    revision: 'r3',
    rules: [
      { id: 'rule-1', host: 'mail.google.com', allowedFaceIDs: null, allowedFaceNames: [], relockPolicy: 'everyTime' },
    ],
  });
  await fireAlarm('gaze-epoch-check');
  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
});

test('everyTime leases are tab-scoped and revoked on tab switch, window switch, or macOS app switch (WINDOW_ID_NONE)', async () => {
  const { controller, storage, sentTabMessages, fireTabActivated, fireWindowFocusChanged } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*', 'https://chatgpt.com/*'],
    nativeRules: [
      { host: 'mail.google.com', relockPolicy: 'everyTime' },
      { host: 'chatgpt.com', relockPolicy: 'afterFiveMinutes' },
    ],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://mail.google.com/mail/u/1/' },
      { id: 20, windowId: 2, active: true, url: 'https://chatgpt.com/' },
    ],
  });

  await controller.syncLockedSites();
  await controller.seedLease('https://mail.google.com', { tabId: 10, lockEpoch: 'e1', relockPolicy: 'everyTime' });
  await controller.seedLease('https://chatgpt.com', { tabId: 20, lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });

  // Switching to another tab in window 1 revokes everyTime on tab 10, keeps afterFiveMinutes on chatgpt.com
  await fireTabActivated(11, 1);
  assert.equal(storage.session.siteLeases['https://mail.google.com#10'], undefined);
  assert.ok(storage.session.siteLeases['https://chatgpt.com']);
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);

  // Re-seed everyTime on tab 11 and switch to another macOS app (-1)
  sentTabMessages.length = 0;
  await controller.seedLease('https://mail.google.com', { tabId: 11, lockEpoch: 'e1', relockPolicy: 'everyTime' });
  await fireWindowFocusChanged(-1);
  assert.equal(storage.session.siteLeases['https://mail.google.com#11'], undefined);
  assert.ok(storage.session.siteLeases['https://chatgpt.com']);
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 11), true);

  // Re-seed everyTime on tab 11 (window 1) and focus window 2
  sentTabMessages.length = 0;
  await controller.seedLease('https://mail.google.com', { tabId: 11, lockEpoch: 'e1', relockPolicy: 'everyTime' });
  await fireWindowFocusChanged(2);
  assert.equal(storage.session.siteLeases['https://mail.google.com#11'], undefined);
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 11), true);
});

test('onTabClose leases persist until the last tab for that origin closes, while closing an everyTime tab revokes only that tab', async () => {
  const { controller, storage, alarms, fireTabRemoved, fireTabActivated, fireWindowFocusChanged } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*', 'https://www.notion.so/*'],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://mail.google.com/mail/u/1/' },
      { id: 12, windowId: 1, active: false, url: 'https://www.notion.so/doc' },
    ],
  });

  await controller.seedLease('https://mail.google.com', { tabId: 10, lockEpoch: 'e1', relockPolicy: 'onTabClose' });
  await controller.seedLease('https://www.notion.so', { tabId: 12, lockEpoch: 'e1', relockPolicy: 'everyTime' });
  await controller.reconcileAlarms();

  // Tab switch and app switch do NOT revoke onTabClose
  await fireTabActivated(11, 1);
  await fireWindowFocusChanged(-1);
  assert.ok(storage.session.siteLeases['https://mail.google.com']);
  assert.equal(storage.session.siteLeases['https://www.notion.so#12'], undefined);

  // Closing first mail.google.com tab leaves tab 11 open, so onTabClose lease stays alive
  await fireTabRemoved(10);
  assert.ok(storage.session.siteLeases['https://mail.google.com']);

  // Closing last mail.google.com tab revokes the onTabClose lease and clears epoch alarm
  await fireTabRemoved(11);
  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(alarms.has('gaze-epoch-check'), false);
});

test('gaze-lease-expiry alarm prunes expired leases, relocks open tabs, and schedules next future expiry cleanly', async () => {
  const { controller, storage, alarms, sentTabMessages, badgeCalls, setNow, fireAlarm } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*', 'https://chatgpt.com/*'],
    nativeRules: [
      { host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' },
      { host: 'chatgpt.com', relockPolicy: 'afterFifteenMinutes' },
    ],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 20, windowId: 1, active: false, url: 'https://chatgpt.com/' },
    ],
    nowMs: 1_000_000,
  });

  await controller.syncLockedSites();
  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes', nowMs: 1_000_000 });
  await controller.seedLease('https://chatgpt.com', { lockEpoch: 'e1', relockPolicy: 'afterFifteenMinutes', nowMs: 1_000_000 });
  await controller.reconcileAlarms();
  sentTabMessages.length = 0;

  assert.equal(alarms.get('gaze-lease-expiry').when, 1_300_000);
  assert.equal(alarms.has('gaze-epoch-check'), true);

  // Advance exactly to mail.google.com expiry boundary (nowMs === expiresAtMs === 1_300_000)
  setNow(1_300_000);
  await fireAlarm('gaze-lease-expiry');

  assert.equal(storage.session.siteLeases['https://mail.google.com'], undefined);
  assert.ok(storage.session.siteLeases['https://chatgpt.com']);
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
  assert.equal(sentTabMessages.some(m => m.tabId === 20), false);
  // Next expiry must be chatgpt.com (1_900_000), never the already-expired 1_300_000!
  assert.equal(alarms.get('gaze-lease-expiry').when, 1_900_000);
  assert.ok(badgeCalls.some(c => c.type === 'text' && c.tabId === 10 && c.text === 'LOCK'));

  // Advance past chatgpt.com expiry -> clears both alarms
  setNow(1_900_000);
  await fireAlarm('gaze-lease-expiry');
  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(alarms.has('gaze-lease-expiry'), false);
  assert.equal(alarms.has('gaze-epoch-check'), false);
});

test('windows.onFocusChanged debounces lightweight lockEpoch check to >= 5s while leases exist', async () => {
  const { controller, nativeCalls, storage, advanceNow, fireWindowFocusChanged, setNativeState } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    nowMs: 100_000,
  });

  await controller.syncLockedSites();
  nativeCalls.length = 0;

  // No leases -> no lockEpoch on window focus change
  await fireWindowFocusChanged(1);
  assert.equal(nativeCalls.length, 0);

  // With an active lease -> runs lockEpoch once, skips within 5s, runs again at +5s
  await controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes', nowMs: 100_000 });
  await fireWindowFocusChanged(1);
  assert.deepEqual(nativeCalls.map(c => c.command), ['lockEpoch']);

  advanceNow(4_999);
  await fireWindowFocusChanged(2);
  assert.deepEqual(nativeCalls.map(c => c.command), ['lockEpoch']);

  advanceNow(1); // total +5000ms
  setNativeState({ epoch: 'e2' });
  await fireWindowFocusChanged(1);
  assert.deepEqual(nativeCalls.map(c => c.command), ['lockEpoch', 'lockEpoch']);
  assert.deepEqual(storage.session.siteLeases, {});
});

test('mutateLockRule remove cleans up host permission, dynamic script, leases, and notifies open tabs even if popup closes during Touch ID', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
  });
  await env.controller.syncLockedSites();
  await env.controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });
  await env.controller.reconcileAlarms();
  assert.equal(env.registeredScripts.length, 1);

  env.setManualNativeMode(true);
  const popup = env.connectPopup();
  popup.emitMessage({ type: 'popup:register', clientId: 'popup-lock-1' });

  const removePromise = env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-remove-1',
    clientId: 'popup-lock-1',
    request: { command: 'mutateLockRule', action: 'remove', origin: 'https://mail.google.com' },
  });
  await env.flushMicrotasks();

  // Touch ID takes focus and closes Chrome popup; native port must stay open
  popup.disconnect();
  const nativePort = env.nativePorts.at(-1);
  assert.equal(nativePort.disconnected, false);

  nativePort.emitMessage({
    ok: true,
    action: 'remove',
    origin: 'https://mail.google.com',
    enabled: false,
    lockEpoch: 'e1',
    rulesRevision: 'r2',
    rule: null,
  });

  const resp = await removePromise;
  assert.equal(resp.ok, true);
  assert.equal(env.originsSet.has('https://mail.google.com/*'), false);
  assert.deepEqual(env.removedPermissions, [{ origins: ['https://mail.google.com/*'] }]);
  assert.deepEqual(env.registeredScripts, []);
  assert.deepEqual(env.storage.session.siteLeases, {});
  assert.deepEqual(env.storage.session.lockedHosts, []);
  assert.equal(env.alarms.has('gaze-epoch-check'), false);
  assert.equal(
    env.sentTabMessages.some(m => m.type === 'siteLock:unlocked' && m.origin === 'https://mail.google.com' && m.tabId === 10),
    true,
  );
  const activeTimer = env.timers.find(t => !t.cleared);
  assert.ok(activeTimer);
  env.badgeCalls.length = 0;
  await activeTimer.fn();
  assert.equal(env.badgeCalls.some(c => c.tabId === 10 && (c.text === 'LOCK' || c.text === 'OPEN')), false);
});

test('siteLock:unlock handles split cancellation (face aborts on tab navigate/close & popup disconnect, ownerAuth survives) and updates session + tabs', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://mail.google.com/mail/u/1/' },
    ],
    nowMs: 500_000,
  });
  await env.controller.syncLockedSites();

  env.setManualNativeMode(true);

  // 1) face unlock from tab 10 cancels when tab navigates
  const faceNavPromise = env.sendRuntimeMessage(
    { type: 'siteLock:unlock', mode: 'face' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/mail/u/0/' }, frameId: 0, url: 'https://mail.google.com/mail/u/0/' },
  );
  await env.flushMicrotasks();
  const facePort1 = env.nativePorts.at(-1);
  assert.equal(facePort1.disconnected, false);
  await env.fireTabUpdated(10, { url: 'https://evil.example.com/' });
  const navResp = await faceNavPromise;
  assert.equal(navResp.ok, false);
  assert.equal(navResp.errorCode, 'cancelled');
  assert.equal(facePort1.disconnected, true);

  // Restore tab 10 URL and test face unlock from tab 10 cancels on tab close
  env.tabsList[0].url = 'https://mail.google.com/mail/u/0/';
  const faceClosePromise = env.sendRuntimeMessage(
    { type: 'siteLock:unlock', mode: 'face' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/mail/u/0/' }, frameId: 0, url: 'https://mail.google.com/mail/u/0/' },
  );
  await env.flushMicrotasks();
  const facePort2 = env.nativePorts.at(-1);
  await env.fireTabRemoved(10);
  const closeResp = await faceClosePromise;
  assert.equal(closeResp.ok, false);
  assert.equal(closeResp.errorCode, 'cancelled');
  assert.equal(facePort2.disconnected, true);

  // 2) face unlock from popup cancels on popup disconnect
  const popup1 = env.connectPopup();
  popup1.emitMessage({ type: 'popup:register', clientId: 'popup-face-1' });
  const popupFacePromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'face',
    origin: 'https://mail.google.com',
    clientId: 'popup-face-1',
  });
  await env.flushMicrotasks();
  const facePort3 = env.nativePorts.at(-1);
  popup1.disconnect();
  const popupFaceResp = await popupFacePromise;
  assert.equal(popupFaceResp.ok, false);
  assert.equal(popupFaceResp.errorCode, 'cancelled');
  assert.equal(facePort3.disconnected, true);

  // 3) ownerAuth unlock survives popup disconnect, persists lease, schedules alarms, and notifies open tabs
  const popup2 = env.connectPopup();
  popup2.emitMessage({ type: 'popup:register', clientId: 'popup-owner-1' });
  const ownerPromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'ownerAuth',
    origin: 'https://mail.google.com',
    clientId: 'popup-owner-1',
  });
  await env.flushMicrotasks();
  const ownerPort = env.nativePorts.at(-1);
  popup2.disconnect();
  assert.equal(ownerPort.disconnected, false);
  ownerPort.emitMessage({
    unlocked: true,
    origin: 'https://mail.google.com',
    lockEpoch: 'e1',
    verifiedFaceName: 'Mac Owner',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
  });
  const ownerResp = await ownerPromise;
  assert.equal(ownerResp.ok, true);
  assert.equal(ownerResp.unlocked, true);
  assert.equal(ownerResp.lease.origin, 'https://mail.google.com');
  assert.equal(ownerResp.lease.verifiedFaceName, 'Mac Owner');
  assert.ok(env.storage.session.siteLeases['https://mail.google.com']);
  assert.equal(env.alarms.get('gaze-lease-expiry').when, 800_000);
  assert.equal(env.alarms.has('gaze-epoch-check'), true);
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:unlocked' && m.tabId === 11), true);
  // ownerAuth flashes ✓ confirmation immediately and restores OPEN badge on open tabs after flash timer expires
  assert.equal(env.badgeCalls.filter(c => c.type === 'text').at(-1).text, '✓');
  const activeTimer = env.timers.find(t => !t.cleared);
  assert.ok(activeTimer);
  env.badgeCalls.length = 0;
  await activeTimer.fn();
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 11 && c.text === 'OPEN'));
});

test('siteLock message handlers enforce sender boundaries and siteLock:status checks leases accurately', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    nowMs: 100_000,
  });
  await env.controller.syncLockedSites();

  // Subframe cannot query status or unlock
  const subframeResp = await env.sendRuntimeMessage(
    { type: 'siteLock:status' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/' }, frameId: 1, url: 'https://tracker.example/' },
  );
  assert.equal(subframeResp.ok, false);

  // Content script cannot call privileged popup-only commands
  for (const type of ['siteLock:sync', 'siteLock:lockAll', 'siteLock:pendingPermissions']) {
    const blocked = await env.sendRuntimeMessage(
      { type },
      { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/' }, frameId: 0, url: 'https://mail.google.com/' },
    );
    assert.equal(blocked.ok, false, `${type} must reject tab senders`);
  }

  // Locked top-level tab initially gets locked: true
  const lockedStatus = await env.sendRuntimeMessage(
    { type: 'siteLock:status' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/mail/u/0/' }, frameId: 0, url: 'https://mail.google.com/mail/u/0/' },
  );
  assert.equal(lockedStatus.ok, true);
  assert.equal(lockedStatus.enabled, true);
  assert.equal(lockedStatus.locked, true);
  assert.equal(lockedStatus.lease, null);
  assert.equal(lockedStatus.lockEpoch, 'e1');
  assert.equal(lockedStatus.rulesRevision, 'r1');

  // After unlock, locked becomes false with active lease
  await env.controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes', nowMs: 100_000 });
  const unlockedStatus = await env.sendRuntimeMessage(
    { type: 'siteLock:status' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/mail/u/0/' }, frameId: 0, url: 'https://mail.google.com/mail/u/0/' },
  );
  assert.equal(unlockedStatus.ok, true);
  assert.equal(unlockedStatus.locked, false);
  assert.equal(unlockedStatus.lease.origin, 'https://mail.google.com');

  // Popup can query pendingPermissions and trigger siteLock:lockAll
  const pendingResp = await env.sendRuntimeMessage({ type: 'siteLock:pendingPermissions' });
  assert.equal(pendingResp.ok, true);
  assert.deepEqual(pendingResp.pendingPermissionHosts, []);

  const lockAllResp = await env.sendRuntimeMessage({ type: 'siteLock:lockAll' });
  assert.equal(lockAllResp.ok, true);
  assert.deepEqual(env.storage.session.siteLeases, {});
});

test('lockAllSites falls back to scripting.executeScript shield.js when an open locked tab has no active content-script listener', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://example.com/' },
    ],
    rejectSendMessageForTabIds: new Set([10]),
  });
  await env.controller.syncLockedSites();
  env.executedScripts.length = 0;
  await env.controller.lockAllSites();
  assert.deepEqual(env.executedScripts, [{ target: { tabId: 10 }, files: ['shield.js'] }]);
});

test('siteLock:unlock with everyTime scopes unlock message and badge to the unlocking tab only', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'everyTime' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://mail.google.com/mail/u/1/' },
    ],
  });
  await env.controller.syncLockedSites();
  env.sentTabMessages.length = 0;
  env.badgeCalls.length = 0;

  const resp = await env.sendRuntimeMessage(
    { type: 'siteLock:unlock', mode: 'face' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/mail/u/0/' }, frameId: 0, url: 'https://mail.google.com/mail/u/0/' },
  );
  assert.equal(resp.ok, true);
  assert.equal(resp.lease.key, 'https://mail.google.com#10');
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:unlocked' && m.tabId === 10), true);
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:unlocked' && m.tabId === 11), false);
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 10 && c.text === 'OPEN'));

  const status11 = await env.sendRuntimeMessage(
    { type: 'siteLock:status' },
    { tab: { id: 11, windowId: 1, url: 'https://mail.google.com/mail/u/1/' }, frameId: 0, url: 'https://mail.google.com/mail/u/1/' },
  );
  assert.equal(status11.locked, true);
});

test('mutateLockRule add registers dynamic script and shields already-open tabs immediately', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [],
    lockEnabled: false,
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
    ],
  });
  await env.controller.syncLockedSites();
  assert.deepEqual(env.registeredScripts, []);

  const resp = await env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-add-1',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com', relockPolicy: 'afterFiveMinutes' },
  });
  assert.equal(resp.ok, true);
  assert.equal(env.registeredScripts.length, 1);
  assert.equal(env.registeredScripts[0].id, 'gaze-shield-mail.google.com');
  assert.deepEqual(env.storage.session.lockedHosts, ['mail.google.com']);
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
});

test('badge updates prioritize LOCK/OPEN over hostIndex account counts and respect optional tabs permission', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    hasTabsPermission: false,
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
      { id: 11, windowId: 1, active: false, url: 'https://accounts.example.com/' },
    ],
  });

  await env.broker.seedHostIndex({
    salt: 's1',
    counts: {
      [await sha256Hex('s1:mail.google.com')]: 3,
      [await sha256Hex('s1:accounts.example.com')]: 2,
    },
  });

  await env.controller.syncLockedSites();

  // Locked tab shows LOCK even with 3 saved accounts and without optional 'tabs' permission; unlocked site is untouched
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 10 && c.text === 'LOCK'));
  assert.equal(env.badgeCalls.some(c => c.tabId === 11), false);

  // When optional 'tabs' permission is granted, non-locked tab shows '2' while locked tab keeps 'LOCK'
  env.badgeCalls.length = 0;
  env.setTabsGranted(true);
  await env.bg.syncActiveTabBadge();
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 10 && c.text === 'LOCK'));
  assert.ok(env.badgeCalls.some(c => c.type === 'text' && c.tabId === 11 && c.text === '2'));
});

test('concurrent lockAllSites / idle locked cancels popup face unlock and aborts stale ownerAuth / epoch / closed-tab unlocks', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
    ],
    nowMs: 500_000,
  });
  await env.controller.syncLockedSites();
  env.setManualNativeMode(true);

  // 1) Popup-initiated mode:'face' unlock is cancelled when lockAllSites() runs
  const popup = env.connectPopup();
  popup.emitMessage({ type: 'popup:register', clientId: 'popup-face-race' });
  const popupFacePromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'face',
    origin: 'https://mail.google.com',
    clientId: 'popup-face-race',
  });
  await env.flushMicrotasks();
  const facePort = env.nativePorts.at(-1);
  assert.equal(facePort.disconnected, false);

  await env.controller.lockAllSites();
  assert.equal(facePort.disconnected, true);
  const faceResp = await popupFacePromise;
  assert.equal(faceResp.ok, false);
  assert.equal(faceResp.errorCode, 'cancelled');
  assert.deepEqual(env.storage.session.siteLeases, {});

  // 2) In-flight ownerAuth raced by chrome.idle 'locked' aborts without creating a lease or unlocking tabs
  env.sentTabMessages.length = 0;
  const ownerRacePromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'ownerAuth',
    origin: 'https://mail.google.com',
  });
  await env.flushMicrotasks();
  const ownerPort1 = env.nativePorts.at(-1);
  await env.fireIdle('locked');
  ownerPort1.emitMessage({
    unlocked: true,
    origin: 'https://mail.google.com',
    lockEpoch: 'e1',
    verifiedFaceName: 'Mac Owner',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
  });
  const ownerRaceResp = await ownerRacePromise;
  assert.equal(ownerRaceResp.ok, false);
  assert.equal(ownerRaceResp.errorCode, 'cancelled');
  assert.deepEqual(env.storage.session.siteLeases, {});
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:unlocked'), false);

  // 3) In-flight ownerAuth with stale epoch (epoch bumped mid-prompt via lockEpoch) aborts without overwriting epoch
  const staleEpochPromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'ownerAuth',
    origin: 'https://mail.google.com',
  });
  await env.flushMicrotasks();
  const ownerPort2 = env.nativePorts.at(-1);
  env.setNativeState({ epoch: 'e2' });
  env.setManualNativeMode(false);
  await env.controller.syncLockedSites();
  assert.equal(env.storage.session.lockEpoch, 'e2');
  ownerPort2.emitMessage({
    unlocked: true,
    origin: 'https://mail.google.com',
    lockEpoch: 'e1',
    verifiedFaceName: 'Mac Owner',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
  });
  const staleEpochResp = await staleEpochPromise;
  assert.equal(staleEpochResp.ok, false);
  assert.equal(staleEpochResp.errorCode, 'cancelled');
  assert.equal(env.storage.session.lockEpoch, 'e2');
  assert.deepEqual(env.storage.session.siteLeases, {});

  // 4) In-flight ownerAuth for everyTime target tab closed mid-prompt aborts without persisting lease
  env.setNativeState({
    rules: [{ id: 'r1', host: 'mail.google.com', allowedFaceIDs: null, allowedFaceNames: [], relockPolicy: 'everyTime' }],
  });
  await env.controller.syncLockedSites();
  env.setManualNativeMode(true);
  const closedTabPromise = env.sendRuntimeMessage({
    type: 'siteLock:unlock',
    mode: 'ownerAuth',
    origin: 'https://mail.google.com',
    tabId: 10,
  });
  await env.flushMicrotasks();
  const ownerPort3 = env.nativePorts.at(-1);
  await env.fireTabRemoved(10);
  ownerPort3.emitMessage({
    unlocked: true,
    origin: 'https://mail.google.com',
    lockEpoch: 'e2',
    verifiedFaceName: 'Mac Owner',
    relockPolicy: 'everyTime',
    ttlSeconds: null,
  });
  const closedTabResp = await closedTabPromise;
  assert.equal(closedTabResp.ok, false);
  assert.equal(closedTabResp.errorCode, 'cancelled');
  assert.deepEqual(env.storage.session.siteLeases, {});
});

test('non-tab sender validation, tab origin spoofing rejection, and everyTime active-tab fallback', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    hasTabsPermission: true,
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'everyTime' }],
    openTabs: [
      { id: 10, windowId: 1, active: false, url: 'https://mail.google.com/mail/u/0/' },
      { id: 20, windowId: 1, active: true, url: 'https://other.example.com/' },
    ],
  });
  await env.controller.syncLockedSites();

  // Tab sender claiming message.origin different from sender.url is rejected
  const spoofedTabStatus = await env.controller.handleMessage(
    { type: 'siteLock:status', origin: 'https://mail.google.com' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/' }, frameId: 0, url: 'https://evil.com/' },
  );
  assert.equal(spoofedTabStatus.ok, false);
  assert.equal(spoofedTabStatus.errorCode, 'invalidOrigin');

  const spoofedTabUnlock = await env.controller.handleMessage(
    { type: 'siteLock:unlock', origin: 'https://mail.google.com', mode: 'face' },
    { tab: { id: 10, windowId: 1, url: 'https://mail.google.com/' }, frameId: 0, url: 'https://evil.com/' },
  );
  assert.equal(spoofedTabUnlock.ok, false);
  assert.equal(spoofedTabUnlock.errorCode, 'invalidOrigin');

  // Direct handleMessage calls with untrusted non-tab senders are rejected
  const untrustedSenders = [
    { id: 'untrusted-extension-id' },
    { id: 'hoheimnlobcbodibboojfkingiloblmf', url: 'https://attacker.example/exploit.html' },
    { id: 'hoheimnlobcbodibboojfkingiloblmf', origin: 'https://attacker.example' },
    { url: 'chrome-extension://otherextensionid/popup.html' },
  ];
  for (const badSender of untrustedSenders) {
    for (const msg of [
      { type: 'siteLock:status', origin: 'https://mail.google.com' },
      { type: 'siteLock:unlock', origin: 'https://mail.google.com', mode: 'ownerAuth' },
      { type: 'siteLock:sync' },
      { type: 'siteLock:lockAll' },
      { type: 'siteLock:pendingPermissions' },
    ]) {
      const res = await env.controller.handleMessage(msg, badSender);
      assert.equal(res.ok, false, `Expected rejection for ${msg.type} with ${JSON.stringify(badSender)}`);
    }
  }

  // Trusted extension non-tab sender succeeds
  const trustedSender = {
    id: 'hoheimnlobcbodibboojfkingiloblmf',
    url: 'chrome-extension://hoheimnlobcbodibboojfkingiloblmf/popup.html',
    origin: 'chrome-extension://hoheimnlobcbodibboojfkingiloblmf',
  };
  const trustedStatus = await env.controller.handleMessage(
    { type: 'siteLock:status', origin: 'https://mail.google.com' },
    trustedSender,
  );
  assert.equal(trustedStatus.ok, true);
  assert.equal(trustedStatus.locked, true);

  // Popup everyTime unlock without tabId refuses to bind lease to active tab of an unrelated origin
  const mismatchFallbackResp = await env.controller.handleMessage(
    { type: 'siteLock:unlock', origin: 'https://mail.google.com', mode: 'ownerAuth' },
    trustedSender,
  );
  assert.equal(mismatchFallbackResp.ok, false);
  assert.equal(mismatchFallbackResp.errorCode, 'validationFailed');
  assert.deepEqual(env.storage.session.siteLeases, {});
});

test('sendRelockToTab skips scripting.executeScript fallback when host permission is absent even with tabs permission granted', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: [],
    hasTabsPermission: true,
    nativeRules: [],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
    ],
    rejectSendMessageForTabIds: new Set([10]),
  });

  await env.controller.seedLease('https://mail.google.com', { lockEpoch: 'e1', relockPolicy: 'afterFiveMinutes' });
  await env.controller.lockAllSites();
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
  assert.deepEqual(env.executedScripts, []);
});

test('windows.onFocusChanged prunes already-expired timed leases and relocks open tabs even if alarm coalesced', async () => {
  const { controller, storage, alarms, nativeCalls, sentTabMessages, setNow, fireWindowFocusChanged } = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
    ],
    nowMs: 1_000_000,
  });

  await controller.syncLockedSites();
  await controller.seedLease('https://mail.google.com', {
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 1_000_000,
  });
  await controller.reconcileAlarms();
  assert.equal(alarms.has('gaze-lease-expiry'), true);
  assert.equal(alarms.has('gaze-epoch-check'), true);
  sentTabMessages.length = 0;
  nativeCalls.length = 0;

  // Jump past 5-minute TTL without firing chrome.alarms (simulating macOS sleep / alarm coalescing)
  setNow(1_300_001);
  await fireWindowFocusChanged(1);

  assert.deepEqual(storage.session.siteLeases, {});
  assert.equal(alarms.has('gaze-lease-expiry'), false);
  assert.equal(alarms.has('gaze-epoch-check'), false);
  assert.equal(sentTabMessages.some(m => m.type === 'siteLock:relock' && m.tabId === 10), true);
  assert.deepEqual(nativeCalls, []);
});

test('mutateLockRule success skips sendRelockForOrigins when Website Lock is disabled', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [],
    lockEnabled: false,
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://mail.google.com/mail/u/0/' },
    ],
  });
  env.setManualNativeMode(true);
  const popup = env.connectPopup();
  popup.emitMessage({ type: 'popup:register', clientId: 'popup-disabled-lock' });

  const mutatePromise = env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-add-disabled-1',
    clientId: 'popup-disabled-lock',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com' },
  });
  await env.flushMicrotasks();

  const nativePort = env.nativePorts.at(-1);
  nativePort.emitMessage({
    ok: true,
    action: 'add',
    origin: 'https://mail.google.com',
    enabled: false,
    lockEpoch: 'e1',
    rulesRevision: 'r2',
    rule: {
      id: 'rule-1',
      host: 'mail.google.com',
      allowedFaceIDs: null,
      allowedFaceNames: [],
      relockPolicy: 'afterFiveMinutes',
    },
  });
  await mutatePromise;
  await env.flushMicrotasks();

  assert.equal(env.storage.session.websiteLockEnabled, false);
  assert.equal(env.sentTabMessages.some(m => m.type === 'siteLock:relock'), false);
  assert.deepEqual(env.registeredScripts, []);
});

test('concurrent syncLockedSites calls coalesce into a single lockRules native host spawn', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
  });
  env.setManualNativeMode(true);
  let p1;
  let p2;
  let p3;
  try {
    p1 = env.controller.syncLockedSites();
    p2 = env.controller.syncLockedSites();
    p3 = env.controller.syncLockedSites();

    await env.flushMicrotasks();
    const lockRuleSpawns = env.nativeCalls.filter(r => r.command === 'lockRules');
    assert.equal(lockRuleSpawns.length, 1);

    env.nativePorts[0].emitMessage({
      enabled: true,
      lockEpoch: 'epoch-1',
      rulesRevision: 'rev-1',
      defaultRelockPolicy: 'everyTime',
      rules: [{ id: 'rule-1', host: 'mail.google.com', relockPolicy: 'everyTime' }],
    });
    await env.flushMicrotasks();
    assert.equal(env.nativeCalls.filter(r => r.command === 'lockRules').length, 1);

    const [r1, r2, r3] = await Promise.all([p1, p2, p3]);
    assert.deepEqual(r1, r2);
    assert.deepEqual(r2, r3);
  } finally {
    for (const p of [p1, p2, p3]) {
      p?.catch?.(() => {});
    }
    while (env.nativePorts.some(port => !port.disconnected)) {
      for (const port of env.nativePorts) {
        port.emitDisconnect('cleanup');
      }
      await env.flushMicrotasks();
    }
    await Promise.allSettled([p1, p2, p3].filter(Boolean));
  }
});

test('force sync or permission change arriving mid-sync triggers at most one follow-up sync', async () => {
  const env = mockLockWorkerEnv({
    nativeRules: [{ host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
  });
  env.setManualNativeMode(true);
  let p1;
  let pForce;
  let pNormal;
  try {
    p1 = env.controller.syncLockedSites();
    await env.flushMicrotasks();
    assert.equal(env.nativeCalls.filter(r => r.command === 'lockRules').length, 1);

    env.originsSet.add('https://mail.google.com/*');
    env.permissions.onAdded.emit({ origins: ['https://mail.google.com/*'] });
    env.permissions.onAdded.emit({ origins: ['https://other.example.com/*'] });
    pForce = env.controller.syncLockedSites({ force: true });
    pNormal = env.controller.syncLockedSites();
    await env.flushMicrotasks();
    assert.equal(env.nativeCalls.filter(r => r.command === 'lockRules').length, 1);

    env.nativePorts[0].emitMessage({
      enabled: true,
      lockEpoch: 'e1',
      rulesRevision: 'r1',
      defaultRelockPolicy: 'afterFiveMinutes',
      rules: [{ id: 'rule-1', host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    });
    await env.flushMicrotasks();
    assert.equal(env.nativeCalls.filter(r => r.command === 'lockRules').length, 2);

    env.nativePorts[1].emitMessage({
      enabled: true,
      lockEpoch: 'e1',
      rulesRevision: 'r1',
      defaultRelockPolicy: 'afterFiveMinutes',
      rules: [{ id: 'rule-1', host: 'mail.google.com', relockPolicy: 'afterFiveMinutes' }],
    });
    await env.flushMicrotasks();
    assert.equal(env.nativeCalls.filter(r => r.command === 'lockRules').length, 2);

    await Promise.all([p1, pForce, pNormal]);
    await env.controller.whenIdle();
    assert.equal(env.registeredScripts.length, 1);
  } finally {
    for (const p of [p1, pForce, pNormal]) {
      p?.catch?.(() => {});
    }
    while (env.nativePorts.some(port => !port.disconnected)) {
      for (const port of env.nativePorts) {
        port.emitDisconnect('cleanup');
      }
      await env.flushMicrotasks();
    }
    await Promise.allSettled([p1, pForce, pNormal].filter(Boolean));
  }
});

test('windows.onFocusChanged epoch debounce persists across controller restarts via storage.session', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://bank.example.com/*'],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [{ id: 10, windowId: 1, active: true, url: 'https://bank.example.com/' }],
    nowMs: 100_000,
  });

  await env.controller.syncLockedSites();
  await env.controller.seedLease('https://bank.example.com', {
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 100_000,
  });
  env.nativeCalls.length = 0;

  await env.fireWindowFocusChanged(1);
  await env.controller.whenIdle();
  assert.deepEqual(env.nativeCalls.map(r => r.command), ['lockEpoch']);
  assert.equal(env.storage.session.lastEpochCheckMs, 100_000);

  // Simulate MV3 service worker restart 2s later (< 5s debounce) sharing chrome.storage.session.
  env.advanceNow(2_000);
  const onFocusChanged2 = createEventTarget();
  const controller2 = backgroundModule.createLockController(
    { ...env.chromeApi, windows: { ...env.chromeApi.windows, onFocusChanged: onFocusChanged2 } },
    env.broker,
    { now: () => env.getNow() },
  );
  onFocusChanged2.emit(2);
  await env.flushMicrotasks();
  await controller2.whenIdle();
  assert.deepEqual(env.nativeCalls.map(r => r.command), ['lockEpoch']);

  // Advancing past 5s allows the restarted controller to check lockEpoch again and update session.
  env.advanceNow(3_000);
  onFocusChanged2.emit(1);
  await env.flushMicrotasks();
  await controller2.whenIdle();
  assert.deepEqual(env.nativeCalls.map(r => r.command), ['lockEpoch', 'lockEpoch']);
  assert.equal(env.storage.session.lastEpochCheckMs, 105_000);
});

test('post-mutate siteLock:sync within 500ms skips duplicate lockRules spawn and invalidates on permission change or expiry', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [],
    lockEnabled: true,
    nowMs: 200_000,
  });

  await env.controller.syncLockedSites();
  env.nativeCalls.length = 0;

  const addResp = await env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-mutate-add-1',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com' },
  });
  assert.equal(addResp.ok, true);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule']);

  // Within 500ms -> returns updated state from session without spawning lockRules
  env.advanceNow(200);
  const cachedSync = await env.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(cachedSync.ok, true);
  assert.equal(cachedSync.enabled, true);
  assert.deepEqual(cachedSync.lockedHosts, ['mail.google.com']);
  assert.equal(cachedSync.rules.length, 1);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule']);

  // Permission change invalidates the 500ms post-mutate window even before 500ms has elapsed
  env.advanceNow(100); // +300ms since add
  env.originsSet.add('https://bank.example.com/*');
  env.permissions.onAdded.emit({ origins: ['https://bank.example.com/*'] });
  await env.flushMicrotasks();
  await env.controller.whenIdle();
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule', 'lockRules']);

  const afterPermSync = await env.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(afterPermSync.ok, true);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule', 'lockRules', 'lockRules']);

  // Remove mutation also records post-mutate window, and expires cleanly at >= 500ms
  env.nativeCalls.length = 0;
  const removeResp = await env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-mutate-remove-1',
    request: { command: 'mutateLockRule', action: 'remove', origin: 'https://mail.google.com' },
  });
  assert.equal(removeResp.ok, true);

  env.advanceNow(100);
  const cachedAfterRemove = await env.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(cachedAfterRemove.ok, true);
  assert.deepEqual(cachedAfterRemove.lockedHosts, []);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule']);

  env.advanceNow(400); // +500ms since remove
  const expiredSync = await env.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(expiredSync.ok, true);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule', 'lockRules']);
});

function multiSiteEnvironment(count) {
  const hosts = Array.from({ length: count }, (_, i) => `site${i}.example.com`);
  const patterns = hosts.map(host => `https://${host}/*`);
  const env = mockLockWorkerEnv({
    grantedOrigins: patterns,
    nativeRules: hosts.map(host => ({ host, relockPolicy: 'onTabClose' })),
    openTabs: hosts.map((host, id) => ({ id, windowId: 1, url: `https://${host}/page` })),
  });
  const queries = [];
  const query = env.chromeApi.tabs.query;
  env.chromeApi.tabs.query = async info => {
    if (info.url) queries.push(info.url);
    return query(info);
  };
  return { env, queries, hosts, patterns };
}

test('multi-site lock and badge refresh each use one targeted tab query and route exact origins', async () => {
  const { env, queries, hosts, patterns } = multiSiteEnvironment(32);
  const query = env.chromeApi.tabs.query;
  env.chromeApi.tabs.query = async info => [
    ...(await query(info)).reverse(),
    { id: 100, url: 'https://other.example.com/' },
    { id: 101, url: 'https://site0.example.com:8443/' },
    { id: -1, url: 'https://site0.example.com/' },
  ];
  await env.controller.syncLockedSites();
  const relocks = env.sentTabMessages.filter(message => message.type === 'siteLock:relock');
  assert.deepEqual(relocks.map(({ tabId, origin }) => [tabId, origin]),
    hosts.map((host, id) => [id, `https://${host}`]));
  assert.equal(env.badgeCalls.filter(c => c.type === 'text' && c.text === 'LOCK').length, hosts.length);
  assert.equal(queries.length, 2);
  assert.deepEqual(queries, [patterns, patterns]);
});

test('relock fallback skips a tab that navigated away after the batch query', async () => {
  const { env } = multiSiteEnvironment(2);
  env.originsSet.add('https://*/*');
  const send = env.chromeApi.tabs.sendMessage;
  env.chromeApi.tabs.sendMessage = async (id, message) => {
    if (id === 0) {
      env.tabsList[1].url = 'https://unrelated.example.com/';
      return send(id, message);
    }
    throw new Error('No listener on the new page');
  };
  await env.controller.syncLockedSites();
  assert.deepEqual(env.executedScripts, []);
});

test('tab removal checks all onTabClose sites once and keeps leases with remaining tabs', async () => {
  const { env, queries, hosts, patterns } = multiSiteEnvironment(32);
  for (const host of hosts) {
    await env.controller.seedLease(`https://${host}`, { relockPolicy: 'onTabClose' });
  }
  await env.controller.seedLease('https://extra.example.com', { relockPolicy: 'everyTime', tabId: 0 });
  env.tabsList.push({ id: 99, windowId: 1, url: 'https://site1.example.com/another' });
  await env.fireTabRemoved(0);
  assert.deepEqual(Object.keys(env.sessionData.siteLeases), hosts.slice(1).map(host => `https://${host}`));
  assert.equal(queries.length, 1);
  assert.deepEqual(queries[0], patterns);
});

test('unavailable or ambiguous batch results retry individual origin queries before relocking', async () => {
  for (const failure of ['rejected', 'hidden']) {
    const { env, hosts } = multiSiteEnvironment(2);
    const query = env.chromeApi.tabs.query;
    let batches = 0;
    env.chromeApi.tabs.query = async info => {
      if (!Array.isArray(info.url)) return query(info);
      batches++;
      if (failure === 'rejected') throw new Error('batch failed');
      return [{ id: 0 }, { id: 1 }];
    };
    await env.controller.syncLockedSites();
    assert.deepEqual(env.sentTabMessages.map(({ tabId, origin }) => [tabId, origin]),
      hosts.map((host, id) => [id, `https://${host}`]));
    assert.equal(batches, 2);
  }
});

test('refreshLockedTabBadges reuses stateSnapshot and skips getFocusContext when no everyTime leases exist', async () => {
  const env = mockLockWorkerEnv({
    hasTabsPermission: true,
    grantedOrigins: ['https://bank.example.com/*'],
    openTabs: [
      { id: 10, windowId: 1, url: 'https://bank.example.com/a', active: true },
      { id: 11, windowId: 1, url: 'https://bank.example.com/b', active: false },
    ],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
  });
  await env.controller.syncLockedSites();
  env.badgeCalls.length = 0;

  let sessionGetCalls = 0;
  let lastFocusedCalls = 0;
  const origGet = env.chromeApi.storage.session.get;
  env.chromeApi.storage.session.get = async (...args) => {
    sessionGetCalls += 1;
    return origGet(...args);
  };
  const origFocused = env.chromeApi.windows.getLastFocused;
  env.chromeApi.windows.getLastFocused = async (...args) => {
    lastFocusedCalls += 1;
    return origFocused(...args);
  };

  await env.controller.refreshLockedTabBadges();
  assert.equal(sessionGetCalls, 1);
  assert.equal(lastFocusedCalls, 0);
  assert.equal(env.badgeCalls.filter(c => c.type === 'text' && c.text === 'LOCK').length, 2);
});

test('tabs.onActivated and windows.onFocusChanged skip focus queries and extra session reads when no everyTime leases exist', async () => {
  const env = mockLockWorkerEnv({
    hasTabsPermission: true,
    grantedOrigins: ['https://bank.example.com/*'],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
    openTabs: [
      { id: 10, windowId: 1, active: true, url: 'https://bank.example.com/a' },
      { id: 11, windowId: 1, active: false, url: 'https://bank.example.com/b' },
    ],
    nowMs: 100_000,
  });

  await env.controller.syncLockedSites();
  await env.controller.seedLease('https://bank.example.com', {
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 100_000,
  });
  // Prime tabs permission cache and focus epoch debounce
  await env.fireWindowFocusChanged(1);
  await env.controller.whenIdle();
  await env.bg.syncActiveTabBadge();

  let sessionGetCalls = 0;
  let lastFocusedCalls = 0;
  let tabsQueryCalls = 0;
  let permContainsCalls = 0;
  const origGet = env.chromeApi.storage.session.get;
  env.chromeApi.storage.session.get = async (...args) => {
    sessionGetCalls += 1;
    return origGet(...args);
  };
  const origFocused = env.chromeApi.windows.getLastFocused;
  env.chromeApi.windows.getLastFocused = async (...args) => {
    lastFocusedCalls += 1;
    return origFocused(...args);
  };
  const origQuery = env.chromeApi.tabs.query;
  env.chromeApi.tabs.query = async (...args) => {
    tabsQueryCalls += 1;
    return origQuery(...args);
  };
  const origContains = env.chromeApi.permissions.contains;
  env.chromeApi.permissions.contains = async (...args) => {
    permContainsCalls += 1;
    return origContains(...args);
  };

  // Switch active tab with no everyTime leases -> no getLastFocused, no tabs.query, cached tabs permission
  await env.fireTabActivated(11, 1);
  await env.controller.whenIdle();
  assert.equal(lastFocusedCalls, 0);
  assert.equal(tabsQueryCalls, 0);
  assert.equal(permContainsCalls, 0);
  assert.equal(sessionGetCalls, 2);

  // Window focus change within 5s debounce with no everyTime leases -> 1 session read, 0 tabs.query, 0 getLastFocused
  sessionGetCalls = 0;
  env.advanceNow(1_000);
  await env.fireWindowFocusChanged(2);
  await env.controller.whenIdle();
  assert.equal(lastFocusedCalls, 0);
  assert.equal(tabsQueryCalls, 0);
  assert.equal(sessionGetCalls, 1);
});

test('mutateLockRule add from websiteLockEnabled false or undefined does not arm 500ms siteLock:sync short-circuit', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://bank.example.com/*', 'https://mail.google.com/*'],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
    lockEnabled: false,
    nowMs: 200_000,
  });

  await env.controller.syncLockedSites();
  assert.equal(env.sessionData.websiteLockEnabled, false);
  assert.deepEqual(env.sessionData.lockedHosts, []);
  assert.equal(env.registeredScripts.length, 0);
  env.nativeCalls.length = 0;

  const addResp = await env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-mutate-dormant-add-1',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com' },
  });
  assert.equal(addResp.ok, true);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule']);

  env.advanceNow(100);
  const syncResp = await env.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(syncResp.ok, true);
  assert.equal(syncResp.enabled, true);
  assert.deepEqual(env.nativeCalls.map(c => c.command), ['mutateLockRule', 'lockRules']);
  assert.deepEqual(syncResp.lockedHosts, ['bank.example.com', 'mail.google.com']);
  assert.deepEqual(syncResp.rules.map(r => r.host), ['bank.example.com', 'mail.google.com']);
  assert.deepEqual(
    env.registeredScripts.map(s => s.id).sort(),
    ['gaze-shield-bank.example.com', 'gaze-shield-mail.google.com'],
  );

  // Cold session (websiteLockEnabled === undefined) also avoids short-circuiting so dormant rules sync
  const coldEnv = mockLockWorkerEnv({
    grantedOrigins: ['https://bank.example.com/*', 'https://mail.google.com/*'],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
    lockEnabled: true,
    nowMs: 200_000,
  });
  assert.equal(coldEnv.sessionData.websiteLockEnabled, undefined);

  const coldAddResp = await coldEnv.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-mutate-cold-add-1',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com' },
  });
  assert.equal(coldAddResp.ok, true);

  coldEnv.advanceNow(100);
  const coldSyncResp = await coldEnv.sendRuntimeMessage({ type: 'siteLock:sync' });
  assert.equal(coldSyncResp.ok, true);
  assert.equal(coldSyncResp.enabled, true);
  assert.deepEqual(coldEnv.nativeCalls.map(c => c.command), ['mutateLockRule', 'lockRules']);
  assert.deepEqual(coldSyncResp.lockedHosts, ['bank.example.com', 'mail.google.com']);
  assert.deepEqual(
    coldEnv.registeredScripts.map(s => s.id).sort(),
    ['gaze-shield-bank.example.com', 'gaze-shield-mail.google.com'],
  );
});

test('siteLock:sync re-checks short-circuit state after readLockSession and falls through on mid-read invalidation', async () => {
  const env = mockLockWorkerEnv({
    grantedOrigins: ['https://mail.google.com/*'],
    nativeRules: [{ host: 'bank.example.com', relockPolicy: 'afterFiveMinutes' }],
    lockEnabled: true,
    nowMs: 200_000,
  });

  await env.controller.syncLockedSites();
  const addResp = await env.sendRuntimeMessage({
    type: 'native:request',
    requestId: 'req-mutate-toctou-1',
    request: { command: 'mutateLockRule', action: 'add', origin: 'https://mail.google.com' },
  });
  assert.equal(addResp.ok, true);
  assert.deepEqual(env.sessionData.pendingPermissionHosts, ['bank.example.com']);

  env.nativeCalls.length = 0;
  env.advanceNow(100);

  const origGet = env.chromeApi.storage.session.get;
  const getEntered = createDeferred();
  const releaseGet = createDeferred();
  let interceptNextGet = true;
  env.chromeApi.storage.session.get = async (...args) => {
    if (interceptNextGet) {
      interceptNextGet = false;
      getEntered.resolve();
      const snapshot = await origGet(...args);
      await releaseGet.promise;
      return snapshot;
    }
    return origGet(...args);
  };

  try {
    const syncPromise = env.sendRuntimeMessage({ type: 'siteLock:sync' });
    await getEntered.promise;

    env.originsSet.add('https://bank.example.com/*');
    env.permissions.onAdded.emit({ origins: ['https://bank.example.com/*'] });

    releaseGet.resolve();
    const syncResp = await syncPromise;
    await env.controller.whenIdle();

    assert.equal(syncResp.ok, true);
    assert.equal(syncResp.enabled, true);
    assert.deepEqual(syncResp.pendingPermissionHosts, []);
    assert.deepEqual(syncResp.lockedHosts, ['bank.example.com', 'mail.google.com']);
    assert.equal(env.nativeCalls.filter(c => c.command === 'lockRules').length, 1);
    assert.equal(
      env.registeredScripts.some(s => s.id === 'gaze-shield-bank.example.com'),
      true,
    );
  } finally {
    releaseGet.resolve();
    env.chromeApi.storage.session.get = origGet;
  }
});
