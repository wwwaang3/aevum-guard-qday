// Zero-dependency Ethereum Keccak-256, ABI Codec, and QDay JSON-RPC Helper
// Verified bit-for-bit against Foundry `cast keccak` and `cast calldata`.

const MASK64 = (1n << 64n) - 1n;

const RC = [
  0x0000000000000001n, 0x0000000000008082n, 0x800000000000808an, 0x8000000080008000n,
  0x000000000000808bn, 0x0000000080000001n, 0x8000000080008081n, 0x8000000000008009n,
  0x000000000000008an, 0x0000000000000088n, 0x0000000080008009n, 0x000000008000000an,
  0x000000008000808bn, 0x800000000000008bn, 0x8000000000008089n, 0x8000000000008003n,
  0x8000000000008002n, 0x8000000000000080n, 0x000000000000800an, 0x800000008000000an,
  0x8000000080008081n, 0x8000000000008080n, 0x0000000080000001n, 0x8000000080008008n,
];

const ROT = [
  0, 1, 62, 28, 27,
  36, 44, 6, 55, 20,
  3, 10, 43, 25, 39,
  41, 45, 15, 21, 8,
  18, 2, 61, 56, 14,
];

function rotl64(x, n) {
  if (n === 0) return x;
  return ((x << BigInt(n)) | (x >> BigInt(64 - n))) & MASK64;
}

function keccakF1600(state) {
  const C = new Array(5);
  const D = new Array(5);
  const B = new Array(25);

  for (let round = 0; round < 24; round++) {
    for (let x = 0; x < 5; x++) {
      C[x] = state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20];
    }
    for (let x = 0; x < 5; x++) {
      D[x] = C[(x + 4) % 5] ^ rotl64(C[(x + 1) % 5], 1);
    }
    for (let i = 0; i < 25; i++) {
      state[i] ^= D[i % 5];
    }

    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 5; y++) {
        const idx = x + 5 * y;
        const newIdx = y + 5 * ((2 * x + 3 * y) % 5);
        B[newIdx] = rotl64(state[idx], ROT[idx]);
      }
    }

    for (let x = 0; x < 5; x++) {
      for (let y = 0; y < 5; y++) {
        const idx = x + 5 * y;
        state[idx] = B[idx] ^ ((~B[((x + 1) % 5) + 5 * y]) & B[((x + 2) % 5) + 5 * y]);
      }
    }

    state[0] ^= RC[round];
  }
}

export function hexToBytes(hex) {
  const clean = hex.startsWith('0x') ? hex.slice(2) : hex;
  if (clean.length % 2 !== 0) throw new Error('Invalid hex length');
  const out = new Uint8Array(clean.length / 2);
  for (let i = 0; i < out.length; i++) {
    out[i] = parseInt(clean.slice(i * 2, i * 2 + 2), 16);
  }
  return out;
}

export function bytesToHex(bytes, withPrefix = true) {
  let out = withPrefix ? '0x' : '';
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, '0');
  }
  return out;
}

export function utf8ToBytes(str) {
  return new TextEncoder().encode(str);
}

export function keccak256Bytes(inputBytes) {
  const rate = 136; // 1088 bits
  const paddedLen = Math.ceil((inputBytes.length + 1) / rate) * rate;
  const padded = new Uint8Array(paddedLen);
  padded.set(inputBytes);
  padded[inputBytes.length] ^= 0x01; // Ethereum Keccak-256 domain separator
  padded[paddedLen - 1] ^= 0x80;

  const state = new Array(25).fill(0n);

  for (let offset = 0; offset < paddedLen; offset += rate) {
    for (let lane = 0; lane < 17; lane++) {
      let val = 0n;
      const base = offset + lane * 8;
      for (let b = 0; b < 8; b++) {
        val |= BigInt(padded[base + b]) << BigInt(b * 8);
      }
      state[lane] ^= val;
    }
    keccakF1600(state);
  }

  const digest = new Uint8Array(32);
  for (let lane = 0; lane < 4; lane++) {
    let val = state[lane];
    for (let b = 0; b < 8; b++) {
      digest[lane * 8 + b] = Number((val >> BigInt(b * 8)) & 0xffn);
    }
  }
  return digest;
}

export function keccak256(input) {
  const bytes =
    input instanceof Uint8Array
      ? input
      : typeof input === 'string' && input.startsWith('0x')
        ? hexToBytes(input)
        : utf8ToBytes(String(input));
  return bytesToHex(keccak256Bytes(bytes));
}

export function fnSelector(signature) {
  return keccak256(utf8ToBytes(signature)).slice(0, 10);
}

// -----------------------------------------------------------------------------
// ABI Encoding / Decoding
// -----------------------------------------------------------------------------

export function isAddress(addr) {
  return typeof addr === 'string' && /^0x[0-9a-fA-F]{40}$/.test(addr);
}

function padWord(hexNoPrefix) {
  return hexNoPrefix.toLowerCase().padStart(64, '0');
}

function encodeUint256(value) {
  const v = BigInt(value);
  if (v < 0n) throw new Error('Negative uint value');
  return padWord(v.toString(16));
}

function encodeAddress(addr) {
  if (!isAddress(addr)) throw new Error(`Invalid address: ${addr}`);
  return padWord(addr.slice(2));
}

function encodeBytes32(val) {
  if (typeof val !== 'string' || !/^0x[0-9a-fA-F]{64}$/.test(val)) {
    throw new Error(`Invalid bytes32: ${val}`);
  }
  return val.slice(2).toLowerCase();
}

function isDynamicType(param) {
  const t = typeof param === 'string' ? param : param.type;
  if (t === 'string' || t === 'bytes' || t.endsWith('[]')) return true;
  if (t === 'tuple') {
    return (param.components || []).some((c) => isDynamicType(c));
  }
  return false;
}

