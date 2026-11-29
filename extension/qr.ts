const DATA_CAPACITY = [0, 17, 32, 53, 78, 106, 134];
const BLOCKS: readonly (readonly [number, number, number][])[] = [
  [],
  [[1, 26, 19]], [[1, 44, 34]], [[1, 70, 55]], [[1, 100, 80]], [[1, 134, 108]], [[2, 86, 68]],
];
const ALIGNMENT: readonly number[][] = [[], [], [6, 18], [6, 22], [6, 26], [6, 30], [6, 34]];
const GF_EXP = new Uint8Array(512);
const GF_LOG = new Uint8Array(256);
for (let i = 0, x = 1; i < 255; i++) {
  GF_EXP[i] = x;
  GF_LOG[x] = i;
  x <<= 1;
  if (x & 0x100) x ^= 0x11d;
}
for (let i = 255; i < GF_EXP.length; i++) GF_EXP[i] = GF_EXP[i - 255];

function multiply(a: number, b: number): number {
  return a === 0 || b === 0 ? 0 : GF_EXP[GF_LOG[a] + GF_LOG[b]];
}

function divisor(degree: number): Uint8Array {
  let polynomial = Uint8Array.of(1);
  for (let i = 0; i < degree; i++) {
    const next = new Uint8Array(polynomial.length + 1);
    for (let j = 0; j < polynomial.length; j++) {
      next[j] ^= polynomial[j];
      next[j + 1] ^= multiply(polynomial[j], GF_EXP[i]);
    }
    polynomial = next;
  }
  return polynomial;
}

function remainder(data: Uint8Array, degree: number): Uint8Array {
  const generator = divisor(degree);
  const result = new Uint8Array(degree);
  for (const byte of data) {
    const factor = byte ^ result[0];
    result.copyWithin(0, 1);
    result[degree - 1] = 0;
    for (let i = 0; i < degree; i++) result[i] ^= multiply(generator[i + 1], factor);
  }
  return result;
}

