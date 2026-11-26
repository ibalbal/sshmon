/**
 * Zero-dependency ISO/IEC 18004 QR Code Matrix & SVG Path Engine.
 *
 * Supports UTF-8 Byte mode (`0100`), Versions 1–12 (21×21 up to 65×65, up to 367 UTF-8 bytes),
 * Error Correction Levels M (preferred) and L (automatic capacity fallback),
 * GF(256) Reed-Solomon (`0x11d`), finder/separator/alignment/timing patterns, dark module,
 * format BCH(15,5) (`0x537`, mask `0x5412`), version BCH(18,6) (`0x1f25` for v7+),
 * and full 8-mask ISO penalty evaluation.
 */

export type QrEccLevel = 'M' | 'L'

export interface QrMatrixResult {
  version: number
  size: number
  eccLevel: QrEccLevel
  mask: number
  modules: boolean[][]
}

interface VersionSpec {
  totalCodewords: number
  ecPerBlock: Record<QrEccLevel, number>
  numBlocks: Record<QrEccLevel, number>
  alignmentCoords: number[]
}

// ISO/IEC 18004 Table 9 & Annex E specifications for Versions 1–12
const VERSION_SPECS: Record<number, VersionSpec> = {
  1: {
    totalCodewords: 26,
    ecPerBlock: { L: 7, M: 10 },
    numBlocks: { L: 1, M: 1 },
    alignmentCoords: [],
  },
  2: {
    totalCodewords: 44,
    ecPerBlock: { L: 10, M: 16 },
    numBlocks: { L: 1, M: 1 },
    alignmentCoords: [6, 18],
  },
  3: {
    totalCodewords: 70,
    ecPerBlock: { L: 15, M: 26 },
    numBlocks: { L: 1, M: 1 },
    alignmentCoords: [6, 22],
  },
  4: {
    totalCodewords: 100,
    ecPerBlock: { L: 20, M: 18 },
    numBlocks: { L: 1, M: 2 },
    alignmentCoords: [6, 26],
  },
  5: {
    totalCodewords: 134,
    ecPerBlock: { L: 26, M: 24 },
    numBlocks: { L: 1, M: 2 },
    alignmentCoords: [6, 30],
  },
  6: {
    totalCodewords: 172,
    ecPerBlock: { L: 18, M: 16 },
    numBlocks: { L: 2, M: 4 },
    alignmentCoords: [6, 34],
  },
  7: {
    totalCodewords: 196,
    ecPerBlock: { L: 20, M: 18 },
    numBlocks: { L: 2, M: 4 },
    alignmentCoords: [6, 22, 38],
  },
  8: {
    totalCodewords: 242,
    ecPerBlock: { L: 24, M: 22 },
    numBlocks: { L: 2, M: 4 },
    alignmentCoords: [6, 24, 42],
  },
  9: {
    totalCodewords: 292,
    ecPerBlock: { L: 30, M: 22 },
    numBlocks: { L: 2, M: 5 },
    alignmentCoords: [6, 26, 46],
  },
  10: {
    totalCodewords: 346,
    ecPerBlock: { L: 18, M: 26 },
    numBlocks: { L: 4, M: 5 },
    alignmentCoords: [6, 28, 50],
  },
  11: {
    totalCodewords: 404,
    ecPerBlock: { L: 20, M: 30 },
    numBlocks: { L: 4, M: 5 },
    alignmentCoords: [6, 30, 54],
  },
  12: {
    totalCodewords: 466,
    ecPerBlock: { L: 24, M: 22 },
    numBlocks: { L: 4, M: 8 },
    alignmentCoords: [6, 32, 58],
  },
}

const MIN_VERSION = 1
const MAX_VERSION = 12

// Format indicator 2-bit codes (ISO/IEC 18004 Table 25: M = 00, L = 01)
const FORMAT_EC_BITS: Record<QrEccLevel, number> = {
  M: 0b00,
  L: 0b01,
}

