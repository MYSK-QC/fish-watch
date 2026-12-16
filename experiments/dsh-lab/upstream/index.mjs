import { createHash, randomUUID, timingSafeEqual } from 'node:crypto';
import { mkdir, readFile, appendFile, writeFile, rename, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createProactiveInbox } from './proactive.mjs';
import { createHistory, uuid } from './history.mjs';
import { createVoiceStore } from './voice.mjs';
import { createImageStore } from './image.mjs';
import { createPush, tokenPattern } from './apns.mjs';

const minute = 60_000;
const day = 24 * 60 * minute;
const maxBody = 1024 * 1024;

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

async function readOptional(path, fallback) {
  try {
    return await readFile(path, 'utf8');
  } catch (error) {
    if (error.code === 'ENOENT') return fallback;
    throw error;
  }
}

async function readBody(request) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request.iterator({ destroyOnReturn: false })) {
    size += chunk.length;
    if (size > maxBody) {
      request.resume();
      throw new HttpError(413, 'Request body too large');
    }
    chunks.push(chunk);
  }
  try {
    const value = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    if (value && typeof value === 'object' && !Array.isArray(value)) return value;
  } catch {
    // Invalid JSON and non-object bodies have the same response.
  }
  throw new HttpError(400, 'Expected a JSON object');
}

function json(response, status, body) {
  response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
  response.end(JSON.stringify(body));
}

function completion(message) {
  return {
    id: message.msg_id,
    object: 'chat.completion',
    created: Math.floor(Date.parse(message.at) / 1000),
    model: message.conversation,
    ...(message.fishwatch_history ? { fishwatch_history: message.fishwatch_history } : {}),
    choices: [{ index: 0, message: { role: 'assistant', content: message.text }, finish_reason: 'stop' }],
  };
}

function sendCompletion(response, message, stream) {
  const result = completion(message);
  if (!stream) return json(response, 200, result);
  const chunk = {
    ...result,
    object: 'chat.completion.chunk',
    choices: [{ index: 0, delta: result.choices[0].message, finish_reason: 'stop' }],
  };
  response.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8', 'Cache-Control': 'no-cache' });
  response.end('data: ' + JSON.stringify(chunk) + '\n\ndata: [DONE]\n\n');
}

function latestUserText(messages) {
  if (!Array.isArray(messages)) throw new HttpError(400, 'messages must be an array');
  const content = messages.findLast(message => message?.role === 'user')?.content;
  if (typeof content === 'string') return content;
  if (Array.isArray(content) && content.length && content.every(part => part?.type === 'text' && typeof part.text === 'string')) {
    return content.map(part => part.text).join('\n');
  }
  throw new HttpError(400, 'A user message with text content is required');
}

async function requestUpstream(fetchImpl, route, payload, userText, budget = 300_000) {
  const upstream = new URL('http://127.0.0.1:' + route.port);
  const options = { signal: AbortSignal.timeout(budget), redirect: 'error' };
  const started = Date.now();
  let stage = 'upstream_connection';
  let upstreamStatus;
  const openai = route.protocol === 'openai';
  if (openai) {
    upstream.pathname = '/v1/chat/completions';
    const { client_msg_id, stream_options, fishwatch_sync, fishwatch_thread, ...body } = payload;
    Object.assign(options, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        ...(route.internalToken ? { Authorization: 'Bearer ' + route.internalToken } : {}),
      },
      body: JSON.stringify({ ...body, stream: false }),
    });
  } else {
    upstream.pathname = '/aurabot/api/ext/watchapi/watch';
    upstream.searchParams.set('text', userText);
    upstream.searchParams.set('token', route.internalToken);
  }
  try {
    const result = await fetchImpl(upstream, options);
    upstreamStatus = result.status;
    stage = 'upstream_http';
    if (!result.ok) throw new Error();
    stage = 'upstream_format';
    if (!openai && result.headers.get('content-type')?.startsWith('text/plain')) return await result.text();
    const body = await result.json();
    const value = openai
      ? body?.choices?.[0]?.message?.content
      : body?.answer ?? body?.text ?? body?.reply ?? body?.data?.text ?? body?.data?.reply ?? body?.data ?? body;
    if (typeof value !== 'string') throw new Error();
    return value;
  } catch (error) {
    if (options.signal.aborted || error?.name === 'TimeoutError') stage = 'upstream_timeout';
    console.warn('FishWatch chat', { stage, elapsed_ms: Date.now() - started, upstream_status: upstreamStatus,
      request_id: uuid.test(payload.client_msg_id) ? payload.client_msg_id.toLowerCase() : undefined });
    if (stage === 'upstream_timeout') throw new HttpError(504, 'Upstream timed out');
    throw new HttpError(502, 'Upstream request failed');
  }
}

