import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { link, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createGateway } from '../index.mjs';
import { createImageStore, imageInput, maxImageInput } from '../image.mjs';
import { createImageSender, readApprovedImage, setup } from '../../aurabot/fishwatch-image-outbound/index.mjs';

const sha = value => createHash('sha256').update(value).digest('hex');
const input = { format: 'png', base64: 'iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAIAAAASFvFNAAAAFUlEQVQI12N0eHCBgYGBgYGBiQEGACKMAfTEJeBpAAAAAElFTkSuQmCC' };
const jpeg = Buffer.from('/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgICAgMCAgIDAwMDBAYEBAQEBAgGBgUGCQgKCgkICQkKDA8MCgsOCwkJDRENDg8QEBEQCgwSExIQEw8QEBD/2wBDAQMDAwQDBAgEBAgQCwkLEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBD/wAARCAACAAMDAREAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAAB//EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAVAQEBAAAAAAAAAAAAAAAAAAAGCP/EABQRAQAAAAAAAAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AHszRY//2Q==', 'base64');
const variant = { bytes: jpeg, width: 3, height: 2 };
const writer = 'ake-fake-writer-key-for-test';
const otherWriter = 'su-fake-writer-key-for-test';
const text = '不要放进锁屏的图片说明';

async function fixture(t) {
  const baseDir = await mkdtemp(join(tmpdir(), 'fishwatch-picture-'));
  const ake = randomUUID(), su = randomUUID();
  const routes = ['ake', 'su'].map((id, i) => ({ id, port: 3081 + i, internalToken: 'fake-local' }));
  const token = ['phone', 'watch', 'other'].map(id => ({ id, tokenHash: sha(id) }));
  const history = [
    { id: ake, model: 'ake', deviceIds: ['phone', 'watch'] },
    { id: su, model: 'su', deviceIds: ['phone', 'other'] },
  ];
  const proactive = [
    { model: 'ake', writerTokenHash: sha(writer), image: true, deviceIds: ['phone', 'watch'] },
    { model: 'su', writerTokenHash: sha(otherWriter), deviceIds: ['other'] },
  ];
  const alerts = [];
  const servers = new Set();
  let transcoded = 0;
  async function stop(server) { await new Promise(resolve => { server.close(resolve); server.closeAllConnections(); }); servers.delete(server); }
  t.after(async () => {
    await Promise.all([...servers].map(stop));
    await rm(baseDir, { recursive: true, force: true });
  });

  async function start() {
    const publicServer = await createGateway({ routes, token, history, proactive, apns: { environment: 'production', platforms: ['ios', 'watchos'] } }, {
      baseDir, pushTransport: record => { alerts.push(record); return 200; },
      imageTransform: async source => {
        transcoded++;
        return source.bytes.equals(Buffer.from(input.base64, 'base64')) ? { thumb: variant, detail: variant } : null;
      },
    });
    for (const server of [publicServer, publicServer.proactiveReceiver]) {
      server.listen(0, '127.0.0.1');
      await once(server, 'listening');
      servers.add(server);
    }
    const url = (server, path) => 'http://127.0.0.1:' + server.address().port + path;
    const request = (server, path, who, body) => fetch(url(server, path), {
      method: body ? 'POST' : 'GET', headers: { Authorization: 'Bearer ' + who, 'Content-Type': 'application/json' },
      body: body && JSON.stringify(body),
    });
    return {
      api: (path, who, body) => request(publicServer, path, who, body),
      write: (who, body) => request(publicServer.proactiveReceiver, '/internal/proactive-image', who, body),
      deliver: (path, options) => fetch(url(publicServer.proactiveReceiver, new URL(path).pathname), options),
      stop: () => Promise.all([publicServer, publicServer.proactiveReceiver].map(stop)),
    };
  }
  return { ake, su, alerts, start, transcoded: () => transcoded, baseDir };
}
const imageRoute = (id, variant = 'thumb', model = 'ake') => '/v1/image?model=' + model + '&variant=' + variant + '&id=' + id;
const event = (image = input) => ({ event_id: randomUUID(), image, text });

