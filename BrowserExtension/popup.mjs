import { fillPageAction, inspectLoginPage, siteOrigin } from './fill.mjs';
import { generatePassword } from './generator.mjs';
import { originPattern } from './lock_state.mjs';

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

async function performBrokerRequest({ payload, sendNative, runtime = globalThis.chrome?.runtime }) {
  try {
    const data = await sendNative(payload);
    await clearStoredLastActionResult(runtime);
    return { ok: true, data };
  } catch (error) {
    await clearStoredLastActionResult(runtime);
    return { ok: false, error };
  }
}

export function performSaveRequest(options) {
  return performBrokerRequest(options);
}

export function performMutateLockRule(options) {
  return performBrokerRequest(options);
}

export async function requestOriginPermissionAndLock({
  origin,
  permissions = globalThis.chrome?.permissions,
  sendNative,
  runtime = globalThis.chrome?.runtime,
}) {
  const pattern = originPattern(origin);
  if (!pattern) {
    const err = new Error('Gaze can lock only valid HTTPS websites.');
    err.errorCode = 'invalidOrigin';
    err.settingsTarget = null;
    return { ok: false, error: err };
  }
  let granted;
  try {
    granted = await permissions.request({ origins: [pattern] });
  } catch (error) {
    return { ok: false, error };
  }
  if (!granted) {
    return { ok: false, cancelled: true, reason: 'permissionDenied' };
  }
  const result = await performMutateLockRule({
    payload: { command: 'mutateLockRule', action: 'add', origin },
    sendNative,
    runtime,
  });
  if (!result.ok) {
    return result;
  }
  await runtime?.sendMessage?.({ type: 'siteLock:sync' }).catch(() => null);
  return result;
}

export async function requestPendingHostPermission({
  host,
  permissions = globalThis.chrome?.permissions,
  runtime = globalThis.chrome?.runtime,
}) {
  const pattern = originPattern(`https://${host}`);
  if (!pattern) {
    const err = new Error('Invalid website host.');
    err.errorCode = 'invalidOrigin';
    err.settingsTarget = null;
    return { ok: false, error: err };
  }
  let granted;
  try {
    granted = await permissions.request({ origins: [pattern] });
  } catch (error) {
    return { ok: false, error };
  }
  if (!granted) {
    return { ok: false, cancelled: true, reason: 'permissionDenied' };
  }
  const data = await runtime?.sendMessage?.({ type: 'siteLock:sync' }).catch(() => null);
  return { ok: true, data };
}

export function resolveReadinessSettingsTarget(status) {
  if (status?.readinessTarget?.pane && status?.readinessTarget?.section) {
    return {
      pane: status.readinessTarget.pane,
      section: status.readinessTarget.section,
    };
  }
  if (status?.isPaused || status?.isLockedOut) {
    return { pane: 'face', section: 'hero' };
  }
  if (!status?.cameraAuthorized) {
    return { pane: 'security', section: 'permissionsSection' };
  }
  const faces = Array.isArray(status?.enrolledFaces) ? status.enrolledFaces : [];
  if (faces.length === 0 || !faces.every(face => face.builtInCamera)) {
    return { pane: 'face', section: 'hero' };
  }
  return { pane: 'security', section: 'browserConnectionSection' };
}

export async function performSiteUnlock({
  origin,
  tabId = null,
  mode = 'face',
  requestId = null,
  clientId = null,
  ensurePortReady = null,
  runtime = globalThis.chrome?.runtime,
}) {
  try {
    if (mode === 'face' && typeof ensurePortReady === 'function') {
      const connected = await ensurePortReady();
      if (!connected) {
        return {
          ok: false,
          errorCode: 'cancelled',
          error: 'Popup connection closed.',
          settingsTarget: null,
        };
      }
    }
    return await runtime.sendMessage({
      type: 'siteLock:unlock',
      origin,
      tabId,
      mode,
      requestId,
      clientId,
    });
  } finally {
    await clearStoredLastActionResult(runtime);
  }
}

