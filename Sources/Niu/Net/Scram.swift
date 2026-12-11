import Foundation
import CryptoKit
import CommonCrypto

/// SCRAM-SHA-1 / SCRAM-SHA-256 client (RFC 5802 / 7677), shared by PostgreSQL and MongoDB.
final class ScramClient {
    enum Hash { case sha1, sha256 }
    let hash: Hash
    let user: String
    let password: String
    private(set) var clientNonce: String
    private var clientFirstBare = ""
    private var expectedServerSignature = [UInt8]()

    init(hash: Hash, user: String, password: String) {
        self.hash = hash
        self.user = user
        self.password = password
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        clientNonce = Data(bytes).base64EncodedString()
    }

    private static func saslName(_ s: String) -> String {
        s.replacingOccurrences(of: "=", with: "=3D").replacingOccurrences(of: ",", with: "=2C")
    }

    /// "n,,n=user,r=nonce"
    func clientFirst() -> String {
        clientFirstBare = "n=\(Self.saslName(user)),r=\(clientNonce)"
        return "n,," + clientFirstBare
    }

    /// Takes "r=...,s=...,i=..." and returns the client-final message.
    func clientFinal(serverFirst: String) throws -> String {
        var attrs: [Character: String] = [:]
        for part in serverFirst.split(separator: ",") {
            guard let k = part.first, part.dropFirst().first == "=" else { continue }
            attrs[k] = String(part.dropFirst(2))
        }
        guard let nonce = attrs["r"], nonce.hasPrefix(clientNonce),
              let saltB64 = attrs["s"], let salt = Data(base64Encoded: saltB64),
              let iterStr = attrs["i"], let iterations = Int(iterStr) else {
            throw DBError("The server sent an invalid SCRAM challenge")
        }
        let channel = "c=biws,r=\(nonce)"
        let salted = pbkdf2(password: password, salt: [UInt8](salt), iterations: iterations)
        let clientKey = hmac(key: salted, Array("Client Key".utf8))
        let storedKey = digest(clientKey)
        let authMessage = "\(clientFirstBare),\(serverFirst),\(channel)"
        let clientSig = hmac(key: storedKey, Array(authMessage.utf8))
        let proof = zip(clientKey, clientSig).map { $0 ^ $1 }
        let serverKey = hmac(key: salted, Array("Server Key".utf8))
        expectedServerSignature = hmac(key: serverKey, Array(authMessage.utf8))
        return "\(channel),p=\(Data(proof).base64EncodedString())"
    }

    func verify(serverFinal: String) -> Bool {
        guard let v = serverFinal.split(separator: ",").first(where: { $0.hasPrefix("v=") }),
              let sig = Data(base64Encoded: String(v.dropFirst(2))) else { return false }
        return [UInt8](sig) == expectedServerSignature
    }

    /// The SCRAM SaltedPassword of this client's password (for verifiers made ahead, see `PGScram`).
    func salted(salt: [UInt8], iterations: Int) -> [UInt8] { pbkdf2(password: password, salt: salt, iterations: iterations) }

    private func hmac(key: [UInt8], _ data: [UInt8]) -> [UInt8] {
        let k = SymmetricKey(data: key)
        switch hash {
        case .sha1: return Array(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: k))
        case .sha256: return Array(HMAC<SHA256>.authenticationCode(for: data, using: k))
        }
    }

    private func digest(_ d: [UInt8]) -> [UInt8] {
        switch hash {
        case .sha1: return Array(Insecure.SHA1.hash(data: d))
        case .sha256: return Array(SHA256.hash(data: d))
        }
    }

    private func pbkdf2(password: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        let len = hash == .sha1 ? 20 : 32
        var out = [UInt8](repeating: 0, count: len)
        let pw = Array(password.utf8)
        let prf = hash == .sha1 ? CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1) : CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        pw.withUnsafeBufferPointer { p in
            p.baseAddress!.withMemoryRebound(to: Int8.self, capacity: pw.count) { pp in
                _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pp, pw.count, salt, salt.count,
                                         prf, UInt32(iterations), &out, len)
            }
        }
        return out
    }
}

enum Hashes {
    static func md5Hex(_ s: [UInt8]) -> String { Insecure.MD5.hash(data: s).map { String(format: "%02x", $0) }.joined() }
    static func sha1(_ d: [UInt8]) -> [UInt8] { Array(Insecure.SHA1.hash(data: d)) }
    static func sha256(_ d: [UInt8]) -> [UInt8] { Array(SHA256.hash(data: d)) }
}
