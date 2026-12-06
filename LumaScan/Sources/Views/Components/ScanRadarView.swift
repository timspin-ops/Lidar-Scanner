import SwiftUI
import simd

/// Compact top-down 2D footprint radar showing scanned TSDF geometry and live camera frustum.
struct ScanRadarView: View {
    let points: [SIMD2<Float>]
    let cameraPos: SIMD2<Float>
    let cameraYaw: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(red: 0.96, green: 0.72, blue: 0.18))
                    .frame(width: 5, height: 5)
                Text("RADAR")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.65))
            }

            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let scale: CGFloat = 14.0 // ~5.5m view radius across 84pt box

                // Subtle crosshair grid
                var cross = Path()
                cross.move(to: CGPoint(x: center.x, y: 4))
                cross.addLine(to: CGPoint(x: center.x, y: size.height - 4))
                cross.move(to: CGPoint(x: 4, y: center.y))
                cross.addLine(to: CGPoint(x: size.width - 4, y: center.y))
                context.stroke(cross, with: .color(.white.opacity(0.08)), lineWidth: 0.5)

                // Scanned footprint dots relative to camera position & heading
                let cosY = cos(cameraYaw)
                let sinY = sin(cameraYaw)
                for p in points {
                    let dx = p.x - cameraPos.x
                    let dz = p.y - cameraPos.y
                    // Rotate into camera-up space
                    let rx = dx * cosY + dz * sinY
                    let rz = -dx * sinY + dz * cosY
                    let sx = center.x + CGFloat(rx) * scale
                    let sy = center.y + CGFloat(rz) * scale
                    if sx >= 2, sx <= size.width - 2, sy >= 2, sy <= size.height - 2 {
                        let rect = CGRect(x: sx - 1.1, y: sy - 1.1, width: 2.2, height: 2.2)
                        context.fill(Path(ellipseIn: rect), with: .color(Color(red: 0.22, green: 0.78, blue: 0.96).opacity(0.78)))
                    }
                }

                // Forward field-of-view cone pointing upward
                var cone = Path()
                cone.move(to: center)
                cone.addLine(to: CGPoint(x: center.x - 16, y: center.y - 28))
                cone.addLine(to: CGPoint(x: center.x + 16, y: center.y - 28))
                cone.closeSubpath()
                context.fill(cone, with: .color(Color(red: 0.96, green: 0.72, blue: 0.18).opacity(0.18)))

                // Camera marker dot
                let camDot = CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6)
                context.fill(Path(ellipseIn: camDot), with: .color(Color(red: 0.96, green: 0.72, blue: 0.18)))
            }
            .frame(width: 82, height: 82)
        }
        .padding(8)
        .background(Color.black.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        )
    }
}
