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
export function encodeQr(value: string): Int8Array[] {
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
  return matrix;
}

const QUADRANTS = " ▘▝▀▖▌▞▛▗▚▐▜▄▙▟█";
// Unicode's sextant range is in bitmap order, omitting four existing block characters.
const SEXTANTS = Array.from({ length: 64 }, (_, mask) => {
  if (mask === 0) return " ";
  if (mask === 21) return "▌";
  if (mask === 42) return "▐";
  if (mask === 63) return "█";
  return String.fromCodePoint(0x1fb00 + mask - 1 - Number(mask > 21) - Number(mask > 42));
});

export function renderTerminalQr(matrix: readonly Int8Array[], cellAspect: number, compact: boolean) {
  const quiet = 4, side = matrix.length + 2 * quiet;
  const aspect = cellAspect >= 0.5 && cellAspect <= 4 ? cellAspect : 2; // cell height / width in pixels
  // Sparse doubled columns break the finders. Use a finer module pitch when the compact grid undersamples.
  const compactPitch = 2 * aspect / 3;
  const bands = compact && (Math.abs(compactPitch - 1) < 0.08 || compactPitch >= 1.5) ? 3 : 2;
  const glyphs = bands === 3 ? SEXTANTS : QUADRANTS;
  // Fit a physical square on the subcell grid. Never sample fewer than one dot per module on either axis.
  const height = Math.ceil(Math.max(side / bands, side / (2 * aspect)));
  const width = Math.max(Math.ceil(side / 2), Math.round(height * aspect));
  const sampleAxis = (dots: number) => {
    const pitch = dots / side, whole = Math.floor(pitch);
    // With a nearly integral pitch, put the spare dots in the quiet zone, not through a finder pattern.
    const step = pitch - whole < 0.1 ? whole : pitch;
    const pad = step === pitch ? 0 : Math.floor((dots - step * side) / 2);
    return Array.from({ length: dots }, (_, i) => Math.floor((i + 0.5 - pad) / step) - quiet);
  };
  const cols = sampleAxis(width * 2), rows = sampleAxis(height * bands);
  const lines: string[] = [];
  for (let y = 0; y < height; y++) {
    let line = "";
    for (let x = 0; x < width; x++) {
      let mask = 0;
      for (let dy = 0; dy < bands; dy++) for (let dx = 0; dx < 2; dx++) {
        if (matrix[rows[y * bands + dy]]?.[cols[x * 2 + dx]] === 1) mask |= 1 << (dy * 2 + dx);
      }
      line += glyphs[mask];
    }
    lines.push(line);
  }
  return { width, lines };
}
