import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import {
  clearClipboardWithStatus,
  performMutateLockRule,
  performSaveRequest,
  performSiteUnlock,
  requestOriginPermissionAndLock,
  requestPendingHostPermission,
  setTabsBadgePreference,
  writeClipboardText,
} from '../../BrowserExtension/popup.mjs';

test('writeClipboardText does not use empty execCommand copy fallback and clearClipboardWithStatus reports failure honestly', async () => {
  let execCalled = false;
  const fakeDoc = {
    createElement() {
      return {
        value: '',
        style: {},
        setAttribute() {},
        select() {},
        remove() {},
      };
    },
    body: { append() {} },
    execCommand() {
      execCalled = true;
      return false;
    },
  };
  const rejectingClipboard = {
    async writeText() {
      throw new Error('Document is not focused.');
    },
  };

  const cleared = await writeClipboardText('', { clipboard: rejectingClipboard, doc: fakeDoc });
  assert.equal(cleared, false);
  assert.equal(execCalled, false);

  const status = await clearClipboardWithStatus(v => writeClipboardText(v, { clipboard: rejectingClipboard, doc: fakeDoc }));
  assert.equal(status.cleared, false);
  assert.match(status.message, /clear it manually/i);
  assert.doesNotMatch(status.message, /^Clipboard cleared\.$/);
});

test('clearClipboardWithStatus reports cleared when clipboard writeText succeeds', async () => {
  const written = [];
  const workingClipboard = {
    async writeText(val) {
      written.push(val);
    },
  };

  const status = await clearClipboardWithStatus(v => writeClipboardText(v, { clipboard: workingClipboard, doc: null }));
  assert.equal(status.cleared, true);
  assert.equal(status.message, 'Clipboard cleared.');
  assert.deepEqual(written, ['']);
});

test('performSaveRequest clears stored lastActionResult on both save success and in-popup save failure', async () => {
  const sentMessages = [];
  const runtime = {
    async sendMessage(msg) {
      sentMessages.push(msg);
      return { ok: true };
    },
  };

  const okRes = await performSaveRequest({
    payload: { command: 'save', origin: 'https://login.example.com' },
    sendNative: async () => ({ saved: true }),
    runtime,
  });
  assert.equal(okRes.ok, true);
  assert.deepEqual(sentMessages, [{ type: 'status:lastActionResult', clear: true }]);

  sentMessages.length = 0;
  const errRes = await performSaveRequest({
    payload: { command: 'save', origin: 'https://login.example.com' },
    sendNative: async () => {
      const err = new Error('Enter a valid Base32 TOTP secret or otpauth:// URI.');
      err.errorCode = 'validationFailed';
      throw err;
    },
    runtime,
  });
  assert.equal(errRes.ok, false);
  assert.equal(errRes.error.errorCode, 'validationFailed');
  assert.deepEqual(sentMessages, [{ type: 'status:lastActionResult', clear: true }]);
});

test('requestOriginPermissionAndLock requests origin permission synchronously before native mutateLockRule and syncs on grant', async () => {
  const events = [];
  const permissions = {
    request(arg) {
      events.push({ step: 'permissions.request', arg });
      return Promise.resolve(true);
    },
  };
  const runtime = {
    async sendMessage(msg) {
      events.push({ step: 'runtime.sendMessage', msg });
      return { ok: true };
    },
  };
  const sendNative = async payload => {
    events.push({ step: 'sendNative', payload });
    return { ok: true, action: 'add', origin: payload.origin };
  };

  const promise = requestOriginPermissionAndLock({
    origin: 'https://mail.google.com',
    permissions,
    sendNative,
    runtime,
  });
  // Must have called permissions.request synchronously on the first tick (preserving user gesture)
  assert.equal(events[0]?.step, 'permissions.request');
  assert.deepEqual(events[0]?.arg, { origins: ['https://mail.google.com/*'] });

  const result = await promise;
  assert.equal(result.ok, true);
  assert.deepEqual(
    events.map(e => e.step),
    ['permissions.request', 'sendNative', 'runtime.sendMessage', 'runtime.sendMessage'],
  );
  assert.deepEqual(events[1].payload, {
    command: 'mutateLockRule',
    action: 'add',
    origin: 'https://mail.google.com',
  });
  assert.deepEqual(events[2].msg, { type: 'status:lastActionResult', clear: true });
  assert.deepEqual(events[3].msg, { type: 'siteLock:sync' });

  // Denied permission does not invoke native host
  events.length = 0;
  const denied = await requestOriginPermissionAndLock({
    origin: 'https://mail.google.com',
    permissions: {
      request(arg) {
        events.push({ step: 'permissions.request', arg });
        return Promise.resolve(false);
      },
    },
    sendNative,
    runtime,
  });
  assert.equal(denied.ok, false);
  assert.equal(denied.cancelled, true);
  assert.equal(events.length, 1);
});

