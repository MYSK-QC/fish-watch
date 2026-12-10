import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';

const def = JSON.parse(readFileSync(new URL('./module.json', import.meta.url), 'utf8'));
const receiverURL = 'http://127.0.0.1:18101/internal/proactive';

// The writer token identifies the fish at the gateway; no model or recipient
// may be chosen by generated text or passed in the request.
export function createDispatcher({ fetchImpl = fetch, getToken, remember, onHistoryError = () => {} }) {
  return async ({ text, eventId = randomUUID() } = {}) => {
    const token = getToken();
    const body = typeof text === 'string' ? text.trim() : '';
    if (typeof token !== 'string' || !/^[A-Za-z0-9_-]{24,256}$/.test(token) || !body || body.length > 1000) {
      return { ok: false };
    }
    const encoded = JSON.stringify({ event_id: eventId, text: body });
    for (let attempt = 0; attempt < 2; attempt++) {
      let response;
      try {
        response = await fetchImpl(receiverURL, {
          method: 'POST',
          redirect: 'error',
          headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
          body: encoded,
          signal: AbortSignal.timeout(3000),
        });
      } catch {
        continue; // The same ID makes an ambiguous retry safe.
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

export function setup(api) {
  const deliver = createDispatcher({
    getToken: () => process.env.FISHWATCH_WRITER_TOKEN,
    remember: row => api.use('watchapi')?.rememberProactive?.(row),
    onHistoryError: () => api.log.warn('FishWatch 已收件，手表对话上下文未保存'),
  });
  return { dispatch: deliver };
}

export default { ...def, setup };
