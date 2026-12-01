import { fillPageAction, inspectLoginPage, siteOrigin } from './fill.mjs';
import { generatePassword } from './generator.mjs';

const CLIPBOARD_CLEAR_SECONDS = 30;
const LAST_RESULT_MAX_AGE_MS = 5 * 60 * 1000;

export async function writeClipboardText(
  value,
  { clipboard = globalThis.navigator?.clipboard, doc = globalThis.document } = {},
) {
  try {
    if (clipboard && typeof clipboard.writeText === 'function') {
      await clipboard.writeText(value);
      return true;
    }
  } catch {
    // Fall through to execCommand fallback only for non-empty values.
  }
  if (!value || !doc || typeof doc.createElement !== 'function') {
    return false;
  }
  const area = doc.createElement('textarea');
  area.value = value;
  area.setAttribute('readonly', '');
  area.style.position = 'fixed';
  area.style.opacity = '0';
  area.style.pointerEvents = 'none';
  doc.body.append(area);
  area.select();
  let copied = false;
  try {
    copied = typeof doc.execCommand === 'function' ? Boolean(doc.execCommand('copy')) : false;
  } catch {
    copied = false;
  }
  area.value = '';
  area.remove();
  return copied;
}

export async function clearClipboardWithStatus(writer = writeClipboardText) {
  const cleared = await writer('');
  return {
    cleared,
    message: cleared
      ? 'Clipboard cleared.'
      : 'Could not clear clipboard automatically — clear it manually.',
  };
}

export async function clearStoredLastActionResult(runtime = globalThis.chrome?.runtime) {
  try {
    await runtime?.sendMessage?.({ type: 'status:lastActionResult', clear: true });
  } catch {
    // Popup may be closing or background unavailable.
  }
}

export async function performSaveRequest({ payload, sendNative, runtime = globalThis.chrome?.runtime }) {
  try {
    const data = await sendNative(payload);
    await clearStoredLastActionResult(runtime);
    return { ok: true, data };
  } catch (error) {
    await clearStoredLastActionResult(runtime);
    return { ok: false, error };
  }
}

