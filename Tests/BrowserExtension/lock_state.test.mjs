import test from 'node:test';
import assert from 'node:assert/strict';
import {
  originPattern,
  leaseKey,
  createLease,
  isLeaseActive,
  leasesToRevokeOnFocusChange,
  leasesToRevokeOnTabClose,
  nextExpiryMs,
  computeBadgeState,
} from '../../BrowserExtension/lock_state.mjs';

test('originPattern formats normalized HTTPS origin patterns and rejects invalid origins cleanly', () => {
  assert.equal(originPattern('https://mail.google.com'), 'https://mail.google.com/*');
  assert.equal(originPattern('https://MAIL.Google.com:443/mail/u/0/'), 'https://mail.google.com/*');

  for (const invalid of [
    '',
    '   ',
    null,
    undefined,
    'http://mail.google.com',
    'https://localhost',
    'https://127.0.0.1',
    'https://user@mail.google.com',
    'https://mail.google.com:8443',
    'chrome://settings',
    'chrome-extension://abcdef',
    'https://mail.google.com\\evil.com',
  ]) {
    assert.equal(originPattern(invalid), null, `expected null for ${String(invalid)}`);
  }
});

test('leaseKey scopes keys by relockPolicy and validates inputs', () => {
  assert.equal(leaseKey('https://mail.google.com', 'afterFiveMinutes', 10), 'https://mail.google.com');
  assert.equal(leaseKey('https://mail.google.com', 'afterFifteenMinutes'), 'https://mail.google.com');
  assert.equal(leaseKey('https://MAIL.google.com:443/inbox', 'onTabClose', 10), 'https://mail.google.com');
  assert.equal(leaseKey('https://mail.google.com', 'everyTime', 10), 'https://mail.google.com#10');
  assert.equal(leaseKey('https://mail.google.com', 'everyTime', 0), 'https://mail.google.com#0');

  assert.equal(leaseKey('http://mail.google.com', 'afterFiveMinutes', 10), null);
  assert.equal(leaseKey('https://mail.google.com', 'everyTime', null), null);
  assert.equal(leaseKey('https://mail.google.com', 'everyTime', -1), null);
  assert.equal(leaseKey('https://mail.google.com', 'everyTime', 1.5), null);
  assert.equal(leaseKey('https://mail.google.com', 'unknownPolicy', 10), null);
});

test('createLease builds normalized lease objects and rejects invalid arguments', () => {
  const timed = createLease({
    origin: 'https://MAIL.google.com:443/inbox',
    tabId: 12,
    lockEpoch: 'epoch-1',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
    verifiedFaceName: 'Nam',
    nowMs: 10_000,
  });

  assert.deepEqual(timed, {
    key: 'https://mail.google.com',
    origin: 'https://mail.google.com',
    tabId: 12,
    lockEpoch: 'epoch-1',
    relockPolicy: 'afterFiveMinutes',
    unlockedAtMs: 10_000,
    expiresAtMs: 310_000,
    verifiedFaceName: 'Nam',
  });

  const defaultedFive = createLease({
    origin: 'https://mail.google.com',
    lockEpoch: 'epoch-1',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 5_000,
  });
  assert.equal(defaultedFive.expiresAtMs, 305_000);
  assert.equal(defaultedFive.tabId, null);

  const defaultedFifteen = createLease({
    origin: 'https://mail.google.com',
    lockEpoch: 'epoch-1',
    relockPolicy: 'afterFifteenMinutes',
    nowMs: 5_000,
  });
  assert.equal(defaultedFifteen.expiresAtMs, 905_000);

  const onTabClose = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'epoch-1',
    relockPolicy: 'onTabClose',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1_000,
  });
  assert.equal(onTabClose.expiresAtMs, null);

  assert.throws(() => createLease({
    origin: 'http://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 1000,
  }));
  assert.throws(() => createLease({
    origin: 'https://mail.google.com',
    tabId: null,
    lockEpoch: 'e1',
    relockPolicy: 'everyTime',
    nowMs: 1000,
  }));
  assert.throws(() => createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: '',
    relockPolicy: 'afterFiveMinutes',
    nowMs: 1000,
  }));
});

