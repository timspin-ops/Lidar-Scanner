import ARKit
import PhotosUI
import SceneKit
import SwiftUI
import UIKit

struct WallArtStudioView: View {
    @StateObject private var manager = WallArtStudioManager()
    let onClose: () -> Void

    @State private var swapPhotoItem: PhotosPickerItem?
    @State private var newArtPhotoItem: PhotosPickerItem?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                WallArtARViewRepresentable(manager: manager)
                    .ignoresSafeArea()
                    .onAppear { manager.updateViewportSize(geo.size) }
                    .onChange(of: geo.size) { _, newSize in
                        manager.updateViewportSize(newSize)
                    }

                // Multi-artwork bracket & dimension overlay (simultaneous on all wall paintings)
                if !manager.hideOverlays {
                    artworkOverlayCanvas
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // Interactive tap layer to select any detected painting on screen
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        SpatialTapGesture()
                            .onEnded { value in
                                let nx = Float(value.location.x / max(1, geo.size.width))
                                let ny = Float(value.location.y / max(1, geo.size.height))
                                manager.selectArtwork(at: SIMD2<Float>(nx, ny))
                            }
                    )

                VStack(spacing: 10) {
                    topHUD
                    statusPill

                    if manager.snapshotSavedToast {
                        Text("SAVED WALL PREVIEW TO PHOTOS")
                            .font(.system(size: 11, weight: .black, design: .monospaced))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Color.mint)
                            .clipShape(Capsule())
                            .transition(.opacity)
                    }

