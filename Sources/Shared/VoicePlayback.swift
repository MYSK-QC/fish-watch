import AVFoundation
import Combine
import Foundation
import SwiftUI

private final class VoiceNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class VoicePlayback: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var activeID: UUID?
    @Published private(set) var loading = false
    @Published private(set) var errorID: UUID?
    @Published private(set) var errorText: String?

    private let session = URLSession(configuration: .ephemeral, delegate: VoiceNoRedirects(), delegateQueue: nil)
    private var task: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var audioSessionActive = false

    func toggle(_ message: ChatMessage, settings: EndpointSettings) {
        if activeID == message.id { stop(); return }
        stop()
        errorID = nil
        errorText = nil
        guard let voice = message.voice, voice.valid,
              let request = ChatClient(settings: settings).makeVoiceRequest(id: message.id) else { return }
        activeID = message.id
        loading = true
        task = Task {
            do {
                let (stream, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    throw ChatError(message: "语音暂时下载不了，点一下重试")
                }
                let type = http.mimeType
                let expectedType = voice.format == "wav" ? "audio/wav" : "audio/mpeg"
                guard type == expectedType, response.expectedContentLength < 0 ||
                    response.expectedContentLength == Int64(voice.bytes) else {
                    throw ChatError(message: "语音文件不完整")
                }
                var data = Data()
                data.reserveCapacity(voice.bytes)
                for try await byte in stream {
                    guard data.count < voice.bytes else { throw ChatError(message: "语音文件大小不符") }
                    data.append(byte)
                }
                guard data.count == voice.bytes else { throw ChatError(message: "语音文件不完整") }
                try Task.checkCancellation()
                try await prepareAudioSession()
                guard !Task.isCancelled, activeID == message.id else {
                    if activeID == nil { endAudioSession() }
                    return
                }
                audioSessionActive = true
                let audio = try AVAudioPlayer(data: data)
                guard (0...61).contains(audio.duration), audio.duration > 0 else {
                    throw ChatError(message: "只支持播放一分钟以内的语音")
                }
                player = audio
                audio.delegate = self
                guard audio.play() else { throw ChatError(message: "语音无法播放，检查音频输出") }
                loading = false
            } catch {
                guard !Task.isCancelled, activeID == message.id else { return }
                stop()
                errorID = message.id
                errorText = (error as? ChatError)?.message ?? "语音播放失败，点一下重试"
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
        player?.stop()
        player = nil
        activeID = nil
        loading = false
        if audioSessionActive {
            audioSessionActive = false
            endAudioSession()
        }
    }

    private func prepareAudioSession() async throws {
        let audio = AVAudioSession.sharedInstance()
        #if os(watchOS)
        try audio.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            audio.activate(options: []) { success, error in
                if success { continuation.resume() }
                else { continuation.resume(throwing: error ?? ChatError(message: "没有可用的音频输出")) }
            }
        }
        #else
        try audio.setCategory(.playback)
        try audio.setActive(true)
        #endif
    }

    private func endAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.finish(identity, error: flag ? nil : "语音提前结束，点一下重试")
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            self?.finish(identity, error: "无法解码这条语音")
        }
    }

    private func finish(_ identity: ObjectIdentifier, error: String?) {
        guard let player, ObjectIdentifier(player) == identity else { return }
        let id = activeID
        stop()
        if let error { errorID = id; errorText = error }
    }

}

@MainActor
struct VoiceMessageButton: View {
    @ObservedObject var playback: VoicePlayback
    let message: ChatMessage
    let settings: EndpointSettings

    private var active: Bool { playback.activeID == message.id }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Button {
                playback.toggle(message, settings: settings)
            } label: {
                Label(active ? (playback.loading ? "加载中" : "停止播放") : "播放语音",
                      systemImage: active ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(active ? "停止语音" : "播放语音")
            if playback.errorID == message.id, let problem = playback.errorText {
                Text(problem).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .contain)
    }
}