function bootstrapPopup() {
const clientId = typeof globalThis.crypto?.randomUUID === 'function'
  ? globalThis.crypto.randomUUID()
  : `popup-${Date.now()}-${Math.random().toString(16).slice(2)}`;

const popupPort = chrome.runtime.connect({ name: 'gaze-popup' });
let portConnected = true;

const readyPromise = new Promise(resolve => {
  let settled = false;
  const finish = () => {
    if (settled) return;
    settled = true;
    resolve();
  };
  const onMessage = message => {
    if (message?.type === 'popup:ready' && message.clientId === clientId) {
      popupPort.onMessage.removeListener(onMessage);
      finish();
    }
  };
  popupPort.onMessage.addListener(onMessage);
  popupPort.onDisconnect.addListener(() => {
    portConnected = false;
    finish();
  });
  try {
    popupPort.postMessage({ type: 'popup:register', clientId });
  } catch {
    portConnected = false;
    finish();
  }
  setTimeout(finish, 150);
});

const els = {
  readinessPill: document.querySelector('#readiness-pill'),
  readinessLabel: document.querySelector('#readiness-label'),
  siteHost: document.querySelector('#site-host'),
  openSettings: document.querySelector('#open-settings'),
  banner: document.querySelector('#banner'),
  bannerText: document.querySelector('#banner-text'),
  bannerActions: document.querySelector('#banner-actions'),
  bannerDismiss: document.querySelector('#banner-dismiss'),
  clipboardBanner: document.querySelector('#clipboard-banner'),
  clipboardText: document.querySelector('#clipboard-text'),
  clipboardClear: document.querySelector('#clipboard-clear'),
  tabs: [...document.querySelectorAll('.tab')],
  panelFill: document.querySelector('#panel-fill'),
  panelSave: document.querySelector('#panel-save'),
  panelLock: document.querySelector('#panel-lock'),
  pageModeNote: document.querySelector('#page-mode-note'),
  accountSearchWrap: document.querySelector('#account-search-wrap'),
  accountSearch: document.querySelector('#account-search'),
  accountList: document.querySelector('#account-list'),
  fillEmpty: document.querySelector('#fill-empty'),
  fillEmptyText: document.querySelector('#fill-empty-text'),
  fillEmptyCta: document.querySelector('#fill-empty-cta'),
  saveForm: document.querySelector('#save-form'),
  saveHost: document.querySelector('#save-host'),
  saveReplaceWrap: document.querySelector('#save-replace-wrap'),
  saveReplace: document.querySelector('#save-replace'),
  saveUsername: document.querySelector('#save-username'),
  savePassword: document.querySelector('#save-password'),
  togglePasswordVisibility: document.querySelector('#toggle-password-visibility'),
  toggleGenerator: document.querySelector('#toggle-generator'),
  generatorPanel: document.querySelector('#generator-panel'),
  genLength: document.querySelector('#gen-length'),
  genLengthValue: document.querySelector('#gen-length-value'),
  genUpper: document.querySelector('#gen-upper'),
  genLower: document.querySelector('#gen-lower'),
  genDigits: document.querySelector('#gen-digits'),
  genSymbols: document.querySelector('#gen-symbols'),
  genRegenerate: document.querySelector('#gen-regenerate'),
  genFillSignup: document.querySelector('#gen-fill-signup'),
  saveTotp: document.querySelector('#save-totp'),
  saveClearTotpWrap: document.querySelector('#save-clear-totp-wrap'),
  saveClearTotp: document.querySelector('#save-clear-totp'),
  saveFace: document.querySelector('#save-face'),
  saveFaceWarning: document.querySelector('#save-face-warning'),
  saveSubmit: document.querySelector('#save-submit'),
  lockOpenSettings: document.querySelector('#lock-open-settings'),
};

const state = {
  tab: null,
  origin: null,
  hostname: null,
  documentId: null,
  inspection: null,
  status: null,
  accounts: [],
  activeScanRequestId: null,
  busy: false,
  headerSettingsTarget: { pane: 'security', section: 'browserConnectionSection' },
  clipboardTimer: null,
  clipboardSecondsRemaining: 0,
  bannerIsSessionResult: false,
};

function makeRequestId() {
  return typeof globalThis.crypto?.randomUUID === 'function'
    ? globalThis.crypto.randomUUID()
    : `req-${Date.now()}-${Math.random().toString(16).slice(2)}`;
}

async function activeTab() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  return tab;
}

async function sendNative(request, { requestId = makeRequestId() } = {}) {
  await readyPromise;
  if (!portConnected) {
    const err = new Error('Popup connection closed.');
    err.errorCode = 'cancelled';
    throw err;
  }
  const response = await chrome.runtime.sendMessage({
    type: 'native:request',
    requestId,
    clientId,
    request,
  });
  if (!response?.ok) {
    const err = new Error(response?.error || 'Gaze is unavailable.');
    err.errorCode = response?.errorCode || 'internalError';
    err.settingsTarget = response?.settingsTarget ?? null;
    throw err;
  }
  return response.data;
}

async function cancelNative(requestId) {
  if (!requestId) return;
  await chrome.runtime.sendMessage({ type: 'native:cancel', requestId }).catch(() => {});
}

async function openGazeSettings(target = null) {
  const resolved = target && target.pane && target.section
    ? target
    : state.headerSettingsTarget;
  try {
    await sendNative({ command: 'openSettings', pane: resolved.pane, section: resolved.section });
  } catch (error) {
    showBanner({
      kind: 'error',
      text: error.message,
      settingsTarget: error.settingsTarget,
    });
  }
}

function setReadiness(kind, label) {
  els.readinessPill.dataset.state = kind;
  els.readinessLabel.textContent = label;
}