/** Byte-mode QR, ECC-L, mask 0; versions 1–6 cover pilan pairing URLs. */
export function renderQrHalfBlocks(value: string): { width: number; lines: string[] } {
  const bytes = Buffer.from(value, "utf8");
  const version = DATA_CAPACITY.findIndex((capacity, i) => i > 0 && bytes.length <= capacity);
  if (version < 1) throw new Error("配对链接超出二维码容量");

  const blocks = BLOCKS[version];
  const dataSize = blocks.reduce((sum, [count, , dataLength]) => sum + count * dataLength, 0);
  const bits: number[] = [];
  const appendBits = (number: number, count: number) => {
    for (let bit = count - 1; bit >= 0; bit--) bits.push((number >>> bit) & 1);
  };
  appendBits(0b0100, 4);
  appendBits(bytes.length, 8);
  for (const byte of bytes) appendBits(byte, 8);
  appendBits(0, Math.min(4, dataSize * 8 - bits.length));
  while (bits.length % 8) bits.push(0);

  const codewords: number[] = [];
  for (let i = 0; i < bits.length; i += 8) {
    codewords.push(bits.slice(i, i + 8).reduce((byte, bit) => (byte << 1) | bit, 0));
  }
  for (let pad = 0; codewords.length < dataSize; pad++) codewords.push(pad % 2 ? 0x11 : 0xec);

  const dataBlocks: Uint8Array[] = [];
  const eccBlocks: Uint8Array[] = [];
  let offset = 0;
  for (const [count, totalLength, dataLength] of blocks) {
    for (let i = 0; i < count; i++) {
      const data = Uint8Array.from(codewords.slice(offset, offset + dataLength));
      offset += dataLength;
      dataBlocks.push(data);
      eccBlocks.push(remainder(data, totalLength - dataLength));
    }
  }
  const interleaved: number[] = [];
  const maxDataLength = Math.max(...dataBlocks.map(block => block.length));
  for (let i = 0; i < maxDataLength; i++) for (const block of dataBlocks) if (i < block.length) interleaved.push(block[i]);
  for (let i = 0; i < eccBlocks[0].length; i++) for (const block of eccBlocks) if (i < block.length) interleaved.push(block[i]);

  const size = version * 4 + 17;
  const matrix = Array.from({ length: size }, () => new Int8Array(size).fill(-1));
  const reserved = Array.from({ length: size }, () => new Uint8Array(size));
  const set = (row: number, col: number, value: number) => {
    if (row >= 0 && row < size && col >= 0 && col < size) {
      matrix[row][col] = value;
      reserved[row][col] = 1;
    }
  };

  const finder = (top: number, left: number) => {
    for (let row = -1; row <= 7; row++) for (let col = -1; col <= 7; col++) {
      const dark = row >= 0 && row <= 6 && col >= 0 && col <= 6 &&
        (row === 0 || row === 6 || col === 0 || col === 6 || (row >= 2 && row <= 4 && col >= 2 && col <= 4));
      set(top + row, left + col, dark ? 1 : 0);
    }
  };
  finder(0, 0);
  finder(0, size - 7);
  finder(size - 7, 0);
  for (let i = 8; i < size - 8; i++) {
    set(6, i, i % 2 === 0 ? 1 : 0);
    set(i, 6, i % 2 === 0 ? 1 : 0);
  }
  for (const row of ALIGNMENT[version]) for (const col of ALIGNMENT[version]) {
    if (reserved[row][col]) continue;
    for (let dr = -2; dr <= 2; dr++) for (let dc = -2; dc <= 2; dc++) {
      set(row + dr, col + dc, Math.abs(dr) === 2 || Math.abs(dc) === 2 || (dr === 0 && dc === 0) ? 1 : 0);
    }
  }

  // Reserve both format-information copies and the fixed dark module before placing data.
  for (let i = 0; i <= 5; i++) set(8, i, 0);
  set(8, 7, 0); set(8, 8, 0); set(7, 8, 0);
  for (let i = 9; i <= 14; i++) set(14 - i, 8, 0);
  for (let i = 0; i <= 6; i++) set(size - 1 - i, 8, 0);
  for (let i = 7; i <= 14; i++) set(8, size - 15 + i, 0);
  set(size - 8, 8, 1);

  let bitIndex = 0;
  let upward = true;
  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let step = 0; step < size; step++) {
      const row = upward ? size - 1 - step : step;
      for (const col of [right, right - 1]) {
        if (!reserved[row][col]) {
          const byte = interleaved[bitIndex >>> 3] ?? 0;
          const bit = (byte >>> (7 - (bitIndex & 7))) & 1;
          matrix[row][col] = bit ^ ((row + col) % 2 === 0 ? 1 : 0);
          bitIndex++;
        }
      }
    }
    upward = !upward;
  }

  // ECC-L with mask 0 has format codeword 0x77c4.
  const formatBit = (index: number) => (0x77c4 >>> (14 - index)) & 1;
  for (let i = 0; i <= 5; i++) set(8, i, formatBit(i));
  set(8, 7, formatBit(6)); set(8, 8, formatBit(7)); set(7, 8, formatBit(8));
  for (let i = 9; i <= 14; i++) set(14 - i, 8, formatBit(i));
  for (let i = 0; i <= 7; i++) set(8, size - 1 - i, (0x77c4 >>> i) & 1);
  for (let i = 8; i <= 14; i++) set(size - 15 + i, 8, (0x77c4 >>> i) & 1);
  set(size - 8, 8, 1);

  if (matrix.some(row => row.some(cell => cell < 0))) throw new Error("二维码矩阵未完整填充");
  const quiet = 4;
  const width = size + quiet * 2;
  const darkAt = (row: number, col: number) => row >= quiet && row < size + quiet && col >= quiet && col < size + quiet && matrix[row - quiet][col - quiet] === 1;
  const lines: string[] = [];
  for (let row = 0; row < width; row += 2) {
    let line = "\x1b[48;2;255;255;255m\x1b[38;2;0;0;0m";
    for (let col = 0; col < width; col++) {
      const top = darkAt(row, col);
      const bottom = row + 1 < width && darkAt(row + 1, col);
      line += [" ", "▀", "▄", "█"][Number(top) + 2 * Number(bottom)];
    }
    lines.push(`${line}\x1b[0m`);
  }
  return { width, lines };
}
