import CryptoKit
import Foundation
import Security

/// Converts SSH private keys between OpenSSH files (how Bitwarden stores them) and PKCS#8 DER (how FIDO Credential
/// Exchange carries them). Supports Ed25519, ECDSA P-256/384/521 and RSA, the key types the agent can sign with.
public enum SSHKeyPKCS8 {
    /// An unencrypted OpenSSH private key with the public line and fingerprint Bitwarden keeps beside it.
    public struct OpenSSHKey: Sendable, Equatable {
        public let privateKey: String
        public let publicKey: String
        public let fingerprint: String
        public let keyType: String
    }

    /// The PKCS#8 DER form of an OpenSSH private key, with its SSH key type (`ssh-ed25519`, …) and comment.
    public static func pkcs8(fromOpenSSH pem: String) throws(SSHPrivateKey.Failure) -> (keyType: String, der: Data, comment: String) {
        let key = try SSHPrivateKey(pem: pem)
        let der: Data
        switch key.material {
        case .ed25519(let k):
            der = ed25519Prefix + k.rawRepresentation
        case .p256(let k): der = k.derRepresentation
        case .p384(let k): der = k.derRepresentation
        case .p521(let k): der = k.derRepresentation
        case .rsa(let k):
            var error: Unmanaged<CFError>?
            guard let pkcs1 = SecKeyCopyExternalRepresentation(k, &error) as Data? else { throw .malformed }
            der = tlv(0x30, Data([0x02, 0x01, 0x00]) + tlv(0x30, tlv(0x06, rsaOID) + Data([0x05, 0x00])) + tlv(0x04, pkcs1))
        }
        return (key.type, der, key.comment)
    }

    /// An OpenSSH private key from PKCS#8 DER, or nil when the key isn't one of the supported types.
    public static func openSSH(fromPKCS8 der: Data, comment: String = "") -> OpenSSHKey? {
        var pub = SSHWriter(), priv = SSHWriter()
        let type: String
        if let k = try? P256.Signing.PrivateKey(derRepresentation: der) {
            type = "ecdsa-sha2-nistp256"; ecdsa(type, "nistp256", k.publicKey.x963Representation, k.rawRepresentation, &pub, &priv)
        } else if let k = try? P384.Signing.PrivateKey(derRepresentation: der) {
            type = "ecdsa-sha2-nistp384"; ecdsa(type, "nistp384", k.publicKey.x963Representation, k.rawRepresentation, &pub, &priv)
        } else if let k = try? P521.Signing.PrivateKey(derRepresentation: der) {
            type = "ecdsa-sha2-nistp521"; ecdsa(type, "nistp521", k.publicKey.x963Representation, k.rawRepresentation, &pub, &priv)
        } else if let info = DER.children(der), info.count >= 3, let algorithm = DER.elements(info[1].content),
                  let oid = algorithm.first, oid.tag == 0x06, info[2].tag == 0x04 {
            if oid.content == ed25519OID {
                guard let inner = DER.elements(info[2].content)?.first, inner.tag == 0x04, inner.content.count == 32,
                      let k = try? Curve25519.Signing.PrivateKey(rawRepresentation: inner.content) else { return nil }
                type = "ssh-ed25519"
                let point = k.publicKey.rawRepresentation
                pub.string(type); pub.string(point)
                priv.string(type); priv.string(point); priv.string(k.rawRepresentation + point)
            } else if oid.content == rsaOID {
                // RSAPrivateKey: version, n, e, d, p, q, dP, dQ, qInv.
                guard let f = DER.children(info[2].content), f.count >= 9, f.allSatisfy({ $0.tag == 0x02 }) else { return nil }
                type = "ssh-rsa"
                pub.string(type); pub.mpint(f[2].content); pub.mpint(f[1].content)
                priv.string(type)
                for i in [1, 2, 3, 8, 4, 5] { priv.mpint(f[i].content) } // n, e, d, iqmp, p, q
            } else if oid.content == ecPublicKeyOID {
                // Spelled-out curve parameters (as OpenSSL/LibreSSL write them) rather than a named curve: the curve
                // follows from the public point's size, and the key must reproduce that point.
                guard let ec = DER.children(info[2].content), ec.count >= 2, ec[1].tag == 0x04,
                      let point = ec.first(where: { $0.tag == 0xA1 }).flatMap({ DER.elements($0.content)?.first }),
                      point.tag == 0x03, point.content.count > 1 else { return nil }
                let q = point.content.dropFirst() // BIT STRING: unused-bits byte, then the point
                let d = ec[1].content
                func padded(_ n: Int) -> Data { d.count >= n ? d.suffix(n) : Data(count: n - d.count) + d }
                switch q.count {
                case 65:
                    guard let k = try? P256.Signing.PrivateKey(rawRepresentation: padded(32)), k.publicKey.x963Representation == q else { return nil }
                    type = "ecdsa-sha2-nistp256"; ecdsa(type, "nistp256", Data(q), k.rawRepresentation, &pub, &priv)
                case 97:
                    guard let k = try? P384.Signing.PrivateKey(rawRepresentation: padded(48)), k.publicKey.x963Representation == q else { return nil }
                    type = "ecdsa-sha2-nistp384"; ecdsa(type, "nistp384", Data(q), k.rawRepresentation, &pub, &priv)
                case 133:
                    guard let k = try? P521.Signing.PrivateKey(rawRepresentation: padded(66)), k.publicKey.x963Representation == q else { return nil }
                    type = "ecdsa-sha2-nistp521"; ecdsa(type, "nistp521", Data(q), k.rawRepresentation, &pub, &priv)
                default: return nil
                }
            } else { return nil }
        } else { return nil }

        priv.string(comment)
        let check = UInt32.random(in: .min ... .max)
        var section = SSHWriter()
        section.uint32(check); section.uint32(check)
        var body = section.data + priv.data
        var pad: UInt8 = 1
        while body.count % 8 != 0 { body.append(pad); pad += 1 }

        var file = SSHWriter()
        file.string("none"); file.string("none"); file.string(Data()); file.uint32(1)
        file.string(pub.data); file.string(body)
        let blob = Data("openssh-key-v1\0".utf8) + file.data
        let pem = "-----BEGIN OPENSSH PRIVATE KEY-----\n"
            + blob.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
            + "\n-----END OPENSSH PRIVATE KEY-----\n"
        // Read it back so only a key the agent can use is ever returned.
        guard let parsed = try? SSHPrivateKey(pem: pem), parsed.type == type else { return nil }
        return OpenSSHKey(privateKey: pem, publicKey: parsed.authorizedKey, fingerprint: parsed.fingerprint, keyType: type)
    }

