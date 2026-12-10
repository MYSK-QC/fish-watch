import assert from 'node:assert/strict';
import test from 'node:test';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createGateway } from '../index.mjs';
import { createDispatcher } from '../../aurabot/fishwatch-outbound/index.mjs';

const hash = value => createHash('sha256').update(value).digest('hex');
const suReader = 'example-watch-owner-A';
const akeReader = 'example-watch-owner-B';
const suWriter = 'example-isolated-writer-su-Gj0u';
const akeWriter = 'example-isolated-writer-ake-a32g';
const config = {
  token: [{ id: 'a', tokenHash: hash(suReader) }, { id: 'b', tokenHash: hash(akeReader) }],
  routes: [{ id: 'su', port: 30221, protocol: 'openai' }, { id: 'ake', port: 30222, protocol: 'openai' }],
  proactive: [
    { model: 'su', deviceIds: ['a'], writerTokenHash: hash(suWriter) },
    { model: 'ake', deviceIds: ['b'], writerTokenHash: hash(akeWriter) },
  ],
};
const auth = key => ({ Authorization: 'Bearer ' + key, 'Content-Type': 'application/json' });
async function bind(server) {
  server.listen(0, '127.0.0.1');
  await once(server, 'listening');
  return 'http://127.0.0.1:' + server.address().port;
}
async function boot(t, dir) {
  const server = await createGateway(config, { baseDir: dir, fetchImpl: async () => {
    throw new Error('Proactive delivery must not call the model');
  } });
  const receiver = server.proactiveReceiver;
  const base = await bind(server), local = await bind(receiver);
  async function close() {
    await Promise.all([server, receiver].map(s => new Promise(resolve => s.close(resolve))));
  }
  t.after(close);
  const send = (token, body, target = local) => fetch(target + '/internal/proactive', {
    method: 'POST', headers: auth(token), body: JSON.stringify(body),
  });
  const page = (token, model, after = 0) => fetch(base + '/v1/inbox?model=' + model + '&after=' + after, { headers: auth(token) });
  return { send, page, base, local, close };
}
async function tmp(t) {
  const dir = await mkdtemp(join(tmpdir(), 'fishwatch-inbox-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test('authenticates separately, binds identity to the writer, and isolates inbox audiences', async t => {
  const g = await boot(t, await tmp(t));
  const event = { event_id: randomUUID(), text: 'synthetic note' };
  assert.equal((await g.send(suReader, event)).status, 401);
  assert.equal((await g.send(suWriter, event, g.base)).status, 404);
  assert.equal((await g.send(suWriter, { ...event, model: 'ake' })).status, 400);
  assert.equal((await g.send(suWriter, event)).status, 201);
  assert.equal((await g.page(suWriter, 'su')).status, 401);
  assert.equal((await g.page(akeReader, 'su')).status, 404);
  assert.equal((await g.page(suReader, 'ake')).status, 404);
  assert.equal((await g.page(suReader, 'su', '-1')).status, 400);
  assert.equal((await (await g.page(suReader, 'su')).json()).messages[0].text, event.text);
  assert.deepEqual((await (await g.page(akeReader, 'ake')).json()).messages, []);
  assert.equal((await g.send(akeWriter, { event_id: event.event_id, text: 'other note' })).status, 201);
  assert.equal((await (await g.page(akeReader, 'ake')).json()).messages[0].text, 'other note');
});

test('plug-in retries a lost response without doubling; restart preserves ID and cursor', async t => {
  const dir = await tmp(t);
  const g = await boot(t, dir);
  let tries = 0;
  let remembered;
  const dispatch = createDispatcher({
    getToken: () => suWriter,
    remember: row => { remembered = row; },
    fetchImpl: async (url, options) => {
      assert.equal(url, 'http://127.0.0.1:18101/internal/proactive');
      const r = await fetch(g.local + new URL(url).pathname, options);
      if (++tries === 1) {
        assert.equal(r.status, 201);
        await r.text();
        throw new Error('simulated reply loss');
      }
      assert.equal(r.status, 200);
      return r;
    },
  });
  const eventId = randomUUID();
  assert.deepEqual(await dispatch({ text: 'wait for me after work', eventId }), { ok: true });
  assert.equal(tries, 2);
  const first = (await (await g.page(suReader, 'su')).json()).messages;
  assert.equal(first.length, 1);
  assert.equal(first[0].msg_id, remembered.id);
  assert.equal((await g.send(suWriter, { event_id: eventId, text: 'changed' })).status, 409);
  await g.close();
  const g2 = await boot(t, dir);
  assert.equal((await g2.send(suWriter, { event_id: eventId, text: 'wait for me after work' })).status, 200);
  assert.equal((await g2.send(suWriter, { event_id: randomUUID(), text: 'second note' })).status, 201);
  const page = (await (await g2.page(suReader, 'su', first[0].cursor)).json()).messages;
  assert.equal(page.length, 1);
  assert.equal(page[0].text, 'second note');
  assert.ok(page[0].cursor > first[0].cursor);
});

test('history callback failure does not re-send an already accepted event', async () => {
  let count = 0;
  let historyErrors = 0;
  const dispatch = createDispatcher({
    getToken: () => akeWriter,
    fetchImpl: async () => { count++; return Response.json({ accepted: true, msg_id: randomUUID() }, { status: 201 }); },
    remember: async () => { throw new Error('simulated file error'); },
    onHistoryError: () => historyErrors++,
  });
  assert.deepEqual(await dispatch({ text: 'one message' }), { ok: true });
  assert.equal(count, 1);
  assert.equal(historyErrors, 1);
});

test('writer token cannot be the same as any app device token', async t => {
  const dir = await tmp(t);
  const unsafe = { ...config, proactive: [{ model: 'su', deviceIds: ['a'], writerTokenHash: hash(suReader) }] };
  await assert.rejects(createGateway(unsafe, { baseDir: dir }), /distinct/);
});
