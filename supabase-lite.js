/* ГСД — встроенный модуль связи с Supabase (без внешних библиотек).
   Повторяет нужную часть supabase-js: таблицы (REST), функции (RPC), вход (Auth).
   Обновления «в реальном времени» заменены частой проверкой новых данных. */

const sleep = ms => new Promise(r => setTimeout(r, ms));

class Query {
  constructor(c, table) {
    this.c = c; this.t = table; this.method = 'GET'; this.params = []; this.body = undefined;
    this.prefer = []; this.wantRows = true;
  }
  select(cols) {
    if (this.method === 'GET') { this.params.push(['select', cols || '*']); }
    else { this.prefer.push('return=representation'); this.params.push(['select', cols || '*']); this.wantRows = true; }
    return this;
  }
  insert(rows) { this.method = 'POST'; this.body = rows; this.wantRows = false; this.prefer.push('return=minimal'); return this; }
  upsert(rows, o) {
    this.method = 'POST'; this.body = rows; this.wantRows = false;
    this.prefer.push('resolution=merge-duplicates', 'return=minimal');
    if (o && o.onConflict) this.params.push(['on_conflict', o.onConflict]);
    return this;
  }
  update(obj) { this.method = 'PATCH'; this.body = obj; this.wantRows = false; this.prefer.push('return=minimal'); return this; }
  delete() { this.method = 'DELETE'; this.wantRows = false; this.prefer.push('return=minimal'); return this; }
  _f(col, op, v) { this.params.push([col, op + '.' + v]); return this; }
  eq(c, v) { return this._f(c, 'eq', v); }
  gte(c, v) { return this._f(c, 'gte', v); }
  lte(c, v) { return this._f(c, 'lte', v); }
  is(c, v) { return this._f(c, 'is', v === null ? 'null' : v); }
  in(c, arr) { return this._f(c, 'in', '(' + arr.map(x => '"' + String(x).replace(/"/g, '\\"') + '"').join(',') + ')'); }
  order(c, o) { this.params.push(['order', c + '.' + (o && o.ascending === false ? 'desc' : 'asc')]); return this; }
  limit(n) { this.params.push(['limit', String(n)]); return this; }
  then(res, rej) { return this._run().then(res, rej); }
  async _run() {
    // return=minimal и return=representation не должны встречаться вместе
    let prefer = this.prefer;
    if (prefer.includes('return=representation')) prefer = prefer.filter(p => p !== 'return=minimal');
    const qs = this.params.map(([k, v]) => encodeURIComponent(k) + '=' + encodeURIComponent(v)).join('&');
    const url = this.c.url + '/rest/v1/' + this.t + (qs ? '?' + qs : '');
    const headers = await this.c._headers();
    headers['Content-Type'] = 'application/json';
    if (prefer.length) headers.Prefer = prefer.join(',');
    return this.c._fetchJson(url, { method: this.method, headers, body: this.body === undefined ? undefined : JSON.stringify(this.body) }, this.wantRows || this.method === 'GET');
  }
}

export function createClient(url, key, opts) {
  url = String(url).replace(/\/+$/, '');
  const sk = (opts && opts.auth && opts.auth.storageKey) || 'sb-lite-auth';
  const listeners = [];
  const load = () => { try { return JSON.parse(localStorage.getItem(sk) || 'null'); } catch (e) { return null; } };
  const store = s => { try { s ? localStorage.setItem(sk, JSON.stringify(s)) : localStorage.removeItem(sk); } catch (e) { /* ignore */ } };
  let refreshing = null;

  const toSession = d => {
    if (!d || !d.access_token) return null;
    return { access_token: d.access_token, refresh_token: d.refresh_token, expires_at: d.expires_at || Math.floor(Date.now() / 1000) + (d.expires_in || 3600), user: d.user };
  };
  async function authFetch(path, body) {
    let r;
    try {
      r = await fetch(url + '/auth/v1/' + path, { method: 'POST', headers: { apikey: key, 'Content-Type': 'application/json' }, body: JSON.stringify(body || {}) });
    } catch (e) { return { data: null, error: { message: 'Failed to fetch' } }; }
    let j = null; try { j = await r.json(); } catch (e) { /* empty */ }
    if (!r.ok) return { data: null, error: { message: (j && (j.msg || j.error_description || j.message || j.error)) || ('HTTP ' + r.status), status: r.status } };
    return { data: j, error: null };
  }
  async function getSession() {
    let s = load();
    if (s && s.expires_at && s.expires_at - 60 < Date.now() / 1000 && s.refresh_token) {
      if (!refreshing) refreshing = (async () => {
        const { data, error } = await authFetch('token?grant_type=refresh_token', { refresh_token: s.refresh_token });
        if (!error) { s = toSession(data); store(s); }
        else if (error.status && error.status < 500) { s = null; store(null); }
        refreshing = null; return s;
      })();
      s = await refreshing;
    }
    return s;
  }
  const c = {
    url,
    async _headers() {
      const s = await getSession();
      const h = { apikey: key };
      if (s) h.Authorization = 'Bearer ' + s.access_token;
      return h;
    },
    async _fetchJson(u, init, wantBody) {
      let r;
      for (let i = 0; i < 2; i++) {
        try { r = await fetch(u, init); break; }
        catch (e) { if (i) return { data: null, error: { message: 'Failed to fetch' } }; await sleep(700); }
      }
      const txt = await r.text();
      let j = null; if (txt) { try { j = JSON.parse(txt); } catch (e) { j = txt; } }
      if (!r.ok) return { data: null, error: { message: (j && (j.message || j.msg || j.error)) || ('HTTP ' + r.status), code: j && j.code, details: j && j.details, status: r.status } };
      return { data: wantBody ? j : null, error: null };
    },
    from: t => new Query(c, t),
    async rpc(name, args) {
      const headers = await c._headers(); headers['Content-Type'] = 'application/json';
      return c._fetchJson(url + '/rest/v1/rpc/' + name, { method: 'POST', headers, body: JSON.stringify(args || {}) }, true);
    },
    auth: {
      async getSession() { return { data: { session: await getSession() }, error: null }; },
      async signInAnonymously() {
        const { data, error } = await authFetch('signup', { data: {} });
        if (error) return { data: { session: null, user: null }, error };
        const s = toSession(data); store(s); listeners.forEach(f => f('SIGNED_IN', s));
        return { data: { session: s, user: s && s.user }, error: null };
      },
      async signUp({ email, password, options }) {
        const q = options && options.emailRedirectTo ? '?redirect_to=' + encodeURIComponent(options.emailRedirectTo) : '';
        const { data, error } = await authFetch('signup' + q, { email, password, data: (options && options.data) || {} });
        if (error) return { data: { session: null, user: null }, error };
        const s = toSession(data); if (s) store(s);
        return { data: { session: s, user: s ? s.user : (data.user || data) }, error: null };
      },
      async signInWithPassword({ email, password }) {
        const { data, error } = await authFetch('token?grant_type=password', { email, password });
        if (error) return { data: { session: null, user: null }, error };
        const s = toSession(data); store(s); listeners.forEach(f => f('SIGNED_IN', s));
        return { data: { session: s, user: s.user }, error: null };
      },
      async signOut() {
        const s = load();
        if (s) { try { await fetch(url + '/auth/v1/logout', { method: 'POST', headers: { apikey: key, Authorization: 'Bearer ' + s.access_token } }); } catch (e) { /* ignore */ } }
        store(null); listeners.forEach(f => f('SIGNED_OUT', null)); return { error: null };
      },
      onAuthStateChange(f) { listeners.push(f); return { data: { subscription: { unsubscribe() { const i = listeners.indexOf(f); if (i >= 0) listeners.splice(i, 1); } } } }; }
    },
    // «Реальное время»: вызываем обработчики при каждой проверке (раз в 20 секунд, пока окно открыто)
    channel() {
      const handlers = []; let timer = null;
      const ch = {
        on(_type, _filter, cb) { handlers.push(cb); return ch; },
        subscribe(cb) {
          timer = setInterval(() => { if (!document.hidden) handlers.forEach(h => { try { h({ new: null, old: null, poll: true }); } catch (e) { /* ignore */ } }); }, 20000);
          ch._timer = timer; if (cb) setTimeout(() => cb('POLLING'), 0); return ch;
        },
        _timer: null
      };
      return ch;
    },
    removeChannel(ch) { if (ch && ch._timer) clearInterval(ch._timer); }
  };
  return c;
}
