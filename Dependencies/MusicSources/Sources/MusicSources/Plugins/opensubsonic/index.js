// Navidrome and other servers that speak the Subsonic API, with the
// OpenSubsonic additions where a server has them.

const PAGE = 500;

function fail(code, message) {
  const e = new Error(message);
  e.code = code;
  return e;
}

function address(method, params = {}) {
  const typed = host.setting("server").trim().replace(/\/+$/, "");
  const user = host.setting("username");
  if (!typed || !user) throw fail("setup", "missing server or user name");
  const salt = host.crypto.randomHex(8);
  const query = new URLSearchParams({
    u: user, t: host.crypto.md5(host.setting("password") + salt), s: salt, v: "1.16.1", c: "Muci", f: "json",
  });
  for (const [key, value] of Object.entries(params)) {
    if (value !== undefined && value !== null) query.append(key, value);
  }
  return `${/^https?:\/\//i.test(typed) ? typed : "http://" + typed}/rest/${method}?${query}`;
}

async function call(method, params) {
  const response = await fetch(address(method, params));
  if (response.status >= 500 || response.status === 429) throw fail("unreachable", `HTTP ${response.status}`);
  let body;
  try { body = (await response.json())["subsonic-response"]; } catch {}
  if (!body) throw fail("setup", `not a Subsonic server (HTTP ${response.status})`);
  if (body.status !== "ok") {
    const { code, message = "" } = body.error || {};
    // 40-44: the account; 50: not permitted; 70: not found.
    throw fail(code >= 40 && code <= 44 ? "signIn" : code === 50 || code === 70 ? "unavailable" : "failed", message);
  }
  return body;
}

const list = (x) => Array.isArray(x) ? x : x ? [x] : [];
const known = (x) => x || undefined;

function artists(x) {
  const many = list(x.artists).filter((a) => a.name);
  if (many.length) return many.map((a) => ({ id: known(a.id), name: a.name }));
  return x.artist ? [{ id: known(x.artistId), name: x.artist }] : [];
}

const track = (s) => ({
  id: String(s.id),
  name: s.title || "",
  artists: artists(s),
  album: s.album ? {
    id: known(s.albumId), name: s.album,
    artists: list(s.albumArtists).filter((a) => a.name).map((a) => ({ id: known(a.id), name: a.name })),
  } : undefined,
  duration: Math.round((s.duration || 0) * 1000),
  trackNumber: known(s.track), discNumber: known(s.discNumber), year: known(s.year), genre: known(s.genre),
  type: known(s.suffix), size: known(s.size), bitRate: known(s.bitRate), sampleRate: known(s.samplingRate),
  bitDepth: known(s.bitDepth), channels: known(s.channelCount),
  artwork: known(s.coverArt), liked: !!s.starred, plays: s.playCount || 0,
  isrc: list(s.isrc), musicBrainzID: known(s.musicBrainzId),
});

const album = (a) => ({
  id: String(a.id), name: a.name || "", artists: artists(a),
  artwork: known(a.coverArt), year: known(a.year), trackCount: a.songCount,
});

const artist = (a) => ({ id: String(a.id), name: a.name || "", artwork: known(a.coverArt) });

const playlistInfo = (p) => ({
  id: String(p.id), name: p.name || "", description: known(p.comment), artwork: known(p.coverArt), trackCount: p.songCount || 0,
  // `readonly` is OpenSubsonic; otherwise only the owner may change a list.
  editable: p.readonly === undefined ? !p.owner || p.owner === host.setting("username") : !p.readonly,
});

const FIELDS = { tracks: ["song", track], albums: ["album", album], artists: ["artist", artist] };

async function find(query, kind, offset, size) {
  if (!FIELDS[kind]) return {};
  const [field, read] = FIELDS[kind];
  const params = { query, songCount: 0, albumCount: 0, artistCount: 0 };
  params[field + "Count"] = size;
  params[field + "Offset"] = offset;
  const found = list(((await call("search3", params)).searchResult3 || {})[field]);
  return { [kind]: found.map(read), more: found.length >= size };
}

export async function testConnection() {
  const r = await call("ping");
  return [r.type || "Subsonic", r.serverVersion || r.version].join(" ");
}

// An empty query lists everything.
export const library = ({ kind, offset }) =>
  kind === "playlists" ? playlists().then((all) => ({ playlists: all })) : find("", kind, offset, PAGE);

export const search = ({ query, kind, offset }) => find(query, kind, offset, 50);

export function stream({ id, quality }) {
  if (quality === "original") return { url: address("stream", { id, format: "raw" }) };
  return { url: address("stream", { id, format: "mp3", maxBitRate: quality === "high" ? 320 : 128 }), type: "mp3" };
}

export const artwork = ({ id, size }) => ({ url: address("getCoverArt", { id, size }) });

export async function lyrics({ id }) {
  const all = list(((await call("getLyricsBySongId", { id })).lyricsList || {}).structuredLyrics);
  const best = all.find((l) => l.synced) || all[0];
  if (!best) return {};
  // A positive offset shows the lines earlier.
  const shift = best.offset || 0;
  return {
    synced: !!best.synced,
    lines: list(best.line).map((l) => ({ start: Math.max(0, (l.start || 0) - shift), text: l.value || "" })),
  };
}

export const playlists = async () => list((await call("getPlaylists")).playlists?.playlist).map(playlistInfo);

export async function playlist({ id }) {
  const p = (await call("getPlaylist", { id })).playlist;
  return { ...playlistInfo(p), tracks: list(p.entry).map(track) };
}

export async function liked() {
  return { tracks: list((await call("getStarred2")).starred2?.song).map(track), more: false };
}

export const like = async ({ id, on }) => { await call(on ? "star" : "unstar", { id }); };

export const played = async ({ id, at }) => { await call("scrobble", { id, time: at, submission: true }); };
