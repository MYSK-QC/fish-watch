// Companion to ChatFlowSmoke.labContract(). Exercises the same fixture using
// the isolated gateway implementation and a synthetic, deliberately slow DSH.
import assert from 'node:assert/strict';
import { randomBytes } from 'node:crypto';
import { once } from 'node:events';
import { mkdtemp, readFile, rm } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { test } from 'node:test';
import { pathToFileURL } from 'node:url';

const fixture = JSON.parse(await readFile(new URL('./fixtures/dsh-lab.json', import.meta.url)));
const secret = () => randomBytes(32).toString('base64url');
const listen = async (server, port) => {
  server.listen(port, '127.0.0.1');
  await once(server, 'listening');
};
const stop = async server => {
  if (!server?.listening) return;
  const done = once(server, 'close');
  server.close();
  server.closeAllConnections();
  await done;
};

test('phone ACK precedes model answer, watch sees one reply through history', { timeout: 9000 }, async () => {
  const gatewayPath = process.env.FISHWATCH_LAB_MODULE;
  assert.ok(gatewayPath, 'Set FISHWATCH_LAB_MODULE to the isolated gateway.mjs');
  const { createLab, host, labPort, botId } = await import(pathToFileURL(resolve(gatewayPath)));
  assert.deepEqual([host, labPort, botId], ['127.0.0.1', 19100, fixture.body.model]);
  const config = { threadId: fixture.body.fishwatch_thread, phoneToken: secret(), watchToken: secret(),
    upstreamToken: secret(), upstreamPort: 19119, upstreamModel: 'local-test' };
  const calls = [];
  let release;
  const blocked = new Promise(resolve => { release = resolve; });
  const mock = createServer(async (req, res) => {
    let raw = '';
    req.setEncoding('utf8');
    for await (const chunk of req) raw += chunk;
    calls.push(JSON.parse(raw));
    await blocked;
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ choices: [{ message: { content: '模拟回复' } }] }));
  });
  const dir = await mkdtemp(join(tmpdir(), 'fishwatch-app-contract-'));
  let server;
  try {
    await listen(mock, config.upstreamPort);
    server = await createLab(config, dir);
    await listen(server, 0);
    const url = 'http://127.0.0.1:' + server.address().port;
    const post = () => fetch(url + fixture.path, {
      method: fixture.method, redirect: 'error', signal: AbortSignal.timeout(3000),
      headers: { 'Content-Type': 'application/json', Prefer: fixture.prefer, Authorization: 'Bearer ' + config.phoneToken },
      body: JSON.stringify(fixture.body),
    });
    const read = async () => {
      const response = await fetch(url + fixture.history, { redirect: 'error',
        headers: { Authorization: 'Bearer ' + config.watchToken }, signal: AbortSignal.timeout(2000) });
      assert.equal(response.status, 200);
      return response.json();
    };
    const receipt = await post();
    assert.equal(receipt.status, 202);
    const accepted = await receipt.json();
    assert.equal(accepted.message_id, fixture.body.client_msg_id.toLowerCase());
    assert.equal(accepted.thread_id, config.threadId.toLowerCase());
    assert.ok(Number.isFinite(accepted.at_ms) && accepted.at_ms > 0);
    const waiting = await read();
    assert.deepEqual(waiting.messages.map(x => x.text), ['异步测试']);
    assert.equal(waiting.reply_statuses[0].state, 'waiting');
    const retry = await post();
    assert.equal(retry.status, 202);
    assert.deepEqual(await retry.json(), accepted);
    release();
    let page;
    for (let i = 0; i < 60; i++) {
      await new Promise(resolve => setTimeout(resolve, 30));
      page = await read();
      if (page.messages.length === 2) break;
    }
    assert.deepEqual(page.messages.map(x => x.text), ['异步测试', '模拟回复']);
    assert.equal(page.messages[1].reply_to, accepted.message_id);
    assert.equal(page.reply_statuses[0].state, 'replied');
    assert.deepEqual(calls, [{ model: config.upstreamModel, messages: fixture.body.messages, stream: false }]);
  } finally {
    release();
    await stop(server);
    await stop(mock);
    await rm(dir, { force: true, recursive: true });
  }
});
