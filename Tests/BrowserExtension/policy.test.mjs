import test from 'node:test';
import assert from 'node:assert/strict';
import { siteOrigin, fillLogin, inspectLoginPage, fillPageAction } from '../../BrowserExtension/fill.mjs';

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

test('SPA forms without method/action attributes and formless containers are eligible while action-only GET forms are rejected', () => {
  const spaForm = fixture({ method: 'get', action: origin });
  spaForm.form.hasAttribute = () => false;
  assert.equal(inspectLoginPage(origin, spaForm.page).mode, 'login');

  const actionOnlyGet = fixture({ method: 'get', action: `${origin}/login` });
  actionOnlyGet.form.hasAttribute = attr => attr === 'action';
  assert.equal(inspectLoginPage(origin, actionOnlyGet.page).ok, false);

  const explicitGet = fixture({ method: 'get', action: `${origin}/login` });
  explicitGet.form.hasAttribute = attr => attr === 'method';
  explicitGet.form.getAttribute = () => 'get';
  assert.equal(inspectLoginPage(origin, explicitGet.page).ok, false);

  const formless = fixture();
  formless.password.form = null;
  assert.equal(inspectLoginPage(origin, formless.page).mode, 'password-only');
});

test('two-step login supports username-only step 1 and password-only step 2', () => {
  const step1 = fixture({ count: 0 });
  step1.page.querySelectorAll = sel => sel.includes('password') ? [] : sel.includes('input') ? [step1.username] : [];
  assert.equal(inspectLoginPage(origin, step1.page).mode, 'username-only');
  assert.equal(fillPageAction(origin, { action: 'username-only', origin, username: 'alice@example.com' }, step1.page), true);
  assert.equal(step1.username.value, 'alice@example.com');

  const step2 = fixture();
  step2.form.elements = [];
  assert.equal(inspectLoginPage(origin, step2.page).mode, 'password-only');
  assert.equal(fillPageAction(origin, { action: 'password-only', origin, password: 'secret' }, step2.page), true);
  assert.equal(step2.password.value, 'secret');
});

test('signup new-password and segmented 6-digit OTP filling work without submitting', () => {
  const signup = fixture({ autocomplete: 'new-password', count: 2 });
  assert.equal(inspectLoginPage(origin, signup.page).mode, 'signup');
  assert.equal(fillPageAction(origin, { action: 'new-password', origin, password: 'Generated!2026#Pass' }, signup.page), true);
  assert.equal(signup.password.value, 'Generated!2026#Pass');

  const pw1 = { value: '', type: 'password', autocomplete: 'new-password', form: signup.form, isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} };
  const pw2 = { value: '', type: 'password', autocomplete: 'new-password', form: signup.form, isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} };
  const twoFieldSignupPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [pw1, pw2] : [] };
  assert.equal(inspectLoginPage(origin, twoFieldSignupPage).mode, 'signup');
  assert.equal(fillPageAction(origin, { action: 'new-password', origin, password: 'Generated!2026#Pass' }, twoFieldSignupPage), true);
  assert.deepEqual([pw1.value, pw2.value], ['Generated!2026#Pass', 'Generated!2026#Pass']);

  const otpBoxes = Array.from({ length: 6 }, () => ({ value: '', type: 'text', maxLength: 1, autocomplete: 'one-time-code', isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} }));
  const otpPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [] : otpBoxes };
  assert.equal(inspectLoginPage(origin, otpPage).mode, 'otp');
  assert.equal(fillPageAction(origin, { action: 'otp', origin, code: '482910' }, otpPage), true);
  assert.deepEqual(otpBoxes.map(b => b.value), ['4', '8', '2', '9', '1', '0']);
});

