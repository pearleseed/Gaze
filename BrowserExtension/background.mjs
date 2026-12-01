import { siteOrigin } from './domains.mjs';

const NATIVE_HOST_NAME = 'com.pearleseed.gaze';
const SUCCESS_BADGE_MS = 4000;
const ERROR_BADGE_MS = 6000;

export async function sha256Hex(input) {
  const bytes = new TextEncoder().encode(String(input ?? ''));
  const digest = await globalThis.crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), byte => byte.toString(16).padStart(2, '0')).join('');
}

export function survivesPopupDisconnect(request) {
  if (!request || typeof request !== 'object') return false;
  if (request.command === 'save' || request.command === 'mutateLockRule') return true;
  if (request.command === 'unlockSite' && request.mode === 'ownerAuth') return true;
  return false;
}

export function isPopupBoundCommand(request) {
  return !survivesPopupDisconnect(request);
}

function normalizeHost(hostOrOrigin) {
  if (typeof hostOrOrigin !== 'string') return null;
  const trimmed = hostOrOrigin.trim();
  if (!trimmed) return null;
  const origin = siteOrigin(trimmed.includes('://') ? trimmed : `https://${trimmed}`);
  return origin ? origin.slice('https://'.length) : null;
}

function makeNativeError(message, errorCode = 'internalError', settingsTarget = null) {
  const err = new Error(message || 'Gaze request failed.');
  err.errorCode = errorCode;
  err.settingsTarget = settingsTarget ?? null;
  return err;
}

