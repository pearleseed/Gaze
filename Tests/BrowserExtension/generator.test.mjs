import test from 'node:test';
import assert from 'node:assert/strict';
import { generatePassword } from '../../BrowserExtension/generator.mjs';

test('generatePassword defaults to length 20 and satisfies bounds 12...64', () => {
  const defaultPwd = generatePassword();
  assert.equal(defaultPwd.length, 20);
  assert.equal(generatePassword({ length: 12 }).length, 12);
  assert.equal(generatePassword({ length: 64 }).length, 64);

  for (const invalidLength of [0, 11, 65, 12.5, NaN, -1]) {
    assert.throws(() => generatePassword({ length: invalidLength }), RangeError);
  }
});

test('generatePassword guarantees every enabled character class across 50 runs', () => {
  for (let i = 0; i < 50; i += 1) {
    const pwd = generatePassword({ length: 16 });
    assert.equal(pwd.length, 16);
    assert.match(pwd, /[A-Z]/, 'missing uppercase');
    assert.match(pwd, /[a-z]/, 'missing lowercase');
    assert.match(pwd, /[0-9]/, 'missing digit');
    assert.match(pwd, /[^A-Za-z0-9]/, 'missing symbol');
  }

  const digitsOnly = generatePassword({ length: 12, uppercase: false, lowercase: false, digits: true, symbols: false });
  assert.match(digitsOnly, /^[0-9]{12}$/);

  const lettersOnly = generatePassword({ length: 14, uppercase: true, lowercase: true, digits: false, symbols: false });
  assert.match(lettersOnly, /^[A-Za-z]{14}$/);
  assert.match(lettersOnly, /[A-Z]/);
  assert.match(lettersOnly, /[a-z]/);
});

test('generatePassword rejects when all character classes are disabled', () => {
  assert.throws(
    () => generatePassword({ uppercase: false, lowercase: false, digits: false, symbols: false }),
    Error,
  );
});

test('generatePassword batches crypto.getRandomValues instead of calling it once per character', () => {
  const original = globalThis.crypto.getRandomValues.bind(globalThis.crypto);
  let calls = 0;
  const descriptor = Object.getOwnPropertyDescriptor(globalThis.crypto, 'getRandomValues');
  Object.defineProperty(globalThis.crypto, 'getRandomValues', {
    configurable: true,
    value(arr) {
      calls += 1;
      return original(arr);
    },
  });
  try {
    const pw = generatePassword({ length: 32 });
    assert.equal(pw.length, 32);
    // 1 batched Uint32Array call (at most 2 on extreme rejection luck) instead of ~64+ calls.
    assert.ok(calls <= 2, `Expected batched getRandomValues (<=2 calls), got ${calls}`);
  } finally {
    if (descriptor) Object.defineProperty(globalThis.crypto, 'getRandomValues', descriptor);
    else delete globalThis.crypto.getRandomValues;
  }
});
