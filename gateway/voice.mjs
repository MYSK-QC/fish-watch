import { createHash, randomUUID } from 'node:crypto';
import { mkdir, readFile, rename, readdir, rm, stat, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

export const maxVoiceBytes = 1024 * 1024;
const maxStoreBytes = 64 * maxVoiceBytes;
const mime = new Map([['wav', 'audio/wav'], ['mp3', 'audio/mpeg']]);
const hash = bytes => createHash('sha256').update(bytes).digest('hex');

function wavSeconds(b) {
  if (b.length < 44 || b.toString('ascii', 0, 4) !== 'RIFF' ||
      b.toString('ascii', 8, 12) !== 'WAVE' || b.readUInt32LE(4) !== b.length - 8) return null;
  let fmt, dataSize;
  for (let i = 12; i + 8 <= b.length;) {
    const size = b.readUInt32LE(i + 4), end = i + 8 + size;
    if (end > b.length) return null;
    const name = b.toString('ascii', i, i + 4);
    if (name === 'fmt ' && size >= 16) {
      const start = i + 8;
      const format = b.readUInt16LE(start), channels = b.readUInt16LE(start + 2);
      const sampleRate = b.readUInt32LE(start + 4), byteRate = b.readUInt32LE(start + 8);
      const frameBytes = b.readUInt16LE(start + 12), bits = b.readUInt16LE(start + 14);
      if (format !== 1 || channels < 1 || channels > 2 || bits !== 16 ||
          sampleRate < 8000 || sampleRate > 48000 ||
          frameBytes !== channels * 2 || byteRate !== sampleRate * frameBytes) return null;
      fmt = { byteRate, frameBytes };
    } else if (name === 'data') {
      dataSize = size;
    }
    i = end + (size % 2);
  }
  if (!fmt || !dataSize || dataSize % fmt.frameBytes !== 0) return null;
  return dataSize / fmt.byteRate;
}

function validMp3(b) {
  let i = 0;
  if (b.toString('ascii', 0, 3) === 'ID3') {
    if (b.length < 14 || b.subarray(6, 10).some(value => (value & 0x80) !== 0)) return false;
    i = 10 + (b[6] << 21) + (b[7] << 14) + (b[8] << 7) + b[9] + ((b[5] & 0x10) ? 10 : 0);
  }
  // Require a plausible MPEG Layer III frame, not just an ID3 prefix. The
  // platform decoder still makes the final decision about playability.
  return i + 32 < b.length && b[i] === 0xff && (b[i+1] & 0xe0) === 0xe0 &&
    (b[i+1] & 0x18) !== 0x08 && (b[i+1] & 0x06) === 0x02 &&
    (b[i+2] >> 4) > 0 && (b[i+2] >> 4) < 15 && (b[i+2] & 0x0c) !== 0x0c;
}

export function parseVoice(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input) || !mime.has(input.format) ||
      Object.keys(input).some(k => k !== 'format' && k !== 'base64') ||
      typeof input.base64 !== 'string' || !/^[\w+/]+={0,2}$/.test(input.base64) ||
      input.base64.length > Math.ceil(maxVoiceBytes / 3) * 4) return null;
  const bytes = Buffer.from(input.base64, 'base64');
  if (!bytes.length || bytes.length > maxVoiceBytes || bytes.toString('base64') !== input.base64) return null;
  const duration = input.format === 'wav' ? wavSeconds(bytes) : null;
  if (input.format === 'wav' ? duration == null || duration > 60 : !validMp3(bytes)) return null;
  return { bytes, meta: { format: input.format, bytes: bytes.length, sha256: hash(bytes),
    ...(duration != null ? { duration_ms: Math.round(duration * 1000) } : {}) } };
}

export function voiceMetadata(meta) {
  return meta && mime.has(meta.format) && Number.isSafeInteger(meta.bytes) && meta.bytes > 0 &&
    meta.bytes <= maxVoiceBytes && typeof meta.sha256 === 'string' && /^[a-f0-9]{64}$/.test(meta.sha256);
}

export function createVoiceStore(baseDir) {
  const dir = join(baseDir, 'voice');
  const name = meta => meta.sha256 + '.' + meta.format;

  // Called only inside the serialized inbox writer.
  async function save({ bytes, meta }) {
    await mkdir(dir, { recursive: true, mode: 0o700 });
    const path = join(dir, name(meta));
    try {
      const previous = await readFile(path);
      if (previous.length === meta.bytes && hash(previous) === meta.sha256) return true;
      throw new Error('Existing voice clip is corrupt');
    } catch (e) { if (e.code !== 'ENOENT') throw e; }
    let used = 0;
    for (const file of await readdir(dir)) {
      if (!/^[a-f0-9]{64}\.(mp3|wav)$/.test(file)) continue;
      used += (await stat(join(dir, file))).size;
      if (used + bytes.length > maxStoreBytes) return false;
    }
    const temp = join(dir, '.' + randomUUID() + '.tmp');
    try {
      await writeFile(temp, bytes, { mode: 0o600, flag: 'wx' });
      await rename(temp, path);
    } finally { await rm(temp, { force: true }); }
    return true;
  }

  async function load(meta) {
    if (!voiceMetadata(meta)) return null;
    try {
      const path = join(dir, name(meta));
      if ((await stat(path)).size !== meta.bytes) return null;
      const bytes = await readFile(path);
      if (bytes.length !== meta.bytes || hash(bytes) !== meta.sha256) return null;
      return { bytes, type: mime.get(meta.format) };
    } catch (e) { if (e.code === 'ENOENT') return null; throw e; }
  }
  return { save, load };
}
