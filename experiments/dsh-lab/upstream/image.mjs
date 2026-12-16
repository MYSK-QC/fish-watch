import { createHash, randomUUID } from 'node:crypto';
import { mkdir, open, readFile, readdir, rename, rm, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

export const maxImageInput = 4 * 1024 * 1024;
const inputPixels = 16 * 1024 * 1024;
const maxStore = 128 * 1024 * 1024;
const png = Buffer.from('89504e470d0a1a0a', 'hex');
const jpg = Buffer.from('ffd8ff', 'hex');
const limits = {
  thumb: { pixels: 320, bytes: 128 * 1024 },
  detail: { pixels: 1440, bytes: 1536 * 1024 },
};
const hash = b => createHash('sha256').update(b).digest('hex');
const isHash = s => typeof s === 'string' && /^[a-f0-9]{64}$/.test(s);

export function imageInput(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input) ||
      !['jpg', 'png'].includes(input.format) || Object.keys(input).some(k => k !== 'format' && k !== 'base64') ||
      typeof input.base64 !== 'string' || input.base64.length > Math.ceil(maxImageInput / 3) * 4 ||
      !/^[A-Za-z0-9+/]+={0,2}$/.test(input.base64)) return null;
  const bytes = Buffer.from(input.base64, 'base64');
  if (bytes.length > maxImageInput || bytes.toString('base64') !== input.base64) return null;
  const prefix = input.format === 'png' ? png : jpg;
  if (!bytes.subarray(0, prefix.length).equals(prefix)) return null;
  return { bytes, format: input.format, source: hash(bytes) };
}

export function imageMetadata(meta) {
  if (!meta || !isHash(meta.source)) return false;
  return Object.entries(limits).every(([key, cap]) => {
    const p = meta[key];
    return p && isHash(p.sha256) && Number.isSafeInteger(p.bytes) && p.bytes > 0 && p.bytes <= cap.bytes &&
      [p.width, p.height].every(n => Number.isSafeInteger(n) && n > 0 && n <= cap.pixels);
  });
}

export function imageWire(meta) {
  if (!imageMetadata(meta)) return undefined;
  const wire = ({ bytes, width, height }) => ({ bytes, width, height });
  return { thumb: wire(meta.thumb), detail: wire(meta.detail) };
}

async function normalize(input) {
  const { default: sharp } = await import('sharp');
  const source = () => sharp(input.bytes, { limitInputPixels: inputPixels, failOn: 'warning' });
  const meta = await source().metadata();
  if (meta.format !== (input.format === 'jpg' ? 'jpeg' : 'png') || (meta.pages ?? 1) !== 1 ||
      !meta.width || !meta.height || meta.width > 8192 || meta.height > 8192 ||
      meta.width * meta.height > inputPixels) return null;
  const variants = {};
  for (const [key, cap] of Object.entries(limits)) {
    for (const quality of key === 'detail' ? [86, 74, 62] : [74, 54]) {
      const { data, info } = await source().rotate()
        .resize(cap.pixels, cap.pixels, { fit: 'inside', withoutEnlargement: true })
        .flatten({ background: '#ffffff' })
        .jpeg({ quality }).toBuffer({ resolveWithObject: true });
      if (data.length > cap.bytes) continue;
      variants[key] = { bytes: data, width: info.width, height: info.height };
      break;
    }
    if (!variants[key]) return null;
  }
  return variants;
}

export function createImageStore(baseDir, { transform = normalize } = {}) {
  const dir = join(baseDir, 'images');
  const fileFor = (base, variant) => join(base, variant + '.jpg');

  // Only the serialized inbox writer calls save. The pair becomes visible together.
  async function save(input) {
    await mkdir(dir, { recursive: true, mode: 0o700 });
    const target = join(dir, input.source);
    try {
      const cached = JSON.parse(await readFile(join(target, 'meta.json'), 'utf8'));
      if (cached.source === input.source && imageMetadata(cached) && await load(cached, 'thumb') &&
          await load(cached, 'detail')) return { status: 200, meta: cached };
      throw new Error('Image store is inconsistent');
    } catch (error) { if (error.code !== 'ENOENT') throw error; }

    let variants;
    try { variants = await transform(input); }
    catch (error) {
      // Missing/misinstalled decoder isn't a malformed user attachment.
      if (error.code === 'ERR_MODULE_NOT_FOUND' || error.message?.includes('Could not load the "sharp"')) throw error;
      return { status: 415 };
    }
    if (!variants || !Buffer.isBuffer(variants.thumb?.bytes) || !Buffer.isBuffer(variants.detail?.bytes)) return { status: 415 };
    const meta = { source: input.source };
    for (const key of Object.keys(limits)) {
      const { bytes, width, height } = variants[key];
      if (!bytes.subarray(0, 3).equals(jpg)) return { status: 415 };
      meta[key] = { width, height, bytes: bytes.length, sha256: hash(bytes) };
    }
    if (!imageMetadata(meta)) return { status: 415 };

    let used = meta.thumb.bytes + meta.detail.bytes;
    for (const item of await readdir(dir, { withFileTypes: true })) {
      if (!item.isDirectory()) continue;
      for (const key of Object.keys(limits)) {
        try { used += (await stat(fileFor(join(dir, item.name), key))).size; }
        catch (error) { if (error.code !== 'ENOENT') throw error; }
      }
      if (used > maxStore) return { status: 507 };
    }

    const temp = join(dir, '.' + randomUUID());
    try {
      await mkdir(temp, { mode: 0o700 });
      for (const key of Object.keys(limits)) {
        await writeFile(fileFor(temp, key), variants[key].bytes, { mode: 0o600, flag: 'wx' });
      }
      await writeFile(join(temp, 'meta.json'), JSON.stringify(meta), { mode: 0o600, flag: 'wx' });
      await rename(temp, target);
    } finally { await rm(temp, { recursive: true, force: true }); }
    return { status: 201, meta };
  }

  async function load(meta, variant) {
    if (!imageMetadata(meta) || !Object.hasOwn(limits, variant)) return null;
    const expected = meta[variant];
    let handle;
    try {
      handle = await open(fileFor(join(dir, meta.source), variant), 'r');
      const info = await handle.stat();
      if (!info.isFile() || info.size !== expected.bytes) return null;
      const bytes = Buffer.alloc(expected.bytes + 1);
      let offset = 0;
      while (offset < bytes.length) {
        const part = await handle.read(bytes, offset, bytes.length - offset, offset);
        if (!part.bytesRead) break;
        offset += part.bytesRead;
      }
      if (offset !== expected.bytes) return null;
      const result = bytes.subarray(0, offset);
      return hash(result) === expected.sha256 ? result : null;
    } catch (error) { if (error.code === 'ENOENT') return null; throw error; }
    finally { await handle?.close(); }
  }
  return { save, load };
}