test('everyTime leases are tab-scoped and revoked on tab switch or macOS app switch (WINDOW_ID_NONE)', () => {
  const lease = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'everyTime',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.equal(lease.key, 'https://mail.google.com#10');
  const map = { 10: 1, 11: 1, 20: 2 };
  assert.deepEqual(leasesToRevokeOnFocusChange([lease], { activeTabId: 10, focusedWindowId: 1, tabWindowMap: map }), []);
  assert.deepEqual(leasesToRevokeOnFocusChange([lease], { activeTabId: 11, focusedWindowId: 1, tabWindowMap: map }), [lease.key]);
  assert.deepEqual(leasesToRevokeOnFocusChange([lease], { activeTabId: 10, focusedWindowId: -1, tabWindowMap: map }), [lease.key]);
  assert.deepEqual(leasesToRevokeOnFocusChange([lease], { activeTabId: 20, focusedWindowId: 2, tabWindowMap: map }), [lease.key]);
  // Even if activeTabId lags, switching focus to another window revokes the everyTime lease.
  assert.deepEqual(leasesToRevokeOnFocusChange([lease], { activeTabId: 10, focusedWindowId: 2, tabWindowMap: map }), [lease.key]);
  // Supports Map-based tabWindowMap and leaves non-everyTime leases untouched.
  const timed = createLease({
    origin: 'https://www.notion.so',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.deepEqual(
    leasesToRevokeOnFocusChange([lease, timed], {
      activeTabId: 10,
      focusedWindowId: 1,
      tabWindowMap: new Map([[10, 1], [11, 1]]),
    }),
    []
  );
  assert.deepEqual(
    leasesToRevokeOnFocusChange([lease, timed], {
      activeTabId: 11,
      focusedWindowId: 1,
      tabWindowMap: new Map([[10, 1], [11, 1]]),
    }),
    [lease.key]
  );
});

test('onTabClose leases are origin-scoped and persist until the last tab for that origin closes', () => {
  const lease = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'onTabClose',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.equal(lease.key, 'https://mail.google.com');
  assert.deepEqual(
    leasesToRevokeOnTabClose([lease], {
      closedTabId: 10,
      closedOrigin: 'https://mail.google.com',
      remainingTabCountForOrigin: 1,
    }),
    []
  );
  assert.deepEqual(
    leasesToRevokeOnTabClose([lease], {
      closedTabId: 11,
      closedOrigin: 'https://mail.google.com',
      remainingTabCountForOrigin: 0,
    }),
    [lease.key]
  );
});

test('a batch of closed origins revokes only their onTabClose leases and the closed tab', () => {
  const make = (origin, relockPolicy, tabId) => createLease({ origin, relockPolicy, tabId, lockEpoch: 'e1' });
  const a = 'https://a.example.com';
  const b = 'https://b.example.com';
  const leases = [
    make(a, 'onTabClose'), make(b, 'onTabClose'), make('https://c.example.com', 'onTabClose'),
    make(a, 'everyTime', 10), make(b, 'everyTime', 11), make(a, 'afterFiveMinutes'),
  ];
  assert.deepEqual(leasesToRevokeOnTabClose(leases, {
    closedTabId: 10, closedOrigins: new Set([a, b]),
  }), [a, b, `${a}#10`]);
});

test('leasesToRevokeOnTabClose revokes everyTime for the closed tab and keeps timed leases alive', () => {
  const everyTime = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'everyTime',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  const timed = createLease({
    origin: 'https://chatgpt.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'afterFifteenMinutes',
    ttlSeconds: 900,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });

  assert.deepEqual(
    leasesToRevokeOnTabClose([everyTime, timed], {
      closedTabId: 10,
      closedOrigin: 'https://mail.google.com',
      remainingTabCountForOrigin: 2,
    }),
    [everyTime.key]
  );
  assert.deepEqual(
    leasesToRevokeOnTabClose([everyTime, timed], {
      closedTabId: 11,
      closedOrigin: 'https://chatgpt.com',
      remainingTabCountForOrigin: 0,
    }),
    []
  );
});

test('timed leases expire cleanly and stale lockEpoch invalidates every policy immediately', () => {
  const timed = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.equal(isLeaseActive(timed, { nowMs: 300_999, lockEpoch: 'e1', tabId: 10 }), true);
  assert.equal(isLeaseActive(timed, { nowMs: 301_000, lockEpoch: 'e1', tabId: 10 }), false);
  assert.equal(isLeaseActive(timed, { nowMs: 2000, lockEpoch: 'e2', tabId: 10 }), false);
  assert.equal(isLeaseActive(timed, { nowMs: 2000, lockEpoch: undefined, tabId: 10 }), false);
  assert.equal(isLeaseActive(null, { nowMs: 2000, lockEpoch: 'e1', tabId: 10 }), false);

  const everyTime = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'everyTime',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', tabId: 10 }), true);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', tabId: 11 }), false);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', activeTabId: 10, focusedWindowId: 1 }), true);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', activeTabId: 11, focusedWindowId: 1 }), false);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', activeTabId: 10, focusedWindowId: -1 }), false);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e1', tabId: 10, focusedWindowId: -1 }), false);
  assert.equal(isLeaseActive(everyTime, { nowMs: 2000, lockEpoch: 'e2', tabId: 10 }), false);

  const onTabClose = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'onTabClose',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  assert.equal(isLeaseActive(onTabClose, { nowMs: 2000, lockEpoch: 'e1', tabId: 99, focusedWindowId: -1 }), true);
  assert.equal(isLeaseActive(onTabClose, { nowMs: 2000, lockEpoch: 'e2', tabId: 10 }), false);
});

