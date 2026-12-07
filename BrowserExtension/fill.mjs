export { siteOrigin } from './domains.mjs';

// This function is serialized by chrome.scripting. Keep it independent of module state.
export function fillLogin(expectedOrigin, credential = null, page = globalThis.document) {
  if (page.location.origin !== expectedOrigin || (credential && credential.origin !== expectedOrigin)) return false;
  function usable(field) {
    if (!field.isConnected || field.disabled || field.readOnly || field.getClientRects().length === 0) return false;
    const style = page.defaultView?.getComputedStyle(field);
    return style?.visibility !== 'hidden' && style?.visibility !== 'collapse' && style?.opacity !== '0';
  }
  const passwordFields = [...page.querySelectorAll('input[type="password"]')].filter(usable);
  if (passwordFields.length !== 1) return false;
  const password = passwordFields[0];
  if (password.value || password.autocomplete.split(/\s+/).includes('new-password')) return false;
  const form = password.form;
  // GET, malformed, DOM-clobbered, or cross-origin actions can expose passwords through URLs or another origin.
  if (
    !form ||
    typeof form.method !== 'string' ||
    form.method.trim().toLowerCase() !== 'post' ||
    typeof form.action !== 'string' ||
    new URL(form.action, page.baseURI).origin !== expectedOrigin
  ) return false;
  // Submit buttons can override the form, including controls associated from outside it.
  const overrides = page.querySelectorAll(':is(button, input):is([formaction], [formmethod])');
  for (const control of overrides) {
    if (control.form !== form || (control.type !== 'submit' && control.type !== 'image')) continue;
    if (control.hasAttribute('formmethod') && control.formMethod !== 'post') return false;
    if (control.hasAttribute('formaction') && new URL(control.formAction, page.baseURI).origin !== expectedOrigin) return false;
  }
  const visible = [...form.elements].filter(element => ['email', 'text'].includes(element.type) && usable(element));
  const designated = visible.filter(element => element.autocomplete.split(/\s+/).includes('username'));
  const choices = designated.length ? designated : visible;
  if (choices.length > 1) return false;
  const username = choices[0];
  if (!credential) return true;
  if (username?.value && username.value !== credential.username) return false;
  if (!password.isConnected || password.form !== form || page.location.origin !== expectedOrigin) return false;
  const write = typeof globalThis.HTMLInputElement === 'function'
    ? Object.getOwnPropertyDescriptor(globalThis.HTMLInputElement.prototype, 'value')?.set
    : null;
  if (username && !username.value) {
    if (write) write.call(username, credential.username);
    else username.value = credential.username;
  }
  if (write) write.call(password, credential.password);
  else password.value = credential.password;
  for (const input of [username, password]) {
    if (!input?.isConnected) continue;
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
  }
  return true;
}

