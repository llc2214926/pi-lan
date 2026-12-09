import SwiftUI
import AVFoundation
import UIKit

struct PairForm: View {
    @ObservedObject var store: SessionStore
    @Binding var link: String
    let scan: () -> Void
    let connected: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @ViewState private var alias = ""
    @ViewState private var problem = ""
    @ViewState private var connecting = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("[+] 配对新会话").fontWeight(.bold); Spacer()
                    Chip("关闭", store.theme.muted) { dismiss() }
                }
                ClipboardLinkButton(title: "一键填入", theme: store.theme) { candidate in
                    link = candidate; problem = ""
                }
                SecureField("粘贴 pilan:// 配对链接", text: $link).accessibilityIdentifier("pairLink")
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(10).panel(store.theme.bg, store.theme.borderStrong)
                TextField("可选别名（默认为电脑会话名）", text: $alias)
                    .padding(10).panel(store.theme.bg, store.theme.border)
                HStack {
                    Button(connecting ? "正在校验…" : "连接会话") { connecting = true }
                        .buttonStyle(.borderedProminent).disabled(connecting || link.isEmpty).accessibilityIdentifier("connect")
                    Spacer(); Chip("⌖ 改用扫码", store.theme.accent, action: scan)
                }
                if !problem.isEmpty { Text(problem).foregroundStyle(store.theme.red) }
            }.padding(16)
        }.font(.system(.callout, design: .monospaced)).foregroundStyle(store.theme.text)
            .presentationBackground(store.theme.surface).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
            .task(id: connecting) {
                guard connecting else { return }
                defer { connecting = false }
                do { try await store.pairAndConnect(link, alias: alias); link = ""; connected() }
                catch {
                    if !Task.isCancelled {
                        problem = "\(error.localizedDescription) 请确认电脑仍在共享，并已允许本地网络访问。"
                        if phase == .active { UIAccessibility.post(notification: .announcement, argument: problem) }
                    }
                }
            }
    }
}

// Pattern/type detection is private on iOS; read the actual contents only after the user taps.
private struct ClipboardLinkButton: View {
    let title: String
    let theme: TUITheme
    let accept: (String) -> Void
    @Environment(\.scenePhase) private var phase
    @ViewState private var hint = ""
    @ViewState private var invalid = false
    private let invalidMessage = "剪贴板中没有完整的 Pi LAN 配对链接。"
    var body: some View {
        VStack(alignment: .leading) {
            if !hint.isEmpty {
                HStack {
                    Text(hint).font(.caption.monospaced()); Spacer()
                    Chip(title, theme.green) {
                        let board = UIPasteboard.general
                        let value = board.string ?? board.url?.absoluteString ?? ""
                        invalid = (try? Pairing(value)) == nil
                        if invalid {
                            if phase == .active { UIAccessibility.post(notification: .announcement, argument: invalidMessage) }
                        } else { accept(value) }
                    }
                }.padding(8).panel(theme.greenBg, theme.green.opacity(0.5))
            }
            if invalid { Text(invalidMessage).font(.caption).foregroundStyle(theme.red) }
        }.task(id: phase) {
            guard phase == .active else { return }
            await refreshHint()
        }.onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in
            guard phase == .active else { return }
            Task { await refreshHint() }
        }
    }

    private func refreshHint() async {
        guard phase == .active else { return }
        let board = UIPasteboard.general
        let patterns = try? await board.detectedPatterns(for: [\.probableWebURL])
        guard phase == .active else { return }
        if board.hasURLs || patterns?.isEmpty == false { hint = "剪贴板发现链接" }
        else { hint = board.hasStrings ? "可从剪贴板添加配对链接" : "" }
    }
}