                    Spacer()
                    bottomStudioConsole
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
        }
        .preferredColorScheme(.dark)
        .onAppear { manager.start() }
        .onDisappear { manager.stop() }
        .onChange(of: swapPhotoItem) { _, item in
            guard let item, let targetID = manager.selectedArtworkID else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    await MainActor.run {
                        manager.applyReplacementPhoto(img, to: targetID)
                        swapPhotoItem = nil
                    }
                }
            }
        }
        .onChange(of: newArtPhotoItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    await MainActor.run {
                        manager.placeNewArtOnWall(image: img)
                        newArtPhotoItem = nil
                    }
                }
            }
        }
    }

    // MARK: - Full-Screen Multi-Painting Dimension & Corner Bracket Canvas

    private var artworkOverlayCanvas: some View {
        Canvas { context, size in
            let u = manager.unit

            for art in manager.artworks where art.screenCorners.count == 4 {
                let isSelected = (art.id == manager.selectedArtworkID)
                let pts = art.screenCorners.map {
                    CGPoint(x: CGFloat($0.x) * size.width, y: CGFloat($0.y) * size.height)
                }

                let frameColor: Color
                if isSelected {
                    frameColor = Color(red: 1.0, green: 0.78, blue: 0.22)
                } else if art.hasReplacementArt {
                    frameColor = .mint
                } else {
                    frameColor = .cyan
                }

                var poly = Path()
                poly.move(to: pts[0])
                for i in 1..<pts.count { poly.addLine(to: pts[i]) }
                poly.closeSubpath()

                if !art.hasReplacementArt {
                    context.fill(poly, with: .color(frameColor.opacity(isSelected ? 0.14 : 0.06)))
                }
                context.stroke(poly, with: .color(frameColor.opacity(isSelected ? 0.95 : 0.65)), lineWidth: isSelected ? 2.4 : 1.6)

                // Gallery L-corner brackets on all 4 corners
                drawCornerBrackets(in: &context, pts: pts, color: frameColor, armRatio: 0.18, lineWidth: isSelected ? 3.2 : 2.2)

                // Superimposed crisp dimension badge centered cleanly on the painting
                let cx = 0.25 * (pts[0].x + pts[1].x + pts[2].x + pts[3].x)
                let cy = 0.25 * (pts[0].y + pts[1].y + pts[2].y + pts[3].y)
                let dimText = u.formatDimensions(width: art.displayWidthMeters, height: art.displayHeightMeters)
                let subTag = art.hasReplacementArt ? "\(art.indexLabel) · VIRTUAL" : art.indexLabel

                drawArtBadgePill(
                    in: &context,
                    title: subTag,
                    dimensions: dimText,
                    area: u.formatArea(art.displayAreaSqMeters),
                    at: CGPoint(x: max(84, min(size.width - 84, cx)), y: max(120, min(size.height - 210, cy))),
                    accentColor: frameColor,
                    isSelected: isSelected
                )
            }

            // Subtle center aiming dot for "Place New Art" on empty wall space
            let center = CGPoint(x: size.width * 0.5, y: size.height * 0.48)
            context.stroke(
                Path(ellipseIn: CGRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)),
                with: .color(.white.opacity(0.42)),
                lineWidth: 1.2
            )
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)),
                with: .color(.white.opacity(0.75))
            )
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

    private func drawArtBadgePill(
        in context: inout GraphicsContext,
        title: String,
        dimensions: String,
        area: String,
        at point: CGPoint,
        accentColor: Color,
        isSelected: Bool
    ) {
        let titleRes = context.resolve(
            Text(title)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(accentColor)
        )
        let dimRes = context.resolve(
            Text(dimensions)
                .font(.system(size: isSelected ? 16 : 14, weight: .black, design: .monospaced))
                .foregroundColor(.white)
        )
        let areaRes = context.resolve(
            Text(area)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.72))
        )

        let dimSize = dimRes.measure(in: CGSize(width: 280, height: 40))
        let w = max(dimSize.width + 20, 118)
        let h: CGFloat = 52
        let rect = CGRect(x: point.x - w * 0.5, y: point.y - h * 0.5, width: w, height: h)
        let bg = Path(roundedRect: rect, cornerRadius: 9)

        context.fill(bg, with: .color(Color.black.opacity(0.84)))
        context.stroke(bg, with: .color(accentColor.opacity(isSelected ? 0.95 : 0.65)), lineWidth: isSelected ? 1.6 : 1.0)
        context.draw(titleRes, at: CGPoint(x: point.x, y: rect.minY + 11))
        context.draw(dimRes, at: CGPoint(x: point.x, y: rect.midY + 2))
        context.draw(areaRes, at: CGPoint(x: point.x, y: rect.maxY - 9))
    }

    // MARK: - Top HUD

    private var topHUD: some View {
        HStack(spacing: 8) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.black.opacity(0.76))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.6))
            }

            HStack(spacing: 6) {
                Image(systemName: "photo.artframe")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.22))
                Text("WALL ART")
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundStyle(.white)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.76))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color(red: 1.0, green: 0.78, blue: 0.22).opacity(0.45), lineWidth: 0.8))

            Spacer()

            // Unit cycler (in -> cm -> ft/in)
            Button {
                let all = ArtMeasurementUnit.allCases
                if let idx = all.firstIndex(of: manager.unit) {
                    manager.unit = all[(idx + 1) % all.count]
                }
            } label: {
                Text(manager.unit.shortLabel.uppercased())
                    .font(.system(size: 11, weight: .black, design: .monospaced))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color(red: 1.0, green: 0.78, blue: 0.22))
                    .clipShape(Capsule())
            }

            // Toggle labels visibility to inspect replacement art cleanly
            Button {
                manager.hideOverlays.toggle()
            } label: {
                Image(systemName: manager.hideOverlays ? "eye.slash.fill" : "eye.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(manager.hideOverlays ? .black : .white)
                    .frame(width: 36, height: 36)
                    .background(manager.hideOverlays ? Color.mint : Color.black.opacity(0.76))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.6))
            }
            .accessibilityLabel("Toggle Measurement Labels")

            // Snapshot preview to Photos
            Button {
                manager.saveWallSnapshot()
            } label: {
                Image(systemName: "camera.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.black.opacity(0.76))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.6))
            }
            .accessibilityLabel("Save Snapshot to Photos")

            // Freeze / Live toggle
            Button {
                manager.isFrozen.toggle()
            } label: {
                Image(systemName: manager.isFrozen ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(manager.isFrozen ? .black : .white)
                    .frame(width: 36, height: 36)
                    .background(manager.isFrozen ? Color.orange : Color.black.opacity(0.76))
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.2), lineWidth: 0.6))
            }
        }
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(manager.artworks.isEmpty ? Color.orange : Color.mint)
                .frame(width: 6, height: 6)
            Text(manager.isFrozen ? "FROZEN · LOCKED ON WALL" : manager.trackingMessage.uppercased())
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 5)
        .background(Color.black.opacity(0.75))
        .clipShape(Capsule())
    }

    // MARK: - Bottom Wall Art Studio Console

    private var bottomStudioConsole: some View {
        let selected = manager.selectedArtwork
        let u = manager.unit

        return VStack(spacing: 10) {
            // Selected artwork telemetry strip
            HStack {
                if let selected {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(selected.indexLabel) SELECTED\(selected.hasReplacementArt ? " · VIRTUAL ART" : "")")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.22))
                        Text("\(u.formatDimensions(width: selected.displayWidthMeters, height: selected.displayHeightMeters))  ·  \(u.formatArea(selected.displayAreaSqMeters))")
                            .font(.system(size: 15, weight: .black, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("GALLERY SCANNER")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.65))
                        Text("\(manager.artworks.count) PAINTINGS IN VIEW")
                            .font(.system(size: 14, weight: .black, design: .monospaced))
                            .foregroundStyle(.white)
                    }
                }

                Spacer()

                if manager.artworks.contains(where: \.hasReplacementArt) {
                    Button("Clear Art") {
                        manager.clearAllReplacements()
                    }
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
                }
            }

            // Frame style, standard canvas preset, & scale adjustments when a virtual painting is active
            if let selected, selected.hasReplacementArt {
                VStack(spacing: 8) {
                    Picker("Frame Style", selection: Binding(
                        get: { selected.frameStyle },
                        set: { manager.updateSelectedStyle($0) }
                    )) {
                        ForEach(ArtFrameStyle.allCases) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(StandardCanvasSize.allCases) { preset in
                                let active = selected.sizePreset == preset
                                Button {
                                    manager.updateSelectedSizePreset(preset)
                                } label: {
                                    Text(preset.rawValue)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(active ? .black : .white)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(active ? Color.mint : Color.white.opacity(0.11))
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Text("SCALE")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.7))
                        Slider(
                            value: Binding(
                                get: { Double(selected.scaleMultiplier) },
                                set: { manager.updateSelectedScale(Float($0)) }
                            ),
                            in: 0.5...1.5,
                            step: 0.05
                        )
                        .tint(.mint)
                        Text("\(Int((selected.scaleMultiplier * 100).rounded()))%")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .foregroundStyle(.mint)
                            .frame(width: 42, alignment: .trailing)
                    }
                }
            }

            // Primary PhotosPicker actions
            HStack(spacing: 8) {
                if let selected {
                    PhotosPicker(selection: $swapPhotoItem, matching: .images) {
                        Label("Swap Selected Art", systemImage: "photo.on.rectangle.angled")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(Color(red: 1.0, green: 0.78, blue: 0.22))
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }

                    if selected.hasReplacementArt {
                        Button {
                            manager.removeReplacementArt(for: selected.id)
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(Color.white.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 11))
                        }
                    }
                }

                PhotosPicker(selection: $newArtPhotoItem, matching: .images) {
                    Label(selected == nil ? "Hang New Art from Photos" : "New", systemImage: "plus.rectangle.on.rectangle")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.black)
                        .frame(maxWidth: selected == nil ? .infinity : nil)
                        .padding(.horizontal, selected == nil ? 0 : 14)
                        .frame(height: 44)
                        .background(Color.mint)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
            }
        }
        .padding(12)
        .background(Color(red: 0.055, green: 0.055, blue: 0.075).opacity(0.93))
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color(red: 1.0, green: 0.78, blue: 0.22).opacity(0.32), lineWidth: 0.8)
        )
    }
}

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