function showBanner({ kind = 'info', text, settingsTarget = null, cancelRequestId = null, isSessionResult = false }) {
  state.bannerIsSessionResult = isSessionResult;
  els.banner.dataset.kind = kind;
  els.bannerText.textContent = text;
  els.bannerActions.replaceChildren();

  if (cancelRequestId) {
    const cancelBtn = document.createElement('button');
    cancelBtn.type = 'button';
    cancelBtn.className = 'btn btn-secondary btn-sm';
    cancelBtn.textContent = 'Cancel Scan';
    cancelBtn.addEventListener('click', () => {
      void cancelNative(cancelRequestId);
    });
    els.bannerActions.append(cancelBtn);
  }

  if (settingsTarget?.pane && settingsTarget?.section) {
    const settingsBtn = document.createElement('button');
    settingsBtn.type = 'button';
    settingsBtn.className = 'btn btn-secondary btn-sm';
    settingsBtn.textContent = 'Open Gaze Settings';
    settingsBtn.addEventListener('click', () => {
      void openGazeSettings(settingsTarget);
    });
    els.bannerActions.append(settingsBtn);
  }

  els.bannerActions.hidden = els.bannerActions.childElementCount === 0;
  els.banner.hidden = false;
}

function hideBanner({ clearSession = false } = {}) {
  const shouldClear = clearSession || state.bannerIsSessionResult;
  state.bannerIsSessionResult = false;
  els.banner.hidden = true;
  els.bannerActions.replaceChildren();
  els.bannerActions.hidden = true;
  if (shouldClear) {
    void clearStoredLastActionResult();
  }
}

function stopClipboardCountdown() {
  if (state.clipboardTimer !== null) {
    clearInterval(state.clipboardTimer);
    state.clipboardTimer = null;
  }
  state.clipboardSecondsRemaining = 0;
}

async function copySecretWithAutoClear(secret, label) {
  const copied = await writeClipboardText(secret);
  if (!copied) {
    showBanner({
      kind: 'error',
      text: `Could not copy ${label} to the clipboard. Keep Gaze open and try again.`,
    });
    return false;
  }

  stopClipboardCountdown();
  state.clipboardSecondsRemaining = CLIPBOARD_CLEAR_SECONDS;
  els.clipboardText.textContent = `Copied ${label} — clears in ${state.clipboardSecondsRemaining}s while open`;
  els.clipboardClear.hidden = false;
  els.clipboardBanner.hidden = false;

  state.clipboardTimer = setInterval(async () => {
    state.clipboardSecondsRemaining -= 1;
    if (state.clipboardSecondsRemaining <= 0) {
      stopClipboardCountdown();
      const { cleared, message } = await clearClipboardWithStatus();
      els.clipboardText.textContent = message;
      els.clipboardClear.hidden = true;
      setTimeout(() => {
        if (state.clipboardTimer === null) {
          els.clipboardBanner.hidden = true;
        }
      }, cleared ? 3000 : 6000);
      return;
    }
    els.clipboardText.textContent = `Copied ${label} — clears in ${state.clipboardSecondsRemaining}s while open`;
  }, 1000);

  return true;
}

async function copyPlainText(value, label) {
  const copied = await writeClipboardText(value);
  if (!copied) {
    showBanner({ kind: 'error', text: `Could not copy ${label} to the clipboard.` });
    return;
  }
  showBanner({ kind: 'ok', text: `Copied ${label}.` });
}

function selectTab(tabName) {
  for (const button of els.tabs) {
    const active = button.dataset.tab === tabName;
    button.setAttribute('aria-selected', active ? 'true' : 'false');
  }
  els.panelFill.hidden = tabName !== 'fill';
  els.panelSave.hidden = tabName !== 'save';
  els.panelLock.hidden = tabName !== 'lock';
}

function setBusy(busy, requestId = null) {
  state.busy = busy;
  state.activeScanRequestId = requestId;
  renderAccounts();
  updateSaveFormAvailability();
}

function pageModeLabel(inspection) {
  if (!state.origin) return 'Open an HTTPS website to fill or save passwords.';
  if (!inspection?.ok) {
    return 'No login form found on this page. You can still copy credentials or save an account.';
  }
  switch (inspection.mode) {
    case 'login':
      return 'Login form detected. Scan your face to fill username and password.';
    case 'password-only':
      return 'Password step detected. Scan your face to fill password.';
    case 'username-only':
      return 'Username step detected. Fill username to advance to the password step.';
    case 'otp':
      return '2FA verification field detected.';
    case 'signup':
      return 'New password form detected. Use Save tab to generate and fill a password.';
    default:
      return '';
  }
}

