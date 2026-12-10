import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createGateway } from '../index.mjs';

const sha = value => createHash('sha256').update(value).digest('hex');
const messageId = randomUUID();
async function fixture(t) {
  const baseDir = await mkdtemp(join(tmpdir(), 'fishwatch-shared-'));
  const su = randomUUID(), ake = randomUUID();
  const config = {
    routes: [{ id: 'su', port: 3081, internalToken: 'fake-local' }, { id: 'ake', port: 3082, internalToken: 'fake-local' }],
    token: ['phone', 'watch', 'outside'].map(id => ({ id, tokenHash: sha(id) })),
    proactive: [
      { model: 'su', deviceIds: ['phone', 'watch'], writerTokenHash: sha('su-writer') },
      { model: 'ake', deviceIds: ['outside'], writerTokenHash: sha('ake-writer') },
    ],
  };
  const history = [{ id: su, model: 'su', deviceIds: ['phone', 'watch'] }, { id: ake, model: 'ake', deviceIds: ['outside'] }];
  let calls = 0;
  const alerts = [];
  const servers = new Set();
  t.after(async () => {
    await Promise.all([...servers].map(s => new Promise(r => s.close(r))));
    await rm(baseDir, { recursive: true, force: true });
  });
  async function start(options = { history, apns: { environment: 'production' } }) {
    const server = await createGateway({ ...config, ...options }, {
      baseDir, fetchImpl: () => { calls++; return Response.json({ text: '她的测试回复' }); },
      pushTransport: record => { alerts.push(record); return 200; },
    });
    for (const s of [server, server.proactiveReceiver]) {
      s.listen(0, '127.0.0.1');
      await once(s, 'listening');
      servers.add(s);
    }
    function run(s, path, auth, body) {
      return fetch('http://127.0.0.1:' + s.address().port + path, {
        method: body ? 'POST' : 'GET',
        headers: { Authorization: 'Bearer ' + auth, 'Content-Type': 'application/json' },
        body: body && JSON.stringify(body),
      });
    }
    return {
      get: (path, auth) => run(server, path, auth),
      push: (auth, body) => run(server, '/v1/push-registration', auth, body),
      send: (auth, id = messageId, model = 'su', thread = su) => run(server, '/v1/chat/completions', auth, {
        client_msg_id: id, model, fishwatch_sync: true, fishwatch_thread: thread,
        messages: [{ role: 'user', content: '测试文字' }],
      }),
      proactive: (id = randomUUID(), writer = 'su-writer') => run(server.proactiveReceiver, '/internal/proactive', writer,
        { event_id: id, text: '主动测试的正文不是推送预览' }),
      stop: () => Promise.all([server, server.proactiveReceiver].map(s => new Promise(r => s.close(() => {
        servers.delete(s); r();
      })))),
    };
  }
  return { start, su, ake, alerts, calls: () => calls };
}

test('phone and watch read the same scoped transcript; retries and overlapping sends stay unique', async t => {
  const f = await fixture(t), g = await f.start();
  const [a, b] = await Promise.all([g.send('phone'), g.send('watch')]);
  assert.equal(a.status, 200); assert.equal(b.status, 200);
  const reply = await a.json();
  assert.deepEqual(await b.json(), reply);
  assert.equal(f.calls(), 1);
  await g.proactive();
  const page = await (await g.get('/v1/history?model=su', 'phone')).json();
  assert.deepEqual(await (await g.get('/v1/history?model=su', 'watch')).json(), page);
  assert.equal(page.thread_id, f.su);
  assert.deepEqual(page.messages.map(m => m.role), ['user', 'assistant', 'assistant']);
  assert.equal(page.messages[0].id, messageId);
  assert.equal(page.messages[1].id, reply.fishwatch_history.reply.id);
  assert.equal(page.messages[2].proactive, true);
  assert.equal((await g.get('/v1/history?model=su', 'outside')).status, 404);
  assert.equal((await g.send('outside')).status, 404);
  assert.equal((await g.get('/v1/history?model=su&thread=' + f.ake, 'watch')).status, 409);
  assert.equal((await g.send('phone', randomUUID(), 'su', f.ake)).status, 409);
  const following = await (await g.get('/v1/history?model=su&after=' + page.messages[1].cursor, 'watch')).json();
  assert.deepEqual(following.messages, [page.messages[2]]);
  assert.deepEqual((await (await g.get('/messages', 'outside')).json()).messages, []);
  await g.stop();
  const restarted = await f.start();
  assert.deepEqual(await (await restarted.send('phone')).json(), reply);
  assert.deepEqual(await (await restarted.get('/v1/history?model=su', 'phone')).json(), page);
  assert.equal(f.calls(), 1);
});

test('existing inbox rows retain their original ID and do not alert on upgrade', async t => {
  const f = await fixture(t), old = await f.start({});
  const event = randomUUID();
  const legacy = await (await old.proactive(event)).json();
  await old.stop();
  const upgraded = await f.start();
  const modern = await (await upgraded.get('/v1/history?model=su', 'phone')).json();
  assert.equal(modern.messages[0].id, legacy.msg_id);
  assert.equal((await upgraded.proactive(event)).status, 200);
  assert.equal(f.alerts.length, 0);
});

test('push is scoped, omits text, and is not duplicated on an event retry', async t => {
  const f = await fixture(t), g = await f.start();
  const installation = randomUUID();
  const token = 'ab'.repeat(32), outside = 'cd'.repeat(32);
  assert.equal((await g.push('phone', { token, installation, platform: 'watchos' })).status, 400);
  assert.equal((await g.push('phone', { token, installation, platform: 'ios' })).status, 200);
  assert.equal((await g.push('outside', { token: outside, installation, platform: 'ios' })).status, 200);
  const event = randomUUID();
  assert.equal((await g.proactive(event)).status, 201);
  assert.equal((await g.proactive(event)).status, 200);
  assert.equal(f.alerts.length, 1);
  assert.equal(f.alerts[0].token, token);
  assert.equal(f.alerts[0].topic, 'com.mysk.fishwatch');
  assert.equal(f.alerts[0].payload.fishwatch.thread_id, f.su);
  assert.equal(f.alerts[0].payload.aps.sound, 'default');
  assert.ok(!JSON.stringify(f.alerts[0].payload).includes('主动测试'));
  assert.equal((await g.push('phone', { token: null, installation, platform: 'ios' })).status, 200);
  await g.proactive();
  assert.equal(f.alerts.length, 1);
});