    // MARK: Helpers

    private static let ed25519OID = Data([0x2B, 0x65, 0x70])
    private static let rsaOID = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])
    private static let ecPublicKeyOID = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
    /// PrivateKeyInfo { 0, { id-Ed25519 }, OCTET STRING { OCTET STRING (32) } } before the seed.
    private static let ed25519Prefix = Data([0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70,
                                             0x04, 0x22, 0x04, 0x20])

    private static func ecdsa(_ type: String, _ curve: String, _ point: Data, _ d: Data, _ pub: inout SSHWriter, _ priv: inout SSHWriter) {
        pub.string(type); pub.string(curve); pub.string(point)
        priv.string(type); priv.string(curve); priv.string(point); priv.mpint(d)
    }

    private static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let n = content.count
        if n < 0x80 { out.append(UInt8(n)) } else {
            let len = withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) }.drop { $0 == 0 }
            out.append(0x80 | UInt8(len.count)); out.append(contentsOf: len)
        }
        return out + content
    }

    /// Just enough DER to walk a PrivateKeyInfo: the direct children of one constructed value.
    private enum DER {
        struct Node { let tag: UInt8; let content: Data }

        static func children(_ data: Data) -> [Node]? {
            guard let outer = read(Data(data), at: 0), outer.end == data.count else { return nil }
            return elements(outer.node.content)
        }

        /// The values laid end to end in `content`.
        static func elements(_ content: Data) -> [Node]? {
            let content = Data(content)
            var nodes: [Node] = []
            var offset = 0
            while offset < content.count {
                guard let next = read(content, at: offset) else { return nil }
                nodes.append(next.node); offset = next.end
            }
            return nodes
        }

        private static func read(_ data: Data, at start: Int) -> (node: Node, end: Int)? {
            let bytes = [UInt8](data)
            guard start + 2 <= bytes.count else { return nil }
            var i = start + 1
            var length = Int(bytes[i]); i += 1
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard (1...4).contains(count), i + count <= bytes.count else { return nil }
                length = bytes[i..<i + count].reduce(0) { $0 << 8 | Int($1) }
                i += count
            }
            guard length >= 0, i + length <= bytes.count else { return nil }
            return (Node(tag: bytes[start], content: Data(bytes[i..<i + length])), i + length)
        }
    }
}
