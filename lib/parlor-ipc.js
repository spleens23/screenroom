// Parlor (music) for the desktop / Linux-box app: the IPC calls the window makes, wired to the scanner
// (lib/music.js), the per-profile libraries (lib/parlor.js) and the music player (lib/musicplayer.js).
const fs = require('fs');
const os = require('os');
const path = require('path');
const crypto = require('crypto');
const { scanMusic, folderCover, playableMotion } = require('./music');
const { Parlor } = require('./parlor');
const { MusicPlayer } = require('./musicplayer');
const { Sonos, SonosPlayer, Downmix } = require('./sonos');
const MediaCore = require('./media-core');
const { removeMedia, under } = require('./cleanup');

function setupParlor(ctx) {
  const { ipcMain, dialog } = ctx;
  const parlor = new Parlor(ctx.dataDir());
  let music = { tracks: {}, albums: [] };
  let scanning = false;
  let player = null;
  // a Sonos room chosen in Parlor's "Play On" (the box's own player is kept for when it comes back to the TV)
  let speaker = null;
  let sonos = null, downmix = null;
  const active = () => speaker || player;
  const send = (ch, payload) => { const w = ctx.getWin(); if (w && !w.isDestroyed()) w.webContents.send(ch, payload); };

  // ---- scanning --------------------------------------------------------------------------------------
  let chain = Promise.resolve();
  function rescan() {
    const p = chain.then(async () => {
      scanning = true;
      try {
        const t = ctx.toolPaths();
        music = await scanMusic({ dirs: parlor.allDirs(), dataDir: ctx.dataDir(), ffprobe: t.ffprobe, ffmpeg: t.ffmpeg, removable: ctx.drives().map((d) => d.mount),
          onProgress: (pr) => send('scan-progress', pr) });
        // covers picked in the Parlor (kept in the app's own folder when the album folder couldn't take one)
        for (const a of music.albums) { const c = parlor.cover(a.key); if (c) a.art = c; }
      } finally { scanning = false; }
      send('parlor-updated', null);
      // the window tries each moving cover once (out of sight), so Settings can say whether the screen plays it
      const probe = (music.albums || []).filter((a) => a.motion).slice(0, 40).map((a) => ({ key: a.key, file: a.motion }));
      if (probe.length) setTimeout(() => send('parlor-motion-probe', probe), 4000);
      prepareMotion(music);
    });
    chain = p.catch(() => {});
    return p;
  }
  // Moving covers the screen can't play as they are (Apple Music's HEVC / 10-bit): a playable copy is made of each,
  // one at a time at low priority after the scan, and each album's cover starts moving as soon as its copy is ready.
  let motionRun = 0;
  async function prepareMotion(m) {
    const run = ++motionRun;
    const list = (m.motionPending || []).slice();
    if (!list.length) return;
    const t = ctx.toolPaths();
    const artDir = path.join(ctx.dataDir(), 'music-art');
    m.motionLeft = list.length;
    for (const it of list) {
      if (run !== motionRun || m !== music) return; // (a newer scan took over)
      const out = {};
      let made = null;
      try { made = await playableMotion(it.file, artDir, t.ffprobe, t.ffmpeg, out); } catch (e) { out.status = 'unplayable'; out.detail = String(e.message || e); }
      m.motionLeft--;
      if (m !== music) return;
      const a = m.albums.find((x) => x.key === it.key);
      if (a && made) a.motion = made;
      const r = (m.motionReport || []).find((x) => x.key === it.key && x.path === it.file);
      if (r) { r.status = made ? 'fixed' : (out.status === 'pending' ? 'unplayable' : out.status || 'unplayable'); if (out.detail) r.detail = out.detail; }
      if (made) { send('parlor-updated', null); setTimeout(() => send('parlor-motion-probe', [{ key: it.key, file: made }]), 1500); }
    }
  }

  // ---- what the current profile sees -----------------------------------------------------------------
  const prof = () => ctx.currentProfile() || { id: 'main', kids: false };
  const canManage = () => !prof().kids;
  // (an album there in stereo and in spatial audio: its songs are the version picked for it)
  const withVersion = (a) => (a.versions ? { ...a, tracks: a.versions[parlor.version(a.key)] || a.tracks, version: parlor.version(a.key) } : a);
  // (an album there in stereo and in spatial audio: both versions' songs)
  const everyTrack = (a) => (a.versions ? [...new Set([...a.versions.stereo, ...a.versions.spatial])] : a.tracks);
  const visibleAlbums = () => music.albums.filter((a) => parlor.canSee(prof().id, a)).map(withVersion);
  function visibleTrackIds() { const s = new Set(); for (const a of visibleAlbums()) for (const t of everyTrack(a)) s.add(t); return s; }

  function state() {
    const me = prof();
    const albums = visibleAlbums();
    const owned = new Set(albums.filter((a) => parlor.owners(a).includes(me.id)).map((a) => a.key));
    const tracks = {};
    // (both versions of an album there in stereo and in spatial audio: the Spatial Audio section lists its spatial songs
    // whichever version the album plays)
    for (const a of albums) {
      for (const id of everyTrack(a)) {
        const t = music.tracks[id];
        if (t) tracks[id] = { id, title: t.title, artist: t.artist, album: t.album, albumKey: a.key, track: t.track, disc: t.disc,
          duration: t.duration, year: t.year, genre: t.genre, codec: t.codec, lossless: t.lossless, bitrate: t.bitrate, sampleRate: t.sampleRate, bitDepth: t.bitDepth, channels: t.channels || 0, atmos: !!t.atmos, explicit: t.explicit };
      }
    }
    const profilesList = ctx.profilesList().map((p) => ({ id: p.id, name: p.name, color: p.color, kids: p.kids }));
    return {
      profile: me.id,
      canManage: canManage(),
      dirs: parlor.of(me.id).dirs,
      suggestions: canManage() ? suggestions() : [],
      scanning,
      albums: albums.map((a) => ({
        key: a.key, title: a.title, artist: a.artist, year: a.year, genre: a.genre, art: a.art, motion: a.motion || null, added: a.added,
        tracks: a.tracks, duration: a.duration, lossless: a.lossless, various: a.various,
        mine: owned.has(a.key), version: a.version || null, spatial: a.versions ? a.versions.spatial : null,
        // who else can hear it (for the Share panel); kids profiles don't manage sharing
        audience: canManage() ? parlor.audience(a) : [],
      })),
      tracks,
      playlists: parlor.playlists(me.id).map((pl) => ({ ...pl, tracks: pl.tracks.filter((id) => tracks[id]) })),
      recent: parlor.of(me.id).recent.filter((k) => albums.some((a) => a.key === k)),
      pinned: parlor.of(me.id).pinned.filter((k) => albums.some((a) => a.key === k)),
      profiles: profilesList,
      player: active() ? publicPlayer(active().snapshot()) : null,
    };
  }
  // The player's queue as the UI needs it (no file paths).
  function publicPlayer(s) {
    const strip = (t) => t && { id: t.id, title: t.title, artist: t.artist, album: t.album, albumKey: t.albumKey, art: t.art, duration: t.duration, queued: !!t.queued };
    return { ...s, track: strip(s.track), queue: s.queue.map(strip) };
  }

  // Folders that look like music, to add with one press on the TV box (no file dialog with a remote).
  function suggestions() {
    const out = [];
    const roots = [ctx.mediaRoot(), ...ctx.drives().map((d) => d.mount)].filter(Boolean);
    for (const r of roots) {
      let names = [];
      try { names = fs.readdirSync(r, { withFileTypes: true }).filter((e) => e.isDirectory()).map((e) => e.name); } catch { continue; }
      for (const n of names) {
        if (!/^(music|my music|itunes|itunes media|audio)$/i.test(n)) continue;
        const dir = path.join(r, n);
        out.push(dir);
        try {
          for (const e of fs.readdirSync(dir, { withFileTypes: true })) if (e.isDirectory() && !e.name.startsWith('.')) out.push(path.join(dir, e.name));
        } catch {}
      }
    }
    const mine = parlor.of(prof().id).dirs;
    return out.filter((d) => !mine.includes(d)).slice(0, 24);
  }

  // ---- player ----------------------------------------------------------------------------------------
  function getPlayer() {
    if (!player) {
      const bin = ctx.findMpv();
      if (!bin) throw new Error('mpv was not found, so music can\'t play.');
      // (while a Sonos room is playing, the box's own player stopping isn't news: Now Playing would close)
      player = new MusicPlayer({ bin, onState: (s) => { if (!speaker) send('music-state', publicPlayer(s)); }, onError: (m) => send('playback-error', m) });
      player.onTrack = (t) => { if (t) parlor.played(prof().id, t.albumKey); };
    }
    return player;
  }
  const trackFor = (id) => {
    const t = music.tracks[id];
    if (!t) return null;
    const a = music.albums.find((x) => x.key === t.albumKey);
    const out = { id, path: t.path, title: t.title, artist: t.artist, album: t.album, albumKey: t.albumKey, art: a && a.art, duration: t.duration };
    // a Dolby Atmos or surround song: for a Sonos speaker that only plays stereo, the album's stereo version of it
    // when there is one (otherwise a stereo copy is made here)
    if (t.atmos || (t.channels || 0) > 2) {
      out.spatial = true; out.atmos = !!t.atmos; out.channels = t.channels || 0;
      const vt = (x) => (MediaCore.versionlessTitle ? MediaCore.versionlessTitle(x || '') : String(x || '')).toLowerCase();
      const twin = a && a.versions && a.versions.stereo.map((sid) => music.tracks[sid]).find((x) => x && x.path !== t.path && !x.atmos && (x.channels || 0) <= 2 && (x.disc || 1) === (t.disc || 1)
        && ((t.track && x.track === t.track) || vt(x.title) === vt(t.title)));
      if (twin && twin.path) out.stereoPath = twin.path;
    }
    return out;
  };

  // ---- Sonos -------------------------------------------------------------------------------------------
  function sonosHub() {
    if (!sonos) {
      sonos = new Sonos({ dataDir: ctx.dataDir() });
      downmix = new Downmix({ dir: path.join(ctx.dataDir(), 'stereo'), ffmpeg: ctx.toolPaths().ffmpeg });
    }
    return sonos;
  }
  ipcMain.handle('sonos-rooms', async () => {
    try { return { ok: true, rooms: (await sonosHub().findRooms()).map((r) => r.json) }; } catch (e) { return deny(e.message); }
  });
  /** Play on a Sonos room (id), or back on this box (''): what's playing moves over, at the same place in the song. */
  ipcMain.handle('sonos-use', async (_e, id) => {
    try { return await useRoom(id); } catch (e) { return deny(e.message); }
  });
  async function useRoom(id) {
    {
      const from = active();
      const snap = from ? from.snapshot() : null;
      const going = snap && snap.playing && snap.queue.length && snap.index >= 0 ? { queue: snap.queue, index: snap.index, pos: snap.pos || 0, paused: !!snap.paused, context: snap.context } : null;
      if (id) {
        const hub = sonosHub();
        let room = hub.room(id);
        if (!room) { await hub.findRooms(); room = hub.room(id); }
        if (!room) return deny('That speaker isn\'t answering.');
        if (speaker && speaker.room.id === room.id) return { ok: true, player: publicPlayer(speaker.snapshot()) };
        if (speaker) { await speaker.release(true); speaker = null; }
        const sp = new SonosPlayer({ room, downmix, onState: (st) => { if (speaker === sp) send('music-state', publicPlayer(st)); }, onProblem: (m) => { if (speaker === sp) send('playback-error', m); } });
        speaker = sp;
        if (ctx.onRoom) ctx.onRoom({ id: room.id, name: room.name });
        speaker.onTrack = (t) => { if (t) parlor.played(prof().id, t.albumKey); };
        if (player && player.state.playing) await player.stop().catch(() => {});
        if (going) await speaker.play(going.queue, going.index, { context: going.context, at: going.pos, paused: going.paused });
        return { ok: true, player: publicPlayer(speaker.snapshot()) };
      }
      // back on the TV
      if (speaker) { await speaker.release(true); speaker = null; }
      if (going) {
        const p = getPlayer();
        const sound = ctx.sound ? await ctx.sound() : await ctx.soundDevice();
        await p.play(going.queue, going.index, { device: sound, context: going.context });
        if (going.pos > 2) setTimeout(() => p.seek(going.pos).catch(() => {}), 400);
        if (going.paused) setTimeout(() => p.pause().catch(() => {}), 450);
        return { ok: true, player: publicPlayer(p.snapshot()) };
      }
      const st = active();
      return { ok: true, player: st ? publicPlayer(st.snapshot()) : null };
    }
  }

  // ---- IPC -------------------------------------------------------------------------------------------
  const deny = (msg) => ({ ok: false, error: msg });
  ipcMain.handle('parlor-state', () => state());
  // Settings → Parlor: the moving covers the last scan found, what was done with each, and whether the window could
  // play it (told by the window when it tries)
  const motionSeen = new Map();
  ipcMain.handle('parlor-motion-seen', (_e, key, status, detail) => { if (key) motionSeen.set(key, { status: String(status || ''), detail: String(detail || '').slice(0, 200), at: Date.now() }); });
  ipcMain.handle('parlor-motion-report', () => (music.motionReport || []).filter((r) => visibleAlbums().some((a) => a.key === r.key))
    .map((r) => { const w = motionSeen.get(r.key); return { album: r.album, file: r.file, status: r.status, detail: r.detail, window: w ? w.status : '', windowDetail: w ? w.detail : '', left: music.motionLeft || 0 }; }));
  // Settings → Parlor: each music folder, whether it's there, and how many songs and videos the last scan found in it
  ipcMain.handle('parlor-folder-report', () => {
    const inside = (f, d) => f === d || f.startsWith(d.endsWith(path.sep) ? d : d + path.sep);
    const tracks = Object.values(music.tracks || {}), rep = music.motionReport || [];
    const dirs = parlor.allDirs().map((d) => ({ dir: d, exists: fs.existsSync(d), songs: tracks.filter((t) => inside(t.path, d)).length, videos: rep.filter((r) => inside(r.path, d)).length }));
    return { albums: (music.albums || []).length, videos: rep.length, dirs };
  });
  ipcMain.handle('parlor-rescan', async () => { await rescan(); return state(); });
  // a small copy of an album cover (for the song or album shown to friends): a JPEG data URL, about 160 px
  ipcMain.handle('art-thumb', (_e, file) => {
    try {
      const { nativeImage } = require('electron');
      const known = music.albums.some((a) => a.art === file);
      if (!known) return '';
      const img = nativeImage.createFromPath(file);
      if (img.isEmpty()) return '';
      return 'data:image/jpeg;base64,' + img.resize({ width: 160, height: 160, quality: 'good' }).toJPEG(80).toString('base64');
    } catch { return ''; }
  });
  ipcMain.handle('parlor-pin', (_e, key, on) => { parlor.pin(prof().id, key, !!on); send('parlor-updated', null); return { ok: true, state: state() }; });
  ipcMain.handle('parlor-set-version', (_e, key, version) => { parlor.setVersion(key, version); send('parlor-updated', null); return { ok: true, state: state() }; });
  ipcMain.handle('parlor-add-dir', async (_e, dir) => {
    if (!canManage()) return deny('Kids profiles can\'t add music.');
    let dirs = [];
    if (dir) dirs = [dir];
    else {
      const r = await dialog.showOpenDialog(ctx.getWin(), { title: 'Add a music folder', properties: ['openDirectory', 'multiSelections'] });
      if (r.canceled) return { ok: true, state: state() };
      dirs = r.filePaths;
    }
    for (const d of dirs) { try { if (fs.statSync(d).isDirectory()) parlor.addDir(prof().id, d); } catch {} }
    await rescan();
    return { ok: true, state: state() };
  });
  ipcMain.handle('parlor-remove-dir', async (_e, dir) => {
    if (!canManage()) return deny('Kids profiles can\'t change music folders.');
    parlor.removeDir(prof().id, dir);
    await rescan();
    return { ok: true, state: state() };
  });
  ipcMain.handle('parlor-share', (_e, albumKey, toPid, on) => {
    if (!canManage()) return deny('Kids profiles can\'t share music.');
    const album = music.albums.find((a) => a.key === albumKey);
    if (!album || !parlor.canSee(prof().id, album)) return deny('Album not found');
    if (!ctx.profilesList().some((p) => p.id === toPid)) return deny('Profile not found');
    if (parlor.owners(album).includes(toPid)) return deny('That profile already has this album in its own folders.');
    parlor.share(album, toPid, !!on);
    return { ok: true, state: state() };
  });
  // ---- album covers ----------------------------------------------------------------------------------
  // Online: Apple's public iTunes Search (no account needed); only used when there's an internet connection.
  async function searchCovers(a) {
    const term = `${a.various ? '' : a.artist} ${a.title}`.replace(/\s*[\[(].*?[\])]\s*/g, ' ').replace(/\s+-\s+(single|ep)$/i, '').trim();
    const url = `https://itunes.apple.com/search?media=music&entity=album&limit=12&term=${encodeURIComponent(term)}`;
    const r = await fetch(url, { signal: AbortSignal.timeout(12000) });
    if (!r.ok) throw new Error(`The cover search answered ${r.status}`);
    const j = await r.json();
    const norm = (s) => String(s || '').toLowerCase().replace(/\s*[\[(].*?[\])]/g, '').replace(/[^a-z0-9]+/g, ' ').trim();
    const want = norm(a.title), wantArtist = norm(a.artist);
    return (j.results || []).filter((x) => x.artworkUrl100).map((x) => ({
      url: x.artworkUrl100.replace(/\/\d+x\d+bb\./, '/600x600bb.'),
      thumb: x.artworkUrl100,
      album: x.collectionName, artist: x.artistName, year: (x.releaseDate || '').slice(0, 4),
      // how well it matches: same album title and artist first
      score: (norm(x.collectionName) === want ? 4 : norm(x.collectionName).includes(want) || want.includes(norm(x.collectionName)) ? 2 : 0)
        + (norm(x.artistName) === wantArtist ? 3 : norm(x.artistName).includes(wantArtist) ? 1 : 0),
    })).sort((x, y) => y.score - x.score);
  }
  /** Save a cover for an album: as cover.jpg in the album's folder when possible (so it travels with the music),
      otherwise in Screenroom's own folder. */
  async function saveCover(a, bytes, ext) {
    const dir = a.dirs[0];
    const name = `cover.${ext || 'jpg'}`;
    let dest = null;
    try {
      const existing = await folderCover(dir);
      if (!existing || path.basename(existing).toLowerCase().startsWith('cover.')) {
        dest = path.join(dir, name);
        await fs.promises.writeFile(dest, bytes);
        parlor.setCover(a.key, null);
      }
    } catch { dest = null; }
    if (!dest) {
      const artDir = path.join(ctx.dataDir(), 'music-art');
      await fs.promises.mkdir(artDir, { recursive: true });
      dest = path.join(artDir, `${crypto.createHash('sha1').update(a.key).digest('hex').slice(0, 16)}-chosen-${Date.now()}.${ext || 'jpg'}`);
      await fs.promises.writeFile(dest, bytes);
      parlor.setCover(a.key, dest);
    }
    a.art = dest;
    return dest;
  }
  const albumFor = (key) => music.albums.find((x) => x.key === key && parlor.canSee(prof().id, x));
  ipcMain.handle('parlor-cover-search', async (_e, key) => {
    if (!canManage()) return deny('Kids profiles can\'t change covers.');
    const a = albumFor(key);
    if (!a) return deny('Album not found');
    try {
      const found = await searchCovers(a);
      // pictures already in the album folder (e.g. back.jpg, scans) are offered too
      let local = [];
      try { local = (await fs.promises.readdir(a.dirs[0])).filter((n) => /\.(jpe?g|png|webp)$/i.test(n)).map((n) => path.join(a.dirs[0], n)); } catch {}
      return { ok: true, results: found, local };
    } catch (e) {
      let local = [];
      try { local = (await fs.promises.readdir(a.dirs[0])).filter((n) => /\.(jpe?g|png|webp)$/i.test(n)).map((n) => path.join(a.dirs[0], n)); } catch {}
      return { ok: true, results: [], local, offline: true, error: /fetch|ENOTFOUND|EAI_AGAIN|timeout|network/i.test(String(e.message || e)) ? 'No internet connection: covers can only be looked up online.' : e.message };
    }
  });
  // A moving cover: a short looping video put beside the album's songs as cover.<ext> (any old one goes to the
  // bin), or taken away. Videos the window can't play (H.265 / 10-bit) get a playable copy made when it's read.
  ipcMain.handle('parlor-motion-set', async (_e, key, how) => {
    if (!canManage()) return deny('Kids profiles can\'t change covers.');
    const a = albumFor(key);
    if (!a) return deny('Album not found');
    const first = music.tracks[a.tracks[0]];
    if (!first) return deny('Album not found');
    const dir = path.dirname(first.path);
    const { shell } = require('electron');
    const { MOTION_RE } = require('./music');
    const old = () => { try { return fs.readdirSync(dir).filter((n) => !n.startsWith('.') && MOTION_RE.test(n)).map((n) => path.join(dir, n)); } catch { return []; } };
    try {
      if (how === 'remove') {
        for (const f of old()) await shell.trashItem(f).catch(() => fs.promises.unlink(f));
      } else {
        const r = await dialog.showOpenDialog(ctx.getWin(), { title: `Moving cover for ${a.title}`, properties: ['openFile'], filters: [{ name: 'Videos', extensions: ['mp4', 'm4v', 'mov', 'webm'] }] });
        if (r.canceled || !r.filePaths[0]) return { ok: true, cancelled: true, state: state() };
        const src = r.filePaths[0];
        const dest = path.join(dir, `cover${path.extname(src).toLowerCase()}`);
        if (path.resolve(src) !== path.resolve(dest)) {
          for (const f of old()) await shell.trashItem(f).catch(() => fs.promises.unlink(f));
          try { await fs.promises.copyFile(src, dest); } catch { return deny('The album\'s folder can\'t be changed (is it on a read-only drive?)'); }
        }
      }
      await rescan();
      const b = albumFor(key);
      return { ok: true, state: state(), plays: how === 'remove' || !!(b && b.motion), detail: how === 'remove' || (b && b.motion) ? '' : 'its picture format couldn\'t be read or converted' };
    } catch (e) { return deny(e.message); }
  });
  ipcMain.handle('parlor-cover-set', async (_e, key, choice) => {
    if (!canManage()) return deny('Kids profiles can\'t change covers.');
    const a = albumFor(key);
    if (!a) return deny('Album not found');
    try {
      if (choice && choice.url) {
        if (!/^https:\/\/[a-z0-9.-]+\.mzstatic\.com\//i.test(choice.url)) return deny('Unexpected picture address');
        const r = await fetch(choice.url, { signal: AbortSignal.timeout(20000) });
        if (!r.ok) return deny('Could not download that cover');
        await saveCover(a, Buffer.from(await r.arrayBuffer()), 'jpg');
      } else {
        let file = choice && choice.path;
        if (!file) {
          const r = await dialog.showOpenDialog(ctx.getWin(), { title: `Cover for ${a.title}`, properties: ['openFile'], filters: [{ name: 'Pictures', extensions: ['jpg', 'jpeg', 'png', 'webp'] }] });
          if (r.canceled || !r.filePaths[0]) return { ok: true, state: state() };
          file = r.filePaths[0];
        }
        if (!/\.(jpe?g|png|webp)$/i.test(file)) return deny('Pick a JPEG, PNG or WebP picture');
        const ext = path.extname(file).slice(1).toLowerCase().replace('jpeg', 'jpg');
        // a picture already in the album folder: just use it
        if (a.dirs.includes(path.dirname(file))) { parlor.setCover(a.key, file); a.art = file; }
        else await saveCover(a, await fs.promises.readFile(file), ext);
      }
      send('parlor-updated', null);
      return { ok: true, state: state() };
    } catch (e) { return deny(e.message); }
  });
  /** Look up every album without a cover and use the best match (only clear matches). */
  ipcMain.handle('parlor-covers-auto', async () => {
    if (!canManage()) return deny('Kids profiles can\'t change covers.');
    const missing = visibleAlbums().filter((a) => !a.art);
    let found = 0;
    for (const a of missing) {
      try {
        const best = (await searchCovers(a))[0];
        if (best && best.score >= 6) {
          const r = await fetch(best.url, { signal: AbortSignal.timeout(20000) });
          if (r.ok) { await saveCover(a, Buffer.from(await r.arrayBuffer()), 'jpg'); found++; }
        }
      } catch (e) {
        if (!found) return deny('No internet connection: covers can only be looked up online.');
        break;
      }
      send('scan-progress', { done: missing.indexOf(a) + 1, total: missing.length, covers: true });
    }
    send('parlor-updated', null);
    return { ok: true, found, missing: missing.length, state: state() };
  });

  ipcMain.handle('playlist-create', (_e, name, trackIds, opts) => {
    const ok = visibleTrackIds();
    const r = parlor.createPlaylist(prof().id, name, (trackIds || []).filter((id) => ok.has(id)), opts || {});
    return r.ok ? { ...r, state: state() } : r;
  });
  ipcMain.handle('playlist-update', (_e, id, patch) => {
    const ok = visibleTrackIds();
    const p = { ...(patch || {}) };
    if (Array.isArray(p.add)) p.add = p.add.filter((t) => ok.has(t));
    if (Array.isArray(p.tracks)) p.tracks = p.tracks.filter((t) => ok.has(t));
    const r = parlor.updatePlaylist(prof().id, id, p);
    return r.ok ? { ...r, state: state() } : r;
  });
  ipcMain.handle('playlist-delete', (_e, id) => ({ ...parlor.deletePlaylist(prof().id, id), state: state() }));

  ipcMain.handle('music-play', (_e, { trackIds, start, context }) => playList(trackIds, start, context));
  async function playList(trackIds, start, context) {
    const ok = visibleTrackIds();
    const list = (trackIds || []).filter((id) => ok.has(id)).map(trackFor).filter(Boolean);
    if (!list.length) return deny('Nothing to play.');
    // (a Sonos room can play while a film is on the TV; the box's own player can't)
    if (ctx.isMoviePlaying() && !speaker) return deny('A film is playing.');
    try {
      if (speaker) { await speaker.play(list, start || 0, { context }); return { ok: true }; }
      const sound = ctx.sound ? await ctx.sound() : await ctx.soundDevice(); // (all the sound settings: surround, passthrough …)
      await getPlayer().play(list, start || 0, { device: sound, context });
      return { ok: true };
    } catch (e) { return deny(e.message); }
  }
  ipcMain.handle('music-cmd', async (_e, cmd, arg) => {
    const p = active();
    if (!p) return { ok: false };
    if (cmd === 'toggle') await p.toggle();
    else if (cmd === 'pause') await p.pause();
    else if (cmd === 'next') await p.next();
    else if (cmd === 'prev') await p.prev();
    else if (cmd === 'seek') await p.seek(Number(arg) || 0);
    else if (cmd === 'volume') await p.volume(Number(arg));
    else if (cmd === 'volup') await p.volume(p.snapshot().volume + 5);
    else if (cmd === 'voldown') await p.volume(p.snapshot().volume - 5);
    else if (cmd === 'mute') await (p === speaker ? p.mute() : p.send(['cycle', 'mute']));
    else if (cmd === 'jump') await p.jump(Number(arg));
    else if (cmd === 'shuffle') await p.toggleShuffle();
    else if (cmd === 'repeat') await p.cycleRepeat();
    else if (cmd === 'stop') await p.stop();
    else if (cmd === 'clear') await p.clearQueue();
    else if (cmd === 'enqueue') {
      const ok = visibleTrackIds();
      const list = ((arg && arg.trackIds) || []).filter((id) => ok.has(id)).map(trackFor).filter(Boolean);
      await p.enqueue(list, !!(arg && arg.next));
    }
    return { ok: true, player: publicPlayer(p.snapshot()) };
  });

  // ---- Settings → Free up space: albums stored on this computer (not on a USB drive) ----------------------
  const driveMounts = () => ctx.drives().map((d) => d.mount);
  const onDrive = (p) => driveMounts().some((m) => p === m || under(p, m));
  const musicRoots = () => parlor.allDirs().filter((d) => !onDrive(d));
  function deletableAlbums() {
    const roots = musicRoots();
    const out = [];
    for (const a of music.albums) {
      const files = everyTrack(a).map((id) => music.tracks[id]).filter((t) => t && roots.some((r) => under(t.path, r)));
      if (!files.length) continue;
      out.push({ key: a.key, title: a.title, artist: a.artist, year: a.year, count: files.length, size: files.reduce((n, t) => n + (t.size || 0), 0) });
    }
    return out;
  }
  async function deleteAlbums(keys) {
    const want = new Set(keys || []);
    const roots = musicRoots();
    const files = [];
    for (const a of music.albums) if (want.has(a.key)) for (const id of everyTrack(a)) { const t = music.tracks[id]; if (t) files.push(t.path); }
    if (!files.length) return { removed: 0, freed: 0 };
    // the song that's playing can't be deleted out from under the player
    if (player && player.queue.some((q) => files.includes(q.path))) await player.stop(true).catch(() => {});
    if (speaker && speaker.queue.some((q) => files.includes(q.path))) await speaker.stop().catch(() => {});
    const r = await removeMedia(files, roots);
    await rescan();
    return r;
  }

  return {
    rescan,
    /** A folder for the current profile (Parlor's first run: the Music folder). */
    addFolder: (dir) => { try { if (fs.statSync(dir).isDirectory()) parlor.addDir(prof().id, dir); } catch {} },
    deletableAlbums,
    deleteAlbums,
    /** The sound output changed (a Bluetooth speaker connected or went away): move the playing music over. */
    switchDevice: (dev) => {
      if (!player || !player.proc) return;
      player.device = dev || '';
      player.send(['set_property', 'audio-device', dev || 'auto']).catch(() => {});
    },
    /** Where music copied from a drive goes for this profile: its own music folder on this computer, or a new
        Music/<name> folder (added to its music folders). null for kids profiles. */
    musicDestination: () => {
      const p = prof();
      if (p.kids) return null;
      const mounts = ctx.drives().map((d) => d.mount);
      const onDrive = (d) => mounts.some((m) => d === m || d.startsWith(m + path.sep));
      const local = parlor.of(p.id).dirs.find((d) => !onDrive(d));
      if (local) return local;
      const safe = String(p.name || 'Music').replace(/[\\/:*?"<>|\u0000-\u001f]/g, '').trim() || 'Music';
      const dir = path.join(os.homedir(), 'Music', safe);
      fs.mkdirSync(dir, { recursive: true });
      parlor.addDir(p.id, dir);
      return dir;
    },
    /** A film is starting: pause the music. (On the TV box the sound device can only be used by one player at a
        time, so the music player closes completely.) */
    pause: () => {
      if (player) (ctx.exclusiveAudio && ctx.exclusiveAudio() ? player.stop(true) : player.pause()).catch(() => {});
      if (speaker) speaker.pause().catch(() => {});
    },
    /** Another profile: their music, not this one's. */
    profileChanged: () => { if (player) player.stop().catch(() => {}); if (speaker) speaker.stop().catch(() => {}); send('parlor-updated', null); },
    forget: (pid) => parlor.forget(pid),
    quit: () => { if (player) player.stop(true).catch(() => {}); if (speaker) speaker.release(true).catch(() => {}); },
    // phone remote: play / pause / skip
    command: (cmd) => {
      const p = active();
      if (!p) return false;
      if (cmd === 'toggle') p.toggle(); else if (cmd === 'next') p.next(); else if (cmd === 'prev') p.prev();
      else if (cmd === 'volup') p.volume(p.snapshot().volume + 5); else if (cmd === 'voldown') p.volume(p.snapshot().volume - 5);
      return true;
    },
    nowPlaying: () => (active() ? publicPlayer(active().snapshot()) : null),
    voice: voiceApi(),
  };

  // ---- voice control (lib/voice.js): the same music, the same players ------------------------------------------
  function voiceApi() {
    let ducked = null; // { p, volume }
    return {
      /** What can be asked for, for the current profile. */
      library() {
        const albums = visibleAlbums();
        const tracks = [];
        const artists = new Set();
        for (const a of albums) {
          if (a.artist && !a.various) artists.add(a.artist);
          for (const id of a.tracks) { const t = music.tracks[id]; if (t) { tracks.push({ id, title: t.title, artist: t.artist, albumKey: a.key }); if (t.artist && t.artist !== a.artist) artists.add(t.artist); } }
        }
        return { albums: albums.map((a) => ({ key: a.key, title: a.title, artist: a.artist, tracks: a.tracks })), tracks, artists: [...artists],
          playlists: parlor.playlists(prof().id).map((pl) => ({ id: pl.id, name: pl.name, tracks: pl.tracks })),
          pinned: parlor.of(prof().id).pinned, recent: parlor.of(prof().id).recent };
      },
      async rooms() {
        try { const hub = sonosHub(); const list = hub.rooms.length ? hub.rooms : await hub.findRooms(); return list.map((r) => ({ id: r.id, name: r.name })); } catch { return []; }
      },
      /** (looked for again now and then, so a speaker that's been added or renamed is known) */
      refreshRooms() { try { return sonosHub().findRooms().catch(() => {}); } catch { return Promise.resolve(); }
      },
      speaker: () => (speaker ? { id: speaker.room.id, name: speaker.room.name } : null),
      /** Play these songs: in a Sonos room (id), on the TV (''), or wherever music is playing now (undefined). */
      async play(trackIds, start, { room, shuffle, queue } = {}) {
        if (queue && active()) { const ok = visibleTrackIds(); await active().enqueue(trackIds.filter((id) => ok.has(id)).map(trackFor).filter(Boolean), false); return { ok: true }; }
        if (room !== undefined) {
          const r = await useRoom(room || '');
          if (!r.ok) return r;
        }
        let ids = trackIds;
        if (shuffle) { ids = ids.slice(); for (let i = ids.length - 1; i > 0; i--) { const j = Math.floor(Math.random() * (i + 1)); [ids[i], ids[j]] = [ids[j], ids[i]]; } start = 0; }
        const r = await playList(ids, start || 0, null);
        if (r.ok) send('voice-music', null); // (the window opens Now Playing)
        return r;
      },
      moveTo: (room) => useRoom(room || ''),
      playing: () => { const p = active(); const s = p && p.snapshot(); return !!(s && s.playing && !s.paused); },
      track: () => { const p = active(); const s = p && p.snapshot(); return s && s.track ? { title: s.track.title, artist: s.track.artist, album: s.track.album, where: speaker ? speaker.room.name : 'the TV' } : null; },
      async cmd(cmd, arg) {
        const p = active();
        if (!p) return false;
        const s = p.snapshot();
        if (cmd === 'pause') { if (s.playing && !s.paused) await p.pause(); }
        else if (cmd === 'resume') { if (s.paused || !s.playing) await p.toggle(); }
        else if (cmd === 'stop') await p.pause();
        else if (cmd === 'next') await p.next();
        else if (cmd === 'prev') await p.prev();
        else if (cmd === 'volume') await p.volume(Math.max(0, Math.min(100, arg.to != null ? arg.to : (ducked && ducked.p === p ? ducked.volume : s.volume) + arg.by)));
        else if (cmd === 'mute') { if (p === speaker) { if (!!p.link.muted !== arg) await p.mute(); } else await p.send(['set_property', 'mute', arg ? 'yes' : 'no']); }
        else if (cmd === 'shuffle') { if (!!s.shuffle !== arg) await p.toggleShuffle(); }
        else if (cmd === 'seek') await p.seek(Math.max(0, (s.pos || 0) + arg));
        else return false;
        return true;
      },
      /** Turned down while a request is being listened to (so it's heard), and back up after. */
      async duck(on) {
        try {
          if (on) {
            const p = active(); const s = p && p.snapshot();
            if (!p || ducked || !s.playing || s.paused) return;
            ducked = { p, volume: s.volume };
            await p.volume(Math.max(3, Math.round(s.volume * 0.35)));
          } else if (ducked) {
            const d = ducked; ducked = null;
            await d.p.volume(d.volume);
          }
        } catch {}
      },
      unduckedVolume: () => (ducked ? ducked.volume : null),
    };
  }
}

module.exports = { setupParlor };
