/// The JavaScript every plugin starts with: what a browser would offer that
/// JavaScriptCore does not. Everything asynchronous goes through `__pending`;
/// the app answers with `__settle`.
let prelude = #"""
(function (global) {
  "use strict";
  const native = global.__native;
  delete global.__native;
  const pending = new Map();
  let next = 1;
  const ask = (start) => new Promise((resolve, reject) => {
    const id = next++;
    pending.set(id, { resolve, reject });
    start(id);
  });
  global.__settle = (id, ok, text) => {
    const p = pending.get(id);
    if (!p) return;
    pending.delete(id);
    if (ok) return p.resolve(JSON.parse(text));
    const answer = JSON.parse(text);
    const e = new Error(answer.message);
    e.code = answer.code;
    p.reject(e);
  };

  const timers = new Set();
  global.setTimeout = (f, ms = 0, ...args) => {
    const id = next++;
    timers.add(id);
    pending.set(id, { resolve: () => { if (timers.delete(id)) f(...args); }, reject() {} });
    native.timer(id, Math.max(0, Number(ms) || 0));
    return id;
  };
  global.clearTimeout = (id) => { timers.delete(id); pending.delete(id); };

  global.URLSearchParams = class URLSearchParams {
    constructor(init) {
      this.items = [];
      if (typeof init === "string") {
        for (const part of init.replace(/^\?/, "").split("&").filter(Boolean)) {
          const at = part.indexOf("=");
          const read = (s) => decodeURIComponent(s.replace(/\+/g, " "));
          this.items.push(at < 0 ? [read(part), ""] : [read(part.slice(0, at)), read(part.slice(at + 1))]);
        }
      } else if (init) {
        for (const [k, v] of init[Symbol.iterator] ? init : Object.entries(init)) this.append(k, v);
      }
    }
    append(k, v) { this.items.push([String(k), String(v)]); }
    delete(k) { this.items = this.items.filter((i) => i[0] !== k); }
    get(k) { const i = this.items.find((i) => i[0] === k); return i ? i[1] : null; }
    getAll(k) { return this.items.filter((i) => i[0] === k).map((i) => i[1]); }
    has(k) { return this.items.some((i) => i[0] === k); }
    set(k, v) {
      const i = this.items.findIndex((i) => i[0] === k);
      if (i < 0) return this.append(k, v);
      this.items = this.items.filter((item, n) => n === i || item[0] !== k);
      this.items.find((item) => item[0] === k)[1] = String(v);
    }
    [Symbol.iterator]() { return this.items[Symbol.iterator](); }
    toString() { return this.items.map(([k, v]) => encodeURIComponent(k) + "=" + encodeURIComponent(v)).join("&"); }
  };

  global.TextEncoder = class TextEncoder {
    encode(text) {
      const bytes = unescape(encodeURIComponent(String(text)));
      return Uint8Array.from(bytes, (c) => c.charCodeAt(0));
    }
  };

  global.fetch = async (url, options = {}) => {
    const headers = {};
    for (const [k, v] of Object.entries(options.headers || {})) headers[k] = String(v);
    const request = { url: String(url), method: options.method || "GET", headers };
    if (options.body !== undefined && options.body !== null) request.body = String(options.body);
    const r = await ask((id) => native.fetch(id, JSON.stringify(request)));
    return {
      ok: r.status >= 200 && r.status < 300,
      status: r.status,
      url: r.url,
      headers: { get: (name) => { const v = r.headers[String(name).toLowerCase()]; return v === undefined ? null : v; } },
      text: async () => r.body,
      json: async () => JSON.parse(r.body),
    };
  };

  const log = (level) => (...args) => native.log(level, args.map((a) => typeof a === "string" ? a : JSON.stringify(a)).join(" "));
  global.console = { log: log("info"), info: log("info"), debug: log("debug"), warn: log("warning"), error: log("error") };

  global.host = Object.freeze({
    setting: (key) => native.setting(String(key)),
    language: () => native.language(),
    // Plugins shipped without translations get their own text back.
    t: (text) => text,
    crypto: Object.freeze({
      md5: (text) => native.md5(String(text)),
      randomHex: (bytes) => native.randomHex(bytes),
    }),
    storage: Object.freeze({
      get: (key) => { const text = native.load(String(key)); return text == null ? null : JSON.parse(text); },
      set: (key, value) => native.save(String(key), JSON.stringify(value)),
      remove: (key) => native.forget(String(key)),
    }),
  });

  global.__invoke = (id, name, text) => {
    const fail = (e) => native.finish(id, false, JSON.stringify({
      message: String((e && e.message) || e), code: e && e.code ? String(e.code) : undefined,
    }));
    try {
      Promise.resolve(global.__exports[name](JSON.parse(text)))
        .then((v) => native.finish(id, true, JSON.stringify(v === undefined ? null : v)))
        .catch(fail);
    } catch (e) { fail(e); }
  };
})(globalThis);
"""#
