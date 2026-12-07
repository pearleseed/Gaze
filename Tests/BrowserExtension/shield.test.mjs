import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import vm from 'node:vm';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const shieldPath = path.resolve('BrowserExtension/shield.js');

function createMockDomEnv({ initialOverflow = '', hostname = 'mail.google.com' } = {}) {
  let shadowMode = null;
  let observerCallback = null;
  let observerActive = false;

  let takeRecordsCount = 0;
  let styleWriteCount = 0;

  class MockElement {
    constructor(tagName) {
      this.tagName = String(tagName).toUpperCase();
      this.children = [];
      this.parentNode = null;
      this._styleData = {};
      this.style = new Proxy(this._styleData, {
        set(target, prop, value) {
          styleWriteCount += 1;
          target[prop] = value;
          return true;
        },
      });
      this.dataset = {};
      this.attributes = new Map();
      this.listeners = new Map();
      this.textContent = '';
      this.type = '';
      this.disabled = false;
      this.hidden = false;
      this._shadowRoot = null;
    }

    setAttribute(name, value) {
      this.attributes.set(String(name), String(value));
    }

    getAttribute(name) {
      return this.attributes.get(String(name)) ?? null;
    }

    _removeChildSilent(node) {
      const idx = this.children.indexOf(node);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        node.parentNode = null;
      }
      return node;
    }

    append(...nodes) {
      let movedOutOfRoot = false;
      for (const node of nodes) {
        if (!node) continue;
        if (typeof node === 'string') continue;
        if (node.parentNode && node.parentNode !== this) {
          if (node.parentNode === doc.documentElement) movedOutOfRoot = true;
          node.parentNode._removeChildSilent(node);
        }
        if (!this.children.includes(node)) {
          this.children.push(node);
        }
        node.parentNode = this;
      }
      if (observerActive && observerCallback && (this === doc.documentElement || movedOutOfRoot)) {
        observerCallback([{ type: 'childList', target: doc.documentElement }], observerInstance);
      }
    }

    appendChild(node) {
      this.append(node);
      return node;
    }

    removeChild(node) {
      const idx = this.children.indexOf(node);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        node.parentNode = null;
        if (observerActive && observerCallback && this === doc.documentElement) {
          observerCallback([{ type: 'childList', target: this }], observerInstance);
        }
      }
      return node;
    }

    remove() {
      if (this.parentNode) {
        this.parentNode.removeChild(this);
      }
    }

    contains(node) {
      if (node === this) return true;
      return this.children.some(child => child.contains(node));
    }

    attachShadow({ mode }) {
      shadowMode = mode;
      const root = new MockElement('#shadow-root');
      root.mode = mode;
      this._shadowRoot = root;
      return root;
    }

    addEventListener(type, listener) {
      if (!this.listeners.has(type)) this.listeners.set(type, new Set());
      this.listeners.get(type).add(listener);
    }

    click() {
      const set = this.listeners.get('click');
      if (!set) return;
      for (const fn of [...set]) {
        fn({ type: 'click', target: this, preventDefault() {} });
      }
    }
  }

  const observerInstance = {
    observe(target, options) {
      observerActive = Boolean(target && options);
    },
    disconnect() {
      observerActive = false;
    },
    takeRecords() {
      takeRecordsCount += 1;
      return [];
    },
  };

  class MockMutationObserver {
    constructor(cb) {
      observerCallback = cb;
      return observerInstance;
    }
  }

  const documentElement = new MockElement('html');
  documentElement.style.overflow = initialOverflow;

  const doc = {
    documentElement,
    location: { hostname, origin: `https://${hostname}` },
    defaultView: { MutationObserver: MockMutationObserver },
    createElement(tag) {
      return new MockElement(tag);
    },
    createElementNS(_ns, tag) {
      return new MockElement(tag);
    },
  };

  function collectShadowTexts(root) {
    const texts = [];
    const walk = node => {
      if (!node) return;
      if (node.textContent) texts.push(node.textContent);
      for (const child of node.children ?? []) walk(child);
    };
    walk(root);
    return texts;
  }

  function findShadowElements(root, predicate) {
    const matches = [];
    const walk = node => {
      if (!node) return;
      if (predicate(node)) matches.push(node);
      for (const child of node.children ?? []) walk(child);
    };
    walk(root);
    return matches;
  }

  return {
    doc,
    MockMutationObserver,
    get shadowMode() {
      return shadowMode;
    },
    get observerActive() {
      return observerActive;
    },
    get takeRecordsCount() {
      return takeRecordsCount;
    },
    get styleWriteCount() {
      return styleWriteCount;
    },
    resetStyleWriteCount() {
      styleWriteCount = 0;
    },
    triggerObserver(records = []) {
      if (observerActive && observerCallback) {
        observerCallback(records, observerInstance);
      }
    },
    async onUnlock() {
      return { ok: true };
    },
    simulateExternalRemoval() {
      for (const child of [...documentElement.children]) {
        if (child.getAttribute('data-gaze-shield') === 'true' || child._shadowRoot) {
          documentElement.removeChild(child);
        }
      }
    },
    simulateStyleTampering(host) {
      host.style.display = 'none';
      host.hidden = true;
      if (observerActive && observerCallback) {
        observerCallback([{ type: 'attributes', target: host }], observerInstance);
      }
    },
    getShadowRoot(host) {
      return host._shadowRoot;
    },
    collectShadowTexts(host) {
      return collectShadowTexts(host._shadowRoot);
    },
    findShadowElements(host, predicate) {
      return findShadowElements(host._shadowRoot, predicate);
    },
  };
}