test('requestPendingHostPermission and setTabsBadgePreference invoke chrome.permissions synchronously and sync background', async () => {
  const events = [];
  const runtime = {
    async sendMessage(msg) {
      events.push({ step: 'runtime.sendMessage', msg });
      return { ok: true };
    },
  };

  const pendingPromise = requestPendingHostPermission({
    host: 'bank.example.com',
    permissions: {
      request(arg) {
        events.push({ step: 'permissions.request', arg });
        return Promise.resolve(true);
      },
    },
    runtime,
  });
  assert.deepEqual(events[0], {
    step: 'permissions.request',
    arg: { origins: ['https://bank.example.com/*'] },
  });
  const pendingResult = await pendingPromise;
  assert.equal(pendingResult.ok, true);
  assert.deepEqual(events[1], { step: 'runtime.sendMessage', msg: { type: 'siteLock:sync' } });

  events.length = 0;
  const deniedBadge = await setTabsBadgePreference({
    enabled: true,
    origin: 'https://bank.example.com',
    tabId: 5,
    permissions: {
      request(arg) {
        events.push({ step: 'permissions.request', arg });
        return Promise.resolve(false);
      },
      remove() {
        throw new Error('should not remove');
      },
    },
    runtime,
  });
  assert.equal(deniedBadge.enabled, false);
  assert.equal(deniedBadge.denied, true);
  assert.deepEqual(events[1], {
    step: 'runtime.sendMessage',
    msg: { type: 'badge:refreshHostIndex', enabled: false, origin: 'https://bank.example.com', tabId: 5 },
  });

  events.length = 0;
  const removedBadge = await setTabsBadgePreference({
    enabled: false,
    origin: 'https://bank.example.com',
    tabId: 5,
    permissions: {
      request() {
        throw new Error('should not request');
      },
      remove(arg) {
        events.push({ step: 'permissions.remove', arg });
        return Promise.resolve(true);
      },
    },
    runtime,
  });
  assert.equal(removedBadge.enabled, false);
  assert.deepEqual(events[0], { step: 'permissions.remove', arg: { permissions: ['tabs'] } });
  assert.deepEqual(events[1], {
    step: 'runtime.sendMessage',
    msg: { type: 'badge:refreshHostIndex', enabled: false, origin: 'https://bank.example.com', tabId: 5 },
  });
});

test('performMutateLockRule clears lastActionResult and popup UI avoids innerHTML', async () => {
  const sentMessages = [];
  const runtime = {
    async sendMessage(msg) {
      sentMessages.push(msg);
      return { ok: true };
    },
  };
  const res = await performMutateLockRule({
    payload: { command: 'mutateLockRule', action: 'remove', origin: 'https://mail.google.com' },
    sendNative: async () => {
      const err = new Error('Owner verification was cancelled.');
      err.errorCode = 'ownerAuthCancelled';
      throw err;
    },
    runtime,
  });
  assert.equal(res.ok, false);
  assert.equal(res.error.errorCode, 'ownerAuthCancelled');
  assert.deepEqual(sentMessages, [{ type: 'status:lastActionResult', clear: true }]);

  const popupJs = fs.readFileSync(new URL('../../BrowserExtension/popup.mjs', import.meta.url), 'utf8');
  const popupHtml = fs.readFileSync(new URL('../../BrowserExtension/popup.html', import.meta.url), 'utf8');
  assert.doesNotMatch(popupJs, /\binnerHTML\b/);
  for (const id of [
    'lock-pending-card',
    'lock-this-site',
    'lock-relock-policy',
    'lock-face-scope',
    'lock-remove-site',
    'lock-all-tabs',
    'lock-tabs-badge-toggle',
  ]) {
    assert.match(popupHtml, new RegExp(`id="${id}"`));
  }
});

test('permission request rejections return structured failure and performSiteUnlock clears lastActionResult', async () => {
  let nativeCalled = false;
  let syncCalled = false;
  const runtimeNoSync = {
    async sendMessage(msg) {
      if (msg?.type === 'siteLock:sync') syncCalled = true;
      return { ok: true };
    },
  };

  const lockErr = await requestOriginPermissionAndLock({
    origin: 'https://mail.google.com',
    permissions: {
      request() {
        return Promise.reject(new Error('Permission prompt closed.'));
      },
    },
    sendNative: async () => {
      nativeCalled = true;
      return { ok: true };
    },
    runtime: runtimeNoSync,
  });
  assert.equal(lockErr.ok, false);
  assert.equal(lockErr.error?.message, 'Permission prompt closed.');
  assert.equal(nativeCalled, false);
  assert.equal(syncCalled, false);

  const pendingErr = await requestPendingHostPermission({
    host: 'bank.example.com',
    permissions: {
      request() {
        return Promise.reject(new Error('Popup lost focus.'));
      },
    },
    runtime: runtimeNoSync,
  });
  assert.equal(pendingErr.ok, false);
  assert.equal(pendingErr.error?.message, 'Popup lost focus.');
  assert.equal(syncCalled, false);

  // performSiteUnlock clears lastActionResult on ownerAuth success
  const messages = [];
  const unlockOk = await performSiteUnlock({
    origin: 'https://mail.google.com',
    tabId: 10,
    mode: 'ownerAuth',
    requestId: 'req-1',
    clientId: 'client-1',
    runtime: {
      async sendMessage(msg) {
        messages.push(msg);
        if (msg.type === 'siteLock:unlock') {
          return { ok: true, unlocked: true };
        }
        return { ok: true };
      },
    },
  });
  assert.equal(unlockOk.ok, true);
  assert.deepEqual(messages, [
    {
      type: 'siteLock:unlock',
      origin: 'https://mail.google.com',
      tabId: 10,
      mode: 'ownerAuth',
      requestId: 'req-1',
      clientId: 'client-1',
    },
    { type: 'status:lastActionResult', clear: true },
  ]);

  // performSiteUnlock clears lastActionResult even when sendMessage rejects
  messages.length = 0;
  await assert.rejects(
    performSiteUnlock({
      origin: 'https://mail.google.com',
      mode: 'ownerAuth',
      runtime: {
        async sendMessage(msg) {
          messages.push(msg);
          if (msg.type === 'siteLock:unlock') {
            throw new Error('Background unavailable.');
          }
          return { ok: true };
        },
      },
    }),
    /Background unavailable\./,
  );
  assert.equal(messages.length, 2);
  assert.deepEqual(messages[1], { type: 'status:lastActionResult', clear: true });
});