// Precompute GF(256) log/exp tables for primitive polynomial x^8 + x^4 + x^3 + x^2 + 1 (0x11d)
const GF_EXP = new Uint8Array(512)
const GF_LOG = new Uint8Array(256)

;(() => {
  let x = 1
  for (let i = 0; i < 255; i++) {
    GF_EXP[i] = x
    GF_EXP[i + 255] = x
    GF_LOG[x] = i
    x <<= 1
    if (x & 0x100) {
      x ^= 0x11d
    }
  }
})()

export function gfMultiply(a: number, b: number): number {
  if (a === 0 || b === 0) return 0
  return GF_EXP[GF_LOG[a] + GF_LOG[b]]
}

function buildRsDivisor(degree: number): Uint8Array {
  // Stores coefficients of monic generator polynomial excluding leading x^degree term
  const result = new Uint8Array(degree)
  result[degree - 1] = 1
  let root = 1
  for (let i = 0; i < degree; i++) {
    for (let j = 0; j < degree; j++) {
      result[j] = gfMultiply(result[j], root)
      if (j + 1 < degree) {
        result[j] ^= result[j + 1]
      }
    }
    root = gfMultiply(root, 0x02)
  }
  return result
}

export function computeReedSolomonRemainder(data: Uint8Array, degree: number): Uint8Array {
  const divisor = buildRsDivisor(degree)
  const remainder = new Uint8Array(degree)
  for (let i = 0; i < data.length; i++) {
    const factor = data[i] ^ remainder[0]
    remainder.copyWithin(0, 1)
    remainder[degree - 1] = 0
    if (factor !== 0) {
      for (let j = 0; j < degree; j++) {
        remainder[j] ^= gfMultiply(divisor[j], factor)
      }
    }
  }
  return remainder
}

function getDataCodewordCapacity(version: number, ecc: QrEccLevel): number {
  const spec = VERSION_SPECS[version]
  return spec.totalCodewords - spec.ecPerBlock[ecc] * spec.numBlocks[ecc]
}

function getCharCountBitLength(version: number): number {
  return version <= 9 ? 8 : 16
}

function canFitBytePayload(byteLen: number, version: number, ecc: QrEccLevel): boolean {
  const dataCapacityBits = getDataCodewordCapacity(version, ecc) * 8
  const requiredBits = 4 + getCharCountBitLength(version) + byteLen * 8
  return requiredBits <= dataCapacityBits
}

function selectVersionAndEcc(
  byteLen: number,
  preferredEcc: QrEccLevel,
): { version: number; eccLevel: QrEccLevel } {
  const candidateLevels: QrEccLevel[] = preferredEcc === 'M' ? ['M', 'L'] : ['L']
  for (const ecc of candidateLevels) {
    for (let v = MIN_VERSION; v <= MAX_VERSION; v++) {
      if (canFitBytePayload(byteLen, v, ecc)) {
        return { version: v, eccLevel: ecc }
      }
    }
  }
  throw new RangeError(
    `QR payload too large (${byteLen} UTF-8 bytes); supported maximum for v1–v12 is 367 bytes`,
  )
}

function appendBits(buffer: number[], value: number, bitCount: number): void {
  for (let i = bitCount - 1; i >= 0; i--) {
    buffer.push((value >>> i) & 1)
  }
}

