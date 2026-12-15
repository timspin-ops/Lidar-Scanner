import Foundation
import RealityKit
import SwiftUI
import UIKit

struct ObjectCaptureProcessingView: View {
    @EnvironmentObject private var store: ScanStore

    let output: ObjectCaptureOutput
    let onComplete: (ScanMetadata) -> Void
    let onCancel: () -> Void

    @State private var progress: Float = 0
    @State private var stageLabel = "Matching surface features & isolating object mask"
    @State private var errorMessage: String?
    @State private var hasStarted = false
    #if !targetEnvironment(simulator)
    @State private var activeSession: PhotogrammetrySession?
    #endif

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.12), lineWidth: 4)
                        .frame(width: 96, height: 96)
                    Circle()
                        .trim(from: 0, to: CGFloat(max(0.04, progress)))
                        .stroke(Color(red: 0.96, green: 0.72, blue: 0.18), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 96, height: 96)
                        .rotationEffect(.degrees(-90))
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.system(size: 18, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 6) {
                    Text("STUDIO 3D RECONSTRUCTION")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .tracking(1.4)
                        .foregroundStyle(.white)
                    Text("\(output.shotsTaken) captured angles · On-device Photogrammetry")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }

                Text(stageLabel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)

                if let errorMessage {
                    VStack(spacing: 12) {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button("Close") {
                            cleanupTempFiles()
                            onCancel()
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button("Cancel Reconstruction", role: .destructive) {
                        #if !targetEnvironment(simulator)
                        activeSession?.cancel()
                        #endif
                        cleanupTempFiles()
                        onCancel()
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
                    .padding(.top, 12)
                }

                Spacer()
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .task {
            guard !hasStarted else { return }
            hasStarted = true
            await runPhotogrammetry()
        }
    }

    private func cleanupTempFiles() {
        let rootDir = output.imagesDirectory.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: rootDir)
    }

    private func runPhotogrammetry() async {
        #if !targetEnvironment(simulator)
        guard PhotogrammetrySession.isSupported else {
            errorMessage = "Studio 3D reconstruction is not supported on this device."
            return
        }

        let outUSDZ = output.imagesDirectory.deletingLastPathComponent().appendingPathComponent("reconstructed.usdz")
        if FileManager.default.fileExists(atPath: outUSDZ.path) {
            try? FileManager.default.removeItem(at: outUSDZ)
        }

        do {
            var config = PhotogrammetrySession.Configuration()
            config.checkpointDirectory = output.checkpointDirectory
            config.isObjectMaskingEnabled = true

            let session = try PhotogrammetrySession(input: output.imagesDirectory, configuration: config)
            activeSession = session

            let detailLevel: PhotogrammetrySession.Request.Detail = (output.sizePreset == .largeObject) ? .reduced : .medium
            let request = PhotogrammetrySession.Request.modelFile(url: outUSDZ, detail: detailLevel)
            try session.process(requests: [request])

            var finalURL: URL?
            for try await event in session.outputs {
                guard !Task.isCancelled else { return }
                switch event {
                case .requestProgress(_, let fraction):
                    progress = Float(max(0, min(1, fraction)))
                    if fraction < 0.35 {
                        stageLabel = "Aligning camera poses & masking background…"
                    } else if fraction < 0.75 {
                        stageLabel = "Building dense 3D surface mesh…"
                    } else {
                        stageLabel = "Baking sharp 3D photo texture into USDZ…"
                    }
                case .requestComplete(_, let result):
                    if case .modelFile(let url) = result {
                        finalURL = url
                    }
                case .requestError(_, let err):
                    errorMessage = "Reconstruction failed: \(err.localizedDescription)"
                    return
                case .processingComplete:
                    break
                case .processingCancelled:
                    return
                default:
                    break
                }
            }

            let targetUSDZ = finalURL ?? outUSDZ
            guard FileManager.default.fileExists(atPath: targetUSDZ.path) else {
                errorMessage = "3D model file was not produced. Try scanning with steady lighting around the object."
                return
            }

            progress = 0.96
            stageLabel = "Saving Studio 3D model to library…"

            let imported = await Task.detached(priority: .userInitiated) {
                USDZMeshImporter.importUSDZ(from: targetUSDZ)
            }.value

            let now = Date()
            let cleanName = output.objectName.trimmingCharacters(in: .whitespacesAndNewlines)
            let scanName = cleanName.isEmpty
                ? "Object \(now.formatted(date: .omitted, time: .shortened))"
                : cleanName
            let savedMeta = try store.savePhotogrammetryScan(
                scanID: output.scanID,
                name: scanName,
                usdzSourceURL: targetUSDZ,
                mesh: imported.mesh,
                thumbnailData: imported.thumbnailData,
                textureData: imported.diffuseTextureData
            )

            cleanupTempFiles()
            onComplete(savedMeta)
        } catch {
            if !Task.isCancelled {
                errorMessage = "Could not build 3D object: \(error.localizedDescription)"
            }
        }
        #else
        errorMessage = "On-device photogrammetry requires a physical iOS device."
        #endif
    }
}