struct QRScannerView: View {
    @ObservedObject var store: SessionStore
    let paused: Bool
    let paste: () -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var authorized = false
    @ViewState private var message = "正在启动相机…"
    @ViewState private var candidate: String?
    @ViewState private var problem = ""
    private let theme = TUITheme(dark: true)

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Chip("← 返回管理", theme.muted) { store.screen = .sessionList }; Spacer()
                Text("扫描终端二维码").bold(); Spacer(); Chip("粘贴链接", theme.accent, action: paste)
            }
            ClipboardLinkButton(title: "一键连接", theme: theme) { candidate = $0 }
            Spacer(minLength: 0)
            ZStack {
                RoundedRectangle(cornerRadius: 16).fill(theme.bgDeep)
                if authorized && phase == .active && !paused && candidate == nil && problem.isEmpty {
                    CameraPreview(onCode: { candidate = $0 }, onError: { problem = $0 })
                    if !reduceMotion {
                        TimelineView(.animation(minimumInterval: 1 / 24)) { tick in
                            Rectangle().fill(theme.green.opacity(0.7)).frame(height: 2).padding(.horizontal, 14)
                                .offset(y: 92 * sin(tick.date.timeIntervalSinceReferenceDate * 2.8))
                        }.accessibilityHidden(true)
                    }
                } else if candidate != nil {
                    ProgressView("正在校验指纹和会话…")
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "qrcode.viewfinder").font(.largeTitle).foregroundStyle(theme.accent)
                        Text(problem.isEmpty ? message : problem).multilineTextAlignment(.center)
                        if !problem.isEmpty { Chip("重新扫码", theme.accent) { problem = "" } }
                    }.padding(12)
                }
            }.frame(maxWidth: 238, maxHeight: 238).aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 16))
                .overlay {
                    RoundedRectangle(cornerRadius: 16).strokeBorder(theme.accent.opacity(0.4))
                    RoundedRectangle(cornerRadius: 16).strokeBorder(theme.accent, lineWidth: 3).mask {
                        VStack {
                            ForEach(0..<2) { row in
                                if row == 1 { Spacer() }
                                HStack { Rectangle().frame(width: 24, height: 24); Spacer(); Rectangle().frame(width: 24, height: 24) }
                            }
                        }
                    }.allowsHitTesting(false)
                }
            Text("将镜头对准电脑 Pi 终端中的 /lan 二维码\n校验成功后，电脑浮层会自动收起。")
                .multilineTextAlignment(.center).foregroundStyle(theme.muted)
            Spacer(minLength: 0)
            Chip("或改用粘贴链接 / 通用剪贴板", theme.accent, action: paste)
        }.font(.system(size: 12, design: .monospaced)).foregroundStyle(theme.text).padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(hex: 0x08090d))
            .task(id: phase) {
                guard phase == .active else { return }
                guard AVCaptureDevice.default(for: .video) != nil else { message = "此设备没有可用摄像头，请改用粘贴链接。"; return }
                if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined { _ = await AVCaptureDevice.requestAccess(for: .video) }
                authorized = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
                if !authorized { message = "相机权限未开启，可在设置中开启或改用粘贴链接。" }
            }
            .task(id: candidate) {
                guard let candidate else { return }
                defer { self.candidate = nil }
                do {
                    try await store.pairAndConnect(candidate)
                    UINotificationFeedbackGenerator().notificationOccurred(.success); store.screen = .chat
                } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let onCode: (String) -> Void
    let onError: (String) -> Void
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeCoordinator() -> Capture { Capture(onCode: onCode, onError: onError) }
    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        if let layer = view.layer as? AVCaptureVideoPreviewLayer {
            layer.videoGravity = .resizeAspectFill; layer.session = context.coordinator.session
        }
        context.coordinator.start()
        return view
    }
    func updateUIView(_ view: Preview, context: Context) {}
    static func dismantleUIView(_ view: Preview, coordinator: Capture) { coordinator.stop() }

    final class Capture: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "dev.pilan.camera")
        private let onCode: (String) -> Void, onError: (String) -> Void
        private var accepting = true // Accessed only by the main-queue delegate and view teardown.
        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode; self.onError = onError
        }
        func start() {
            queue.async { [self] in
                do {
                    guard let device = AVCaptureDevice.default(for: .video) else { throw LANFailure("没有可用摄像头。") }
                    let input = try AVCaptureDeviceInput(device: device), output = AVCaptureMetadataOutput()
                    guard session.canAddInput(input) else { throw LANFailure("无法打开相机。") }
                    session.addInput(input)
                    guard session.canAddOutput(output) else { throw LANFailure("相机输出不可用。") }
                    session.addOutput(output)
                    guard output.availableMetadataObjectTypes.contains(.qr) else { throw LANFailure("此相机不支持二维码识别。") }
                    output.metadataObjectTypes = [.qr]; output.setMetadataObjectsDelegate(self, queue: .main)
                    session.startRunning()
                } catch { DispatchQueue.main.async { if self.accepting { self.onError(error.localizedDescription) } } }
            }
        }
        func stop() {
            accepting = false
            queue.async { [session] in if session.isRunning { session.stopRunning() } }
        }
        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard accepting, let value = objects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue })
                .first(where: { $0.hasPrefix("pilan://") }) else { return }
            accepting = false; onCode(value)
        }
    }
}