test('fillPageAction handles login, single/heuristic OTP, events, and rejects unsafe forms or mismatched origins', () => {
  const events = [];
  const { page, username, password, form, submitters } = fixture();
  username.dispatchEvent = ev => events.push(['u', ev.type]);
  password.dispatchEvent = ev => events.push(['p', ev.type]);
  assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'bob@example.com', password: 'pw' }, page), true);
  assert.deepEqual([username.value, password.value], ['bob@example.com', 'pw']);
  assert.deepEqual(events, [
    ['u', 'input'], ['u', 'change'], ['u', 'blur'],
    ['p', 'input'], ['p', 'change'], ['p', 'blur'],
  ]);

  // Cross-origin submitter rejects inspectLoginPage and fillPageAction
  const { page: p2, form: f2, submitters: s2 } = fixture();
  s2.push({ type: 'submit', form: f2, formAction: 'https://evil.example.com/steal', formMethod: 'post', hasAttribute: attr => attr === 'formaction' });
  assert.equal(inspectLoginPage(origin, p2).ok, false);
  assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'bob', password: 'pw' }, p2), false);

  // Single OTP input (heuristic numeric maxLength=6 with otp name)
  const singleOtp = { value: '', type: 'tel', maxLength: 6, name: 'totp_code', autocomplete: '', isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} };
  const singleOtpPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [] : [singleOtp] };
  assert.equal(inspectLoginPage(origin, singleOtpPage).mode, 'otp');
  assert.equal(fillPageAction(origin, { action: 'otp', origin, code: '123456' }, singleOtpPage), true);
  assert.equal(singleOtp.value, '123456');

  // Length mismatch for segmented OTP fails safely
  assert.equal(fillPageAction(origin, { action: 'otp', origin, code: '12345678' }, {
    location: { origin },
    baseURI: origin,
    querySelectorAll: sel => sel.includes('password') ? [] : Array.from({ length: 6 }, () => ({
      value: '', type: 'text', maxLength: 1, autocomplete: 'one-time-code', isConnected: true, getClientRects: () => [1],
    })),
  }), false);
});

test('inspectLoginPage, fillPageAction, and fillLogin are strictly self-contained for chrome.scripting serialization', () => {
  const serializedInspect = new Function(`return (${inspectLoginPage.toString()})`)();
  const serializedFill = new Function(`return (${fillPageAction.toString()})`)();
  const serializedLegacy = new Function(`return (${fillLogin.toString()})`)();

  const { page, username, password } = fixture();
  assert.equal(serializedInspect(origin, page).mode, 'login');
  assert.equal(serializedFill(origin, { action: 'login', origin, username: 'u', password: 'p' }, page), true);
  assert.deepEqual([username.value, password.value], ['u', 'p']);

  const legacyFixture = fixture();
  assert.equal(serializedLegacy(origin, null, legacyFixture.page), true);
});

test('isFormSafe rejects malformed method attributes, un-methoded submitter formaction, and DOM-clobbered forms', () => {
  for (const badMethod of ['', ' get ', 'invalid', 'dialog']) {
    const malformed = fixture({ method: 'get', action: origin });
    malformed.form.hasAttribute = attr => attr === 'method';
    malformed.form.getAttribute = attr => attr === 'method' ? badMethod : null;
    assert.equal(inspectLoginPage(origin, malformed.page).ok, false, `expected reject for method="${badMethod}"`);
    assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'u', password: 'p' }, malformed.page), false);
  }

  // Attribute-less SPA <form> + submitter with formaction="/login" and no formmethod defaults to GET -> reject
  const spaWithButtonAction = fixture({ method: 'get', action: origin });
  spaWithButtonAction.form.hasAttribute = () => false;
  const button = { type: 'submit', form: spaWithButtonAction.form, formAction: `${origin}/login`, formMethod: '', hasAttribute: attr => attr === 'formaction' };
  spaWithButtonAction.submitters.push(button);
  assert.equal(inspectLoginPage(origin, spaWithButtonAction.page).ok, false);
  assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'u', password: 'p' }, spaWithButtonAction.page), false);

  // Explicit formmethod="post" on the same submitter makes it safe
  button.formMethod = 'post';
  button.hasAttribute = attr => attr === 'formaction' || attr === 'formmethod';
  assert.equal(inspectLoginPage(origin, spaWithButtonAction.page).mode, 'login');

  // DOM clobbering: <input name="action"> / <input name="method"> shadows form.action / form.method
  const clobberedAction = fixture();
  clobberedAction.form.action = { nodeType: 1, name: 'action', toString: () => origin };
  assert.equal(inspectLoginPage(origin, clobberedAction.page).ok, false);
  assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'u', password: 'p' }, clobberedAction.page), false);
  assert.equal(fillLogin(origin, null, clobberedAction.page), false);

  const clobberedMethod = fixture();
  clobberedMethod.form.hasAttribute = () => false;
  clobberedMethod.form.method = { nodeType: 1, name: 'method', toString: () => 'post' };
  assert.equal(inspectLoginPage(origin, clobberedMethod.page).ok, false);
  assert.equal(fillPageAction(origin, { action: 'login', origin, username: 'u', password: 'p' }, clobberedMethod.page), false);
  assert.equal(fillLogin(origin, null, clobberedMethod.page), false);
});