test('shield mounts closed Shadow DOM overlay, heals DOM tampering while locked, and highlights Owner Auth after 3 face misses', async () => {
  const { mountShield } = require('../../BrowserExtension/shield.js');
  const env = createMockDomEnv();
  const shield = mountShield(env.doc, { host: 'mail.google.com', onUnlock: env.onUnlock });

  assert.equal(env.shadowMode, 'closed');
  assert.equal(env.doc.documentElement.style.overflow, 'hidden');
  assert.equal(shield.host.style.position, 'fixed');
  assert.equal(shield.host.style.inset, '0');
  assert.equal(String(shield.host.style.zIndex), '2147483647');
  assert.match(String(shield.host.style.backdropFilter), /blur\(28px\)/);

  const texts = env.collectShadowTexts(shield.host);
  assert.equal(texts.some(t => t.includes('mail.google.com')), true);
  assert.equal(texts.some(t => t.includes('Locked by Gaze')), true);

  const svgs = env.findShadowElements(shield.host, el => el.tagName === 'SVG');
  assert.equal(svgs.length, 1);

  env.simulateExternalRemoval();
  assert.equal(env.doc.documentElement.contains(shield.host), true);

  for (let i = 0; i < 3; i += 1) {
    await shield.attemptUnlock('face', { ok: false, error: 'Face did not match.' });
  }
  assert.equal(shield.ownerFallbackButton.dataset.prominent, 'true');

  await shield.attemptUnlock('ownerAuth', { ok: true });
  assert.equal(env.doc.documentElement.contains(shield.host), false);
  assert.equal(env.doc.documentElement.style.overflow, '');
  assert.equal(env.observerActive, false);
});

test('shield preserves prior overflow, heals style tampering, and resets prominence on remount', async () => {
  const { mountShield } = require('../../BrowserExtension/shield.js');
  const env = createMockDomEnv({ initialOverflow: 'auto' });
  const unlockCalls = [];
  const shield = mountShield(env.doc, {
    host: 'bank.example.com',
    onUnlock: async mode => {
      unlockCalls.push(mode);
      if (mode === 'face') return { ok: false, error: 'No face detected.' };
      return { ok: true };
    },
  });

  assert.equal(env.doc.documentElement.style.overflow, 'hidden');
  env.simulateStyleTampering(shield.host);
  assert.equal(shield.host.hidden, false);
  assert.notEqual(shield.host.style.display, 'none');

  const buttons = env.findShadowElements(shield.host, el => el.tagName === 'BUTTON');
  const faceBtn = buttons.find(b => b.textContent.includes('Scan Face to Unlock'));
  assert.ok(faceBtn);
  faceBtn.click();
  await Promise.resolve();
  await Promise.resolve();
  assert.deepEqual(unlockCalls, ['face']);

  for (let i = 0; i < 2; i += 1) {
    await shield.attemptUnlock('face');
  }
  assert.equal(shield.ownerFallbackButton.dataset.prominent, 'true');

  shield.unmount();
  assert.equal(env.doc.documentElement.contains(shield.host), false);
  assert.equal(env.doc.documentElement.style.overflow, 'auto');

  shield.remount();
  assert.equal(env.doc.documentElement.contains(shield.host), true);
  assert.equal(env.doc.documentElement.style.overflow, 'hidden');
  assert.notEqual(shield.ownerFallbackButton.dataset.prominent, 'true');
});

