import Foundation

/// BLAKE3 (default mode, 32-byte output), streaming and dependency-free.
///
/// vaultvid verifies uploads against a BLAKE3 hash, so Vault Sync computes the same hash while it
/// reads the file. This is the portable reference algorithm (no SIMD tricks); it is checked against the
/// official test vectors in `Tests/VaultBlake3Tests.swift`.
struct Blake3 {
    private static let iv: [UInt32] = [0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
                                       0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19]
    private static let permutation: [Int] = [2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8]
    private static let chunkStart: UInt32 = 1, chunkEnd: UInt32 = 2, parent: UInt32 = 4, root: UInt32 = 8
    private static let blockLen = 64, chunkLen = 1024

    private var chunkCV: [UInt32] = Blake3.iv
    private var chunkCounter: UInt64 = 0
    private var block = [UInt8](repeating: 0, count: 64)
    private var blockFill = 0
    private var blocksCompressed = 0
    private var stack: [[UInt32]] = []

    init() {}

    // MARK: - Public

    static func hash(_ data: Data) -> String {
        var h = Blake3()
        h.update(data)
        return h.finalizeHex()
    }

    mutating func update(_ data: Data) {
        data.withUnsafeBytes { update($0) }
    }

    mutating func update(_ input: UnsafeRawBufferPointer) {
        var offset = 0
        let bytes = input.bindMemory(to: UInt8.self)
        while offset < bytes.count {
            if chunkLength == Self.chunkLen {
                let cv = chunkOutput().chainingValue()
                let total = chunkCounter + 1
                addChunkCV(cv, totalChunks: total)
                chunkCV = Self.iv
                chunkCounter = total
                blockFill = 0
                blocksCompressed = 0
                for i in 0..<64 { block[i] = 0 }
            }
            let want = Self.chunkLen - chunkLength
            let take = min(want, bytes.count - offset)
            absorb(UnsafeBufferPointer(rebasing: bytes[offset..<(offset + take)]))
            offset += take
        }
    }

    func finalizeHex() -> String {
        finalize().map { String(format: "%02x", $0) }.joined()
    }

    func finalize() -> [UInt8] {
        var output = chunkOutput()
        var remaining = stack.count
        while remaining > 0 {
            remaining -= 1
            output = Self.parentOutput(left: stack[remaining], right: output.chainingValue())
        }
        let words = output.rootWords()
        var out = [UInt8](repeating: 0, count: 32)
        for i in 0..<8 {
            out[i * 4] = UInt8(truncatingIfNeeded: words[i])
            out[i * 4 + 1] = UInt8(truncatingIfNeeded: words[i] >> 8)
            out[i * 4 + 2] = UInt8(truncatingIfNeeded: words[i] >> 16)
            out[i * 4 + 3] = UInt8(truncatingIfNeeded: words[i] >> 24)
        }
        return out
    }

    // MARK: - Chunk state

    private var chunkLength: Int { Self.blockLen * blocksCompressed + blockFill }
    private var startFlag: UInt32 { blocksCompressed == 0 ? Self.chunkStart : 0 }

    private mutating func absorb(_ input: UnsafeBufferPointer<UInt8>) {
        var offset = 0
        while offset < input.count {
            if blockFill == Self.blockLen {
                let words = Self.words(of: block)
                chunkCV = Array(Self.compress(cv: chunkCV, block: words, counter: chunkCounter,
                                              blockLen: UInt32(Self.blockLen), flags: startFlag)[0..<8])
                blocksCompressed += 1
                blockFill = 0
                for i in 0..<64 { block[i] = 0 }
            }
            let take = min(Self.blockLen - blockFill, input.count - offset)
            for i in 0..<take { block[blockFill + i] = input[offset + i] }
            blockFill += take
            offset += take
        }
    }

