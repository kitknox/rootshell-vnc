import BigInt
import CommonCrypto
import Foundation

/// The Mac's side of Apple DH (type 30), with a private key of its own: the
/// session key it derives depends on the public key the client sends.
struct AppleDHTestPeer: Sendable {

    /// The 768-bit MODP group of RFC 2409, the smallest of the groups the
    /// client knows, to keep the tests quick.
    static let rfc2409Group1 = AppleDHTestPeer(
        generator: 2,
        modulusHex:
            "FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74" +
            "020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F1437" +
            "4FE1356D6D51C245E485B576625E7EC6F44C42E9A63A3620FFFFFFFFFFFFFFFF")

    /// A 512-bit safe prime that is in no standard group.
    static let unlistedSafePrime = AppleDHTestPeer(
        generator: 2,
        modulusHex:
            "E79343E2747B0CCE6114EF225D11CFBA57FAFB7FEC01BB8C13845B96BB3AEF78" +
            "694B8AC28E05BB8E264152D065742FC12FA725A08B9ADCEA53C6306D75173253")

    /// A 512-bit prime p where (p - 1) / 2 is not prime.
    static let primeThatIsNotSafe = AppleDHTestPeer(
        generator: 2,
        modulusHex:
            "A37B8BEB896EE7C53B84631E41A0CA45EAA4AE1B16B43C3C42F1B221B08E5D88" +
            "9BA3954260167851961D1F5ECF432830F747EA7B72B64EF2B647DF1770DB4F93")

    let generator: UInt16
    let modulus: BigUInt
    let keyLength: Int
    private let privateKey: BigUInt

    init(generator: UInt16, modulusHex: String) {
        self.generator = generator
        modulus = BigUInt(modulusHex, radix: 16)!
        keyLength = (modulus.bitWidth + 7) / 8
        privateKey = BigUInt(Data((0..<keyLength).map { UInt8(truncatingIfNeeded: $0 &* 37 &+ 11) }))
    }

    var publicKey: Data {
        padded(BigUInt(generator).power(privateKey, modulus: modulus))
    }

    /// What the Mac sends once type 30 is chosen.
    func challenge(generator: UInt16? = nil, publicKey: Data? = nil) -> Data {
        let generator = generator ?? self.generator
        var data = Data([
            UInt8(generator >> 8), UInt8(generator & 0xff),
            UInt8(keyLength >> 8), UInt8(keyLength & 0xff),
        ])
        data.append(padded(modulus))
        data.append(publicKey ?? self.publicKey)
        return data
    }

    /// The session key, from the client's 128 encrypted bytes and public
    /// key. Nil for anything else the client sends.
    func sessionKey(fromResponse response: Data) -> Data? {
        guard response.count == 128 + keyLength else { return nil }
        let secret = BigUInt(Data(response.suffix(keyLength))).power(privateKey, modulus: modulus)
        var digest = [UInt8](repeating: 0, count: Int(CC_MD5_DIGEST_LENGTH))
        _ = CC_MD5([UInt8](padded(secret)), CC_LONG(keyLength), &digest)
        return Data(digest)
    }

    /// The name and password the client sent, as the Mac reads them.
    func credentials(fromResponse response: Data) -> (username: String, password: String)? {
        guard let key = sessionKey(fromResponse: response) else { return nil }
        var plain = [UInt8](repeating: 0, count: 128)
        var moved = 0
        let status = CCCrypt(
            CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
            [UInt8](key), key.count, nil, [UInt8](response.prefix(128)), 128, &plain, 128, &moved)
        guard status == kCCSuccess, moved == 128 else { return nil }
        let field = { (bytes: ArraySlice<UInt8>) in String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self) }
        return (field(plain[..<64]), field(plain[64...]))
    }

    func padded(_ value: BigUInt) -> Data {
        let bytes = value.serialize()
        return Data(repeating: 0, count: keyLength - bytes.count) + bytes
    }
}
