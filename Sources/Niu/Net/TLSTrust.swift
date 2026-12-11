import Foundation
import Security

/// How `Socket.startTLS` checks the server's certificate when it checks it at all.
///
/// The chain is checked with the basic X.509 policy (signature, validity dates, CA constraints) against `anchors`
/// (the certificates of a CA file: only those) or this Mac's trusted roots, and the host name against the
/// certificate's names here (`TLSTrust.nameMatches`), as OpenSSL-based clients do. Apple's TLS server policy is not
/// used: it also refuses certificates valid for more than 825 days and ones without the serverAuth usage, which a
/// private CA (a managed database's) may well issue; those are a property of the server we don't control.
struct TLSTrust: Sendable {
    /// DER certificates the chain must end in; nil for this Mac's trusted roots.
    var anchors: [Data]? = nil
    /// Check that the certificate is for the host name (off: `tlsAllowInvalidHostnames`).
    var checkName = true

    /// Why a certificate was refused, for the error message.
    enum Problem: Equatable, Sendable {
        /// The certificate's names (DNS and IP), the name that was asked for.
        case name(certificateNames: [String], host: String)
        case issuer
        case expired
        case notYetValid
        case other(String)
    }

    /// The certificates of a PEM file (one or more `BEGIN CERTIFICATE` blocks) or of a DER file.
    static func loadCertificates(path: String) throws -> [Data] {
        let expanded = (path as NSString).expandingTildeInPath
        guard let data = FileManager.default.contents(atPath: expanded) else {
            throw DBError(String(format: L("Can't read the CA certificate file %@"), expanded))
        }
        let ders = pemCertificates(String(decoding: data, as: UTF8.self))
        let list = ders.isEmpty ? [data] : ders
        let valid = list.filter { SecCertificateCreateWithData(nil, $0 as CFData) != nil }
        guard !valid.isEmpty else { throw DBError(String(format: L("%@ holds no certificate (PEM or DER)"), expanded)) }
        return valid
    }

    static func pemCertificates(_ text: String) -> [Data] {
        let begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
        return text.components(separatedBy: begin).dropFirst().compactMap { part in
            guard let r = part.range(of: end) else { return nil }
            return Data(base64Encoded: part[..<r.lowerBound].components(separatedBy: .whitespacesAndNewlines).joined())
        }
    }

    /// Nil when the certificate chain in `trust` is accepted for `host`.
    func evaluate(_ trust: SecTrust, host: String) -> Problem? {
        SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
        if let anchors {
            let certs = anchors.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
            SecTrustSetAnchorCertificates(trust, certs as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
        }
        var error: CFError?
        let ok = SecTrustEvaluateWithError(trust, &error)
        let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        if !ok {
            let code = error.map { Int32(CFErrorGetCode($0)) } ?? errSecNotTrusted
            switch code {
            case errSecCertificateExpired: return .expired
            case errSecCertificateNotValidYet: return .notYetValid
            // The chain doesn't end in a trusted root: no anchor signs it (-25318, -67843), or a signature fails.
            case errSecNotTrusted, errSecCreateChainFailed, errSecVerifyActionFailed: return .issuer
            default: return .other(error.map { CFErrorCopyDescription($0) as String } ?? "\(code)")
            }
        }
        guard let leaf = chain.first else { return .other("no certificate") }
        let names = Self.names(of: leaf)
        if checkName && !Self.nameMatches(host, names: names) {
            return .name(certificateNames: names.dns + names.ip, host: host)
        }
        return nil
    }

    /// The DNS and IP names of a certificate (its subjectAltName), and its common name when it has neither.
    static func names(of cert: SecCertificate) -> (dns: [String], ip: [String]) {
        var dns: [String] = [], ip: [String] = []
        if let values = SecCertificateCopyValues(cert, [kSecOIDSubjectAltName] as CFArray, nil) as? [String: Any],
           let san = values[kSecOIDSubjectAltName as String] as? [String: Any],
           let entries = san[kSecPropertyKeyValue as String] as? [[String: Any]] {
            for e in entries {
                guard let label = e[kSecPropertyKeyLabel as String] as? String, let v = e[kSecPropertyKeyValue as String] as? String else { continue }
                if label == "DNS Name" { dns.append(v) } else if label == "IP Address" { ip.append(v) }
            }
        }
        if dns.isEmpty && ip.isEmpty {
            var cn: CFString?
            if SecCertificateCopyCommonName(cert, &cn) == errSecSuccess, let cn { dns.append(cn as String) }
        }
        return (dns, ip)
    }

    /// RFC 6125 matching: case-insensitive, a trailing dot ignored, `*` only as the whole left-most label and matching
    /// exactly one label; an IP address matches only an IP name.
    static func nameMatches(_ host: String, names: (dns: [String], ip: [String])) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".[]"))
        if let a = ipBytes(h) { return names.ip.contains { ipBytes($0) == a } }
        let hostLabels = h.split(separator: ".", omittingEmptySubsequences: false)
        for raw in names.dns {
            let n = raw.lowercased().hasSuffix(".") ? String(raw.lowercased().dropLast()) : raw.lowercased()
            if n == h { return true }
            let labels = n.split(separator: ".", omittingEmptySubsequences: false)
            if labels.first == "*", labels.count >= 3, labels.count == hostLabels.count,
               !hostLabels[0].isEmpty, Array(labels.dropFirst()) == Array(hostLabels.dropFirst()) { return true }
        }
        return false
    }

    private static func ipBytes(_ s: String) -> [UInt8]? {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        if inet_pton(AF_INET6, s, &v6) == 1 { return withUnsafeBytes(of: v6) { Array($0) } }
        return nil
    }
}

