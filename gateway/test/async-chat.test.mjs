import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { setTimeout as sleep } from 'node:timers/promises';
import { createGateway } from '../index.mjs';

async function fixture(t) {
  const baseDir = await mkdtemp(join(tmpdir(), 'fishwatch-async-'));
  const thread = randomUUID();
  const leadThread = randomUUID();
  const alerts = [];
  const open = [];
  const option = { routes: [{ id: 'ake', port: 3082, internalToken: 'test' },
    { id: 'lead', port: 3086, internalToken: 'test' }],
    token: ['phone', 'watch', 'outside'].map(id => ({ id, tokenHash: createHash('sha256').update(id).digest('hex') })),
    history: [{ id: thread, model: 'ake', deviceIds: ['phone', 'watch'] },
      { id: leadThread, model: 'lead', deviceIds: ['phone', 'watch'] }],
    apns: { environment: 'production', platforms: ['ios', 'watchos'] } };
  t.after(async () => {
    for (const server of open) await new Promise(resolve => server.close(resolve));
    await rm(baseDir, { force: true, recursive: true });
  });

  async function start(fetchImpl) {
    const server = await createGateway(option, { baseDir, fetchImpl,
      pushTransport: async alert => { alerts.push(alert); return 200; } });
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    open.push(server);
    const root = 'http://127.0.0.1:' + server.address().port;
    function request(path, auth, body, prefer) {
      return fetch(root + path, { signal: AbortSignal.timeout(2500),
        method: body ? 'POST' : 'GET',
        headers: { Authorization: 'Bearer ' + auth, 'Content-Type': 'application/json',
          ...(prefer ? { Prefer: 'respond-async' } : {}) },
        body: body && JSON.stringify(body) });
    }
    return {
      send: (id, auth = 'phone', prefer = true, content = '测试发送', expected = thread, model = 'ake') =>
        request('/v1/chat/completions', auth, { model, fishwatch_sync: true, fishwatch_thread: expected,
          client_msg_id: id, messages: [{ role: 'user', content }] }, prefer),
      history: (auth = 'phone', id = '', after = 0, model = 'ake') =>
        request('/v1/history?model=' + model + '&after=' + after + (id ? '&awaiting=' + id : ''), auth),
      register: (auth, platform, token) =>
        request('/v1/push-registration', auth, { platform, token, installation: randomUUID() }),
    };
  }
  return { start, alerts, thread, leadThread };
}

async function until(check) {
  for (let i = 0; i < 80; i++) {
    const result = await check();
    if (result) return result;
    await sleep(15);
  }
  assert.fail('Timed out waiting for the expected status');
}

test('accepts before a held reply, shares the sent bubble, queues in order and pushes a private reply once', async t => {
  const { start, alerts, thread } = await fixture(t);
  const gate = Promise.withResolvers();
  const calls = [];
  const chat = await start(async url => {
    calls.push(url.searchParams.get('text'));
    if (calls.length === 1) await gate.promise;
    return Response.json({ text: '回复' + calls.length });
  });
  const id = randomUUID(), id2 = randomUUID();
  assert.equal((await chat.register('phone', 'ios', '1'.repeat(64))).status, 200);
  assert.equal((await chat.register('watch', 'watchos', '2'.repeat(64))).status, 200);
  try {
    const [phone, duplicate] = await Promise.all([chat.send(id), chat.send(id, 'watch')]);
    assert.equal(phone.status, 202);
    assert.equal(duplicate.status, 202);
    const receipt = await phone.json();
    assert.equal(receipt.thread_id, thread);
    assert.equal(receipt.message_id, id);
    assert.deepEqual(await duplicate.json(), receipt);
    assert.equal((await chat.send(id, 'watch', true, '改过的文字')).status, 409);
    assert.equal((await chat.send(id, 'outside')).status, 404);
    assert.equal((await chat.send(randomUUID(), 'phone', true, '别串线', randomUUID())).status, 409);
    assert.equal((await chat.history('outside', id)).status, 404);
    const page = await (await chat.history('watch', id)).json();
    assert.deepEqual(page.messages.map(row => [row.role, row.id, row.async_send]), [['user', id, true]]);
    assert.deepEqual(page.reply_statuses, [{ id, state: 'waiting' }]);
    assert.equal(alerts.length, 0);
    assert.equal((await chat.send(id2, 'watch', true, '第二句话')).status, 202);
    await until(() => calls.length > 0);
    assert.deepEqual(calls, ['测试发送']);
  } finally { gate.resolve(); }
  const page = await until(async () => {
    const x = await (await chat.history('phone', id2)).json();
    return x.reply_statuses[0]?.state === 'replied' && x;
  });
  assert.deepEqual(calls, ['测试发送', '第二句话']);
  assert.deepEqual(page.messages.filter(row => row.role === 'assistant').map(row => row.reply_to), [id, id2]);
  await until(() => alerts.length === 4);
  assert.deepEqual(new Set(alerts.map(a => a.token)), new Set(['1'.repeat(64), '2'.repeat(64)]));
  for (const alert of alerts) {
    assert.equal(alert.payload.fishwatch.thread_id, thread);
    assert.equal(alert.payload.aps.alert.body, '收到一条新消息');
    assert.ok(!JSON.stringify(alert.payload).includes('回复1'));
  }
  assert.equal((await chat.send(id, 'phone', false)).status, 200);
  assert.equal(calls.length, 2);
});

