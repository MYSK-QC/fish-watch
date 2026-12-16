import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { botId, createLab, host, reopenLab } from './gateway.mjs';

const secret = () => randomBytes(32).toString('base64url');
const listen = async (s, port = 0) => { s.listen(port, host); await once(s, 'listening'); };
const close = async s => {
  if (!s?.listening) return;
  const closed = once(s, 'close');
  s.close();
  s.closeAllConnections();
  await closed;
};
const eventually = async fn => {
  let last;
  for (let i = 0; i < 100; i++) {
    try { return await fn(); } catch (e) { last = e; }
    await new Promise(r => setTimeout(r, 25));
  }
  throw last;
};

test('rejects reused credentials and non-lab backend ports before creating any data', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'fishwatch-dsh-lab-'));
  try {
    const base = { threadId: randomUUID(), phoneToken: secret(), watchToken: secret(), upstreamToken: secret() };
    await assert.rejects(createLab({ ...base, upstreamPort: 3096 }, dir), /Invalid lab config/);
    await assert.rejects(createLab({ ...base, upstreamToken: base.phoneToken }, dir), /Invalid lab config/);
  } finally { await rm(dir, { recursive: true, force: true }); }
});

test('QQ-free HTTP: auth, receipt, two-device sync, retries, reopened history and upstream errors', { timeout: 15000 }, async () => {
  const dir = await mkdtemp(join(tmpdir(), 'fishwatch-dsh-lab-'));
  let server, mock;
  const requests = [];
  let release;
  const blocked = new Promise(r => { release = r; });
  try {
    const config = { threadId: randomUUID(), phoneToken: secret(), watchToken: secret(),
      upstreamToken: secret(), upstreamPort: 19110, upstreamModel: 'lab-model', preset: 'isolated' };
    mock = createServer(async (req, res) => {
      let raw = '';
      for await (const c of req) raw += c;
      const body = JSON.parse(raw);
      requests.push({ url: req.url, method: req.method, headers: req.headers, body });
      if (body.messages[0].content === 'pause for receipt') await blocked;
      const fail = body.messages[0].content === 'simulate upstream error';
      res.writeHead(fail ? 503 : 200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(fail ? { error: 'synthetic' } : {
        choices: [{ message: { content: 'mock reply' } }],
      }));
    });
    await listen(mock, config.upstreamPort);
    server = await createLab(config, dir);
    await listen(server);
    const url = path => 'http://' + host + ':' + server.address().port + path;
    const call = (path, token, opt = {}) => fetch(url(path), {
      ...opt, headers: { ...(token ? { Authorization: 'Bearer ' + token } : {}), ...opt.headers },
    });
    const id = randomUUID();
    const post = (token, msgId = id, content = 'pause for receipt') => call('/v1/chat/completions', token, {
      method: 'POST', headers: { 'Content-Type': 'application/json', Prefer: 'respond-async' },
      body: JSON.stringify({
        model: botId, fishwatch_sync: true, fishwatch_thread: config.threadId, client_msg_id: msgId,
        messages: [{ role: 'assistant', content: 'Do not import old history' }, { role: 'user', content }],
        tools: [{ bogus: 'must not forward' }],
      }),
    });
    const read = (token, msgId = id) => call('/v1/history?model=' + botId + '&after=0&awaiting=' + msgId, token);
    assert.equal((await post()).status, 401);
    assert.equal((await read(secret())).status, 401);
    assert.equal((await call('/v1/voice', config.phoneToken)).status, 404);
    assert.equal((await call('/v1/fishwatch/pair', config.phoneToken, { method: 'POST' })).status, 404);
    const first = await post(config.phoneToken);
    assert.equal(first.status, 202);
    assert.equal((await first.json()).message_id, id);
    const before = await (await read(config.watchToken)).json();
    assert.deepEqual(before.messages.map(x => x.role), ['user']);
    assert.equal(before.reply_statuses[0].state, 'waiting');
    assert.equal((await post(config.phoneToken)).status, 202);
    assert.equal((await post(config.phoneToken, id, 'conflicting body')).status, 409);
    release();
    const after = await eventually(async () => {
      const r = await (await read(config.watchToken)).json();
      assert.deepEqual(r.messages.map(x => x.text), ['pause for receipt', 'mock reply']);
      assert.equal(r.reply_statuses[0].state, 'replied');
      return r;
    });
    assert.equal(after.messages[1].reply_to, id);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].url, '/v1/chat/completions');
    assert.equal(requests[0].method, 'POST');
    assert.equal(requests[0].headers.authorization, 'Bearer ' + config.upstreamToken);
    assert.equal(requests[0].headers['x-session-id'], 'fishwatch-lab-' + config.threadId);
    assert.equal(requests[0].headers['x-agent-preset'], 'isolated');
    assert.deepEqual(requests[0].body, {
      model: 'lab-model', messages: [{ role: 'user', content: 'pause for receipt' }], stream: false,
    });
    await close(server);
    server = await reopenLab(config, dir);
    await listen(server);
    assert.equal((await (await read(config.phoneToken)).json()).messages.length, 2);
    assert.equal((await post(config.phoneToken)).status, 202);
    assert.equal(requests.length, 1);
    const failure = randomUUID();
    assert.equal((await post(config.phoneToken, failure, 'simulate upstream error')).status, 202);
    await eventually(async () => {
      const data = await (await read(config.watchToken, failure)).json();
      assert.equal(data.reply_statuses[0].state, 'failed');
      assert.deepEqual(data.messages.map(x => x.role), ['user', 'assistant', 'user']);
    });
    assert.equal(requests.length, 2);
  } finally {
    release?.();
    await close(server);
    await close(mock);
    await rm(dir, { recursive: true, force: true });
  }
});
