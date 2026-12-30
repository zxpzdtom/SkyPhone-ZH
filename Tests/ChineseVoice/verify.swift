// Offline tests of the direct Azure Speech request. Never load or send a real credential.
import Foundation
@main enum Check {
    static func main() async throws {
        for (s, guess, expected) in [("好","en",true),("准备好了","zh-Hant",true),("打开 iPhone 设置","en",true),("Wi-Fi 连接正常。","en",true),("2 + 2 = 4","en",true),("Hi","en",false),("こんにちは世界","ja",false),("Hello world","en",false)] {
            precondition(MandarinText.useChinese(s, detected: guess, locale: "en") == expected)
        }
        precondition(MandarinText.spoken(MandarinText.sample) == MandarinText.sample)
        precondition(MandarinText.spoken(String(repeating: "中",count:200)).count <= 46)
        func expect(_ kind: VoiceIssue, _ operation: () throws -> Void) {
            do { try operation(); fatalError("Expected an error") }
            catch { precondition((error as? VoiceIssue) == kind) }
        }
        let fake = "test" + String(repeating: "0", count: 28)
        for invalid in ["https://example.org", "eastus.co", "asdf:8080", "eastus/x", "us@eastus", "", "北美"] {
            expect(.region) { _ = try AzureSpeech(key: fake, region: invalid) }
        }
        for invalid in ["", "   ", "abc", fake + "\nheader"] {
            expect(.invalidKey) { _ = try AzureSpeech(key: invalid, region: "eastus") }
        }
        let resource = try AzureSpeech(key: "  " + fake + "\n", region: " EASTUS ")
        for code in ["eastus", "southeastasia", "westeurope", "chinanorth3"] {
            let url = try AzureSpeech(key:fake, region:code).request(for:"测试").url!
            precondition(url.host == code + (code == "chinanorth3" ? ".tts.speech.azure.cn" : ".tts.speech.microsoft.com"))
        }
        let request = try resource.request(for: "中文 & 1 < 2 <audio src='abc'/>")
        precondition(request.url?.absoluteString == "https://eastus.tts.speech.microsoft.com/cognitiveservices/v1")
        precondition(request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField:"Ocp-Apim-Subscription-Key") == fake)
        precondition(request.value(forHTTPHeaderField:"X-Microsoft-OutputFormat") == "raw-24khz-16bit-mono-pcm")
        let xml = String(decoding: request.httpBody!, as: UTF8.self)
        precondition(!xml.contains(fake) && !xml.contains("<audio") && xml.contains("中文 &amp; 1 &lt; 2"))
        precondition(xml.contains("zh-CN-Xiaoxiao:DragonHDFlashLatestNeural") && xml.contains("rate=\"+5%\""))
        func response(_ n:Int, mime:String = "audio/basic") -> HTTPURLResponse {
            HTTPURLResponse(url:request.url!, statusCode:n, httpVersion:nil, headerFields:["Content-Type":mime])!
        }
        let errors: [(Int,VoiceIssue)] = [(401,.unauthorized),(403,.unauthorized),(400,.unavailable),(429,.busy),(500,.network),(302,.network)]
        for (n,issue) in errors {
            expect(issue) { _ = try AzureSpeech.decode(Data(), response:response(n)) }
        }
        var raw = Data(repeating: 0, count: 24000)
        expect(.invalidAudio) { _ = try AzureSpeech.decode(raw, response:response(200)) }
        raw[1] = 64
        let samples = try AzureSpeech.decode(raw, response:response(200))
        precondition(samples.count == 12000 && samples[0] == 0.5)
        expect(.invalidAudio) { _ = try AzureSpeech.decode(raw, response:response(200,mime:"text/html")) }
        expect(.invalidAudio) { _ = try AzureSpeech.decode(raw.dropLast(), response:response(200)) }
        if CommandLine.arguments.count == 2 {
            let wav = try Data(contentsOf: URL(fileURLWithPath:CommandLine.arguments[1]))
            let pos = wav.range(of: Data("data".utf8))!.upperBound + 4
            let speech = try AzureSpeech.decode(wav.subdata(in: pos..<wav.count), response:response(200))
            precondition(speech.count > 24000 && speech.map(abs).max()! > 0.01)
            print("已有晓晓试听样本播放数据通过，时长 \(Double(speech.count)/24000) 秒")
        }
        print("中文分流、Azure 请求、SSML 转义、错误提示、PCM 解析通过，未连接外部服务")
    }
}
