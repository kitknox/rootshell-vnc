import CommonCrypto
import Foundation

/// The AES blocks this viewer sent encrypted under the Apple session key.
///
/// A 0x44f update carries the stream key and IV in AES-ECB under that key and
/// without authentication. The viewer's own blocks were encrypted the same way,
/// from data that can be guessed: the user name of the login, a pointer
/// position. Whoever sees one on the wire can send it back as a wrapped key,
/// and then knows the key it unwraps to. A Mac never sends one of them.
struct AppleSentKeyBlocks: Sendable {
    /// Only input that goes out before a stream key exists is recorded, so a
    /// session with a stream key stays far below this. About 2 MB at most.
    static let limit = 65_536

    private var blocks: Set<SIMD2<UInt64>> = []
    /// More blocks were sent than are kept. Nothing may be forgotten quietly,
    /// so every wrapped key counts as sent from then on.
    private(set) var isFull = false

    /// Records every whole block of `ciphertext`.
    mutating func record(_ ciphertext: some DataProtocol) {
        guard !isFull else { return }
        let bytes = Data(ciphertext)
        for start in stride(from: 0, through: bytes.count - kCCBlockSizeAES128, by: kCCBlockSizeAES128) {
            blocks.insert(Self.words(bytes.dropFirst(start).prefix(kCCBlockSizeAES128)))
            if blocks.count > Self.limit {
                blocks = []
                isFull = true
                return
            }
        }
    }

    func mayContain(_ block: Data) -> Bool {
        isFull || blocks.contains(Self.words(block))
    }

    private static func words(_ block: Data) -> SIMD2<UInt64> {
        func word(_ bytes: Data) -> UInt64 { bytes.reduce(0) { $0 << 8 | UInt64($1) } }
        return SIMD2(word(block.prefix(8)), word(block.dropFirst(8)))
    }
}