function encodeDataCodewords(payload: Uint8Array, version: number, ecc: QrEccLevel): Uint8Array {
  const capacityCodewords = getDataCodewordCapacity(version, ecc)
  const capacityBits = capacityCodewords * 8
  const bits: number[] = []

  // Byte mode indicator = 0100
  appendBits(bits, 0b0100, 4)
  appendBits(bits, payload.length, getCharCountBitLength(version))
  for (let i = 0; i < payload.length; i++) {
    appendBits(bits, payload[i], 8)
  }

  // Terminator (up to 4 zero bits)
  const terminatorLen = Math.min(4, capacityBits - bits.length)
  appendBits(bits, 0, terminatorLen)

  // Pad to byte boundary
  while (bits.length % 8 !== 0) {
    bits.push(0)
  }

  // Convert bits to bytes
  const codewords = new Uint8Array(capacityCodewords)
  const dataByteLen = bits.length >>> 3
  for (let i = 0; i < dataByteLen; i++) {
    let byteVal = 0
    for (let b = 0; b < 8; b++) {
      byteVal = (byteVal << 1) | bits[i * 8 + b]
    }
    codewords[i] = byteVal
  }

  // Alternate pad codewords 0xEC and 0x11
  for (let i = dataByteLen, padIdx = 0; i < capacityCodewords; i++, padIdx++) {
    codewords[i] = padIdx % 2 === 0 ? 0xec : 0x11
  }

  return codewords
}

function interleaveWithEcc(dataCodewords: Uint8Array, version: number, ecc: QrEccLevel): Uint8Array {
  const spec = VERSION_SPECS[version]
  const numBlocks = spec.numBlocks[ecc]
  const ecLen = spec.ecPerBlock[ecc]
  const totalCodewords = spec.totalCodewords

  const numShortBlocks = numBlocks - (totalCodewords % numBlocks)
  const shortBlockTotalLen = Math.floor(totalCodewords / numBlocks)
  const shortDataLen = shortBlockTotalLen - ecLen

  const dataBlocks: Uint8Array[] = []
  const ecBlocks: Uint8Array[] = []

  let offset = 0
  for (let b = 0; b < numBlocks; b++) {
    const blockDataLen = shortDataLen + (b < numShortBlocks ? 0 : 1)
    const blockData = dataCodewords.subarray(offset, offset + blockDataLen)
    offset += blockDataLen
    dataBlocks.push(blockData)
    ecBlocks.push(computeReedSolomonRemainder(blockData, ecLen))
  }

  const maxDataLen = shortDataLen + (numShortBlocks < numBlocks ? 1 : 0)
  const result = new Uint8Array(totalCodewords)
  let pos = 0

  for (let col = 0; col < maxDataLen; col++) {
    for (let b = 0; b < numBlocks; b++) {
      if (col < dataBlocks[b].length) {
        result[pos++] = dataBlocks[b][col]
      }
    }
  }

  for (let col = 0; col < ecLen; col++) {
    for (let b = 0; b < numBlocks; b++) {
      result[pos++] = ecBlocks[b][col]
    }
  }

  return result
}

export function computeFormatBits(ecc: QrEccLevel, mask: number): number {
  const data = (FORMAT_EC_BITS[ecc] << 3) | (mask & 0b111)
  let rem = data
  for (let i = 0; i < 10; i++) {
    rem = (rem << 1) ^ (((rem >>> 9) & 1) * 0x537)
  }
  return ((data << 10) | rem) ^ 0x5412
}

export function computeVersionBits(version: number): number {
  let rem = version
  for (let i = 0; i < 12; i++) {
    rem = (rem << 1) ^ (((rem >>> 11) & 1) * 0x1f25)
  }
  return (version << 12) | rem
}

function createGrid(size: number): { modules: boolean[][]; isFunction: boolean[][] } {
  const modules: boolean[][] = Array.from({ length: size }, () => Array<boolean>(size).fill(false))
  const isFunction: boolean[][] = Array.from({ length: size }, () => Array<boolean>(size).fill(false))
  return { modules, isFunction }
}

function setFunctionModule(
  modules: boolean[][],
  isFunction: boolean[][],
  row: number,
  col: number,
  dark: boolean,
): void {
  modules[row][col] = dark
  isFunction[row][col] = true
}

