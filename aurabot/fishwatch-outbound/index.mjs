import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { open } from 'node:fs/promises';
import { extname } from 'node:path';

const def = JSON.parse(readFileSync(new URL('./module.json', import.meta.url), 'utf8'));
const receiverURL = 'http://127.0.0.1:18101/internal/proactive';

// The writer token identifies the fish at the gateway; no model or recipient
// may be chosen by generated text or passed in the request.
const tryTextFallback = new Set([404, 405, 413, 415, 507]);

async function readClip(file) {
  const format = typeof file === 'string' ? extname(file).slice(1).toLowerCase() : '';
  if (format !== 'wav' && format !== 'mp3') return null;
  const handle = await open(file, 'r');
  try {
    const st = await handle.stat();
    if (!st.isFile() || st.size <= 0 || st.size > 1024 * 1024) return null;
    const bytes = Buffer.alloc(st.size + 1);
    let count = 0;
    while (count < bytes.length) {
      const r = await handle.read(bytes, count, bytes.length - count, count);
      if (!r.bytesRead) break;
      count += r.bytesRead;
    }
    if (count !== st.size) return null;
    return { format, base64: bytes.subarray(0, count).toString('base64') };
  } finally { await handle.close(); }
}

async function readImage(file) {
  const ext = typeof file === 'string' ? extname(file).slice(1).toLowerCase() : '';
  const format = ext === 'jpeg' ? 'jpg' : ext;
  if (format !== 'jpg' && format !== 'png') return null;
  const handle = await open(file, 'r');
  try {
    const st = await handle.stat();
    if (!st.isFile() || st.size <= 0 || st.size > 4 * 1024 * 1024) return null;
    const bytes = Buffer.alloc(st.size + 1);
    let count = 0;
    while (count < bytes.length) {
      const r = await handle.read(bytes, count, bytes.length - count, count);
      if (!r.bytesRead) break;
      count += r.bytesRead;
    }
    if (count !== st.size) return null;
    return { format, base64: bytes.subarray(0, count).toString('base64') };
  } finally { await handle.close(); }
}

async function sendEnvelope({ fetchImpl, token, url, envelope }) {
  for (let attempt = 0; attempt < 2; attempt++) {
    let response;
    try {
      response = await fetchImpl(url, {
        method: 'POST',
        redirect: 'error',
        headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
        body: JSON.stringify(envelope),
        signal: AbortSignal.timeout(10000),
      });
    } catch { continue; }
    if (response.status >= 500) {
      await response.body?.cancel().catch(() => {});
      continue;
    }
    if (!response.ok) return null;
    try {
      const record = await response.json();
      if (record.accepted !== true || typeof record.msg_id !== 'string') continue;
      return record;
    } catch {}
  }
  return null;
}

export function createDispatcher({ fetchImpl = fetch, getToken, remember, getVoice, onHistoryError = () => {} }) {
  return async ({ text, eventId = randomUUID() } = {}) => {
    const token = getToken();
    const body = typeof text === 'string' ? text.trim() : '';
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{24,256}$/.test(token) || !body || body.length > 1000) {
      return { ok: false };
    }
    // Keep the same event ID and the same synthesized bytes on ambiguous retries.
    // Fall back to text only for an explicit rejection that happened before enqueue.
    let clip = null;
    if (getVoice && body.length <= 220) {
      try { clip = await getVoice(body); } catch {}
    }
    const envelope = { event_id: eventId, text: body };
    for (let attempt = 0; attempt < 2; attempt++) {
      let response;
      try {
        response = await fetchImpl(clip ? receiverURL + '-voice' : receiverURL, {
          method: 'POST',
          redirect: 'error',
          headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
          body: JSON.stringify(clip ? { ...envelope, audio: clip } : envelope),
          signal: AbortSignal.timeout(3000),
        });
      } catch {
        continue; // The same ID makes an ambiguous retry safe.
      }
      if (clip && tryTextFallback.has(response.status)) {
        await response.body?.cancel().catch(() => {});
        clip = null;
        attempt = -1; // The next two attempts use just the text envelope.
        continue;
      }
      if (response.status >= 500) {
        await response.body?.cancel().catch(() => {});
        continue;
      }
      if (!response.ok) return { ok: false };
      try {
        const record = await response.json();
        if (record.accepted !== true || typeof record.msg_id !== 'string') continue;
        try { await remember?.({ id: record.msg_id, text: body }); }
        catch { onHistoryError(); } // Already enqueued: never report a delivery failure.
        return { ok: true };
      } catch {
        // If the reply was truncated, repeat only with the same event ID.
      }
    }
    return { ok: false };
  };
}

