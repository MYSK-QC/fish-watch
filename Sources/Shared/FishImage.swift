import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

private final class ImageNoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum FishImageLoader {
    private static let session = URLSession(configuration: .ephemeral, delegate: ImageNoRedirects(), delegateQueue: nil)

    static func load(id: UUID, settings: EndpointSettings, asset: ImageAttachment.Asset,
                     variant: ImageAttachment.Variant) async throws -> CGImage {
        let error = ChatError(message: "图片暂时加载不了")
        guard asset.valid(for: variant),
              let request = ChatClient(settings: settings).makeImageRequest(id: id, variant: variant) else { throw error }
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == "image/jpeg", http.expectedContentLength < 0 ||
                http.expectedContentLength == Int64(asset.bytes) else { throw error }
        var bytes = Data()
        bytes.reserveCapacity(asset.bytes)
        for try await byte in stream {
            guard bytes.count < asset.bytes else { throw error }
            bytes.append(byte)
        }
        try Task.checkCancellation()
        #if os(watchOS)
        let maxPixels = variant == .thumb ? 320 : 960
        #else
        let maxPixels = variant == .thumb ? 320 : 1440
        #endif
        guard let image = FishImageCodec.decode(bytes, asset: asset, maxPixels: maxPixels) else { throw error }
        return image

    }
}

@MainActor
struct FishImageBubble: View {
    let message: ChatMessage
    let image: ImageAttachment
    let settings: EndpointSettings
    @State private var preview: CGImage?
    @State private var failed = false
    @State private var showing = false
    @State private var thumbnailAttempt = 0

