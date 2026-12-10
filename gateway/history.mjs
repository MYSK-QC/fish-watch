import { randomUUID } from 'node:crypto';
import { readFile, rename, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { voiceMetadata } from './voice.mjs';
import { imageMetadata, imageWire } from './image.mjs';

export const uuid = /^[\da-f]{8}(?:-[\da-f]{4}){3}-[\da-f]{12}$/i;

export async function createHistory(config, { routes, devices, dir }) {
  if (config == null) return null;
  if (!Array.isArray(config) || config.length === 0) throw new Error('Invalid history config');
  const byModel = new Map();
  const byId = new Map();
  for (const entry of config) {
    const id = typeof entry?.id === 'string' && uuid.test(entry.id) ? entry.id.toLowerCase() : '';
    if (!id || byId.has(id) || !routes.has(entry.model) || byModel.has(entry.model) ||
        !Array.isArray(entry.deviceIds) || !entry.deviceIds.length ||
        entry.deviceIds.some(value => !devices.some(device => device.id === value))) {
      throw new Error('Invalid history conversation');
    }
    const thread = { id, model: entry.model, readers: new Set(entry.deviceIds) };
    byId.set(id, thread);
    byModel.set(entry.model, thread);
  }
  const file = join(dir, 'shared-history.json');
  let rows = [];
  try {
    rows = JSON.parse(await readFile(file, 'utf8'));
    if (!Array.isArray(rows) || rows.some((r, i) => r.cursor !== i + 1 ||
        !uuid.test(r.id) || !uuid.test(r.thread_id) || !['user', 'assistant'].includes(r.role) ||
        typeof r.model !== 'string' || typeof r.text !== 'string' ||
        !Array.isArray(r.recipient_ids) || !Number.isFinite(r.at_ms))) throw new Error('Invalid shared history');
    for (const row of rows) {
      if (byId.has(row.thread_id) && byId.get(row.thread_id).model !== row.model) {
        throw new Error('Do not reuse a history ID for another model');
      }
    }
  } catch (error) {
    if (error.code !== 'ENOENT') throw error;
  }
  const visible = (row, thread, device) => row.thread_id === thread.id && row.recipient_ids.includes(device);
  const wire = ({ id, cursor, role, text, at_ms, proactive, voice, image }) => ({
    id, cursor, role, text, at_ms, proactive: !!proactive,
    ...(voiceMetadata(voice) ? { voice: { format: voice.format, bytes: voice.bytes, duration_ms: voice.duration_ms } } : {}),
    ...(imageMetadata(image) ? { image: imageWire(image) } : {}),
  });
  const completed = new Map();
  const proactiveIds = new Set();
  const keyFor = (thread, id) => JSON.stringify([thread.id, id.toLowerCase()]);
  for (const row of rows) {
    if (row.proactive) proactiveIds.add(keyFor({ id: row.thread_id }, row.id));
    if (row.reply_to) completed.set(keyFor({ id: row.thread_id }, row.reply_to), row);
  }
  let queue = Promise.resolve();

  function commit(makeRows) {
    const op = queue.then(async () => {
      const appended = makeRows();
      if (!appended.length) return [];
      const fresh = appended.map((row, offset) => ({ ...row, cursor: rows.length + offset + 1 }));
      const next = rows.concat(fresh);
      const temporary = file + '.' + randomUUID() + '.tmp';
      try {
        await writeFile(temporary, JSON.stringify(next), { mode: 0o600 });
        await rename(temporary, file);
      } finally {
        await rm(temporary, { force: true });
      }
      rows = next;
      for (const row of fresh) {
        if (row.reply_to) completed.set(keyFor({ id: row.thread_id }, row.reply_to), row);
        if (row.proactive) proactiveIds.add(keyFor({ id: row.thread_id }, row.id));
      }
      return fresh;
    });
    queue = op.catch(() => {});
    return op;
  }

  function appendProactive(events) {
    return commit(() => events.flatMap(event => {
      const thread = byModel.get(event.model);
      if (!thread || proactiveIds.has(keyFor(thread, event.msg_id))) return [];
      const audience = event.recipient_ids.filter(id => thread.readers.has(id));
      if (!audience.length) return [];
      return [{ id: event.msg_id, thread_id: thread.id, model: thread.model, role: 'assistant',
        text: event.text, at_ms: event.at_ms, recipient_ids: audience, proactive: true,
        ...(voiceMetadata(event.voice) ? { voice: event.voice } : {}),
        ...(imageMetadata(event.image) ? { image: event.image } : {}) }];
    }));
  }

  function appendReply(thread, clientId, text, answer, at) {
    const fields = { thread_id: thread.id, model: thread.model, at_ms: at, recipient_ids: [...thread.readers] };
    return commit(() => [
      { ...fields, id: clientId.toLowerCase(), role: 'user', text },
      { ...fields, id: randomUUID(), role: 'assistant', text: answer, reply_to: clientId.toLowerCase() },
    ]);
  }

  function page(thread, device, after) {
    const page = rows.filter(row => row.cursor > after && visible(row, thread, device)).slice(0, 41);
    return { thread_id: thread.id, messages: page.slice(0, 40).map(wire), has_more: page.length > 40 };
  }

  return { byModel, byId, appendProactive, appendReply, page, visible, wire, keyFor,
    voiceFor: (thread, id, device) => rows.find(r => r.id === id && r.proactive && visible(r, thread, device))?.voice,
    imageFor: (thread, id, device) => rows.find(r => r.id === id && r.proactive && visible(r, thread, device))?.image,
    completed: (thread, id) => completed.get(keyFor(thread, id)) };
}
