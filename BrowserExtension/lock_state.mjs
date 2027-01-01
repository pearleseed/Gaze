import { siteOrigin } from './domains.mjs';

const WINDOW_ID_NONE = -1;

const DEFAULT_TTL_SECONDS = Object.freeze({
  everyTime: null,
  afterFiveMinutes: 300,
  afterFifteenMinutes: 900,
  onTabClose: null,
});

const BADGE_COLORS = Object.freeze({
  locked: '#dc2626',
  unlocked: '#16a34a',
  accounts: '#2563eb',
});

function isValidTabId(tabId) {
  return typeof tabId === 'number' && Number.isInteger(tabId) && tabId >= 0;
}

function isValidPolicy(relockPolicy) {
  return typeof relockPolicy === 'string' && Object.hasOwn(DEFAULT_TTL_SECONDS, relockPolicy);
}

function lookupTabWindow(tabWindowMap, tabId) {
  if (!tabWindowMap) return undefined;
  return tabWindowMap instanceof Map ? tabWindowMap.get(tabId) : tabWindowMap[tabId];
}

/**
 * Returns a Chrome host-permission / match pattern for a valid HTTPS origin,
 * or null if the origin is invalid or insecure.
 */
export function originPattern(origin) {
  const normalized = siteOrigin(origin);
  return normalized ? `${normalized}/*` : null;
}

/**
 * Computes the canonical lease storage key for an origin and relock policy.
 * `everyTime` leases are tab-scoped (`${origin}#${tabId}`); all other policies are origin-scoped.
 */
export function leaseKey(origin, relockPolicy, tabId = null) {
  const normalized = siteOrigin(origin);
  if (!normalized || !isValidPolicy(relockPolicy)) return null;
  if (relockPolicy === 'everyTime') {
    return isValidTabId(tabId) ? `${normalized}#${tabId}` : null;
  }
  return normalized;
}

/**
 * Creates a normalized Website Lock lease record.
 */
export function createLease({
  origin,
  tabId = null,
  lockEpoch,
  relockPolicy,
  ttlSeconds = undefined,
  verifiedFaceName = null,
  nowMs = Date.now(),
} = {}) {
  const normalizedOrigin = siteOrigin(origin);
  if (!normalizedOrigin) {
    throw new TypeError('Invalid origin for Website Lock lease.');
  }
  if (!isValidPolicy(relockPolicy)) {
    throw new TypeError(`Unsupported relockPolicy: ${String(relockPolicy)}`);
  }
  if (typeof lockEpoch !== 'string' || !lockEpoch) {
    throw new TypeError('lockEpoch must be a non-empty string.');
  }
  if (typeof nowMs !== 'number' || !Number.isFinite(nowMs)) {
    throw new RangeError('nowMs must be a finite number.');
  }

  const normalizedTabId = isValidTabId(tabId) ? tabId : null;
  const key = leaseKey(normalizedOrigin, relockPolicy, normalizedTabId);
  if (!key) {
    throw new TypeError('everyTime leases require a valid non-negative integer tabId.');
  }

  const effectiveTtl = ttlSeconds === undefined ? DEFAULT_TTL_SECONDS[relockPolicy] : ttlSeconds;
  let expiresAtMs = null;
  if (effectiveTtl !== null) {
    if (typeof effectiveTtl !== 'number' || !Number.isFinite(effectiveTtl) || effectiveTtl < 0) {
      throw new RangeError('ttlSeconds must be a non-negative finite number or null.');
    }
    expiresAtMs = nowMs + effectiveTtl * 1000;
  }

  const normalizedFaceName =
    typeof verifiedFaceName === 'string' && verifiedFaceName.trim() ? verifiedFaceName.trim() : null;

  return {
    key,
    origin: normalizedOrigin,
    tabId: normalizedTabId,
    lockEpoch,
    relockPolicy,
    unlockedAtMs: nowMs,
    expiresAtMs,
    verifiedFaceName: normalizedFaceName,
  };
}

/**
 * Returns true if a lease is currently active for the given epoch, time, and tab/focus context.
 */