function drawFinderPattern(
  modules: boolean[][],
  isFunction: boolean[][],
  centerRow: number,
  centerCol: number,
): void {
  const size = modules.length
  for (let dy = -4; dy <= 4; dy++) {
    for (let dx = -4; dx <= 4; dx++) {
      const r = centerRow + dy
      const c = centerCol + dx
      if (r >= 0 && r < size && c >= 0 && c < size) {
        const dist = Math.max(Math.abs(dx), Math.abs(dy))
        setFunctionModule(modules, isFunction, r, c, dist !== 2 && dist !== 4)
      }
    }
  }
}

function drawAlignmentPattern(
  modules: boolean[][],
  isFunction: boolean[][],
  centerRow: number,
  centerCol: number,
): void {
  for (let dy = -2; dy <= 2; dy++) {
    for (let dx = -2; dx <= 2; dx++) {
      const dist = Math.max(Math.abs(dx), Math.abs(dy))
      setFunctionModule(modules, isFunction, centerRow + dy, centerCol + dx, dist !== 1)
    }
  }
}

function drawFormatInformation(
  modules: boolean[][],
  isFunction: boolean[][],
  ecc: QrEccLevel,
  mask: number,
): void {
  const size = modules.length
  const bits = computeFormatBits(ecc, mask)

  // First copy around top-left finder
  for (let i = 0; i <= 5; i++) {
    setFunctionModule(modules, isFunction, i, 8, ((bits >>> i) & 1) !== 0)
  }
  setFunctionModule(modules, isFunction, 7, 8, ((bits >>> 6) & 1) !== 0)
  setFunctionModule(modules, isFunction, 8, 8, ((bits >>> 7) & 1) !== 0)
  setFunctionModule(modules, isFunction, 8, 7, ((bits >>> 8) & 1) !== 0)
  for (let i = 9; i < 15; i++) {
    setFunctionModule(modules, isFunction, 8, 14 - i, ((bits >>> i) & 1) !== 0)
  }

  // Second copy split across top-right and bottom-left
  for (let i = 0; i < 8; i++) {
    setFunctionModule(modules, isFunction, 8, size - 1 - i, ((bits >>> i) & 1) !== 0)
  }
  for (let i = 8; i < 15; i++) {
    setFunctionModule(modules, isFunction, size - 15 + i, 8, ((bits >>> i) & 1) !== 0)
  }

  // Always-dark module
  setFunctionModule(modules, isFunction, size - 8, 8, true)
}

function drawFunctionPatterns(
  modules: boolean[][],
  isFunction: boolean[][],
  version: number,
  ecc: QrEccLevel,
): void {
  const size = modules.length

  // Timing patterns along row 6 and col 6
  for (let i = 0; i < size; i++) {
    const dark = i % 2 === 0
    setFunctionModule(modules, isFunction, 6, i, dark)
    setFunctionModule(modules, isFunction, i, 6, dark)
  }

  // Three 7x7 finder patterns + 1-module white separators (centered at 3,3 / 3,size-4 / size-4,3)
  drawFinderPattern(modules, isFunction, 3, 3)
  drawFinderPattern(modules, isFunction, 3, size - 4)
  drawFinderPattern(modules, isFunction, size - 4, 3)

  // Alignment patterns (skipping the 3 finder corners)
  const coords = VERSION_SPECS[version].alignmentCoords
  const count = coords.length
  for (let i = 0; i < count; i++) {
    for (let j = 0; j < count; j++) {
      const isFinderCorner =
        (i === 0 && j === 0) ||
        (i === 0 && j === count - 1) ||
        (i === count - 1 && j === 0)
      if (!isFinderCorner) {
        drawAlignmentPattern(modules, isFunction, coords[i], coords[j])
      }
    }
  }

  // Placeholder format info (reserves modules before codeword zigzag placement)
  drawFormatInformation(modules, isFunction, ecc, 0)

  // Version information blocks (v7+)
  if (version >= 7) {
    const vBits = computeVersionBits(version)
    for (let i = 0; i < 18; i++) {
      const dark = ((vBits >>> i) & 1) !== 0
      const a = size - 11 + (i % 3)
      const b = Math.floor(i / 3)
      setFunctionModule(modules, isFunction, a, b, dark)
      setFunctionModule(modules, isFunction, b, a, dark)
    }
  }
}