async function ensureActiveOriginAndDocument() {
  const latest = await activeTab();
  if (!latest || latest.id !== state.tab?.id || siteOrigin(latest.url) !== state.origin) {
    throw new Error('The active tab changed. Reopen Gaze on the page.');
  }
  return latest;
}

async function runPageFill(payload) {
  await ensureActiveOriginAndDocument();
  if (!state.documentId) {
    throw new Error('This page does not allow filling. Copy the value instead.');
  }
  const [result] = await chrome.scripting.executeScript({
    target: { tabId: state.tab.id, documentIds: [state.documentId] },
    func: fillPageAction,
    args: [state.origin, payload],
  });
  if (!result?.result) {
    throw new Error('The form changed. Review the page and try again.');
  }
}

async function handleFillPassword(account, { copyOnly = false } = {}) {
  const requestId = makeRequestId();
  setBusy(true, requestId);
  showBanner({
    kind: 'info',
    text: 'Look at your camera and follow the Gaze prompt…',
    cancelRequestId: requestId,
  });

  try {
    const response = await sendNative(
      {
        command: 'fill',
        origin: state.origin,
        accountID: account.id,
        targetHost: account.host,
      },
      { requestId },
    );

    if (response.origin !== state.origin) {
      throw new Error('Origin mismatch returned from Gaze.');
    }

    if (copyOnly) {
      hideBanner();
      await copySecretWithAutoClear(response.password, 'password');
      return;
    }

    const mode = state.inspection?.mode;
    const action = mode === 'password-only' ? 'password-only' : 'login';
    await runPageFill({
      action,
      origin: state.origin,
      username: response.username,
      password: response.password,
    });
    showBanner({ kind: 'ok', text: 'Filled. Review the form before signing in.' });
  } catch (error) {
    showBanner({
      kind: error.errorCode === 'cancelled' ? 'warning' : 'error',
      text: error.message,
      settingsTarget: error.settingsTarget,
    });
  } finally {
    setBusy(false, null);
  }
}

async function handleTotpAction(account, { copyOnly = false } = {}) {
  const requestId = makeRequestId();
  setBusy(true, requestId);
  showBanner({
    kind: 'info',
    text: 'Look at your camera to verify your face for 2FA…',
    cancelRequestId: requestId,
  });

  try {
    const response = await sendNative(
      {
        command: 'totp',
        origin: state.origin,
        accountID: account.id,
        targetHost: account.host,
      },
      { requestId },
    );

    if (response.origin !== state.origin) {
      throw new Error('Origin mismatch returned from Gaze.');
    }

    if (copyOnly || state.inspection?.mode !== 'otp') {
      hideBanner();
      await copySecretWithAutoClear(response.code, '2FA code');
      return;
    }

    await runPageFill({
      action: 'otp',
      origin: state.origin,
      code: response.code,
    });
    showBanner({ kind: 'ok', text: `Filled 2FA code (${response.secondsRemaining}s remaining).` });
  } catch (error) {
    showBanner({
      kind: error.errorCode === 'cancelled' ? 'warning' : 'error',
      text: error.message,
      settingsTarget: error.settingsTarget,
    });
  } finally {
    setBusy(false, null);
  }
}

async function handleFillUsername(account) {
  try {
    await runPageFill({
      action: 'username-only',
      origin: state.origin,
      username: account.username,
    });
    showBanner({ kind: 'ok', text: `Filled ${account.username}.` });
  } catch (error) {
    showBanner({ kind: 'error', text: error.message });
  }
}

function createBadge(text, className) {
  const span = document.createElement('span');
  span.className = `badge ${className}`;
  span.textContent = text;
  return span;
}

function createActionButton(label, { primary = false, onClick }) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = `btn btn-sm ${primary ? 'btn-primary' : 'btn-secondary'}`;
  button.textContent = label;
  button.disabled = state.busy;
  button.addEventListener('click', onClick);
  return button;
}

