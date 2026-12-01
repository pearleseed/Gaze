const UPPERCASE = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ';
const LOWERCASE = 'abcdefghijklmnopqrstuvwxyz';
const DIGITS = '0123456789';
const SYMBOLS = '!@#$%^&*()-_=+[]{};:,.<>?';

function randomIndex(max) {
  const limit = Math.floor(0x100000000 / max) * max;
  const buffer = new Uint32Array(1);
  while (true) {
    globalThis.crypto.getRandomValues(buffer);
    if (buffer[0] < limit) {
      return buffer[0] % max;
    }
  }
}

export function generatePassword({
  length = 20,
  uppercase = true,
  lowercase = true,
  digits = true,
  symbols = true,
} = {}) {
  if (!Number.isInteger(length) || length < 12 || length > 64) {
    throw new RangeError('Password length must be an integer between 12 and 64.');
  }

  const groups = [];
  if (uppercase) groups.push(UPPERCASE);
  if (lowercase) groups.push(LOWERCASE);
  if (digits) groups.push(DIGITS);
  if (symbols) groups.push(SYMBOLS);

  if (groups.length === 0) {
    throw new Error('At least one character class must be enabled.');
  }

  const chars = groups.map(group => group[randomIndex(group.length)]);
  const charset = groups.join('');
  while (chars.length < length) {
    chars.push(charset[randomIndex(charset.length)]);
  }

  for (let i = chars.length - 1; i > 0; i -= 1) {
    const j = randomIndex(i + 1);
    [chars[i], chars[j]] = [chars[j], chars[i]];
  }

  return chars.join('');
}