test('fillPageAction stops mid-fill if a synchronous event detaches later fields or changes origin', () => {
  // new-password: first field's input event detaches second field
  const form = { method: 'post', action: `${origin}/signup`, elements: [] };
  const pw1 = { value: '', type: 'password', autocomplete: 'new-password', form, isConnected: true, getClientRects: () => [1] };
  const pw2 = { value: '', type: 'password', autocomplete: 'new-password', form, isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} };
  pw1.dispatchEvent = () => { pw2.isConnected = false; };
  const signupDetachPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [pw1, pw2] : [] };
  assert.equal(fillPageAction(origin, { action: 'new-password', origin, password: 'Generated!2026#Pass' }, signupDetachPage), false);
  assert.equal(pw2.value, '');

  // new-password: first field's input event navigates origin
  const pw3 = { value: '', type: 'password', autocomplete: 'new-password', form, isConnected: true, getClientRects: () => [1] };
  const pw4 = { value: '', type: 'password', autocomplete: 'new-password', form, isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} };
  const signupNavPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [pw3, pw4] : [] };
  pw3.dispatchEvent = () => { signupNavPage.location.origin = 'https://evil.example.com'; };
  assert.equal(fillPageAction(origin, { action: 'new-password', origin, password: 'Generated!2026#Pass' }, signupNavPage), false);
  assert.equal(pw4.value, '');

  // segmented OTP: first box detaches second box
  const otpBoxesDetach = Array.from({ length: 6 }, () => ({ value: '', type: 'text', maxLength: 1, autocomplete: 'one-time-code', isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} }));
  otpBoxesDetach[0].dispatchEvent = () => { otpBoxesDetach[1].isConnected = false; };
  const otpDetachPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [] : otpBoxesDetach };
  assert.equal(fillPageAction(origin, { action: 'otp', origin, code: '482910' }, otpDetachPage), false);
  assert.equal(otpBoxesDetach[1].value, '');

  // segmented OTP: third box changes origin mid-fill
  const otpBoxesNav = Array.from({ length: 6 }, () => ({ value: '', type: 'text', maxLength: 1, autocomplete: 'one-time-code', isConnected: true, getClientRects: () => [1], dispatchEvent: () => {} }));
  const otpNavPage = { location: { origin }, baseURI: origin, querySelectorAll: sel => sel.includes('password') ? [] : otpBoxesNav };
  otpBoxesNav[2].dispatchEvent = () => { otpNavPage.location.origin = 'https://other.example.com'; };
  assert.equal(fillPageAction(origin, { action: 'otp', origin, code: '482910' }, otpNavPage), false);
  assert.equal(otpBoxesNav[3].value, '');
});

test('inspectLoginPage and fillPageAction skip getClientRects on non-candidate inputs and memoize usable() per input', () => {
  let hiddenRectCalls = 0;
  let checkboxRectCalls = 0;
  let searchboxRectCalls = 0;
  let usernameRectCalls = 0;

  const hiddenInput = {
    value: '', type: 'hidden', isConnected: true,
    getClientRects: () => { hiddenRectCalls += 1; return [1]; },
  };
  const checkboxInput = {
    value: '', type: 'checkbox', isConnected: true,
    getClientRects: () => { checkboxRectCalls += 1; return [1]; },
  };
  const searchInput = {
    value: '', type: 'text', isConnected: true,
    getAttribute: name => (name === 'role' ? 'searchbox' : null),
    getClientRects: () => { searchboxRectCalls += 1; return [1]; },
  };
  const usernameInput = {
    value: '', type: 'text', autocomplete: 'username', isConnected: true,
    getClientRects: () => { usernameRectCalls += 1; return [1]; },
    dispatchEvent: () => {},
  };

  const page = {
    location: { origin },
    baseURI: origin,
    querySelectorAll: sel => {
      if (sel.includes('password')) return [];
      if (sel === 'input') return [hiddenInput, checkboxInput, searchInput, usernameInput];
      return [];
    },
  };

  // Execute via serialized copy too, proving strict self-containment.
  const serializedInspect = new Function(`return (${inspectLoginPage.toString()})`)();
  const inspected = serializedInspect(origin, page);
  assert.equal(inspected.ok, true);
  assert.equal(inspected.mode, 'username-only');
  assert.equal(hiddenRectCalls, 0);
  assert.equal(checkboxRectCalls, 0);
  assert.equal(usernameRectCalls, 1);

  // Also verify fillPageAction skips non-candidates (including role="searchbox") before layout reads.
  hiddenRectCalls = 0;
  checkboxRectCalls = 0;
  searchboxRectCalls = 0;
  usernameRectCalls = 0;
  const serializedFill = new Function(`return (${fillPageAction.toString()})`)();
  const filled = serializedFill(origin, { action: 'username-only', origin, username: 'alice@example.com' }, page);
  assert.equal(filled, true);
  assert.equal(usernameInput.value, 'alice@example.com');
  assert.equal(hiddenRectCalls, 0);
  assert.equal(checkboxRectCalls, 0);
  assert.equal(searchboxRectCalls, 0);
  assert.equal(usernameRectCalls, 1);
});