export function isLeaseActive(
  lease,
  { nowMs = Date.now(), lockEpoch, tabId, activeTabId, focusedWindowId } = {}
) {
  if (!lease || typeof lease !== 'object') return false;
  if (typeof lease.lockEpoch !== 'string' || !lease.lockEpoch || lease.lockEpoch !== lockEpoch) {
    return false;
  }
  if (lease.expiresAtMs != null) {
    if (typeof nowMs !== 'number' || !Number.isFinite(nowMs) || nowMs >= lease.expiresAtMs) {
      return false;
    }
  }
  if (lease.relockPolicy === 'everyTime') {
    if (!isValidTabId(lease.tabId)) return false;
    if (tabId != null && lease.tabId !== tabId) return false;
    if (activeTabId != null && lease.tabId !== activeTabId) return false;
    if (focusedWindowId === WINDOW_ID_NONE) return false;
  }
  return true;
}

/**
 * Returns keys of `everyTime` leases that must be revoked due to a tab or window focus change.
 */
export function leasesToRevokeOnFocusChange(
  leases,
  { activeTabId, focusedWindowId, tabWindowMap } = {}
) {
  const revoked = [];
  for (const lease of leases ?? []) {
    if (!lease || lease.relockPolicy !== 'everyTime') continue;
    if (focusedWindowId === WINDOW_ID_NONE) {
      revoked.push(lease.key);
      continue;
    }
    if (activeTabId != null && lease.tabId !== activeTabId) {
      revoked.push(lease.key);
      continue;
    }
    if (
      focusedWindowId != null &&
      tabWindowMap != null &&
      lookupTabWindow(tabWindowMap, lease.tabId) !== focusedWindowId
    ) {
      revoked.push(lease.key);
    }
  }
  return revoked;
}

/**
 * Returns keys of leases that must be revoked when a tab closes. A batched
 * tab lookup supplies the set of canonical origins with no remaining tabs.
 */
export function leasesToRevokeOnTabClose(
  leases,
  { closedTabId, closedOrigin, remainingTabCountForOrigin, closedOrigins } = {}
) {
  const normalizedClosedOrigin = typeof closedOrigin === 'string'
    ? (siteOrigin(closedOrigin) ?? closedOrigin)
    : null;
  const revoked = [];

  for (const lease of leases ?? []) {
    if (!lease) continue;
    if (lease.relockPolicy === 'everyTime') {
      if (closedTabId != null && lease.tabId === closedTabId) {
        revoked.push(lease.key);
      }
      continue;
    }
    if (lease.relockPolicy === 'onTabClose') {
      if (
        closedOrigins?.has(lease.origin) ||
        (normalizedClosedOrigin !== null && lease.origin === normalizedClosedOrigin && remainingTabCountForOrigin === 0)
      ) {
        revoked.push(lease.key);
      }
    }
  }

  return revoked;
}

/**
 * Returns the earliest valid expiration timestamp at or after `nowMs`, or null if none exist.
 */
export function nextExpiryMs(leases, nowMs = Date.now()) {
  if (typeof nowMs !== 'number' || !Number.isFinite(nowMs)) return null;
  let earliest = null;
  for (const lease of leases ?? []) {
    const expiresAtMs = lease?.expiresAtMs;
    if (typeof expiresAtMs !== 'number' || !Number.isFinite(expiresAtMs)) continue;
    if (expiresAtMs < nowMs) continue;
    earliest = earliest === null ? expiresAtMs : Math.min(earliest, expiresAtMs);
  }
  return earliest;
}

/**
 * Computes extension action badge metadata, prioritizing Website Lock state over saved account counts.
 */
export function computeBadgeState({
  isLocked = false,
  hasUnlockedLease = false,
  accountCount = 0,
} = {}) {
  if (hasUnlockedLease) {
    return { text: 'OPEN', color: BADGE_COLORS.unlocked };
  }
  if (isLocked) {
    return { text: 'LOCK', color: BADGE_COLORS.locked };
  }
  const normalizedCount =
    typeof accountCount === 'number' && Number.isFinite(accountCount) && accountCount > 0
      ? Math.floor(accountCount)
      : 0;
  return {
    text: normalizedCount > 0 ? String(normalizedCount) : '',
    color: BADGE_COLORS.accounts,
  };
}
