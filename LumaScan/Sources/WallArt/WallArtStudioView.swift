import ARKit
import PhotosUI
import SceneKit
import SwiftUI
import UIKit

struct WallArtStudioView: View {
    @StateObject private var manager = WallArtStudioManager()
    let onClose: () -> Void

    @State private var trayPickerItems: [PhotosPickerItem] = []
    @State private var showPhotoPicker = false
    @State private var showCustomizeSheet = false
    @State private var shareImageItem: IdentifiableImage?
    @State private var renamingGroupIndex: Int?
    @State private var renameGroupText = ""

    // Drag-and-drop state (either dragging from bottom 5-photo tray OR dragging placed art on wall)
    @State private var draggingTrayPhoto: TrayPhoto?
    @State private var draggingArtworkID: UUID?
    @State private var dragStartArtworkChecked = false
    @State private var dragPoint: CGPoint?
    @State private var dragHoverTargetID: UUID?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                WallArtARViewRepresentable(manager: manager)
                    .ignoresSafeArea()
                    .onAppear { manager.updateViewportSize(geo.size) }
                    .onChange(of: geo.size) { _, newSize in
                        manager.updateViewportSize(newSize)
                    }

                // Multi-artwork dimension brackets, outside labels & spacing gaps
                artworkOverlayCanvas
                    .ignoresSafeArea()
                    .allowsHitTesting(false)

