import Foundation

// Minimal pure-Swift SHA-256 (no CryptoKit/CommonCrypto dependency —
// needed on Windows/Linux). Standard constants, streaming-file API.

public enum Sha256 {

    public static func hexDigest(ofFileAt url: URL, chunkBytes: Int = 1 << 20) throws -> String {
        var hasher = Hasher()
        if let stream = InputStream(url: url) {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: chunkBytes)
            while stream.hasBytesAvailable {
                let n = stream.read(&buffer, maxLength: chunkBytes)
                if n < 0 { throw NSError(domain: "Sha256", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed reading file"]) }
                if n > 0 { hasher.update(buffer[0..<n]) }
            }
        } else {
            let data = try Data(contentsOf: url)
            hasher.update(data)
        }
        return hasher.finalHex()
    }

    public static func hexDigest(of data: Data) -> String {
        var h = Hasher()
        h.update(data)
        return h.finalHex()
    }

    private struct Hasher {
        private var state: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        private var buffer = [UInt8]()
        private var totalLen: UInt64 = 0

        private static let k: [UInt32] = [
            0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
            0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
            0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
            0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
            0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
            0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
            0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
            0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
        ]

        mutating func update(_ bytes: some Collection<UInt8>) {
            totalLen &+= UInt64(bytes.count)
            buffer.append(contentsOf: bytes)
            while buffer.count >= 64 {
                processBlock(Array(buffer[0..<64]))
                buffer.removeFirst(64)
            }
        }

        mutating func update(_ data: Data) {
            update([UInt8](data))
        }

        func finalHex() -> String {
            var h = self
            let bitLen = h.totalLen &* 8
            h.buffer.append(0x80)
            while (h.buffer.count % 64) != 56 { h.buffer.append(0) }
            for shift in stride(from: 56, through: 0, by: -8) {
                h.buffer.append(UInt8((bitLen >> UInt64(shift)) & 0xff))
            }
            while h.buffer.count >= 64 {
                h.processBlock(Array(h.buffer[0..<64]))
                h.buffer.removeFirst(64)
            }
            return h.state.map { String(format: "%08x", $0) }.joined()
        }

        private mutating func processBlock(_ block: [UInt8]) {
            var w = [UInt32](repeating: 0, count: 64)
            for i in 0..<16 {
                let j = i * 4
                w[i] = (UInt32(block[j]) << 24) | (UInt32(block[j+1]) << 16) | (UInt32(block[j+2]) << 8) | UInt32(block[j+3])
            }
            for i in 16..<64 {
                let s0 = w[i-15].rotr(7) ^ w[i-15].rotr(18) ^ (w[i-15] >> 3)
                let s1 = w[i-2].rotr(17) ^ w[i-2].rotr(19) ^ (w[i-2] >> 10)
                w[i] = w[i-16] &+ s0 &+ w[i-7] &+ s1
            }
            var a = state[0], b = state[1], c = state[2], d = state[3]
            var e = state[4], f = state[5], g = state[6], hh = state[7]
            for i in 0..<64 {
                let S1 = e.rotr(6) ^ e.rotr(11) ^ e.rotr(25)
                let ch = (e & f) ^ (~e & g)
                let t1 = hh &+ S1 &+ ch &+ Self.k[i] &+ w[i]
                let S0 = a.rotr(2) ^ a.rotr(13) ^ a.rotr(22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let t2 = S0 &+ maj
                hh = g; g = f; f = e; e = d &+ t1; d = c; c = b; b = a; a = t1 &+ t2
            }
            state[0] = state[0] &+ a; state[1] = state[1] &+ b; state[2] = state[2] &+ c; state[3] = state[3] &+ d
            state[4] = state[4] &+ e; state[5] = state[5] &+ f; state[6] = state[6] &+ g; state[7] = state[7] &+ hh
        }
    }
}

private extension UInt32 {
    func rotr(_ n: UInt32) -> UInt32 { (self >> n) | (self << (32 - n)) }
}