    private struct Output {
        var cv: [UInt32]
        var block: [UInt32]
        var counter: UInt64
        var blockLen: UInt32
        var flags: UInt32
        func chainingValue() -> [UInt32] {
            Array(Blake3.compress(cv: cv, block: block, counter: counter, blockLen: blockLen, flags: flags)[0..<8])
        }
        func rootWords() -> [UInt32] {
            Blake3.compress(cv: cv, block: block, counter: 0, blockLen: blockLen, flags: flags | Blake3.root)
        }
    }

    private func chunkOutput() -> Output {
        Output(cv: chunkCV, block: Self.words(of: block), counter: chunkCounter,
               blockLen: UInt32(blockFill), flags: startFlag | Self.chunkEnd)
    }

    private static func parentOutput(left: [UInt32], right: [UInt32]) -> Output {
        Output(cv: iv, block: left + right, counter: 0, blockLen: UInt32(blockLen), flags: parent)
    }

    private mutating func addChunkCV(_ cv: [UInt32], totalChunks: UInt64) {
        var newCV = cv
        var total = totalChunks
        while total & 1 == 0 {
            let left = stack.removeLast()
            newCV = Self.parentOutput(left: left, right: newCV).chainingValue()
            total >>= 1
        }
        stack.append(newCV)
    }

    // MARK: - Compression

    private static func words(of block: [UInt8]) -> [UInt32] {
        var w = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            w[i] = UInt32(block[i * 4]) | UInt32(block[i * 4 + 1]) << 8
                | UInt32(block[i * 4 + 2]) << 16 | UInt32(block[i * 4 + 3]) << 24
        }
        return w
    }

    @inline(__always)
    private static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    @_optimize(speed)
    private static func compress(cv: [UInt32], block: [UInt32], counter: UInt64, blockLen: UInt32, flags: UInt32) -> [UInt32] {
        var s = [UInt32](repeating: 0, count: 16)
        var m = block
        var tmp = [UInt32](repeating: 0, count: 16)
        s.withUnsafeMutableBufferPointer { s in
            m.withUnsafeMutableBufferPointer { m in
                tmp.withUnsafeMutableBufferPointer { tmp in
                    for i in 0..<8 { s[i] = cv[i] }
                    s[8] = iv[0]; s[9] = iv[1]; s[10] = iv[2]; s[11] = iv[3]
                    s[12] = UInt32(truncatingIfNeeded: counter)
                    s[13] = UInt32(truncatingIfNeeded: counter >> 32)
                    s[14] = blockLen
                    s[15] = flags

                    @inline(__always) func g(_ a: Int, _ b: Int, _ c: Int, _ d: Int, _ x: UInt32, _ y: UInt32) {
                        s[a] = s[a] &+ s[b] &+ x
                        s[d] = rotr(s[d] ^ s[a], 16)
                        s[c] = s[c] &+ s[d]
                        s[b] = rotr(s[b] ^ s[c], 12)
                        s[a] = s[a] &+ s[b] &+ y
                        s[d] = rotr(s[d] ^ s[a], 8)
                        s[c] = s[c] &+ s[d]
                        s[b] = rotr(s[b] ^ s[c], 7)
                    }
                    for round in 0..<7 {
                        g(0, 4, 8, 12, m[0], m[1]); g(1, 5, 9, 13, m[2], m[3])
                        g(2, 6, 10, 14, m[4], m[5]); g(3, 7, 11, 15, m[6], m[7])
                        g(0, 5, 10, 15, m[8], m[9]); g(1, 6, 11, 12, m[10], m[11])
                        g(2, 7, 8, 13, m[12], m[13]); g(3, 4, 9, 14, m[14], m[15])
                        if round < 6 {
                            for i in 0..<16 { tmp[i] = m[permutation[i]] }
                            for i in 0..<16 { m[i] = tmp[i] }
                        }
                    }
                    for i in 0..<8 {
                        s[i] ^= s[i + 8]
                        s[i + 8] ^= cv[i]
                    }
                }
            }
        }
        return s
    }
}