function drawCodewords(
  modules: boolean[][],
  isFunction: boolean[][],
  codewords: Uint8Array,
): void {
  const size = modules.length
  let bitIdx = 0
  const totalBits = codewords.length * 8

  for (let right = size - 1; right >= 1; right -= 2) {
    if (right === 6) {
      right = 5
    }
    const upward = ((right + 1) & 2) === 0
    for (let vert = 0; vert < size; vert++) {
      const row = upward ? size - 1 - vert : vert
      for (let j = 0; j < 2; j++) {
        const col = right - j
        if (!isFunction[row][col]) {
          let dark = false
          if (bitIdx < totalBits) {
            dark = ((codewords[bitIdx >>> 3] >>> (7 - (bitIdx & 7))) & 1) !== 0
            bitIdx++
          }
          modules[row][col] = dark
        }
      }
    }
  }
}

function shouldInvertMask(mask: number, row: number, col: number): boolean {
  switch (mask) {
    case 0:
      return (row + col) % 2 === 0
    case 1:
      return row % 2 === 0
    case 2:
      return col % 3 === 0
    case 3:
      return (row + col) % 3 === 0
    case 4:
      return (Math.floor(row / 2) + Math.floor(col / 3)) % 2 === 0
    case 5:
      return ((row * col) % 2) + ((row * col) % 3) === 0
    case 6:
      return (((row * col) % 2) + ((row * col) % 3)) % 2 === 0
    case 7:
      return (((row + col) % 2) + ((row * col) % 3)) % 2 === 0
    default:
      return false
  }
}

function cloneModules(modules: boolean[][]): boolean[][] {
  return modules.map((row) => row.slice())
}

function applyMask(modules: boolean[][], isFunction: boolean[][], mask: number): void {
  const size = modules.length
  for (let r = 0; r < size; r++) {
    for (let c = 0; c < size; c++) {
      if (!isFunction[r][c] && shouldInvertMask(mask, r, c)) {
        modules[r][c] = !modules[r][c]
      }
    }
  }
}

function finderPenaltyCountPatterns(runHistory: number[], size: number): number {
  const n = runHistory[1]
  const core =
    n > 0 &&
    runHistory[2] === n &&
    runHistory[3] === n * 3 &&
    runHistory[4] === n &&
    runHistory[5] === n
  if (!core) return 0
  const leftWhite = runHistory[0] >= n * 4 && runHistory[6] >= n ? 1 : 0
  const rightWhite = runHistory[6] >= n * 4 && runHistory[0] >= n ? 1 : 0
  void size
  return leftWhite + rightWhite
}

function finderPenaltyTerminateAndCount(
  currentRunColor: boolean,
  currentRunLength: number,
  runHistory: number[],
  size: number,
): number {
  let len = currentRunLength
  if (currentRunColor) {
    finderPenaltyAddHistory(len, runHistory, size)
    len = 0
  }
  len += size
  finderPenaltyAddHistory(len, runHistory, size)
  return finderPenaltyCountPatterns(runHistory, size)
}

function finderPenaltyAddHistory(currentRunLength: number, runHistory: number[], size: number): void {
  const adjusted = runHistory[0] === 0 ? currentRunLength + size : currentRunLength
  runHistory.copyWithin(1, 0, 6)
  runHistory[0] = adjusted
}

