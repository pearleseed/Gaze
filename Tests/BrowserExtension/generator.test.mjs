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