    var body: some View {
        Button { showing = true } label: {
            Group {
                if let preview {
                    Image(decorative: preview, scale: 1).resizable().scaledToFit()
                } else {
                    Label(failed ? "图片 · 点开重试" : "图片", systemImage: "photo")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            #if os(watchOS)
            .aspectRatio(CGFloat(image.thumb.width) / CGFloat(max(1, image.thumb.height)), contentMode: .fit)
            .frame(minHeight: 56, maxHeight: 132)
            .frame(maxWidth: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            #else
            .frame(width: 172, height: 124)
            #endif
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(message.text == "[图片]" ? "打开图片" : "打开图片：\(message.text)")
        .task(id: thumbnailAttempt) {
            guard preview == nil else { return }
            do {
                let picture = try await FishImageLoader.load(id: message.id, settings: settings,
                                                             asset: image.thumb, variant: .thumb)
                if !Task.isCancelled { preview = picture; failed = false }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .sheet(isPresented: $showing, onDismiss: {
            #if os(watchOS)
            if preview == nil && failed { thumbnailAttempt += 1 }
            #endif
        }) {
            FishImageDetail(id: message.id, asset: image.detail, settings: settings,
                            caption: message.text == "[图片]" ? "" : message.text, preview: preview)
        }
    }
}

@MainActor
private struct FishImageDetail: View {
    let id: UUID
    let asset: ImageAttachment.Asset
    let settings: EndpointSettings
    let caption: String
    let preview: CGImage?
    @Environment(\.dismiss) private var dismiss
    @State private var picture: CGImage?
    @State private var failed = false
    @State private var attempt = 0
    @State private var scale = 1.0
    @State private var drift = CGSize.zero
    @GestureState private var drag = CGSize.zero
    #if os(watchOS)
    @FocusState private var crownFocused: Bool
    @State private var zoomRevision = 0
    @State private var showsZoom = false
    #else
    @GestureState private var magnification = 1.0
    #endif

    var body: some View {
        Group {
            #if os(watchOS)
            watchDetail
            #else
            phoneDetail
            #endif
        }
        .task(id: attempt) {
            do {
                let result = try await FishImageLoader.load(id: id, settings: settings,
                                                            asset: asset, variant: .detail)
                if !Task.isCancelled { picture = result }
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    #if os(watchOS)
    private var watchDetail: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            magnifier.ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        }
        .overlay(alignment: .topTrailing) {
            if showsZoom {
                Text("\(Int((scale * 100).rounded()))%")
                    .font(.footnote.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .padding(.trailing, 5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if failed {
                Button("重试") { failed = false; attempt += 1 }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                    .padding(.bottom, 3)
            } else if picture == nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("加载清晰图片")
                    .padding(5)
                    .background(Color.black.opacity(0.75), in: Capsule())
                    .padding(.bottom, 3)
                    .allowsHitTesting(false)
            }
        }
        .task(id: zoomRevision) {
            guard zoomRevision != 0 else { return }
            showsZoom = true
            do {
                try await Task.sleep(for: .milliseconds(850))
                if !Task.isCancelled { showsZoom = false }
            } catch { /* The next crown step restarts the timer. */ }
        }
    }
    #else
    private var phoneDetail: some View {
        VStack(spacing: 4) {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark").padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭图片")
                Spacer()
                if failed {
                    Button("重试") { failed = false; attempt += 1 }
                        .buttonStyle(.plain)
                } else if picture == nil {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel("加载清晰图片")
                } else {
                    Button(scale > 1 ? "还原" : "放大") {
                        scale = scale > 1 ? 1 : 2
                        drift = .zero
                    }
                    .buttonStyle(.plain)
                }
            }
            .font(.footnote)
            .padding(.horizontal, 6)
            magnifier
            if !caption.isEmpty { Text(caption).font(.caption2).lineLimit(2) }
        }
        .padding(6)
    }
    #endif

    private var magnifier: some View {
        #if os(watchOS)
        canvas
            .focusable()
            .focused($crownFocused)
            .digitalCrownRotation($scale, from: 1.0, through: 3.0, by: 0.10,
                                  sensitivity: .medium, isContinuous: false, isHapticFeedbackEnabled: false)
            .defaultFocus($crownFocused, true)
            .onAppear { crownFocused = true }
            .onChange(of: scale) { _, value in
                if value <= 1 { drift = .zero }
                zoomRevision &+= 1
            }
        #else
        canvas.simultaneousGesture(
            MagnificationGesture()
                .updating($magnification) { value, state, _ in state = Double(value) }
                .onEnded { value in
                    scale = min(3, max(1, scale * Double(value)))
                    if scale <= 1 { drift = .zero }
                }
        )
        #endif
    }

    private var canvas: some View {
        GeometryReader { geometry in
            if let shown = picture ?? preview {
                let bounds = geometry.size
                let factor = min(bounds.width / CGFloat(shown.width), bounds.height / CGFloat(shown.height))
                let width = CGFloat(shown.width) * factor
                let height = CGFloat(shown.height) * factor
                #if os(watchOS)
                let zoom = CGFloat(scale)
                #else
                let zoom = CGFloat(min(3, max(1, scale * magnification)))
                #endif
                let x = max(0, (width * zoom - bounds.width) / 2)
                let y = max(0, (height * zoom - bounds.height) / 2)
                Image(decorative: shown, scale: 1)
                    .resizable()
                    .frame(width: width, height: height)
                    .scaleEffect(zoom)
                    .offset(x: clamp(drift.width + drag.width, limit: x),
                            y: clamp(drift.height + drag.height, limit: y))
                    .frame(width: bounds.width, height: bounds.height)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 5)
                        .updating($drag) { value, state, _ in state = value.translation }
                        .onEnded { value in
                            drift = CGSize(width: clamp(drift.width + value.translation.width, limit: x),
                                           height: clamp(drift.height + value.translation.height, limit: y))
                        }, including: zoom > 1 ? .all : .none)
                    .clipped()
                    .accessibilityLabel("聊天图片")
            } else {
                Text(failed ? "图片暂时加载不了" : "加载图片…")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func clamp(_ value: CGFloat, limit: CGFloat) -> CGFloat {
        min(limit, max(-limit, value))
    }
}
