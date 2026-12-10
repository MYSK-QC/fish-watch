import { createPrivateKey, randomUUID, sign } from 'node:crypto';
import { readFile, rename, rm, writeFile } from 'node:fs/promises';
import { connect } from 'node:http2';
import { join, resolve } from 'node:path';

export const tokenPattern = /^(?:[\da-f]{2}){16,128}$/i;
const topics = { ios: 'com.mysk.fishwatch', watchos: 'com.mysk.fishwatch.watchkitapp' };
const lifetime = 12 * 60 * 60;

export async function createPush(config, { dir, baseDir, now, transport, env = process.env }) {
  if (config == null) return null;
  const environment = config.environment;
  const platforms = new Set(config.platforms ?? ['ios']);
  if (!['production', 'sandbox'].includes(environment) || !platforms.size ||
      [...platforms].some(platform => !Object.hasOwn(topics, platform))) throw new Error('Invalid APNs config');
  if (!transport) {
    const { FISHWATCH_APNS_KEY_FILE: file, FISHWATCH_APNS_TEAM_ID: team, FISHWATCH_APNS_KEY_ID: keyId } = env;
    if (!file || !/^[A-Z0-9]{10}$/.test(team ?? '') || !/^[A-Z0-9]{10}$/.test(keyId ?? '')) {
      throw new Error('Set APNs key file, team ID and key ID first');
    }
    const privateKey = createPrivateKey(await readFile(resolve(baseDir, file)));
    if (privateKey.asymmetricKeyType !== 'ec' || privateKey.asymmetricKeyDetails.namedCurve !== 'prime256v1') {
      throw new Error('APNs requires a P-256 key');
    }
    const host = environment === 'production' ? 'api.push.apple.com' : 'api.sandbox.push.apple.com';
    let cached;
    transport = async ({ token, topic, payload }) => {
      const iat = Math.floor(now() / 1000);
      if (!cached || iat - cached.iat >= 45 * 60) {
        const encode = data => Buffer.from(JSON.stringify(data)).toString('base64url');
        const input = encode({ alg: 'ES256', kid: keyId }) + '.' + encode({ iss: team, iat });
        cached = { iat, bearer: input + '.' + sign('sha256', Buffer.from(input),
          { key: privateKey, dsaEncoding: 'ieee-p1363' }).toString('base64url') };
      }
      const client = connect('https://' + host);
      return new Promise((resolve, reject) => {
        const timer = setTimeout(() => client.destroy(new Error('APNs timeout')), 10_000);
        client.once('error', reject);
        client.once('close', () => clearTimeout(timer));
        const req = client.request({
          ':method': 'POST', ':path': '/3/device/' + token, authorization: 'bearer ' + cached.bearer,
          'apns-topic': topic, 'apns-push-type': 'alert', 'apns-priority': '10',
          'apns-expiration': String(iat + lifetime),
          'apns-collapse-id': payload.fishwatch.thread_id,
        });
        req.once('error', reject);
        let status;
        req.on('response', headers => { status = headers[':status']; });
        req.resume();
        req.on('end', () => { client.close(); resolve(status); });
        req.end(JSON.stringify(payload));
      }).finally(() => client.destroy());
    };
  }

  const file = join(dir, 'push-devices.json');
  const keyFor = (id, platform, installation) => JSON.stringify([id, platform, installation]);
  let registered = new Map();
  try {
    const records = JSON.parse(await readFile(file, 'utf8'));
    registered = new Map(records.map(r => [keyFor(r.id, r.platform, r.installation), r]));
  } catch (error) { if (error.code !== 'ENOENT') throw error; }
  let queue = Promise.resolve();
  function update(change) {
    const op = queue.then(async () => {
      const next = new Map(registered);
      if (!change(next)) return;
      const temp = file + '.' + randomUUID() + '.tmp';
      try {
        await writeFile(temp, JSON.stringify([...next.values()]), { mode: 0o600 });
        await rename(temp, file);
      } finally { await rm(temp, { force: true }); }
      registered = next;
    });
    queue = op.catch(() => {});
    return op;
  }

  function register(id, { token, platform, installation }) {
    const key = keyFor(id, platform, installation);
    return update(next => {
      if (!token) return next.delete(key);
      const clean = token.toLowerCase();
      const existing = next.get(key);
      if (existing?.token === clean) return false;
      // A token belongs to one registration for a topic, not to two accounts.
      for (const [other, row] of next) {
        if (row.platform === platform && row.token === clean) next.delete(other);
      }
      next.set(key, { id, platform, installation, token: clean });
      return true;
    });
  }

  async function alert(thread, row) {
    if (now() - row.at_ms > lifetime * 1000) return;
    const payload = {
      aps: { alert: { title: '鱼信', body: row.image ? '收到一张图片' : '收到一条新消息' }, sound: 'default', 'thread-id': thread.id },
      fishwatch: { thread_id: thread.id, model: thread.model },
    };
    const targets = [...registered.entries()].filter(([, r]) =>
      thread.readers.has(r.id) && row.recipient_ids.includes(r.id) && platforms.has(r.platform));
    await Promise.all(targets.map(async ([key, record]) => {
      try {
        const status = await transport({ token: record.token, topic: topics[record.platform], payload });
        if (status === 410) await update(next => next.get(key)?.token === record.token && next.delete(key));
        else if (status !== 200) console.warn('FishWatch APNs rejected a notification:', status);
      } catch { console.warn('FishWatch APNs delivery could not be attempted'); }
    }));
  }
  return { register, alert, platforms };
}