function encodeSingle(param, value) {
  const t = typeof param === 'string' ? param : param.type;

  if (t === 'address') return encodeAddress(value);
  if (t === 'bool') return encodeUint256(value ? 1n : 0n);
  if (t === 'bytes32') return encodeBytes32(value);
  if (/^uint\d*$/.test(t)) return encodeUint256(value);

  if (t === 'string' || t === 'bytes') {
    const rawBytes =
      t === 'string' ? utf8ToBytes(String(value)) : hexToBytes(String(value));
    const lenWord = encodeUint256(rawBytes.length);
    const paddedBytesLen = Math.ceil(rawBytes.length / 32) * 32;
    const buf = new Uint8Array(paddedBytesLen);
    buf.set(rawBytes);
    return lenWord + bytesToHex(buf, false);
  }

  if (t.endsWith('[]')) {
    const baseType = t.slice(0, -2);
    const elemParam =
      typeof param === 'string'
        ? baseType
        : { ...param, type: baseType };
    const arr = Array.isArray(value) ? value : [];
    const lenWord = encodeUint256(arr.length);
    if (arr.length === 0) return lenWord;
    return lenWord + encodeTupleValues(arr.map(() => elemParam), arr);
  }

  if (t === 'tuple') {
    return encodeTupleValues(param.components || [], value);
  }

  throw new Error(`Unsupported ABI type: ${t}`);
}

export function encodeTupleValues(params, values) {
  const heads = [];
  const tails = [];
  let headSizeBytes = 0;

  const dynamicFlags = params.map((p) => isDynamicType(p));
  for (let i = 0; i < params.length; i++) {
    if (dynamicFlags[i]) {
      headSizeBytes += 32;
    } else {
      const encoded = encodeSingle(params[i], values[i]);
      headSizeBytes += encoded.length / 2;
      heads[i] = encoded;
    }
  }

  let currentTailOffset = headSizeBytes;
  for (let i = 0; i < params.length; i++) {
    if (dynamicFlags[i]) {
      heads[i] = encodeUint256(currentTailOffset);
      const tail = encodeSingle(params[i], values[i]);
      tails.push(tail);
      currentTailOffset += tail.length / 2;
    }
  }

  return heads.join('') + tails.join('');
}

export function encodeFunctionCall(signature, params, values) {
  return fnSelector(signature) + encodeTupleValues(params, values);
}

export function decodeUint256(hexData) {
  const clean = hexData.startsWith('0x') ? hexData.slice(2) : hexData;
  if (!clean) return 0n;
  return BigInt('0x' + clean.slice(0, 64));
}

export function decodeAbiString(hexData) {
  const clean = hexData.startsWith('0x') ? hexData.slice(2) : hexData;
  if (clean.length < 128) return '';
  const offsetBytes = Number(BigInt('0x' + clean.slice(0, 64)));
  const lenHexOffset = offsetBytes * 2;
  const len = Number(BigInt('0x' + clean.slice(lenHexOffset, lenHexOffset + 64)));
  const strHex = clean.slice(lenHexOffset + 64, lenHexOffset + 64 + len * 2);
  return new TextDecoder().decode(hexToBytes('0x' + strHex));
}

export function formatTokenAmount(rawBigInt, decimals = 6, maxFraction = 6) {
  const neg = rawBigInt < 0n;
  const val = neg ? -rawBigInt : rawBigInt;
  const base = 10n ** BigInt(decimals);
  const whole = val / base;
  const frac = val % base;
  const wholeFormatted = whole.toString().replace(/\B(?=(\d{3})+(?!\d))/g, ',');
  const fracStr = frac.toString().padStart(decimals, '0').slice(0, maxFraction);
  return `${neg ? '-' : ''}${wholeFormatted}.${fracStr}`;
}

export function parseTokenAmount(str, decimals = 6) {
  const trimmed = String(str ?? '').trim();
  if (!/^\d+(\.\d+)?$/.test(trimmed)) {
    throw new Error(`Invalid token amount: "${trimmed}"`);
  }
  const [whole, frac = ''] = trimmed.split('.');
  if (frac.length > decimals) {
    throw new Error(`Too many decimal places (max ${decimals})`);
  }
  const paddedFrac = frac.padEnd(decimals, '0');
  return BigInt(whole) * 10n ** BigInt(decimals) + BigInt(paddedFrac || '0');
}

// -----------------------------------------------------------------------------
// QDay Aevum Testnet JSON-RPC Client
// -----------------------------------------------------------------------------

export const QDAY_TESTNET = {
  chainId: 44005,
  chainIdHex: '0xabe5',
  chainName: 'QDay Aevum Testnet',
  rpcUrl: 'https://rpc-test.qday.info',
  wsUrl: 'wss://rpc-test.qday.info',
  explorerUrl: 'https://explorer-test.qday.info',
  faucetUrl: 'https://faucet.qday.info',
  tUSD8Address: '0x456569838f1d43009A91ebA4263147Afd7233483',
  nativeCurrency: { name: 'tQDAY', symbol: 'tQDAY', decimals: 18 },
};

export async function jsonRpc(method, params = [], rpcUrl = QDAY_TESTNET.rpcUrl) {
  const res = await fetch(rpcUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: Date.now(), method, params }),
  });
  if (!res.ok) {
    throw new Error(`RPC HTTP ${res.status}`);
  }
  const json = await res.json();
  if (json.error) {
    throw new Error(json.error.message || 'JSON-RPC Error');
  }
  return json.result;
}

export async function ethCall(to, data, rpcUrl = QDAY_TESTNET.rpcUrl) {
  return jsonRpc('eth_call', [{ to, data }, 'latest'], rpcUrl);
}
