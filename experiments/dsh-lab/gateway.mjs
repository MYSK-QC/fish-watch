import { createHash } from 'node:crypto';
import { chmod, mkdir, realpath } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { createGateway } from './upstream/index.mjs';
import { uuid } from './upstream/history.mjs';

export const host = '127.0.0.1';
export const labPort = 19100;
export const botId = 'dsh-lab';
const root = dirname(fileURLToPath(import.meta.url));
const secret = /^[A-Za-z0-9_-]{32,128}$/;
const name = /^[A-Za-z0-9_.-]{1,80}$/;
const endpoints = new Set([
  'GET /health', 'GET /v1/models',
  'POST /v1/chat/completions', 'GET /v1/history', 'GET /messages', 'GET /v1/inbox',
]);

function parseOptions(o) {
  const { threadId, phoneToken, watchToken, upstreamToken, upstreamPort = 19110,
    upstreamModel = 'default', preset = '' } = o;
  const tokens = [phoneToken, watchToken, upstreamToken];
  if (typeof threadId !== 'string' || !uuid.test(threadId) || tokens.some(t => typeof t !== 'string' || !secret.test(t))
    || new Set(tokens).size !== 3 || !Number.isInteger(upstreamPort)
    || upstreamPort < 19110 || upstreamPort > 19119
    || typeof upstreamModel !== 'string' || !name.test(upstreamModel)
    || typeof preset !== 'string' || (preset && !name.test(preset))) {
    throw new Error('Invalid lab config: use an isolated DSH port, a UUID and three distinct lab secrets');
  }
  return { threadId: threadId.toLowerCase(), phoneToken, watchToken, upstreamToken,
    upstreamPort, upstreamModel, preset };
}

// Model discovery only: no chat generation, session headers, history files or retries.
export async function preflight(options) {
  const c = parseOptions(options);
  const signal = AbortSignal.timeout(3000);
  const result = (ok, code) => ({ ok, code, scope: 'model-list-only' });
  let response;
  try {
    response = await fetch('http://' + host + ':' + c.upstreamPort + '/v1/models', {
      signal, redirect: 'manual', headers: { Authorization: 'Bearer ' + c.upstreamToken },
    });
    if ([401, 403].includes(response.status)) return result(false, 'unauthorized');
    if ([404, 405, 501].includes(response.status)) return result(false, 'discovery_unsupported');
    if (response.status >= 300 && response.status < 400) return result(false, 'redirect_refused');
    if (response.status !== 200) return result(false, 'http_error');
    const chunks = [];
    let size = 0;
    for await (const chunk of response.body) {
      if ((size += chunk.length) > 256 * 1024) return result(false, 'response_too_large');
      chunks.push(chunk);
    }
    let list;
    try { list = JSON.parse(Buffer.concat(chunks).toString('utf8')).data; }
    catch { return result(false, 'invalid_discovery'); }
    if (!Array.isArray(list) || list.some(m => typeof m?.id !== 'string' || !m.id)) {
      return result(false, 'invalid_discovery');
    }
    return list.some(m => m.id === c.upstreamModel)
      ? result(true, 'model_listed') : result(false, 'model_not_listed');
  } catch {
    return result(false, signal.aborted ? 'timeout' : 'unreachable');
  } finally {
    if (response?.body && !response.bodyUsed) await response.body.cancel().catch(() => {});
  }
}

export async function createLab(options, baseDir) {
  const c = parseOptions(options);
  const base = await realpath(baseDir);
  const dataDir = join(base, 'fishwatch-dsh-lab-data-' + c.threadId);
  await mkdir(dataDir, { mode: 0o700 });
  await chmod(dataDir, 0o700).catch(error => {
    if (process.platform !== 'win32') throw error;
  });
  return boot(c, base, dataDir);
}

export async function reopenLab(options, baseDir) {
  const c = parseOptions(options);
  const base = await realpath(baseDir);
  const dataDir = join(base, 'fishwatch-dsh-lab-data-' + c.threadId);
  if (await realpath(dataDir) !== dataDir) throw new Error('Lab data must not be redirected');
  return boot(c, base, dataDir);
}