test('image is accepted only on its authorized loopback sender; retry and restart preserve ID and private history', async t => {
  const f = await fixture(t);
  let instance = await f.start();
  for (const [device, platform] of [['phone','ios'],['watch','watchos']]) {
    assert.equal((await instance.api('/v1/push-registration', device, {
      platform, token: (device === 'phone' ? '12' : '34').repeat(32), installation: randomUUID(),
    })).status, 200);
  }
  const body = event();
  assert.equal((await instance.write('phone', body)).status, 401);
  assert.equal((await instance.write(otherWriter, body)).status, 404);
  assert.equal((await instance.api('/internal/proactive-image', writer, body)).status, 404);
  assert.equal((await instance.write(writer, { ...body, model: 'su' })).status, 400);
  assert.equal((await instance.write(writer, { ...body, recipient_ids: ['other'] })).status, 400);
  assert.equal((await instance.write(writer, { ...body, image: { ...input, format: 'jpg' } })).status, 415);
  const bad = Buffer.from(input.base64, 'base64').subarray(0, 18).toString('base64');
  assert.equal((await instance.write(writer, event({ ...input, base64: bad }))).status, 415);
  const created = await instance.write(writer, body);
  assert.equal(created.status, 201);
  const { msg_id: id } = await created.json();
  const retry = await instance.write(writer, body);
  assert.equal(retry.status, 200);
  assert.equal((await retry.json()).msg_id, id);
  assert.equal((await instance.write(writer, { ...body, text: 'different' })).status, 409);
  assert.equal(f.transcoded(), 2); // Failed decode plus original, not the retry.
  assert.equal(f.alerts.length, 2);
  for (const row of f.alerts) {
    assert.equal(row.payload.aps.alert.body, '收到一张图片');
    assert.equal(row.payload.fishwatch.thread_id, f.ake);
    assert.doesNotMatch(JSON.stringify(row.payload), /不要放进锁屏|base64|image\/jpeg/);
  }
  assert.equal((await instance.api(imageRoute(id), 'other')).status, 404);
  assert.equal((await instance.api(imageRoute(id), 'invalid')).status, 401);
  assert.equal((await instance.api(imageRoute(id, 'thumb', 'su'), 'phone')).status, 404);
  assert.equal((await instance.api(imageRoute(id, 'original'), 'phone')).status, 404);

  await instance.stop();
  instance = await f.start();
  for (const device of ['phone', 'watch']) {
    const history = await (await instance.api('/v1/history?model=ake', device)).json();
    assert.equal(history.messages.length, 1);
    const [row] = history.messages;
    assert.equal(row.id, id);
    assert.equal(row.text, text);
    assert.deepEqual(row.image.thumb, { width: 3, height: 2, bytes: jpeg.length });
    assert.doesNotMatch(JSON.stringify(row.image), /sha256|base64|source/);
    for (const key of ['thumb','detail']) {
      const image = await instance.api(imageRoute(id, key), device);
      assert.equal(image.status, 200);
      assert.equal(image.headers.get('content-type'), 'image/jpeg');
      assert.equal(image.headers.get('cache-control'), 'private, no-store');
      assert.deepEqual(Buffer.from(await image.arrayBuffer()), jpeg);
    }
  }
  assert.equal(f.alerts.length, 2);
});

