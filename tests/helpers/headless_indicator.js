/*
 * Headless loader for the full indicator runtime.
 *
 * Loads the exact browser scripts (in the same order as indicator/index.html)
 * into a vm sandbox with a minimal DOM/storage shim so tests can drive the real
 * strategy engine and backtest engine end-to-end on synthetic candles — no
 * re-implementation, no function extraction.
 */
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const ROOT = path.resolve(__dirname, '..', '..');
const SCRIPTS = [
  'deriv-ws.js',
  'grid-scalper-ma-opposite.js',
  'indicator/adaptive-schema.js',
  'indicator/adaptive-engine.js',
  'indicator/adaptive-intelligence.js',
  'indicator/TradeOutcomeService.js',
  'indicator/OppositeTradeTracker.js',
  'indicator/PostSLRecoveryAnalyzer.js',
  'indicator/indicator.js'
];

function makeElement() {
  const e = {
    style: {}, dataset: {}, children: [], options: [], value: '', textContent: '', innerHTML: '',
    checked: false, disabled: false, hidden: false,
    classList: { add() {}, remove() {}, toggle() {}, contains() { return false; } },
    addEventListener() {}, removeEventListener() {}, dispatchEvent() { return true; },
    appendChild(c) { return c; }, removeChild() {}, insertBefore() {}, replaceChildren() {}, append() {}, prepend() {},
    setAttribute() {}, getAttribute() { return null; }, removeAttribute() {}, hasAttribute() { return false; },
    querySelector() { return makeElement(); }, querySelectorAll() { return []; },
    getContext() {
      /* every method returns a chainable stub so gradient/measureText results are usable */
      const ctx = new Proxy({}, { get: (t, k) => (k in t ? t[k] : () => ctx), set: (t, k, v) => { t[k] = v; return true; } });
      return ctx;
    },
    getBoundingClientRect() { return { width: 0, height: 0, top: 0, left: 0 }; },
    focus() {}, blur() {}, click() {}, closest() { return null; }, contains() { return false; },
    scrollIntoView() {}, remove() {}, cloneNode() { return makeElement(); }, select() {}
  };
  return e;
}

function makeStorage() {
  const m = new Map();
  return {
    getItem: k => (m.has(k) ? m.get(k) : null),
    setItem: (k, v) => { m.set(k, String(v)); },
    removeItem: k => { m.delete(k); },
    clear: () => m.clear(),
    key: i => [...m.keys()][i] ?? null,
    get length() { return m.size; }
  };
}

function loadIndicator(options = {}) {
  const document = {
    getElementById: () => makeElement(), querySelector: () => makeElement(), querySelectorAll: () => [],
    createElement: () => makeElement(), createTextNode: () => makeElement(), createDocumentFragment: () => makeElement(),
    body: makeElement(), head: makeElement(), documentElement: makeElement(),
    addEventListener() {}, removeEventListener() {},
    hidden: false, visibilityState: 'visible', readyState: 'complete', title: ''
  };
  const noop = () => {};
  const sandbox = {
    console: options.console || { log: noop, info: noop, warn: noop, error: noop, debug: noop, table: noop, group: noop, groupEnd: noop },
    document,
    localStorage: makeStorage(),
    sessionStorage: makeStorage(),
    setTimeout, clearTimeout, setInterval: () => 0, clearInterval: noop,
    requestAnimationFrame: () => 0, cancelAnimationFrame: noop, queueMicrotask,
    navigator: { userAgent: 'node', onLine: true, serviceWorker: { register: () => Promise.resolve() }, clipboard: {} },
    location: { href: 'http://localhost/indicator/', origin: 'http://localhost', pathname: '/indicator/', search: '', hostname: 'localhost', protocol: 'http:', reload: noop },
    fetch: options.fetch || (async () => ({ ok: false, status: 0, json: async () => ({}), text: async () => '' })),
    WebSocket: function () { this.send = noop; this.close = noop; },
    Audio: function () {}, Image: function () {},
    URL, Blob: function () {}, performance, Date, Math, JSON, Intl, TextEncoder, TextDecoder,
    crypto: require('node:crypto').webcrypto, structuredClone,
    matchMedia: () => ({ matches: false, addEventListener: noop, addListener: noop }),
    alert: noop, confirm: () => true, prompt: () => null,
    getComputedStyle: () => ({ getPropertyValue: () => '' }),
    screen: { width: 1920, height: 1080 }, innerWidth: 1920, innerHeight: 1080, devicePixelRatio: 1,
    history: { pushState: noop, replaceState: noop },
    CustomEvent: function () {}, Event: function () {},
    MutationObserver: function () { this.observe = noop; this.disconnect = noop; },
    ResizeObserver: function () { this.observe = noop; this.disconnect = noop; },
    IntersectionObserver: function () { this.observe = noop; this.disconnect = noop; },
    Promise, Map, Set, WeakMap, WeakSet, Symbol, Array, Object, Number, String, Boolean, Error, RegExp,
    parseInt, parseFloat, isNaN, isFinite, encodeURIComponent, decodeURIComponent,
    btoa: s => Buffer.from(s, 'binary').toString('base64'),
    atob: s => Buffer.from(s, 'base64').toString('binary'),
    jspdf: { jsPDF: function () {} }
  };
  sandbox.window = sandbox; sandbox.self = sandbox; sandbox.globalThis = sandbox; sandbox.top = sandbox; sandbox.parent = sandbox;
  sandbox.addEventListener = noop; sandbox.removeEventListener = noop; sandbox.dispatchEvent = () => true;
  vm.createContext(sandbox);
  for (const rel of SCRIPTS) {
    vm.runInContext(fs.readFileSync(path.join(ROOT, rel), 'utf8'), sandbox, { filename: rel });
  }
  return sandbox;
}

/**
 * Deterministic synthetic OHLC series (seeded LCG random walk with a slow
 * sinusoidal drift so trend/range strategies all get opportunities).
 */
function syntheticCandles(n, { seed = 42, start = 1700000000, gran = 60, price = 10000 } = {}) {
  let x = seed;
  const rnd = () => { x = (x * 1103515245 + 12345) & 0x7fffffff; return x / 0x7fffffff; };
  const out = [];
  let p = price;
  for (let i = 0; i < n; i++) {
    const o = p;
    let h = o, l = o, c = o;
    for (let k = 0; k < 8; k++) {
      c += (rnd() - 0.5) * price * 0.0008 + Math.sin(i / 37) * price * 0.00004;
      h = Math.max(h, c); l = Math.min(l, c);
    }
    out.push({ open: +o.toFixed(2), high: +h.toFixed(2), low: +l.toFixed(2), close: +c.toFixed(2), epoch: start + i * gran });
    p = c;
  }
  return out;
}

module.exports = { loadIndicator, syntheticCandles, SCRIPTS };
