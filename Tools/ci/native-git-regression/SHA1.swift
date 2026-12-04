import Foundation

/// CryptoKit's `Insecure.SHA1` for the Linux regression tool only (CryptoKit exists on Apple platforms alone).
/// The app itself uses CryptoKit.
enum Insecure {
    struct SHA1 {
        private var state: (UInt32, UInt32, UInt32, UInt32, UInt32) = (0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0)
        private var partial: [UInt8] = []
        private var length: UInt64 = 0

        init() {}

        mutating func update<D: DataProtocol>(data: D) {
            for region in data.regions { region.withUnsafeBytes { update(bufferPointer: $0) } }
        }

        mutating func update(bufferPointer: UnsafeRawBufferPointer) {
            length &+= UInt64(bufferPointer.count)
            var index = 0
            if !partial.isEmpty {
                let take = min(64 - partial.count, bufferPointer.count)
                partial.append(contentsOf: bufferPointer[0..<take])
                index = take
                if partial.count == 64 {
                    let block = partial
                    block.withUnsafeBytes { compress($0.baseAddress!) }
                    partial.removeAll(keepingCapacity: true)
                }
            }
            while bufferPointer.count - index >= 64 {
                compress(bufferPointer.baseAddress!.advanced(by: index))
                index += 64
            }
            if index < bufferPointer.count { partial.append(contentsOf: bufferPointer[index...]) }
        }

        private mutating func compress(_ block: UnsafeRawPointer) {
            var w = [UInt32](repeating: 0, count: 80)
            for t in 0..<16 { w[t] = UInt32(bigEndian: block.loadUnaligned(fromByteOffset: t * 4, as: UInt32.self)) }
            for t in 16..<80 {
                let x = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]
                w[t] = (x << 1) | (x >> 31)
            }
            var (a, b, c, d, e) = state
            for t in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch t {
                case 0..<20: f = (b & c) | (~b & d); k = 0x5A82_7999
                case 20..<40: f = b ^ c ^ d; k = 0x6ED9_EBA1
                case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1B_BCDC
                default: f = b ^ c ^ d; k = 0xCA62_C1D6
                }
                let temp = ((a << 5) | (a >> 27)) &+ f &+ e &+ k &+ w[t]
                e = d
                d = c
                c = (b << 30) | (b >> 2)
                b = a
                a = temp
            }
            state = (state.0 &+ a, state.1 &+ b, state.2 &+ c, state.3 &+ d, state.4 &+ e)
        }

        func finalize() -> [UInt8] {
            var copy = self
            let bits = length &* 8
            var pad: [UInt8] = [0x80]
            let used = Int(length % 64) + 1
            pad += [UInt8](repeating: 0, count: (used <= 56 ? 56 - used : 120 - used))
            for shift in stride(from: 56, through: 0, by: -8) { pad.append(UInt8((bits >> UInt64(shift)) & 0xFF)) }
            let saved = copy.length
            pad.withUnsafeBytes { copy.update(bufferPointer: $0) }
            copy.length = saved
            var out: [UInt8] = []
            for word in [copy.state.0, copy.state.1, copy.state.2, copy.state.3, copy.state.4] {
                out += [UInt8(word >> 24), UInt8((word >> 16) & 0xFF), UInt8((word >> 8) & 0xFF), UInt8(word & 0xFF)]
            }
            return out
        }
    }
}
