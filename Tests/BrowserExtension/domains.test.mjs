import test from 'node:test';
import assert from 'node:assert/strict';
import { siteOrigin, registrableDomain, isSameRegistrableDomain } from '../../BrowserExtension/domains.mjs';

const MULTI_LABEL_SUFFIXES = [
  'co.uk', 'org.uk', 'gov.uk', 'ac.uk',
  'com.vn', 'net.vn', 'org.vn', 'edu.vn', 'gov.vn',
  'com.au', 'net.au', 'org.au',
  'co.jp', 'ne.jp', 'or.jp',
  'com.sg', 'com.br', 'com.cn', 'com.tw', 'com.hk',
  'co.kr', 'co.in', 'co.nz', 'co.za',
  'com.mx', 'com.tr', 'co.id', 'com.my', 'com.ph', 'co.th',
];

const SHARED_PLATFORM_SUFFIXES = [
  'github.io', 'pages.dev', 'vercel.app', 'netlify.app', 'herokuapp.com',
  'appspot.com', 'firebaseapp.com', 'web.app', 'azurewebsites.net', 'cloudfront.net',
];

test('siteOrigin accepts normalized HTTPS hosts and rejects insecure or malformed origins', () => {
  assert.equal(siteOrigin('https://LOGIN.example.com:443/path'), 'https://login.example.com');
  for (const invalid of [
    '',
    'http://example.com',
    'https://other@example.com',
    'https://example.com:8443',
    'chrome-extension://test',
    'https://127.0.0.1/login',
    'https://localhost/login',
    'https://example.com./login',
    'https://example.com\\other.com',
  ]) {
    assert.equal(siteOrigin(invalid), null, `expected null for ${invalid}`);
  }
});

test('registrableDomain and isSameRegistrableDomain handle standard and all 30 multi-label public suffixes', () => {
  assert.equal(registrableDomain('login.example.com'), 'example.com');
  assert.equal(registrableDomain('auth.bank.co.uk'), 'bank.co.uk');
  assert.equal(registrableDomain('sso.portal.com.vn'), 'portal.com.vn');
  assert.equal(registrableDomain('  Auth.Bank.Co.UK  '), 'bank.co.uk');
  assert.equal(registrableDomain('https://login.example.com:443/path'), 'example.com');

  assert.equal(isSameRegistrableDomain('login.example.com', 'example.com'), true);
  assert.equal(isSameRegistrableDomain('a.bank.co.uk', 'b.bank.co.uk'), true);
  assert.equal(isSameRegistrableDomain('LOGIN.example.com', 'api.example.com'), true);
  assert.equal(isSameRegistrableDomain('example.com', 'other.com'), false);

  assert.equal(MULTI_LABEL_SUFFIXES.length, 30);
  for (const suffix of MULTI_LABEL_SUFFIXES) {
    assert.equal(registrableDomain(`sub.tenant.${suffix}`), `tenant.${suffix}`);
    assert.equal(registrableDomain(suffix), null);
    assert.equal(isSameRegistrableDomain(`a.${suffix}`, `b.${suffix}`), false);
  }
});

test('shared-hosting tenants never match across tenants on all 10 shared platform suffixes', () => {
  assert.equal(SHARED_PLATFORM_SUFFIXES.length, 10);
  const pairs = [
    ['alice.github.io', 'bob.github.io'],
    ['app1.vercel.app', 'app2.vercel.app'],
    ['a.pages.dev', 'b.pages.dev'],
    ['one.netlify.app', 'two.netlify.app'],
    ['shop.herokuapp.com', 'admin.herokuapp.com'],
    ['a.appspot.com', 'b.appspot.com'],
    ['a.firebaseapp.com', 'b.firebaseapp.com'],
    ['a.web.app', 'b.web.app'],
    ['a.azurewebsites.net', 'b.azurewebsites.net'],
    ['a.cloudfront.net', 'b.cloudfront.net'],
  ];

  for (const [a, b] of pairs) {
    assert.equal(isSameRegistrableDomain(a, b), false, `${a} must not match ${b}`);
    assert.equal(isSameRegistrableDomain(a, a), true);
    assert.equal(isSameRegistrableDomain(`sub.${a}`, a), true);
  }

  for (const suffix of SHARED_PLATFORM_SUFFIXES) {
    assert.equal(registrableDomain(suffix), null);
    assert.equal(isSameRegistrableDomain(`alice.${suffix}`, suffix), false);
  }
});

test('registrableDomain rejects invalid hosts and non-HTTPS URLs', () => {
  for (const invalid of [
    '',
    '   ',
    'local',
    '127.0.0.1',
    'http://example.com',
    'https://example.com:8443',
    'https://user@example.com',
    'example.com.',
    'https://example.com\\other.com',
  ]) {
    assert.equal(registrableDomain(invalid), null);
    assert.equal(isSameRegistrableDomain(invalid, invalid), false);
    assert.equal(isSameRegistrableDomain(invalid, 'example.com'), false);
  }
});