function generateId() {
  if (typeof globalThis.crypto?.randomUUID === 'function') {
    return globalThis.crypto.randomUUID();
  }
  return `req-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

function formatActionSuccess(request, response) {
  const host = normalizeHost(request?.origin) || response?.account?.host || 'this website';
  switch (request?.command) {
    case 'save': {
      const username = response?.account?.username || request?.username || 'account';
      return request?.replaceAccountID
        ? `Updated ${username} for ${host}.`
        : `Saved ${username} for ${host}.`;
    }
    case 'mutateLockRule':
      if (request?.action === 'remove') return `Removed Website Lock for ${host}.`;
      if (request?.action === 'update') return `Updated Website Lock for ${host}.`;
      return `Locked ${host} with Gaze.`;
    case 'unlockSite':
      return `Unlocked ${host}.`;
    default:
      return 'Action completed.';
  }
}

export function createNativeBroker(runtime, storage, action, options = {}) {
  const {
    hostName = NATIVE_HOST_NAME,
    permissions = null,
    tabs = null,
    onFlashEnded = null,
    now = () => Date.now(),
    setTimer = (fn, delay) => {
      const id = globalThis.setTimeout(fn, delay);
      id?.unref?.();
      return id;
    },
    clearTimer = id => globalThis.clearTimeout(id),
  } = options;

  const activeRequests = new Map();
  const popupPorts = new Set();
  const popupPortsByClientId = new Map();
  const popupCancelCallbacks = new Map();
  const perTabBadgeTabIds = new Set();

  let cachedHostIndex = null;
  let flashTimer = null;
  let flashGeneration = 0;

  function registerPopupPort(port) {
    if (!port || popupPorts.has(port)) return;
    popupPorts.add(port);
    popupCancelCallbacks.set(port, new Set());

    const onMessage = message => {
      if (message?.type === 'popup:register' && typeof message.clientId === 'string' && message.clientId) {
        popupPortsByClientId.set(message.clientId, port);
        try {
          port.postMessage?.({ type: 'popup:ready', clientId: message.clientId });
        } catch {
          // Port may already be closing.
        }
      }
    };

    const onDisconnect = () => {
      port.onMessage?.removeListener?.(onMessage);
      port.onDisconnect?.removeListener?.(onDisconnect);
      popupPorts.delete(port);
      for (const [clientId, mappedPort] of popupPortsByClientId.entries()) {
        if (mappedPort === port) popupPortsByClientId.delete(clientId);
      }
      const callbacks = popupCancelCallbacks.get(port);
      popupCancelCallbacks.delete(port);
      if (callbacks) {
        for (const cancelFn of [...callbacks]) {
          cancelFn();
        }
      }
    };

    port.onMessage?.addListener?.(onMessage);
    port.onDisconnect?.addListener?.(onDisconnect);
  }

  if (runtime?.onConnect?.addListener) {
    runtime.onConnect.addListener(port => {
      if (port?.name === 'gaze-popup') {
        registerPopupPort(port);
      }
    });
  }

  async function hasTabsPermission() {
    if (!permissions?.contains) return false;
    try {
      return Boolean(await permissions.contains({ permissions: ['tabs'] }));
    } catch {
      return false;
    }
  }

  async function clearTabOverride(tabId) {
    if (typeof tabId !== 'number') return;
    perTabBadgeTabIds.delete(tabId);
    try {
      await action?.setBadgeText?.({ text: null, tabId });
    } catch {
      // Ignore badge errors for closed tabs.
    }
  }

  function forgetTabBadge(tabId) {
    if (typeof tabId === 'number') {
      perTabBadgeTabIds.delete(tabId);
    }
  }

  async function setTabBadge(tabId, count) {
    if (typeof tabId !== 'number') return;
    if (isFlashActive()) return;
    if (count > 0) {
      perTabBadgeTabIds.add(tabId);
      try {
        await action?.setBadgeBackgroundColor?.({ color: '#2563eb', tabId });
        await action?.setBadgeText?.({ text: String(count), tabId });
      } catch {
        // Ignore badge errors for closed tabs.
      }
    } else {
      await clearTabOverride(tabId);
    }
  }

  async function clearAllTabOverrides({ extraTabIds = [] } = {}) {
    const ids = new Set(perTabBadgeTabIds);
    for (const id of extraTabIds) {
      if (typeof id === 'number') ids.add(id);
    }
    if (tabs?.query && (ids.size > 0 || await hasTabsPermission())) {
      try {
        const queried = await tabs.query({});
        for (const tab of queried ?? []) {
          if (typeof tab?.id === 'number') ids.add(tab.id);
        }
      } catch {
        // Ignore tab query failures.
      }
    }
    for (const tabId of ids) {
      await clearTabOverride(tabId);
    }
  }

  async function flashBadge(ok, durationMs) {
    flashGeneration += 1;
    const myGeneration = flashGeneration;
    if (flashTimer !== null) {
      clearTimer(flashTimer);
      flashTimer = null;
    }

    const text = ok ? '✓' : '!';
    const color = ok ? '#16a34a' : '#d97706';

    await clearAllTabOverrides();

    try {
      await action?.setBadgeBackgroundColor?.({ color });
      await action?.setBadgeTextColor?.({ color: '#ffffff' });
      await action?.setBadgeText?.({ text });
    } catch {
      // Ignore badge failures in restricted environments.
    }

    flashTimer = setTimer(async () => {
      if (myGeneration !== flashGeneration) return;
      flashTimer = null;
      try {
        await action?.setBadgeText?.({ text: '' });
      } catch {
        // Ignore badge reset failures.
      }
      if (typeof onFlashEnded === 'function') {
        try {
          await onFlashEnded();
        } catch {
          // Best-effort badge refresh.
        }
      }
    }, durationMs);
  }

  async function recordLastActionResult(request, { ok, response = null, error = null }) {
    const lastActionResult = ok
      ? {
          ok: true,
          command: request.command,
          origin: request.origin ?? null,
          message: formatActionSuccess(request, response),
          account: response?.account ?? null,
          timestamp: now(),
        }
      : {
          ok: false,
          command: request.command,
          origin: request.origin ?? null,
          error: error?.message || 'The action could not be completed.',
          errorCode: error?.errorCode ?? 'internalError',
          settingsTarget: error?.settingsTarget ?? null,
          timestamp: now(),
        };

    await storage?.session?.set?.({ lastActionResult });
    await flashBadge(ok, ok ? SUCCESS_BADGE_MS : ERROR_BADGE_MS);
  }

  async function seedHostIndex(hostIndex) {
    cachedHostIndex = {
      salt: typeof hostIndex?.salt === 'string' ? hostIndex.salt : '',
      revision: hostIndex?.revision ?? null,
      counts: hostIndex?.counts && typeof hostIndex.counts === 'object' ? { ...hostIndex.counts } : {},
    };
    await storage?.session?.set?.({ hostIndex: cachedHostIndex });
    return cachedHostIndex;
  }

  async function getHostIndex() {
    if (cachedHostIndex) return cachedHostIndex;
    const stored = await storage?.session?.get?.('hostIndex');
    if (stored?.hostIndex) {
      cachedHostIndex = stored.hostIndex;
      return cachedHostIndex;
    }
    return null;
  }

  async function lookupHostCount(hostOrOrigin) {
    const host = normalizeHost(hostOrOrigin);
    if (!host) return 0;
    const index = await getHostIndex();
    if (!index?.salt || !index?.counts) return 0;
    const digest = await sha256Hex(`${index.salt}:${host}`);
    const count = index.counts[digest];
    return typeof count === 'number' && Number.isFinite(count) ? count : 0;
  }

  async function refreshHostIndex({ origin = null, force = false } = {}) {
    if (!force && permissions?.contains) {
      const granted = await permissions.contains({ permissions: ['tabs'] });
      if (!granted) {
        cachedHostIndex = null;
        await storage?.session?.remove?.('hostIndex');
        return { enabled: false, count: 0 };
      }
    }
    const response = await send({ command: 'hostIndex' });
    await seedHostIndex(response);
    const count = origin ? await lookupHostCount(origin) : 0;
    return {
      enabled: true,
      count,
      revision: response?.revision ?? null,
    };
  }

  function send(request, sendOptions = {}) {
    if (!request || typeof request !== 'object' || typeof request.command !== 'string') {
      return Promise.reject(makeNativeError('Invalid browser request.', 'validationFailed', null));
    }

    const requestId = sendOptions.requestId || generateId();
    const clientId = typeof sendOptions.clientId === 'string' ? sendOptions.clientId : null;
    const popupPort = sendOptions.popupPort ?? (clientId ? popupPortsByClientId.get(clientId) ?? null : null);
    const survives = survivesPopupDisconnect(request);

    if (!survives) {
      if ((clientId && !popupPort) || popupPort?.disconnected) {
        return Promise.reject(makeNativeError('Face verification was cancelled.', 'cancelled', null));
      }
    }

    return new Promise((resolve, reject) => {
      let nativePort;
      try {
        nativePort = runtime.connectNative(hostName);
      } catch (error) {
        const failure = makeNativeError(
          error?.message || 'Gaze is unavailable. Check Browser Connection in Gaze Settings.',
          'hostUnregistered',
          { pane: 'security', section: 'browserConnectionSection' },
        );
        if (survives) {
          void recordLastActionResult(request, { ok: false, error: failure }).finally(() => reject(failure));
        } else {
          reject(failure);
        }
        return;
      }

      let settled = false;
      let directPopupDisconnectListener = null;

      function cleanup() {
        activeRequests.delete(requestId);
        nativePort.onMessage?.removeListener?.(onNativeMessage);
        nativePort.onDisconnect?.removeListener?.(onNativeDisconnect);
        if (popupPort) {
          popupCancelCallbacks.get(popupPort)?.delete(cancelFromDisconnect);
          if (directPopupDisconnectListener) {
            popupPort.onDisconnect?.removeListener?.(directPopupDisconnectListener);
          }
        }
      }

      function settleReject(error) {
        if (settled) return;
        settled = true;
        cleanup();
        try {
          nativePort.disconnect?.();
        } catch {
          // Already disconnected.
        }
        reject(error);
      }

      function settleResolve(value) {
        if (settled) return;
        settled = true;
        cleanup();
        try {
          nativePort.disconnect?.();
        } catch {
          // Already disconnected.
        }
        resolve(value);
      }

      function cancelFromDisconnect() {
        settleReject(makeNativeError('Face verification was cancelled.', 'cancelled', null));
      }

      async function onNativeMessage(response) {
        if (settled) return;
        settled = true;
        cleanup();
        try {
          nativePort.disconnect?.();
        } catch {
          // Already disconnected.
        }

        if (!response || typeof response !== 'object') {
          const failure = makeNativeError('Received an empty response from Gaze.', 'internalError', null);
          if (survives) {
            try {
              await recordLastActionResult(request, { ok: false, error: failure });
            } catch {
              // Ignore session storage errors.
            }
          }
          reject(failure);
          return;
        }

        if (response.error) {
          const failure = makeNativeError(
            response.error,
            response.errorCode || 'internalError',
            response.settingsTarget ?? null,
          );
          if (survives) {
            try {
              await recordLastActionResult(request, { ok: false, error: failure });
            } catch {
              // Ignore session storage errors.
            }
          }
          reject(failure);
          return;
        }

        if (survives) {
          try {
            await recordLastActionResult(request, { ok: true, response });
          } catch {
            // Ignore session storage errors.
          }
          if (request.command === 'save') {
            void shouldRefreshHostIndex().then(shouldRefresh => {
              if (shouldRefresh) {
                return refreshHostIndex({ force: true }).catch(() => {});
              }
            });
          }
        }

        resolve(response);
      }

      async function onNativeDisconnect() {
        if (settled) return;
        settled = true;
        cleanup();
        const lastErrorMessage = runtime.lastError?.message || '';
        const missingHost = /not found|not installed|forbidden|access/i.test(lastErrorMessage);
        const failure = makeNativeError(
          'Gaze is unavailable. Check Browser Connection in Gaze Settings.',
          missingHost ? 'hostUnregistered' : 'temporarilyUnavailable',
          { pane: 'security', section: 'browserConnectionSection' },
        );
        if (survives) {
          try {
            await recordLastActionResult(request, { ok: false, error: failure });
          } catch {
            // Ignore session storage errors.
          }
        }
        reject(failure);
      }

      activeRequests.set(requestId, {
        request,
        nativePort,
        cancel: cancelFromDisconnect,
      });

      if (!survives && popupPort) {
        if (popupCancelCallbacks.has(popupPort)) {
          popupCancelCallbacks.get(popupPort).add(cancelFromDisconnect);
        } else if (popupPort.onDisconnect?.addListener) {
          directPopupDisconnectListener = cancelFromDisconnect;
          popupPort.onDisconnect.addListener(directPopupDisconnectListener);
        }
      }

      nativePort.onMessage?.addListener?.(onNativeMessage);
      nativePort.onDisconnect?.addListener?.(onNativeDisconnect);

      try {
        nativePort.postMessage({ protocolVersion: 2, ...request });
      } catch (error) {
        const failure = makeNativeError(
          error?.message || 'Failed to send request to Gaze.',
          'temporarilyUnavailable',
          { pane: 'security', section: 'browserConnectionSection' },
        );
        settleReject(failure);
      }
    });
  }

  async function shouldRefreshHostIndex() {
    if (cachedHostIndex) return true;
    if (permissions?.contains) {
      try {
        if (await permissions.contains({ permissions: ['tabs'] })) return true;
      } catch {
        return false;
      }
    }
    const existing = await getHostIndex();
    return Boolean(existing);
  }

  function cancel(requestId) {
    const entry = activeRequests.get(requestId);
    if (!entry) return false;
    entry.cancel();
    return true;
  }

  async function clearLastActionResult() {
    await storage?.session?.remove?.('lastActionResult');
  }

  async function getLastActionResult({ clear = false } = {}) {
    const stored = await storage?.session?.get?.('lastActionResult');
    const result = stored?.lastActionResult ?? null;
    if (clear) {
      await clearLastActionResult();
    }
    return result;
  }

  async function handleMessage(message, sender = null) {
    if (sender?.tab) {
      return {
        ok: false,
        error: 'This operation is only allowed from the Gaze popup.',
        errorCode: 'validationFailed',
        settingsTarget: null,
      };
    }

    switch (message?.type) {
      case 'native:request': {
        try {
          const data = await send(message.request, {
            requestId: message.requestId,
            clientId: message.clientId,
          });
          return { ok: true, data };
        } catch (error) {
          return {
            ok: false,
            error: error?.message || 'Gaze request failed.',
            errorCode: error?.errorCode || 'internalError',
            settingsTarget: error?.settingsTarget ?? null,
          };
        }
      }
      case 'native:cancel': {
        const cancelled = cancel(message.requestId);
        return { ok: true, cancelled };
      }
      case 'status:lastActionResult': {
        const lastActionResult = await getLastActionResult({ clear: Boolean(message.clear) });
        return { ok: true, lastActionResult };
      }
      case 'badge:refreshHostIndex': {
        if (message.enabled === false) {
          cachedHostIndex = null;
          await storage?.session?.remove?.('hostIndex');
          await clearAllTabOverrides({
            extraTabIds: typeof message.tabId === 'number' ? [message.tabId] : [],
          });
          if (!isFlashActive()) {
            await action?.setBadgeText?.({ text: '' });
          }
          return { ok: true, enabled: false, count: 0 };
        }
        try {
          const result = await refreshHostIndex({
            origin: message.origin ?? null,
            force: Boolean(message.force),
          });
          if (typeof message.tabId === 'number') {
            if (result.enabled) {
              await setTabBadge(message.tabId, result.count);
            } else {
              await clearTabOverride(message.tabId);
            }
          }
          return { ok: true, ...result };
        } catch (error) {
          return {
            ok: false,
            error: error?.message || 'Could not refresh account badge index.',
            errorCode: error?.errorCode || 'internalError',
            settingsTarget: error?.settingsTarget ?? null,
          };
        }
      }
      default:
        return null;
    }
  }

  function isFlashActive() {
    return flashTimer !== null;
  }

  return {
    send,
    cancel,
    seedHostIndex,
    lookupHostCount,
    refreshHostIndex,
    getLastActionResult,
    clearLastActionResult,
    setTabBadge,
    clearTabOverride,
    forgetTabBadge,
    handleMessage,
    isFlashActive,
  };
}

export function initBackground(chromeApi, options = {}) {
  let broker = null;

  async function updateBadgeForTab(tab) {
    if (!broker || broker.isFlashActive()) return;
    if (!tab || typeof tab.id !== 'number') return;

    let hasTabs = false;
    try {
      hasTabs = await chromeApi.permissions.contains({ permissions: ['tabs'] });
    } catch {
      hasTabs = false;
    }

    if (!hasTabs) {
      return;
    }

    const origin = siteOrigin(tab.url);
    if (!origin) {
      if (!broker.isFlashActive()) {
        await broker.clearTabOverride(tab.id);
      }
      return;
    }

    const stored = await chromeApi.storage.session.get('hostIndex').catch(() => ({}));
    if (!stored?.hostIndex) {
      try {
        await broker.refreshHostIndex({ origin });
      } catch {
        return;
      }
    }

    const count = await broker.lookupHostCount(origin);
    if (broker.isFlashActive()) return;
    await broker.setTabBadge(tab.id, count);
  }

  async function syncActiveTabBadge() {
    try {
      const hasTabs = await chromeApi.permissions.contains({ permissions: ['tabs'] });
      if (!hasTabs) return;
      const openTabs = await chromeApi.tabs.query({});
      for (const tab of openTabs ?? []) {
        if (broker?.isFlashActive()) return;
        await updateBadgeForTab(tab);
      }
    } catch {
      // Ignore if tabs cannot be queried.
    }
  }

  broker = createNativeBroker(chromeApi.runtime, chromeApi.storage, chromeApi.action, {
    permissions: chromeApi.permissions,
    tabs: chromeApi.tabs,
    onFlashEnded: syncActiveTabBadge,
    ...options,
  });

  chromeApi.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender?.id && sender.id !== chromeApi.runtime.id) return false;
    broker.handleMessage(message, sender).then(
      response => sendResponse(response),
      error => sendResponse({
        ok: false,
        error: error?.message || 'Unexpected error.',
        errorCode: error?.errorCode || 'internalError',
        settingsTarget: error?.settingsTarget ?? null,
      }),
    );
    return true;
  });

  chromeApi.tabs?.onActivated?.addListener?.(activeInfo => {
    void (async () => {
      const hasTabs = await chromeApi.permissions?.contains?.({ permissions: ['tabs'] }).catch(() => false);
      if (!hasTabs) return;
      const tab = await chromeApi.tabs.get(activeInfo.tabId);
      await updateBadgeForTab(tab);
    })().catch(() => {});
  });

  chromeApi.tabs?.onUpdated?.addListener?.((tabId, changeInfo, tab) => {
    if (changeInfo.url || changeInfo.status === 'complete') {
      void updateBadgeForTab(tab).catch(() => {});
    }
  });

  chromeApi.tabs?.onRemoved?.addListener?.(tabId => {
    broker.forgetTabBadge(tabId);
  });

  chromeApi.permissions?.onAdded?.addListener?.(() => {
    void syncActiveTabBadge();
  });

  chromeApi.permissions?.onRemoved?.addListener?.(removed => {
    if (removed?.permissions?.includes('tabs')) {
      void broker.handleMessage({ type: 'badge:refreshHostIndex', enabled: false });
    }
  });

  // Task 11: attach createLockController(chromeApi, broker) here for Website Lock & Boss Key.
  return { broker, updateBadgeForTab, syncActiveTabBadge };
}

if (
  typeof globalThis.chrome !== 'undefined'
  && globalThis.chrome?.runtime?.connectNative
  && globalThis.chrome?.storage?.session
  && globalThis.chrome?.action
) {
  initBackground(globalThis.chrome);
}