export async function setTabsBadgePreference({
  enabled,
  origin = null,
  tabId = null,
  permissions = globalThis.chrome?.permissions,
  runtime = globalThis.chrome?.runtime,
}) {
  let effectiveEnabled = false;
  let denied = false;
  if (enabled) {
    const granted = await permissions.request({ permissions: ['tabs'] });
    effectiveEnabled = Boolean(granted);
    denied = !granted;
  } else {
    await permissions.remove({ permissions: ['tabs'] });
    effectiveEnabled = false;
  }
  await runtime?.sendMessage?.({
    type: 'badge:refreshHostIndex',
    enabled: effectiveEnabled,
    origin,
    tabId,
  });
  return { ok: true, enabled: effectiveEnabled, denied };
}

function bootstrapPopup() {
const clientId = typeof globalThis.crypto?.randomUUID === 'function'
  ? globalThis.crypto.randomUUID()
  : `popup-${Date.now()}-${Math.random().toString(16).slice(2)}`;

const popupPort = chrome.runtime.connect({ name: 'gaze-popup' });
let portConnected = true;

const readyPromise = new Promise(resolve => {
  let settled = false;
  let readyTimer = null;
  const finish = () => {
    if (settled) return;
    settled = true;
    if (readyTimer !== null) {
      clearTimeout(readyTimer);
      readyTimer = null;
    }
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
  if (!settled) {
    readyTimer = setTimeout(finish, 150);
  }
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
  lockPendingCard: document.querySelector('#lock-pending-card'),
  lockPendingList: document.querySelector('#lock-pending-list'),
  lockSiteHost: document.querySelector('#lock-site-host'),
  lockSiteStatus: document.querySelector('#lock-site-status'),
  lockSiteNote: document.querySelector('#lock-site-note'),
  lockAddWrap: document.querySelector('#lock-add-wrap'),
  lockThisSite: document.querySelector('#lock-this-site'),
  lockRuleWrap: document.querySelector('#lock-rule-wrap'),
  lockUnlockActions: document.querySelector('#lock-unlock-actions'),
  lockUnlockFace: document.querySelector('#lock-unlock-face'),
  lockUnlockOwner: document.querySelector('#lock-unlock-owner'),
  lockRelockPolicy: document.querySelector('#lock-relock-policy'),
  lockFaceScope: document.querySelector('#lock-face-scope'),
  lockFaceChips: document.querySelector('#lock-face-chips'),
  lockRemoveSite: document.querySelector('#lock-remove-site'),
  lockAllTabs: document.querySelector('#lock-all-tabs'),
  lockOpenSettings: document.querySelector('#lock-open-settings'),
  lockTabsBadgeToggle: document.querySelector('#lock-tabs-badge-toggle'),
};

const state = {
  tab: null,
  origin: null,
  hostname: null,
  documentId: null,
  inspection: null,
  status: null,
  accounts: [],
  lockStatus: null,
  pendingPermissions: null,
  tabsBadgeEnabled: false,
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

function updateAccountButtonsAvailability() {
  if (!els.accountList) return;
  for (const button of els.accountList.querySelectorAll('button')) {
    button.disabled = state.busy;
  }
}

function setBusy(busy, requestId = null) {
  state.busy = busy;
  state.activeScanRequestId = requestId;
  updateAccountButtonsAvailability();
  updateSaveFormAvailability();
  updateLockControlsAvailability();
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

async function fetchLockState() {
  try {
    const [hasTabs, pendingResp, statusResp] = await Promise.all([
      chrome.permissions?.contains?.({ permissions: ['tabs'] }).catch(() => false) ?? false,
      chrome.runtime.sendMessage({ type: 'siteLock:pendingPermissions' }).catch(() => null),
      state.origin
        ? chrome.runtime.sendMessage({
            type: 'siteLock:status',
            origin: state.origin,
            tabId: state.tab?.id,
          }).catch(() => null)
        : null,
    ]);

    state.tabsBadgeEnabled = Boolean(hasTabs);
    state.pendingPermissions = pendingResp?.ok ? pendingResp : null;
    state.lockStatus = statusResp?.ok ? statusResp : null;
  } catch {
    state.tabsBadgeEnabled = false;
    state.pendingPermissions = null;
    state.lockStatus = null;
  }
}

async function refreshLockState() {
  await fetchLockState();
  renderLockTab();
}

function updateLockControlsAvailability() {
  const busy = state.busy;
  const hasLockedHosts = (state.pendingPermissions?.lockedHosts?.length ?? 0) > 0;
  if (els.lockThisSite) els.lockThisSite.disabled = busy || !state.origin;
  if (els.lockUnlockFace) els.lockUnlockFace.disabled = busy;
  if (els.lockUnlockOwner) els.lockUnlockOwner.disabled = busy;
  if (els.lockRelockPolicy) els.lockRelockPolicy.disabled = busy;
  if (els.lockFaceScope) els.lockFaceScope.disabled = busy;
  if (els.lockRemoveSite) els.lockRemoveSite.disabled = busy;
  if (els.lockAllTabs) els.lockAllTabs.disabled = busy || !hasLockedHosts;
  if (els.lockTabsBadgeToggle) els.lockTabsBadgeToggle.disabled = busy;
  if (els.lockFaceChips) {
    for (const box of els.lockFaceChips.querySelectorAll('input[type="checkbox"]')) {
      box.disabled = busy;
    }
  }
  if (els.lockPendingList) {
    for (const btn of els.lockPendingList.querySelectorAll('button')) {
      btn.disabled = busy;
    }
  }
}

function renderLockFaceChips(allowedFaceIDs) {
  els.lockFaceChips.replaceChildren();
  if (!Array.isArray(allowedFaceIDs)) {
    els.lockFaceChips.hidden = true;
    return;
  }

  const enrolledFaces = state.status?.enrolledFaces || [];
  els.lockFaceChips.hidden = false;

  if (enrolledFaces.length === 0) {
    const emptyNote = document.createElement('p');
    emptyNote.className = 'helper-note';
    emptyNote.textContent = 'No enabled faces in Gaze Settings.';
    els.lockFaceChips.append(emptyNote);
    return;
  }

  const selectedSet = new Set(allowedFaceIDs);
  let hasActiveSelection = false;
  for (const face of enrolledFaces) {
    const label = document.createElement('label');
    label.className = 'check-chip';

    const checkbox = document.createElement('input');
    checkbox.type = 'checkbox';
    checkbox.value = face.id;
    checkbox.checked = selectedSet.has(face.id);
    if (checkbox.checked) hasActiveSelection = true;
    checkbox.disabled = state.busy;
    checkbox.addEventListener('change', () => {
      void handleFaceChipChange(checkbox);
    });

    const text = document.createElement('span');
    text.textContent = face.name;

    label.append(checkbox, text);
    els.lockFaceChips.append(label);
  }
  if (!hasActiveSelection && allowedFaceIDs.length > 0) {
    const note = document.createElement('p');
    note.className = 'field-warning';
    note.textContent = 'Previously allowed faces are disabled in Gaze Settings. Select a face above.';
    els.lockFaceChips.append(note);
  }
}

function renderLockTab() {
  const pendingHosts = state.pendingPermissions?.pendingPermissionHosts || [];
  els.lockPendingList.replaceChildren();
  els.lockPendingCard.hidden = pendingHosts.length === 0;
  for (const host of pendingHosts) {
    const row = document.createElement('div');
    row.className = 'lock-pending-row';

    const hostEl = document.createElement('span');
    hostEl.className = 'lock-pending-host';
    hostEl.textContent = host;

    const enableBtn = document.createElement('button');
    enableBtn.type = 'button';
    enableBtn.className = 'btn btn-primary btn-sm';
    enableBtn.textContent = 'Enable in Browser';
    enableBtn.disabled = state.busy;
    enableBtn.addEventListener('click', () => handleGrantPendingHost(host));

    row.append(hostEl, enableBtn);
    els.lockPendingList.append(row);
  }

  els.lockSiteHost.textContent = state.hostname || 'Not an HTTPS website';

  if (!state.origin) {
    els.lockSiteStatus.dataset.state = 'unprotected';
    els.lockSiteStatus.textContent = 'Unavailable';
    els.lockSiteNote.textContent = 'Open an HTTPS website to lock or manage protection for that site.';
    els.lockAddWrap.hidden = true;
    els.lockRuleWrap.hidden = true;
  } else if (!state.lockStatus) {
    els.lockSiteStatus.dataset.state = 'unprotected';
    els.lockSiteStatus.textContent = 'Unavailable';
    els.lockSiteNote.textContent = 'Connect Gaze in Settings to manage Website Lock.';
    els.lockAddWrap.hidden = true;
    els.lockRuleWrap.hidden = true;
  } else if (!state.lockStatus.isProtected) {
    els.lockSiteStatus.dataset.state = 'unprotected';
    els.lockSiteStatus.textContent = 'Not locked';
    els.lockSiteNote.textContent = 'Require face verification or Mac owner authentication before this site loads.';
    els.lockAddWrap.hidden = false;
    els.lockRuleWrap.hidden = true;
  } else {
    const isPending = pendingHosts.includes(state.hostname);
    const rule = state.lockStatus.rule;
    const isLocked = Boolean(state.lockStatus.locked);

    if (isPending) {
      els.lockSiteStatus.dataset.state = 'pending';
      els.lockSiteStatus.textContent = 'Needs Permission';
      els.lockSiteNote.textContent = 'Click Enable in Browser above to activate the privacy shield for this site.';
      els.lockUnlockActions.hidden = true;
    } else if (isLocked) {
      els.lockSiteStatus.dataset.state = 'locked';
      els.lockSiteStatus.textContent = 'Locked';
      els.lockSiteNote.textContent = 'This tab is shielded until you verify your face or Mac password.';
      els.lockUnlockActions.hidden = false;
    } else {
      els.lockSiteStatus.dataset.state = 'unlocked';
      els.lockSiteStatus.textContent = 'Unlocked';
      const who = state.lockStatus.lease?.verifiedFaceName;
      els.lockSiteNote.textContent = who ? `Unlocked (${who}).` : 'Unlocked for this session.';
      els.lockUnlockActions.hidden = true;
    }

    els.lockAddWrap.hidden = true;
    els.lockRuleWrap.hidden = false;
    els.lockRelockPolicy.value = rule?.relockPolicy || 'afterFiveMinutes';
    const allowedFaceIDs = Array.isArray(rule?.allowedFaceIDs) ? rule.allowedFaceIDs : null;
    els.lockFaceScope.value = allowedFaceIDs ? 'specific' : 'any';
    renderLockFaceChips(allowedFaceIDs);
  }

  els.lockTabsBadgeToggle.checked = Boolean(state.tabsBadgeEnabled);
  updateLockControlsAvailability();
}

function handleLockThisSite() {
  if (!state.origin || state.busy) return;
  const lockPromise = requestOriginPermissionAndLock({
    origin: state.origin,
    permissions: chrome.permissions,
    sendNative,
    runtime: chrome.runtime,
  });
  setBusy(true);
  void lockPromise
    .then(async result => {
      if (result.cancelled) {
        showBanner({
          kind: 'warning',
          text: `Host permission is required to lock ${state.hostname}.`,
        });
        return;
      }
      if (!result.ok) {
        const error = result.error;
        showBanner({
          kind: error?.errorCode === 'ownerAuthCancelled' ? 'warning' : 'error',
          text: error?.message || `Could not lock ${state.hostname}.`,
          settingsTarget: error?.settingsTarget ?? null,
        });
        return;
      }
      await refreshLockState();
      showBanner({ kind: 'ok', text: `Locked ${state.hostname} with Gaze.` });
    })
    .catch(error => {
      showBanner({
        kind: 'error',
        text: error?.message || `Could not lock ${state.hostname}.`,
        settingsTarget: error?.settingsTarget ?? null,
      });
    })
    .finally(() => {
      setBusy(false);
    });
}

function handleGrantPendingHost(host) {
  if (!host || state.busy) return;
  const permPromise = requestPendingHostPermission({
    host,
    permissions: chrome.permissions,
    runtime: chrome.runtime,
  });
  setBusy(true);
  void permPromise
    .then(async result => {
      if (result.cancelled) {
        showBanner({
          kind: 'warning',
          text: `Host permission is required to shield ${host} in this browser.`,
        });
        return;
      }
      if (!result.ok) {
        showBanner({
          kind: 'error',
          text: result.error?.message || `Could not enable Website Lock for ${host}.`,
          settingsTarget: result.error?.settingsTarget ?? null,
        });
        return;
      }
      await refreshLockState();
      showBanner({ kind: 'ok', text: `Enabled Website Lock for ${host}.` });
    })
    .catch(error => {
      showBanner({
        kind: 'error',
        text: error?.message || `Could not enable Website Lock for ${host}.`,
        settingsTarget: error?.settingsTarget ?? null,
      });
    })
    .finally(() => {
      setBusy(false);
    });
}

async function handleUnlockCurrentSite(mode) {
  if (!state.origin || state.busy) return;
  const requestId = makeRequestId();
  setBusy(true, mode === 'face' ? requestId : null);
  showBanner({
    kind: 'info',
    text: mode === 'face'
      ? `Look at your camera to unlock ${state.hostname}…`
      : 'Confirm with Touch ID or your Mac password…',
    cancelRequestId: mode === 'face' ? requestId : null,
  });

  try {
    const response = await performSiteUnlock({
      origin: state.origin,
      tabId: state.tab?.id,
      mode,
      requestId,
      clientId,
      ensurePortReady: async () => {
        await readyPromise;
        return portConnected;
      },
      runtime: chrome.runtime,
    });
    if (!response?.ok) {
      showBanner({
        kind: response?.errorCode === 'cancelled' || response?.errorCode === 'ownerAuthCancelled'
          ? 'warning'
          : 'error',
        text: response?.error || `Could not unlock ${state.hostname}.`,
        settingsTarget: response?.settingsTarget ?? null,
      });
      return;
    }
    await refreshLockState();
    showBanner({ kind: 'ok', text: `Unlocked ${state.hostname}.` });
  } catch (error) {
    showBanner({ kind: 'error', text: error?.message || `Could not unlock ${state.hostname}.` });
  } finally {
    setBusy(false, null);
  }
}

async function handleUpdateLockRule(patch, successMessage) {
  if (!state.origin || state.busy) return;
  setBusy(true);
  showBanner({
    kind: 'info',
    text: 'Updating Website Lock rule…',
  });
  try {
    const result = await performMutateLockRule({
      payload: {
        command: 'mutateLockRule',
        action: 'update',
        origin: state.origin,
        ...patch,
      },
      sendNative,
    });
    if (!result.ok) {
      const error = result.error;
      showBanner({
        kind: error?.errorCode === 'ownerAuthCancelled' ? 'warning' : 'error',
        text: error?.message || `Could not update Website Lock for ${state.hostname}.`,
        settingsTarget: error?.settingsTarget ?? null,
      });
      await refreshLockState();
      return;
    }
    await chrome.runtime.sendMessage({ type: 'siteLock:sync' }).catch(() => null);
    await refreshLockState();
    showBanner({ kind: 'ok', text: successMessage || `Updated Website Lock for ${state.hostname}.` });
  } finally {
    setBusy(false);
  }
}

async function handleFaceScopeChange() {
  const scope = els.lockFaceScope.value;
  if (scope === 'any') {
    await handleUpdateLockRule({ allowedFaceIDs: null }, `Allowed any enabled face for ${state.hostname}.`);
    return;
  }
  const enrolledFaces = state.status?.enrolledFaces || [];
  if (enrolledFaces.length === 0) {
    els.lockFaceScope.value = 'any';
    showBanner({
      kind: 'warning',
      text: 'Enroll or enable a face in Gaze Settings before restricting to specific faces.',
      settingsTarget: { pane: 'face', section: 'hero' },
    });
    return;
  }
  const currentAllowed = state.lockStatus?.rule?.allowedFaceIDs;
  const targetIDs = Array.isArray(currentAllowed) && currentAllowed.length > 0
    ? currentAllowed
    : [enrolledFaces[0].id];
  await handleUpdateLockRule({ allowedFaceIDs: targetIDs }, `Restricted ${state.hostname} to selected faces.`);
}

async function handleFaceChipChange(changedCheckbox) {
  const boxes = [...els.lockFaceChips.querySelectorAll('input[type="checkbox"]')];
  const checkedIDs = boxes.filter(box => box.checked).map(box => box.value);
  if (checkedIDs.length === 0) {
    changedCheckbox.checked = true;
    showBanner({
      kind: 'warning',
      text: 'Select at least one face or switch Allowed Faces to Any enabled face.',
    });
    return;
  }
  await handleUpdateLockRule({ allowedFaceIDs: checkedIDs }, `Updated allowed faces for ${state.hostname}.`);
}

async function handleRemoveSiteLock() {
  if (!state.origin || state.busy) return;
  setBusy(true);
  showBanner({
    kind: 'info',
    text: 'Confirm with Touch ID or your Mac password to remove Website Lock…',
  });
  try {
    const result = await performMutateLockRule({
      payload: {
        command: 'mutateLockRule',
        action: 'remove',
        origin: state.origin,
      },
      sendNative,
    });
    if (!result.ok) {
      const error = result.error;
      showBanner({
        kind: error?.errorCode === 'ownerAuthCancelled' ? 'warning' : 'error',
        text: error?.message || `Could not remove Website Lock for ${state.hostname}.`,
        settingsTarget: error?.settingsTarget ?? null,
      });
      return;
    }
    await chrome.runtime.sendMessage({ type: 'siteLock:sync' }).catch(() => null);
    await refreshLockState();
    showBanner({ kind: 'ok', text: `Removed Website Lock for ${state.hostname}.` });
  } finally {
    setBusy(false);
  }
}

async function handleLockAllTabs() {
  if (state.busy) return;
  setBusy(true);
  try {
    await chrome.runtime.sendMessage({ type: 'siteLock:lockAll', flash: true });
    await refreshLockState();
    showBanner({ kind: 'ok', text: 'Locked all protected tabs.' });
  } catch (error) {
    showBanner({ kind: 'error', text: error?.message || 'Could not lock protected tabs.' });
  } finally {
    setBusy(false);
  }
}

function handleTabsBadgeToggle() {
  if (state.busy) return;
  const enabled = Boolean(els.lockTabsBadgeToggle.checked);
  const togglePromise = setTabsBadgePreference({
    enabled,
    origin: state.origin,
    tabId: state.tab?.id,
    permissions: chrome.permissions,
    runtime: chrome.runtime,
  });
  setBusy(true);
  void togglePromise
    .then(result => {
      state.tabsBadgeEnabled = Boolean(result.enabled);
      els.lockTabsBadgeToggle.checked = state.tabsBadgeEnabled;
      if (result.denied) {
        showBanner({
          kind: 'warning',
          text: 'Tabs permission was not granted — account count badges remain off.',
        });
      }
    })
    .catch(error => {
      els.lockTabsBadgeToggle.checked = state.tabsBadgeEnabled;
      showBanner({ kind: 'error', text: error?.message || 'Could not update tab badge preference.' });
    })
    .finally(() => {
      setBusy(false);
    });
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
  els.lockOpenSettings.addEventListener('click', () => {
    void openGazeSettings({ pane: 'apps', section: 'websiteLockSection' });
  });
  els.lockThisSite.addEventListener('click', () => handleLockThisSite());
  els.lockUnlockFace.addEventListener('click', () => void handleUnlockCurrentSite('face'));
  els.lockUnlockOwner.addEventListener('click', () => void handleUnlockCurrentSite('ownerAuth'));
  els.lockRelockPolicy.addEventListener('change', () => {
    void handleUpdateLockRule(
      { relockPolicy: els.lockRelockPolicy.value },
      `Updated relock policy for ${state.hostname}.`,
    );
  });
  els.lockFaceScope.addEventListener('change', () => void handleFaceScopeChange());
  els.lockRemoveSite.addEventListener('click', () => void handleRemoveSiteLock());
  els.lockAllTabs.addEventListener('click', () => void handleLockAllTabs());
  els.lockTabsBadgeToggle.addEventListener('change', () => handleTabsBadgeToggle());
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
    button.addEventListener('click', () => {
      selectTab(button.dataset.tab);
      if (button.dataset.tab === 'lock') {
        void refreshLockState();
      }
    });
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

  const lockStatePromise = fetchLockState();

  try {
    const status = await sendNative({ command: 'status' });
    state.status = status;

    if (status.ready) {
      setReadiness('ready', 'Ready');
    } else {
      setReadiness('warning', status.isPaused ? 'Paused' : 'Needs Setup');
      if (status.readinessIssue) {
        const target = resolveReadinessSettingsTarget(status);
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

  await lockStatePromise;
  populateSaveForm();
  renderAccounts();
  renderLockTab();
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
