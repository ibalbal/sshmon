const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

// uuid.NameSpaceOID (6ba7b812-9dad-11d1-80b4-00c04fd430c8)
const NAMESPACE_OID = new Uint8Array([
  0x6b, 0xa7, 0xb8, 0x12,
  0x9d, 0xad, 0x11, 0xd1,
  0x80, 0xb4, 0x00, 0xc0,
  0x4f, 0xd4, 0x30, 0xc8,
])

const encoder = new TextEncoder()

function rotl(value: number, shift: number): number {
  return ((value << shift) | (value >>> (32 - shift))) >>> 0
}

function sha1Bytes(input: Uint8Array): Uint8Array {
  const msgLen = input.length
  const bitLen = msgLen * 8
  const padZeroCount = (55 - (msgLen % 64) + 64) % 64
  const totalLen = msgLen + 1 + padZeroCount + 8

  const buf = new Uint8Array(totalLen)
  buf.set(input, 0)
  buf[msgLen] = 0x80

  const view = new DataView(buf.buffer)
  view.setUint32(totalLen - 8, Math.floor(bitLen / 0x100000000) >>> 0, false)
  view.setUint32(totalLen - 4, bitLen >>> 0, false)

  let h0 = 0x67452301
  let h1 = 0xefcdab89
  let h2 = 0x98badcfe
  let h3 = 0x10325476
  let h4 = 0xc3d2e1f0

  const w = new Uint32Array(80)

  for (let offset = 0; offset < totalLen; offset += 64) {
    for (let i = 0; i < 16; i++) {
      w[i] = view.getUint32(offset + i * 4, false)
    }
    for (let i = 16; i < 80; i++) {
      const n = (w[i - 3] ?? 0) ^ (w[i - 8] ?? 0) ^ (w[i - 14] ?? 0) ^ (w[i - 16] ?? 0)
      w[i] = rotl(n >>> 0, 1)
    }

    let a = h0
    let b = h1
    let c = h2
    let d = h3
    let e = h4

    for (let i = 0; i < 80; i++) {
      let f = 0
      let k = 0
      if (i < 20) {
        f = ((b & c) | (~b & d)) >>> 0
        k = 0x5a827999
      } else if (i < 40) {
        f = (b ^ c ^ d) >>> 0
        k = 0x6ed9eba1
      } else if (i < 60) {
        f = ((b & c) | (b & d) | (c & d)) >>> 0
        k = 0x8f1bbcdc
      } else {
        f = (b ^ c ^ d) >>> 0
        k = 0xca62c1d6
      }

      const temp = (rotl(a, 5) + f + e + k + (w[i] ?? 0)) >>> 0
      e = d
      d = c
      c = rotl(b, 30)
      b = a
      a = temp
    }

    h0 = (h0 + a) >>> 0
    h1 = (h1 + b) >>> 0
    h2 = (h2 + c) >>> 0
    h3 = (h3 + d) >>> 0
    h4 = (h4 + e) >>> 0
  }

  const out = new Uint8Array(20)
  const outView = new DataView(out.buffer)
  outView.setUint32(0, h0, false)
  outView.setUint32(4, h1, false)
  outView.setUint32(8, h2, false)
  outView.setUint32(12, h3, false)
  outView.setUint32(16, h4, false)
  return out
}

function byteHex(b: number): string {
  return (b & 0xff).toString(16).padStart(2, '0')
}

/**
 * Matches Go `mesh/server/snapshots.go:NodeHostUUID` byte-for-byte.
 */
export function nodeHostUUID(nodeId: string): string {
  const trimmed = nodeId.trim()
  if (UUID_REGEX.test(trimmed)) {
    return trimmed.toLowerCase()
  }

  const payload = encoder.encode(`sshmon-node:${trimmed}`)
  const combined = new Uint8Array(NAMESPACE_OID.length + payload.length)
  combined.set(NAMESPACE_OID, 0)
  combined.set(payload, NAMESPACE_OID.length)

  const digest = sha1Bytes(combined)
  digest[6] = ((digest[6] ?? 0) & 0x0f) | 0x50
  digest[8] = ((digest[8] ?? 0) & 0x3f) | 0x80

  const hex = Array.from(digest.subarray(0, 16), byteHex).join('')
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20, 32)}`
}
