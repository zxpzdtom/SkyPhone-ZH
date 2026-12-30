// SkyPhone 中文版：中文分流与 iPhone 直连 Azure Speech。
import Foundation
import Security

enum MandarinText {
    static let sample = "你好，我是手机助手。现在可以用中文回答你的问题了。"
    static func useChinese(_ text: String, detected: String?, locale: String) -> Bool {
        if text.unicodeScalars.contains(where: { (0x3040...0x30ff).contains($0.value) || (0xac00...0xd7a3).contains($0.value) }) { return false }
        if text.unicodeScalars.contains(where: {
            (0x3400...0x9fff).contains($0.value) || (0x20000...0x323af).contains($0.value)
        }) { return true }
        if detected?.hasPrefix("zh") == true { return true }
        return !text.contains(where: { $0.isLetter }) || (detected == nil && locale.hasPrefix("zh") && text.count <= 4)
    }

    // Short answers play in full. Bound speaker time and keep longer details in the inbox.
    static func spoken(_ text: String) -> String {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.count <= 46 && clean.utf8.count <= 400 { return clean }
        let prefix = String(clean.prefix(36))
        let first = prefix.firstIndex(where: { "。！？\n".contains($0) })
        return first.map { String(prefix[...$0]) + "详情请看回复。" } ?? "收到一条长回复，请在手机上查看全文。"
    }
}

enum VoiceIssue: Error, Equatable {
    case invalidKey, region, keychain, unauthorized, unavailable, busy, invalidAudio, network

    var hint: String {
        switch self {
        case .invalidKey: "请填写有效的 Azure 语音资源 Key。"
        case .region: "请检查 Azure 资源区域，例如 eastus。"
        case .keychain: "无法访问本机钥匙串。请解锁 iPhone 后重试。"
        case .unauthorized: "验证失败，请核对 Azure 语音 Key、资源区域和访问权限。"
        case .unavailable: "此资源暂时无法使用晓晓高清语音。请检查区域和资源类型。"
        case .busy: "已达到 Azure 用量或请求限制，请稍后再试。"
        case .invalidAudio: "晓晓没有返回可播放的声音，请重试。"
        case .network: "暂时无法连接微软语音服务，请检查网络后重试。"
        }
    }
}

/// The credential is sent only in a POST header to the selected Azure region.
/// No user-defined host, URL, SSML, proxy credential, or redirect is accepted.
struct AzureSpeech: Codable, Sendable {
    static let defaultRegion = "eastus"
    static let voice = "zh-CN-Xiaoxiao:DragonHDFlashLatestNeural"
    private let key: String
    let region: String

    init(key: String, region: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (16...256).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw VoiceIssue.invalidKey
        }
        self.key = value
        self.region = try Self.validRegion(region)
    }

    static func validRegion(_ input: String) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["eastus", "westeurope", "southeastasia", "chinanorth3"].contains(value) else {
            throw VoiceIssue.region
        }
        return value
    }

    func request(for text: String) throws -> URLRequest {
        let code = try Self.validRegion(region)
        let host = code + (code == "chinanorth3" ? ".tts.speech.azure.cn" : ".tts.speech.microsoft.com")
        guard let url = URL(string: "https://\(host)/cognitiveservices/v1"),
              !text.isEmpty, text.utf8.count <= 2048, text.count <= 220 else { throw VoiceIssue.invalidAudio }
        let filtered = text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || $0 == "\r" || ($0.value >= 32 && $0.value != 0xfffe && $0.value != 0xffff)
        }
        let escaped = String(filtered)
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        guard !escaped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw VoiceIssue.invalidAudio }
        let xml = """
        <speak version="1.0" xmlns="http://www.w3.org/2001/10/synthesis" xml:lang="zh-CN"><voice name="\(Self.voice)"><prosody rate="+5%">\(escaped)</prosody></voice></speak>
        """
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        request.setValue("application/ssml+xml", forHTTPHeaderField: "Content-Type")
        request.setValue("raw-24khz-16bit-mono-pcm", forHTTPHeaderField: "X-Microsoft-OutputFormat")
        request.setValue("SkyPhoneZH", forHTTPHeaderField: "User-Agent")
        request.httpBody = Data(xml.utf8)
        return request
    }

    static func decode(_ bytes: Data, response: URLResponse) throws -> [Float] {
        guard let http = response as? HTTPURLResponse else { throw VoiceIssue.network }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw VoiceIssue.unauthorized
        case 429: throw VoiceIssue.busy
        case 400, 404, 415, 422: throw VoiceIssue.unavailable
        default: throw VoiceIssue.network
        }
        let mime = response.mimeType ?? ""
        guard (mime.hasPrefix("audio/") || mime == "application/octet-stream"),
              (960...720000).contains(bytes.count), bytes.count.isMultiple(of: 2),
              !bytes.starts(with: Data("RIFF".utf8)) else { throw VoiceIssue.invalidAudio }
        let pcm: [Float] = bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            stride(from: 0, to: bytes.count, by: 2).map {
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0, as: Int16.self))) / 32768
            }
        }
        guard pcm.contains(where: { abs($0) > 0.0001 }) else { throw VoiceIssue.invalidAudio }
        return pcm
    }

    func synthesize(_ text: String) async throws -> [Float] {
        let request = try request(for: text)
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 14
        config.timeoutIntervalForResource = 16
        let session = URLSession(configuration: config, delegate: NoVoiceRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        return try Self.decode(data, response: response)
    }
}

final class NoVoiceRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// One device-only item. Replace only after the new voice has returned valid audio.
enum VoiceKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "cn.anyask.skyphone.zh") + ".voice.azure",
         kSecAttrAccount as String: "speech",
         kSecAttrSynchronizable as String: false]
    }

    static func read() throws -> AzureSpeech? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let resource = try? JSONDecoder().decode(AzureSpeech.self, from: data) else { throw VoiceIssue.keychain }
        return resource
    }

    static func save(_ resource: AzureSpeech) throws {
        let fields: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(resource),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(fields) { _, value in value } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw VoiceIssue.keychain }
    }

    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw VoiceIssue.keychain }
    }
}
