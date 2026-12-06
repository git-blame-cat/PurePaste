import AVFoundation
import AppKit

enum CameraQRScannerError: LocalizedError {
    case permissionDenied
    case cameraUnavailable
    case configurationFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .permissionDenied: return "未获得摄像头权限，请在系统设置中允许 PurePaste 使用摄像头"
        case .cameraUnavailable: return "未找到可用摄像头"
        case .configurationFailed: return "摄像头二维码扫描器初始化失败"
        case .cancelled: return "已取消摄像头扫码"
        }
    }
}

/// 使用系统 AVFoundation 元数据识别器扫描二维码，不上传或保存相机画面。
@MainActor
final class CameraQRScanner: NSObject, AVCaptureMetadataOutputObjectsDelegate, NSWindowDelegate {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.purepaste.camera-qr", qos: .userInitiated)
    private var panel: NSPanel?
    private var completion: ((Result<String, Error>) -> Void)?
    private var completed = false

    func start(completion: @escaping (Result<String, Error>) -> Void) {
        self.completion = completion
        Task { @MainActor in
            let authorized: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                authorized = true
            case .notDetermined:
                authorized = await AVCaptureDevice.requestAccess(for: .video)
            default:
                authorized = false
            }
            guard authorized else {
                finish(.failure(CameraQRScannerError.permissionDenied))
                return
            }
            configureAndShow()
        }
    }

    private func configureAndShow() {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) else {
            finish(.failure(CameraQRScannerError.cameraUnavailable))
            return
        }
        do {
            let input = try AVCaptureDeviceInput(device: camera)
            let output = AVCaptureMetadataOutput()
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input), session.canAddOutput(output) else {
                finish(.failure(CameraQRScannerError.configurationFailed))
                return
            }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            guard output.availableMetadataObjectTypes.contains(.qr) else {
                finish(.failure(CameraQRScannerError.configurationFailed))
                return
            }
            output.metadataObjectTypes = [.qr]

            let view = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 420))
            view.wantsLayer = true
            let preview = AVCaptureVideoPreviewLayer(session: session)
            preview.videoGravity = .resizeAspectFill
            preview.frame = view.bounds
            preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            view.layer?.addSublayer(preview)

            let panel = NSPanel(
                contentRect: view.bounds,
                styleMask: [.titled, .closable, .utilityWindow],
                backing: .buffered,
                defer: false
            )
            panel.title = "扫描 PurePaste 配对二维码"
            panel.contentView = view
            panel.delegate = self
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            self.panel = panel
            let captureSession = session
            sessionQueue.async { captureSession.startRunning() }
        } catch {
            finish(.failure(error))
        }
    }

    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let value = metadataObjects
            .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr })?
            .stringValue,
              !value.isEmpty else { return }
        Task { @MainActor in
            finish(.success(value))
        }
    }

    func windowWillClose(_ notification: Notification) {
        if !completed {
            finish(.failure(CameraQRScannerError.cancelled), closePanel: false)
        }
    }

    private func finish(_ result: Result<String, Error>, closePanel: Bool = true) {
        guard !completed else { return }
        completed = true
        let captureSession = session
        sessionQueue.async {
            if captureSession.isRunning { captureSession.stopRunning() }
        }
        let callback = completion
        completion = nil
        if closePanel {
            panel?.delegate = nil
            panel?.close()
        }
        panel = nil
        callback?(result)
    }
}