test('persists failed reply state without inventing another bubble or replaying on retry', async t => {
  const { start } = await fixture(t);
  let calls = 0;
  const chat = await start(() => { calls++; return new Response('upstream error', { status: 502 }); });
  const id = randomUUID();
  assert.equal((await chat.send(id)).status, 202);
  await until(async () => (await (await chat.history('phone', id, 1)).json()).reply_statuses[0]?.state === 'failed');
  const reopened = await start(() => { calls++; return Response.json({ text: '应当不会再发' }); });
  assert.equal((await reopened.send(id)).status, 202);
  assert.equal((await reopened.send(id, 'phone', false)).status, 409);
  const page = await (await reopened.history('watch', id)).json();
  assert.deepEqual(page.reply_statuses, [{ id, state: 'failed' }]);
  assert.deepEqual(page.messages.map(row => row.id), [id]);
  assert.equal(calls, 1);
});

test('new process treats an interrupted in-flight send as unconfirmed, never resubmits it', async t => {
  const { start } = await fixture(t);
  const hold = Promise.withResolvers();
  let secondCalls = 0;
  const first = await start(async () => { await hold.promise; return Response.json({ text: '初始回复' }); });
  const id = randomUUID();
  try {
    assert.equal((await first.send(id)).status, 202);
    const next = await start(() => { secondCalls++; return Response.json({ text: '不许重发' }); });
    assert.equal((await next.send(id)).status, 202);
    const page = await (await next.history('phone', id, 1)).json();
    assert.deepEqual(page.reply_statuses, [{ id, state: 'unconfirmed' }]);
    assert.equal(secondCalls, 0);
  } finally {
    hold.resolve();
    await until(async () => (await (await first.history('phone', id)).json()).reply_statuses[0]?.state === 'replied');
  }
});

test('lead issues a receipt even while its mapped upstream is held, and isolates the eventual reply', async t => {
  const { start, thread, leadThread } = await fixture(t);
  const hold = Promise.withResolvers();
  const calls = [];
  const chat = await start(async url => {
    calls.push(url.port);
    await hold.promise;
    return Response.json({ answer: '运维回复' });
  });
  const id = randomUUID();
  try {
    const accepted = await chat.send(id, 'phone', true, '运维测试', leadThread, 'lead');
    assert.equal(accepted.status, 202);
    const receipt = await accepted.json();
    assert.equal(receipt.thread_id, leadThread);
    assert.equal(receipt.message_id, id);
    assert.equal((await chat.send(id, 'outside', true, '运维测试', leadThread, 'lead')).status, 404);
    assert.equal((await chat.send(id, 'phone', true, '运维测试', thread, 'lead')).status, 409);
    assert.equal((await chat.history('outside', id, 0, 'lead')).status, 404);
    const watch = await (await chat.history('watch', id, 0, 'lead')).json();
    assert.deepEqual(watch.messages.map(x => [x.id, x.role]), [[id, 'user']]);
    assert.deepEqual(watch.reply_statuses, [{ id, state: 'waiting' }]);
    const ake = await (await chat.history('phone', id, 0, 'ake')).json();
    assert.deepEqual(ake.messages, []);
    assert.deepEqual(ake.reply_statuses, []);
    await until(() => calls.length > 0);
    assert.deepEqual(calls, ['3086']);
  } finally { hold.resolve(); }
  const page = await until(async () => {
    const p = await (await chat.history('watch', id, 0, 'lead')).json();
    return p.reply_statuses[0]?.state === 'replied' && p;
  });
  assert.deepEqual(page.messages.filter(x => x.role === 'assistant').map(x => [x.reply_to, x.text]), [[id, '运维回复']]);
});
