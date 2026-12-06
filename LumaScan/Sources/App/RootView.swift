import SwiftUI

enum ActiveCaptureFlow: Identifiable {
    case scanner(ScanMode)
    case processing(CapturedScanPayload)

    var id: String {
        switch self {
        case .scanner(let mode): return "scanner-\(mode.rawValue)"
        case .processing: return "processing"
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var store: ScanStore
    @State private var selectedScan: ScanMetadata?
    @State private var activeFlow: ActiveCaptureFlow?

    var body: some View {
        NavigationStack {
            ScanLibraryView(
                onStartScan: { mode in
                    activeFlow = .scanner(mode)
                },
                onOpenScan: { meta in
                    selectedScan = meta
                }
            )
            .navigationDestination(item: $selectedScan) { meta in
                ScanDetailView(initialMetadata: meta)
            }
        }
        .fullScreenCover(item: $activeFlow) { flow in
            switch flow {
            case .scanner(let mode):
                ScannerView(
                    initialMode: mode,
                    onFinish: { payload in
                        activeFlow = .processing(payload)
                    },
                    onCancel: {
                        activeFlow = nil
                    }
                )
            case .processing(let payload):
                ProcessingView(
                    payload: payload,
                    onComplete: { savedMeta in
                        activeFlow = nil
                        selectedScan = savedMeta
                    },
                    onCancel: {
                        activeFlow = nil
                    }
                )
            }
        }
    }
}

extension ScanMetadata: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
