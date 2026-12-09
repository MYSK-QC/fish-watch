import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import test from 'node:test';
import { createGateway } from '../index.mjs';

const secret = 'device-test-secret';
const auth = { Authorization: 'Bearer ' + secret };

async function setup(t, overrides = {}) {
  const dataDir = await mkdtemp(fileURLToPath(new URL('../.test-data-', import.meta.url)));
  const upstream = [];
  let time = Date.UTC(2026, 0, 1);
  const config = {
    dataDir,
    token: [{ id: 'watch', tokenHash: createHash('sha256').update(secret).digest('hex') }],
    routes: [
      { id: 'su', label: 'Su', port: 3081, internalToken: 'internal&token' },
      { id: 'ake', label: 'Ake', port: 3082, internalToken: 'openai-secret', protocol: 'openai' },
    ],
  };
  const options = {
    now: () => time,
    fetchImpl: async (url, options) => {
      upstream.push({ url, options });
      return url.pathname.startsWith('/v1')
        ? Response.json({ choices: [{ message: { content: 'OpenAI response' } }] })
        : Response.json({ reply: 'WatchAPI response' });
    },
    ...overrides,
  };
  let server;
  const start = async () => {
    server = await createGateway(config, options);
    server.listen(0, '127.0.0.1');
    await once(server, 'listening');
  };
  const close = async () => {
    if (server?.listening) await new Promise((resolve, reject) => server.close(error => error ? reject(error) : resolve()));
  };
  t.after(async () => {
    await close();
    await rm(dataDir, { recursive: true, force: true });
  });
  await start();
  const request = (path, options) => fetch('http://127.0.0.1:' + server.address().port + path, options);
  const send = (body = {}, headers = auth) => request('/v1/chat/completions', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', ...headers },
    body: JSON.stringify({ model: 'su', client_msg_id: 'first', messages: [{ role: 'user', content: 'hello & 你好' }], ...body }),
  });
  return {
    request, send, upstream, dataDir, advance: milliseconds => { time += milliseconds; },
    restart: async () => { await close(); await start(); },
  };
}

test('checks authentication and validates model and client_msg_id', async t => {
  const { request, send, upstream } = await setup(t);
  assert.equal((await send({}, {})).status, 401);
  assert.equal((await send({}, { Authorization: 'Bearer wrong' })).status, 401);
  assert.equal((await request('/messages')).status, 401);
  assert.equal((await request('/devices', { method: 'POST' })).status, 401);
  assert.equal((await send({ model: 'unknown' })).status, 404);
  assert.equal((await send({ client_msg_id: undefined })).status, 400);
  assert.equal(upstream.length, 0);
});

test('lists configured models and reports health', async t => {
  const { request } = await setup(t);
  assert.deepEqual(await (await request('/health')).json(), { ok: true, routes: 2 });
  const models = await (await request('/v1/models')).json();
  assert.equal(models.object, 'list');
  assert.deepEqual(models.data.map(model => model.id), ['su', 'ake']);
  assert.equal(JSON.stringify(models).includes('internalToken'), false);
});

test('coalesces duplicate requests and replays persisted results after restart', async t => {
  const { send, upstream, restart } = await setup(t);
  const pair = await Promise.all([send(), send()]);
  const [first, second] = await Promise.all(pair.map(response => response.json()));
  assert.equal(first.choices[0].message.content, 'WatchAPI response');
  assert.deepEqual(first, second);
  assert.equal(upstream.length, 1);
  const [{ url }] = upstream;
  assert.equal(url.origin, 'http://127.0.0.1:3081');
  assert.equal(url.pathname, '/aurabot/api/ext/watchapi/watch');
  assert.equal(url.searchParams.get('text'), 'hello & 你好');
  assert.equal(url.searchParams.get('token'), 'internal&token');
  await restart();
  assert.deepEqual(await (await send()).json(), first);
  assert.equal(upstream.length, 1);
});

test('paginates exclusive cursor and filters by model', async t => {
  const { request, send } = await setup(t);
  const first = await (await send()).json();
  const second = await (await send({ client_msg_id: 'second' })).json();
  await (await send({ model: 'ake', client_msg_id: 'another' })).json();
  const get = async since => (await (await request('/messages?model=su&since=' + since, { headers: auth })).json()).messages;
  const remaining = await get(first.id);
  assert.deepEqual(remaining.map(message => message.role), ['user', 'assistant']);
  assert.equal(remaining[1].msg_id, second.id);
  assert.deepEqual(await get(second.id), []);
  assert.equal((await get('missing')).length, 4);
  assert.ok(remaining.every(message => message.conversation === 'su' && !('request' in message)));
});

test('limits each token in rolling minute and day windows', async t => {
  const { request, advance } = await setup(t);
  const hit = async () => {
    const response = await request('/messages', { headers: auth });
    await response.json();
    return response.status;
  };
  for (let i = 0; i < 500; i++) {
    if (i > 0 && i % 20 === 0) {
      assert.equal(await hit(), 429);
      advance(60_000);
    }
    assert.equal(await hit(), 200);
  }
  advance(60_000);
  assert.equal(await hit(), 429);
  advance(24 * 60 * 60_000);
  assert.equal(await hit(), 200);
});

test('emits a single OpenAI SSE chunk and DONE marker and forwards OpenAI options', async t => {
  const { send, upstream } = await setup(t);
  const response = await send({ model: 'ake', stream: true, temperature: 0.3, stream_options: { include_usage: true } });
  assert.match(response.headers.get('content-type'), /^text\/event-stream/);
  const [data, done, end] = (await response.text()).split('\n\n');
  const chunk = JSON.parse(data.slice('data: '.length));
  assert.equal(chunk.object, 'chat.completion.chunk');
  assert.deepEqual(chunk.choices, [{
    index: 0, delta: { role: 'assistant', content: 'OpenAI response' }, finish_reason: 'stop',
  }]);
  assert.equal(done, 'data: [DONE]');
  assert.equal(end, '');
  const [{ url, options }] = upstream;
  assert.equal(url.pathname, '/v1/chat/completions');
  assert.equal(options.headers.Authorization, 'Bearer openai-secret');
  assert.deepEqual(JSON.parse(options.body), {
    model: 'ake', messages: [{ role: 'user', content: 'hello & 你好' }], stream: false, temperature: 0.3,
  });
});

test('stores device registration updates', async t => {
  const { request, dataDir } = await setup(t);
  for (const apns_token of ['initial', 'updated']) {
    const device = { device_id: 'watch', apns_token, platform: 'watchOS' };
    const response = await request('/devices', {
      method: 'POST', headers: auth, body: JSON.stringify(device),
    });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), device);
    assert.deepEqual(JSON.parse(await readFile(join(dataDir, 'devices.json'), 'utf8')), [device]);
  }
});

test('lets a failed upstream request retry with the same ID', async t => {
  let calls = 0;
  const { send, request } = await setup(t, {
    fetchImpl: async () => ++calls === 1 ? new Response(null, { status: 503 }) : Response.json({ text: 'ok' }),
  });
  assert.equal((await send()).status, 502);
  const history = await request('/messages', { headers: auth });
  assert.deepEqual(await history.json(), { messages: [] });
  assert.equal((await send()).status, 200);
  assert.equal(calls, 2);
});
