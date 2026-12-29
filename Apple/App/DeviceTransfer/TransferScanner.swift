import AVFoundation
import CoreImage
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// Runs the camera and reports every QR code it sees
final class QuickTransferCamera: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "quicktransfer.camera")
    var onCode: (String) -> Void = { _ in }

    /// False when there is no camera or no permission
    func start() async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .video) else { return false }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: configure())
            }
        }
    }

    private func configure() -> Bool {
        guard let device = Self.device, let input = try? AVCaptureDeviceInput(device: device) else { return false }
        #if os(macOS)
        let output = AVCaptureVideoDataOutput()
        #else
        let output = AVCaptureMetadataOutput()
        #endif
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        session.addOutput(output)
        #if os(macOS)
        if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        #else
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = output.availableMetadataObjectTypes.contains(.qr) ? [.qr] : []
        #endif
        session.commitConfiguration()
        session.startRunning()
        return true
    }

    /// On the Mac its own camera or one plugged in, before an iPhone used as the camera: that iPhone is
    /// likely the one that shows the code.
    private static var device: AVCaptureDevice? {
        #if os(macOS)
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external], mediaType: .video, position: .unspecified).devices
        return found.first { !$0.isContinuityCamera } ?? AVCaptureDevice.default(for: .video)
        #else
        AVCaptureDevice.default(for: .video)
        #endif
    }

    func stop() {
        queue.async { [session] in session.stopRunning() }
    }

    /// Reads a QR code out of a picture
    static func code(inImage data: Data) -> String? {
        CIImage(data: data).flatMap { code(with: VNImageRequestHandler(ciImage: $0)) }
    }

    static func code(with picture: VNImageRequestHandler) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? picture.perform([request])
        return request.results?.compactMap(\.payloadStringValue).first
    }
}

#if os(macOS)
/// The system's scanner is made for the iPhone's camera: on the Mac each picture is read with Vision, which also
/// finds a small, tilted or pale code.
extension QuickTransferCamera: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let text = Self.code(with: VNImageRequestHandler(cmSampleBuffer: sampleBuffer)) else { return }
        DispatchQueue.main.async { self.onCode(text) }
    }
}
#else
extension QuickTransferCamera: AVCaptureMetadataOutputObjectsDelegate {
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        for case let code as AVMetadataMachineReadableCodeObject in metadataObjects {
            if let text = code.stringValue { onCode(text) }
        }
    }
}
#endif

#if os(macOS)
/// The live camera picture
struct QuickTransferCameraPreview: NSViewRepresentable {
    let session: AVCaptureSession

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        // As in a mirror: otherwise the code moves the wrong way while it is held up to the Mac.
        if let connection = layer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        view.layer = layer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
#else
/// The live camera picture
struct QuickTransferCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        if let layer = view.layer as? AVCaptureVideoPreviewLayer {
            layer.session = session
            layer.videoGravity = .resizeAspectFill
        }
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}
#endif

struct QuickTransferScannerView: View {
    var imageProblemText: LocalizedStringKey = "На этом изображении нет кода переноса."
    let onCode: (String) -> Bool

    @State private var camera = QuickTransferCamera()
    @State private var cameraReady: Bool?
    @State private var choosingImage = false
    @State private var imageProblem = false

    var body: some View {
        VStack(spacing: 16) {
            viewfinder
            Button {
                choosingImage = true
            } label: {
                Label("Выбрать изображение с кодом", systemImage: "photo")
            }
            .buttonStyle(.borderless)
            if imageProblem {
                Text(imageProblemText).font(.callout).foregroundStyle(.red)
            }
        }
        .fileImporter(isPresented: $choosingImage, allowedContentTypes: [.image]) { read($0) }
        .task { await startCamera() }
        .onDisappear { camera.stop() }
    }

    @ViewBuilder
    private var viewfinder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.black.opacity(0.85))
            if cameraReady == true {
                QuickTransferCameraPreview(session: camera.session)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                QuickTransferViewfinderFrame()
            } else if cameraReady == false {
                Label("Камера недоступна.", systemImage: "camera.metering.unknown")
                    .foregroundStyle(.white.opacity(0.8))
                    .padding()
            } else {
                ProgressView().tint(.white)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 360)
    }

    private func startCamera() async {
        camera.onCode = { text in
            if onCode(text) { camera.stop() }
        }
        cameraReady = await camera.start()
    }

    private func read(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let text = (try? Data(contentsOf: url)).flatMap(QuickTransferCamera.code(inImage:))
        imageProblem = !(text.map(onCode) ?? false)
        if !imageProblem { camera.stop() }
    }
}

/// Four corners that breathe while scanning
struct QuickTransferViewfinderFrame: View {
    @State private var breathing = false

    var body: some View {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
            .stroke(style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [36, 1000]))
            .foregroundStyle(.white)
            .padding(36)
            .scaleEffect(breathing ? 1.03 : 0.97)
            .animation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true), value: breathing)
            .onAppear { breathing = true }
            .accessibilityHidden(true)
    }
}
