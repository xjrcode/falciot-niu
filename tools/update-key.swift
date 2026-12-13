// The EdDSA (ed25519) key pair that signs Niu's updates, without the Keychain (Sparkle's generate_keys keeps its key
// in the login Keychain). MECHANICS.md, "Updates".
//
//   swift tools/update-key.swift new <private-key-file>
//       Makes a new key pair. The private key goes to <private-key-file> (created, mode 0600; an existing file is
//       never overwritten) in the format Sparkle's sign_update reads with --ed-key-file: the base64 of the 32-byte
//       seed. The public key (base64, for Resources/sparkle-public-key.txt) is printed.
//   swift tools/update-key.swift public <private-key-file|->
//       Prints the public key of a private key file ('-': read from standard input).
//   swift tools/update-key.swift verify <public-key> <file> <signature>
//       Exit 0 when <signature> (base64, as sign_update prints it) is a valid signature of <file> by <public-key>.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("update-key: \(message)\n".utf8))
    exit(1)
}

func readPrivateKey(_ path: String) -> Curve25519.Signing.PrivateKey {
    let data = path == "-" ? FileHandle.standardInput.readDataToEndOfFile() : (FileManager.default.contents(atPath: path) ?? Data())
    let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    guard let raw = Data(base64Encoded: text) else { fail("the private key is not base64") }
    // 32 bytes: the seed (what sign_update writes for new keys). 64: an older export, the seed followed by the public key.
    guard raw.count == 32 || raw.count == 64, let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw.prefix(32)) else {
        fail("the private key is not an ed25519 seed (\(raw.count) bytes)")
    }
    return key
}

let args = CommandLine.arguments
switch (args.count > 1 ? args[1] : "", args.count) {
case ("new", 3):
    let key = Curve25519.Signing.PrivateKey()
    let path = args[2]
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { fail("cannot create \(path) (it may exist already): \(String(cString: strerror(errno)))") }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    handle.write(Data((key.rawRepresentation.base64EncodedString() + "\n").utf8))
    try? handle.close()
    print(key.publicKey.rawRepresentation.base64EncodedString())
case ("public", 3):
    print(readPrivateKey(args[2]).publicKey.rawRepresentation.base64EncodedString())
case ("verify", 5):
    guard let pub = Data(base64Encoded: args[2].trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: pub) else { fail("the public key is not a base64 ed25519 key") }
    guard let sig = Data(base64Encoded: args[4]) else { fail("the signature is not base64") }
    guard let file = FileManager.default.contents(atPath: args[3]) else { fail("cannot read \(args[3])") }
    if key.isValidSignature(sig, for: file) { print("valid") } else { fail("the signature does not match") }
default:
    fail("usage: update-key.swift new <private-key-file> | public <private-key-file|-> | verify <public-key> <file> <signature>")
}
