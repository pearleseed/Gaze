import test from 'node:test';
import assert from 'node:assert/strict';
import {
  clearClipboardWithStatus,
  performSaveRequest,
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
