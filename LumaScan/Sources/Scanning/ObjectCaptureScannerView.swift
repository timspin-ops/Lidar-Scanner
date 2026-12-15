import AVFoundation
import Foundation
import RealityKit
import SwiftUI
import UIKit

enum ObjectScanSizePreset: String, CaseIterable, Identifiable, Sendable {
    case smallTabletop = "Small (Mug / Vase)"
    case mediumObject = "Medium (Chair / Lamp)"
    case largeObject = "Large (Sofa / Statue)"

    var id: String { rawValue }
}

struct ObjectCaptureOutput: Equatable {
    let scanID: UUID
    let objectName: String
    let sizePreset: ObjectScanSizePreset
    let imagesDirectory: URL
    let checkpointDirectory: URL
    let shotsTaken: Int
}

enum StudioObjectCaptureSupport {
    @MainActor
    static var isSupported: Bool {
        #if !targetEnvironment(simulator)
        if #available(iOS 17.0, *) {
            return ObjectCaptureSession.isSupported && PhotogrammetrySession.isSupported
        }
        return false
        #else
        return false
        #endif
    }
}

struct ObjectCaptureScannerView: View {
    let onCaptured: (ObjectCaptureOutput) -> Void
    let onCancel: () -> Void
    let onSwitchToFastLiDAR: () -> Void

    var body: some View {
        #if !targetEnvironment(simulator)
        DeviceObjectCaptureScannerView(
            onCaptured: onCaptured,
            onCancel: onCancel,
            onSwitchToFastLiDAR: onSwitchToFastLiDAR
        )
        #else
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "viewfinder.trianglebadge.exclamationmark")
                    .font(.system(size: 40))
                    .foregroundStyle(.white.opacity(0.7))
                Text("Studio 3D Object Capture requires a physical iPhone or iPad Pro with LiDAR.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
                Button("Draw Around Object (Fast LiDAR)") {
                    onSwitchToFastLiDAR()
                }
                .buttonStyle(.borderedProminent)
                Button("Cancel") {
                    onCancel()
                }
                .foregroundStyle(.white.opacity(0.7))
            }
        }
        #endif
    }
}

#if !targetEnvironment(simulator)
private enum StudioCapturePhase: Equatable {
    case initializing
    case ready
    case detecting
    case capturing
    case finishing
    case completed
    case failed(String)
}

@MainActor
private final class ObjectCaptureController: ObservableObject {
    @Published var session: ObjectCaptureSession?
    @Published var phase: StudioCapturePhase = .initializing
    @Published var shotsTaken: Int = 0
    @Published var completedPass: Bool = false
    @Published var feedbackText: String?
    @Published var initTimedOut: Bool = false
    @Published var cameraDenied: Bool = false

    let scanID = UUID()
    let sessionRootDir: URL
    let imagesDirectory: URL
    let checkpointDirectory: URL

    private var objectName: String = ""
    private var sizePreset: ObjectScanSizePreset = .smallTabletop
    private var observerTasks: [Task<Void, Never>] = []
    private var watchdogTask: Task<Void, Never>?
    private var didDeliverOutput = false
    private var onCompletedCallback: ((ObjectCaptureOutput) -> Void)?

