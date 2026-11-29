import { fillLogin, siteOrigin } from './fill.mjs';

const host = 'com.pearleseed.gaze';
const status = document.querySelector('#status');
const site = document.querySelector('#site');
const select = document.querySelector('#account');
const fill = document.querySelector('#fill');

async function activeTab() {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  return tab;
}

function native(request) {
  return new Promise((resolve, reject) => {
    const port = chrome.runtime.connectNative(host);
    port.onMessage.addListener(response => {
      port.disconnect();
      if (response.error) reject(new Error(response.error));
      else resolve(response);
    });
    port.onDisconnect.addListener(() => reject(new Error('Gaze is unavailable. Check Browser Connection in Gaze Settings.')));
    port.postMessage(request);
  });
}

async function configure() {
  const tab = await activeTab();
  const origin = siteOrigin(tab?.url);
  if (!origin || !Number.isInteger(tab?.id)) throw new Error('Open an HTTPS login page.');
  site.textContent = new URL(origin).hostname;
  const [target] = await chrome.scripting.executeScript({
    target: { tabId: tab.id, frameIds: [0] }, func: fillLogin, args: [origin]
  });
  if (!target?.result || !target.documentId) throw new Error('Open a page with a single, empty password field.');
  const { accounts } = await native({ command: 'list', origin });
  if (!Array.isArray(accounts) || accounts.length === 0) throw new Error('Add a password for this website in Gaze Settings.');
  for (const account of accounts) select.add(new Option(account.username, account.id));
  document.querySelector('#accounts').hidden = false;
  fill.disabled = false;
  status.textContent = 'Choose an account to continue.';
  fill.addEventListener('click', async () => {
    fill.disabled = true;
    select.disabled = true;
    try {
      status.textContent = 'Look at your camera and follow the Gaze prompt.';
      const response = await native({ command: 'fill', origin, accountID: select.value });
      const latest = await activeTab();
      if (latest?.id !== tab.id || siteOrigin(latest.url) !== origin || response.origin !== origin) {
        throw new Error('The tab changed. Open Gaze again on the login page.');
      }
      const [result] = await chrome.scripting.executeScript({
        target: { tabId: tab.id, documentIds: [target.documentId] }, func: fillLogin, args: [origin, response]
      });
      if (!result?.result) throw new Error('The login form changed. Review it and try again.');
      status.textContent = 'Filled. Review the form before signing in.';
    } catch (error) { status.textContent = error.message; }
    finally { fill.disabled = false; select.disabled = false; }
  });
}

configure().catch(error => { status.textContent = error.message; });