test('adapter exposes send only to owner’s private session and rejects paths and file links', async t => {
  const f = await fixture(t), instance = await f.start();
  const path = join(f.baseDir, 'test.png');
  await writeFile(path, Buffer.from(input.base64, 'base64'));
  await writeFile(join(f.baseDir, 'huge.png'), Buffer.alloc(maxImageInput + 1));
  for (const file of ['../test.png', 'x/test.png', 'C:\\test.png', 'https://example.com/a.png', 'nul.png', 'huge.png']) {
    assert.equal(await readApprovedImage(f.baseDir, file), null);
  }
  if (process.platform !== 'win32') {
    await symlink(path, join(f.baseDir, 'symlink.png'));
    assert.equal(await readApprovedImage(f.baseDir, 'symlink.png'), null);
    await link(path, join(f.baseDir, 'hard.png'));
    assert.equal(await readApprovedImage(f.baseDir, 'hard.png'), null);
    await rm(join(f.baseDir, 'hard.png'));
  }
  assert.deepEqual(await readApprovedImage(f.baseDir, 'test.png'), input);
  const owner = { chat: { kind: 'private', userId: '456', chatId: 'private:456' }, sessionId: 'fixture' };
  let gate = false, exposed;
  const settings = { enabled: true, outbox: f.baseDir };
  setup({
    config: () => ({ ownerQQ: '456', ext: { 'fishwatch-image-outbound': settings } }),
    tool: fn => { exposed = fn; }, defineTool: obj => obj,
    core: { hub: { turnSendersAllOwner: () => gate } },
  });
  assert.deepEqual(exposed({ ...owner, chat: { ...owner.chat, userId: '123' } }), []);
  assert.deepEqual(exposed({ ...owner, chat: { ...owner.chat, kind: 'group' } }), []);
  const [tool] = exposed(owner);
  assert.equal(tool.name, 'fishwatch_send_image');
  assert.equal((await tool.execute({ file: 'test.png' })).ok, false);
  gate = true;
  assert.equal((await tool.execute({ file: '../test.png' })).ok, false);
  settings.enabled = false;
  assert.deepEqual(exposed(owner), []);
  assert.equal((await tool.execute({ file: 'test.png' })).ok, false);

  let calls = 0;
  const send = createImageSender({
    getToken: () => writer,
    async fetchImpl(url, options) {
      assert.equal(url, 'http://127.0.0.1:18101/internal/proactive-image');
      const response = await instance.deliver(url, options);
      if (++calls === 1) { await response.body.cancel(); throw new Error('lost response'); }
      return response;
    },
  });
  assert.deepEqual(await send({ image: input, caption: text }), { ok: true });
  assert.equal(calls, 2);
  assert.equal((await (await instance.api('/v1/history?model=ake', 'watch')).json()).messages.length, 1);
});

test('native decoder creates two bounded JPEGs, strips EXIF, and rejects truncated images', {
  skip: process.env.FISHWATCH_TEST_NATIVE_IMAGES !== '1',
}, async t => {
  const { default: sharp } = await import('sharp');
  const dir = await mkdtemp(join(tmpdir(), 'fishwatch-native-'));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const store = createImageStore(dir);
  const canvas = () => sharp({ create: { width: 1820, height: 820, channels: 3, background: '#174b99' } });
  const png = await canvas().png().toBuffer();
  const jpg = await canvas().withMetadata({ orientation: 6 }).jpeg().toBuffer();
  for (const [format, bytes] of [['png', png],['jpg', jpg]]) {
    const source = imageInput({ format, base64: bytes.toString('base64') });
    const record = await store.save(source);
    assert.equal(record.status, 201);
    assert.equal((await store.save(source)).status, 200);
    for (const [key, cap] of [['thumb', 320], ['detail', 1440]]) {
      const blob = await store.load(record.meta, key);
      const meta = await sharp(blob).metadata();
      assert.equal(meta.format, 'jpeg');
      assert.equal(Math.max(meta.width, meta.height), cap);
      assert.equal(meta.width > meta.height, format === 'png');
      assert.equal(meta.exif, undefined);
      assert.equal(meta.icc, undefined);
    }
    const stored = join(dir, 'images', source.source, 'thumb.jpg');
    const corrupt = await readFile(stored);
    corrupt[corrupt.length - 1] ^= 1;
    await writeFile(stored, corrupt);
    assert.equal(await store.load(record.meta, 'thumb'), null);
  }
  const truncated = imageInput({ format: 'png', base64: png.subarray(0, 25).toString('base64') });
  assert.equal((await store.save(truncated)).status, 415);
});
