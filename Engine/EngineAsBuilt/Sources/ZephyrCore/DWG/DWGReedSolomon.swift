import Foundation

// =========================================================================
// MARK: - DWGReedSolomon (decode)
//
// Reed-Solomon de-interleaving for DWG AC1021 (R2007). Ported from
// acadrust src/io/dwg/reed_solomon.rs `reed_solomon_decode`
// (MPL-2.0; see NativeDWGCodec.swift for the provenance chain).
// Decode discards parity symbols (no error correction), matching the
// reference reader. Encoding arrives with the writer stage.
// =========================================================================

private struct DWGGFTables {
    var exp: [UInt8]
    var log: [UInt8]

    init(primPoly: UInt16) {
        exp = [UInt8](repeating: 0, count: 510)
        log = [UInt8](repeating: 0, count: 256)
        var x: UInt16 = 1
        for i in 0..<255 {
            exp[i] = UInt8(x & 0xFF)
            log[Int(x & 0xFF)] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= primPoly }
        }
        for i in 255..<510 { exp[i] = exp[i - 255] }
    }

    func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        return exp[Int(log[Int(a)]) + Int(log[Int(b)])]
    }
}

public enum DWGReedSolomon {
    public static let rsN = 255
    public static let dataPrimPoly: UInt16 = 0x11D
    public static let systemPrimPoly: UInt16 = 0x169
    public static let dataK = 251
    public static let systemK = 239

    private static func generatorPoly(nsym: Int, fcr: Int, gf: DWGGFTables) -> [UInt8] {
        var gen = [UInt8](repeating: 0, count: nsym + 1)
        gen[0] = 1
        for i in 0..<nsym {
            let alpha = gf.exp[(fcr + i) % rsN]
            for j in stride(from: i + 1, through: 1, by: -1) {
                gen[j] = gen[j] ^ gf.mul(gen[j - 1], alpha)
            }
        }
        return gen
    }

    private static func encodeBlock(
        data: ArraySlice<UInt8>, nsym: Int, gen: [UInt8], gf: DWGGFTables
    ) -> [UInt8] {
        let k = rsN - nsym
        var cw = [UInt8](repeating: 0, count: rsN)
        cw.replaceSubrange(0..<data.count, with: data)
        for i in 0..<k {
            let feedback = cw[i] ^ cw[k]
            if feedback != 0 {
                if nsym > 1 {
                    for j in 0..<(nsym - 1) {
                        cw[k + j] = cw[k + j + 1] ^ gf.mul(feedback, gen[j + 1])
                    }
                }
                cw[k + nsym - 1] = gf.mul(feedback, gen[nsym])
            } else {
                if nsym > 1 {
                    for j in 0..<(nsym - 1) { cw[k + j] = cw[k + j + 1] }
                }
                cw[k + nsym - 1] = 0
            }
        }
        cw.replaceSubrange(0..<data.count, with: data)
        return cw
    }

    /// Interleaved RS encode: output is exactly `factor * 255` bytes.
    public static func encode(
        data: [UInt8], factor: Int, blockSize: Int, primPoly: UInt16
    ) -> [UInt8] {
        guard factor > 0, blockSize > 0, blockSize < rsN else { return [] }
        let nsym = rsN - blockSize
        let gf = DWGGFTables(primPoly: primPoly)
        let gen = generatorPoly(nsym: nsym, fcr: blockSize % rsN, gf: gf)
        var buffer = [UInt8](repeating: 0, count: factor * rsN)
        for s in 0..<factor {
            let start = s * blockSize
            let chunk: ArraySlice<UInt8> = start < data.count
                ? data[start..<min(start + blockSize, data.count)]
                : []
            let codeword = encodeBlock(data: chunk, nsym: nsym, gen: gen, gf: gf)
            for (i, b) in codeword.enumerated() {
                buffer[i * factor + s] = b
            }
        }
        return buffer
    }

    /// De-interleave `encoded` into `buffer`: stream `n` contributes
    /// every `factor`-th byte starting at `n`, up to `blockSize` bytes.
    public static func decode(encoded: [UInt8], buffer: inout [UInt8], factor: Int, blockSize: Int) {
        guard factor > 0, blockSize > 0 else { return }
        var index = 0
        var n = 0
        var length = buffer.count
        for _ in 0..<factor {
            var cindex = n
            if n < encoded.count {
                let size = min(length, blockSize)
                length -= size
                let offset = index + size
                while index < offset, cindex < encoded.count {
                    buffer[index] = encoded[cindex]
                    index += 1
                    cindex += factor
                }
            }
            n += 1
        }
    }
}
