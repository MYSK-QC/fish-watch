import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import { readFile, writeFile, rename, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { join } from 'node:path';
import { maxVoiceBytes, parseVoice } from './voice.mjs';
import { imageInput, maxImageInput } from './image.mjs';

const bufferOf = value => createHash('sha256').update(value).digest();
const bearerOf = req => /^Bearer ([^\s]{1,256})$/i.exec(req.headers.authorization ?? '')?.[1];
const uuid = /^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i;
const perRouteLimit = 500;
const minute = 60_000;

export async function createProactiveInbox(config, { routes, devices, dir, now, onStored, voiceStore, imageStore, acceptsAttachment = () => false }) {
  if (config == null) return null;
  if (!Array.isArray(config) || config.length === 0) throw new Error('Invalid proactive routes');
  const writers = [];
  const byRoute = new Map();
  for (const entry of config) {
    if (!routes.has(entry?.model) || byRoute.has(entry.model)
      || !/^[\da-f]{64}$/i.test(entry.writerTokenHash)
      || !Array.isArray(entry.deviceIds) || entry.deviceIds.length === 0
      || entry.deviceIds.some(id => !devices.some(d => d.id === id))) {
      throw new Error('Invalid proactive route config');
    }
    const hash = Buffer.from(entry.writerTokenHash, 'hex');
    if ([...devices, ...writers].some(other => timingSafeEqual(hash, other.hash))) {
      throw new Error('Proactive writer token must be distinct');
    }
    const writer = { model: entry.model, hash, readers: new Set(entry.deviceIds), voice: entry.voice === true, image: entry.image === true };
    writers.push(writer);
    byRoute.set(writer.model, writer);
  }

  const path = join(dir, 'proactive-inbox.json');
  let rows = [];
  try {
    rows = JSON.parse(await readFile(path, 'utf8'));
    if (!Array.isArray(rows) || rows.some((row, i) => !Number.isSafeInteger(row.cursor) ||
      row.cursor <= (rows[i - 1]?.cursor ?? 0) || !uuid.test(row.msg_id) ||
      !uuid.test(row.event_id) || typeof row.model !== 'string' || typeof row.text !== 'string' ||
      !Number.isFinite(row.at_ms) || !Array.isArray(row.recipient_ids))) throw new Error('Invalid inbox file');
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  let pending = Promise.resolve();
  const reads = new Map();
  function limited(map, key, max) {
    const at = now();
    const list = (map.get(key) ?? []).filter(value => value > at - minute);
    if (list.length >= max) return true;
    list.push(at);
    map.set(key, list);
    return false;
  }
  const writes = new Map();
  function append(writer, eventId, text, recipientIds, voice, image) {
    const op = pending.then(async () => {
      const old = rows.find(r => r.model === writer.model && r.event_id === eventId);
      if (old) return old.text === text && old.voice?.sha256 === voice?.meta.sha256 && old.image?.source === image?.source
        ? { status: 200, row: old } : { status: 409 };
      if (voice && !await voiceStore.save(voice)) return { status: 507 };
      const saved = image && await imageStore.save(image);
      if (saved && !saved.meta) return { status: saved.status };
      const row = {
        cursor: (rows.at(-1)?.cursor ?? 0) + 1, msg_id: randomUUID(), event_id: eventId,
        model: writer.model, text, at_ms: now(), recipient_ids: recipientIds,
        ...(voice ? { voice: voice.meta } : {}),
        ...(saved ? { image: saved.meta } : {}),
      };
      const excess = rows.filter(r => r.model === row.model).length + 1 - perRouteLimit;
      let removed = 0;
      const next = rows.filter(r => {
        if (r.model !== row.model || removed >= excess) return true;
        removed++;
        return false;
      }).concat(row);
      const tmp = path + '.' + randomUUID() + '.tmp';
      try {
        await writeFile(tmp, JSON.stringify(next), { encoding: 'utf8', mode: 0o600 });
        await rename(tmp, path);
      } finally {
        await rm(tmp, { force: true });
      }
      rows = next;
      return { status: 201, row };
    });
    pending = op.catch(() => {});
    return op;
  }

  const send = (res, status, body) => {
    res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(JSON.stringify(body));
  };
  function page(req, res, url, device) {
    const model = url.searchParams.get('model');
    const writer = byRoute.get(model);
    if (!writer || !writer.readers.has(device.id)) return send(res, 404, { error: 'Unknown inbox' });
    if (limited(reads, device.id, 60)) return send(res, 429, { error: 'Inbox rate limit exceeded' });
    const raw = url.searchParams.get('after') ?? '0';
    const after = Number(raw);
    if (!/^\d{1,16}$/.test(raw) || !Number.isSafeInteger(after)) return send(res, 400, { error: 'Invalid inbox cursor' });
    const visible = rows.filter(r => r.model === model && r.recipient_ids.includes(device.id));
    const candidates = visible.filter(r => r.cursor > after).slice(0, 50);
    const messages = candidates.map(({ msg_id, cursor, text, at_ms, voice, image }) => ({ msg_id, cursor, text, at_ms, ...(voice ? { voice } : {}), ...(image ? { image } : {}) }));
    return send(res, 200, { messages });
  }
  const receiver = createServer(async (req, res) => {
    try {
      const withVoice = req.url === '/internal/proactive-voice';
      const withImage = req.url === '/internal/proactive-image';
      if (req.method !== 'POST' || (!withVoice && !withImage && req.url !== '/internal/proactive')) return send(res, 404, { error: 'Unknown endpoint' });
      const bearer = bearerOf(req);
      const hash = bearer && bufferOf(bearer);
      const writer = hash && writers.find(entry => timingSafeEqual(entry.hash, hash));
      if (!writer) return send(res, 401, { error: 'Invalid writer token' });
      if (withVoice && (!writer.voice || !voiceStore || !acceptsAttachment(writer.model, writer.readers))) {
        req.resume();
        return send(res, 404, { error: 'Voice is not configured for this route' });
      }
      if (withImage && (!writer.image || !imageStore || !acceptsAttachment(writer.model, writer.readers))) {
        req.resume();
        return send(res, 404, { error: 'Image is not configured for this route' });
      }
      if (limited(writes, writer.model, 24)) return send(res, 429, { error: 'Writer rate limit exceeded' });
      const maxBody = Math.ceil((withImage ? maxImageInput : withVoice ? maxVoiceBytes : 0) / 3) * 4 + 8192;
      let chunks = [], length = 0;
      for await (const chunk of req.iterator({ destroyOnReturn: false })) {
        length += chunk.length;
        if (length > maxBody) {
          req.resume();
          return send(res, 413, { error: 'Payload too large' });
        }
        chunks.push(chunk);
      }
      let body;
      try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
      catch { return send(res, 400, { error: 'Expected JSON' }); }
      const text = typeof body?.text === 'string' ? body.text.trim() : '';
      const attachmentKey = withVoice ? 'audio' : withImage ? 'image' : null;
      if (typeof body?.event_id !== 'string' || !uuid.test(body.event_id) ||
          !text || text.length > 1000 || Object.keys(body).some(k => k !== 'text' && k !== 'event_id' && k !== attachmentKey)) {
        return send(res, 400, { error: 'Invalid proactive event' });
      }
      const voice = withVoice ? parseVoice(body.audio) : null;
      if (withVoice && !voice) return send(res, 415, { error: 'Expected a short MP3 or PCM WAV' });
      const image = withImage ? imageInput(body.image) : null;
      if (withImage && !image) return send(res, 415, { error: 'Expected one JPG or PNG (max 4 MiB)' });
      const { status, row } = await append(writer, body.event_id.toLowerCase(), text, [...writer.readers], voice, image);
      if (row) await onStored?.(row);
      return send(res, status, row ? { accepted: true, msg_id: row.msg_id } : { error: status === 507 ? 'Attachment storage is full' : status === 415 ? 'Cannot decode image' : 'Event ID already used' });
    } catch {
      return send(res, 500, { error: 'Inbox unavailable' });
    }
  });
  return { receiver, page, existing: () => rows.slice() };
}
