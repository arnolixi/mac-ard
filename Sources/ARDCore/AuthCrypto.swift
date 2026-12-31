import CryptoKit
import Foundation

public enum AuthCrypto {
    /// 生成随机挑战 Nonce（32 字节 Hex）
    public static func generateNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// 计算 HMAC-SHA256 挑战响应签名：HMAC(key: passcode, data: nonce + ":" + clientDeviceId)
    public static func computeResponse(passcode: String, nonce: String, clientDeviceId: String) -> String {
        let key = SymmetricKey(data: Data(passcode.utf8))
        let message = Data("\(nonce):\(clientDeviceId)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    /// 常量时间校验挑战响应
    public static func verifyResponse(
        expectedPasscode: String,
        nonce: String,
        clientDeviceId: String,
        responseHex: String
    ) -> Bool {
        let expected = computeResponse(passcode: expectedPasscode, nonce: nonce, clientDeviceId: clientDeviceId)
        guard expected.utf8.count == responseHex.utf8.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(expected.utf8, responseHex.utf8) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    /// 计算数据短哈希（用于剪贴板防回环风暴检测）
    public static func shortHash(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}
