import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { once } from 'node:events';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createDispatcher, setup } from '../../aurabot/fishwatch-outbound/index.mjs';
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
      { model: 'su', deviceIds: ['phone', 'watch'], writerTokenHash: sha('su-writer'), voice: true },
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
      voice: (eventId, audio, writer = 'su-writer') => run(server.proactiveReceiver, '/internal/proactive-voice', writer,
        { event_id: eventId, text: '测试语音', audio }),
      writerFetch: (url, options) => fetch('http://127.0.0.1:' + server.proactiveReceiver.address().port + new URL(url).pathname, options),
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

function syntheticVoice() {
  const rate = 16000, frames = 1600, bytes = Buffer.alloc(44 + frames * 2);
  bytes.write('RIFF', 0); bytes.writeUInt32LE(bytes.length - 8, 4);
  bytes.write('WAVEfmt ', 8); bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20); bytes.writeUInt16LE(1, 22); bytes.writeUInt32LE(rate, 24);
  bytes.writeUInt32LE(rate * 2, 28); bytes.writeUInt16LE(2, 32); bytes.writeUInt16LE(16, 34);
  bytes.write('data', 36); bytes.writeUInt32LE(frames * 2, 40);
  for (let i = 0; i < frames; i++) bytes.writeInt16LE(Math.round(600 * Math.sin(i * 2 * Math.PI * 440 / rate)), 44 + i * 2);
  return bytes;
}

test('an opted-in writer attaches a valid clip; both devices can play only their own fish audio', async t => {
  const f = await fixture(t), g = await f.start();
  const clip = syntheticVoice();
  const voice = { format: 'wav', base64: clip.toString('base64') };
  const eventId = randomUUID();
  assert.equal((await g.voice(eventId, voice, 'outside')).status, 401);
  assert.equal((await g.voice(eventId, voice, 'ake-writer')).status, 404);
  assert.equal((await g.voice(eventId, { ...voice, base64: 'bm90IGF1ZGlv' })).status, 415);
  const accepted = await g.voice(eventId, voice);
  assert.equal(accepted.status, 201);
  const { msg_id: id } = await accepted.json();
  assert.equal((await g.voice(eventId, voice)).status, 200);
  const changed = Buffer.from(clip);
  changed[45] ^= 1;
  assert.equal((await g.voice(eventId, { format: 'wav', base64: changed.toString('base64') })).status, 409);

  const page = await (await g.get('/v1/history?model=su', 'phone')).json();
  assert.deepEqual(page.messages.map(m => m.voice), [{ format: 'wav', bytes: clip.length, duration_ms: 100 }]);
  const legacy = await (await g.get('/v1/inbox?model=su', 'watch')).json();
  assert.equal(legacy.messages[0].text, '测试语音');
  assert.equal(legacy.messages[0].voice, undefined);

  const url = '/v1/voice?model=su&id=' + id;
  for (const reader of ['phone', 'watch']) {
    const response = await g.get(url, reader);
    assert.equal(response.status, 200);
    assert.equal(response.headers.get('content-type'), 'audio/wav');
    assert.deepEqual(Buffer.from(await response.arrayBuffer()), clip);
  }
  assert.equal((await g.get(url, 'outside')).status, 404);
  assert.equal((await g.get(url.replace('model=su','model=ake'), 'outside')).status, 404);
  assert.equal((await g.get(url, 'su-writer')).status, 401);
  assert.equal((await g.get('/v1/voice?model=su&id=../../config.json', 'watch')).status, 404);
  assert.equal(f.alerts.length, 0, 'routes without registered APNs recipients do not alert');
  await g.stop();
  const restarted = await f.start();
  assert.deepEqual(Buffer.from(await (await restarted.get(url, 'phone')).arrayBuffer()), clip);
  assert.equal((await (await restarted.get('/v1/history?model=su', 'watch')).json()).messages.length, 1);
});

