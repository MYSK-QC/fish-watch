import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { cp, mkdtemp, readdir, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { setTimeout as wait } from 'node:timers/promises';
import { botId, host, labPort } from './gateway.mjs';

const secret = () => randomBytes(32).toString('base64url');

async function fixture(t, handler) {
  const cwd = await mkdtemp(join(tmpdir(), 'fishwatch-contract-'));
  const mock = createServer(handler);
  t.after(async () => {
    mock.closeAllConnections();
    if (mock.listening) await new Promise(resolve => mock.close(resolve));
    await rm(cwd, { recursive: true, force: true });
  });
  for (const file of ['gateway.mjs', 'upstream']) {
    await cp(join(import.meta.dirname, file), join(cwd, file), { recursive: true });
  }
  mock.listen(19118, host);
  await once(mock, 'listening');
  const env = {
    LAB_THREAD_ID: randomUUID(), LAB_DSH_PORT: '19118', LAB_DSH_MODEL: 'lab-model',
    LAB_PHONE_TOKEN: secret(), LAB_WATCH_TOKEN: secret(), LAB_DSH_TOKEN: secret(),
  };
  return { cwd, env };
}

test('CLI --check: one bounded discovery GET only, no generation, files, redirects or secrets', { timeout: 20000 }, async t => {
  const requests = [];
  let status = 200;
  let body = JSON.stringify({ data: [{ id: 'lab-model' }] });
  const { cwd, env } = await fixture(t, (req, res) => {
    requests.push({ method: req.method, path: req.url, headers: req.headers });
    if (!status) return;
    res.writeHead(status, { 'Content-Type': 'application/json', Location: '/not-followed' });
    res.end(body);
  });
  async function check(expected, exit, override = {}) {
    const before = requests.length;
    const options = { cwd, env: { ...env, ...override }, timeout: 5500 };
    const run = await new Promise(resolve => execFile(process.execPath, ['gateway.mjs', '--check'], options,
      (err, out, stderr) => resolve({ status: err?.code ?? 0, out, stderr })));
    assert.equal(run.status, exit);
    assert.equal(run.stderr, '');
    assert.deepEqual(JSON.parse(run.out), { ok: exit === 0, code: expected, scope: 'model-list-only' });
    assert.equal(requests.length, before + (exit === 2 ? 0 : 1));
  }
  await check('invalid_config', 2, { LAB_DSH_PORT: '3081' });
  await check('invalid_config', 2, { LAB_WATCH_TOKEN: env.LAB_PHONE_TOKEN });
  await check('model_listed', 0);
  await check('model_not_listed', 1, { LAB_DSH_MODEL: 'missing' });
  body = env.LAB_DSH_TOKEN;
  await check('invalid_discovery', 1);
  status = 401;
  await check('unauthorized', 1);
  status = 302;
  await check('redirect_refused', 1);
  status = 404;
  await check('discovery_unsupported', 1);
  status = 200;
  body = 'x'.repeat(262145);
  await check('response_too_large', 1);
  status = 0;
  await check('timeout', 1);
  for (const r of requests) {
    assert.equal(r.method, 'GET');
    assert.equal(r.path, '/v1/models');
    assert.equal(r.headers.authorization, 'Bearer ' + env.LAB_DSH_TOKEN);
    assert.equal(r.headers['x-session-id'], undefined);
    assert(!JSON.stringify(r).includes(env.LAB_PHONE_TOKEN));
    assert(!JSON.stringify(r).includes(env.LAB_WATCH_TOKEN));
  }
  assert.deepEqual((await readdir(cwd)).sort(), ['gateway.mjs', 'upstream']);
});

async function launch(cwd, env, args = []) {
  const child = spawn(process.execPath, ['gateway.mjs', ...args], { cwd, env, stdio: ['ignore', 'pipe', 'pipe'] });
  let quit;
  const exited = new Promise(resolve => child.once('exit', resolve));
  const stop = () => {
    if (!quit) {
      child.kill();
      quit = exited;
    }
    return quit;
  };
  try {
    const line = await Promise.race([
      once(child.stdout, 'data', { signal: AbortSignal.timeout(3000) }).then(([bytes]) => bytes.toString()),
      exited.then(() => ''),
    ]);
    assert.equal(line.trim(), 'FishWatch DSH lab: http://' + host + ':' + labPort);
    return stop;
  } catch (error) {
    await stop();
    throw error;
  }
}

test('CLI lab: no sync bypass, one dispatch for simultaneous devices, interrupted send remains unconfirmed', { timeout: 15000 }, async t => {
  const requests = [];
  const { cwd, env } = await fixture(t, async (req, res) => {
    let raw = '';
    for await (const chunk of req) raw += chunk;
    const body = JSON.parse(raw);
    requests.push(body);
    // Drop the first reply by restarting the lab while the mock is still busy.
    if (body.messages[0].content === 'delayed') return;
    res.end(JSON.stringify({ choices: [{ message: { content: 'recovered' } }] }));
  });
  let stop = await launch(cwd, env);
  const url = 'http://' + host + ':' + labPort;
  const a = env.LAB_PHONE_TOKEN, b = env.LAB_WATCH_TOKEN;
  const id = randomUUID();
  const post = (token, override = {}, prefer = 'respond-async') => fetch(url + '/v1/chat/completions', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json', ...(prefer ? { Prefer: prefer } : {}) },
    body: JSON.stringify({ model: botId, client_msg_id: id, fishwatch_sync: true,
      messages: [{ role: 'user', content: 'delayed' }], ...override }),
  });
  const read = async (token, awaiting = id) => {
    const response = await fetch(url + '/v1/history?model=' + botId + '&after=0&awaiting=' + awaiting,
      { headers: { Authorization: 'Bearer ' + token } });
    assert.equal(response.status, 200);
    return await response.json();
  };
  try {
    assert.equal((await post(secret(), {}, '')).status, 401);
    assert.equal((await post(a, {}, '')).status, 400);
    for (const bad of [
      { stream: true }, { fishwatch_sync: false }, { fishwatch_sync: undefined },
      { client_msg_id: 'bad' }, { messages: [{ role: 'user', content: 'old' }, { role: 'assistant', content: 'invalid' }] },
      { messages: [{ role: 'user', content: [{ type: 'text', text: 'wrong type' }] }] },
      { messages: [{ role: 'user', content: 'x'.repeat(16001) }] },
    ]) assert.equal((await post(a, bad)).status, 400);
    assert.equal((await post(b, { fishwatch_thread: randomUUID() })).status, 409);
    assert.deepEqual((await read(a)).messages, []);
    assert.equal(requests.length, 0);

    const pair = await Promise.all([post(a), post(b)]);
    assert.deepEqual(pair.map(r => r.status), [202, 202]);
    assert.deepEqual(await pair[0].json(), await pair[1].json());
    for (let i = 0; i < 100 && !requests.length; i++) await wait(10);
    assert.equal(requests.length, 1);
    assert.equal((await read(b)).reply_statuses[0].state, 'waiting');
    await stop();
    stop = await launch(cwd, env, ['--resume']);
    assert.equal((await read(a)).reply_statuses[0].state, 'unconfirmed');
    assert.equal((await post(b)).status, 202);
    assert.equal((await read(b)).messages.length, 1);
    assert.equal((await read(b)).reply_statuses[0].state, 'unconfirmed');

    const next = randomUUID();
    assert.equal((await post(b, { client_msg_id: next, messages: [{ role: 'user', content: 'new message' }] })).status, 202);
    let page;
    for (let i = 0; i < 100; i++) {
      page = await read(a, next);
      if (page.reply_statuses[0].state === 'replied') break;
      await wait(15);
    }
    assert.deepEqual(page.messages.map(m => m.text), ['delayed', 'new message', 'recovered']);
    assert.equal(page.messages.at(-1).reply_to, next);
    assert.equal((await read(a)).reply_statuses[0].state, 'unconfirmed');
    assert.deepEqual(requests.map(r => r.messages[0].content), ['delayed', 'new message']);
  } finally { await stop(); }
});