function computePenaltyScore(modules: boolean[][]): number {
  const size = modules.length
  let penalty = 0

  // N1 + N3 across rows
  for (let r = 0; r < size; r++) {
    let runColor = false
    let runX = 0
    const runHistory = [0, 0, 0, 0, 0, 0, 0]
    for (let c = 0; c < size; c++) {
      if (modules[r][c] === runColor) {
        runX++
        if (runX === 5) penalty += 3
        else if (runX > 5) penalty += 1
      } else {
        finderPenaltyAddHistory(runX, runHistory, size)
        if (!runColor) {
          penalty += finderPenaltyCountPatterns(runHistory, size) * 40
        }
        runColor = modules[r][c]
        runX = 1
      }
    }
    penalty += finderPenaltyTerminateAndCount(runColor, runX, runHistory, size) * 40
  }

  // N1 + N3 across columns
  for (let c = 0; c < size; c++) {
    let runColor = false
    let runY = 0
    const runHistory = [0, 0, 0, 0, 0, 0, 0]
    for (let r = 0; r < size; r++) {
      if (modules[r][c] === runColor) {
        runY++
        if (runY === 5) penalty += 3
        else if (runY > 5) penalty += 1
      } else {
        finderPenaltyAddHistory(runY, runHistory, size)
        if (!runColor) {
          penalty += finderPenaltyCountPatterns(runHistory, size) * 40
        }
        runColor = modules[r][c]
        runY = 1
      }
    }
    penalty += finderPenaltyTerminateAndCount(runColor, runY, runHistory, size) * 40
  }

  // N2: 2x2 blocks of identical color
  for (let r = 0; r < size - 1; r++) {
    for (let c = 0; c < size - 1; c++) {
      const color = modules[r][c]
      if (
        color === modules[r][c + 1] &&
        color === modules[r + 1][c] &&
        color === modules[r + 1][c + 1]
      ) {
        penalty += 3
      }
    }
  }

  // N4: dark module balance relative to 50%
  let darkCount = 0
  for (let r = 0; r < size; r++) {
    for (let c = 0; c < size; c++) {
      if (modules[r][c]) darkCount++
    }
  }
  const total = size * size
  const k = Math.max(0, Math.ceil(Math.abs(darkCount * 20 - total * 10) / total) - 1)
  penalty += k * 10

  return penalty
}

export function encodeQrCode(text: string, preferredEcc: QrEccLevel = 'M'): QrMatrixResult {
  const payload = new TextEncoder().encode(text)
  const { version, eccLevel } = selectVersionAndEcc(payload.length, preferredEcc)
  const size = 17 + version * 4

  const dataCodewords = encodeDataCodewords(payload, version, eccLevel)
  const allCodewords = interleaveWithEcc(dataCodewords, version, eccLevel)

  const { modules: baseModules, isFunction } = createGrid(size)
  drawFunctionPatterns(baseModules, isFunction, version, eccLevel)
  drawCodewords(baseModules, isFunction, allCodewords)

  let bestMask = 0
  let bestPenalty = Number.POSITIVE_INFINITY
  let bestModules: boolean[][] = baseModules

  for (let mask = 0; mask < 8; mask++) {
    const candidate = cloneModules(baseModules)
    applyMask(candidate, isFunction, mask)
    drawFormatInformation(candidate, isFunction, eccLevel, mask)
    const score = computePenaltyScore(candidate)
    if (score < bestPenalty) {
      bestPenalty = score
      bestMask = mask
      bestModules = candidate
    }
  }

  return {
    version,
    size,
    eccLevel,
    mask: bestMask,
    modules: bestModules,
  }
}

export function qrMatrixToSvgPath(
  modules: boolean[][],
  margin = 1,
): { path: string; viewBoxSize: number } {
  const size = modules.length
  const safeMargin = Math.max(0, Math.trunc(margin))
  const parts: string[] = []

  for (let r = 0; r < size; r++) {
    const row = modules[r]
    let c = 0
    while (c < size) {
      if (!row[c]) {
        c++
        continue
      }
      const start = c
      while (c < size && row[c]) {
        c++
      }
      const len = c - start
      parts.push(`M${start + safeMargin} ${r + safeMargin}h${len}v1h-${len}z`)
    }
  }

  return {
    path: parts.join(''),
    viewBoxSize: size + safeMargin * 2,
  }
}
