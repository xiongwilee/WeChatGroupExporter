import Foundation
import Security

/// The certificate the Channels helper made on this Mac. It is valid for the two Channels hosts only and
/// trusted for this user only; macOS asks before that changes.
public struct ChannelsCertificate: @unchecked Sendable {
    private let certificate: SecCertificate

    public init?(pem: URL) {
        guard let text = try? String(contentsOf: pem, encoding: .utf8),
              let data = Data(base64Encoded: text.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()),
              let certificate = SecCertificateCreateWithData(nil, data as CFData) else { return nil }
        self.certificate = certificate
    }

    public var isTrusted: Bool {
        var settings: CFArray?
        return SecTrustSettingsCopyTrustSettings(certificate, .user, &settings) == errSecSuccess
    }

    /// Shows the system's own confirmation. Blocks until it is answered.
    public func trust() throws {
        let added = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: certificate] as CFDictionary, nil)
        guard added == errSecSuccess || added == errSecDuplicateItem else { throw ChatVideoError.setupFailed("没能保存证书（\(added)）") }
        let web: [String: Any] = [kSecTrustSettingsPolicy: SecPolicyCreateSSL(true, nil), kSecTrustSettingsResult: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)]
        let status = SecTrustSettingsSetTrustSettings(certificate, .user, [web] as CFArray)
        guard status == errSecSuccess else {
            throw ChatVideoError.setupFailed(status == errAuthorizationCanceled || status == errSecUserCanceled ? "你取消了证书授权" : "没能信任证书（\(status)）")
        }
    }

    public func remove() throws {
        if isTrusted {
            let status = SecTrustSettingsRemoveTrustSettings(certificate, .user)
            guard status == errSecSuccess else {
                throw ChatVideoError.setupFailed(status == errAuthorizationCanceled || status == errSecUserCanceled ? "你取消了移除" : "没能移除证书（\(status)）")
            }
        }
        SecItemDelete([kSecClass: kSecClassCertificate, kSecMatchItemList: [certificate]] as CFDictionary)
    }
}
