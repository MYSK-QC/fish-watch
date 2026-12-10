import { randomUUID } from 'node:crypto';
import { constants, readFileSync } from 'node:fs';
import { lstat, open, realpath } from 'node:fs/promises';
import { dirname, isAbsolute, join } from 'node:path';

const definition = JSON.parse(readFileSync(new URL('./module.json', import.meta.url), 'utf8'));
const endpoint = 'http://127.0.0.1:18101/internal/proactive-image';
const maxBytes = 4 * 1024 * 1024;
const filenamePattern = /^[a-z0-9][a-z0-9_-]{0,63}\.(?:jpeg|jpg|png)$/i;
const deviceName = /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])\./i;
const png = Buffer.from('89504e470d0a1a0a', 'hex');
const jpg = Buffer.from('ffd8ff', 'hex');

export async function readApprovedImage(outbox, file) {
  if (typeof outbox !== 'string' || !isAbsolute(outbox) || typeof file !== 'string' ||
      !filenamePattern.test(file) || deviceName.test(file)) return null;
  const root = await realpath(outbox);
  const path = join(root, file);
  const expected = await lstat(path);
  if (!expected.isFile() || expected.nlink !== 1 || expected.size < 1 || expected.size > maxBytes ||
      dirname(await realpath(path)) !== root) return null;
  const handle = await open(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  try {
    const info = await handle.stat();
    if (!info.isFile() || info.nlink !== 1 || info.dev !== expected.dev || info.ino !== expected.ino ||
        info.size !== expected.size) return null;
    const data = Buffer.alloc(info.size + 1);
    let offset = 0;
    while (offset < data.length) {
      const r = await handle.read(data, offset, data.length - offset, offset);
      if (!r.bytesRead) break;
      offset += r.bytesRead;
    }
    const format = /\.png$/i.test(file) ? 'png' : 'jpg';
    const magic = format === 'png' ? png : jpg;
    if (offset !== info.size || !data.subarray(0, magic.length).equals(magic)) return null;
    return { format, base64: data.subarray(0, offset).toString('base64') };
  } finally { await handle.close(); }
}

export function createImageSender({ getToken, fetchImpl = fetch, remember } = {}) {
  return async ({ image, caption, eventId = randomUUID() }) => {
    const token = getToken?.();
    const text = typeof caption === 'string' && caption.trim() ? caption.trim() : '[图片]';
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{24,256}$/.test(token) ||
        text.length > 150 || !image) return { ok: false, reason: 'invalid' };
    const body = JSON.stringify({ event_id: eventId, text, image });
    for (let i = 0; i < 2; i++) {
      try {
        const response = await fetchImpl(endpoint, {
          method: 'POST',
          redirect: 'error',
          signal: AbortSignal.timeout(8000),
          headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
          body,
        });
        if (!response.ok) {
          await response.body?.cancel().catch(() => {});
          if (response.status < 500 || response.status === 507) return { ok: false, reason: 'rejected' };
          continue;
        }
        const record = await response.json();
        if (record.accepted === true && typeof record.msg_id === 'string') {
          try { await remember?.({ id: record.msg_id, text: text === '[图片]' ? text : '[图片] ' + text }); } catch {}
          return { ok: true };
        }
      } catch { /* Retry only this exact message and payload. */ }
    }
    return { ok: false, reason: 'unconfirmed' };
  };
}

export function setup(api) {
  const settings = () => api.config().ext?.[definition.id];
  const send = createImageSender({
    getToken: () => process.env.FISHWATCH_WRITER_TOKEN,
    remember: row => api.use('watchapi')?.rememberProactive?.(row),
  });
  const ownerPrivate = where => {
    const owner = String(api.config().ownerQQ || '');
    return Boolean(settings()?.enabled === true && settings()?.outbox && owner && where?.sessionId &&
      where.chat?.kind === 'private' && String(where.chat.userId || '') === owner &&
      where.chat.chatId === 'private:' + owner);
  };
  let busy = false;
  api.tool(where => {
    if (!ownerPrivate(where)) return [];
    return [api.defineTool({
      name: 'fishwatch_send_image',
      description: '只在主人当前私聊明确要求发送已批准的指定图片时使用。只发给主人的鱼信，不发 QQ。不能使用本机路径、URL 或从聊天自动选图。',
      properties: {
        file: { type: 'string', description: '专用待发送目录里的文件名，例如 test.jpg；不含路径' },
        caption: { type: 'string', maxLength: 150, description: '随图文字，可空' },
      },
      required: ['file'],
      execute: async ({ file, caption }) => {
        const allowed = () => ownerPrivate(where) && api.core?.hub?.turnSendersAllOwner?.(where.sessionId) === true;
        if (!allowed()) return { ok: false, message: '仅主人私聊可发送鱼信图片' };
        if (typeof caption === 'string' && caption.trim().length > 150) {
          return { ok: false, message: '配文最多 150 字' };
        }
        if (busy) return { ok: false, message: '上一张还在发送' };
        busy = true;
        try {
          const image = await readApprovedImage(settings().outbox, file).catch(() => null);
          if (!image) return { ok: false, message: '未读到已批准的 JPG 或 PNG（最多 4 MiB）' };
          if (!allowed()) return { ok: false, message: '发图权限已关闭' };
          const result = await send({ image, caption });
          if (result.ok) return { ok: true, message: '鱼信已收图' };
          return { ok: false, message: result.reason === 'unconfirmed' ? '没有确认送达，不要自动重发'
            : '图片未发送，检查发图配置或文件' };
        } finally { busy = false; }
      },
    })];
  });
}

export default { ...definition, setup };
