import test from 'node:test';
import assert from 'node:assert/strict';
import { siteOrigin, fillLogin } from '../../BrowserExtension/fill.mjs';

const origin = 'https://login.example.com';
function fixture({ method = 'post', action = `${origin}/login`, passwordValue = '', autocomplete = 'current-password', count = 1, visible = true } = {}) {
  const username = { value: '', type: 'text', autocomplete: 'username', isConnected: true, getClientRects: () => [1] };
  const form = { method, action, elements: [username] };
  const password = { isConnected: true, value: passwordValue, autocomplete, form, getClientRects: () => visible ? [1] : [] };
  const submitters = [];
  const page = { location: { origin }, baseURI: origin, querySelectorAll: selector =>
    selector === 'input[type="password"]' ? Array(count).fill(password) : submitters };
  return { page, username, password, form, submitters };
}

test('site origin refuses insecure schemes, credentials and custom ports', () => {
  assert.equal(siteOrigin('https://LOGIN.example.com:443/path'), origin);
  for (const input of ['http://example.com', 'https://other@example.com', 'https://example.com:444', 'chrome-extension://test']) {
    assert.equal(siteOrigin(input), null);
  }
});

test('only one empty visible password field in a posting same-origin login is eligible', () => {
  assert.equal(fillLogin(origin, null, fixture().page), true);
  for (const invalid of [{ count: 2 }, { passwordValue: 'existing' }, { autocomplete: 'new-password' },
    { visible: false }, { method: 'get' }, { action: 'https://other.example.com/' }]) {
    assert.equal(fillLogin(origin, null, fixture(invalid).page), false);
  }
});

test('eligible submitters may only post to the same origin', () => {
  const {page, form, submitters} = fixture();
  const submitter = { type: 'submit', form, formAction: `${origin}/other-login`, formMethod: 'post',
    hasAttribute: name => ['formaction', 'formmethod'].includes(name) };
  submitters.push(submitter);
  assert.equal(fillLogin(origin, null, page), true);
  submitter.formAction = 'https://other.example.com/login';
  assert.equal(fillLogin(origin, null, page), false);
  submitter.formAction = `${origin}/other-login`;
  submitter.type = 'image';
  submitter.formMethod = 'get';
  const data = { origin, username: 'test user', password: 'test password' };
  assert.equal(fillLogin(origin, data, page), false);
  submitter.form = {};
  assert.equal(fillLogin(origin, null, page), true);
});

test('fill checks both origins, then writes only to the selected document without submitting', () => {
  const {page, username, password} = fixture();
  const data = { origin, username: 'user', password: 'dummy secret' };
  assert.equal(fillLogin('https://other.example.com', data, page), false);
  assert.equal(fillLogin(origin, {...data, origin: 'https://other.example.com'}, page), false);
  username.value = 'another user';
  assert.equal(fillLogin(origin, data, page), false);
  username.value = '';
  username.dispatchEvent = password.dispatchEvent = () => {};
  globalThis.HTMLInputElement = class { set value(next) { Object.defineProperty(this, 'value', { value: next }); } };
  assert.equal(fillLogin(origin, data, page), true);
  assert.deepEqual([username.value, password.value], ['user', 'dummy secret']);
  delete globalThis.HTMLInputElement;
});
