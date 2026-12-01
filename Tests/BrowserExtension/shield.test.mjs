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

  class MockElement {
    constructor(tagName) {
      this.tagName = String(tagName).toUpperCase();
      this.children = [];
      this.parentNode = null;
      this.style = {};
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

    append(...nodes) {
      for (const node of nodes) {
        if (!node) continue;
        if (typeof node === 'string') continue;
        if (node.parentNode && node.parentNode !== this) {
          node.parentNode.removeChild(node);
        }
        if (!this.children.includes(node)) {
          this.children.push(node);
        }
        node.parentNode = this;
      }
      if (observerActive && observerCallback && this === doc.documentElement) {
        observerCallback([{ type: 'childList', target: this }], observerInstance);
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