test('shield.js is a CSP-safe classic script with no import/export, innerHTML, or external URLs', () => {
  const source = fs.readFileSync(shieldPath, 'utf8');
  assert.doesNotMatch(source, /^\s*(import|export)\b/m);
  assert.doesNotMatch(source, /\binnerHTML\b/);
  const withoutAllowedLiterals = source
    .replaceAll("'http://www.w3.org/2000/svg'", '')
    .replaceAll("'https://'", '');
  assert.doesNotMatch(withoutAllowedLiterals, /https?:\/\//);
});

test('shield.js browser runtime mounts at document_start, handles status race with relock, and guards duplicate injection', async () => {
  const source = fs.readFileSync(shieldPath, 'utf8');
  const env = createMockDomEnv({ hostname: 'mail.google.com' });
  const listeners = [];
  const sentMessages = [];
  let resolveStatus;

  const sandbox = {
    location: { origin: 'https://mail.google.com', hostname: 'mail.google.com' },
    document: env.doc,
    MutationObserver: env.MockMutationObserver,
    chrome: {
      runtime: {
        sendMessage(msg) {
          sentMessages.push(msg);
          if (msg.type === 'siteLock:status') {
            return new Promise(resolve => {
              resolveStatus = resolve;
            });
          }
          return Promise.resolve({ ok: true });
        },
        onMessage: {
          addListener(fn) {
            listeners.push(fn);
          },
        },
      },
    },
    setTimeout,
    clearTimeout,
  };
  sandbox.globalThis = sandbox;

  vm.runInNewContext(source, sandbox);

  // Immediately mounted fail-closed at document_start before status returns
  assert.equal(env.doc.documentElement.children.length, 1);
  assert.equal(sentMessages.length, 1);
  assert.equal(sentMessages[0].type, 'siteLock:status');
  assert.equal(listeners.length, 1);

  // Suppose a relock arrives while initial status is in flight; stale unlocked status must not unmount
  listeners[0]({ type: 'siteLock:relock', origin: 'https://mail.google.com' });
  resolveStatus({ ok: true, enabled: true, locked: false });
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(env.doc.documentElement.children.length, 1);

  // siteLock:unlocked unmounts cleanly
  listeners[0]({ type: 'siteLock:unlocked', origin: 'https://mail.google.com' });
  assert.equal(env.doc.documentElement.children.length, 0);

  // Duplicate executeScript injection re-mounts existing shield without adding duplicate DOM host or listener
  vm.runInNewContext(source, sandbox);
  assert.equal(env.doc.documentElement.children.length, 1);
  assert.equal(listeners.length, 1);
});

test('shield.js mounts immediately once documentElement appears after pre-<html> document_start and cancels if unlocked early', async () => {
  const source = fs.readFileSync(shieldPath, 'utf8');
  const env = createMockDomEnv({ hostname: 'mail.google.com' });
  const deferredHtml = env.doc.documentElement;
  env.doc.documentElement = null;

  const listeners = [];
  let rootObserverCb = null;
  let rootObserverDisconnected = false;

  class DeferredObserver {
    constructor(cb) {
      if (!rootObserverCb) {
        rootObserverCb = cb;
        this._isRoot = true;
      } else {
        this._inner = new env.MockMutationObserver(cb);
      }
    }
    observe(target, options) {
      if (this._inner) this._inner.observe(target, options);
    }
    disconnect() {
      if (this._isRoot) rootObserverDisconnected = true;
      if (this._inner) this._inner.disconnect();
    }
    takeRecords() {
      return this._inner ? this._inner.takeRecords() : [];
    }
  }

  const sandbox = {
    location: { origin: 'https://mail.google.com', hostname: 'mail.google.com' },
    document: env.doc,
    MutationObserver: DeferredObserver,
    chrome: {
      runtime: {
        sendMessage() {
          return new Promise(() => {});
        },
        onMessage: {
          addListener(fn) {
            listeners.push(fn);
          },
        },
      },
    },
    setTimeout,
    clearTimeout,
  };
  sandbox.globalThis = sandbox;
  env.doc.defaultView = { MutationObserver: DeferredObserver };

  vm.runInNewContext(source, sandbox);
  assert.equal(listeners.length, 1);
  assert.equal(typeof rootObserverCb, 'function');
  assert.equal(rootObserverDisconnected, false);

  // Now <html> is parsed and appended
  env.doc.documentElement = deferredHtml;
  rootObserverCb([]);
  assert.equal(rootObserverDisconnected, true);
  assert.equal(deferredHtml.children.length, 1);

  // Also test early siteLock:unlocked before <html> arrives
  const env2 = createMockDomEnv({ hostname: 'mail.google.com' });
  const deferredHtml2 = env2.doc.documentElement;
  env2.doc.documentElement = null;
  const listeners2 = [];
  let rootObserverCb2 = null;
  let rootObserverDisconnected2 = false;
  class DeferredObserver2 {
    constructor(cb) {
      if (!rootObserverCb2) {
        rootObserverCb2 = cb;
        this._isRoot = true;
      } else {
        this._inner = new env2.MockMutationObserver(cb);
      }
    }
    observe(t, o) {
      if (this._inner) this._inner.observe(t, o);
    }
    disconnect() {
      if (this._isRoot) rootObserverDisconnected2 = true;
      if (this._inner) this._inner.disconnect();
    }
    takeRecords() {
      return [];
    }
  }
  env2.doc.defaultView = { MutationObserver: DeferredObserver2 };
  const sandbox2 = {
    location: { origin: 'https://mail.google.com', hostname: 'mail.google.com' },
    document: env2.doc,
    MutationObserver: DeferredObserver2,
    chrome: {
      runtime: {
        sendMessage() {
          return Promise.resolve({ ok: true, enabled: true, locked: false });
        },
        onMessage: {
          addListener(fn) {
            listeners2.push(fn);
          },
        },
      },
    },
    setTimeout,
    clearTimeout,
  };
  sandbox2.globalThis = sandbox2;
  vm.runInNewContext(source, sandbox2);
  await new Promise(resolve => setTimeout(resolve, 0));
  assert.equal(rootObserverDisconnected2, true);
  env2.doc.documentElement = deferredHtml2;
  rootObserverCb2([]);
  assert.equal(deferredHtml2.children.length, 0);
});

test('shield heals host reparenting into a hidden wrapper, calls takeRecords, and avoids redundant style writes', () => {
  const { mountShield } = require('../../BrowserExtension/shield.js');
  const env = createMockDomEnv();
  const shield = mountShield(env.doc, { host: 'mail.google.com' });

  const body = env.doc.createElement('body');
  const hiddenWrapper = env.doc.createElement('div');
  hiddenWrapper.style.display = 'none';
  body.append(hiddenWrapper);
  env.doc.documentElement.append(body);

  // Move host inside hiddenWrapper (contains() is still true, but parentNode !== documentElement)
  const beforeTakeRecords = env.takeRecordsCount;
  hiddenWrapper.appendChild(shield.host);
  assert.equal(shield.host.parentNode, env.doc.documentElement);
  assert.ok(env.takeRecordsCount > beforeTakeRecords);

  // No-op observer firing must not rewrite unchanged styles
  env.resetStyleWriteCount();
  env.triggerObserver();
  assert.equal(env.styleWriteCount, 0);
});

test('remount cancels in-flight attemptUnlock so buttons remain usable and stale unlock cannot unmount relocked shield', async () => {
  const { mountShield } = require('../../BrowserExtension/shield.js');
  const env = createMockDomEnv();
  let resolveFirst;
  let rejectSecond;
  let callCount = 0;

  const shield = mountShield(env.doc, {
    host: 'mail.google.com',
    onUnlock: () => {
      callCount += 1;
      if (callCount === 1) {
        return new Promise(resolve => {
          resolveFirst = resolve;
        });
      }
      if (callCount === 2) {
        return new Promise((_, reject) => {
          rejectSecond = reject;
        });
      }
      return Promise.resolve({ ok: false, error: 'Retry failed' });
    },
  });

  // Start first unlock (pending)
  const firstAttempt = shield.attemptUnlock('face');
  assert.equal(shield.faceButton.disabled, true);

  // Boss Key / siteLock:relock runs remount() mid-scan
  shield.remount();
  assert.equal(shield.faceButton.disabled, false);

  // Fresh click on remounted shield must work (not blocked by stale pending)
  const secondAttempt = shield.attemptUnlock('face');
  assert.equal(callCount, 2);

  // Stale first unlock resolves ok: true -> must NOT unmount the remounted shield
  resolveFirst({ ok: true });
  await firstAttempt;
  assert.equal(env.doc.documentElement.contains(shield.host), true);

  // Unmount (siteLock:unlocked), then remount, then stale second attempt rejects -> must NOT increment face failures
  shield.unmount();
  shield.remount();
  rejectSecond(new Error('Cancelled'));
  await secondAttempt;
  assert.equal(shield.ownerFallbackButton.dataset.prominent, undefined);

  // Needs 3 fresh misses after remount to promote ownerAuth
  await shield.attemptUnlock('face', { ok: false, error: 'Miss 1' });
  await shield.attemptUnlock('face', { ok: false, error: 'Miss 2' });
  assert.notEqual(shield.ownerFallbackButton.dataset.prominent, 'true');
  await shield.attemptUnlock('face', { ok: false, error: 'Miss 3' });
  assert.equal(shield.ownerFallbackButton.dataset.prominent, 'true');
});

function createImportantTrackingShieldFixture({ onUnlock, normalizeValue, trackCssText = false } = {}) {
  const { mountShield } = require('../../BrowserExtension/shield.js');
  const env = createMockDomEnv();
  const hostCalls = [];
  const origCreateElement = env.doc.createElement.bind(env.doc);
  let createdFirstDiv = false;

  env.doc.createElement = tag => {
    const el = origCreateElement(tag);
    if (!createdFirstDiv && String(tag).toLowerCase() === 'div') {
      createdFirstDiv = true;
      el._styleData = {};
      el.style = {
        setProperty(prop, value, priority) {
          hostCalls.push({ prop, value, priority });
          const storedValue = normalizeValue ? normalizeValue(prop, value) : value;
          el._styleData[prop] = { value: storedValue, priority };
        },
        getPropertyValue(prop) {
          return el._styleData[prop]?.value ?? '';
        },
        getPropertyPriority(prop) {
          return el._styleData[prop]?.priority ?? '';
        },
      };
      if (trackCssText) {
        Object.defineProperties(el.style, {
          length: {
            get() {
              return Object.keys(el._styleData).length;
            },
          },
          cssText: {
            get() {
              return Object.entries(el._styleData)
                .map(([prop, entry]) => `${prop}:${entry.value}${entry.priority ? `!${entry.priority}` : ''}`)
                .join(';');
            },
          },
        });
      }
    }
    return el;
  };

  const shield = mountShield(env.doc, {
    host: 'mail.google.com',
    onUnlock,
  });

  return {
    env,
    doc: env.doc,
    shield,
    host: shield.host,
    hostCalls,
    triggerObserver: env.triggerObserver,
  };
}

test('shield uses setProperty(..., "important") including all: initial on host.style, enforces on heal, and updates disabled button feedback', async () => {
  let resolveUnlock;
  const { shield, hostCalls, triggerObserver } = createImportantTrackingShieldFixture({
    onUnlock: () => new Promise(resolve => {
      resolveUnlock = resolve;
    }),
  });

  assert.ok(hostCalls.length > 0);
  assert.deepEqual(hostCalls[0], { prop: 'all', value: 'initial', priority: 'important' });

  for (const expectedProp of [
    'all',
    'position',
    'inset',
    'z-index',
    'display',
    'backdrop-filter',
    '-webkit-backdrop-filter',
    'pointer-events',
    'visibility',
    'opacity',
  ]) {
    const match = hostCalls.find(call => call.prop === expectedProp);
    assert.ok(match, `Expected setProperty call for ${expectedProp}`);
    assert.equal(match.priority, 'important');
  }

  // Tamper and trigger observer -> heal() must re-enforce all: initial and critical host styles with !important
  hostCalls.length = 0;
  shield.host.style.setProperty('display', 'none', '');
  triggerObserver();
  assert.deepEqual(hostCalls[1], { prop: 'all', value: 'initial', priority: 'important' });
  const healedDisplay = hostCalls.find((call, idx) => idx > 0 && call.prop === 'display');
  assert.deepEqual(healedDisplay, { prop: 'display', value: 'flex', priority: 'important' });

  // Disabled button feedback during pending unlock
  const unlockPromise = shield.attemptUnlock('face');
  assert.equal(shield.faceButton.disabled, true);
  assert.equal(shield.ownerFallbackButton.disabled, true);
  assert.equal(shield.faceButton.style.opacity, '0.5');
  assert.equal(shield.faceButton.style.cursor, 'not-allowed');
  assert.equal(shield.ownerFallbackButton.style.opacity, '0.5');
  assert.equal(shield.ownerFallbackButton.style.cursor, 'not-allowed');

  resolveUnlock({ ok: false, error: 'Try again.' });
  await unlockPromise;
  assert.equal(shield.faceButton.disabled, false);
  assert.equal(shield.faceButton.style.opacity, '1');
  assert.equal(shield.faceButton.style.cursor, 'pointer');
  assert.equal(shield.ownerFallbackButton.style.opacity, '1');
  assert.equal(shield.ownerFallbackButton.style.cursor, 'pointer');
});

test('shield.js heal skips style rewrites on benign documentElement mutations when host styles are intact', () => {
  const { doc, host, hostCalls, triggerObserver } = createImportantTrackingShieldFixture();
  const initialCallCount = hostCalls.length;
  assert.ok(initialCallCount > 0);

  // Trigger a benign documentElement childList mutation without modifying host or overflow.
  doc.documentElement.append(doc.createElement('script'));
  triggerObserver([{ type: 'childList', target: doc.documentElement }]);
  assert.equal(hostCalls.length, initialCallCount);

  // Now tamper host display -> heal MUST reapply all: initial !important first and restore display: flex !important.
  host.style.setProperty('display', 'none', '');
  const beforeTamperHeal = hostCalls.length;
  triggerObserver([{ type: 'attributes', target: host, attributeName: 'style' }]);
  assert.ok(hostCalls.length > beforeTamperHeal);
  assert.deepEqual(hostCalls[beforeTamperHeal], { prop: 'all', value: 'initial', priority: 'important' });
  assert.equal(host.style.getPropertyValue('display'), 'flex');
  assert.equal(host.style.getPropertyPriority('display'), 'important');
});

test('shield.js heal restyles when host receives an attribute mutation record even if tracked props match', () => {
  const { host, hostCalls, triggerObserver } = createImportantTrackingShieldFixture();
  const initialCallCount = hostCalls.length;

  // Attacker injects an unlisted style property (e.g. transform) directly on host
  host.style.setProperty('transform', 'scale(0)', 'important');
  const beforeHeal = hostCalls.length;
  assert.equal(beforeHeal, initialCallCount + 1);

  triggerObserver([{ type: 'attributes', target: host, attributeName: 'style' }]);
  assert.ok(hostCalls.length > beforeHeal);
  assert.deepEqual(hostCalls[beforeHeal], { prop: 'all', value: 'initial', priority: 'important' });
});

test('shield.js heal avoids false-positive restyles under CSSOM normalization and catches length/cssText drift', () => {
  const { doc, host, hostCalls, triggerObserver } = createImportantTrackingShieldFixture({
    trackCssText: true,
    normalizeValue(prop, value) {
      if (prop === 'all') return '';
      if (prop === 'color' && value === '#f3f4f6') return 'rgb(243, 244, 246)';
      if ((prop === 'inset' || prop === 'top') && value === '0') return '0px';
      return value;
    },
  });
  const initialCallCount = hostCalls.length;

  // Benign documentElement mutation must not restyle even though CSSOM normalized values differ from raw HOST_STYLES literals
  doc.documentElement.append(doc.createElement('div'));
  triggerObserver([{ type: 'childList', target: doc.documentElement }]);
  assert.equal(hostCalls.length, initialCallCount);

  // Adding an unlisted style without a host-targeted record still trips length/cssText drift detection
  host.style.setProperty('clip-path', 'inset(100%)', 'important');
  const beforeDriftHeal = hostCalls.length;
  triggerObserver([{ type: 'childList', target: doc.documentElement }]);
  assert.ok(hostCalls.length > beforeDriftHeal);
  assert.deepEqual(hostCalls[beforeDriftHeal], { prop: 'all', value: 'initial', priority: 'important' });
});