async function boot(c, baseDir, dataDir) {
  const endpoint = 'http://' + host + ':' + c.upstreamPort + '/v1/chat/completions';
  const cfg = {
    dataDir,
    routes: [{ id: botId, label: '鱼信独立测试', protocol: 'openai', port: c.upstreamPort }],
    token: [
      { id: 'lab-phone', tokenHash: hash(c.phoneToken) },
      { id: 'lab-watch', tokenHash: hash(c.watchToken) },
    ],
    history: [{ id: c.threadId, model: botId, deviceIds: ['lab-phone', 'lab-watch'] }],
    pairingEnabled: false,
    requireTextReceipt: true,
  };
  function directDSH(url, init) {
    if (url.href !== endpoint || init.method !== 'POST') {
      throw new Error('Unexpected upstream');
    }
    const body = JSON.parse(init.body);
    const m = Array.isArray(body.messages) ? body.messages.at(-1) : null;
    if (!m || m.role !== 'user' || typeof m.content !== 'string' ||
      !m.content.trim() || m.content.length > 16000) throw new Error('Text-only lab');
    // Backend owns context for this dedicated session; never seed it with client history.
    // Do not forward client-chosen models, tool options, credentials, URLs or arbitrary headers.
    const headers = {
      'Content-Type': 'application/json',
      Authorization: 'Bearer ' + c.upstreamToken,
      'X-Session-Id': 'fishwatch-lab-' + c.threadId,
      ...(c.preset ? { 'X-Agent-Preset': c.preset } : {}),
    };
    return fetch(endpoint, {
      method: 'POST', headers, signal: init.signal, redirect: 'error',
      body: JSON.stringify({ model: c.upstreamModel, messages: [m].map(({ content }) =>
        ({ role: 'user', content })), stream: false }),
    });
  }
  const server = await createGateway(cfg, { baseDir, fetchImpl: directDSH });
  const [handle] = server.listeners('request');
  server.removeAllListeners('request');
  server.on('request', (req, res) => {
    let key;
    try { key = req.method + ' ' + new URL(req.url, 'http://' + host).pathname; }
    catch { res.writeHead(400).end(); return; }
    if (!endpoints.has(key)) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'Not available in the text-only lab' }));
      return;
    }
    handle(req, res);
  });
  return server;
}

function hash(s) { return createHash('sha256').update(s).digest('hex'); }

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const options = {
    threadId: process.env.LAB_THREAD_ID,
    phoneToken: process.env.LAB_PHONE_TOKEN,
    watchToken: process.env.LAB_WATCH_TOKEN,
    upstreamToken: process.env.LAB_DSH_TOKEN,
    upstreamPort: Number(process.env.LAB_DSH_PORT || '19110'),
    upstreamModel: process.env.LAB_DSH_MODEL || 'default',
    preset: process.env.LAB_DSH_PRESET || '',
  };
  const args = process.argv.slice(2);
  if (args.length > 1 || (args.length && !['--resume', '--check'].includes(args[0]))) {
    console.error('Usage: node gateway.mjs [--check | --resume]');
    process.exitCode = 2;
  } else if (args[0] === '--check') {
    try {
      const result = await preflight(options);
      console.log(JSON.stringify(result));
      if (!result.ok) process.exitCode = 1;
    } catch {
      console.log(JSON.stringify({ ok: false, code: 'invalid_config', scope: 'model-list-only' }));
      process.exitCode = 2;
    }
  } else {
    try {
      const server = await (args[0] === '--resume' ? reopenLab : createLab)(options, root);
      server.on('error', () => { console.error('Lab port unavailable'); process.exitCode = 1; });
      server.listen(labPort, host, () => console.log('FishWatch DSH lab: http://' + host + ':' + labPort));
    } catch {
      console.error('Lab start failed. Check lab variables and data directory. Use --resume only for this lab.');
      process.exitCode = 1;
    }
  }
}