function renderAccounts() {
  els.accountList.replaceChildren();
  els.accountSearchWrap.hidden = state.accounts.length < 4;

  if (!state.origin) {
    els.fillEmptyText.textContent = 'Open an HTTPS website to fill or save passwords.';
    els.fillEmptyCta.hidden = true;
    els.fillEmpty.hidden = false;
    return;
  }

  if (state.accounts.length === 0) {
    els.fillEmptyText.textContent = state.status
      ? `No passwords saved for ${state.hostname}.`
      : 'Connect Gaze in Settings to view saved accounts for this site.';
    els.fillEmptyCta.hidden = !state.status;
    els.fillEmpty.hidden = false;
    return;
  }

  const query = els.accountSearch.value.trim().toLowerCase();
  const filtered = query
    ? state.accounts.filter(acc =>
        acc.username.toLowerCase().includes(query) || acc.host.toLowerCase().includes(query))
    : state.accounts;

  if (filtered.length === 0) {
    els.fillEmptyText.textContent = 'No matching accounts.';
    els.fillEmptyCta.hidden = true;
    els.fillEmpty.hidden = false;
    return;
  }

  els.fillEmpty.hidden = true;
  const mode = state.inspection?.ok ? state.inspection.mode : 'none';

  for (const account of filtered) {
    const card = document.createElement('article');
    card.className = 'account-card';

    const meta = document.createElement('div');
    meta.className = 'account-meta';

    const usernameEl = document.createElement('div');
    usernameEl.className = 'account-username';
    usernameEl.textContent = account.username;

    const badges = document.createElement('div');
    badges.className = 'account-badges';
    badges.append(createBadge(account.faceName || 'Enrolled Face', 'badge-face'));
    if (account.matchKind === 'related') {
      badges.append(createBadge('Related domain', 'badge-related'));
    }
    if (account.hasTOTP) {
      badges.append(createBadge('2FA', 'badge-totp'));
    }

    meta.append(usernameEl, badges);

    if (account.matchKind === 'related') {
      const hostNote = document.createElement('div');
      hostNote.className = 'account-host';
      hostNote.textContent = `Saved for ${account.host}`;
      meta.append(hostNote);
    }

    const actions = document.createElement('div');
    actions.className = 'account-actions';

    if (mode === 'login' || mode === 'password-only') {
      actions.append(createActionButton('Scan Face & Fill', {
        primary: true,
        onClick: () => void handleFillPassword(account, { copyOnly: false }),
      }));
      actions.append(createActionButton('Copy Password (30s)', {
        onClick: () => void handleFillPassword(account, { copyOnly: true }),
      }));
      if (account.hasTOTP) {
        actions.append(createActionButton('Copy 2FA (30s)', {
          onClick: () => void handleTotpAction(account, { copyOnly: true }),
        }));
      }
    } else if (mode === 'username-only') {
      actions.append(createActionButton('Fill Username', {
        primary: true,
        onClick: () => void handleFillUsername(account),
      }));
      actions.append(createActionButton('Copy Password (30s)', {
        onClick: () => void handleFillPassword(account, { copyOnly: true }),
      }));
      if (account.hasTOTP) {
        actions.append(createActionButton('Copy 2FA (30s)', {
          onClick: () => void handleTotpAction(account, { copyOnly: true }),
        }));
      }
    } else if (mode === 'otp') {
      if (account.hasTOTP) {
        actions.append(createActionButton('Scan Face & Fill 2FA', {
          primary: true,
          onClick: () => void handleTotpAction(account, { copyOnly: false }),
        }));
        actions.append(createActionButton('Copy 2FA (30s)', {
          onClick: () => void handleTotpAction(account, { copyOnly: true }),
        }));
      }
      actions.append(createActionButton('Copy Username', {
        onClick: () => void copyPlainText(account.username, 'username'),
      }));
      actions.append(createActionButton('Copy Password (30s)', {
        onClick: () => void handleFillPassword(account, { copyOnly: true }),
      }));
    } else {
      actions.append(createActionButton('Copy Username', {
        onClick: () => void copyPlainText(account.username, 'username'),
      }));
      actions.append(createActionButton('Copy Password (30s)', {
        primary: true,
        onClick: () => void handleFillPassword(account, { copyOnly: true }),
      }));
      if (account.hasTOTP) {
        actions.append(createActionButton('Copy 2FA (30s)', {
          onClick: () => void handleTotpAction(account, { copyOnly: true }),
        }));
      }
    }

    card.append(meta, actions);
    els.accountList.append(card);
  }
}