export async function createGateway(config, { fetchImpl = fetch, now = Date.now, baseDir = process.cwd(), pushTransport, imageTransform } = {}) {
  const dataDir = resolve(baseDir, config.dataDir ?? './data');
  const messageFile = join(dataDir, 'messages.jsonl');
  const devicesFile = join(dataDir, 'devices.json');
  const routes = new Map(config.routes.map(route => {
    if (typeof route.id !== 'string' || !Number.isInteger(route.port) || route.port < 1 || route.port > 65535 ||
        ![undefined, 'watchapi', 'openai'].includes(route.protocol) ||
        (route.protocol !== 'openai' && typeof route.internalToken !== 'string')) {
      throw new Error('Invalid route configuration');
    }
    return [route.id, route];
  }));
  const tokens = config.token.map(entry => {
    if (typeof entry.id !== 'string' || !/^[a-f0-9]{64}$/i.test(entry.tokenHash)) {
      throw new Error('Invalid device token configuration');
    }
    return { id: entry.id, hash: Buffer.from(entry.tokenHash, 'hex'), calls: [] };
  });
  if (new Set(tokens.map(token => token.id)).size !== tokens.length || routes.size !== config.routes.length) {
    throw new Error('Duplicate configured ID');
  }

  await mkdir(dataDir, { recursive: true });
  const history = await createHistory(config.history, { routes, devices: tokens, dir: dataDir });
  const voiceStore = createVoiceStore(dataDir);
  const imageStore = createImageStore(dataDir, { transform: imageTransform });
  const push = history && await createPush(config.apns, { dir: dataDir, baseDir, now, transport: pushTransport });
  const inbox = await createProactiveInbox(config.proactive, { routes, devices: tokens, dir: dataDir, now, voiceStore, imageStore,
    acceptsAttachment(model, readers) {
      const thread = history?.byModel.get(model);
      return Boolean(thread && [...readers].some(id => thread.readers.has(id)));
    },
    async onStored(event) {
      const rows = await history?.appendProactive([event]);
      if (rows?.length && push) void push.alert(history.byId.get(rows[0].thread_id), rows[0]);
    },
  });
  if (history && inbox) await history.appendProactive(inbox.existing());
  const messages = (await readOptional(messageFile, '')).split('\n').filter(line => line.trim()).map(line => JSON.parse(line));
  const devices = new Map(JSON.parse(await readOptional(devicesFile, '[]')).map(device => [device.device_id, device]));
  const completed = new Map();
  const pending = new Map();
  const keyFor = (device, id) => JSON.stringify([device, id]);
  for (const message of messages) {
    if (message.role === 'assistant' && message.request) {
      completed.set(keyFor(message.request.device, message.request.id), message);
    }
  }
  let writeQueue = Promise.resolve();

  function persist(operation) {
    const next = writeQueue.then(operation);
    writeQueue = next.catch(() => {});
    return next;
  }

  function authenticate(request, countChat = true) {
    const bearer = /^Bearer\s+(\S+)$/i.exec(request.headers.authorization ?? '');
    const hash = bearer && createHash('sha256').update(bearer[1]).digest();
    const token = hash && tokens.find(entry => timingSafeEqual(hash, entry.hash));
    if (!token) throw new HttpError(401, 'Invalid device token');
    if (!countChat) return token;
    const time = now();
    token.calls = token.calls.filter(at => time - at < day);
    if (token.calls.length >= 500 || token.calls.filter(at => time - at < minute).length >= 20) {
      throw new HttpError(429, 'Rate limit exceeded');
    }
    token.calls.push(time);
    return token;
  }

  async function generate(route, body, token) {
    const userText = latestUserText(body.messages);
    const answer = await requestUpstream(fetchImpl, route, body, userText);
    return persist(async () => {
      const at = new Date(now()).toISOString();
      const user = { conversation: route.id, msg_id: randomUUID(), role: 'user', text: userText, at };
      const assistant = {
        conversation: route.id, msg_id: 'chatcmpl-' + randomUUID(), role: 'assistant', text: answer, at,
        request: { device: token.id, id: body.client_msg_id },
      };
      await appendFile(messageFile, JSON.stringify(user) + '\n' + JSON.stringify(assistant) + '\n', 'utf8');
      messages.push(user, assistant);
      completed.set(keyFor(token.id, body.client_msg_id), assistant);
      return assistant;
    });
  }

  const sharedPending = new Map();
  const asyncActive = new Map();
  const asyncQueues = new Map();
  const toCompletion = (thread, reply) => ({
    msg_id: reply.id, at: new Date(reply.at_ms).toISOString(),
    conversation: reply.model, text: reply.text,
    fishwatch_history: { thread_id: thread.id, reply: history.wire(reply) },
  });
  async function generateShared(thread, route, body, token) {
    if (!uuid.test(body.client_msg_id)) throw new HttpError(400, 'client_msg_id must be a UUID');
    const key = history.keyFor(thread, body.client_msg_id);
    // Old clients can finish a send begun by a new client without calling the bot again.
    const active = asyncActive.get(key);
    if (active) await active.done;
    const existing = history.completed(thread, body.client_msg_id);
    if (existing) {
      if (!history.visible(existing, thread, token.id)) throw new HttpError(409, 'Message ID already used');
      return toCompletion(thread, existing);
    }
    if (history.user(thread, body.client_msg_id)) throw new HttpError(409, 'Message already accepted; check history');
    let operation = sharedPending.get(key);
    if (!operation) {
      const text = latestUserText(body.messages);
      if (!text.trim() || text.length > 16000) throw new HttpError(400, 'Invalid message text');
      operation = (async () => {
        const answer = await requestUpstream(fetchImpl, route, body, text);
        if (!answer.trim() || answer.length > 32000) throw new HttpError(502, 'Invalid upstream answer');
        const [, reply] = await history.appendReply(thread, body.client_msg_id, text, answer, now());
        return toCompletion(thread, reply);
      })().finally(() => sharedPending.delete(key));
      sharedPending.set(key, operation);
    }
    return await operation;
  }

  async function acceptShared(thread, route, body, token) {
    const id = body.client_msg_id;
    if (!uuid.test(id)) throw new HttpError(400, 'client_msg_id must be a UUID');
    const key = history.keyFor(thread, id);
    const text = latestUserText(body.messages);
    if (!text.trim() || text.length > 16000) throw new HttpError(400, 'Invalid message text');
    let stored = history.user(thread, id);
    if (!stored) {
      let active = asyncActive.get(key);
      if (!active) {
        const previous = asyncQueues.get(thread.id) ?? { tail: Promise.resolve(), count: 0 };
        if (previous.count >= 8) throw new HttpError(429, 'Too many messages awaiting a reply');
        const accepted = history.appendReceipt(thread, id, text, now()).then(([row]) => row);
        const operation = previous.tail.then(async () => {
          const receipt = await accepted;
          try {
            const answer = await requestUpstream(fetchImpl, route, body, receipt.text, 300_000);
            if (!answer.trim() || answer.length > 32000) {
              console.warn('FishWatch chat', { stage: 'upstream_answer', request_id: receipt.id });
              throw new HttpError(502, 'Invalid upstream answer');
            }
            const [reply] = await history.appendAsyncReply(thread, receipt, answer, now());
            if (push) void push.alert(thread, reply).catch(() => console.warn('FishWatch reply push failed'));
          } catch (error) {
            // Transport/commit failures may have reached the bot. Never dispatch again automatically.
            const status = error instanceof HttpError && error.status === 502 ? 'failed' : 'unconfirmed';
            await history.markAsyncFailure(thread, receipt, status);
          }
        });
        const done = operation.catch(() => console.warn('FishWatch async chat persistence failed', { request_id: id.toLowerCase() }))
          .finally(() => {
            asyncActive.delete(key);
            const current = asyncQueues.get(thread.id);
            if (current?.count === 1) asyncQueues.delete(thread.id);
            else if (current) current.count--;
          });
        active = { accepted, done };
        asyncActive.set(key, active);
        asyncQueues.set(thread.id, { tail: done, count: previous.count + 1 });
      }
      stored = await active.accepted;
    }
    if (!history.visible(stored, thread, token.id) || stored.text !== text) {
      throw new HttpError(409, 'Message ID already used');
    }
    return { thread_id: thread.id, message_id: stored.id, at_ms: stored.at_ms };
  }

  const readWindows = new Map();
  function countRead(id) {
    const time = now();
    const list = (readWindows.get(id) ?? []).filter(at => time - at < minute);
    if (list.length >= 120) throw new HttpError(429, 'History rate limit exceeded');
    list.push(time);
    readWindows.set(id, list);
  }

  const server = createServer(async (request, response) => {
    try {
      const url = new URL(request.url, 'http://127.0.0.1');
      const endpoint = request.method + ' ' + url.pathname;
      switch (endpoint) {
        case 'GET /health':
          return json(response, 200, { ok: true, routes: routes.size });
        case 'GET /v1/models':
          return json(response, 200, {
            object: 'list',
            data: Array.from(routes.values(), ({ id, label }) => ({ id, object: 'model', created: 0, owned_by: 'fishwatch', label })),
          });
        case 'POST /v1/chat/completions': {
          const token = authenticate(request);
          const body = await readBody(request);
          if (typeof body.client_msg_id !== 'string' || !body.client_msg_id.trim()) {
            throw new HttpError(400, 'client_msg_id is required');
          }
          const route = routes.get(body.model);
          if (!route) throw new HttpError(404, 'Unknown model');
          const thread = history?.byModel.get(route.id);
          if (thread && !thread.readers.has(token.id)) throw new HttpError(404, 'Unknown conversation');
          // The isolated text lab cannot fall through to a per-device or blocking send.
          // Validate before saving a receipt so unsupported inputs never enter history.
          if (config.requireTextReceipt === true) {
            const last = Array.isArray(body.messages) ? body.messages.at(-1) : null;
            if (request.headers.prefer !== 'respond-async' || body.fishwatch_sync !== true ||
                (body.stream !== undefined && body.stream !== false) ||
                last?.role !== 'user' || typeof last.content !== 'string' ||
                !last.content.trim() || last.content.length > 16000 || !thread) {
              throw new HttpError(400, 'Expected a shared asynchronous text message');
            }
          }
          if (body.fishwatch_sync === true && body.fishwatch_thread != null &&
              (typeof body.fishwatch_thread !== 'string' || body.fishwatch_thread.toLowerCase() !== thread?.id)) {
            throw new HttpError(409, 'Conversation changed');
          }
          if (thread && body.fishwatch_sync === true) {
            const legacy = config.requireTextReceipt === true ? null : completed.get(keyFor(token.id, body.client_msg_id));
            if (legacy?.conversation === route.id) return sendCompletion(response, legacy, body.stream === true);
            if (request.headers.prefer === 'respond-async' && body.stream !== true &&
                !sharedPending.has(history.keyFor(thread, body.client_msg_id))) {
              return json(response, 202, await acceptShared(thread, route, body, token));
            }
            return sendCompletion(response, await generateShared(thread, route, body, token), body.stream === true);
          }
          const key = keyFor(token.id, body.client_msg_id);
          let message = completed.get(key);
          if (!message) {
            let operation = pending.get(key);
            if (!operation) {
              operation = generate(route, body, token).finally(() => pending.delete(key));
              pending.set(key, operation);
            }
            message = await operation;
          }
          return sendCompletion(response, message, body.stream === true);
        }
        case 'GET /v1/voice': {
          if (!history) throw new HttpError(404, 'Unknown voice clip');
          const token = authenticate(request, false);
          const thread = history.byModel.get(url.searchParams.get('model'));
          const id = url.searchParams.get('id');
          if (!thread?.readers.has(token.id) || !uuid.test(id ?? '')) throw new HttpError(404, 'Unknown voice clip');
          countRead(token.id);
          const clip = await voiceStore.load(history.voiceFor(thread, id.toLowerCase(), token.id));
          if (!clip) throw new HttpError(404, 'Unknown voice clip');
          response.writeHead(200, {
            'Content-Type': clip.type, 'Content-Length': clip.bytes.length,
            'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff',
          });
          return response.end(clip.bytes);
        }
        case 'GET /v1/image': {
          if (!history) throw new HttpError(404, 'Unknown image');
          const token = authenticate(request, false);
          const thread = history.byModel.get(url.searchParams.get('model'));
          const id = url.searchParams.get('id');
          const variant = url.searchParams.get('variant');
          if (!thread?.readers.has(token.id) || !uuid.test(id ?? '') ||
              !['thumb', 'detail'].includes(variant)) throw new HttpError(404, 'Unknown image');
          countRead('image:' + token.id);
          const bytes = await imageStore.load(history.imageFor(thread, id.toLowerCase(), token.id), variant);
          if (!bytes) throw new HttpError(404, 'Unknown image');
          response.writeHead(200, {
            'Content-Type': 'image/jpeg', 'Content-Length': bytes.length,
            'Cache-Control': 'private, no-store', 'X-Content-Type-Options': 'nosniff',
          });
          return response.end(bytes);
        }
        case 'GET /v1/history': {
          if (!history) throw new HttpError(404, 'Unknown endpoint');
          const token = authenticate(request, false);
          const thread = history.byModel.get(url.searchParams.get('model'));
          if (!thread?.readers.has(token.id)) throw new HttpError(404, 'Unknown conversation');
          countRead(token.id);
          const raw = url.searchParams.get('after') ?? '0';
          if (!/^\d{1,16}$/.test(raw) || !Number.isSafeInteger(Number(raw))) {
            throw new HttpError(400, 'Invalid history cursor');
          }
          const requested = url.searchParams.get('thread');
          if (requested && requested.toLowerCase() !== thread.id) throw new HttpError(409, 'Conversation changed');
          const replyIDs = [...new Set(url.searchParams.getAll('awaiting').map(id => id.toLowerCase()))];
          if (replyIDs.length > 24 || !replyIDs.every(id => uuid.test(id))) {
            throw new HttpError(400, 'Invalid reply status request');
          }
          return json(response, 200, history.page(thread, token.id, Number(raw), replyIDs, key => asyncActive.has(key)));
        }
        case 'POST /v1/push-registration': {
          if (!push) throw new HttpError(404, 'Push is not configured');
          const token = authenticate(request, false);
          countRead(token.id);
          if (![...history.byModel.values()].some(thread => thread.readers.has(token.id))) {
            throw new HttpError(404, 'Unknown conversation');
          }
          const body = await readBody(request);
          if (!push.platforms.has(body.platform) || typeof body.installation !== 'string' || !uuid.test(body.installation) ||
              !(body.token === null || (typeof body.token === 'string' && tokenPattern.test(body.token)))) {
            throw new HttpError(400, 'Invalid push registration');
          }
          await push.register(token.id, body);
          return json(response, 200, { ok: true });
        }
        case 'GET /v1/inbox': {
          if (!inbox) throw new HttpError(404, 'Unknown endpoint');
          return inbox.page(request, response, url, authenticate(request, false));
        }
        case 'GET /messages': {
          authenticate(request);
          const model = url.searchParams.get('model');
          if (model !== null && !routes.has(model)) throw new HttpError(404, 'Unknown model');
          // Opt-in private conversations are never exposed through the historical broad log.
          const selected = messages.filter(message => !history?.byModel.has(message.conversation) &&
            (model === null || message.conversation === model));
          const ordered = selected.sort((first, second) => first.at.localeCompare(second.at));
          const since = url.searchParams.get('since');
          const start = since === null ? 0 : ordered.findIndex(message => message.msg_id === since) + 1;
          const page = ordered.slice(start, start + 200).map(({ request, ...message }) => message);
          return json(response, 200, { messages: page });
        }
        case 'POST /devices': {
          const token = authenticate(request);
          const { device_id = token.id, apns_token, platform } = await readBody(request);
          if (![device_id, apns_token, platform].every(value => typeof value === 'string' && value.trim())) {
            throw new HttpError(400, 'device_id, apns_token and platform must be nonempty strings');
          }
          const device = { device_id, apns_token, platform };
          await persist(async () => {
            const next = new Map(devices).set(device_id, device);
            const temporary = devicesFile + '.' + randomUUID() + '.tmp';
            try {
              await writeFile(temporary, JSON.stringify([...next.values()], null, 2) + '\n', { mode: 0o600 });
              await rename(temporary, devicesFile);
            } finally {
              await rm(temporary, { force: true });
            }
            devices.set(device_id, device);
          });
          return json(response, 200, device);
        }
        default:
          throw new HttpError(404, 'Unknown endpoint');
      }
    } catch (error) {
      if (error instanceof HttpError) {
        return json(response, error.status, { error: { message: error.message } });
      }
      console.error('Gateway request failed');
      return json(response, 500, { error: { message: 'Internal server error' } });
    }
  });
  server.proactiveReceiver = inbox?.receiver;
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  try {
    const configPath = resolve(process.argv[2] ?? fileURLToPath(new URL('./config.json', import.meta.url)));
    const config = JSON.parse((await readFile(configPath, 'utf8')).replace(/^\uFEFF/, ''));
    const server = await createGateway(config, { baseDir: dirname(configPath) });
    server.on('error', () => {
      console.error('Gateway could not listen on 127.0.0.1:18100');
      process.exitCode = 1;
      server.proactiveReceiver?.close();
    });
    if (server.proactiveReceiver) {
      server.proactiveReceiver.on('error', () => {
        console.error('Proactive receiver unavailable on 127.0.0.1:18101; chat remains online');
      });
      server.proactiveReceiver.listen(18101, '127.0.0.1');
    }
    server.once('close', () => server.proactiveReceiver?.close());
    server.listen(18100, '127.0.0.1', () => console.log('Gateway listening on 127.0.0.1:18100'));
  } catch {
    console.error('Gateway startup failed. Check the configuration and data directory.');
    process.exitCode = 1;
  }
}
