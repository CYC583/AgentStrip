import Foundation
import CommonCrypto

/// Decrypts an Electron `safeStorage` ("v10") blob the way Chromium does on macOS.
///
/// Grok Bot (like Cursor and Chrome) stores its login tokens in a JSON file, each value encrypted with a
/// random password that lives in the login keychain under the app's "Safe Storage" item. The recipe is fixed:
/// PBKDF2-HMAC-SHA1(password, salt="saltysalt", iterations=1003, keyLen=16) → AES-128-CBC, IV = sixteen 0x20
/// bytes, after dropping the 3-byte "v10" prefix. These are the app's own credentials, read only to show the
/// user their own balance, and never leave this machine except as the request the token already authorises.
public enum SafeStorage {
    /// Reads the "Safe Storage" password for an app from the login keychain. `service` is e.g. "Grok Bot Safe Storage".
    public static func keychainPassword(service: String) -> String? {
        guard let pw = Subprocess.output("/usr/bin/security", ["find-generic-password", "-s", service, "-w"]),
              !pw.isEmpty else { return nil }
        return pw
    }

    /// Decrypts one base64 "v10" value to UTF-8 text, or nil if the password is wrong or the format is unexpected.
    public static func decrypt(base64Value: String, password: String) -> String? {
        guard let blob = Data(base64Encoded: base64Value), blob.count > 3,
              blob.prefix(3) == Data("v10".utf8) else { return nil }
        let ciphertext = blob.dropFirst(3)

        var key = Data(count: 16)
        let ok = key.withUnsafeMutableBytes { keyBuf -> Int32 in
            "saltysalt".withCString { saltPtr in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     password, password.utf8.count,
                                     UnsafeRawPointer(saltPtr).assumingMemoryBound(to: UInt8.self), "saltysalt".utf8.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                     keyBuf.bindMemory(to: UInt8.self).baseAddress, 16)
            }
        }
        guard ok == kCCSuccess else { return nil }

        let iv = Data(repeating: 0x20, count: 16)
        let capacity = ciphertext.count + kCCBlockSizeAES128
        var out = Data(count: capacity)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            ciphertext.withUnsafeBytes { ctBuf in
                iv.withUnsafeBytes { ivBuf in
                    key.withUnsafeBytes { keyBuf in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, 16,
                                ivBuf.baseAddress,
                                ctBuf.baseAddress, ciphertext.count,
                                outBuf.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.removeSubrange(moved..<out.count)
        return String(data: out, encoding: .utf8)
    }
}