function populateSaveForm() {
  els.saveHost.textContent = state.hostname || 'Open an HTTPS site';

  const exactAccounts = state.accounts.filter(acc => acc.matchKind === 'exact');
  els.saveReplace.replaceChildren();
  els.saveReplace.add(new Option('Save as new account', ''));
  for (const account of exactAccounts) {
    els.saveReplace.add(new Option(`Update ${account.username}`, account.id));
  }
  els.saveReplaceWrap.hidden = exactAccounts.length === 0;

  if (!els.saveUsername.value && state.inspection?.currentUsername) {
    els.saveUsername.value = state.inspection.currentUsername;
  }

  const builtInFaces = (state.status?.enrolledFaces || []).filter(face => face.builtInCamera);
  const previousFace = els.saveFace.value;
  els.saveFace.replaceChildren();
  if (builtInFaces.length === 0) {
    els.saveFace.add(new Option('No built-in face available', ''));
    els.saveFaceWarning.textContent = 'Enroll or enable a face with the built-in camera in Gaze Settings.';
    els.saveFaceWarning.hidden = false;
  } else {
    els.saveFaceWarning.hidden = true;
    for (const face of builtInFaces) {
      els.saveFace.add(new Option(face.name, face.id));
    }
    if (previousFace && builtInFaces.some(f => f.id === previousFace)) {
      els.saveFace.value = previousFace;
    }
  }

  els.genFillSignup.hidden = !(state.inspection?.ok && state.inspection.mode === 'signup');
  syncSelectedReplaceAccount();
  updateSaveFormAvailability();
}

function syncSelectedReplaceAccount() {
  const replaceId = els.saveReplace.value;
  const selected = state.accounts.find(acc => acc.id === replaceId) || null;
  if (selected) {
    els.saveUsername.value = selected.username;
    els.savePassword.placeholder = 'Leave blank to keep saved password';
    if ([...els.saveFace.options].some(opt => opt.value === selected.faceID)) {
      els.saveFace.value = selected.faceID;
    }
    els.saveClearTotpWrap.hidden = !selected.hasTOTP;
    if (!selected.hasTOTP) {
      els.saveClearTotp.checked = false;
    }
  } else {
    els.savePassword.placeholder = 'Enter or generate password';
    els.saveClearTotpWrap.hidden = true;
    els.saveClearTotp.checked = false;
  }
  els.saveTotp.disabled = els.saveClearTotp.checked;
}

function updateSaveFormAvailability() {
  const replaceId = els.saveReplace.value;
  const selected = state.accounts.find(acc => acc.id === replaceId) || null;
  const username = els.saveUsername.value.trim();
  const password = els.savePassword.value;
  const faceID = els.saveFace.value;
  const needsPassword = !selected || selected.username !== username;

  const canSave = Boolean(
    !state.busy
    && state.origin
    && username
    && faceID
    && (!needsPassword || password.length > 0),
  );
  els.saveSubmit.disabled = !canSave;
}

function readGeneratorOptions() {
  return {
    length: Number(els.genLength.value),
    uppercase: els.genUpper.checked,
    lowercase: els.genLower.checked,
    digits: els.genDigits.checked,
    symbols: els.genSymbols.checked,
  };
}

function runGenerator() {
  const next = generatePassword(readGeneratorOptions());
  els.savePassword.value = next;
  updateSaveFormAvailability();
  return next;
}

function enforceAtLeastOneGeneratorClass(changedCheckbox) {
  const boxes = [els.genUpper, els.genLower, els.genDigits, els.genSymbols];
  if (!boxes.some(box => box.checked)) {
    changedCheckbox.checked = true;
  }
}

