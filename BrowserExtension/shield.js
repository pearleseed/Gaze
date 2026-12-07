(function (globalScope) {
  'use strict';

  var SVG_NS = 'http://www.w3.org/2000/svg';
  var HOST_ATTR = 'data-gaze-shield';
  var HOST_STYLES = {
    all: 'initial',
    position: 'fixed',
    inset: '0',
    top: '0',
    right: '0',
    bottom: '0',
    left: '0',
    width: '100vw',
    height: '100vh',
    margin: '0',
    padding: '24px',
    boxSizing: 'border-box',
    zIndex: '2147483647',
    display: 'flex',
    alignItems: 'center',
    justifyContent: 'center',
    backdropFilter: 'blur(28px)',
    webkitBackdropFilter: 'blur(28px)',
    background: 'rgba(18, 20, 26, 0.88)',
    color: '#f3f4f6',
    fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif',
    pointerEvents: 'auto',
    visibility: 'visible',
    opacity: '1',
  };

  function toCssProp(key) {
    var kebab = key.replace(/[A-Z]/g, function (ch) {
      return '-' + ch.toLowerCase();
    });
    if (
      kebab.indexOf('webkit-') === 0 ||
      kebab.indexOf('moz-') === 0 ||
      kebab.indexOf('ms-') === 0 ||
      kebab.indexOf('o-') === 0
    ) {
      return '-' + kebab;
    }
    return kebab;
  }

  var HOST_STYLE_ENTRIES = Object.keys(HOST_STYLES).map(function (key) {
    return [key, toCssProp(key), HOST_STYLES[key]];
  });

  function applyStyles(el, styles, important) {
    if (!el || !el.style || !styles) return;
    var useImportantSetProperty = Boolean(important) && typeof el.style.setProperty === 'function';
    var keys = Object.keys(styles);
    for (var i = 0; i < keys.length; i += 1) {
      var key = keys[i];
      var value = styles[key];
      if (useImportantSetProperty) {
        el.style.setProperty(toCssProp(key), value, 'important');
      } else if (el.style[key] !== value) {
        el.style[key] = value;
      }
    }
  }

  function applyHostStyles(el) {
    if (!el || !el.style) return;
    var useImportantSetProperty = typeof el.style.setProperty === 'function';
    for (var i = 0; i < HOST_STYLE_ENTRIES.length; i += 1) {
      var entry = HOST_STYLE_ENTRIES[i];
      if (useImportantSetProperty) {
        el.style.setProperty(entry[1], entry[2], 'important');
      } else if (el.style[entry[0]] !== entry[2]) {
        el.style[entry[0]] = entry[2];
      }
    }
  }

  function createEl(doc, tag) {
    return doc.createElement(tag);
  }

  function createSvgEl(doc, tag) {
    if (typeof doc.createElementNS === 'function') {
      return doc.createElementNS(SVG_NS, tag);
    }
    return doc.createElement(tag);
  }

  function buildEmblem(doc) {
    var svg = createSvgEl(doc, 'svg');
    svg.setAttribute('width', '48');
    svg.setAttribute('height', '48');
    svg.setAttribute('viewBox', '0 0 48 48');
    svg.setAttribute('fill', 'none');
    svg.setAttribute('aria-hidden', 'true');

    var outer = createSvgEl(doc, 'rect');
    outer.setAttribute('x', '4');
    outer.setAttribute('y', '4');
    outer.setAttribute('width', '40');
    outer.setAttribute('height', '40');
    outer.setAttribute('rx', '12');
    outer.setAttribute('fill', 'rgba(10, 132, 255, 0.16)');
    outer.setAttribute('stroke', 'rgba(96, 165, 250, 0.5)');
    outer.setAttribute('stroke-width', '1.5');

    var eye = createSvgEl(doc, 'path');
    eye.setAttribute('d', 'M12 24C14.8 18.6 19.1 16 24 16C28.9 16 33.2 18.6 36 24C33.2 29.4 28.9 32 24 32C19.1 32 14.8 29.4 12 24Z');
    eye.setAttribute('stroke', '#f3f4f6');
    eye.setAttribute('stroke-width', '2.2');
    eye.setAttribute('stroke-linejoin', 'round');

    var iris = createSvgEl(doc, 'circle');
    iris.setAttribute('cx', '24');
    iris.setAttribute('cy', '24');
    iris.setAttribute('r', '4.2');
    iris.setAttribute('fill', '#0a84ff');

    svg.append(outer, eye, iris);
    return svg;
  }

  function mountShield(doc, options) {
    if (!doc || !doc.documentElement) {
      throw new Error('Cannot mount Gaze Privacy Shield without documentElement.');
    }
    var opts = options || {};
    var hostname = typeof opts.host === 'string' && opts.host
      ? opts.host
      : (doc.location && doc.location.hostname) || '';
    var ObserverCtor = opts.MutationObserver
      || (doc.defaultView && doc.defaultView.MutationObserver)
      || globalScope.MutationObserver;

    var host = createEl(doc, 'div');
    host.setAttribute(HOST_ATTR, 'true');
    host.setAttribute('role', 'dialog');
    host.setAttribute('aria-modal', 'true');
    host.setAttribute('aria-label', 'Locked by Gaze');
    applyHostStyles(host);

    var shadow = host.attachShadow({ mode: 'closed' });

    var card = createEl(doc, 'div');
    applyStyles(card, {
      width: '100%',
      maxWidth: '360px',
      borderRadius: '18px',
      padding: '28px 24px',
      background: 'rgba(28, 31, 40, 0.94)',
      border: '1px solid rgba(255, 255, 255, 0.14)',
      boxShadow: '0 24px 64px rgba(0, 0, 0, 0.48)',
      display: 'grid',
      gap: '14px',
      justifyItems: 'center',
      textAlign: 'center',
      boxSizing: 'border-box',
    });

    var emblem = buildEmblem(doc);

    var hostBadge = createEl(doc, 'div');
    hostBadge.textContent = hostname || 'Protected website';
    applyStyles(hostBadge, {
      display: 'inline-flex',
      alignItems: 'center',
      padding: '4px 10px',
      borderRadius: '999px',
      background: 'rgba(255, 255, 255, 0.08)',
      border: '1px solid rgba(255, 255, 255, 0.12)',
      color: '#d1d5db',
      fontSize: '12px',
      fontWeight: '600',
      maxWidth: '100%',
      overflowWrap: 'anywhere',
    });

    var title = createEl(doc, 'h1');
    title.textContent = 'Locked by Gaze';
    applyStyles(title, {
      margin: '0',
      fontSize: '20px',
      fontWeight: '700',
      letterSpacing: '-0.02em',
      color: '#ffffff',
    });

    var subtitle = createEl(doc, 'p');
    subtitle.textContent = 'Verify your face or Mac owner authentication to continue.';
    applyStyles(subtitle, {
      margin: '0',
      fontSize: '13px',
      lineHeight: '1.45',
      color: '#9ca3af',
    });

    var actions = createEl(doc, 'div');
    applyStyles(actions, {
      display: 'grid',
      gap: '9px',
      width: '100%',
      marginTop: '4px',
    });

    var faceButton = createEl(doc, 'button');
    faceButton.type = 'button';
    faceButton.textContent = 'Scan Face to Unlock';
    applyStyles(faceButton, {
      width: '100%',
      padding: '10px 14px',
      borderRadius: '10px',
      border: '1px solid transparent',
      background: '#0a84ff',
      color: '#ffffff',
      fontFamily: 'inherit',
      fontSize: '13.5px',
      fontWeight: '600',
      cursor: 'pointer',
    });

    var ownerFallbackButton = createEl(doc, 'button');
    ownerFallbackButton.type = 'button';
    ownerFallbackButton.textContent = 'Use Mac Password / Touch ID';

    function styleOwnerButton(prominent) {
      if (prominent) {
        ownerFallbackButton.dataset.prominent = 'true';
        applyStyles(ownerFallbackButton, {
          width: '100%',
          padding: '10px 14px',
          borderRadius: '10px',
          border: '1px solid rgba(251, 191, 36, 0.75)',
          background: 'rgba(245, 158, 11, 0.22)',
          color: '#fef3c7',
          fontFamily: 'inherit',
          fontSize: '13px',
          fontWeight: '700',
          cursor: 'pointer',
        });
      } else {
        if (ownerFallbackButton.dataset) {
          delete ownerFallbackButton.dataset.prominent;
        }
        applyStyles(ownerFallbackButton, {
          width: '100%',
          padding: '9px 14px',
          borderRadius: '10px',
          border: '1px solid rgba(255, 255, 255, 0.16)',
          background: 'rgba(255, 255, 255, 0.08)',
          color: '#e5e7eb',
          fontFamily: 'inherit',
          fontSize: '13px',
          fontWeight: '600',
          cursor: 'pointer',
        });
      }
    }

    styleOwnerButton(false);

    var statusEl = createEl(doc, 'p');
    statusEl.setAttribute('role', 'status');
    statusEl.setAttribute('aria-live', 'polite');
    statusEl.textContent = '';
    applyStyles(statusEl, {
      margin: '2px 0 0',
      minHeight: '18px',
      fontSize: '12px',
      lineHeight: '1.4',
      color: '#fca5a5',
    });

    actions.append(faceButton, ownerFallbackButton);
    card.append(emblem, hostBadge, title, subtitle, actions, statusEl);
    shadow.append(card);

    var locked = true;
    var healing = false;
    var pending = false;
    var mountEpoch = 0;
    var consecutiveFaceFailures = 0;
    var priorOverflow = (doc.documentElement.style && doc.documentElement.style.overflow) || '';
    var observer = null;
    var expectedValues = null;
    var expectedStyleLength = null;
    var expectedCssText = null;

    function captureHostStyleBaseline(el) {
      if (!el || !el.style) return;
      if (typeof el.style.getPropertyValue === 'function') {
        expectedValues = new Array(HOST_STYLE_ENTRIES.length);
        for (var i = 0; i < HOST_STYLE_ENTRIES.length; i += 1) {
          expectedValues[i] = el.style.getPropertyValue(HOST_STYLE_ENTRIES[i][1]);
        }
      } else {
        expectedValues = null;
      }
      expectedStyleLength = typeof el.style.length === 'number' ? el.style.length : null;
      expectedCssText = typeof el.style.cssText === 'string' ? el.style.cssText : null;
    }

    function hostStylesNeedHeal(el) {
      if (!el || !el.style) return false;
      if (
        expectedStyleLength !== null &&
        typeof el.style.length === 'number' &&
        el.style.length !== expectedStyleLength
      ) {
        return true;
      }
      if (
        expectedCssText !== null &&
        typeof el.style.cssText === 'string' &&
        el.style.cssText !== expectedCssText
      ) {
        return true;
      }
      if (typeof el.style.getPropertyValue === 'function' && typeof el.style.getPropertyPriority === 'function') {
        for (var i = 0; i < HOST_STYLE_ENTRIES.length; i += 1) {
          var entry = HOST_STYLE_ENTRIES[i];
          var cssProp = entry[1];
          if (cssProp === 'all') continue;
          var expected = expectedValues ? expectedValues[i] : entry[2];
          if (
            el.style.getPropertyValue(cssProp) !== expected ||
            el.style.getPropertyPriority(cssProp) !== 'important'
          ) {
            return true;
          }
        }
        return false;
      }
      for (var j = 0; j < HOST_STYLE_ENTRIES.length; j += 1) {
        var fallbackEntry = HOST_STYLE_ENTRIES[j];
        if (fallbackEntry[0] === 'all') continue;
        if (el.style[fallbackEntry[0]] !== fallbackEntry[2]) {
          return true;
        }
      }
      return false;
    }

    function heal(records) {
      if (!locked || healing) return;
      healing = true;
      try {
        var needsRestyle = false;
        if (Array.isArray(records)) {
          for (var i = 0; i < records.length; i += 1) {
            if (records[i] && records[i].target === host) {
              needsRestyle = true;
              break;
            }
          }
        }
        if (host.parentNode !== doc.documentElement) {
          doc.documentElement.append(host);
          needsRestyle = true;
        }
        if (doc.documentElement.style && doc.documentElement.style.overflow !== 'hidden') {
          doc.documentElement.style.overflow = 'hidden';
        }
        if (host.hidden) {
          host.hidden = false;
          needsRestyle = true;
        }
        if (needsRestyle || hostStylesNeedHeal(host)) {
          applyHostStyles(host);
          captureHostStyleBaseline(host);
        }
        if (observer && typeof observer.takeRecords === 'function') {
          observer.takeRecords();
        }
      } finally {
        healing = false;
      }
    }

    if (typeof ObserverCtor === 'function') {
      observer = new ObserverCtor(function (records) {
        heal(records);
      });
    }

    function attachAndObserve() {
      if (doc.documentElement.style && doc.documentElement.style.overflow !== 'hidden') {
        doc.documentElement.style.overflow = 'hidden';
      }
      if (host.hidden) {
        host.hidden = false;
      }
      applyHostStyles(host);
      captureHostStyleBaseline(host);
      if (host.parentNode !== doc.documentElement) {
        doc.documentElement.append(host);
      }
      if (observer) {
        observer.observe(doc.documentElement, {
          childList: true,
          attributes: true,
          attributeFilter: ['style', 'hidden'],
        });
        observer.observe(host, {
          attributes: true,
          attributeFilter: ['style', 'hidden'],
        });
        if (typeof observer.takeRecords === 'function') {
          observer.takeRecords();
        }
      }
    }

    function setButtonsDisabled(disabled) {
      var isDisabled = Boolean(disabled);
      faceButton.disabled = isDisabled;
      ownerFallbackButton.disabled = isDisabled;
      var feedback = {
        opacity: isDisabled ? '0.5' : '1',
        cursor: isDisabled ? 'not-allowed' : 'pointer',
      };
      applyStyles(faceButton, feedback);
      applyStyles(ownerFallbackButton, feedback);
    }

    function unmount() {
      mountEpoch += 1;
      pending = false;
      if (!locked && host.parentNode !== doc.documentElement) return;
      locked = false;
      if (observer) {
        observer.disconnect();
      }
      if (typeof host.remove === 'function') {
        host.remove();
      } else if (host.parentNode && typeof host.parentNode.removeChild === 'function') {
        host.parentNode.removeChild(host);
      }
      if (doc.documentElement.style) {
        doc.documentElement.style.overflow = priorOverflow;
      }
    }

    function remount() {
      mountEpoch += 1;
      pending = false;
      if (!locked) {
        priorOverflow = (doc.documentElement.style && doc.documentElement.style.overflow) || '';
        locked = true;
      }
      consecutiveFaceFailures = 0;
      styleOwnerButton(false);
      statusEl.textContent = '';
      setButtonsDisabled(false);
      attachAndObserve();
    }

    async function attemptUnlock(mode, resultOverride) {
      var unlockMode = mode === 'ownerAuth' ? 'ownerAuth' : 'face';
      if (pending && resultOverride === undefined) return null;

      var attemptEpoch = mountEpoch;
      pending = true;
      setButtonsDisabled(true);
      statusEl.style.color = '#d1d5db';
      statusEl.textContent = unlockMode === 'face'
        ? 'Look at your camera to unlock…'
        : 'Confirm with Touch ID or your Mac password…';

      var result;
      try {
        if (resultOverride !== undefined) {
          result = resultOverride;
        } else if (typeof opts.onUnlock === 'function') {
          result = await opts.onUnlock(unlockMode);
        } else {
          result = { ok: false, error: 'Unlock is unavailable.' };
        }
      } catch (error) {
        result = { ok: false, error: (error && error.message) || 'Could not unlock website.' };
      } finally {
        if (attemptEpoch === mountEpoch) {
          pending = false;
        }
      }

      if (attemptEpoch !== mountEpoch) {
        return null;
      }

      if (result && result.ok) {
        consecutiveFaceFailures = 0;
        styleOwnerButton(false);
        statusEl.textContent = '';
        setButtonsDisabled(false);
        unmount();
        return result;
      }

      if (unlockMode === 'face') {
        consecutiveFaceFailures += 1;
        if (consecutiveFaceFailures >= 3) {
          styleOwnerButton(true);
        }
      }

      statusEl.style.color = '#fca5a5';
      statusEl.textContent = (result && result.error)
        || (unlockMode === 'face'
          ? 'Face verification did not succeed.'
          : 'Mac password or Touch ID verification failed.');
      setButtonsDisabled(false);
      return result;
    }

    faceButton.addEventListener('click', function () {
      void attemptUnlock('face');
    });

    ownerFallbackButton.addEventListener('click', function () {
      void attemptUnlock('ownerAuth');
    });

    attachAndObserve();

    return {
      host: host,
      faceButton: faceButton,
      ownerFallbackButton: ownerFallbackButton,
      attemptUnlock: attemptUnlock,
      unmount: unmount,
      remount: remount,
    };
  }

  function bootstrapBrowserShield() {
    var chromeApi = globalScope.chrome;
    var doc = globalScope.document;
    var loc = globalScope.location;
    if (!chromeApi || !chromeApi.runtime || typeof chromeApi.runtime.sendMessage !== 'function' || !doc) {
      return;
    }

    var pageOrigin = loc && typeof loc.origin === 'string' ? loc.origin : '';
    if (pageOrigin.indexOf('https://') !== 0) {
      return;
    }

    if (globalScope.__gazeShieldController) {
      var existing = globalScope.__gazeShieldController;
      existing.stateEpoch += 1;
      existing.wantMounted = true;
      if (existing.shield) {
        existing.shield.remount();
      } else {
        existing.mountWhenReady();
      }
      return;
    }

    var state = {
      stateEpoch: 0,
      wantMounted: true,
      shield: null,
      rootObserver: null,
      mountWhenReady: null,
    };

    function sendUnlock(mode) {
      return chromeApi.runtime.sendMessage({
        type: 'siteLock:unlock',
        origin: pageOrigin,
        mode: mode,
      }).then(function (response) {
        return response || { ok: false, error: 'No response from Gaze.' };
      }).catch(function (error) {
        return { ok: false, error: (error && error.message) || 'Could not reach Gaze.' };
      });
    }

    function stopRootObserver() {
      if (state.rootObserver) {
        state.rootObserver.disconnect();
        state.rootObserver = null;
      }
    }

    function mountNowIfReady() {
      if (!state.wantMounted || state.shield || !doc.documentElement) return;
      stopRootObserver();
      state.shield = mountShield(doc, {
        host: (loc && loc.hostname) || '',
        onUnlock: sendUnlock,
      });
    }

    state.mountWhenReady = mountNowIfReady;
    globalScope.__gazeShieldController = state;

    if (chromeApi.runtime.onMessage && typeof chromeApi.runtime.onMessage.addListener === 'function') {
      chromeApi.runtime.onMessage.addListener(function (message) {
        if (!message || typeof message !== 'object') return;
        if (message.origin && message.origin !== pageOrigin) return;

        if (message.type === 'siteLock:relock') {
          state.stateEpoch += 1;
          state.wantMounted = true;
          if (state.shield) {
            state.shield.remount();
          } else {
            mountNowIfReady();
          }
        } else if (message.type === 'siteLock:unlocked') {
          state.stateEpoch += 1;
          state.wantMounted = false;
          stopRootObserver();
          if (state.shield) {
            state.shield.unmount();
          }
        }
      });
    }

    if (doc.documentElement) {
      mountNowIfReady();
    } else {
      var RootObserverCtor = (doc.defaultView && doc.defaultView.MutationObserver) || globalScope.MutationObserver;
      if (typeof RootObserverCtor === 'function') {
        state.rootObserver = new RootObserverCtor(function () {
          mountNowIfReady();
        });
        state.rootObserver.observe(doc, { childList: true });
      }
    }

    var initialEpoch = state.stateEpoch;
    try {
      var statusPromise = chromeApi.runtime.sendMessage({
        type: 'siteLock:status',
        origin: pageOrigin,
      });
      Promise.resolve(statusPromise)
        .then(function (status) {
          if (state.stateEpoch !== initialEpoch) return;
          if (status && status.ok && (status.locked === false || status.enabled === false)) {
            state.wantMounted = false;
            stopRootObserver();
            if (state.shield) {
              state.shield.unmount();
            }
          }
        })
        .catch(function () {
          // Fail-closed: keep shield mounted if status lookup fails.
        });
    } catch (_error) {
      // Fail-closed: keep shield mounted if sendMessage throws synchronously.
    }
  }

  bootstrapBrowserShield();

  if (typeof module !== 'undefined' && module.exports) {
    module.exports = { mountShield: mountShield };
  }
})(globalThis);