export function createImageDispatcher({ fetchImpl = fetch, getToken, remember, onHistoryError = () => {} }) {
  return async ({ file, text, eventId = randomUUID() } = {}) => {
    const token = getToken();
    const body = typeof text === 'string' ? text.trim() : '';
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{24,256}$/.test(token) || !body || body.length > 1000) {
      return { ok: false };
    }
    let image;
    try { image = await readImage(file); } catch { image = null; }
    if (!image) return { ok: false };
    const record = await sendEnvelope({
      fetchImpl, token, url: receiverURL + '-image',
      envelope: { event_id: eventId, text: body, image },
    });
    if (!record) return { ok: false };
    try { await remember?.({ id: record.msg_id, text: body }); } catch { onHistoryError(); }
    return { ok: true };
  };
}

export function setup(api) {
  let speaking = false;
  const deliver = createDispatcher({
    getToken: () => process.env.FISHWATCH_WRITER_TOKEN,
    getVoice: async text => {
      if (speaking || api.config().ext?.['fishwatch-outbound']?.voiceForPurpose !== true) return null;
      const voice = api.use('voice');
      if (typeof voice?.speak !== 'function') return null;
      speaking = true;
      try {
        // The built-in Aurabot voice service returns a file without contacting QQ.
        const result = await voice.speak(text);
        return await readClip(result?.file);
      } catch { return null; }
      finally { speaking = false; }
    },
    remember: row => api.use('watchapi')?.rememberProactive?.(row),
    onHistoryError: () => api.log.warn('FishWatch 已收件，手表对话上下文未保存'),
  });

  const deliverImage = createImageDispatcher({
    getToken: () => process.env.FISHWATCH_WRITER_TOKEN,
    remember: row => api.use('watchapi')?.rememberProactive?.(row),
    onHistoryError: () => api.log.warn('FishWatch 已收件，手表对话上下文未保存'),
  });

  const sendTool = api.defineTool({
    name: 'fishwatch_send',
    description: '给主人的 FishWatch 手表发一条消息（不经过 QQ）',
    properties: { text: { type: 'string', description: '要发的一句话，150 字以内' } },
    required: ['text'],
    execute: async ({ text }) => {
      const r = await deliver({ text });
      return r.ok ? { ok: true, message: '已发到鱼信' } : { ok: false, message: '发送失败' };
    },
  });

  const sendImageTool = api.defineTool({
    name: 'fishwatch_send_image',
    description: '把本机的一张图片发到主人的 FishWatch 手表（jpg 或 png，4MB 以内）',
    properties: {
      path: { type: 'string', description: '图片在本机的绝对路径' },
      text: { type: 'string', description: '配一句话，说明这张图是什么，150 字以内' },
    },
    required: ['path', 'text'],
    execute: async ({ path, text }) => {
      const r = await deliverImage({ file: path, text });
      return r.ok ? { ok: true, message: '图片已发到鱼信' } : { ok: false, message: '图片发送失败' };
    },
  });

  api.tool(where => (where && where.chat && where.chat.kind === 'private' ? [sendTool, sendImageTool] : []));

  return { dispatch: deliver, dispatchImage: deliverImage };
}

export default { ...def, setup };