async function handleFillGeneratedSignup() {
  if (!state.origin || !state.documentId) return;
  const password = els.savePassword.value || runGenerator();
  try {
    await runPageFill({
      action: 'new-password',
      origin: state.origin,
      password,
    });
    showBanner({ kind: 'ok', text: 'Filled generated password into the form.' });
  } catch (error) {
    showBanner({ kind: 'error', text: error.message });
  }
}

async function handleSaveSubmit(event) {
  event.preventDefault();
  if (els.saveSubmit.disabled) return;

  const replaceAccountID = els.saveReplace.value || null;
  const username = els.saveUsername.value.trim();
  const password = els.savePassword.value;
  const totpSecret = els.saveClearTotp.checked ? '' : els.saveTotp.value.trim();
  const clearTOTP = els.saveClearTotp.checked;
  const faceID = els.saveFace.value;

  const payload = {
    command: 'save',
    origin: state.origin,
    username,
    faceID,
  };
  if (password) payload.password = password;
  if (totpSecret) payload.totpSecret = totpSecret;
  if (clearTOTP) payload.clearTOTP = true;
  if (replaceAccountID) payload.replaceAccountID = replaceAccountID;

  setBusy(true);
  showBanner({
    kind: 'info',
    text: 'Confirm with Touch ID or your Mac password to save…',
  });

  try {
    const result = await performSaveRequest({ payload, sendNative });
    if (result.ok) {
      const response = result.data;
      els.savePassword.value = '';
      els.saveTotp.value = '';
      els.saveClearTotp.checked = false;
      els.saveTotp.disabled = false;
      await refreshAccountList();
      populateSaveForm();
      renderAccounts();
      showBanner({
        kind: 'ok',
        text: `Saved ${response.account?.username || username} for ${state.hostname}.`,
      });
    } else {
      const error = result.error;
      showBanner({
        kind: error.errorCode === 'ownerAuthCancelled' ? 'warning' : 'error',
        text: error.message,
        settingsTarget: error.settingsTarget,
      });
    }
  } finally {
    setBusy(false);
  }
}

async function refreshAccountList() {
  if (!state.origin) {
    state.accounts = [];
    return;
  }
  const response = await sendNative({
    command: 'list',
    origin: state.origin,
    includeRelated: true,
  });
  state.accounts = Array.isArray(response?.accounts) ? response.accounts : [];
}

async function inspectCurrentTab() {
  if (!state.origin || !Number.isInteger(state.tab?.id)) {
    state.documentId = null;
    state.inspection = null;
    return;
  }
  try {
    const [target] = await chrome.scripting.executeScript({
      target: { tabId: state.tab.id, frameIds: [0] },
      func: inspectLoginPage,
      args: [state.origin],
    });
    state.documentId = target?.documentId ?? null;
    state.inspection = target?.result ?? null;
  } catch {
    state.documentId = null;
    state.inspection = {
      ok: false,
      mode: 'none',
      reason: 'This page restricts script inspection — copy credentials below.',
    };
  }
}

async function restoreLastActionBanner() {
  try {
    const resp = await chrome.runtime.sendMessage({ type: 'status:lastActionResult' });
    const result = resp?.lastActionResult;
    if (!result || typeof result.timestamp !== 'number') return;
    if (Date.now() - result.timestamp > LAST_RESULT_MAX_AGE_MS) return;
    if (result.origin && state.origin && result.origin !== state.origin) return;

    if (result.ok) {
      showBanner({ kind: 'ok', text: result.message, isSessionResult: true });
    } else {
      showBanner({
        kind: result.errorCode === 'ownerAuthCancelled' ? 'warning' : 'error',
        text: result.error,
        settingsTarget: result.settingsTarget,
        isSessionResult: true,
      });
    }
  } catch {
    // Ignore session restore errors.
  }
}

