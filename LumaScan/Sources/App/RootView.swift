import SwiftUI

struct ActiveCaptureSession: Identifiable {
    let id = UUID()
    let mode: ScanMode
    let useStudioObjectCapture: Bool
}

struct RootView: View {
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences

    @State private var selectedScan: ScanMetadata?
    @State private var activeSession: ActiveCaptureSession?
    @State private var showLiveMeasure = false
    @State private var showWallArt = false
    @State private var showGalleryRooms = false
    @State private var showArtCatalog = false
    @State private var showSplash = true

    var body: some View {
        ZStack {
            NavigationStack {
                ScanLibraryView(
                    onStartScan: { mode in
                        let useStudio = (mode == .object)
                            && (preferences.objectEngine == .studioPhotogrammetry)
                            && StudioObjectCaptureSupport.isSupported
                        activeSession = ActiveCaptureSession(mode: mode, useStudioObjectCapture: useStudio)
                    },
                    onOpenScan: { meta in
                        selectedScan = meta
                    },
                    onOpenLiveMeasure: {
                        showLiveMeasure = true
                    },
                    onOpenWallArt: {
                        showWallArt = true
                    },
                    onOpenGalleryRooms: {
                        showGalleryRooms = true
                    },
                    onOpenArtCatalog: {
                        showArtCatalog = true
                    }
                )
                .navigationDestination(item: $selectedScan) { meta in
                    ScanDetailView(initialMetadata: meta)
                }
            }
            .fullScreenCover(item: $activeSession) { session in
                CaptureSessionFlowView(
                    initialMode: session.mode,
                    useStudioObjectCapture: session.useStudioObjectCapture,
                    onComplete: { savedMeta in
                        activeSession = nil
                        selectedScan = savedMeta
                    },
                    onCancel: {
                        activeSession = nil
                    }
                )
                .environmentObject(store)
                .environmentObject(preferences)
            }
            .fullScreenCover(isPresented: $showLiveMeasure) {
                LiveBlueprintMeasureView {
                    showLiveMeasure = false
                }
            }
            .fullScreenCover(isPresented: $showWallArt) {
                WallArtStudioView {
                    showWallArt = false
                }
            }
            .fullScreenCover(isPresented: $showGalleryRooms) {
                GallerySpacesHubView {
                    showGalleryRooms = false
                }
            }
            .fullScreenCover(isPresented: $showArtCatalog) {
                ArtCatalogView {
                    showArtCatalog = false
                }
            }

            if showSplash {
                AnimatedSplashView {
                    withAnimation(.easeOut(duration: 0.45)) {
                        showSplash = false
                    }
                }
                .transition(.opacity)
                .zIndex(10)
            }
        }
    }
}

private enum CaptureStage {
    case objectCapture
    case objectProcessing(ObjectCaptureOutput)
    case lidarScanner(ScanMode)
    case lidarProcessing(CapturedScanPayload)
}

private struct CaptureSessionFlowView: View {
    @EnvironmentObject private var store: ScanStore
    @EnvironmentObject private var preferences: ScanPreferences

    let initialMode: ScanMode
    let onComplete: (ScanMetadata) -> Void
    let onCancel: () -> Void

    @State private var stage: CaptureStage

    init(
        initialMode: ScanMode,
        useStudioObjectCapture: Bool,
        onComplete: @escaping (ScanMetadata) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialMode = initialMode
        self.onComplete = onComplete
        self.onCancel = onCancel
        if useStudioObjectCapture {
            _stage = State(initialValue: .objectCapture)
        } else {
            _stage = State(initialValue: .lidarScanner(initialMode))
        }
    }

    var body: some View {
        switch stage {
        case .objectCapture:
            ObjectCaptureScannerView(
                onCaptured: { output in
                    stage = .objectProcessing(output)
                },
                onCancel: onCancel,
                onSwitchToFastLiDAR: {
                    stage = .lidarScanner(.object)
                }
            )

        case .objectProcessing(let output):
            ObjectCaptureProcessingView(
                output: output,
                onComplete: onComplete,
                onCancel: onCancel
            )
            .environmentObject(store)

        case .lidarScanner(let mode):
            ScannerView(
                initialMode: mode,
                onFinish: { payload in
                    stage = .lidarProcessing(payload)
                },
                onCancel: onCancel
            )
            .environmentObject(preferences)

        case .lidarProcessing(let payload):
            ProcessingView(
                payload: payload,
                onComplete: onComplete,
                onCancel: onCancel
            )
            .environmentObject(store)
            .environmentObject(preferences)
        }
    }
}

extension ScanMetadata: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
