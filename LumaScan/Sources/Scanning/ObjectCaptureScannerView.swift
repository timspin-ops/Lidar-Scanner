import Foundation
import RealityKit
import SwiftUI
import UIKit

struct ObjectCaptureOutput: Equatable {
    let scanID: UUID
    let imagesDirectory: URL
    let checkpointDirectory: URL
    let shotsTaken: Int
}

enum StudioObjectCaptureSupport {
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
                Button("Use Fast LiDAR Instead") {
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

    let scanID = UUID()
    let sessionRootDir: URL
    let imagesDirectory: URL
    let checkpointDirectory: URL

    private var observerTasks: [Task<Void, Never>] = []
    private var didDeliverOutput = false
    private let onCompletedCallback: (ObjectCaptureOutput) -> Void

    init(onCompleted: @escaping (ObjectCaptureOutput) -> Void) {
        self.onCompletedCallback = onCompleted
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("LumaObjectCapture_\(scanID.uuidString)", isDirectory: true)
        self.sessionRootDir = base
        self.imagesDirectory = base.appendingPathComponent("Images", isDirectory: true)
        self.checkpointDirectory = base.appendingPathComponent("Checkpoints", isDirectory: true)
    }

    func start() {
        guard session == nil else { return }
        try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: checkpointDirectory, withIntermediateDirectories: true)

        let newSession = ObjectCaptureSession()
        var config = ObjectCaptureSession.Configuration()
        config.checkpointDirectory = checkpointDirectory
        newSession.start(imagesDirectory: imagesDirectory, configuration: config)
        self.session = newSession
        observe(session: newSession)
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
        let output = ObjectCaptureOutput(
            scanID: scanID,
            imagesDirectory: imagesDirectory,
            checkpointDirectory: checkpointDirectory,
            shotsTaken: shotsTaken
        )
        // Release camera & ARKit resources cleanly before starting PhotogrammetrySession
        stopObservers()
        session = nil
        onCompletedCallback(output)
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
            return "Keep the centered object inside the box"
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
    @StateObject private var controller: ObjectCaptureController
    let onCancel: () -> Void
    let onSwitchToFastLiDAR: () -> Void

    init(
        onCaptured: @escaping (ObjectCaptureOutput) -> Void,
        onCancel: @escaping () -> Void,
        onSwitchToFastLiDAR: @escaping () -> Void
    ) {
        _controller = StateObject(wrappedValue: ObjectCaptureController(onCompleted: onCaptured))
        self.onCancel = onCancel
        self.onSwitchToFastLiDAR = onSwitchToFastLiDAR
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let session = controller.session {
                ObjectCaptureView(session: session)
                    .ignoresSafeArea()
            } else {
                ProgressView("Starting Studio Object Capture…")
                    .tint(.white)
                    .foregroundStyle(.white)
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
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            controller.start()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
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
                Text("STUDIO 3D OBJECT")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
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
                Text("Fast LiDAR")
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
                return "Initializing LiDAR & camera…"
            case .ready:
                return "Aim dot at your object, then tap Detect Object"
            case .detecting:
                return "Adjust 3D bounding box to frame ONLY your object"
            case .capturing:
                if controller.completedPass {
                    return "Pass complete — capture higher/lower angle or tap Finish"
                }
                return "Orbit slowly around your object · Auto-capturing clean angles"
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
            case .ready:
                Button {
                    controller.startDetecting()
                } label: {
                    Text("Detect Object")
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
                Button {
                    controller.cancelAndCleanup()
                    onSwitchToFastLiDAR()
                } label: {
                    Text("Switch to Fast LiDAR")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 22)
                        .frame(height: 44)
                        .background(Color.white)
                        .clipShape(Capsule())
                }

            default:
                EmptyView()
            }
        }
    }
}
#endif
