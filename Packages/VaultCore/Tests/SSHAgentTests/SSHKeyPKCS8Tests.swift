import Foundation
import Testing
@testable import SSHAgent

@Suite(.serialized) struct SSHKeyPKCS8Tests {
    /// OpenSSH → PKCS#8 → OpenSSH keeps the key, its type and comment, for every type the agent signs with.
    @Test func roundTripsEveryKeyType() throws {
        for (name, args) in SSHAgentTests.keyTypes {
            let k = try SSHAgentTests.makeKey("pkcs8-" + name, args)
            let original = try SSHPrivateKey(pem: k.pem)
            let exported = try SSHKeyPKCS8.pkcs8(fromOpenSSH: k.pem)
            #expect(exported.keyType == original.type, "\(name)")
            #expect(exported.comment == "pkcs8-\(name)@test", "\(name)")
            let back = try #require(SSHKeyPKCS8.openSSH(fromPKCS8: exported.der, comment: exported.comment), "\(name)")
            #expect(back.publicKey == k.pub, "\(name)")
            #expect(back.fingerprint == original.fingerprint, "\(name)")
            #expect(back.keyType == original.type, "\(name)")
            // The converted key signs like the original.
            let converted = try SSHPrivateKey(pem: back.privateKey)
            #expect(converted.publicBlob == original.publicBlob, "\(name)")
            #expect(try !converted.sign(Data("hello".utf8), flags: .rsaSHA256).isEmpty, "\(name)")
        }
    }

    /// PKCS#8 written by OpenSSH itself (not by us) imports to the same key.
    @Test func readsPKCS8WrittenByOpenSSH() throws {
        for (name, args) in SSHAgentTests.keyTypes {
            let k = try SSHAgentTests.makeKey("ossl-" + name, args)
            let (status, _) = try SSHAgentTests.run("ssh-keygen", ["-p", "-q", "-m", "PKCS8", "-N", "", "-P", "", "-f", k.path.path])
            guard status == 0 else { continue } // this ssh-keygen can't write this type as PKCS#8
            let pem = try String(contentsOf: k.path, encoding: .utf8)
            guard pem.contains("BEGIN PRIVATE KEY") else { continue }
            let body = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
            let der = try #require(Data(base64Encoded: body))
            let imported = try #require(SSHKeyPKCS8.openSSH(fromPKCS8: der, comment: "c"), "\(name)")
            #expect(imported.publicKey.hasPrefix(k.pub.split(separator: " ").prefix(2).joined(separator: " ")), "\(name)")
        }
    }

    @Test func rejectsKeysItCannotUse() {
        #expect(SSHKeyPKCS8.openSSH(fromPKCS8: Data([0x30, 0x03, 0x02, 0x01, 0x00])) == nil)
        #expect(SSHKeyPKCS8.openSSH(fromPKCS8: Data("not der".utf8)) == nil)
        #expect(throws: SSHPrivateKey.Failure.notOpenSSH) { try SSHKeyPKCS8.pkcs8(fromOpenSSH: "-----BEGIN PRIVATE KEY-----") }
    }
}