    init() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaObjectCapture_\(scanID.uuidString)", isDirectory: true)
        self.sessionRootDir = base
        self.imagesDirectory = base.appendingPathComponent("Images", isDirectory: true)
        self.checkpointDirectory = base.appendingPathComponent("Checkpoints", isDirectory: true)
    }

    func start(
        objectName: String,
        sizePreset: ObjectScanSizePreset,
        onCompleted: @escaping (ObjectCaptureOutput) -> Void
    ) {
        self.objectName = objectName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sizePreset = sizePreset
        self.onCompletedCallback = onCompleted
        guard session == nil else { return }

        initTimedOut = false
        cameraDenied = false
        phase = .initializing

        Task { @MainActor [weak self] in
            guard let self else { return }
            let auth = AVCaptureDevice.authorizationStatus(for: .video)
            if auth == .notDetermined {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if !granted {
                    self.cameraDenied = true
                    self.phase = .failed("Camera permission is required for 3D scanning.")
                    return
                }
            } else if auth == .denied || auth == .restricted {
                self.cameraDenied = true
                self.phase = .failed("Camera permission is denied in Settings.")
                return
            }

            guard ObjectCaptureSession.isSupported else {
                self.phase = .failed("3D Object Capture requires LiDAR on this device.")
                return
            }

            try? FileManager.default.createDirectory(at: self.imagesDirectory, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: self.checkpointDirectory, withIntermediateDirectories: true)

            let newSession = ObjectCaptureSession()
            self.session = newSession
            self.observe(session: newSession)

            var config = ObjectCaptureSession.Configuration()
            config.checkpointDirectory = self.checkpointDirectory
            newSession.start(imagesDirectory: self.imagesDirectory, configuration: config)
            self.handleStateChange(newSession.state)
            self.startInitWatchdog(for: newSession)
        }
    }

    func retryStart() {
        cancelAndCleanup()
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)
        if let cb = onCompletedCallback {
            start(objectName: objectName, sizePreset: sizePreset, onCompleted: cb)
        }
    }

    private func startInitWatchdog(for session: ObjectCaptureSession) {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self, weak session] in
            for tick in 0..<18 {
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard let self, let session, !Task.isCancelled else { return }
                self.handleStateChange(session.state)
                if self.phase != .initializing {
                    self.initTimedOut = false
                    return
                }
                if tick >= 14 {
                    self.initTimedOut = true
                }
            }
        }
    }

    func startDetecting() {
        _ = session?.startDetecting()
    }

    func resetDetection() {
        _ = session?.resetDetection()
    }

    func startCapturing() {
        session?.startCapturing()
    }

    func beginNewScanPass() {
        session?.beginNewScanPass()
    }

    func beginNewScanPassAfterFlip() {
        session?.beginNewScanPassAfterFlip()
    }

    func finish() {
        session?.finish()
    }

    func cancelAndCleanup() {
        watchdogTask?.cancel()
        watchdogTask = nil
        stopObservers()
        session?.cancel()
        session = nil
        try? FileManager.default.removeItem(at: sessionRootDir)
    }

    private func stopObservers() {
        for t in observerTasks { t.cancel() }
        observerTasks.removeAll()
    }

    private func observe(session: ObjectCaptureSession) {
        stopObservers()

        observerTasks.append(Task { @MainActor [weak self] in
            for await newState in session.stateUpdates {
                guard let self, !Task.isCancelled else { break }
                self.handleStateChange(newState)
            }
        })

        observerTasks.append(Task { @MainActor [weak self] in
            for await count in session.numberOfShotsTakenUpdates {
                guard let self, !Task.isCancelled else { break }
                self.shotsTaken = count
            }
        })

        observerTasks.append(Task { @MainActor [weak self] in
            for await passDone in session.userCompletedScanPassUpdates {
                guard let self, !Task.isCancelled else { break }
                self.completedPass = passDone
            }
        })

        observerTasks.append(Task { @MainActor [weak self] in
            for await feedback in session.feedbackUpdates {
                guard let self, !Task.isCancelled else { break }
                self.feedbackText = Self.message(for: feedback)
            }
        })
    }

    private func handleStateChange(_ state: ObjectCaptureSession.CaptureState) {
        switch state {
        case .initializing:
            phase = .initializing
        case .ready:
            initTimedOut = false
            phase = .ready
        case .detecting:
            phase = .detecting
        case .capturing:
            phase = .capturing
        case .finishing:
            phase = .finishing
        case .completed:
            phase = .completed
            deliverOutputOnce()
        case .failed(let error):
            phase = .failed(error.localizedDescription)
        @unknown default:
            break
        }
    }

    private func deliverOutputOnce() {
        guard !didDeliverOutput else { return }
        didDeliverOutput = true
        watchdogTask?.cancel()
        let output = ObjectCaptureOutput(
            scanID: scanID,
            objectName: objectName,
            sizePreset: sizePreset,
            imagesDirectory: imagesDirectory,
            checkpointDirectory: checkpointDirectory,
            shotsTaken: shotsTaken
        )
        stopObservers()
        session = nil
        onCompletedCallback?(output)
    }

    private static func message(for feedback: Set<ObjectCaptureSession.Feedback>) -> String? {
        if feedback.contains(.environmentTooDark) {
            return "Too dark — turn on more light"
        }
        if feedback.contains(.movingTooFast) {
            return "Move slower around the object"
        }
        if feedback.contains(.objectTooClose) {
            return "Step back slightly so the whole object fits"
        }
        if feedback.contains(.objectTooFar) {
            return "Move closer for sharper surface detail"
        }
        if feedback.contains(.outOfFieldOfView) {
            return "Keep your object inside the bounding box"
        }
        if feedback.contains(.overCapturing) {
            return "Plenty of angles captured — tap Finish"
        }
        if feedback.contains(.environmentLowLight) {
            return "Low light — brighter lighting improves texture"
        }
        return nil
    }
}

