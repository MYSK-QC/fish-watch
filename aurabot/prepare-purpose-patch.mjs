/* Creates review copies only; never writes to the installed package or WatchAPI. */
import { createHash } from 'node:crypto';
import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const sourceHashes = {
  purpose: '95a588fe3302e9d4fcba2405c4170b773f1a34d2660a5bbae0b11efb18e1d8b8',
  entry: 'c30aea549f593472b247ba6014df494e0b86cf9de757aee7188e171106e1998a',
  watch: 'a94f9c4fed36afbf8e809fd876e32f0eb45aabc899c2e3b46b635775ee30be22',
};
const fingerprint = bytes => createHash('sha256').update(bytes).digest('hex');
function once(text, before, after) {
  const pos = text.indexOf(before);
  if (pos < 0 || text.indexOf(before, pos + before.length) >= 0) throw new Error('Expected a unique patch anchor');
  return text.slice(0, pos) + after + text.slice(pos + before.length);
}
function edit(text, transform) {
  const crlf = text.includes('\r\n');
  const updated = transform(text.replaceAll('\r\n', '\n'));
  return crlf ? updated.replaceAll('\n', '\r\n') : updated;
}

export function patchPurpose(source) {
  return edit(source, text => {
    let v = once(text, 'personaText, pet: petOf }) {', 'personaText, pet: petOf, watch: watchOf }) {');
    v = once(v, '  async function deliverByCarrier(text, purposeLabel) {\n    const su = carrierSettings()',
`  function purposeToWatch(cfg = getConfig()) {
    return cfg.ext?.['fishwatch-outbound']?.purposeToWatch === true
  }
  async function deliverByCarrier(text, purposeLabel) {
    if (purposeToWatch()) {
      try {
        const outbound = typeof watchOf === 'function' ? watchOf() : null
        const sent = await outbound?.dispatch?.({ text })
        if (sent?.ok === true) return 'sent'
      } catch {}
      // An uncertain delivery must never fall back to QQ or another recipient.
      log.warn?.('目的：FishWatch 投递未确认，不切换到其他渠道')
      return 'failed'
    }
    const su = carrierSettings()`);
    v = once(v, '  async function maybeNudge(cfg, state, now = Date.now()) {\n    const su',
      '  async function maybeNudge(cfg, state, now = Date.now()) {\n    // The old nudge watches QQ activity, not Watch replies. Do not cross channels.\n    if (purposeToWatch(cfg)) return false\n    const su');
    return v;
  });
}

export function patchPurposeEntry(source) {
  return edit(source, text => once(text, "      pet: () => api.use('pet'),",
    "      pet: () => api.use('pet'),\n      watch: () => api.use('fishwatch-outbound'),"));
}

export function patchWatchHistory(source) {
  return edit(source, text => {
    let v = once(text, "    save([...rows, { who: 'user', text }, { who: 'bot', text: body }])",
      "    save([...load(), { who: 'user', text }, { who: 'bot', text: body }])");
    v = once(v, '  return {}', `  return {
    rememberProactive({ id, text }) {
      const stableId = typeof id === 'string' && /^[\\da-f]{8}(?:-[\\da-f]{4}){3}-[\\da-f]{12}$/i.test(id)
      if (!stableId || typeof text !== 'string' || !text.trim()) return
      const rows = load()
      if (rows.some(row => row.id === id)) return
      save([...rows, { who: 'bot', id, text: text.trim().slice(0, 1000) }])
    },
  }`);
    return v;
  });
}

export async function prepare(packagePath, watchIndexPath, outPath) {
  const originals = await Promise.all([
    readFile(join(packagePath, 'src/purpose/module.js')),
    readFile(join(packagePath, 'src/modules/purpose/index.js')),
    readFile(watchIndexPath),
  ]);
  for (const [i, name] of ['purpose', 'entry', 'watch'].entries()) {
    if (fingerprint(originals[i]) !== sourceHashes[name]) {
      throw new Error(`Unsupported ${name} revision; no files written. Review the differences before preparing this version.`);
    }
  }
  const modified = [
    patchPurpose(originals[0].toString('utf8')),
    patchPurposeEntry(originals[1].toString('utf8')),
    patchWatchHistory(originals[2].toString('utf8')),
  ];
  await mkdir(outPath); // Must not exist; there is no in-place mode.
  const names = ['package/src/purpose/module.js', 'package/src/modules/purpose/index.js', 'modules/watchapi/index.mjs'];
  for (const [i, name] of names.entries()) {
    const target = join(outPath, name);
    await mkdir(dirname(target), { recursive: true });
    await writeFile(target, modified[i], { flag: 'wx' });
  }
  const plugin = join(outPath, 'modules/fishwatch-outbound');
  await mkdir(plugin);
  for (const name of ['index.mjs', 'module.json']) {
    await copyFile(fileURLToPath(new URL('./fishwatch-outbound/' + name, import.meta.url)), join(plugin, name));
  }
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url) {
  const [pkg, watch, out, ...rest] = process.argv.slice(2);
  if (!pkg || !watch || !out || rest.length) {
    console.error('Usage: node aurabot/prepare-purpose-patch.mjs <aurabot package directory> <WatchAPI index.mjs> <new staging directory>');
    process.exitCode = 2;
  } else {
    try {
      await prepare(resolve(pkg), resolve(watch), resolve(out));
      console.log('Review copies generated. No installed files were modified.');
    } catch (error) {
      console.error(error.message);
      process.exitCode = 1;
    }
  }
}
