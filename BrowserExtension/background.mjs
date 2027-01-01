import { siteOrigin } from './domains.mjs';
import {
  computeBadgeState,
  createLease,
  isLeaseActive,
  leasesToRevokeOnFocusChange,
  leasesToRevokeOnTabClose,
  nextExpiryMs,
  originPattern,
} from './lock_state.mjs';

const NATIVE_HOST_NAME = 'com.pearleseed.gaze';
const SUCCESS_BADGE_MS = 4000;
const ERROR_BADGE_MS = 6000;
const BOSS_KEY_BADGE_MS = 2000;
const WINDOW_ID_NONE = -1;
const LEASE_EXPIRY_ALARM = 'gaze-lease-expiry';
const EPOCH_CHECK_ALARM = 'gaze-epoch-check';
const EPOCH_CHECK_PERIOD_MINUTES = 1;
const FOCUS_EPOCH_DEBOUNCE_MS = 5000;
const SHIELD_SCRIPT_PREFIX = 'gaze-shield-';
const MAX_DIGEST_CACHE_ENTRIES = 256;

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
  const commandSuccessListeners = new Set();
  const digestCache = new Map();

  let cachedHostIndex = null;
  let digestCacheSalt = null;
  let inFlightHostIndexFetch = null;
  let flashTimer = null;
  let flashGeneration = 0;

  function resetDigestCache(salt = null) {
    digestCache.clear();
    digestCacheSalt = salt;
  }

  function onCommandSuccess(listener) {
    if (typeof listener !== 'function') return () => {};
    commandSuccessListeners.add(listener);
    return () => commandSuccessListeners.delete(listener);
  }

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

  async function setTabBadgeState(tabId, { text = '', color = null, textColor = '#ffffff' } = {}) {
    if (typeof tabId !== 'number') return;
    if (isFlashActive()) return;
    if (text) {
      perTabBadgeTabIds.add(tabId);
      try {
        if (color) {
          await action?.setBadgeBackgroundColor?.({ color, tabId });
        }
        if (textColor) {
          await action?.setBadgeTextColor?.({ color: textColor, tabId });
        }
        await action?.setBadgeText?.({ text: String(text), tabId });
      } catch {
        // Ignore badge errors for closed tabs.
      }
    } else {
      await clearTabOverride(tabId);
    }
  }

  function hasTabBadgeOverride(tabId) {
    return typeof tabId === 'number' && perTabBadgeTabIds.has(tabId);
  }

  async function clearAllTabOverrides({ extraTabIds = [] } = {}) {
    const ids = new Set([
      ...perTabBadgeTabIds,
      ...(Array.isArray(extraTabIds) ? extraTabIds.filter(id => typeof id === 'number') : []),
    ]);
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
    const nextSalt = typeof hostIndex?.salt === 'string' ? hostIndex.salt : '';
    if (digestCacheSalt !== nextSalt) {
      resetDigestCache(nextSalt);
    }
    cachedHostIndex = {
      salt: nextSalt,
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
    if (digestCacheSalt !== index.salt) {
      resetDigestCache(index.salt);
    }
    let digest = digestCache.get(host);
    if (digest === undefined) {
      const salt = index.salt;
      digest = await sha256Hex(`${salt}:${host}`);
      if (digestCacheSalt === salt) {
        if (!digestCache.has(host) && digestCache.size >= MAX_DIGEST_CACHE_ENTRIES) {
          const oldestKey = digestCache.keys().next().value;
          if (oldestKey !== undefined) {
            digestCache.delete(oldestKey);
          }
        }
        digestCache.set(host, digest);
      }
    }
    const count = index.counts[digest];
    return typeof count === 'number' && Number.isFinite(count) ? count : 0;
  }

  async function refreshHostIndex({ origin = null, force = false } = {}) {
    if (!force && permissions?.contains) {
      const granted = await permissions.contains({ permissions: ['tabs'] });
      if (!granted) {
        cachedHostIndex = null;
        resetDigestCache(null);
        await storage?.session?.remove?.('hostIndex');
        return { enabled: false, count: 0 };
      }
    }
    if (!inFlightHostIndexFetch) {
      inFlightHostIndexFetch = (async () => {
        try {
          const response = await send({ command: 'hostIndex' });
          await seedHostIndex(response);
          return response;
        } finally {
          inFlightHostIndexFetch = null;
        }
      })();
    }
    const response = await inFlightHostIndexFetch;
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

        for (const listener of [...commandSuccessListeners]) {
          try {
            await listener(request, response);
          } catch {
            // Best-effort post-response hook; must not block native response delivery.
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
          resetDigestCache(null);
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
    onCommandSuccess,
    seedHostIndex,
    getHostIndex,
    lookupHostCount,
    refreshHostIndex,
    getLastActionResult,
    clearLastActionResult,
    setTabBadge,
    setTabBadgeState,
    hasTabBadgeOverride,
    clearTabOverride,
    forgetTabBadge,
    flashBadge,
    handleMessage,
    isFlashActive,
  };
}

function isValidTabId(tabId) {
  return typeof tabId === 'number' && Number.isInteger(tabId) && tabId >= 0;
}

function sameStringArray(a, b) {
  if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
  return a.every((value, index) => value === b[index]);
}

function scriptMatchesDefinition(existing, desired) {
  if (!existing || !desired) return false;
  if (existing.runAt !== desired.runAt) return false;
  if (Boolean(existing.persistAcrossSessions) !== Boolean(desired.persistAcrossSessions)) return false;
  return sameStringArray(existing.matches, desired.matches) && sameStringArray(existing.js, desired.js);
}

function lockRuleChanged(previousRule, nextRule) {
  if (!previousRule || !nextRule) return false;
  if (previousRule.relockPolicy !== nextRule.relockPolicy) return true;
  const prevFaces = Array.isArray(previousRule.allowedFaceIDs) ? [...previousRule.allowedFaceIDs].sort() : null;
  const nextFaces = Array.isArray(nextRule.allowedFaceIDs) ? [...nextRule.allowedFaceIDs].sort() : null;
  if (prevFaces === null && nextFaces === null) return false;
  if (prevFaces === null || nextFaces === null) return true;
  return !sameStringArray(prevFaces, nextFaces);
}

function hasEveryTimeLease(siteLeases) {
  return Object.values(siteLeases ?? {}).some(lease => lease?.relockPolicy === 'everyTime');
}

/**
 * Creates the MV3 Website Lock controller coordinating session leases, dynamic
 * content scripts, optional per-origin host permissions, alarms, idle relock,
 * focus policies, and the Boss Key shortcut.
 */
export function createLockController(chromeApi, broker, options = {}) {
  const {
    now = () => Date.now(),
    updateBadgeForTab = null,
  } = options;

  const LOCK_SESSION_KEYS = [
    'siteLeases',
    'lockedHosts',
    'lockRulesByHost',
    'pendingPermissionHosts',
    'websiteLockEnabled',
    'lockEpoch',
    'rulesRevision',
    'lastEpochCheckMs',
  ];

  const pendingFaceUnlocks = new Map();
  let lockQueue = Promise.resolve();
  let lockGeneration = 0;
  let lastEpochCheckMs = null;
  let activeSyncPromise = null;
  let syncDirty = false;
  let lastMutationSyncMs = null;

  function enqueue(work) {
    const run = lockQueue.then(work, work);
    lockQueue = run.catch(() => {});
    return run;
  }

  function whenIdle() {
    return lockQueue;
  }

  async function readLockSession() {
    const stored = (await chromeApi.storage?.session?.get?.(LOCK_SESSION_KEYS).catch(() => ({}))) ?? {};
    return {
      siteLeases: stored.siteLeases && typeof stored.siteLeases === 'object' ? { ...stored.siteLeases } : {},
      lockedHosts: Array.isArray(stored.lockedHosts) ? [...stored.lockedHosts] : [],
      lockRulesByHost: stored.lockRulesByHost && typeof stored.lockRulesByHost === 'object'
        ? { ...stored.lockRulesByHost }
        : {},
      pendingPermissionHosts: Array.isArray(stored.pendingPermissionHosts)
        ? [...stored.pendingPermissionHosts]
        : [],
      websiteLockEnabled: typeof stored.websiteLockEnabled === 'boolean' ? stored.websiteLockEnabled : undefined,
      lockEpoch: typeof stored.lockEpoch === 'string' && stored.lockEpoch ? stored.lockEpoch : null,
      rulesRevision: typeof stored.rulesRevision === 'string' && stored.rulesRevision ? stored.rulesRevision : null,
      lastEpochCheckMs: typeof stored.lastEpochCheckMs === 'number' && Number.isFinite(stored.lastEpochCheckMs)
        ? stored.lastEpochCheckMs
        : null,
    };
  }

  async function writeLockSession(patch) {
    await chromeApi.storage?.session?.set?.(patch);
  }

  async function getGrantedOriginsSet() {
    const perms = await chromeApi.permissions?.getAll?.().catch(() => null);
    return new Set(Array.isArray(perms?.origins) ? perms.origins : []);
  }

  function hasOriginPermission(grantedOrigins, pattern) {
    return Boolean(pattern && (grantedOrigins.has(pattern) || grantedOrigins.has('https://*/*')));
  }

  async function findTabsForOrigin(origin) {
    const normalized = siteOrigin(origin);
    const pattern = originPattern(normalized);
    if (!normalized || !pattern || !chromeApi.tabs?.query) return [];
    const queried = await chromeApi.tabs.query({ url: pattern }).catch(() => []);
    return (queried ?? []).filter(
      tab => isValidTabId(tab?.id) && (tab.url === undefined || siteOrigin(tab.url) === normalized),
    );
  }

  async function findTabsByOrigin(origins) {
    const groups = new Map();
    for (const raw of origins) {
      const origin = siteOrigin(raw);
      if (origin && !groups.has(origin)) groups.set(origin, []);
    }
    if (!groups.size || !chromeApi.tabs?.query) return groups;

    if (groups.size > 1) {
      const url = Array.from(groups.keys(), originPattern);
      const tabs = await chromeApi.tabs.query({ url }).catch(() => null);
      // A hidden URL can't be assigned to one of several origins. Retry the
      // individual patterns in that case, or if the browser rejected the batch.
      if (tabs && tabs.every(tab => typeof tab?.url === 'string')) {
        for (const tab of tabs) {
          if (isValidTabId(tab.id)) groups.get(siteOrigin(tab.url))?.push(tab);
        }
        return groups;
      }
    }
    for (const origin of groups.keys()) {
      groups.set(origin, await findTabsForOrigin(origin));
    }
    return groups;
  }

  async function refreshBadgeForTab(tab, stateSnapshot = null) {
    if (!tab || !isValidTabId(tab.id)) return;
    if (typeof updateBadgeForTab === 'function') {
      await updateBadgeForTab(tab, { waitForLockQueue: false, stateSnapshot });
      return;
    }
    if (broker?.isFlashActive?.()) return;

    const origin = siteOrigin(tab.url);
    const state = stateSnapshot ?? await readLockSession();
    const host = origin ? origin.slice('https://'.length) : null;
    const isProtected = Boolean(
      host && state.websiteLockEnabled === true && (state.lockedHosts.includes(host) || state.lockRulesByHost[host]),
    );
    if (isProtected) {
      const focusCtx = hasEveryTimeLease(state.siteLeases)
        ? await getFocusContext()
        : { activeTabId: undefined, focusedWindowId: undefined };
      const hasUnlockedLease = Boolean(findActiveLeaseForOrigin(state.siteLeases, {
        origin,
        lockEpoch: state.lockEpoch,
        tabId: tab.id,
        activeTabId: focusCtx.activeTabId,
        focusedWindowId: focusCtx.focusedWindowId,
        nowMs: now(),
      }));
      const badge = computeBadgeState({
        isLocked: true,
        hasUnlockedLease,
        accountCount: 0,
      });
      await broker?.setTabBadgeState?.(tab.id, {
        text: badge.text,
        color: badge.color,
        textColor: '#ffffff',
      });
      return;
    }

    if (broker?.hasTabBadgeOverride?.(tab.id)) {
      await broker.clearTabOverride(tab.id);
    }
  }

  async function refreshBadgesForOrigins(origins, stateSnapshot = null) {
    if (!Array.isArray(origins) || origins.length === 0) return;
    const resolvedState = stateSnapshot ?? await readLockSession();
    const seenTabIds = new Set();
    const groups = await findTabsByOrigin(origins);
    for (const tabs of groups.values()) {
      for (const tab of tabs) {
        if (seenTabIds.has(tab.id)) continue;
        seenTabIds.add(tab.id);
        await refreshBadgeForTab(tab, resolvedState);
      }
    }
  }

  async function refreshLockedTabBadges(stateSnapshot = null) {
    const state = stateSnapshot ?? await readLockSession();
    const origins = state.lockedHosts.map(host => `https://${host}`);
    await refreshBadgesForOrigins(origins, state);
  }

  async function sendRelockToTab(tabId, origin, { allowInjectFallback = true } = {}) {
    if (!isValidTabId(tabId)) return;
    try {
      await chromeApi.tabs?.sendMessage?.(tabId, { type: 'siteLock:relock', origin });
    } catch {
      if (!allowInjectFallback || !chromeApi.scripting?.executeScript) return;
      const granted = await getGrantedOriginsSet();
      if (!hasOriginPermission(granted, originPattern(origin))) return;
      // The tab may have navigated while earlier relock messages were in flight.
      const current = await chromeApi.tabs.get(tabId).catch(() => null);
      if (siteOrigin(current?.url) !== origin) return;
      await chromeApi.scripting.executeScript({ target: { tabId }, files: ['shield.js'] }).catch(() => {});
    }
  }

  async function sendRelockForOrigins(origins, { allowInjectFallback = true } = {}) {
    const groups = await findTabsByOrigin(origins);
    for (const [origin, tabs] of groups) {
      for (const tab of tabs) {
        await sendRelockToTab(tab.id, origin, { allowInjectFallback });
      }
    }
  }

  async function sendUnlockedForOrigin(origin, lease = null, { targetTabId = null } = {}) {
    const normalized = siteOrigin(origin);
    if (!normalized) return;
    if (isValidTabId(targetTabId)) {
      await chromeApi.tabs?.sendMessage?.(targetTabId, {
        type: 'siteLock:unlocked',
        origin: normalized,
        lease,
      }).catch(() => {});
      return;
    }
    const tabs = await findTabsForOrigin(normalized);
    for (const tab of tabs) {
      await chromeApi.tabs?.sendMessage?.(tab.id, {
        type: 'siteLock:unlocked',
        origin: normalized,
        lease,
      }).catch(() => {});
    }
  }

  async function getFocusContext() {
    let focusedWindowId;
    if (chromeApi.windows?.getLastFocused) {
      const win = await chromeApi.windows.getLastFocused({ populate: false }).catch(() => null);
      if (win) {
        focusedWindowId = win.focused === false ? WINDOW_ID_NONE : win.id;
      }
    }
    let activeTabId;
    if (chromeApi.tabs?.query && focusedWindowId !== undefined && focusedWindowId !== WINDOW_ID_NONE) {
      const activeTabs = await chromeApi.tabs.query({ active: true, windowId: focusedWindowId }).catch(() => []);
      if (activeTabs?.length > 0 && isValidTabId(activeTabs[0]?.id)) {
        activeTabId = activeTabs[0].id;
      }
    }
    return { activeTabId, focusedWindowId };
  }

  function findActiveLeaseForOrigin(siteLeases, {
    origin,
    lockEpoch,
    tabId,
    activeTabId,
    focusedWindowId,
    nowMs,
  }) {
    for (const lease of Object.values(siteLeases ?? {})) {
      if (!lease || lease.origin !== origin) continue;
      if (isLeaseActive(lease, { nowMs, lockEpoch, tabId, activeTabId, focusedWindowId })) {
        return lease;
      }
    }
    return null;
  }

  async function _reconcileAlarms({ relockExpired = true, stateSnapshot = null } = {}) {
    const state = stateSnapshot ?? await readLockSession();
    const nowMs = now();
    const nextLeases = {};
    const expiredOrigins = new Set();
    let prunedAny = false;

    // Prune all expired leases BEFORE calling nextExpiryMs so alarms are never scheduled in the past.
    for (const [key, lease] of Object.entries(state.siteLeases)) {
      if (!lease || typeof lease !== 'object') {
        prunedAny = true;
        continue;
      }
      if (lease.expiresAtMs != null && nowMs >= lease.expiresAtMs) {
        prunedAny = true;
        if (lease.origin) expiredOrigins.add(lease.origin);
        continue;
      }
      nextLeases[key] = lease;
    }

    let nextState = state;
    if (prunedAny) {
      await writeLockSession({ siteLeases: nextLeases });
      nextState = { ...state, siteLeases: nextLeases };
    }

    const activeLeases = Object.values(nextLeases);
    if (activeLeases.length === 0) {
      await chromeApi.alarms?.clear?.(LEASE_EXPIRY_ALARM);
      await chromeApi.alarms?.clear?.(EPOCH_CHECK_ALARM);
    } else {
      const existingEpoch = await chromeApi.alarms?.get?.(EPOCH_CHECK_ALARM)?.catch?.(() => null) ?? null;
      if (!existingEpoch) {
        await chromeApi.alarms?.create?.(EPOCH_CHECK_ALARM, { periodInMinutes: EPOCH_CHECK_PERIOD_MINUTES });
      }
      const earliest = nextExpiryMs(activeLeases, nowMs);
      if (earliest !== null) {
        await chromeApi.alarms?.create?.(LEASE_EXPIRY_ALARM, { when: earliest });
      } else {
        await chromeApi.alarms?.clear?.(LEASE_EXPIRY_ALARM);
      }
    }

    if (relockExpired && expiredOrigins.size > 0) {
      const stillUnlockedOrigins = new Set(activeLeases.map(lease => lease.origin));
      const originsToRelock = [...expiredOrigins].filter(origin => !stillUnlockedOrigins.has(origin));
      if (originsToRelock.length > 0) {
        await sendRelockForOrigins(originsToRelock, { allowInjectFallback: false });
        await refreshBadgesForOrigins(originsToRelock, nextState);
      }
    }

    return nextState;
  }

  async function _reconcileContentScripts(desiredMap) {
    if (!chromeApi.scripting) return;
    const existing = (await chromeApi.scripting.getRegisteredContentScripts?.().catch(() => [])) ?? [];
    const existingGaze = existing.filter(
      script => typeof script?.id === 'string' && script.id.startsWith(SHIELD_SCRIPT_PREFIX),
    );
    const toUnregister = [];
    const alreadyGood = new Set();

    for (const script of existingGaze) {
      const desired = desiredMap.get(script.id);
      if (desired && scriptMatchesDefinition(script, desired)) {
        alreadyGood.add(script.id);
      } else {
        toUnregister.push(script.id);
      }
    }

    const toRegister = [];
    for (const [id, desired] of desiredMap.entries()) {
      if (!alreadyGood.has(id)) {
        toRegister.push(desired);
      }
    }

    if (toUnregister.length > 0) {
      await chromeApi.scripting.unregisterContentScripts?.({ ids: toUnregister });
    }
    if (toRegister.length > 0) {
      await chromeApi.scripting.registerContentScripts?.(toRegister);
    }
  }

  async function _lockAllSites({ flash = false } = {}) {
    lastMutationSyncMs = null;
    lockGeneration += 1;
    for (const requestId of [...pendingFaceUnlocks.keys()]) {
      pendingFaceUnlocks.delete(requestId);
      broker?.cancel?.(requestId);
    }

    const prev = await readLockSession();
    const originsToRelock = new Set();
    for (const host of prev.lockedHosts) {
      const origin = siteOrigin(`https://${host}`);
      if (origin) originsToRelock.add(origin);
    }
    for (const lease of Object.values(prev.siteLeases)) {
      const origin = siteOrigin(lease?.origin);
      if (origin) originsToRelock.add(origin);
    }

    await writeLockSession({ siteLeases: {} });
    await _reconcileAlarms({ relockExpired: false, stateSnapshot: { ...prev, siteLeases: {} } });

    const originsList = [...originsToRelock];
    await sendRelockForOrigins(originsList, { allowInjectFallback: true });

    if (flash && typeof broker?.flashBadge === 'function') {
      await broker.flashBadge(true, BOSS_KEY_BADGE_MS);
    } else {
      const updatedState = { ...prev, siteLeases: {} };
      await refreshBadgesForOrigins(originsList, updatedState);
    }
  }

  async function _syncLockedSites() {
    lastMutationSyncMs = null;
    const response = await broker.send({ command: 'lockRules' });
    const prev = await readLockSession();
    const grantedOrigins = await getGrantedOriginsSet();

    const enabled = Boolean(response?.enabled);
    const nextEpoch = typeof response?.lockEpoch === 'string' && response.lockEpoch ? response.lockEpoch : null;
    const nextRevision = typeof response?.rulesRevision === 'string' && response.rulesRevision ? response.rulesRevision : null;
    const rawRules = Array.isArray(response?.rules) ? response.rules : [];

    const desiredScripts = new Map();
    const lockedHosts = [];
    const grantedHosts = [];
    const pendingPermissionHosts = [];
    const lockRulesByHost = {};

    if (enabled) {
      const seenHosts = new Set();
      for (const rule of rawRules) {
        const origin = siteOrigin(typeof rule?.host === 'string' ? `https://${rule.host}` : '');
        const pattern = originPattern(origin);
        if (!origin || !pattern) continue;
        const host = origin.slice('https://'.length);
        if (seenHosts.has(host)) continue;
        seenHosts.add(host);

        lockedHosts.push(host);
        lockRulesByHost[host] = {
          id: rule.id ?? null,
          host,
          allowedFaceIDs: Array.isArray(rule.allowedFaceIDs) ? [...rule.allowedFaceIDs] : null,
          allowedFaceNames: Array.isArray(rule.allowedFaceNames) ? [...rule.allowedFaceNames] : [],
          relockPolicy: rule.relockPolicy ?? response?.defaultRelockPolicy ?? 'afterFiveMinutes',
        };

        if (hasOriginPermission(grantedOrigins, pattern)) {
          grantedHosts.push(host);
          const id = `${SHIELD_SCRIPT_PREFIX}${host}`;
          desiredScripts.set(id, {
            id,
            matches: [pattern],
            js: ['shield.js'],
            runAt: 'document_start',
            persistAcrossSessions: true,
          });
        } else {
          pendingPermissionHosts.push(host);
        }
      }
    }

    await _reconcileContentScripts(desiredScripts);

    const epochChanged = Boolean(prev.lockEpoch && nextEpoch && prev.lockEpoch !== nextEpoch);
    const nextLeases = {};
    const unlockedOrigins = new Set();
    const relockedOrigins = new Set();
    const prevHostSet = new Set(prev.lockedHosts);
    const prevPendingSet = new Set(prev.pendingPermissionHosts);
    const nextHostSet = new Set(lockedHosts);
    const grantedHostSet = new Set(grantedHosts);

    if (!enabled) {
      for (const host of prev.lockedHosts) {
        unlockedOrigins.add(`https://${host}`);
      }
    } else {
      for (const host of prev.lockedHosts) {
        if (!nextHostSet.has(host)) {
          unlockedOrigins.add(`https://${host}`);
        }
      }

      if (!epochChanged) {
        for (const [key, lease] of Object.entries(prev.siteLeases)) {
          if (!lease?.origin) continue;
          const leaseHost = lease.origin.slice('https://'.length);
          const nextRule = lockRulesByHost[leaseHost];
          if (!nextRule) {
            unlockedOrigins.add(lease.origin);
            continue;
          }
          if (!grantedHostSet.has(leaseHost)) {
            continue;
          }
          const prevRule = prev.lockRulesByHost[leaseHost];
          if (lockRuleChanged(prevRule, nextRule)) {
            relockedOrigins.add(lease.origin);
            continue;
          }
          nextLeases[key] = lease;
        }
      }
    }

    if (!enabled || epochChanged || unlockedOrigins.size > 0 || relockedOrigins.size > 0) {
      lockGeneration += 1;
    }

    const updatedState = {
      websiteLockEnabled: enabled,
      lockEpoch: nextEpoch,
      rulesRevision: nextRevision,
      lockedHosts,
      lockRulesByHost,
      pendingPermissionHosts,
      siteLeases: nextLeases,
    };
    await writeLockSession(updatedState);
    await _reconcileAlarms({ relockExpired: false, stateSnapshot: updatedState });

    if (!enabled) {
      for (const origin of unlockedOrigins) {
        await sendUnlockedForOrigin(origin, null);
      }
      await refreshBadgesForOrigins([...unlockedOrigins], updatedState);
    } else {
      for (const origin of unlockedOrigins) {
        await sendUnlockedForOrigin(origin, null);
      }
      if (epochChanged) {
        await sendRelockForOrigins(grantedHosts.map(h => `https://${h}`), { allowInjectFallback: true });
      } else {
        const newlyGrantedWithoutLease = grantedHosts
          .filter(host => !prevHostSet.has(host) || prevPendingSet.has(host))
          .map(host => `https://${host}`)
          .filter(origin => !Object.values(nextLeases).some(lease => lease.origin === origin));

        await sendRelockForOrigins([...relockedOrigins, ...newlyGrantedWithoutLease], { allowInjectFallback: true });
      }
      const badgeOrigins = new Set([
        ...grantedHosts.map(h => `https://${h}`),
        ...unlockedOrigins,
      ]);
      await refreshBadgesForOrigins([...badgeOrigins], updatedState);
    }

    return {
      enabled,
      lockEpoch: nextEpoch,
      rulesRevision: nextRevision,
      lockedHosts,
      pendingPermissionHosts,
      rules: Object.values(lockRulesByHost),
    };
  }

  async function _checkEpoch(stateSnapshot = null) {
    lastMutationSyncMs = null;
    const checkNow = now();
    lastEpochCheckMs = checkNow;
    const prev = stateSnapshot ?? await readLockSession();
    const response = await broker.send({ command: 'lockEpoch' });
    const nextEpoch = typeof response?.lockEpoch === 'string' && response.lockEpoch ? response.lockEpoch : null;
    const nextRevision = typeof response?.rulesRevision === 'string' && response.rulesRevision ? response.rulesRevision : null;
    const nextEnabled = response?.enabled !== false;

    const hasStaleLeaseEpoch = Object.values(prev.siteLeases).some(
      lease => lease && nextEpoch && lease.lockEpoch !== nextEpoch,
    );
    const epochChanged = Boolean(nextEpoch && ((prev.lockEpoch && prev.lockEpoch !== nextEpoch) || hasStaleLeaseEpoch));
    const revisionChanged = Boolean(prev.rulesRevision && nextRevision && prev.rulesRevision !== nextRevision);

    const patch = {
      websiteLockEnabled: nextEnabled,
      lastEpochCheckMs: checkNow,
    };
    if (nextEpoch !== null) patch.lockEpoch = nextEpoch;
    if (nextRevision !== null && !revisionChanged) patch.rulesRevision = nextRevision;
    await writeLockSession(patch);

    if (epochChanged || !nextEnabled) {
      await _lockAllSites({ flash: false });
    }
    if (revisionChanged) {
      await _syncLockedSites();
    }
  }

  async function _revokeEveryTimeForFocusChange({ activeTabId, focusedWindowId }, stateSnapshot = null) {
    const state = stateSnapshot ?? await readLockSession();
    const leases = Object.values(state.siteLeases);
    if (!hasEveryTimeLease(state.siteLeases)) {
      return state;
    }

    const tabWindowMap = new Map();
    if (focusedWindowId !== undefined && focusedWindowId !== WINDOW_ID_NONE && chromeApi.tabs?.get) {
      for (const lease of leases) {
        if (lease?.relockPolicy !== 'everyTime' || !isValidTabId(lease.tabId)) continue;
        const tab = await chromeApi.tabs.get(lease.tabId).catch(() => null);
        if (tab && typeof tab.windowId === 'number') {
          tabWindowMap.set(lease.tabId, tab.windowId);
        }
      }
    }

    const revokedKeys = leasesToRevokeOnFocusChange(leases, {
      activeTabId,
      focusedWindowId,
      tabWindowMap: tabWindowMap.size > 0 ? tabWindowMap : undefined,
    });
    if (revokedKeys.length === 0) return state;

    const nextLeases = { ...state.siteLeases };
    const revokedTabs = [];
    for (const key of revokedKeys) {
      const lease = nextLeases[key];
      if (lease) revokedTabs.push({ tabId: lease.tabId, origin: lease.origin });
      delete nextLeases[key];
    }

    const updatedState = { ...state, siteLeases: nextLeases };
    await writeLockSession({ siteLeases: nextLeases });
    await _reconcileAlarms({ relockExpired: false, stateSnapshot: updatedState });

    for (const { tabId, origin } of revokedTabs) {
      await sendRelockToTab(tabId, origin, { allowInjectFallback: false });
      const tab = await chromeApi.tabs?.get?.(tabId).catch(() => null);
      if (tab) {
        await refreshBadgeForTab(tab, updatedState);
      }
    }

    return updatedState;
  }

  async function _handleTabRemoved(tabId) {
    const state = await readLockSession();
    const leases = Object.values(state.siteLeases);
    const hasEveryTime = leases.some(lease => lease?.relockPolicy === 'everyTime' && lease.tabId === tabId);
    const onTabCloseOrigins = leases.filter(lease => lease?.relockPolicy === 'onTabClose').map(lease => lease.origin);
    if (!hasEveryTime && onTabCloseOrigins.length === 0) return;

    const groups = await findTabsByOrigin(onTabCloseOrigins);
    const closedOrigins = new Set();
    for (const [origin, tabs] of groups) {
      if (!tabs.some(tab => tab.id !== tabId)) closedOrigins.add(origin);
    }
    const revoked = leasesToRevokeOnTabClose(leases, { closedTabId: tabId, closedOrigins });
    if (revoked.length === 0) return;

    const nextLeases = { ...state.siteLeases };
    for (const key of revoked) {
      delete nextLeases[key];
    }
    await writeLockSession({ siteLeases: nextLeases });
    await _reconcileAlarms({ relockExpired: false, stateSnapshot: { ...state, siteLeases: nextLeases } });
  }

  async function _handleMutateLockRuleSuccess(request, response) {
    const action = response?.action ?? request?.action;
    const normalizedOrigin = siteOrigin(response?.origin ?? request?.origin);
    if (!action || !normalizedOrigin) return;
    lastMutationSyncMs = null;

    const host = normalizedOrigin.slice('https://'.length);
    const pattern = originPattern(normalizedOrigin);
    const prev = await readLockSession();

    if (action === 'remove') {
      lockGeneration += 1;
      await chromeApi.scripting?.unregisterContentScripts?.({ ids: [`${SHIELD_SCRIPT_PREFIX}${host}`] }).catch(() => {});

      const nextLeases = {};
      for (const [key, lease] of Object.entries(prev.siteLeases)) {
        if (lease?.origin !== normalizedOrigin) nextLeases[key] = lease;
      }
      const nextRulesByHost = { ...prev.lockRulesByHost };
      delete nextRulesByHost[host];
      const nextLockedHosts = prev.lockedHosts.filter(item => item !== host);
      const nextPending = prev.pendingPermissionHosts.filter(item => item !== host);

      const updatedState = {
        websiteLockEnabled: typeof response?.enabled === 'boolean' ? response.enabled : prev.websiteLockEnabled,
        lockEpoch: response?.lockEpoch ?? prev.lockEpoch,
        rulesRevision: response?.rulesRevision ?? prev.rulesRevision,
        lockedHosts: nextLockedHosts,
        lockRulesByHost: nextRulesByHost,
        pendingPermissionHosts: nextPending,
        siteLeases: nextLeases,
      };
      await writeLockSession(updatedState);
      await _reconcileAlarms({ relockExpired: false, stateSnapshot: updatedState });
      // Notify open tabs and clear badges BEFORE revoking host permission so tabs.query({ url }) can still see tab URLs.
      await sendUnlockedForOrigin(normalizedOrigin, null);
      await refreshBadgesForOrigins([normalizedOrigin], updatedState);
      await chromeApi.permissions?.remove?.({ origins: [pattern] }).catch(() => {});
      if (prev.websiteLockEnabled === true) {
        lastMutationSyncMs = now();
      }
      return;
    }

    if (action === 'add' || action === 'update') {
      const grantedOrigins = await getGrantedOriginsSet();
      const hasPerm = hasOriginPermission(grantedOrigins, pattern);
      const nextRulesByHost = { ...prev.lockRulesByHost };
      const prevRule = nextRulesByHost[host] ?? null;

      if (response?.rule) {
        nextRulesByHost[host] = {
          id: response.rule.id ?? null,
          host,
          allowedFaceIDs: Array.isArray(response.rule.allowedFaceIDs) ? [...response.rule.allowedFaceIDs] : null,
          allowedFaceNames: Array.isArray(response.rule.allowedFaceNames) ? [...response.rule.allowedFaceNames] : [],
          relockPolicy: response.rule.relockPolicy ?? 'afterFiveMinutes',
        };
      }

      const nextLockedHosts = prev.lockedHosts.includes(host) ? [...prev.lockedHosts] : [...prev.lockedHosts, host];
      const nextPending = hasPerm
        ? prev.pendingPermissionHosts.filter(item => item !== host)
        : (prev.pendingPermissionHosts.includes(host)
          ? [...prev.pendingPermissionHosts]
          : [...prev.pendingPermissionHosts, host]);

      if (hasPerm && response?.enabled !== false) {
        const scriptId = `${SHIELD_SCRIPT_PREFIX}${host}`;
        const existing = (await chromeApi.scripting?.getRegisteredContentScripts?.().catch(() => [])) ?? [];
        const currentScript = existing.find(s => s?.id === scriptId);
        const desired = {
          id: scriptId,
          matches: [pattern],
          js: ['shield.js'],
          runAt: 'document_start',
          persistAcrossSessions: true,
        };
        if (!currentScript || !scriptMatchesDefinition(currentScript, desired)) {
          if (currentScript) {
            await chromeApi.scripting?.unregisterContentScripts?.({ ids: [scriptId] }).catch(() => {});
          }
          await chromeApi.scripting?.registerContentScripts?.([desired]).catch(() => {});
        }
      }

      const nextRule = nextRulesByHost[host] ?? null;
      const shouldRelockOrigin = action === 'update' && lockRuleChanged(prevRule, nextRule);
      if (response?.enabled === false || shouldRelockOrigin) {
        lockGeneration += 1;
      }
      const nextLeases = {};
      for (const [key, lease] of Object.entries(prev.siteLeases)) {
        if (shouldRelockOrigin && lease?.origin === normalizedOrigin) continue;
        nextLeases[key] = lease;
      }

      const updatedState = {
        websiteLockEnabled: typeof response?.enabled === 'boolean' ? response.enabled : true,
        lockEpoch: response?.lockEpoch ?? prev.lockEpoch,
        rulesRevision: response?.rulesRevision ?? prev.rulesRevision,
        lockedHosts: nextLockedHosts,
        lockRulesByHost: nextRulesByHost,
        pendingPermissionHosts: nextPending,
        siteLeases: nextLeases,
      };
      await writeLockSession(updatedState);
      await _reconcileAlarms({ relockExpired: false, stateSnapshot: updatedState });

      const hasActiveLease = Object.values(nextLeases).some(lease => lease?.origin === normalizedOrigin);
      if (updatedState.websiteLockEnabled && hasPerm && (shouldRelockOrigin || (action === 'add' && !hasActiveLease))) {
        await sendRelockForOrigins([normalizedOrigin], { allowInjectFallback: true });
      }
      await refreshBadgesForOrigins([normalizedOrigin], updatedState);
      if (prev.websiteLockEnabled === true) {
        lastMutationSyncMs = now();
      }
    }
  }

  function cancelPendingTabUnlocksForTab(tabId) {
    for (const [requestId, entry] of pendingFaceUnlocks.entries()) {
      if (entry.isTabSender && entry.tabId === tabId) {
        pendingFaceUnlocks.delete(requestId);
        broker?.cancel?.(requestId);
      }
    }
  }

  if (typeof broker?.onCommandSuccess === 'function') {
    broker.onCommandSuccess(async (request, response) => {
      if (request?.command === 'mutateLockRule') {
        await enqueue(() => _handleMutateLockRuleSuccess(request, response));
      }
    });
  }

  chromeApi.idle?.onStateChanged?.addListener?.(newState => {
    if (newState === 'locked') {
      void enqueue(() => _lockAllSites({ flash: false })).catch(() => {});
    }
  });

  chromeApi.commands?.onCommand?.addListener?.(command => {
    if (command === 'lock-all-sites') {
      void enqueue(() => _lockAllSites({ flash: true })).catch(() => {});
    }
  });

  chromeApi.alarms?.onAlarm?.addListener?.(alarm => {
    if (alarm?.name === LEASE_EXPIRY_ALARM) {
      void enqueue(() => _reconcileAlarms({ relockExpired: true })).catch(() => {});
    } else if (alarm?.name === EPOCH_CHECK_ALARM) {
      void enqueue(async () => {
        const state = await readLockSession();
        if (Object.keys(state.siteLeases).length === 0) {
          await _reconcileAlarms({ relockExpired: false, stateSnapshot: state });
          return;
        }
        await _checkEpoch(state);
      }).catch(() => {});
    }
  });

  chromeApi.tabs?.onActivated?.addListener?.(activeInfo => {
    void enqueue(async () => {
      const state = await readLockSession();
      if (!hasEveryTimeLease(state.siteLeases)) {
        return;
      }
      let focusedWindowId = activeInfo?.windowId;
      let activeTabId = activeInfo?.tabId;
      if (chromeApi.windows?.getLastFocused) {
        const win = await chromeApi.windows.getLastFocused({ populate: false }).catch(() => null);
        if (win) {
          if (win.focused === false) {
            focusedWindowId = WINDOW_ID_NONE;
          } else if (typeof win.id === 'number') {
            focusedWindowId = win.id;
            if (activeInfo?.windowId !== undefined && win.id !== activeInfo.windowId && chromeApi.tabs?.query) {
              const activeTabs = await chromeApi.tabs.query({ active: true, windowId: win.id }).catch(() => []);
              if (activeTabs?.length > 0 && isValidTabId(activeTabs[0]?.id)) {
                activeTabId = activeTabs[0].id;
              }
            }
          }
        }
      }
      await _revokeEveryTimeForFocusChange({ activeTabId, focusedWindowId }, state);
    }).catch(() => {});
  });

  chromeApi.windows?.onFocusChanged?.addListener?.(windowId => {
    void enqueue(async () => {
      let state = await readLockSession();
      if (hasEveryTimeLease(state.siteLeases)) {
        let activeTabId;
        if (windowId !== WINDOW_ID_NONE && chromeApi.tabs?.query) {
          const activeTabs = await chromeApi.tabs.query({ active: true, windowId }).catch(() => []);
          if (activeTabs?.length > 0 && isValidTabId(activeTabs[0]?.id)) {
            activeTabId = activeTabs[0].id;
          }
        }
        state = await _revokeEveryTimeForFocusChange({ activeTabId, focusedWindowId: windowId }, state);
      }

      if (windowId !== WINDOW_ID_NONE && Object.keys(state.siteLeases).length > 0) {
        const afterReconcile = await _reconcileAlarms({ relockExpired: true, stateSnapshot: state });
        if (Object.keys(afterReconcile.siteLeases).length > 0) {
          const currentNow = now();
          const effectiveLastEpochCheckMs = Math.max(
            lastEpochCheckMs ?? -Infinity,
            afterReconcile.lastEpochCheckMs ?? -Infinity,
          );
          if (!Number.isFinite(effectiveLastEpochCheckMs) || currentNow - effectiveLastEpochCheckMs >= FOCUS_EPOCH_DEBOUNCE_MS) {
            lastEpochCheckMs = currentNow;
            await writeLockSession({ lastEpochCheckMs: currentNow });
            await _checkEpoch(afterReconcile);
          }
        }
      }
    }).catch(() => {});
  });

  chromeApi.tabs?.onUpdated?.addListener?.((tabId, changeInfo) => {
    for (const [requestId, entry] of pendingFaceUnlocks.entries()) {
      if (!entry.isTabSender || entry.tabId !== tabId) continue;
      const originChanged = Boolean(changeInfo?.url && siteOrigin(changeInfo.url) !== entry.origin);
      if (originChanged || changeInfo?.status === 'loading') {
        pendingFaceUnlocks.delete(requestId);
        broker?.cancel?.(requestId);
      }
    }
  });

  chromeApi.tabs?.onRemoved?.addListener?.(tabId => {
    cancelPendingTabUnlocksForTab(tabId);
    void enqueue(() => _handleTabRemoved(tabId)).catch(() => {});
  });

  chromeApi.permissions?.onAdded?.addListener?.(added => {
    if (Array.isArray(added?.origins) && added.origins.length > 0) {
      lastMutationSyncMs = null;
      void syncLockedSites({ force: true }).catch(() => {});
    }
  });

  chromeApi.permissions?.onRemoved?.addListener?.(removed => {
    if (Array.isArray(removed?.origins) && removed.origins.length > 0) {
      lastMutationSyncMs = null;
      void syncLockedSites({ force: true }).catch(() => {});
    }
  });

  async function seedLease(origin, {
    tabId = null,
    lockEpoch = 'e1',
    relockPolicy = 'afterFiveMinutes',
    ttlSeconds = undefined,
    verifiedFaceName = 'Test Face',
    nowMs = now(),
    registerHost = true,
  } = {}) {
    return enqueue(async () => {
      lastMutationSyncMs = null;
      const state = await readLockSession();
      const effectiveEpoch = lockEpoch || state.lockEpoch || 'e1';
      const lease = createLease({
        origin,
        tabId,
        lockEpoch: effectiveEpoch,
        relockPolicy,
        ttlSeconds,
        verifiedFaceName,
        nowMs,
      });
      const host = lease.origin.slice('https://'.length);
      const nextLeases = { ...state.siteLeases, [lease.key]: lease };
      const nextLockedHosts = registerHost && !state.lockedHosts.includes(host)
        ? [...state.lockedHosts, host]
        : state.lockedHosts;
      const patch = {
        siteLeases: nextLeases,
        lockedHosts: nextLockedHosts,
      };
      if (state.lockEpoch === null) patch.lockEpoch = effectiveEpoch;
      if (state.websiteLockEnabled === undefined) patch.websiteLockEnabled = true;
      await writeLockSession(patch);
      return lease;
    });
  }

  async function syncLockedSites({ force = false } = {}) {
    if (activeSyncPromise) {
      if (force) {
        syncDirty = true;
      }
      return activeSyncPromise;
    }
    activeSyncPromise = enqueue(async () => {
      try {
        let result;
        do {
          syncDirty = false;
          result = await _syncLockedSites();
        } while (syncDirty);
        return result;
      } finally {
        syncDirty = false;
        activeSyncPromise = null;
      }
    });
    return activeSyncPromise;
  }

  async function lockAllSites(opts = {}) {
    return enqueue(() => _lockAllSites(opts));
  }

  async function reconcileAlarms(opts = {}) {
    return enqueue(() => _reconcileAlarms(opts));
  }

  async function getOriginBadgeContext(origin, tab = null, stateSnapshot = null) {
    const normalized = siteOrigin(origin);
    if (!normalized) return { isLocked: false, hasUnlockedLease: false };
    const state = stateSnapshot ?? await readLockSession();
    if (state.websiteLockEnabled !== true) {
      return { isLocked: false, hasUnlockedLease: false };
    }
    const host = normalized.slice('https://'.length);
    const isLocked = state.lockedHosts.includes(host) || Boolean(state.lockRulesByHost[host]);
    if (!isLocked) return { isLocked: false, hasUnlockedLease: false };

    const focusCtx = hasEveryTimeLease(state.siteLeases)
      ? await getFocusContext()
      : { activeTabId: undefined, focusedWindowId: undefined };
    const activeLease = findActiveLeaseForOrigin(state.siteLeases, {
      origin: normalized,
      lockEpoch: state.lockEpoch,
      tabId: isValidTabId(tab?.id) ? tab.id : undefined,
      activeTabId: focusCtx.activeTabId,
      focusedWindowId: focusCtx.focusedWindowId,
      nowMs: now(),
    });
    return { isLocked: true, hasUnlockedLease: Boolean(activeLease) };
  }

  async function hasLockedHosts(stateSnapshot = null) {
    const state = stateSnapshot ?? await readLockSession();
    return Boolean(state.websiteLockEnabled === true && state.lockedHosts.length > 0);
  }

  function validationFailure(message, errorCode = 'validationFailed', settingsTarget = null) {
    return { ok: false, error: message, errorCode, settingsTarget };
  }

  function isTrustedExtensionSender(sender) {
    if (sender == null) return true;
    if (typeof sender !== 'object') return false;
    const expectedRuntimeId = chromeApi.runtime?.id;
    if (sender.id != null && expectedRuntimeId && sender.id !== expectedRuntimeId) {
      return false;
    }
    if (!sender.tab) {
      if (sender.url !== undefined) {
        if (typeof sender.url !== 'string') return false;
        const expectedPrefix = expectedRuntimeId
          ? `chrome-extension://${expectedRuntimeId}/`
          : 'chrome-extension://';
        if (!sender.url.startsWith(expectedPrefix)) return false;
      }
      if (sender.origin !== undefined) {
        if (typeof sender.origin !== 'string') return false;
        if (expectedRuntimeId) {
          if (sender.origin !== `chrome-extension://${expectedRuntimeId}`) return false;
        } else if (!sender.origin.startsWith('chrome-extension://')) {
          return false;
        }
      }
    }
    return true;
  }

  async function resolveSenderContext(message, sender, { requireTrustedPopup = false } = {}) {
    if (!isTrustedExtensionSender(sender)) {
      return { error: validationFailure('Untrusted sender for Website Lock request.') };
    }
    if (sender?.tab) {
      if (requireTrustedPopup) {
        return { error: validationFailure('This operation is only allowed from the Gaze popup.') };
      }
      if (sender.frameId != null && sender.frameId !== 0) {
        return { error: validationFailure('Website Lock is only available in the top-level frame.') };
      }
      const senderUrlOrigin = sender.url != null ? siteOrigin(sender.url) : null;
      const senderPropOrigin = sender.origin != null ? siteOrigin(sender.origin) : null;
      const tabUrlOrigin = sender.tab.url != null ? siteOrigin(sender.tab.url) : null;
      if (sender.url != null && !senderUrlOrigin) {
        return { error: validationFailure('Website Lock supports only valid HTTPS pages.', 'invalidOrigin') };
      }
      if (sender.origin != null && !senderPropOrigin) {
        return { error: validationFailure('Website Lock supports only valid HTTPS pages.', 'invalidOrigin') };
      }
      if (senderUrlOrigin && senderPropOrigin && senderUrlOrigin !== senderPropOrigin) {
        return { error: validationFailure('Origin mismatch for Website Lock request.', 'invalidOrigin') };
      }
      const senderOrigin = senderUrlOrigin ?? senderPropOrigin ?? tabUrlOrigin;
      if (!senderOrigin) {
        return { error: validationFailure('Website Lock supports only valid HTTPS pages.', 'invalidOrigin') };
      }
      if (message?.origin != null && siteOrigin(message.origin) !== senderOrigin) {
        return { error: validationFailure('Origin mismatch for Website Lock request.', 'invalidOrigin') };
      }
      return {
        origin: senderOrigin,
        tabId: isValidTabId(sender.tab.id) ? sender.tab.id : null,
      };
    }

    let origin = siteOrigin(message?.origin);
    let tabId = isValidTabId(message?.tabId) ? message.tabId : null;
    if (!origin && chromeApi.tabs?.query) {
      const [active] = await chromeApi.tabs.query({ active: true, currentWindow: true }).catch(() => []);
      origin = siteOrigin(active?.url);
      if (tabId === null && isValidTabId(active?.id)) tabId = active.id;
    }
    if (!origin) {
      return { error: validationFailure('Gaze can only check Website Lock for valid HTTPS websites.', 'invalidOrigin') };
    }
    return { origin, tabId };
  }

  async function handleMessage(message, sender = null) {
    if (!isTrustedExtensionSender(sender)) {
      return validationFailure('Untrusted sender for Website Lock request.');
    }

    switch (message?.type) {
      case 'siteLock:status': {
        const resolved = await resolveSenderContext(message, sender);
        if (resolved.error) return resolved.error;
        const { origin, tabId } = resolved;

        let state = await readLockSession();
        if (state.websiteLockEnabled === undefined) {
          try {
            await syncLockedSites();
            state = await readLockSession();
          } catch (error) {
            // Fail-closed for content script shield when native host cannot confirm lock state yet.
            if (sender?.tab) {
              return {
                ok: true,
                enabled: true,
                locked: true,
                isProtected: true,
                lease: null,
                rule: null,
                lockEpoch: null,
                rulesRevision: null,
                error: error?.message || null,
              };
            }
            return validationFailure(
              error?.message || 'Could not read Website Lock status.',
              error?.errorCode || 'temporarilyUnavailable',
              error?.settingsTarget ?? null,
            );
          }
        }

        const focusCtx = state.websiteLockEnabled === true && hasEveryTimeLease(state.siteLeases)
          ? await getFocusContext()
          : { activeTabId: undefined, focusedWindowId: undefined };
        const activeLease = state.websiteLockEnabled === true
          ? findActiveLeaseForOrigin(state.siteLeases, {
              origin,
              lockEpoch: state.lockEpoch,
              tabId: tabId ?? undefined,
              activeTabId: focusCtx.activeTabId,
              focusedWindowId: focusCtx.focusedWindowId,
              nowMs: now(),
            })
          : null;

        const host = origin.slice('https://'.length);
        const rule = state.lockRulesByHost[host] ?? null;
        const isProtected = Boolean(
          state.websiteLockEnabled === true && (state.lockedHosts.includes(host) || rule),
        );
        return {
          ok: true,
          enabled: Boolean(state.websiteLockEnabled),
          locked: isProtected && !activeLease,
          isProtected,
          lease: activeLease,
          rule,
          lockEpoch: state.lockEpoch,
          rulesRevision: state.rulesRevision,
        };
      }

      case 'siteLock:unlock': {
        const resolved = await resolveSenderContext(message, sender);
        if (resolved.error) return resolved.error;
        const { origin } = resolved;
        let { tabId } = resolved;

        const mode = message.mode === undefined ? 'face' : message.mode;
        if (mode !== 'face' && mode !== 'ownerAuth') {
          return validationFailure('Unsupported unlock mode.');
        }

        const requestId = typeof message.requestId === 'string' && message.requestId
          ? message.requestId
          : `unlock-${now()}-${Math.random().toString(16).slice(2)}`;
        const unlockGeneration = lockGeneration;

        if (mode === 'face') {
          pendingFaceUnlocks.set(requestId, {
            origin,
            tabId: isValidTabId(tabId) ? tabId : null,
            isTabSender: Boolean(sender?.tab),
          });
        }

        let response;
        try {
          const sendOptions = { requestId };
          if (mode === 'face' && !sender?.tab && typeof message.clientId === 'string' && message.clientId) {
            sendOptions.clientId = message.clientId;
          }
          response = await broker.send({ command: 'unlockSite', origin, mode }, sendOptions);
        } catch (error) {
          return validationFailure(
            error?.message || 'Could not unlock website.',
            error?.errorCode || 'internalError',
            error?.settingsTarget ?? null,
          );
        } finally {
          pendingFaceUnlocks.delete(requestId);
        }

        const unlockedOrigin = siteOrigin(response?.origin ?? origin);
        if (!response?.unlocked || unlockedOrigin !== origin) {
          return validationFailure('Invalid unlock response from Gaze.');
        }

        if (response.relockPolicy === 'everyTime' && !isValidTabId(tabId) && chromeApi.tabs?.query) {
          const [active] = await chromeApi.tabs.query({ active: true, currentWindow: true }).catch(() => []);
          if (isValidTabId(active?.id) && siteOrigin(active?.url) === unlockedOrigin) {
            tabId = active.id;
          }
        }
        if (response.relockPolicy === 'everyTime' && !isValidTabId(tabId)) {
          return validationFailure('A valid tab matching this origin is required for per-tab unlock.');
        }

        const commitResult = await enqueue(async () => {
          const state = await readLockSession();
          if (lockGeneration !== unlockGeneration) {
            return { error: validationFailure('Website unlock was cancelled because sites were locked.', 'cancelled') };
          }
          if (state.websiteLockEnabled === false) {
            return { error: validationFailure('Website Lock is disabled.', 'cancelled') };
          }
          if (typeof state.lockEpoch === 'string' && state.lockEpoch && state.lockEpoch !== response.lockEpoch) {
            return { error: validationFailure('Website unlock expired before completion.', 'cancelled') };
          }
          const host = unlockedOrigin.slice('https://'.length);
          if (state.rulesRevision !== null && !state.lockedHosts.includes(host) && !state.lockRulesByHost[host]) {
            return { error: validationFailure('Website Lock rule was removed.', 'cancelled') };
          }
          if (response.relockPolicy === 'everyTime' && chromeApi.tabs?.get) {
            const targetTab = await chromeApi.tabs.get(tabId).catch(() => null);
            if (!targetTab || (targetTab.url !== undefined && siteOrigin(targetTab.url) !== unlockedOrigin)) {
              return { error: validationFailure('The target tab closed or navigated away before unlock completed.', 'cancelled') };
            }
          }

          const created = createLease({
            origin: unlockedOrigin,
            tabId,
            lockEpoch: response.lockEpoch,
            relockPolicy: response.relockPolicy,
            ttlSeconds: response.ttlSeconds,
            verifiedFaceName: response.verifiedFaceName,
            nowMs: now(),
          });
          const nextLeases = { ...state.siteLeases, [created.key]: created };
          const nextLockedHosts = state.lockedHosts.includes(host)
            ? state.lockedHosts
            : [...state.lockedHosts, host];
          const updatedState = {
            ...state,
            websiteLockEnabled: true,
            lockEpoch: response.lockEpoch,
            lockedHosts: nextLockedHosts,
            siteLeases: nextLeases,
          };
          await writeLockSession(updatedState);
          await _reconcileAlarms({ relockExpired: false, stateSnapshot: updatedState });
          await sendUnlockedForOrigin(unlockedOrigin, created, {
            targetTabId: created.relockPolicy === 'everyTime' ? tabId : null,
          });
          if (created.relockPolicy === 'everyTime' && isValidTabId(tabId)) {
            const tab = await chromeApi.tabs?.get?.(tabId).catch(() => null);
            if (tab) await refreshBadgeForTab(tab, updatedState);
          } else {
            await refreshBadgesForOrigins([unlockedOrigin], updatedState);
          }
          return { lease: created };
        });

        if (commitResult.error) return commitResult.error;

        return {
          ok: true,
          unlocked: true,
          origin: unlockedOrigin,
          lease: commitResult.lease,
        };
      }

      case 'siteLock:sync': {
        if (sender?.tab) {
          return validationFailure('This operation is only allowed from the Gaze popup.');
        }
        const hasValidMutationSyncWindow = () => {
          if (activeSyncPromise || syncDirty || lastMutationSyncMs === null) {
            return false;
          }
          const elapsed = now() - lastMutationSyncMs;
          return elapsed >= 0 && elapsed < 500;
        };
        if (hasValidMutationSyncWindow()) {
          const mutationSyncMs = lastMutationSyncMs;
          const state = await readLockSession();
          if (
            hasValidMutationSyncWindow()
            && lastMutationSyncMs === mutationSyncMs
            && state.websiteLockEnabled === true
          ) {
            return {
              ok: true,
              enabled: true,
              lockEpoch: state.lockEpoch,
              rulesRevision: state.rulesRevision,
              lockedHosts: state.lockedHosts,
              pendingPermissionHosts: state.pendingPermissionHosts,
              rules: Object.values(state.lockRulesByHost),
            };
          }
        }
        try {
          const synced = await syncLockedSites();
          return { ok: true, ...synced };
        } catch (error) {
          return validationFailure(
            error?.message || 'Could not sync Website Lock rules.',
            error?.errorCode || 'internalError',
            error?.settingsTarget ?? null,
          );
        }
      }

      case 'siteLock:lockAll': {
        if (sender?.tab) {
          return validationFailure('This operation is only allowed from the Gaze popup.');
        }
        await lockAllSites({ flash: Boolean(message.flash) });
        return { ok: true, lockedAll: true };
      }

      case 'siteLock:pendingPermissions': {
        if (sender?.tab) {
          return validationFailure('This operation is only allowed from the Gaze popup.');
        }
        let state = await readLockSession();
        if (state.websiteLockEnabled === undefined && message.refresh !== false) {
          try {
            await syncLockedSites();
            state = await readLockSession();
          } catch (error) {
            return validationFailure(
              error?.message || 'Could not inspect Website Lock permissions.',
              error?.errorCode || 'temporarilyUnavailable',
              error?.settingsTarget ?? null,
            );
          }
        }
        const granted = await getGrantedOriginsSet();
        const pendingPermissionHosts = state.websiteLockEnabled === true
          ? state.pendingPermissionHosts.filter(host => !hasOriginPermission(granted, originPattern(`https://${host}`)))
          : [];
        return {
          ok: true,
          enabled: Boolean(state.websiteLockEnabled),
          lockedHosts: state.lockedHosts,
          pendingPermissionHosts,
        };
      }

      default:
        return null;
    }
  }

  return {
    syncLockedSites,
    lockAllSites,
    reconcileAlarms,
    seedLease,
    readLockSession,
    handleMessage,
    whenIdle,
    getOriginBadgeContext,
    hasLockedHosts,
    refreshLockedTabBadges,
  };
}

export function initBackground(chromeApi, options = {}) {
  let broker = null;
  let lockController = null;
  let cachedHasTabsPermission = null;
  let inFlightTabsPermissionCheck = null;
  let tabsPermissionGeneration = 0;

  async function refreshHasTabsPermission() {
    if (!chromeApi.permissions?.contains) {
      cachedHasTabsPermission = false;
      return false;
    }
    if (!inFlightTabsPermissionCheck) {
      const generation = tabsPermissionGeneration;
      const pending = (async () => {
        try {
          const granted = Boolean(await chromeApi.permissions.contains({ permissions: ['tabs'] }));
          if (tabsPermissionGeneration === generation) {
            cachedHasTabsPermission = granted;
          }
          return cachedHasTabsPermission ?? granted;
        } catch {
          if (tabsPermissionGeneration === generation) {
            cachedHasTabsPermission = false;
          }
          return false;
        } finally {
          if (inFlightTabsPermissionCheck === pending) {
            inFlightTabsPermissionCheck = null;
          }
        }
      })();
      inFlightTabsPermissionCheck = pending;
    }
    return inFlightTabsPermissionCheck;
  }

  async function getHasTabsPermission() {
    return cachedHasTabsPermission ?? refreshHasTabsPermission();
  }

  async function updateBadgeForTab(tab, {
    waitForLockQueue = true,
    stateSnapshot = null,
    hasTabsPermission = null,
  } = {}) {
    if (!broker || broker.isFlashActive()) return;
    if (!tab || typeof tab.id !== 'number') return;

    if (waitForLockQueue) {
      await lockController?.whenIdle?.();
      if (broker.isFlashActive()) return;
    }

    const origin = siteOrigin(tab.url);
    const lockState = origin ? await lockController?.getOriginBadgeContext?.(origin, tab, stateSnapshot) : null;
    if (lockState?.isLocked) {
      const badge = computeBadgeState({
        isLocked: true,
        hasUnlockedLease: lockState.hasUnlockedLease,
        accountCount: 0,
      });
      await broker.setTabBadgeState(tab.id, {
        text: badge.text,
        color: badge.color,
        textColor: '#ffffff',
      });
      return;
    }

    const hasTabs = typeof hasTabsPermission === 'boolean'
      ? hasTabsPermission
      : await getHasTabsPermission();

    if (!hasTabs) {
      if (broker.hasTabBadgeOverride?.(tab.id)) {
        await broker.clearTabOverride(tab.id);
      }
      return;
    }

    if (!origin) {
      if (!broker.isFlashActive()) {
        await broker.clearTabOverride(tab.id);
      }
      return;
    }

    const existingIndex = broker.getHostIndex
      ? await broker.getHostIndex().catch(() => null)
      : (await chromeApi.storage.session.get('hostIndex').catch(() => ({})))?.hostIndex ?? null;
    if (!existingIndex) {
      try {
        await broker.refreshHostIndex({ origin });
      } catch {
        return;
      }
    }

    const count = await broker.lookupHostCount(origin);
    if (broker.isFlashActive() || cachedHasTabsPermission === false) return;
    const badge = computeBadgeState({
      isLocked: false,
      hasUnlockedLease: false,
      accountCount: count,
    });
    await broker.setTabBadge(tab.id, badge.text ? Number(badge.text) : 0);
  }

  async function syncActiveTabBadge() {
    try {
      await lockController?.whenIdle?.();
      tabsPermissionGeneration += 1;
      inFlightTabsPermissionCheck = null;
      const hasTabs = await refreshHasTabsPermission();
      if (hasTabs) {
        const stateSnapshot = (await lockController?.readLockSession?.()) ?? null;
        const openTabs = await chromeApi.tabs.query({});
        for (const tab of openTabs ?? []) {
          if (broker?.isFlashActive() || cachedHasTabsPermission !== true) return;
          await updateBadgeForTab(tab, {
            waitForLockQueue: false,
            stateSnapshot,
            hasTabsPermission: true,
          });
        }
        return;
      }
      await lockController?.refreshLockedTabBadges?.();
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

  lockController = createLockController(chromeApi, broker, {
    updateBadgeForTab,
    ...options,
  });

  chromeApi.runtime.onMessage.addListener((message, sender, sendResponse) => {
    if (sender?.id && sender.id !== chromeApi.runtime.id) return false;
    const handler = typeof message?.type === 'string' && message.type.startsWith('siteLock:')
      ? lockController.handleMessage(message, sender)
      : broker.handleMessage(message, sender);
    Promise.resolve(handler).then(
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
      await lockController.whenIdle();
      const hasTabs = await getHasTabsPermission();
      const stateSnapshot = await lockController.readLockSession();
      const hasLocks = await lockController.hasLockedHosts(stateSnapshot);
      if (!hasTabs && !hasLocks) return;
      const tab = await chromeApi.tabs.get(activeInfo.tabId);
      await updateBadgeForTab(tab, {
        waitForLockQueue: false,
        stateSnapshot,
        hasTabsPermission: hasTabs,
      });
    })().catch(() => {});
  });

  chromeApi.tabs?.onUpdated?.addListener?.((tabId, changeInfo, tab) => {
    if (changeInfo.url || changeInfo.status === 'complete') {
      void (async () => {
        const hasTabsInitial = await getHasTabsPermission();
        if (!hasTabsInitial) {
          await lockController.whenIdle();
          const hasTabsAfterIdle = await getHasTabsPermission();
          if (!hasTabsAfterIdle) {
            const stateSnapshot = await lockController.readLockSession();
            if (!(await lockController.hasLockedHosts(stateSnapshot))) return;
            await updateBadgeForTab(tab, {
              waitForLockQueue: false,
              stateSnapshot,
              hasTabsPermission: false,
            });
            return;
          }
        }
        await updateBadgeForTab(tab);
      })().catch(() => {});
    }
  });

  chromeApi.tabs?.onRemoved?.addListener?.(tabId => {
    broker.forgetTabBadge(tabId);
  });

  chromeApi.permissions?.onAdded?.addListener?.(added => {
    if (!added?.permissions || added.permissions.includes('tabs')) {
      tabsPermissionGeneration += 1;
      inFlightTabsPermissionCheck = null;
      cachedHasTabsPermission = added?.permissions?.includes('tabs') ? true : null;
    }
    void syncActiveTabBadge();
  });

  chromeApi.permissions?.onRemoved?.addListener?.(removed => {
    if (removed?.permissions?.includes('tabs')) {
      tabsPermissionGeneration += 1;
      inFlightTabsPermissionCheck = null;
      cachedHasTabsPermission = false;
      void refreshHasTabsPermission();
      void broker.handleMessage({ type: 'badge:refreshHostIndex', enabled: false });
    }
  });

  chromeApi.runtime?.onStartup?.addListener?.(() => {
    void lockController.syncLockedSites().catch(() => {});
    void syncActiveTabBadge();
  });

  chromeApi.runtime?.onInstalled?.addListener?.(() => {
    void lockController.syncLockedSites().catch(() => {});
    void syncActiveTabBadge();
  });

  return { broker, lockController, updateBadgeForTab, syncActiveTabBadge };
}

if (
  typeof globalThis.chrome !== 'undefined'
  && globalThis.chrome?.runtime?.connectNative
  && globalThis.chrome?.storage?.session
  && globalThis.chrome?.action
) {
  initBackground(globalThis.chrome);
}