private struct DeviceObjectCaptureScannerView: View {
    @StateObject private var controller = ObjectCaptureController()
    let onCaptured: (ObjectCaptureOutput) -> Void
    let onCancel: () -> Void
    let onSwitchToFastLiDAR: () -> Void

    @State private var hasConfirmedIntent = false
    @State private var objectName = ""
    @State private var sizePreset: ObjectScanSizePreset = .smallTabletop

    var body: some View {
        ZStack {
            if !hasConfirmedIntent {
                preScanSetupView
            } else {
                Color.black.ignoresSafeArea()

                if let session = controller.session {
                    ObjectCaptureView(session: session)
                        .ignoresSafeArea()
                }

                VStack(spacing: 12) {
                    topBar
                    guidancePill
                    Spacer()
                    bottomControls
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 20)
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var displayObjectLabel: String {
        let trimmed = objectName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "object" : trimmed
    }

    // MARK: - Pre-Scan Setup ("What are you scanning?")

    private var preScanSetupView: some View {
        ZStack {
            GalleryTheme.canvas.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Button {
                        onCancel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(GalleryTheme.body(14, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                            .frame(width: 36, height: 36)
                            .background(GalleryTheme.surface)
                            .clipShape(Circle())
                            .overlay(Circle().stroke(GalleryTheme.hairline, lineWidth: 1))
                    }
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("What are you scanning?")
                        .font(GalleryTheme.title(26, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                    Text("Naming your object & size helps isolate it cleanly from the table underneath.")
                        .font(GalleryTheme.body(13, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("OBJECT NAME (OPTIONAL)")
                        .font(GalleryTheme.body(11, weight: .semibold))
                        .foregroundStyle(GalleryTheme.inkSecondary)

                    TextField("e.g. Coffee Mug, Ceramic Vase, Chair", text: $objectName)
                        .font(GalleryTheme.body(15, weight: .medium))
                        .padding(12)
                        .background(GalleryTheme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.hairline, lineWidth: 1))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("OBJECT SIZE")
                        .font(GalleryTheme.body(11, weight: .semibold))
                        .foregroundStyle(GalleryTheme.inkSecondary)

                    ForEach(ObjectScanSizePreset.allCases) { preset in
                        let selected = (sizePreset == preset)
                        Button {
                            sizePreset = preset
                        } label: {
                            HStack {
                                Text(preset.rawValue)
                                    .font(GalleryTheme.body(14, weight: .semibold))
                                Spacer()
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            }
                            .foregroundStyle(selected ? .white : GalleryTheme.ink)
                            .padding(.horizontal, 14)
                            .frame(height: 44)
                            .background(selected ? GalleryTheme.ink : GalleryTheme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? GalleryTheme.ink : GalleryTheme.hairline, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Tip for mugs & small tabletop objects:")
                        .font(GalleryTheme.body(12, weight: .semibold))
                        .foregroundStyle(GalleryTheme.accent)
                    Text("Use Camera + LiDAR Studio 3D and drag the 3D box tightly around ONLY your object so the table stays outside. Plain glossy white mugs need bright diffuse light and nearby surface texture.")
                        .font(GalleryTheme.body(12, weight: .regular))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }
                .padding(12)
                .background(GalleryTheme.accentSoft)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                Spacer()

                VStack(spacing: 10) {
                    Button {
                        hasConfirmedIntent = true
                        controller.start(objectName: objectName, sizePreset: sizePreset, onCompleted: onCaptured)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "camera.metering.center.weighted")
                            Text("Start Studio 3D (Camera + LiDAR)")
                        }
                        .font(GalleryTheme.body(15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(GalleryTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                    }

                    Button {
                        onSwitchToFastLiDAR()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "rectangle.dashed")
                            Text("Draw Around Object (Fast LiDAR Mode)")
                        }
                        .font(GalleryTheme.body(14, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(GalleryTheme.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                        .overlay(RoundedRectangle(cornerRadius: 13).stroke(GalleryTheme.hairline, lineWidth: 1))
                    }
                }
            }
            .padding(18)
        }
        .preferredColorScheme(.light)
    }

    private var topBar: some View {
        HStack {
            Button {
                controller.cancelAndCleanup()
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(Color(red: 0.96, green: 0.72, blue: 0.18))
                    .frame(width: 7, height: 7)
                Text(displayObjectLabel.uppercased())
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Color.black.opacity(0.74))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))

            Spacer()

            Button {
                controller.cancelAndCleanup()
                onSwitchToFastLiDAR()
            } label: {
                Text("Draw Box Mode")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.74))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }
        }
    }

    private var guidancePill: some View {
        let message: String = {
            if let fb = controller.feedbackText { return fb }
            switch controller.phase {
            case .initializing:
                return controller.initTimedOut
                    ? "Camera & LiDAR taking longer than usual…"
                    : "Starting Camera & LiDAR for \(displayObjectLabel)…"
            case .ready:
                return "Aim reticle straight at ONLY your \(displayObjectLabel), then tap Detect"
            case .detecting:
                return sizePreset == .smallTabletop
                    ? "Pinch/drag handles tightly around ONLY your \(displayObjectLabel) — keep table outside"
                    : "Adjust 3D bounding box to frame ONLY your \(displayObjectLabel)"
            case .capturing:
                if controller.completedPass {
                    return "Pass complete — capture top angle or tap Finish"
                }
                return "Orbit slowly around your \(displayObjectLabel)"
            case .finishing:
                return "Finalizing capture frames…"
            case .completed:
                return "Starting 3D reconstruction…"
            case .failed(let msg):
                return "Capture failed: \(msg)"
            }
        }()

        return Text(message)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.78))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
    }

    @ViewBuilder
    private var bottomControls: some View {
        VStack(spacing: 10) {
            if controller.phase == .capturing {
                HStack(spacing: 10) {
                    Text("\(controller.shotsTaken) SHOTS")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.75))
                        .clipShape(Capsule())

                    if controller.completedPass {
                        Text("PASS READY")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.green)
                            .clipShape(Capsule())
                    }
                }
            }

            switch controller.phase {
            case .initializing:
                if controller.initTimedOut {
                    HStack(spacing: 10) {
                        Button {
                            controller.retryStart()
                        } label: {
                            Text("Retry Studio 3D")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .frame(height: 44)
                                .background(Color.black.opacity(0.8))
                                .clipShape(Capsule())
                                .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 0.8))
                        }

                        Button {
                            controller.cancelAndCleanup()
                            onSwitchToFastLiDAR()
                        } label: {
                            Text("Use Draw-Around LiDAR")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 18)
                                .frame(height: 44)
                                .background(Color.white)
                                .clipShape(Capsule())
                        }
                    }
                } else {
                    ProgressView()
                        .tint(.white)
                }

            case .ready:
                Button {
                    controller.startDetecting()
                } label: {
                    Text("Detect \(displayObjectLabel)")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: 260)
                        .frame(height: 48)
                        .background(Color.white)
                        .clipShape(Capsule())
                }

            case .detecting:
                HStack(spacing: 12) {
                    Button {
                        controller.resetDetection()
                    } label: {
                        Text("Reset Box")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .frame(height: 46)
                            .background(Color.black.opacity(0.78))
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                    }

                    Button {
                        controller.startCapturing()
                    } label: {
                        Text("Start Capture")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 26)
                            .frame(height: 46)
                            .background(Color.white)
                            .clipShape(Capsule())
                    }
                }