// Strictly self-contained for chrome.scripting.executeScript({ func }). Do not reference module scope.
export function inspectLoginPage(expectedOrigin, page = globalThis.document) {
  function fail(reason) {
    return {
      ok: false,
      mode: 'none',
      hasUsername: false,
      hasPassword: false,
      hasNewPassword: false,
      hasOtp: false,
      currentUsername: '',
      reason,
    };
  }
  if (!page || page.location?.origin !== expectedOrigin) {
    return fail('Page origin does not match expected origin.');
  }
  if (page.defaultView && page.defaultView.top && page.defaultView.self && page.defaultView.top !== page.defaultView.self) {
    return fail('Subframe autofill is not permitted.');
  }

  function tokens(value) {
    return String(value || '').trim().toLowerCase().split(/\s+/).filter(Boolean);
  }
  function inputType(field) {
    return String(field?.type || 'text').toLowerCase();
  }
  const usableCache = new Map();
  function usable(field) {
    if (!field || !field.isConnected || field.disabled || field.readOnly || field.hidden || inputType(field) === 'hidden') {
      return false;
    }
    if (usableCache.has(field)) return usableCache.get(field);
    let ok = true;
    if (typeof field.getClientRects === 'function' && field.getClientRects().length === 0) {
      ok = false;
    } else {
      const style = page.defaultView?.getComputedStyle?.(field);
      if (style && (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse' || style.opacity === '0')) {
        ok = false;
      }
    }
    usableCache.set(field, ok);
    return ok;
  }
  function isFormSafe(form) {
    if (!form) return true;
    if (form.method !== undefined && typeof form.method !== 'string') return false;
    if (form.action !== undefined && form.action !== null && typeof form.action !== 'string') return false;
    const hasMethodAttr = typeof form.hasAttribute === 'function' && form.hasAttribute('method');
    const hasActionAttr = typeof form.hasAttribute === 'function' && form.hasAttribute('action');
    if (hasMethodAttr) {
      const methodAttr = typeof form.getAttribute === 'function' ? form.getAttribute('method') : form.method;
      if (typeof methodAttr !== 'string' || methodAttr.trim().toLowerCase() !== 'post') return false;
      if (typeof form.method === 'string' && form.method.trim().toLowerCase() !== 'post') return false;
    } else if (typeof form.hasAttribute === 'function') {
      if (hasActionAttr) return false;
    } else if (typeof form.method !== 'string' || form.method.trim().toLowerCase() !== 'post') {
      return false;
    }
    if (hasActionAttr) {
      const rawAction = typeof form.getAttribute === 'function' ? form.getAttribute('action') : form.action;
      if (typeof rawAction !== 'string') return false;
      try {
        if (new URL(rawAction, page.baseURI).origin !== expectedOrigin) return false;
      } catch {
        return false;
      }
    }
    if (form.action) {
      try {
        if (new URL(form.action, page.baseURI).origin !== expectedOrigin) return false;
      } catch {
        return false;
      }
    }
    const overrides = [...(page.querySelectorAll?.(':is(button, input):is([formaction], [formmethod])') ?? [])];
    for (const control of overrides) {
      if (control.form !== form || (control.type !== 'submit' && control.type !== 'image')) continue;
      const hasFormMethod = Boolean(control.hasAttribute?.('formmethod'));
      const hasFormAction = Boolean(control.hasAttribute?.('formaction'));
      if (hasFormMethod) {
        const formMethodAttr = typeof control.getAttribute === 'function' ? control.getAttribute('formmethod') : control.formMethod;
        if (typeof formMethodAttr !== 'string' || formMethodAttr.trim().toLowerCase() !== 'post') return false;
        if (control.formMethod !== undefined && (typeof control.formMethod !== 'string' || control.formMethod.trim().toLowerCase() !== 'post')) {
          return false;
        }
      }
      if (hasFormAction) {
        if (!hasMethodAttr && !hasFormMethod) return false;
        const rawFormAction = typeof control.getAttribute === 'function' ? control.getAttribute('formaction') : control.formAction;
        if (typeof rawFormAction !== 'string') return false;
        if (control.formAction !== undefined && typeof control.formAction !== 'string') return false;
        try {
          if (new URL(rawFormAction, page.baseURI).origin !== expectedOrigin) return false;
        } catch {
          return false;
        }
      }
    }
    return true;
  }
  function findUsername(candidates) {
    const visible = candidates.filter(el => {
      const type = inputType(el);
      if (type !== 'email' && type !== 'text' && type !== 'tel') return false;
      if (el.getAttribute?.('role') === 'searchbox') return false;
      if (el.maxLength === 1) return false;
      if (tokens(el.autocomplete).includes('one-time-code')) return false;
      return usable(el);
    });
    const byUsername = visible.filter(el => tokens(el.autocomplete).includes('username'));
    const byEmail = visible.filter(el => tokens(el.autocomplete).includes('email'));
    const choices = byUsername.length ? byUsername : (byEmail.length ? byEmail : visible);
    if (choices.length > 1) return { ambiguous: true, field: null };
    return { ambiguous: false, field: choices[0] || null };
  }
  function hasOtpHint(el) {
    const hint = [
      el.name,
      el.id,
      el.placeholder,
      el.getAttribute?.('aria-label'),
    ].filter(Boolean).join(' ');
    return /(?:^|[^a-z])(otp|totp|2fa|mfa|passcode|verification|code)(?:$|[^a-z])|[_-](otp|totp|2fa|mfa|code)/i.test(hint);
  }
  function findOtpFields(inputs) {
    const textLike = inputs.filter(el => {
      const type = inputType(el);
      return (type === 'text' || type === 'tel' || type === 'number') && usable(el);
    });
    const explicit = textLike.filter(el => tokens(el.autocomplete).includes('one-time-code'));
    if (explicit.length === 1) return explicit;
    if (explicit.length >= 4 && explicit.length <= 8 && explicit.every(el => el.form === explicit[0].form)) {
      return explicit;
    }
    const singleHeuristic = textLike.filter(el => el.maxLength >= 6 && el.maxLength <= 8 && hasOtpHint(el));
    if (singleHeuristic.length === 1) return singleHeuristic;
    const singleCharBoxes = textLike.filter(el =>
      el.maxLength === 1 && (el.inputMode === 'numeric' || el.type === 'tel' || el.type === 'number' || hasOtpHint(el)));
    if ((singleCharBoxes.length === 6 || singleCharBoxes.length === 8) && singleCharBoxes.every(el => el.form === singleCharBoxes[0].form)) {
      return singleCharBoxes;
    }
    return [];
  }

  const passwordFields = [...(page.querySelectorAll?.('input[type="password"]') ?? [])].filter(usable);
  const newPasswordFields = passwordFields.filter(el => tokens(el.autocomplete).includes('new-password'));

  if (newPasswordFields.length >= 1 && newPasswordFields.length <= 2 && passwordFields.length <= 2) {
    const targetFields = newPasswordFields.length === 2 || passwordFields.length === 1
      ? newPasswordFields
      : (tokens(passwordFields.find(el => el !== newPasswordFields[0])?.autocomplete).includes('current-password')
        ? newPasswordFields
        : passwordFields);
    const sharedForm = targetFields[0].form ?? null;
    if (!targetFields.every(el => (el.form ?? null) === sharedForm)) {
      return fail('Password fields belong to different forms.');
    }
    if (!isFormSafe(sharedForm)) {
      return fail('Form method or action is not safe for password generation.');
    }
    const scopeInputs = sharedForm
      ? [...(sharedForm.elements ?? [])]
      : [...(page.querySelectorAll?.('input') ?? [])].filter(el => !el.form);
    const { field: usernameField } = findUsername(scopeInputs);
    return {
      ok: true,
      mode: 'signup',
      hasUsername: Boolean(usernameField),
      hasPassword: false,
      hasNewPassword: true,
      hasOtp: false,
      currentUsername: usernameField?.value || '',
      reason: null,
    };
  }

  if (passwordFields.length > 1) {
    return fail('Multiple password fields found.');
  }

  if (passwordFields.length === 1) {
    const password = passwordFields[0];
    if (password.value) {
      return fail('Password field already has a value.');
    }
    if (!isFormSafe(password.form)) {
      return fail('Form method or action is not safe for credential autofill.');
    }
    const scopeInputs = password.form
      ? [...(password.form.elements ?? [])]
      : [...(page.querySelectorAll?.('input') ?? [])].filter(el => !el.form);
    const { ambiguous, field: usernameField } = findUsername(scopeInputs);
    if (ambiguous) {
      return fail('Multiple username candidate fields found.');
    }
    return {
      ok: true,
      mode: usernameField ? 'login' : 'password-only',
      hasUsername: Boolean(usernameField),
      hasPassword: true,
      hasNewPassword: false,
      hasOtp: false,
      currentUsername: usernameField?.value || '',
      reason: null,
    };
  }

  const allInputs = [...(page.querySelectorAll?.('input') ?? [])];
  const otpFields = findOtpFields(allInputs);
  if (otpFields.length > 0) {
    if (!isFormSafe(otpFields[0].form)) {
      return fail('Form method or action is not safe for verification code autofill.');
    }
    return {
      ok: true,
      mode: 'otp',
      hasUsername: false,
      hasPassword: false,
      hasNewPassword: false,
      hasOtp: true,
      currentUsername: '',
      reason: null,
    };
  }

  const { ambiguous, field: usernameOnly } = findUsername(allInputs);
  if (ambiguous) {
    return fail('Multiple username candidate fields found.');
  }
  if (usernameOnly) {
    if (!isFormSafe(usernameOnly.form)) {
      return fail('Form method or action is not safe for username autofill.');
    }
    return {
      ok: true,
      mode: 'username-only',
      hasUsername: true,
      hasPassword: false,
      hasNewPassword: false,
      hasOtp: false,
      currentUsername: usernameOnly.value || '',
      reason: null,
    };
  }

  return fail('No eligible login, signup, or verification fields found.');
}

// Strictly self-contained for chrome.scripting.executeScript({ func }). Do not reference module scope.
export function fillPageAction(expectedOrigin, payload, page = globalThis.document) {
  if (!page || !payload || page.location?.origin !== expectedOrigin) return false;
  if (payload.origin && payload.origin !== expectedOrigin) return false;
  if (page.defaultView && page.defaultView.top && page.defaultView.self && page.defaultView.top !== page.defaultView.self) {
    return false;
  }

  function tokens(value) {
    return String(value || '').trim().toLowerCase().split(/\s+/).filter(Boolean);
  }
  function inputType(field) {
    return String(field?.type || 'text').toLowerCase();
  }
  const usableCache = new Map();
  function usable(field) {
    if (!field || !field.isConnected || field.disabled || field.readOnly || field.hidden || inputType(field) === 'hidden') {
      return false;
    }
    if (usableCache.has(field)) return usableCache.get(field);
    let ok = true;
    if (typeof field.getClientRects === 'function' && field.getClientRects().length === 0) {
      ok = false;
    } else {
      const style = page.defaultView?.getComputedStyle?.(field);
      if (style && (style.display === 'none' || style.visibility === 'hidden' || style.visibility === 'collapse' || style.opacity === '0')) {
        ok = false;
      }
    }
    usableCache.set(field, ok);
    return ok;
  }
  function isFormSafe(form) {
    if (!form) return true;
    if (form.method !== undefined && typeof form.method !== 'string') return false;
    if (form.action !== undefined && form.action !== null && typeof form.action !== 'string') return false;
    const hasMethodAttr = typeof form.hasAttribute === 'function' && form.hasAttribute('method');
    const hasActionAttr = typeof form.hasAttribute === 'function' && form.hasAttribute('action');
    if (hasMethodAttr) {
      const methodAttr = typeof form.getAttribute === 'function' ? form.getAttribute('method') : form.method;
      if (typeof methodAttr !== 'string' || methodAttr.trim().toLowerCase() !== 'post') return false;
      if (typeof form.method === 'string' && form.method.trim().toLowerCase() !== 'post') return false;
    } else if (typeof form.hasAttribute === 'function') {
      if (hasActionAttr) return false;
    } else if (typeof form.method !== 'string' || form.method.trim().toLowerCase() !== 'post') {
      return false;
    }
    if (hasActionAttr) {
      const rawAction = typeof form.getAttribute === 'function' ? form.getAttribute('action') : form.action;
      if (typeof rawAction !== 'string') return false;
      try {
        if (new URL(rawAction, page.baseURI).origin !== expectedOrigin) return false;
      } catch {
        return false;
      }
    }
    if (form.action) {
      try {
        if (new URL(form.action, page.baseURI).origin !== expectedOrigin) return false;
      } catch {
        return false;
      }
    }
    const overrides = [...(page.querySelectorAll?.(':is(button, input):is([formaction], [formmethod])') ?? [])];
    for (const control of overrides) {
      if (control.form !== form || (control.type !== 'submit' && control.type !== 'image')) continue;
      const hasFormMethod = Boolean(control.hasAttribute?.('formmethod'));
      const hasFormAction = Boolean(control.hasAttribute?.('formaction'));
      if (hasFormMethod) {
        const formMethodAttr = typeof control.getAttribute === 'function' ? control.getAttribute('formmethod') : control.formMethod;
        if (typeof formMethodAttr !== 'string' || formMethodAttr.trim().toLowerCase() !== 'post') return false;
        if (control.formMethod !== undefined && (typeof control.formMethod !== 'string' || control.formMethod.trim().toLowerCase() !== 'post')) {
          return false;
        }
      }
      if (hasFormAction) {
        if (!hasMethodAttr && !hasFormMethod) return false;
        const rawFormAction = typeof control.getAttribute === 'function' ? control.getAttribute('formaction') : control.formAction;
        if (typeof rawFormAction !== 'string') return false;
        if (control.formAction !== undefined && typeof control.formAction !== 'string') return false;
        try {
          if (new URL(rawFormAction, page.baseURI).origin !== expectedOrigin) return false;
        } catch {
          return false;
        }
      }
    }
    return true;
  }
  function findUsername(candidates) {
    const visible = candidates.filter(el => {
      const type = inputType(el);
      if (type !== 'email' && type !== 'text' && type !== 'tel') return false;
      if (el.getAttribute?.('role') === 'searchbox') return false;
      if (el.maxLength === 1) return false;
      if (tokens(el.autocomplete).includes('one-time-code')) return false;
      return usable(el);
    });
    const byUsername = visible.filter(el => tokens(el.autocomplete).includes('username'));
    const byEmail = visible.filter(el => tokens(el.autocomplete).includes('email'));
    const choices = byUsername.length ? byUsername : (byEmail.length ? byEmail : visible);
    if (choices.length > 1) return { ambiguous: true, field: null };
    return { ambiguous: false, field: choices[0] || null };
  }
  function hasOtpHint(el) {
    const hint = [
      el.name,
      el.id,
      el.placeholder,
      el.getAttribute?.('aria-label'),
    ].filter(Boolean).join(' ');
    return /(?:^|[^a-z])(otp|totp|2fa|mfa|passcode|verification|code)(?:$|[^a-z])|[_-](otp|totp|2fa|mfa|code)/i.test(hint);
  }
  function findOtpFields(inputs) {
    const textLike = inputs.filter(el => {
      const type = inputType(el);
      return (type === 'text' || type === 'tel' || type === 'number') && usable(el);
    });
    const explicit = textLike.filter(el => tokens(el.autocomplete).includes('one-time-code'));
    if (explicit.length === 1) return explicit;
    if (explicit.length >= 4 && explicit.length <= 8 && explicit.every(el => el.form === explicit[0].form)) {
      return explicit;
    }
    const singleHeuristic = textLike.filter(el => el.maxLength >= 6 && el.maxLength <= 8 && hasOtpHint(el));
    if (singleHeuristic.length === 1) return singleHeuristic;
    const singleCharBoxes = textLike.filter(el =>
      el.maxLength === 1 && (el.inputMode === 'numeric' || el.type === 'tel' || el.type === 'number' || hasOtpHint(el)));
    if ((singleCharBoxes.length === 6 || singleCharBoxes.length === 8) && singleCharBoxes.every(el => el.form === singleCharBoxes[0].form)) {
      return singleCharBoxes;
    }
    return [];
  }

  const htmlInputSetter = typeof globalThis.HTMLInputElement === 'function'
    ? Object.getOwnPropertyDescriptor(globalThis.HTMLInputElement.prototype, 'value')?.set
    : null;
  function setInputValue(field, nextValue) {
    if (htmlInputSetter) htmlInputSetter.call(field, nextValue);
    else field.value = nextValue;
    if (typeof field.dispatchEvent === 'function' && typeof globalThis.Event === 'function') {
      field.dispatchEvent(new globalThis.Event('input', { bubbles: true }));
      field.dispatchEvent(new globalThis.Event('change', { bubbles: true }));
      field.dispatchEvent(new globalThis.Event('blur', { bubbles: true }));
    }
  }

  const passwordFields = [...(page.querySelectorAll?.('input[type="password"]') ?? [])].filter(usable);
  const action = payload.action;

  if (action === 'login' || action === 'password-only') {
    if (typeof payload.password !== 'string' || !payload.password) return false;
    if (passwordFields.length !== 1) return false;
    const password = passwordFields[0];
    if (password.value || tokens(password.autocomplete).includes('new-password')) return false;
    if (!isFormSafe(password.form)) return false;

    if (action === 'login') {
      const scopeInputs = password.form
        ? [...(password.form.elements ?? [])]
        : [...(page.querySelectorAll?.('input') ?? [])].filter(el => !el.form);
      const { ambiguous, field: usernameField } = findUsername(scopeInputs);
      if (ambiguous) return false;
      if (usernameField) {
        if (usernameField.value) {
          if (payload.username && usernameField.value !== payload.username) return false;
        } else if (typeof payload.username === 'string' && payload.username) {
          if (!usernameField.isConnected || page.location?.origin !== expectedOrigin) return false;
          setInputValue(usernameField, payload.username);
        }
      }
    }

    if (!password.isConnected || page.location?.origin !== expectedOrigin) return false;
    setInputValue(password, payload.password);
    return true;
  }

  if (action === 'username-only') {
    if (typeof payload.username !== 'string' || !payload.username) return false;
    if (passwordFields.length !== 0) return false;
    const allInputs = [...(page.querySelectorAll?.('input') ?? [])];
    const { ambiguous, field: usernameField } = findUsername(allInputs);
    if (ambiguous || !usernameField || !isFormSafe(usernameField.form)) return false;
    if (usernameField.value && usernameField.value !== payload.username) return false;
    if (!usernameField.value) {
      if (!usernameField.isConnected || page.location?.origin !== expectedOrigin) return false;
      setInputValue(usernameField, payload.username);
    }
    return true;
  }

  if (action === 'new-password') {
    if (typeof payload.password !== 'string' || !payload.password) return false;
    const newPasswordFields = passwordFields.filter(el => tokens(el.autocomplete).includes('new-password'));
    if (newPasswordFields.length < 1 || newPasswordFields.length > 2 || passwordFields.length > 2) return false;
    const targetFields = newPasswordFields.length === 2 || passwordFields.length === 1
      ? newPasswordFields
      : (tokens(passwordFields.find(el => el !== newPasswordFields[0])?.autocomplete).includes('current-password')
        ? newPasswordFields
        : passwordFields);
    const sharedForm = targetFields[0].form ?? null;
    if (!targetFields.every(el => (el.form ?? null) === sharedForm)) return false;
    if (!isFormSafe(sharedForm)) return false;
    for (const field of targetFields) {
      if (!field.isConnected || page.location?.origin !== expectedOrigin) return false;
      setInputValue(field, payload.password);
    }
    return true;
  }

  if (action === 'otp') {
    const code = String(payload.code || '').replace(/\s+/g, '');
    if (!/^\d{6,8}$/.test(code)) return false;
    const allInputs = [...(page.querySelectorAll?.('input') ?? [])];
    const otpFields = findOtpFields(allInputs);
    if (otpFields.length === 0 || !isFormSafe(otpFields[0].form)) return false;
    if (otpFields.length === 1) {
      if (!otpFields[0].isConnected || page.location?.origin !== expectedOrigin) return false;
      setInputValue(otpFields[0], code);
      return true;
    }
    if (otpFields.length !== code.length) return false;
    for (let i = 0; i < otpFields.length; i += 1) {
      if (!otpFields[i].isConnected || page.location?.origin !== expectedOrigin) return false;
      setInputValue(otpFields[i], code[i]);
    }
    return true;
  }

  return false;
}
