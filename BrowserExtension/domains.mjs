const MULTI_LABEL_PUBLIC_SUFFIXES = new Set([
  'co.uk', 'org.uk', 'gov.uk', 'ac.uk',
  'com.vn', 'net.vn', 'org.vn', 'edu.vn', 'gov.vn',
  'com.au', 'net.au', 'org.au',
  'co.jp', 'ne.jp', 'or.jp',
  'com.sg', 'com.br', 'com.cn', 'com.tw', 'com.hk',
  'co.kr', 'co.in', 'co.nz', 'co.za',
  'com.mx', 'com.tr', 'co.id', 'com.my', 'com.ph', 'co.th',
]);

const SHARED_PLATFORM_SUFFIXES = new Set([
  'github.io',
  'pages.dev',
  'vercel.app',
  'netlify.app',
  'herokuapp.com',
  'appspot.com',
  'firebaseapp.com',
  'web.app',
  'azurewebsites.net',
  'cloudfront.net',
]);

const DNS_LABEL_RE = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;

export function siteOrigin(raw) {
  if (typeof raw !== 'string' || raw.includes('\\') || /[\u0000-\u001f\u007f]/.test(raw)) {
    return null;
  }
  try {
    const url = new URL(raw);
    if (url.protocol !== 'https:' || url.username || url.password || url.port) return null;
    const host = url.hostname.toLowerCase();
    if (!host || host.length > 253 || !host.includes('.')) return null;
    const labels = host.split('.');
    if (labels.some(label => !DNS_LABEL_RE.test(label))) return null;
    if (!/[a-z]/.test(labels[labels.length - 1])) return null;
    return url.origin;
  } catch {
    return null;
  }
}

/**
 * Returns the registrable domain (eTLD+1) for a valid HTTPS DNS host or URL.
 * Shared hosting suffixes treat each tenant subdomain (`<tenant>.<suffix>`)
 * as its own registrable domain so unrelated tenants never match.
 */
export function registrableDomain(host) {
  if (typeof host !== 'string') return null;
  const trimmed = host.trim();
  if (!trimmed) return null;
  const origin = siteOrigin(trimmed.includes('://') ? trimmed : `https://${trimmed}`);
  if (!origin) return null;
  const hostname = origin.slice('https://'.length);
  const labels = hostname.split('.');
  if (labels.length < 2) return null;
  const twoLabelSuffix = `${labels[labels.length - 2]}.${labels[labels.length - 1]}`;
  if (MULTI_LABEL_PUBLIC_SUFFIXES.has(twoLabelSuffix) || SHARED_PLATFORM_SUFFIXES.has(twoLabelSuffix)) {
    if (labels.length < 3) return null;
    return labels.slice(-3).join('.');
  }
  return twoLabelSuffix;
}

export function isSameRegistrableDomain(a, b) {
  const domainA = registrableDomain(a);
  const domainB = registrableDomain(b);
  return domainA !== null && domainB !== null && domainA === domainB;
}