function wireEvents() {
  els.openSettings.addEventListener('click', () => void openGazeSettings());
  els.lockOpenSettings.addEventListener('click', () => void openGazeSettings());
  els.bannerDismiss.addEventListener('click', () => hideBanner({ clearSession: true }));
  els.clipboardClear.addEventListener('click', async () => {
    stopClipboardCountdown();
    const { cleared, message } = await clearClipboardWithStatus();
    if (cleared) {
      els.clipboardBanner.hidden = true;
    } else {
      els.clipboardText.textContent = message;
      els.clipboardClear.hidden = true;
    }
  });

  for (const button of els.tabs) {
    button.addEventListener('click', () => selectTab(button.dataset.tab));
  }

  els.accountSearch.addEventListener('input', renderAccounts);
  els.fillEmptyCta.addEventListener('click', () => {
    selectTab('save');
    els.saveUsername.focus();
  });

  els.saveReplace.addEventListener('change', () => {
    syncSelectedReplaceAccount();
    updateSaveFormAvailability();
  });
  els.saveUsername.addEventListener('input', updateSaveFormAvailability);
  els.savePassword.addEventListener('input', updateSaveFormAvailability);
  els.saveFace.addEventListener('change', updateSaveFormAvailability);

  els.saveClearTotp.addEventListener('change', () => {
    els.saveTotp.disabled = els.saveClearTotp.checked;
    if (els.saveClearTotp.checked) els.saveTotp.value = '';
  });

  els.togglePasswordVisibility.addEventListener('click', () => {
    const showing = els.savePassword.type === 'text';
    els.savePassword.type = showing ? 'password' : 'text';
    els.togglePasswordVisibility.textContent = showing ? 'Show' : 'Hide';
  });

  els.toggleGenerator.addEventListener('click', () => {
    const willOpen = els.generatorPanel.hidden;
    els.generatorPanel.hidden = !willOpen;
    if (willOpen) {
      runGenerator();
    }
  });

  els.genLength.addEventListener('input', () => {
    els.genLengthValue.textContent = `${els.genLength.value} chars`;
    runGenerator();
  });

  for (const box of [els.genUpper, els.genLower, els.genDigits, els.genSymbols]) {
    box.addEventListener('change', () => {
      enforceAtLeastOneGeneratorClass(box);
      runGenerator();
    });
  }

  els.genRegenerate.addEventListener('click', () => {
    runGenerator();
  });
  els.genFillSignup.addEventListener('click', () => {
    void handleFillGeneratedSignup();
  });

  els.saveForm.addEventListener('submit', event => {
    void handleSaveSubmit(event);
  });
}

async function init() {
  wireEvents();

  state.tab = await activeTab();
  state.origin = siteOrigin(state.tab?.url);
  state.hostname = state.origin ? new URL(state.origin).hostname : null;
  els.siteHost.textContent = state.hostname || 'Not an HTTPS website';

  await Promise.all([
    inspectCurrentTab(),
    restoreLastActionBanner(),
  ]);

  els.pageModeNote.textContent = pageModeLabel(state.inspection);
  els.pageModeNote.hidden = !els.pageModeNote.textContent;

  try {
    const status = await sendNative({ command: 'status' });
    state.status = status;

    if (status.ready) {
      setReadiness('ready', 'Ready');
    } else {
      setReadiness('warning', status.isPaused ? 'Paused' : 'Needs Setup');
      if (status.readinessIssue) {
        const target = status.isPaused || status.isLockedOut || !status.enrolledFaces?.some(f => f.builtInCamera)
          ? { pane: 'face', section: 'hero' }
          : !status.cameraAuthorized
            ? { pane: 'security', section: 'permissionsSection' }
            : { pane: 'security', section: 'browserConnectionSection' };
        state.headerSettingsTarget = target;
        if (els.banner.hidden) {
          showBanner({
            kind: 'warning',
            text: status.readinessIssue,
            settingsTarget: target,
          });
        }
      }
    }

    if (state.origin) {
      await refreshAccountList();
    }
  } catch (error) {
    state.status = null;
    setReadiness('error', 'Disconnected');
    if (error.settingsTarget) {
      state.headerSettingsTarget = error.settingsTarget;
    }
    showBanner({
      kind: 'error',
      text: error.message,
      settingsTarget: error.settingsTarget,
    });
  }

  populateSaveForm();
  renderAccounts();
}

void init();
}

if (
  typeof globalThis.chrome !== 'undefined'
  && typeof globalThis.document !== 'undefined'
  && globalThis.chrome?.runtime?.connect
) {
  bootstrapPopup();
}