                // Interactive wall layer: tap to select/pin, drag swapped/pinned art to swap or move
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .named("WallArtSpace"))
                            .onChanged { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                let startNorm = normalizedPoint(value.startLocation, in: geo.size)

                                if dist >= 10 && !dragStartArtworkChecked {
                                    dragStartArtworkChecked = true
                                    if let hitID = manager.artworkID(at: startNorm),
                                       let hitArt = manager.artworks.first(where: { $0.id == hitID }),
                                       (hitArt.hasReplacementArt || hitArt.isPinnedByUser) {
                                        draggingArtworkID = hitID
                                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                    }
                                }

                                if let srcID = draggingArtworkID {
                                    dragPoint = value.location
                                    let curNorm = normalizedPoint(value.location, in: geo.size)
                                    let hovered = manager.artworkID(at: curNorm)
                                    dragHoverTargetID = (hovered == draggingArtworkID) ? nil : hovered
                                    if dragHoverTargetID == nil {
                                        manager.moveArtworkLive(srcID, to: curNorm)
                                    }
                                }
                            }
                            .onEnded { value in
                                let dist = hypot(value.translation.width, value.translation.height)
                                if let srcID = draggingArtworkID {
                                    let endNorm = normalizedPoint(value.location, in: geo.size)
                                    manager.handleArtworkDragDrop(sourceID: srcID, to: endNorm)
                                } else if dist < 10 {
                                    let tapNorm = normalizedPoint(value.location, in: geo.size)
                                    manager.selectArtwork(at: tapNorm)
                                }
                                draggingArtworkID = nil
                                dragStartArtworkChecked = false
                                dragPoint = nil
                                dragHoverTargetID = nil
                            }
                    )

                // Floating drag ghost thumbnail while dragging from tray or swapping over another frame
                if let pt = dragPoint, (draggingTrayPhoto != nil || dragHoverTargetID != nil) {
                    dragGhostView
                        .position(pt)
                        .allowsHitTesting(false)
                }

                // HUD Chrome
                VStack(spacing: 10) {
                    topHUD
                    statusToastRow
                    Spacer()

                    if let sel = manager.selectedArtwork {
                        selectedArtworkQuickBar(sel)
                    }

                    bottomArtTrayDock(in: geo.size)
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 14)
            }
            .coordinateSpace(name: "WallArtSpace")
        }
        .preferredColorScheme(.light)
        .onAppear { manager.start() }
        .onDisappear { manager.stop() }
        .onChange(of: trayPickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task { @MainActor in
                var loaded: [UIImage] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let img = UIImage(data: data) {
                        loaded.append(img)
                    }
                }
                if !loaded.isEmpty {
                    manager.addPhotosToActiveGroup(loaded, autoApply: true)
                }
                trayPickerItems = []
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $trayPickerItems,
            maxSelectionCount: max(1, WallArtStudioManager.maxTrayPhotos - manager.trayPhotos.count),
            matching: .images
        )
        .alert("Rename Photo Group", isPresented: Binding(
            get: { renamingGroupIndex != nil },
            set: { if !$0 { renamingGroupIndex = nil } }
        )) {
            TextField("e.g. Family, Pets, Abstract", text: $renameGroupText)
            Button("Save") {
                if let idx = renamingGroupIndex {
                    manager.renameGroup(idx, to: renameGroupText)
                }
                renamingGroupIndex = nil
            }
            Button("Cancel", role: .cancel) { renamingGroupIndex = nil }
        }
        .sheet(isPresented: $showCustomizeSheet) {
            customizeSheet
        }
        .sheet(item: $shareImageItem) { item in
            ShareActivityView(items: [item.image])
        }
    }

    // MARK: - Overlay Canvas

    private var artworkOverlayCanvas: some View {
        Canvas { context, size in
            let u = manager.unit
            let isDragging = (draggingTrayPhoto != nil || draggingArtworkID != nil)

            for art in manager.artworks where art.screenCorners.count == 4 {
                let isSelected = (art.id == manager.selectedArtworkID)
                let isDropTarget = (art.id == dragHoverTargetID)
                let pts = art.screenCorners.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }

                let frameColor: Color
                if isDropTarget || isSelected {
                    frameColor = GalleryTheme.accent
                } else if art.hasReplacementArt {
                    frameColor = GalleryTheme.sage
                } else {
                    frameColor = Color.white
                }

                // Draw outline & corner brackets when measurements are ON, or during active drop target / empty pin
                if manager.showMeasurements || isDropTarget || !art.hasReplacementArt || isSelected {
                    var poly = Path()
                    poly.move(to: pts[0])
                    for i in 1..<pts.count { poly.addLine(to: pts[i]) }
                    poly.closeSubpath()

                    if isDropTarget {
                        context.fill(poly, with: .color(GalleryTheme.accent.opacity(0.22)))
                        context.stroke(poly, with: .color(GalleryTheme.accent), lineWidth: 3.0)
                    } else if !art.hasReplacementArt {
                        let fillOpacity: Double = art.isPinnedByUser ? 0.16 : (isSelected ? 0.14 : 0.05)
                        context.fill(poly, with: .color(frameColor.opacity(fillOpacity)))
                        if art.isPinnedByUser {
                            context.stroke(poly, with: .color(frameColor.opacity(0.95)), style: StrokeStyle(lineWidth: 2.0, dash: [6, 4]))
                        } else {
                            context.stroke(poly, with: .color(frameColor.opacity(isSelected ? 0.92 : 0.62)), lineWidth: isSelected ? 2.2 : 1.4)
                        }
                    } else if manager.showMeasurements {
                        context.stroke(poly, with: .color(frameColor.opacity(isSelected ? 0.85 : 0.45)), lineWidth: isSelected ? 2.0 : 1.0)
                    }

                    if manager.showMeasurements || !art.hasReplacementArt || isDropTarget {
                        drawCornerBrackets(
                            in: &context,
                            pts: pts,
                            color: frameColor,
                            armRatio: 0.16,
                            lineWidth: isDropTarget ? 3.4 : (isSelected ? 2.8 : 2.0)
                        )
                    }
                }

                // Dimension pill (respects Measure ON/OFF and Outside vs Inside label setting)
                if manager.showMeasurements {
                    let minX = pts.map(\.x).min() ?? 0
                    let maxX = pts.map(\.x).max() ?? 0
                    let minY = pts.map(\.y).min() ?? 0
                    let maxY = pts.map(\.y).max() ?? 0
                    let midX = 0.5 * (minX + maxX)
                    let midY = 0.5 * (minY + maxY)

                    // Outside Art puts the badge above/below the top edge whenever enabled for swapped art,
                    // keeping replaced paintings clear inside.
                    let badgePoint: CGPoint
                    if art.hasReplacementArt && manager.labelPlacement == .outside {
                        let preferAbove = minY > 120
                        let rawY = preferAbove ? (minY - 26) : (maxY + 26)
                        badgePoint = CGPoint(
                            x: max(78, min(size.width - 78, midX)),
                            y: max(92, min(size.height - 190, rawY))
                        )
                    } else {
                        badgePoint = CGPoint(
                            x: max(78, min(size.width - 78, midX)),
                            y: max(108, min(size.height - 200, midY))
                        )
                    }

                    let dimText = u.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters)
                    let tag = art.hasReplacementArt ? "\(art.indexLabel) · Preview" : (art.isPinnedByUser ? "\(art.indexLabel) · Pin" : art.indexLabel)
                    drawGalleryBadge(
                        in: &context,
                        subtitle: tag,
                        dimensions: dimText,
                        at: badgePoint,
                        accentColor: isSelected ? GalleryTheme.accent : (art.hasReplacementArt ? GalleryTheme.sage : GalleryTheme.ink),
                        isSelected: isSelected
                    )
                }
            }

            // Neighbor gap spacing lines when Measurements are ON
            if manager.showMeasurements {
                for gap in manager.neighborGaps {
                    let p1 = CGPoint(x: CGFloat(gap.startScreen.x) * size.width, y: CGFloat(gap.startScreen.y) * size.height)
                    let p2 = CGPoint(x: CGFloat(gap.endScreen.x) * size.width, y: CGFloat(gap.endScreen.y) * size.height)
                    var line = Path()
                    line.move(to: p1)
                    line.addLine(to: p2)
                    context.stroke(line, with: .color(.white.opacity(0.85)), style: StrokeStyle(lineWidth: 1.3, dash: [4, 3]))

                    let mid = CGPoint(x: CGFloat(gap.midScreen.x) * size.width, y: CGFloat(gap.midScreen.y) * size.height)
                    let txt = context.resolve(
                        Text(u.formatLength(gap.gapMeters))
                            .font(GalleryTheme.metric(11, weight: .semibold))
                            .foregroundColor(GalleryTheme.ink)
                    )
                    let mSize = txt.measure(in: CGSize(width: 100, height: 24))
                    let rect = CGRect(x: mid.x - (mSize.width + 12) * 0.5, y: mid.y - 11, width: mSize.width + 12, height: 22)
                    let pill = Path(roundedRect: rect, cornerRadius: 11)
                    context.fill(pill, with: .color(GalleryTheme.hudFill))
                    context.stroke(pill, with: .color(GalleryTheme.hudBorder), lineWidth: 0.8)
                    context.draw(txt, at: mid)
                }
            }

            // Visual drop zone when dragging onto open wall space
            if isDragging, dragHoverTargetID == nil, let pt = dragPoint {
                let dropRect = CGRect(x: pt.x - 48, y: pt.y - 60, width: 96, height: 120)
                let box = Path(roundedRect: dropRect, cornerRadius: 4)
                context.fill(box, with: .color(GalleryTheme.accent.opacity(0.14)))
                context.stroke(box, with: .color(GalleryTheme.accent), style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }

            // Nail Point & Level Guide (honors Sawtooth / Wire / 2 D-Rings top-edge drop offset)
            if manager.showHangGuide {
                for art in manager.artworks where art.screenCorners.count == 4 {
                    let tl = CGPoint(x: CGFloat(art.screenCorners[0].x) * size.width, y: CGFloat(art.screenCorners[0].y) * size.height)
                    let tr = CGPoint(x: CGFloat(art.screenCorners[1].x) * size.width, y: CGFloat(art.screenCorners[1].y) * size.height)
                    let br = CGPoint(x: CGFloat(art.screenCorners[2].x) * size.width, y: CGFloat(art.screenCorners[2].y) * size.height)
                    let bl = CGPoint(x: CGFloat(art.screenCorners[3].x) * size.width, y: CGFloat(art.screenCorners[3].y) * size.height)

                    let guide = manager.nailGuideMetrics(for: art)
                    let f = CGFloat(guide.normalizedYFractionFromTop)
                    let leftHook = CGPoint(x: tl.x + (bl.x - tl.x) * f, y: tl.y + (bl.y - tl.y) * f)
                    let rightHook = CGPoint(x: tr.x + (br.x - tr.x) * f, y: tr.y + (br.y - tr.y) * f)
                    let botMid = CGPoint(x: 0.5 * (bl.x + br.x), y: 0.5 * (bl.y + br.y))

                    let nailPts: [CGPoint]
                    if guide.nailCount == 2 {
                        let insetFrac: CGFloat = CGFloat(min(0.20, max(0.08, 0.055 / max(0.10, art.displayWidthMeters))))
                        let n1 = CGPoint(
                            x: leftHook.x + (rightHook.x - leftHook.x) * insetFrac,
                            y: leftHook.y + (rightHook.y - leftHook.y) * insetFrac
                        )
                        let n2 = CGPoint(
                            x: leftHook.x + (rightHook.x - leftHook.x) * (1.0 - insetFrac),
                            y: leftHook.y + (rightHook.y - leftHook.y) * (1.0 - insetFrac)
                        )
                        var spanLine = Path()
                        spanLine.move(to: n1)
                        spanLine.addLine(to: n2)
                        context.stroke(spanLine, with: .color(GalleryTheme.accent.opacity(0.8)), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                        nailPts = [n1, n2]
                    } else {
                        nailPts = [CGPoint(x: 0.5 * (leftHook.x + rightHook.x), y: 0.5 * (leftHook.y + rightHook.y))]
                    }

                    for nPt in nailPts {
                        var cross = Path()
                        cross.move(to: CGPoint(x: nPt.x - 7, y: nPt.y))
                        cross.addLine(to: CGPoint(x: nPt.x + 7, y: nPt.y))
                        cross.move(to: CGPoint(x: nPt.x, y: nPt.y - 7))
                        cross.addLine(to: CGPoint(x: nPt.x, y: nPt.y + 7))
                        context.stroke(cross, with: .color(GalleryTheme.accent), lineWidth: 2.0)

                        context.fill(
                            Path(ellipseIn: CGRect(x: nPt.x - 3, y: nPt.y - 3, width: 6, height: 6)),
                            with: .color(.white)
                        )
                    }

                    let nailSummary: String
                    if let fh = guide.nailHeightFromFloorMeters {
                        if let span = guide.dualNailSpacingMeters {
                            nailSummary = "2 Nails \(u.formatLength(fh)) up · \(u.formatLength(span)) apart"
                        } else {
                            nailSummary = "Nail \(u.formatLength(fh)) up · \(u.formatLength(guide.dropFromTopMeters)) down"
                        }
                    } else {
                        if let span = guide.dualNailSpacingMeters {
                            nailSummary = "\(u.formatLength(guide.dropFromTopMeters)) down · \(u.formatLength(span)) apart"
                        } else {
                            nailSummary = "Nail \(u.formatLength(guide.dropFromTopMeters)) below top"
                        }
                    }

                    let txt = context.resolve(
                        Text(nailSummary)
                            .font(GalleryTheme.metric(10, weight: .semibold))
                            .foregroundColor(GalleryTheme.ink)
                    )
                    let mSize = txt.measure(in: CGSize(width: 240, height: 22))
                    let labelPt = CGPoint(x: max(90, min(size.width - 90, botMid.x)), y: min(size.height - 190, botMid.y + 15))
                    let rect = CGRect(x: labelPt.x - (mSize.width + 12) * 0.5, y: labelPt.y - 10, width: mSize.width + 12, height: 20)
                    let pill = Path(roundedRect: rect, cornerRadius: 10)
                    context.fill(pill, with: .color(GalleryTheme.hudFill))
                    context.stroke(pill, with: .color(GalleryTheme.hudBorder), lineWidth: 0.8)
                    context.draw(txt, at: labelPt)
                }

                // Spirit level bar near top center
                let lvlCenter = CGPoint(x: size.width * 0.5, y: 112)
                let rollRad = CGFloat(manager.levelRollDegrees * (Float.pi / 180.0))
                let barHalf: CGFloat = 54
                let dx = cos(rollRad) * barHalf
                let dy = sin(rollRad) * barHalf
                var bar = Path()
                bar.move(to: CGPoint(x: lvlCenter.x - dx, y: lvlCenter.y - dy))
                bar.addLine(to: CGPoint(x: lvlCenter.x + dx, y: lvlCenter.y + dy))
                let lvlColor: Color = manager.isPhoneLevel ? GalleryTheme.sage : GalleryTheme.accent
                context.stroke(bar, with: .color(lvlColor), lineWidth: 2.5)

                let lvlText = manager.isPhoneLevel
                    ? "LEVEL"
                    : String(format: "%.1f°", manager.levelRollDegrees)
                let resLvl = context.resolve(
                    Text(lvlText)
                        .font(GalleryTheme.metric(10, weight: .bold))
                        .foregroundColor(.white)
                )
                let lSize = resLvl.measure(in: CGSize(width: 80, height: 20))
                let lRect = CGRect(x: lvlCenter.x - (lSize.width + 12) * 0.5, y: lvlCenter.y - 24, width: lSize.width + 12, height: 18)
                context.fill(Path(roundedRect: lRect, cornerRadius: 9), with: .color(lvlColor))
                context.draw(resLvl, at: CGPoint(x: lvlCenter.x, y: lvlCenter.y - 15))
            }
        }
    }

    private func drawCornerBrackets(
        in context: inout GraphicsContext,
        pts: [CGPoint],
        color: Color,
        armRatio: CGFloat,
        lineWidth: CGFloat
    ) {
        guard pts.count == 4 else { return }
        for i in 0..<4 {
            let cur = pts[i]
            let prev = pts[(i + 3) % 4]
            let next = pts[(i + 1) % 4]
            let v1 = CGPoint(x: cur.x + (prev.x - cur.x) * armRatio, y: cur.y + (prev.y - cur.y) * armRatio)
            let v2 = CGPoint(x: cur.x + (next.x - cur.x) * armRatio, y: cur.y + (next.y - cur.y) * armRatio)
            var bracket = Path()
            bracket.move(to: v1)
            bracket.addLine(to: cur)
            bracket.addLine(to: v2)
            context.stroke(bracket, with: .color(color), lineWidth: lineWidth)
        }
    }

    private func drawGalleryBadge(
        in context: inout GraphicsContext,
        subtitle: String,
        dimensions: String,
        at point: CGPoint,
        accentColor: Color,
        isSelected: Bool
    ) {
        let subRes = context.resolve(
            Text(subtitle)
                .font(GalleryTheme.body(10, weight: .semibold))
                .foregroundColor(isSelected ? GalleryTheme.accent : GalleryTheme.inkSecondary)
        )
        let dimRes = context.resolve(
            Text(dimensions)
                .font(GalleryTheme.metric(isSelected ? 15 : 13, weight: .bold))
                .foregroundColor(GalleryTheme.ink)
        )

        let dimSize = dimRes.measure(in: CGSize(width: 240, height: 32))
        let subSize = subRes.measure(in: CGSize(width: 240, height: 20))
        let w = max(max(dimSize.width, subSize.width) + 22, 108)
        let h: CGFloat = 40
        let rect = CGRect(x: point.x - w * 0.5, y: point.y - h * 0.5, width: w, height: h)
        let bg = Path(roundedRect: rect, cornerRadius: 10)

        context.fill(bg, with: .color(GalleryTheme.hudFill))
        context.stroke(bg, with: .color(isSelected ? GalleryTheme.accent : GalleryTheme.hudBorder), lineWidth: isSelected ? 1.6 : 0.9)
        context.draw(subRes, at: CGPoint(x: point.x, y: rect.minY + 11))
        context.draw(dimRes, at: CGPoint(x: point.x, y: rect.maxY - 13))
    }

    // MARK: - Top HUD (Clean, High-Visibility Measure Toggle)

    private var topHUD: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 38, height: 38)
                    .background(GalleryTheme.hudFill)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
            }

            // Easy-to-read Measurements ON / OFF pill
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    manager.showMeasurements.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: manager.showMeasurements ? "ruler.fill" : "ruler")
                        .font(GalleryTheme.body(13, weight: .semibold))
                    Text(manager.showMeasurements ? "Measure ON" : "Measure OFF")
                        .font(GalleryTheme.body(13, weight: .semibold))
                }
                .foregroundStyle(manager.showMeasurements ? .white : GalleryTheme.ink)
                .padding(.horizontal, 13)
                .frame(height: 38)
                .background(manager.showMeasurements ? GalleryTheme.accent : GalleryTheme.hudFill)
                .clipShape(Capsule())
                .overlay(
                    Capsule().stroke(manager.showMeasurements ? GalleryTheme.accent : GalleryTheme.hudBorder, lineWidth: 0.9)
                )
            }

            Spacer()

            // Secondary options sheet (Art Count, Units, Label Placement, Frame Style)
            Button {
                showCustomizeSheet = true
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "slider.horizontal.3")
                        .font(GalleryTheme.body(14, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .frame(width: 38, height: 38)
                        .background(GalleryTheme.hudFill)
                        .clipShape(Circle())
                        .overlay(Circle().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))

                    if manager.countFilter != .auto {
                        Circle()
                            .fill(GalleryTheme.accent)
                            .frame(width: 9, height: 9)
                            .offset(x: 1, y: -1)
                    }
                }
            }
            .accessibilityLabel("Customize Wall Art Settings")

            // Save Snapshot
            Button {
                manager.saveWallSnapshot()
            } label: {
                Image(systemName: "camera")
                    .font(GalleryTheme.body(14, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .frame(width: 38, height: 38)
                    .background(GalleryTheme.hudFill)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
            }
            .accessibilityLabel("Save Snapshot to Photos")
        }
    }

    private var statusToastRow: some View {
        Group {
            if let banner = manager.statusBannerMessage {
                HStack(spacing: 10) {
                    Text(banner)
                        .font(GalleryTheme.body(12, weight: .semibold))
                        .foregroundStyle(.white)
                    if banner == "Photo saved", let img = manager.lastCapturedPhoto {
                        Button("Share") {
                            shareImageItem = IdentifiableImage(image: img)
                        }
                        .font(GalleryTheme.body(12, weight: .bold))
                        .foregroundStyle(GalleryTheme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(.white)
                        .clipShape(Capsule())

                        if manager.beforeWallPhoto != nil {
                            Button("Before/After") {
                                if let collage = manager.captureBeforeAfterCollage() {
                                    shareImageItem = IdentifiableImage(image: collage)
                                }
                            }
                            .font(GalleryTheme.body(12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(GalleryTheme.accent)
                            .clipShape(Capsule())
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(GalleryTheme.ink.opacity(0.90))
                .clipShape(Capsule())
            } else if manager.isPinMode {
                Text("Pin Mode active · Tap anywhere on the wall to mark a frame spot")
                    .font(GalleryTheme.body(12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(GalleryTheme.accent.opacity(0.92))
                    .clipShape(Capsule())
            } else {
                Text(manager.trackingMessage)
                    .font(GalleryTheme.body(12, weight: .medium))
                    .foregroundStyle(GalleryTheme.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(GalleryTheme.hudFill)
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(GalleryTheme.hudBorder, lineWidth: 0.8))
            }
        }
    }

    // MARK: - Compact Floating Selected Artwork Bar

    private func selectedArtworkQuickBar(_ sel: DetectedArtwork) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(sel.indexLabel)
                    .font(GalleryTheme.body(11, weight: .semibold))
                    .foregroundStyle(GalleryTheme.accent)
                Text(manager.unit.formatDimensions(width: sel.displayWidthMeters, height: sel.displayHeightMeters))
                    .font(GalleryTheme.metric(14, weight: .bold))
                    .foregroundStyle(GalleryTheme.ink)
            }

            Spacer()

            Button {
                showCustomizeSheet = true
            } label: {
                Text("Style & Size")
                    .font(GalleryTheme.body(12, weight: .semibold))
                    .foregroundStyle(GalleryTheme.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 32)
                    .background(GalleryTheme.surfaceMuted)
                    .clipShape(Capsule())
            }

            if sel.hasReplacementArt || sel.isPinnedByUser {
                Button {
                    manager.removeReplacementArt(for: sel.id)
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(GalleryTheme.body(13, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)
                        .frame(width: 32, height: 32)
                        .background(GalleryTheme.surfaceMuted)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Clear photo or unpin")
            }

            if !sel.isPinnedByUser {
                Button {
                    manager.dismissArtwork(sel.id)
                } label: {
                    Image(systemName: "eye.slash")
                        .font(GalleryTheme.body(13, weight: .semibold))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                        .frame(width: 32, height: 32)
                        .background(GalleryTheme.surfaceMuted)
                        .clipShape(Circle())
                }
                .accessibilityLabel("Hide false detection")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(GalleryTheme.hudFill)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
    }

    // MARK: - Bottom Dock: Simple First-Time "Swap Art" -> Saved 3-Group Quick Switcher + Drag Tray

    private func bottomArtTrayDock(in viewportSize: CGSize) -> some View {
        VStack(spacing: 10) {
            if !manager.hasAnySavedPhotos {
                // First-time experience: point at art -> tap Swap Art -> pick 1–5 photos -> auto-populates wall & saves Group 1
                HStack(spacing: 10) {
                    pinModeButton

                    Button {
                        manager.activeGroupIndex = 0
                        showPhotoPicker = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(GalleryTheme.body(16, weight: .semibold))
                            Text("Swap Art · Pick Photos")
                                .font(GalleryTheme.body(15, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 54)
                        .background(GalleryTheme.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                    }
                }
            } else {
                // Up to 3 saved photo groups (tap to instantly populate all frames on wall; tap empty to create)
                HStack(spacing: 8) {
                    ForEach(manager.groups) { group in
                        let isActive = (group.index == manager.safeActiveGroupIndex)
                        Button {
                            if group.isEmpty {
                                manager.activeGroupIndex = group.index
                                showPhotoPicker = true
                            } else {
                                manager.selectGroup(group.index)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(group.isEmpty ? "+ \(group.name)" : group.name)
                                    .font(GalleryTheme.body(12, weight: .semibold))
                                    .lineLimit(1)
                                if !group.isEmpty {
                                    Text("\(group.photos.count)")
                                        .font(GalleryTheme.metric(11, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(isActive ? Color.white.opacity(0.22) : GalleryTheme.surfaceMuted)
                                        .clipShape(Capsule())
                                }
                            }
                            .foregroundStyle(isActive ? .white : (group.isEmpty ? GalleryTheme.accent : GalleryTheme.ink))
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(isActive ? GalleryTheme.ink : (group.isEmpty ? GalleryTheme.accentSoft : GalleryTheme.surface))
                            .clipShape(Capsule())
                            .overlay(
                                Capsule()
                                    .stroke(isActive ? GalleryTheme.ink : (group.isEmpty ? GalleryTheme.accent.opacity(0.45) : GalleryTheme.hairline), lineWidth: 1)
                            )
                        }
                        .simultaneousGesture(
                            LongPressGesture(minimumDuration: 0.45)
                                .onEnded { _ in
                                    renamingGroupIndex = group.index
                                    renameGroupText = group.name
                                }
                        )
                    }
                }

                HStack(spacing: 10) {
                    pinModeButton

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(manager.trayPhotos) { photo in
                                trayThumbnailCell(photo, in: viewportSize)
                            }

                            if manager.trayPhotos.count < WallArtStudioManager.maxTrayPhotos {
                                Button {
                                    showPhotoPicker = true
                                } label: {
                                    VStack(spacing: 3) {
                                        Image(systemName: "plus")
                                            .font(GalleryTheme.body(16, weight: .semibold))
                                        Text("\(manager.trayPhotos.count)/5")
                                            .font(GalleryTheme.body(10, weight: .semibold))
                                    }
                                    .foregroundStyle(GalleryTheme.accent)
                                    .frame(width: 54, height: 54)
                                    .background(GalleryTheme.accentSoft)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(GalleryTheme.accent.opacity(0.6), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                                    )
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if !manager.trayPhotos.isEmpty {
                        Button {
                            manager.applyActiveGroupToWall()
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: "square.grid.2x2")
                                    .font(GalleryTheme.body(15, weight: .semibold))
                                Text("Fill")
                                    .font(GalleryTheme.body(10, weight: .semibold))
                            }
                            .foregroundStyle(GalleryTheme.ink)
                            .frame(width: 44, height: 54)
                            .background(GalleryTheme.surfaceMuted)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(GalleryTheme.hairline, lineWidth: 1))
                        }
                        .accessibilityLabel("Populate all artworks with this group")
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(GalleryTheme.hudFill)
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(GalleryTheme.hudBorder, lineWidth: 0.9))
    }

    private var pinModeButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                manager.isPinMode.toggle()
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: manager.isPinMode ? "mappin.and.ellipse.circle.fill" : "mappin.and.ellipse")
                    .font(GalleryTheme.body(17, weight: .semibold))
                Text("Pin")
                    .font(GalleryTheme.body(10, weight: .semibold))
            }
            .foregroundStyle(manager.isPinMode ? .white : GalleryTheme.ink)
            .frame(width: 50, height: 54)
            .background(manager.isPinMode ? GalleryTheme.accent : GalleryTheme.surfaceMuted)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(manager.isPinMode ? GalleryTheme.accent : GalleryTheme.hairline, lineWidth: 1)
            )
        }
    }

    private func trayThumbnailCell(_ photo: TrayPhoto, in viewportSize: CGSize) -> some View {
        let isDraggingThis = (draggingTrayPhoto?.id == photo.id)

        return ZStack(alignment: .topTrailing) {
            Image(uiImage: photo.image)
                .resizable()
                .scaledToFill()
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(GalleryTheme.hairline, lineWidth: 1)
                )
                .opacity(isDraggingThis ? 0.45 : 1.0)
                .onTapGesture {
                    if let selID = manager.selectedArtworkID {
                        manager.assignTrayPhoto(photo.id, toArtwork: selID)
                    } else {
                        manager.pinEmptySpot(at: SIMD2<Float>(0.5, 0.45))
                        if let newID = manager.selectedArtworkID {
                            manager.assignTrayPhoto(photo.id, toArtwork: newID)
                        }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .named("WallArtSpace"))
                        .onChanged { value in
                            draggingTrayPhoto = photo
                            dragPoint = value.location
                            let curNorm = normalizedPoint(value.location, in: viewportSize)
                            dragHoverTargetID = manager.artworkID(at: curNorm)
                        }
                        .onEnded { value in
                            let endNorm = normalizedPoint(value.location, in: viewportSize)
                            manager.dropTrayPhoto(photo.id, at: endNorm)
                            draggingTrayPhoto = nil
                            dragPoint = nil
                            dragHoverTargetID = nil
                        }
                )

            Button {
                manager.removeTrayPhoto(photo.id)
            } label: {
                Image(systemName: "xmark")
                    .font(GalleryTheme.body(9, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 17, height: 17)
                    .background(GalleryTheme.ink.opacity(0.85))
                    .clipShape(Circle())
            }
            .offset(x: 4, y: -4)
        }
    }

    // MARK: - Floating Drag Ghost

    private var dragGhostView: some View {
        Group {
            if let photo = draggingTrayPhoto {
                Image(uiImage: photo.image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(GalleryTheme.accent, lineWidth: 2))
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            } else if let srcID = draggingArtworkID, let img = manager.replacementImage(for: srcID) {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(GalleryTheme.accent, lineWidth: 2))
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
            } else {
                Image(systemName: "mappin.and.ellipse")
                    .font(GalleryTheme.body(22, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(GalleryTheme.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
            }
        }
    }

    // MARK: - Layer-Down Customize Sheet

    private var customizeSheet: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("How many artworks are on this wall?")
                            .font(GalleryTheme.body(14, weight: .semibold))
                            .foregroundStyle(GalleryTheme.ink)
                        Picker("Art Count", selection: $manager.countFilter) {
                            ForEach(ArtCountFilter.allCases) { count in
                                Text(count.shortLabel).tag(count)
                            }
                        }
                        .pickerStyle(.segmented)
                        Text("Pick a number (like 3) to keep only the largest pieces and push small background items aside.")
                            .font(GalleryTheme.body(12, weight: .regular))
                            .foregroundStyle(GalleryTheme.inkSecondary)
                    }
                    .padding(.vertical, 4)

                    Toggle("Show Measurements", isOn: $manager.showMeasurements)
                    Toggle("Nail & Level Guide", isOn: $manager.showHangGuide)

                    if manager.showHangGuide {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Artwork Fixing Type")
                                .font(GalleryTheme.body(13, weight: .semibold))
                            Picker("Artwork Fixing", selection: $manager.hangingHardware) {
                                ForEach(ArtHangingHardware.allCases) { hw in
                                    Text(hw.rawValue).tag(hw)
                                }
                            }
                            .pickerStyle(.segmented)

                            HStack {
                                Text("Drop Below Top Edge")
                                    .font(GalleryTheme.body(13, weight: .medium))
                                Spacer()
                                Text(manager.unit.formatLength(manager.nailDropFromTopMeters))
                                    .font(GalleryTheme.metric(13, weight: .bold))
                                    .foregroundStyle(GalleryTheme.accent)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(manager.nailDropFromTopMeters) },
                                    set: { manager.nailDropFromTopMeters = Float($0) }
                                ),
                                in: 0.0127...0.2032,
                                step: 0.00635
                            )
                            .tint(GalleryTheme.accent)

                            Text(manager.hangingHardware.helperNote)
                                .font(GalleryTheme.body(11, weight: .regular))
                                .foregroundStyle(GalleryTheme.inkSecondary)
                        }
                        .padding(.vertical, 4)
                    }

                    Toggle("Freeze Frame", isOn: $manager.isFrozen)

                    Picker("Units", selection: $manager.unit) {
                        ForEach(ArtMeasurementUnit.allCases) { unit in
                            Text(unit.rawValue).tag(unit)
                        }
                    }

                    Picker("Label Position (Swapped Art)", selection: $manager.labelPlacement) {
                        ForEach(ArtLabelPlacement.allCases) { pos in
                            Text(pos.rawValue).tag(pos)
                        }
                    }

                    if manager.dismissedCount > 0 {
                        Button("Reset \(manager.dismissedCount) Hidden Detection(s)") {
                            manager.resetDismissed()
                        }
                        .foregroundStyle(GalleryTheme.accent)
                    }
                } header: {
                    Text("Detection & Display")
                        .font(GalleryTheme.body(12, weight: .semibold))
                }

                if let sel = manager.selectedArtwork {
                    Section {
                        Picker("Frame Style", selection: Binding(
                            get: { sel.frameStyle },
                            set: { manager.updateSelectedStyle($0) }
                        )) {
                            ForEach(ArtFrameStyle.allCases) { style in
                                Text(style.rawValue).tag(style)
                            }
                        }

                        Picker("Canvas Size", selection: Binding(
                            get: { sel.sizePreset },
                            set: { manager.updateSelectedSizePreset($0) }
                        )) {
                            ForEach(StandardCanvasSize.allCases) { preset in
                                Text(preset.rawValue).tag(preset)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Scale")
                                Spacer()
                                Text("\(Int((sel.scaleMultiplier * 100).rounded()))%")
                                    .font(GalleryTheme.metric(14, weight: .semibold))
                                    .foregroundStyle(GalleryTheme.accent)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(sel.scaleMultiplier) },
                                    set: { manager.updateSelectedScale(Float($0)) }
                                ),
                                in: 0.50...1.50,
                                step: 0.05
                            )
                            .tint(GalleryTheme.accent)
                        }

                        Toggle("Lock Frame Position", isOn: Binding(
                            get: { sel.isLocked },
                            set: { _ in manager.toggleLockSelected() }
                        ))

                        if sel.hasReplacementArt || sel.isPinnedByUser {
                            Button(sel.hasReplacementArt ? "Remove Photo from \(sel.indexLabel)" : "Remove Pin", role: .destructive) {
                                manager.removeReplacementArt(for: sel.id)
                            }
                        }
                    } header: {
                        Text("\(sel.indexLabel) (\(manager.unit.formatDimensions(width: sel.displayWidthMeters, height: sel.displayHeightMeters)))")
                            .font(GalleryTheme.body(12, weight: .semibold))
                    }
                }

                Section {
                    ForEach(GalleryWallLayoutTemplate.allCases) { template in
                        Button {
                            manager.applyWallLayoutTemplate(template)
                            showCustomizeSheet = false
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(template.rawValue)
                                        .font(GalleryTheme.body(14, weight: .semibold))
                                        .foregroundStyle(GalleryTheme.ink)
                                    Text(template.subtitle)
                                        .font(GalleryTheme.body(12, weight: .regular))
                                        .foregroundStyle(GalleryTheme.inkSecondary)
                                }
                                Spacer()
                                Image(systemName: "square.grid.2x2")
                                    .foregroundStyle(GalleryTheme.accent)
                            }
                        }
                    }
                } header: {
                    Text("1-Tap Gallery Wall Layouts")
                        .font(GalleryTheme.body(12, weight: .semibold))
                }

                Section {
                    ForEach(manager.groups) { group in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(group.name)
                                    .font(GalleryTheme.body(14, weight: .semibold))
                                Text("\(group.photos.count)/5 photos")
                                    .font(GalleryTheme.metric(12, weight: .regular))
                                    .foregroundStyle(GalleryTheme.inkSecondary)
                            }
                            Spacer()
                            Button("Rename") {
                                renamingGroupIndex = group.index
                                renameGroupText = group.name
                                showCustomizeSheet = false
                            }
                            .font(GalleryTheme.body(13, weight: .semibold))
                            .foregroundStyle(GalleryTheme.accent)

                            if !group.isEmpty {
                                Button("Clear", role: .destructive) {
                                    manager.clearGroup(group.index)
                                }
                                .font(GalleryTheme.body(13, weight: .semibold))
                                .padding(.leading, 8)
                            }
                        }
                    }
                } header: {
                    Text("Saved Photo Groups")
                        .font(GalleryTheme.body(12, weight: .semibold))
                } footer: {
                    Text("Tip: Long-press any group pill at the bottom of the camera screen to rename it.")
                        .font(GalleryTheme.body(11, weight: .regular))
                }

                Section("Wall Summary & Export") {
                    Button {
                        UIPasteboard.general.string = manager.wallSizeSummaryText()
                        showCustomizeSheet = false
                    } label: {
                        Label("Copy Measured Sizes", systemImage: "doc.on.doc")
                    }

                    Button {
                        if let img = manager.captureSnapshotImage() {
                            showCustomizeSheet = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                shareImageItem = IdentifiableImage(image: img)
                            }
                        }
                    } label: {
                        Label("Share Wall Preview Image", systemImage: "square.and.arrow.up")
                    }

                    if manager.beforeWallPhoto != nil {
                        Button {
                            if let collage = manager.captureBeforeAfterCollage() {
                                showCustomizeSheet = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                    shareImageItem = IdentifiableImage(image: collage)
                                }
                            }
                        } label: {
                            Label("Share Before / After Collage", systemImage: "rectangle.split.2x1")
                        }
                    }

                    Button {
                        manager.captureBeforePhotoManually()
                    } label: {
                        Label("Retake Bare Wall 'Before' Shot", systemImage: "camera.viewfinder")
                    }

                    if manager.activeSwappedOrPinnedCount > 0 {
                        Button("Clear All Placed Art & Pins", role: .destructive) {
                            manager.clearAllReplacements()
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(GalleryTheme.canvas)
            .navigationTitle("Wall Art Studio")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { showCustomizeSheet = false }
                        .font(GalleryTheme.body(14, weight: .semibold))
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func normalizedPoint(_ pt: CGPoint, in size: CGSize) -> SIMD2<Float> {
        let nx = max(0.0, min(1.0, Float(pt.x / max(CGFloat(1.0), size.width))))
        let ny = max(0.0, min(1.0, Float(pt.y / max(CGFloat(1.0), size.height))))
        return SIMD2<Float>(nx, ny)
    }
}

private struct IdentifiableImage: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct ShareActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

// MARK: - ARSCNView Wrapper

private struct WallArtARViewRepresentable: UIViewRepresentable {
    let manager: WallArtStudioManager

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = manager.arSession
        view.automaticallyUpdatesLighting = true
        view.rendersMotionBlur = false
        manager.attachSceneView(view)
        return view
    }

    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}