/// What the connection says about checking certificates: nil (`tlsSkipVerify`, "Don't check the certificate") or
/// this Mac's trusted roots with the name checked against `tlsServerName`.
extension ConnectionConfig {
    /// The name the certificate must be for: the host the person typed, also through an SSH tunnel.
    var tlsServerName: String { tlsHost.isEmpty ? host : tlsHost }
    var tlsTrust: TLSTrust? { tlsSkipVerify ? nil : TLSTrust() }
}

/// A TLS handshake that failed, with the reason sorted out: the certificate (and which check) or the protocol.
struct TLSHandshakeError: LocalizedError, CustomStringConvertible {
    /// Said after every certificate refusal, so someone with a self-signed server knows which option to turn on.
    static var insecureHint: String {
        L("If this server uses a self-signed certificate, turn on “Don't check the certificate (insecure)” in the connection.")
    }

    enum Reason: Equatable {
        case certificate(TLSTrust.Problem)
        /// A TLS alert or error status: the two ends couldn't agree on TLS (or the far end doesn't speak it).
        case proto(String)
        /// The connection ended before TLS was set up (a closed port, an SSH forward that couldn't connect).
        case closed(String)
        case timedOut
    }
    let host: String
    let reason: Reason

    var description: String { errorDescription ?? "" }

    var errorDescription: String? {
        let lead = String(format: L("TLS handshake with %@ failed:"), host) + " "
        switch reason {
        case .certificate(let p):
            let why: String
            switch p {
            case .name(let names, let h):
                why = String(format: L("it is for %@, not for %@ (name mismatch)."), names.isEmpty ? "—" : names.joined(separator: ", "), h)
            case .issuer: why = L("it isn't signed by a certificate authority trusted here (unknown issuer).")
            case .expired: why = L("it has expired.")
            case .notYetValid: why = L("it isn't valid yet.")
            case .other(let s): why = s
            }
            return lead + L("the server's certificate isn't trusted:") + " " + why + " " + Self.insecureHint
        case .proto(let s):
            return lead + String(format: L("TLS protocol error (%@): the server doesn't speak TLS there, or it offers no TLS version or cipher in common."), s)
        case .closed(let s):
            return lead + String(format: L("the connection closed before TLS was set up (%@)."), s)
        case .timedOut:
            return lead + L("the server didn't answer in time.")
        }
    }
}
