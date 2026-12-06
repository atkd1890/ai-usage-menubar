import CryptoKit
import Foundation

/// EC P-256 DPoP key stored by Grok Build (`cursorAuth/dpopKey`) and used to sign `dpop+jwt` proofs.
struct CursorDpopKey: Equatable, Sendable {
    let x: String
    let y: String
    let privateKeyD: String

    static func decode(storedValue: String, password: String) -> CursorDpopKey? {
        let encryptedPayload: Data?
        if storedValue.hasPrefix(CursorTokenCodec.prefix) {
            encryptedPayload = Data(base64Encoded: String(storedValue.dropFirst(CursorTokenCodec.prefix.count)))
        } else if let rawData = storedValue.data(using: .utf8),
                  let bufferObject = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                  bufferObject["type"] as? String == "Buffer",
                  let byteNumbers = bufferObject["data"] as? [NSNumber] {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(byteNumbers.count)
            for num in byteNumbers {
                let value = num.intValue
                guard (0...255).contains(value) else { return nil }
                bytes.append(UInt8(value))
            }
            encryptedPayload = Data(bytes)
        } else {
            encryptedPayload = nil
        }

        guard let encryptedPayload,
              let plaintext = try? ChromiumSafeStorageCodec.decrypt(encryptedPayload, password: password),
              let jwkPayload = try? JSONSerialization.jsonObject(with: plaintext) as? [String: Any],
              jwkPayload["kind"] as? String == "webcrypto-p256",
              let publicJwk = jwkPayload["publicJwk"] as? [String: Any],
              publicJwk["kty"] as? String == "EC",
              publicJwk["crv"] as? String == "P-256",
              let x = publicJwk["x"] as? String,
              let y = publicJwk["y"] as? String,
              let d = jwkPayload["privateKeyD"] as? String,
              let dData = ProviderParsing.base64URLData(d),
              dData.count == 32,
              (try? P256.Signing.PrivateKey(rawRepresentation: dData)) != nil else {
            return nil
        }
        return CursorDpopKey(x: x, y: y, privateKeyD: d)
    }

    func signProof(
        method: String = "POST",
        url: URL,
        now: Date,
        jti: String = UUID().uuidString
    ) throws -> String {
        guard let dData = ProviderParsing.base64URLData(privateKeyD),
              dData.count == 32 else {
            throw CursorTokenCodec.failure
        }
        let key = try P256.Signing.PrivateKey(rawRepresentation: dData)
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.query = nil
        components?.fragment = nil
        let htu = components?.string ?? url.absoluteString

        let headerObject: [String: Any] = [
            "typ": "dpop+jwt",
            "alg": "ES256",
            "jwk": [
                "kty": "EC",
                "crv": "P-256",
                "x": x,
                "y": y
            ]
        ]
        let payloadObject: [String: Any] = [
            "jti": jti,
            "htm": method.uppercased(),
            "htu": htu,
            "iat": Int(now.timeIntervalSince1970)
        ]

        let headerData = try JSONSerialization.data(withJSONObject: headerObject, options: [.sortedKeys, .withoutEscapingSlashes])
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObject, options: [.sortedKeys, .withoutEscapingSlashes])
        let signingInput = "\(Self.base64URLEncode(headerData)).\(Self.base64URLEncode(payloadData))"
        let signature = try key.signature(for: Data(signingInput.utf8))
        return "\(signingInput).\(Self.base64URLEncode(signature.rawRepresentation))"
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Cursor's Electron safeStorage envelope on macOS.
struct CursorTokenCodec {
    static let prefix = "cursor-safe-storage:v1:"
    static let keychainService = "Cursor Safe Storage"

    static func decode(_ value: String, password: String) throws -> String {
        guard value.hasPrefix(prefix),
              let payload = Data(base64Encoded: String(value.dropFirst(prefix.count))),
              let plaintext = try? ChromiumSafeStorageCodec.decrypt(payload, password: password),
              let token = String(data: plaintext, encoding: .utf8), !token.isEmpty else {
            throw failure
        }
        return token
    }

    static func encode(_ token: String, password: String) throws -> String {
        do {
            return prefix + (try ChromiumSafeStorageCodec.encrypt(Data(token.utf8), password: password)).base64EncodedString()
        } catch { throw failure }
    }

    static var failure: ProviderFailure {
        ProviderFailure(.storage, "Grok Build credentials could not be decrypted. Open Grok Build and try again.")
    }
}