test('nextExpiryMs returns the earliest non-expired timestamp at or after nowMs', () => {
  const noExpiry = createLease({
    origin: 'https://mail.google.com',
    tabId: 10,
    lockEpoch: 'e1',
    relockPolicy: 'onTabClose',
    ttlSeconds: null,
    verifiedFaceName: 'Nam',
    nowMs: 1000,
  });
  const expired = createLease({
    origin: 'https://a.example.com',
    tabId: 1,
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
    verifiedFaceName: 'Nam',
    nowMs: 1000, // expires 301_000
  });
  const exact = createLease({
    origin: 'https://b.example.com',
    tabId: 2,
    lockEpoch: 'e1',
    relockPolicy: 'afterFiveMinutes',
    ttlSeconds: 300,
    verifiedFaceName: 'Nam',
    nowMs: 200_000, // expires 500_000
  });
  const later = createLease({
    origin: 'https://c.example.com',
    tabId: 3,
    lockEpoch: 'e1',
    relockPolicy: 'afterFifteenMinutes',
    ttlSeconds: 900,
    verifiedFaceName: 'Nam',
    nowMs: 100_000, // expires 1_000_000
  });

  assert.equal(nextExpiryMs([], 1000), null);
  assert.equal(nextExpiryMs([noExpiry], 1000), null);
  assert.equal(nextExpiryMs([expired], 400_000), null);
  assert.equal(nextExpiryMs([noExpiry, expired, later, exact], 500_000), 500_000);
  assert.equal(nextExpiryMs([noExpiry, expired, later, exact], 500_001), 1_000_000);
});

test('computeBadgeState prioritizes lock/unlock state over saved account counts', () => {
  const locked = computeBadgeState({ isLocked: true, hasUnlockedLease: false, accountCount: 3 });
  assert.equal(locked.text, 'LOCK');
  assert.match(locked.color, /^#[0-9a-f]{6}$/i);

  const unlocked = computeBadgeState({ isLocked: true, hasUnlockedLease: true, accountCount: 3 });
  assert.equal(unlocked.text, 'OPEN');
  assert.match(unlocked.color, /^#[0-9a-f]{6}$/i);
  assert.notEqual(unlocked.color, locked.color);

  const unlockedExplicit = computeBadgeState({ isLocked: false, hasUnlockedLease: true, accountCount: 0 });
  assert.equal(unlockedExplicit.text, 'OPEN');
  assert.equal(unlockedExplicit.color, unlocked.color);

  const withAccounts = computeBadgeState({ isLocked: false, hasUnlockedLease: false, accountCount: 2 });
  assert.deepEqual(withAccounts, { text: '2', color: '#2563eb' });

  const empty = computeBadgeState({ isLocked: false, hasUnlockedLease: false, accountCount: 0 });
  assert.deepEqual(empty, { text: '', color: '#2563eb' });
});
