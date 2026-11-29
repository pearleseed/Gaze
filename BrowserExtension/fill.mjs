export function siteOrigin(raw) {
  try {
    const url = new URL(raw);
    if (url.protocol !== 'https:' || url.username || url.password || url.port || !url.hostname.includes('.')) return null;
    return url.origin;
  } catch { return null; }
}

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
  // GET or cross-origin actions can expose passwords through URLs or another origin.
  if (!form || form.method.toLowerCase() !== 'post' || new URL(form.action, page.baseURI).origin !== expectedOrigin) return false;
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
  const write = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
  if (username && !username.value) write.call(username, credential.username);
  write.call(password, credential.password);
  for (const input of [username, password]) {
    if (!input?.isConnected) continue;
    input.dispatchEvent(new Event('input', { bubbles: true }));
    input.dispatchEvent(new Event('change', { bubbles: true }));
  }
  return true;
}
