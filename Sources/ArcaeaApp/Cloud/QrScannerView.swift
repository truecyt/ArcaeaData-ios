import AVFoundation
import SwiftUI
import UIKit

struct QrScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Void
    let onUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> CloudQrScannerController {
        CloudQrScannerController(onScan: onScan, onUnavailable: onUnavailable)
    }

    func updateUIViewController(_ controller: CloudQrScannerController, context: Context) {}

    static func dismantleUIViewController(_ controller: CloudQrScannerController, coordinator: ()) {
        controller.stop()
    }
}

final class CloudQrScannerController: UIViewController {
    private let camera = CloudQrCapture()
    private let onScan: (String) -> Void
    private let onUnavailable: (String) -> Void
    private var preview: AVCaptureVideoPreviewLayer?
    private var visible = false
    private var delivered = false
    private var failureMessage: String?
    private var observers: [NSObjectProtocol] = []
    private let statusLabel = UILabel()
    private let fallbackButton = UIButton(type: .system)

    init(onScan: @escaping (String) -> Void, onUnavailable: @escaping (String) -> Void) {
        self.onScan = onScan
        self.onUnavailable = onUnavailable
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { return nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: camera.session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
        statusLabel.text = "请将网页配对二维码放入画面中。"
        statusLabel.textColor = .white
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.adjustsFontForContentSizeCategory = true
        fallbackButton.setTitle("返回手动输入 / 粘贴", for: .normal)
        fallbackButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        fallbackButton.titleLabel?.adjustsFontForContentSizeCategory = true
        fallbackButton.addTarget(self, action: #selector(returnToInput), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [statusLabel, fallbackButton])
        stack.axis = .vertical
        stack.spacing = 16
        stack.backgroundColor = UIColor.black.withAlphaComponent(0.75)
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16),
            fallbackButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: camera.session, queue: .main) { [weak self] _ in
                DispatchQueue.main.async {
                    self?.showFailure("相机暂时不可用，请返回手动输入或粘贴配对信息。")
                }
            })
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visible = true
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self, self.visible else { return }
                    if granted {
                        self.start()
                    } else {
                        self.showFailure("相机权限未开启，请返回手动输入或粘贴配对信息。")
                    }
                }
            }
        case .denied, .restricted:
            showFailure("无法使用相机权限，请返回手动输入或粘贴配对信息。")
        @unknown default:
            showFailure("相机不可用，请返回手动输入或粘贴配对信息。")
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stop()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
        guard let connection = preview?.connection, connection.isVideoOrientationSupported,
              let orientation = view.window?.windowScene?.interfaceOrientation else { return }
        switch orientation {
        case .portrait: connection.videoOrientation = .portrait
        case .portraitUpsideDown: connection.videoOrientation = .portraitUpsideDown
        case .landscapeLeft: connection.videoOrientation = .landscapeLeft
        case .landscapeRight: connection.videoOrientation = .landscapeRight
        default: break
        }
    }

    func stop() {
        visible = false
        camera.stop()
    }

    private func start() {
        camera.start { [weak self] value in
            guard let self, self.visible, !self.delivered else { return }
            self.delivered = true
            self.stop()
            self.onScan(value)
        } onFailure: { [weak self] in
            self?.showFailure("此设备无法扫描二维码，请返回手动输入或粘贴配对信息。")
        }
    }

    private func showFailure(_ message: String) {
        guard visible else { return }
        failureMessage = message
        statusLabel.text = message
        camera.stop()
        UIAccessibility.post(notification: .announcement, argument: message)
    }

    @objc private func returnToInput() {
        stop()
        onUnavailable(failureMessage ?? "可手动输入配对码或粘贴网页配对 JSON。")
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
    }
}

private final class CloudQrCapture: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.chartarchive.arcaea.qr-camera")
    private var configured = false
    private var delivered = false
    private var onScan: ((String) -> Void)?

    func start(onScan: @escaping (String) -> Void, onFailure: @escaping () -> Void) {
        queue.async {
            self.onScan = onScan
            self.delivered = false
            do {
                if !self.configured { try self.configure() }
                self.session.startRunning()
            } catch {
                DispatchQueue.main.async(execute: onFailure)
            }
        }
    }

    func stop() {
        queue.async {
            self.onScan = nil
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !delivered, let onScan,
              let value = metadataObjects.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
        delivered = true
        DispatchQueue.main.async { onScan(value) }
    }

    private func configure() throws {
        guard let camera = AVCaptureDevice.default(for: .video) else { throw ScannerFailure.unavailable }
        let input = try AVCaptureDeviceInput(device: camera)
        let output = AVCaptureMetadataOutput()
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { throw ScannerFailure.unavailable }
        session.addInput(input)
        guard session.canAddOutput(output) else { throw ScannerFailure.unavailable }
        session.addOutput(output)
        guard output.availableMetadataObjectTypes.contains(.qr) else { throw ScannerFailure.unavailable }
        output.setMetadataObjectsDelegate(self, queue: queue)
        output.metadataObjectTypes = [.qr]
        configured = true
    }

    deinit {
        let captureSession = session
        queue.async { if captureSession.isRunning { captureSession.stopRunning() } }
    }

    private enum ScannerFailure: Error { case unavailable }
}