            case .capturing:
                VStack(spacing: 10) {
                    if controller.completedPass {
                        HStack(spacing: 10) {
                            Button {
                                controller.beginNewScanPass()
                            } label: {
                                Label("Add Pass", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 38)
                                    .background(Color.black.opacity(0.76))
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.6))
                            }

                            Button {
                                controller.beginNewScanPassAfterFlip()
                            } label: {
                                Label("Flip Object", systemImage: "rotate.3d")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 38)
                                    .background(Color.black.opacity(0.76))
                                    .clipShape(Capsule())
                                    .overlay(Capsule().stroke(Color.white.opacity(0.22), lineWidth: 0.6))
                            }
                        }
                    }

                    let canFinish = controller.shotsTaken >= 12 || controller.completedPass
                    Button {
                        controller.finish()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Finish & Build 3D")
                        }
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: 260)
                        .frame(height: 48)
                        .background(canFinish ? Color.white : Color.white.opacity(0.32))
                        .clipShape(Capsule())
                    }
                    .disabled(!canFinish)
                }

            case .failed:
                HStack(spacing: 10) {
                    if controller.cameraDenied, let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("Open Settings") {
                            UIApplication.shared.open(url)
                        }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 44)
                        .background(Color.black.opacity(0.8))
                        .clipShape(Capsule())
                    }

                    Button {
                        controller.cancelAndCleanup()
                        onSwitchToFastLiDAR()
                    } label: {
                        Text("Switch to Draw-Around LiDAR")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .background(Color.white)
                            .clipShape(Capsule())
                    }
                }

            default:
                EmptyView()
            }
        }
    }
}
#endif
