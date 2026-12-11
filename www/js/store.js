/* 공릉천교 앱 저장소
 * - 모든 기록은 먼저 이 기기(IndexedDB)에 저장 → 인터넷이 되면 Supabase로 올리고 내려받음 (오프라인 우선)
 * - 기존 공정률·일보 모듈이 쓰던 window.claude.use('db'|'user'|'assets'|'downloads') 형태를 그대로 제공
 * 서버 테이블: public.docs (col, id, data jsonb, deleted, rev)  /  사진: storage 버킷 'photos'
 */
(function () {
  'use strict';
  const CFG = window.APP_CONFIG || {};
  const READY = !!(CFG.supabaseUrl && CFG.supabaseKey && window.supabase);
  const sb = READY ? window.supabase.createClient(CFG.supabaseUrl, CFG.supabaseKey, {
    auth: { persistSession: true, autoRefreshToken: true, storageKey: 'gn-auth-home' },
    realtime: { params: { eventsPerSecond: 5 } },
  }) : null;
  const BUCKET = 'photos';
  /* 파일 위치: 사진·도면 그림(p…) → photos/<id>.jpg,  제출서류 파일(f…) → files/<id> (PDF·엑셀·한글 등 아무 형식) */
  const loc = id => String(id)[0] === 'f' ? ['files', String(id)] : [BUCKET, id + '.jpg'];

  /* ---------------- IndexedDB ---------------- */
  let idbP = null;
  function idb() {
    if (idbP) return idbP;
    idbP = new Promise((res, rej) => {
      const r = indexedDB.open('gongneung', 1);
      r.onupgradeneeded = () => {
        const d = r.result;
        d.createObjectStore('docs', { keyPath: 'k' });     // {k, col, id, data, del}
        d.createObjectStore('outbox', { keyPath: 'k' });   // {k, col, id, data, del, ts}
        d.createObjectStore('blobs', { keyPath: 'id' });   // {id, blob}
        d.createObjectStore('blobq', { keyPath: 'id' });   // {id, op:'up'|'del', ts}
        d.createObjectStore('meta', { keyPath: 'k' });     // {k, v}
      };
      r.onsuccess = () => res(r.result);
      r.onerror = () => rej(r.error);
    });
    return idbP;
  }
  async function tx(stores, mode, fn) {
    const d = await idb();
    return new Promise((res, rej) => {
      const t = d.transaction(stores, mode);
      let out;
      Promise.resolve(fn(...[].concat(stores).map(s => t.objectStore(s)))).then(v => { out = v; });
      t.oncomplete = () => res(out);
      t.onerror = () => rej(t.error);
      t.onabort = () => rej(t.error || new Error('abort'));
    });
  }
  const req = r => new Promise((res, rej) => { r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); });
  const getAll = async s => tx(s, 'readonly', st => req(st.getAll()));
  const metaGet = async k => { const r = await tx('meta', 'readonly', st => req(st.get(k))); return r ? r.v : undefined; };
  const metaSet = (k, v) => tx('meta', 'readwrite', st => { st.put({ k, v }); });

  /* ---------------- 메모리 사본 + 알림 ---------------- */
  const MEM = new Map();          // col -> Map(id -> data)
  const PENDING = new Set();      // 아직 서버에 못 올린 문서 key
  const LIS = new Set();          // {col, id?, fn}
  const colMap = c => { let m = MEM.get(c); if (!m) MEM.set(c, m = new Map()); return m; };
  const clone = v => v == null ? v : JSON.parse(JSON.stringify(v));
  const key = (c, i) => c + '/' + i;
  const changed = new Set(); let notifyQ = false;
  function notify(col) {
    changed.add(col);
    if (notifyQ) return; notifyQ = true;
    setTimeout(() => {
      notifyQ = false; const cs = [...changed]; changed.clear();
      LIS.forEach(l => { if (cs.includes(l.col)) { try { l.fn(); } catch (e) { console.error(e); } } });
    }, 0);
  }
  const rid = () => { const a = 'abcdefghijklmnopqrstuvwxyz0123456789'; let s = ''; const r = crypto.getRandomValues(new Uint8Array(20)); r.forEach(x => s += a[x % 36]); return s; };
  function isObj(v) { return v && typeof v === 'object' && !Array.isArray(v); }
  function deepMerge(base, patch) {
    const out = isObj(base) ? clone(base) : {};
    for (const k in patch) {
      const v = patch[k];
      if (isObj(v) && v.__delete__ === true) { delete out[k]; continue; }
      out[k] = isObj(v) && isObj(out[k]) ? deepMerge(out[k], v) : clone(v);
    }
    return out;
  }

  let loaded = null;
  function load() {
    if (loaded) return loaded;
    loaded = (async () => {
      const [docs, ob] = await Promise.all([getAll('docs'), getAll('outbox')]);
      docs.forEach(r => { if (!r.del) colMap(r.col).set(r.id, r.data); });
      ob.forEach(r => PENDING.add(r.k));
      status();
    })();
    return loaded;
  }

  async function write(col, id, data) {           // data === null → 삭제
    await load();
    if (denied() && col !== 'users') throw Object.assign(new Error(DENY_MSG()), { code: 'invalid_argument' });   // 서버 기록을 못 받은 빈 화면 위에 쓴 것이 나중에 올라가 남의 기록을 덮지 않게
    if (!canWriteCol(col, id)) throw Object.assign(new Error(CREW_MSG), { code: 'permission_denied' });   // 작업팀: 서버도 거절하지만, 기기에 쌓였다 영영 못 올라가는 일이 없게 미리 막음
    const k = key(col, id), del = data == null, ts = Date.now();
    if (del) colMap(col).delete(id); else colMap(col).set(id, clone(data));
    PENDING.add(k);
    await tx(['docs', 'outbox'], 'readwrite', (d, o) => {
      d.put({ k, col, id, data: del ? null : data, del });
      o.put({ k, col, id, data: del ? null : data, del, ts });
    });
    notify(col); status(); kick();
  }

  /* ---------------- 기존 모듈용 db API ---------------- */
  class Snap { constructor(id, d) { this.id = id; this._d = d; this.exists = d != null; } data() { return this._d == null ? undefined : clone(this._d); } }
  function split(path) { const p = String(path).split('/').filter(Boolean); if (p.length !== 2) throw Object.assign(new Error('bad path ' + path), { code: 'invalid_argument' }); return p; }
  function docRef(col, id) {
    return {
      id, path: key(col, id),
      async get() { await load(); return new Snap(id, colMap(col).get(id)); },
      async set(d) { await write(col, id, clone(d)); },
      async update(p) {
        await load(); const cur = colMap(col).get(id);
        if (cur == null) throw Object.assign(new Error('문서가 없습니다'), { code: 'invalid_argument' });
        await write(col, id, deepMerge(cur, p));
      },
      async delete() { await write(col, id, null); },
      onSnapshot(fn, err) {
        const l = { col, fn: () => fn(new Snap(id, colMap(col).get(id))) };
        LIS.add(l); load().then(l.fn, err || (() => {}));
        return () => LIS.delete(l);
      },
    };
  }
  function cmp(a, b) { if (a === b) return 0; if (a == null) return 1; if (b == null) return -1; return a < b ? -1 : 1; }
  function query(col, ord, dir, lim) {
    const run = () => {
      let rows = [...colMap(col).entries()].map(([id, d]) => new Snap(id, d));
      if (ord) rows.sort((x, y) => { const r = cmp(x._d && x._d[ord], y._d && y._d[ord]); return dir === 'desc' ? -r : r; });
      if (lim) rows = rows.slice(0, lim);
      return { docs: rows, size: rows.length, empty: !rows.length, forEach: f => rows.forEach(f) };
    };
    return {
      orderBy: (f, d) => query(col, f, d || 'asc', lim),
      limit: n => query(col, ord, dir, n),
      async get() { await load(); return run(); },
      onSnapshot(fn, err) { const l = { col, fn: () => fn(run()) }; LIS.add(l); load().then(l.fn, err || (() => {})); return () => LIS.delete(l); },
      doc: id => docRef(col, id || rid()),
      async add(d) { const id = rid(); await write(col, id, clone(d)); return docRef(col, id); },
    };
  }
  const db = {
    doc: p => { const [c, i] = split(p); return docRef(c, i); },
    collection: c => query(String(c).replace(/\/+$/, ''), null, 'asc', 0),
  };

  /* ---------------- 로그인 ---------------- */
  let session = null;
  const AUTHL = new Set();
  const myId = () => (session && session.user && session.user.id) || localStorage.getItem('gn-uid') || null;
  async function initAuth() {
    if (!sb) return;
    try { const { data } = await sb.auth.getSession(); session = data.session; } catch (e) {}
    if (session) localStorage.setItem('gn-uid', session.user.id);
    sb.auth.onAuthStateChange((ev, s) => {
      session = s || (ev === 'SIGNED_OUT' ? null : session);
      if (session) { localStorage.setItem('gn-uid', session.user.id); localStorage.setItem('gn-email', session.user.email || ''); kick(true); }
      AUTHL.forEach(f => f(session));
    });
  }
  const user = {
    async id() { return myId(); },
    async can(perm) { return !!myId() && !(isCrew() && perm === 'assets.write'); },   // 작업팀은 남이 올린 사진을 지울 수 없음 (자기 사진만)
    async canEdit() { return !!myId() && !isCrew(); },   // 남이 올린 사진 지우기 등 (본사 · 현장관리자)
    async profiles(ids) {
      await load(); const out = {}; const m = colMap('users');
      ids.forEach(i => { const u = m.get(i); out[i] = { name: (u && u.name) || '' }; });
      return out;
    },
  };

  /* ---------------- 사진 파일 (assets) ---------------- */
  const URLS = new Map();
  const assets = {
    async upload(blob, opt) {
      const file = !!(opt && opt.kind === 'file');
      if (file && isCrew()) throw Object.assign(new Error(CREW_MSG), { code: 'permission_denied' });
      const id = (file ? 'f' : 'p') + Date.now().toString(36) + rid().slice(0, 10);
      const b = blob instanceof Blob ? blob : new Blob([blob], { type: (opt && opt.type) || 'image/jpeg' });
      await tx(['blobs', 'blobq'], 'readwrite', (bs, q) => { bs.put({ id, blob: b }); q.put({ id, op: 'up', ts: Date.now() }); });
      status(); kick();
      return { id, url: '' };
    },
    async delete(id) {
      if (!id) return;
      if (URLS.has(id)) { URL.revokeObjectURL(URLS.get(id)); URLS.delete(id); }
      await tx(['blobs', 'blobq'], 'readwrite', (bs, q) => { bs.delete(id); q.put({ id, op: 'del', ts: Date.now() }); });
      status(); kick();
    },
    /* 화면에 띄울 주소: 기기에 있으면 바로, 없으면 서버에서 받아 기기에 보관 */
    async url(id) {
      if (!id) return '';
      if (URLS.has(id)) return URLS.get(id);
      let r = await tx('blobs', 'readonly', s => req(s.get(id)));
      if (!r && sb && session && navigator.onLine) {
        const [bk, nm] = loc(id);
        const { data, error } = await sb.storage.from(bk).download(nm);
        if (!error && data) { r = { id, blob: data }; await tx('blobs', 'readwrite', s => { s.put(r); }); }
      }
      if (!r) return '';
      const u = URL.createObjectURL(r.blob); URLS.set(id, u); return u;
    },
    async blob(id) { const u = await assets.url(id); if (!u) return null; return (await tx('blobs', 'readonly', s => req(s.get(id)))).blob; },
  };

  /* ---------------- 파일 저장 (Word·PDF) ---------------- */
  const blobToB64 = b => new Promise((res, rej) => { const r = new FileReader(); r.onload = () => res(String(r.result).split(',')[1]); r.onerror = rej; r.readAsDataURL(b); });
  const native = () => !!(window.Capacitor && window.Capacitor.isNativePlatform && window.Capacitor.isNativePlatform());
  const downloads = {
    async save({ filename, data }) {
      const blob = data instanceof Blob ? data : new Blob([data]);
      if (native()) {
        const P = window.Capacitor.Plugins, FS = P.Filesystem, SH = P.Share;
        const b64 = await blobToB64(blob);
        try { await FS.writeFile({ path: '공릉천교/' + filename, data: b64, directory: 'DOCUMENTS', recursive: true }); } catch (e) {}
        const w = await FS.writeFile({ path: filename, data: b64, directory: 'CACHE' });
        try { await SH.share({ title: filename, files: [w.uri], dialogTitle: '저장하거나 보낼 곳 선택' }); }
        catch (e) { if (!/cancel/i.test(String(e && e.message))) throw e; }
        return;
      }
      const u = URL.createObjectURL(blob), a = document.createElement('a');
      a.href = u; a.download = filename; document.body.append(a); a.click(); a.remove();
      setTimeout(() => URL.revokeObjectURL(u), 4000);
    },
  };

  /* ---------------- 동기화 ---------------- */
  let syncing = false, again = false, lastOk = 0, lastErr = '', timer = 0, chan = null;
  /* 사용 허용 목록: 서버(public.gn_members)에 등록된 계정만 기록을 읽고 쓸 수 있음 (supabase/members.sql)
     등록 안 된 계정은 로그인은 되지만 서버가 기록을 0건으로 돌려주고 저장을 거절함 → 빈 화면 + 알 수 없는 오류 대신 바로 알려 줌 */
  let access = null, accessAt = 0; // access: null 아직 모름 · true 허용 · false 목록에 없음
  const denied = () => access === false || (access === null && !!myId() && localStorage.getItem('gn-denied') === myId());
  const DENY_MSG = () => `이 계정(${localStorage.getItem('gn-email') || '-'})은 공릉천교 앱 사용 허용 목록에 없습니다. 관리자에게 계정 등록을 요청하세요. 등록되면 자동으로 동기화됩니다.`;
  /* 권한: hq 본사 직원 · site 현장관리자 · crew 작업팀 (supabase/admin.sql). 권한 칸이 없는 예전 서버면 site 로 봄
     작업팀은 작업일보(reports + 일보와 같이 저장되는 config/site) · 현장사진(photos, photoimg) · 공지 댓글(ncmt/<내 ID>_…) · 자기 이름만 저장 (서버 gn_doc_write 와 같게) */
  let role = localStorage.getItem('gn-role') || '';
  const isCrew = () => role === 'crew';
  /* 작업팀 공지 댓글: 서버 규칙(supabase/notice.sql)이 바뀌기 전이면 서버가 거절하고, 거절된 한 건 때문에 작업일보까지 못 올라가므로
     서버가 허용한다고 확인된 뒤에만 쓰게 함 */
  let cmtOk = localStorage.getItem('gn-cmt') === '1';
  const canComment = () => !!myId() && (!isCrew() || cmtOk);
  const canWriteCol = (col, id) => !isCrew() || (col === 'ncmt' && cmtOk && String(id).startsWith(myId() + '_')) || ['reports', 'photos', 'photoimg', 'users'].includes(col) || (col === 'config' && id === 'site');
  const CREW_MSG = '작업팀 계정은 작업일보 · 현장사진 · 공지 댓글만 저장할 수 있습니다. 다른 기능이 필요하면 본사에 권한 변경을 요청하세요.';
  async function checkRole() {
    const { data, error } = await sb.rpc('gn_my_role');
    const r = error ? 'site' : (data || '');
    if (r === 'crew') {
      const c = await sb.rpc('gn_doc_write', { p_col: 'ncmt', p_id: myId() + '_0' });
      const ok = !c.error && c.data === true;
      if (ok !== cmtOk) { cmtOk = ok; localStorage.setItem('gn-cmt', ok ? '1' : '0'); if (r === role) AUTHL.forEach(f => f(session)); }
    }
    if (r !== role) { role = r; localStorage.setItem('gn-role', r); AUTHL.forEach(f => f(session)); }
  }
  const isRls = e => !!e && (e.code === '42501' || String(e.statusCode) === '403' || /row-level security/i.test(e.message || ''));
  async function checkAccess() {
    accessAt = Date.now();
    const { data, error } = await sb.rpc('gn_allowed');
    if (error) {
      if (error.code === 'PGRST202' || error.code === '42883' || /could not find the function/i.test(error.message || '')) access = true;   // 허용 목록이 없는 서버(예전 설정 · 시험용)
      else throw error;
    } else access = data !== false;
    if (access) localStorage.removeItem('gn-denied'); else localStorage.setItem('gn-denied', myId());
    if (access) { try { await checkRole(); } catch (e) {} }
    return access;
  }
  const ST = new Set();
  async function counts() {
    const q = await tx('blobq', 'readonly', s => req(s.count()));
    return { docs: PENDING.size, files: q };
  }
  async function status() {
    const c = await counts().catch(() => ({ docs: PENDING.size, files: 0 }));
    const s = { ready: READY, online: navigator.onLine, signedIn: !!session, denied: denied(), role, pending: c.docs + c.files, files: c.files, syncing, lastOk, lastErr, heal: Object.assign({}, HEAL), email: localStorage.getItem('gn-email') || '' };
    ST.forEach(f => f(s));
    return s;
  }
  function kick(now) { clearTimeout(timer); timer = setTimeout(sync, now ? 0 : 800); }

  async function pushDocs() {
    const ob = await getAll('outbox'); if (!ob.length) return;
    for (let i = 0; i < ob.length; i += 200) {
      const part = ob.slice(i, i + 200);
      const rows = part.map(r => ({ col: r.col, id: r.id, data: r.del ? null : r.data, deleted: !!r.del }));
      const { error } = await sb.from('docs').upsert(rows, { onConflict: 'col,id' });
      if (error) throw error;
      await tx('outbox', 'readwrite', o => Promise.all(part.map(async r => {
        const cur = await req(o.get(r.k));
        if (cur && cur.ts === r.ts) { o.delete(r.k); PENDING.delete(r.k); }
      })));
    }
  }
  /* 사진·도면 파일 올리기: 작은 파일(목록용 썸네일)부터, 한 장이 실패해도 나머지는 계속 */
  async function pushFiles() {
    const q = await getAll('blobq');
    const jobs = await Promise.all(q.map(async j => {
      const r = j.op === 'up' ? await tx('blobs', 'readonly', s => req(s.get(j.id))) : null;
      return { j, r, size: r && r.blob ? r.blob.size : 0 };
    }));
    jobs.sort((a, b) => (a.j.op === 'del' ? -1 : 0) - (b.j.op === 'del' ? -1 : 0) || a.size - b.size || a.j.ts - b.j.ts);
    let firstErr = null;
    for (const { j, r } of jobs) {
      try {
        if (j.op === 'up') {
          const [bk, nm] = loc(j.id);
          if (r) { const { error } = await sb.storage.from(bk).upload(nm, r.blob, { contentType: bk === BUCKET ? 'image/jpeg' : (r.blob.type || 'application/octet-stream'), upsert: true }); if (error) throw error; }
        } else {
          const [bk, nm] = loc(j.id);
          const { error } = await sb.storage.from(bk).remove([nm]); if (error) throw error;
        }
        await tx('blobq', 'readwrite', s => { s.delete(j.id); });
        status();
      } catch (e) {
        if (!firstErr) firstErr = e;
        if (!navigator.onLine) break;
      }
    }
    if (firstErr) throw firstErr;
  }
  /* 사진 파일 점검: 기록에 있는 사진 파일이 서버에 정말 있는지 확인하고,
     없는데 이 기기에 남아 있으면 다시 올릴 목록에 넣음 (예전 버전에서 올리다 끊긴 사진 복구) */
  let lastHeal = 0, healing = null;
  const HEAL = { at: 0, total: 0, onServer: 0, missing: 0, requeued: 0, notHere: 0, err: '' };
  async function serverFiles(bk) {
    const have = new Set();
    for (let off = 0; ; off += 1000) {
      const { data, error } = await sb.storage.from(bk).list('', { limit: 1000, offset: off, sortBy: { column: 'name', order: 'asc' } });
      if (error) throw error;
      (data || []).forEach(o => have.add(bk + '/' + o.name));
      if (!data || data.length < 1000) break;
    }
    return have;
  }
  async function healFiles(force) {
    if (!force && Date.now() - lastHeal < 180000) return;
    lastHeal = Date.now();
    try {
      const refs = new Set();
      colMap('photos').forEach(p => { if (p && p.img) refs.add(p.img); if (p && p.th) refs.add(p.th); });
      colMap('notice').forEach(n => ((n && n.imgs) || []).forEach(p => { if (p.img) refs.add(p.img); if (p.th) refs.add(p.th); }));
      colMap('dwg').forEach(d => { if (d && d.img) refs.add(d.img); if (d && d.th) refs.add(d.th); });
      ['subm', 'gisung', 'jungong'].forEach(c => colMap(c).forEach(d => { ((d && d.files) || []).forEach(f => f && f.id && refs.add(f.id)); }));
      const have = await serverFiles(BUCKET);
      if ([...refs].some(id => id[0] === 'f')) (await serverFiles('files')).forEach(k => have.add(k));
      const inQ = new Set((await getAll('blobq')).map(j => j.id));
      let onServer = 0, missing = 0, requeued = 0, notHere = 0;
      for (const id of refs) {
        if (have.has(loc(id).join('/'))) { onServer++; continue; }
        missing++;
        if (inQ.has(id)) { requeued++; continue; }
        const r = await tx('blobs', 'readonly', s => req(s.get(id)));
        if (r && r.blob) { await tx('blobq', 'readwrite', s => { s.put({ id, op: 'up', ts: Date.now() }); }); requeued++; }
        else notHere++;
      }
      Object.assign(HEAL, { at: Date.now(), total: refs.size, onServer, missing, requeued, notHere, err: '' });
    } catch (e) { HEAL.err = (e && e.message) || String(e); HEAL.at = Date.now(); }
  }
  async function pull() {
    let rev = (await metaGet('rev')) || 0;
    for (;;) {
      const { data, error } = await sb.from('docs').select('col,id,data,deleted,rev').gt('rev', Math.max(0, rev - 30)).order('rev', { ascending: true }).limit(1000);
      if (error) throw error;
      const cols = new Set(); let max = rev;
      const ob = new Set((await getAll('outbox')).map(r => r.k));
      await tx('docs', 'readwrite', d => {
        data.forEach(r => {
          max = Math.max(max, r.rev);
          const k = key(r.col, r.id); if (ob.has(k)) return;          // 아직 안 올린 내 수정이 우선
          const del = r.deleted || r.data == null;
          const cur = colMap(r.col).get(r.id);
          if (del ? cur === undefined : JSON.stringify(cur) === JSON.stringify(r.data)) return;
          if (del) colMap(r.col).delete(r.id); else colMap(r.col).set(r.id, r.data);
          d.put({ k, col: r.col, id: r.id, data: del ? null : r.data, del }); cols.add(r.col);
        });
      });
      cols.forEach(notify);
      await metaSet('rev', max);
      if (data.length < 1000 || max === rev) break;
      rev = max;
    }
  }
  async function seedOnce() {
    if (await metaGet('seeded')) return;
    const { data, error } = await sb.from('docs').select('id').eq('col', 'meta').eq('id', 'seed').limit(1);
    if (error) throw error;
    if (data.length) { await metaSet('seeded', true); return; }
    let seed = null;
    try { const r = await fetch('seed.json', { cache: 'no-store' }); if (!r.ok) throw 0; seed = await r.json(); } catch (e) { await metaSet('seeded', true); return; }
    for (const col in seed) for (const id in seed[col]) if (!colMap(col).has(id)) await write(col, id, seed[col][id]);
    await write('meta', 'seed', { at: Date.now(), by: myId(), from: 'claude-artifacts-2026-10-26' });
    await metaSet('seeded', true);
  }
  async function sync() {
    if (sb && !session && myId() && navigator.onLine) {   // 기기엔 로그인 기록이 있는데 서버 로그인이 끊긴 경우 (서버 이전 등)
      lastErr = '서버 로그인이 끊겼습니다. 로그아웃 후 다시 로그인하세요 (기기에 있는 기록은 그대로 남고, 로그인하면 올라갑니다)';
      status(); return;
    }
    if (!sb || !session || !navigator.onLine) { status(); return; }
    if (syncing) { again = true; return; }
    syncing = true; status();
    try {
      await load();
      if (access === true && Date.now() - accessAt > 300000) access = null;   // 관리자가 권한을 바꿨을 수 있으니 5분마다 다시 확인
      if (access !== true && !(await checkAccess())) {   // 목록에 없으면 받기 · 올리기를 하지 않음 (어차피 0건 · 거절)
        lastErr = DENY_MSG(); syncing = false; status();
        if (again) { again = false; kick(); }
        return;
      }
      await pull();
      await seedOnce();
      await pushDocs();
      await healFiles(healing); healing = null;
      await pushFiles();
      if (HEAL.requeued) await healFiles(true);        // 다시 올린 뒤 결과 갱신
      lastOk = Date.now(); lastErr = '';
      if (!chan) {
        chan = sb.channel('docs-live').on('postgres_changes', { event: '*', schema: 'public', table: 'docs' }, () => kick()).subscribe();
      }
    } catch (e) {
      lastErr = (e && (e.message || e.error_description)) || String(e);
      if (isRls(e)) {                                   // 쓰던 계정이 허용 목록에서 빠진 경우 등 → 허용 여부를 바로 다시 확인
        access = null;
        try { await checkAccess(); } catch (e2) {}
        lastErr = access === false ? DENY_MSG() : isCrew() ? CREW_MSG + ' (이 기기에 남은 다른 기록은 서버에 올라가지 않습니다)' : '서버가 저장을 거절했습니다 (권한 없음). 계정이 사용 허용 목록에 있는지 관리자에게 확인하세요. — ' + lastErr;
      }
      console.warn('sync', e);
    }
    syncing = false; status();
    if (again) { again = false; kick(); }
  }

  window.addEventListener('online', () => kick(true));
  window.addEventListener('offline', () => status());
  document.addEventListener('visibilitychange', () => { if (!document.hidden) kick(true); });
  setInterval(() => kick(true), 30000);

  /* ---------------- 공개 API ---------------- */
  const API = { db, user, assets, downloads };
  window.claude = { use: async name => { await load(); return API[name] || null; } };
  window.STORE = {
    ready: READY,
    init: async () => { await Promise.all([load(), initAuth()]); kick(true); return session; },
    signedIn: () => !!myId(),
    session: () => session,
    async signIn(email, password) {
      if (!sb) throw new Error('서버 설정이 없습니다 (config.js)');
      const { data, error } = await sb.auth.signInWithPassword({ email, password });
      if (error) throw error;
      session = data.session; localStorage.setItem('gn-uid', session.user.id); localStorage.setItem('gn-email', email);
      access = null; role = ''; localStorage.removeItem('gn-denied'); localStorage.removeItem('gn-role');
      await load();
      const u = colMap('users').get(session.user.id);
      if (!u) await write('users', session.user.id, { name: email.split('@')[0], email });
      kick(true); return session;
    },
    async signOut() {
      const c = await counts();
      if (session && !denied() && !isCrew() && c.docs + c.files) throw new Error(   // 서버 로그인이 끊겼거나 허용 목록에 없는 계정이면 막지 않음 — 기록은 기기에 남아 다시 로그인 후 올라감
`아직 서버에 못 올린 기록이 ${c.docs + c.files}건 있습니다. 인터넷 연결 후 동기화가 끝나면 로그아웃하세요.`);
      try { await sb.auth.signOut(); } catch (e) {}
      session = null; access = null; role = ''; localStorage.removeItem('gn-uid'); localStorage.removeItem('gn-denied'); localStorage.removeItem('gn-role');
    },
    onStatus: f => { ST.add(f); status(); return () => ST.delete(f); },
    onAuth: f => { AUTHL.add(f); return () => AUTHL.delete(f); },
    syncNow: () => kick(true),
    checkFiles: () => { healing = true; kick(true); },
    status,
    role: () => role,
    canComment,
    /* 사용자 관리 (본사 직원만 — 서버 함수가 다시 확인함). 인터넷 필요 */
    admin: {
      async call(fn, args) {
        if (!sb || !session) throw new Error('로그인이 필요합니다');
        if (!navigator.onLine) throw new Error('사용자 관리는 인터넷 연결이 필요합니다');
        const { data, error } = await sb.rpc(fn, args || {});
        if (error) {
          if (error.code === 'PGRST202' || /could not find the function/i.test(error.message || '')) throw new Error('서버에 사용자 관리 설정이 아직 없습니다 (supabase/admin.sql 을 한 번 실행하세요)');
          throw new Error(error.message || String(error));
        }
        return data;
      },
      list() { return this.call('gn_admin_list'); },
      async account(email) { const r = await this.call('gn_admin_account', { p_email: email }); return (r && r[0]) || { exists_account: false, member: false }; },
      save(o) { return this.call('gn_admin_save', { p_email: o.email, p_name: o.name || '', p_role: o.role, p_cloud: o.cloud || 'none', p_password: o.password || null }); },
      password(email, pw) { return this.call('gn_admin_password', { p_email: email, p_password: pw }); },
      remove(email) { return this.call('gn_admin_remove', { p_email: email }); },
    },
    sb,                                  // 클라우드 탭이 니움클라우드(groupware)를 읽고 쓸 때 씀
    db, assets, downloads, user,
    async setName(name) { const id = myId(); if (!id) return; const cur = colMap('users').get(id) || {}; await write('users', id, { ...cur, name }); },
    myName: () => { const u = colMap('users').get(myId()); return (u && u.name) || ''; },
  };
})();