test('Aurabot voice calls deliver a clip and keep text if voice is rejected before enqueue', async t => {
  const f = await fixture(t), g = await f.start();
  const clip = syntheticVoice();
  let remembered;
  const dispatch = createDispatcher({ getToken: () => 'su-writer-long-token-for-test', getVoice: async () => ({
    format: 'wav', base64: clip.toString('base64'),
  }), fetchImpl: (url, options) => g.writerFetch(url, { ...options, headers: { ...options.headers, Authorization: 'Bearer su-writer' } }),
  remember: row => { remembered = row; } });
  assert.deepEqual(await dispatch({ text: '正常短语音' }), { ok: true });
  const replay = await g.get('/v1/voice?model=su&id=' + remembered.id, 'watch');
  assert.deepEqual(Buffer.from(await replay.arrayBuffer()), clip);
  const paths = [];
  const oldGateway = createDispatcher({ getToken: () => 'su-writer-long-token-for-test', getVoice: async () => ({
    format: 'wav', base64: clip.toString('base64'),
  }), fetchImpl: async (url, options) => {
    paths.push(new URL(url).pathname);
    if (url.endsWith('-voice')) return Response.json({}, { status: 404 });
    return g.writerFetch(url, { ...options, headers: { ...options.headers, Authorization: 'Bearer su-writer' } });
  } });
  assert.deepEqual(await oldGateway({ text: '旧版回退到文字' }), { ok: true });
  assert.deepEqual(paths, ['/internal/proactive-voice', '/internal/proactive']);
  const page = await (await g.get('/v1/history?model=su', 'watch')).json();
  assert.ok(page.messages[0].voice);
  assert.equal(page.messages[1].text, '旧版回退到文字');
  assert.equal(page.messages[1].voice, undefined);
});

test('Aurabot installed voice service file is reused, not a QQ send', async t => {
  const f = await fixture(t), g = await f.start();
  const pluginFolder = await mkdtemp(join(tmpdir(), 'fishwatch-voice-fixture-'));
  t.after(() => rm(pluginFolder, { recursive: true, force: true }));
  const clipPath = join(pluginFolder, 'clip.wav');
  const { writeFile } = await import('node:fs/promises');
  await writeFile(clipPath, syntheticVoice());
  let spoke = 0;
  // Exercise the production setup adapter with a fake built-in speech service.
  const native = globalThis.fetch;
  const old = process.env.FISHWATCH_WRITER_TOKEN;
  globalThis.fetch = (url, options) => {
    if (!String(url).startsWith('http://127.0.0.1:18101/')) return native(url, options);
    return g.writerFetch(url, { ...options, headers: { ...options.headers, Authorization: 'Bearer su-writer' } });
  };
  process.env.FISHWATCH_WRITER_TOKEN = 'su-writer-long-token-for-test';
  try {
    let toolsFor;
    const plugin = setup({
      defineTool: tool => tool,
      tool: selector => { toolsFor = selector; },
      config: () => ({ ext: { 'fishwatch-outbound': { voiceForPurpose: true } } }),
      use: key => key === 'voice' ? { speak: async text => {
        assert.equal(text, '测试已有音色'); spoke++;
        return { file: clipPath };
      } } : undefined,
      log: { warn() {} },
    });
    assert.equal(typeof plugin.dispatch, 'function');
    assert.deepEqual(toolsFor({ chat: { kind: 'group' } }), []);
    const registration = toolsFor({ chat: { kind: 'private' } });
    assert.deepEqual(registration.map(tool => tool.name), ['fishwatch_send']);
    assert.deepEqual(await registration[0].execute({ text: '测试已有音色' }), { ok: true, message: '已发到鱼信' });
    assert.equal(spoke, 1);
    const page = await (await g.get('/v1/history?model=su', 'phone')).json();
    assert.ok(page.messages[0].voice);
  } finally {
    globalThis.fetch = native;
    if (old == null) delete process.env.FISHWATCH_WRITER_TOKEN;
    else process.env.FISHWATCH_WRITER_TOKEN = old;
  }
});
