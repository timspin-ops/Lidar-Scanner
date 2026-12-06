import SwiftUI

struct RootView: View {
    @EnvironmentObject private var store: ScanStore
    @State private var selectedScan: ScanMetadata?
    @State private var activeScanMode: ScanMode?
    @State private var pendingPayload: CapturedScanPayload?

    var body: some View {
        NavigationStack {
            ScanLibraryView(
                onStartScan: { mode in
                    activeScanMode = mode
                },
                onOpenScan: { meta in
                    selectedScan = meta
                }
            )
            .navigationDestination(item: $selectedScan) { meta in
                ScanDetailView(initialMetadata: meta)
            }
        }
        .fullScreenCover(item: $activeScanMode) { mode in
            ScannerView(mode: mode) { payload in
                activeScanMode = nil
                pendingPayload = payload
            } onCancel: {
                activeScanMode = nil
            }
        }
        .fullScreenCover(item: Binding(
            get: { pendingPayload.map { IdentifiablePayload(payload: $0) } },
            set: { if $0 == nil { pendingPayload = nil } }
        )) { item in
            ProcessingView(payload: item.payload) { savedMeta in
                pendingPayload = nil
                selectedScan = savedMeta
            } onCancel: {
                pendingPayload = nil
            }
        }
    }
}

private struct IdentifiablePayload: Identifiable {
    let id = UUID()
    let payload: CapturedScanPayload
}

extension ScanMetadata: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
