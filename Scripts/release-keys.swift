// Helps `setup-release.sh` and `release.sh` with keys. Prints nothing but what was asked for.
//   new                           a new key for signing updates
//   public                        the public half of the key on standard input
//   export <SHA-1> <file> [keychain]   one signing identity as .p12, with the password on standard input. macOS asks first.
import CryptoKit
import Foundation
import Security

func fail(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(1) }
func input() -> String { (readLine() ?? "").trimmingCharacters(in: .whitespaces) }

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "new":
    print(Curve25519.Signing.PrivateKey().rawRepresentation.base64EncodedString())
case "public":
    guard let seed = Data(base64Encoded: input()), let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else { fail("The update key cannot be read.") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "export" where arguments.count >= 4:
    var query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true]
    if arguments.count > 4 {
        var keychain: SecKeychain?
        guard SecKeychainOpen(arguments[4], &keychain) == errSecSuccess, let keychain else { fail("The keychain cannot be opened.") }
        query[kSecMatchSearchList] = [keychain]
    }
    var found: CFTypeRef?
    SecItemCopyMatching(query as CFDictionary, &found)
    let identity = (found as? [SecIdentity] ?? []).first { identity in
        var certificate: SecCertificate?
        SecIdentityCopyCertificate(identity, &certificate)
        guard let certificate else { return false }
        return Insecure.SHA1.hash(data: SecCertificateCopyData(certificate) as Data).map { String(format: "%02X", $0) }.joined() == arguments[2].uppercased()
    }
    guard let identity else { fail("This signing identity is not on this Mac.") }
    let password = Unmanaged.passRetained(input() as CFString)
    var parameters = SecItemImportExportKeyParameters(), data: CFData?
    parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
    parameters.passphrase = Unmanaged<CFTypeRef>.fromOpaque(password.toOpaque())
    let status = SecItemExport(identity, .formatPKCS12, [], &parameters, &data)
    guard status == errSecSuccess, let data else { fail("Not exported: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")") }
    guard FileManager.default.createFile(atPath: arguments[3], contents: data as Data, attributes: [.posixPermissions: 0o600]) else { fail("The file cannot be written.") }
default:
    fail("new | public | export <SHA-1> <file> [keychain]")
}
