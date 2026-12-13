import Foundation
import Security

/// An RSA private key held by the Security framework, never stored in a keychain.
public struct RsaPrivateKey: @unchecked Sendable {
    // SecKey is an immutable, thread-safe Core Foundation object; it only lacks the annotation.
    let securityKey: SecKey
}

/// RSA-OAEP as Bitwarden uses it: to wrap organization keys for a member's key pair.
public enum RsaCipher {
    /// Imports the PKCS#8 private key that Bitwarden stores (encrypted) for the account.
    public static func makePrivateKey(pkcs8DerEncoded: Data) throws -> RsaPrivateKey {
        // The Security framework imports RSA keys in PKCS#1 form only, which PKCS#8 wraps as
        // SEQUENCE { version, SEQUENCE { algorithm, parameters }, OCTET STRING { PKCS#1 key } }.
        var outerReader = DerEncoding.Reader(pkcs8DerEncoded)
        var privateKeyInfoReader = DerEncoding.Reader(try outerReader.readElement(expecting: .sequence))
        _ = try privateKeyInfoReader.readElement(expecting: .integer)
        var algorithmReader = DerEncoding.Reader(try privateKeyInfoReader.readElement(expecting: .sequence))
        let algorithmIdentifier = try algorithmReader.readElement(expecting: .objectIdentifier)
        guard algorithmIdentifier == DerEncoding.rsaEncryptionObjectIdentifier else {
            throw CryptoError.malformedPrivateKey
        }
        let pkcs1PrivateKey = try privateKeyInfoReader.readElement(expecting: .octetString)

        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        var unmanagedError: Unmanaged<CFError>?
        guard
            let securityKey = SecKeyCreateWithData(
                pkcs1PrivateKey as CFData,
                attributes as CFDictionary,
                &unmanagedError
            )
        else {
            _ = unmanagedError?.takeRetainedValue()
            throw CryptoError.malformedPrivateKey
        }
        return RsaPrivateKey(securityKey: securityKey)
    }

    public static func decrypt(_ encrypted: EncryptedString, with privateKey: RsaPrivateKey) throws -> Data {
        let algorithm: SecKeyAlgorithm
        let ciphertext: Data
        switch encrypted {
        case .rsa2048OaepSha1(let rsaCiphertext):
            algorithm = .rsaEncryptionOAEPSHA1
            ciphertext = rsaCiphertext
        case .rsa2048OaepSha256(let rsaCiphertext):
            algorithm = .rsaEncryptionOAEPSHA256
            ciphertext = rsaCiphertext
        case .aesCbc256HmacSha256:
            throw CryptoError.unsupportedEncryptionType("symmetric value given to the RSA cipher")
        }
        var unmanagedError: Unmanaged<CFError>?
        guard
            let plaintext = SecKeyCreateDecryptedData(
                privateKey.securityKey,
                algorithm,
                ciphertext as CFData,
                &unmanagedError
            )
        else {
            throw CryptoError.rsaOperationFailed(describe(unmanagedError))
        }
        return plaintext as Data
    }

    private static func describe(_ unmanagedError: Unmanaged<CFError>?) -> String {
        guard let error = unmanagedError?.takeRetainedValue() else {
            return "unknown Security framework error"
        }
        return CFErrorCopyDescription(error) as String
    }
}
