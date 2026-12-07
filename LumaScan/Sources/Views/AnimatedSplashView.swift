import SwiftUI
import simd

/// 3.4-second 3D LiDAR point-cloud laser sweep launch animation.
struct AnimatedSplashView: View {
    let onFinished: () -> Void

    @State private var startDate = Date()
    @State private var elapsed: Double = 0
    @State private var didComplete = false

    private let cloudPoints: [SIMD3<Float>]
    private let meshEdges: [(Int, Int)]

    init(onFinished: @escaping () -> Void) {
        self.onFinished = onFinished

        // Deterministic Fibonacci sphere + plinth ring for clean 3D LiDAR point cloud geometry
        var pts: [SIMD3<Float>] = []
        let sphereCount = 220
        let goldenAngle = Float.pi * (3.0 - sqrt(5.0))
        for i in 0..<sphereCount {
            let y = 1.0 - (Float(i) / Float(sphereCount - 1)) * 2.0
            let r = sqrt(max(0, 1.0 - y * y))
            let theta = goldenAngle * Float(i)
            let radial = 0.72 + 0.08 * sin(theta * 3.0) * cos(y * 3.0)
            pts.append(SIMD3<Float>(cos(theta) * r * radial, y * radial, sin(theta) * r * radial))
        }
        // Concentric floor reference rings
        for ringIdx in 1...2 {
            let rr: Float = ringIdx == 1 ? 1.05 : 1.38
            let count = ringIdx == 1 ? 48 : 64
            for k in 0..<count {
                let a = (Float(k) / Float(count)) * Float.pi * 2.0
                pts.append(SIMD3<Float>(cos(a) * rr, -0.88, sin(a) * rr))
            }
        }
        self.cloudPoints = pts

        var edges: [(Int, Int)] = []
        for i in 0..<sphereCount {
            for j in (i + 1)..<sphereCount {
                if simd_distance(pts[i], pts[j]) < 0.29 {
                    edges.append((i, j))
                }
            }
        }
        self.meshEdges = edges
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.animation) { timeline in
                let t = timeline.date.timeIntervalSince(startDate)
                splashCanvas(time: t)
            }

            VStack(spacing: 10) {
                Spacer()

                VStack(spacing: 6) {
                    Text("LUMASCAN")
                        .font(.system(size: 30, weight: .bold, design: .monospaced))
                        .tracking(6)
                        .foregroundStyle(.white)
                        .opacity(min(1.0, elapsed / 0.6))

                    Text("3D LIDAR RECONSTRUCTION")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .tracking(2.5)
                        .foregroundStyle(.white.opacity(0.55))
                        .opacity(min(1.0, max(0, (elapsed - 0.35) / 0.6)))
                }

                telemetryStrip
                    .padding(.top, 10)
                    .padding(.bottom, 54)
            }
        }
        .task {
            startDate = Date()
            while !didComplete && elapsed < 3.4 {
                try? await Task.sleep(nanoseconds: 50_000_000)
                elapsed = Date().timeIntervalSince(startDate)
            }
            if !didComplete {
                didComplete = true
                onFinished()
            }
        }
        .onTapGesture {
            if elapsed > 1.2 && !didComplete {
                didComplete = true
                onFinished()
            }
        }
    }

    private func splashCanvas(time t: Double) -> some View {
        Canvas { context, size in
            let cx = size.width / 2
            let cy = size.height * 0.43
            let scale = min(size.width, size.height) * 0.25

            let angleY = Float(t) * 0.75
            let angleX: Float = 0.28
            let cosY = cos(angleY), sinY = sin(angleY)
            let cosX = cos(angleX), sinX = sin(angleX)

            // Laser sweep travels vertically from y = -1.1 to +1.1 during 0.0 -> 2.1s
            let sweepProgress = Float(min(1.0, max(0.0, t / 2.1)))
            let sweepY: Float = -1.15 + sweepProgress * 2.35
            let meshFade = Double(min(1.0, max(0.0, (t - 1.25) / 1.1)))

            var projected: [(pt: CGPoint, z: Float, worldY: Float)] = []
            projected.reserveCapacity(cloudPoints.count)

            for p in cloudPoints {
                // Rotate Y then X
                let rx = p.x * cosY + p.z * sinY
                let rz = -p.x * sinY + p.z * cosY
                let ry = p.y * cosX - rz * sinX
                let rz2 = p.y * sinX + rz * cosX

                let perspective = Float(scale) / (2.7 - rz2)
                let sx = cx + CGFloat(rx * perspective)
                let sy = cy - CGFloat(ry * perspective)
                projected.append((CGPoint(x: sx, y: sy), rz2, p.y))
            }

            // Draw triangulated wireframe mesh emerging behind the laser sweep
            if meshFade > 0.01 {
                var wire = Path()
                for (a, b) in meshEdges {
                    let midY = (cloudPoints[a].y + cloudPoints[b].y) * 0.5
                    if midY <= sweepY + 0.08 {
                        wire.move(to: projected[a].pt)
                        wire.addLine(to: projected[b].pt)
                    }
                }
                context.stroke(
                    wire,
                    with: .color(Color(red: 0.22, green: 0.78, blue: 0.96).opacity(0.24 * meshFade)),
                    lineWidth: 0.75
                )
            }

            // Horizontal LiDAR laser beam plane
            if sweepProgress < 0.99 {
                let beamScreenY = cy - CGFloat(sweepY * Float(scale) / 2.7)
                var beam = Path()
                beam.move(to: CGPoint(x: cx - CGFloat(scale) * 1.4, y: beamScreenY))
                beam.addLine(to: CGPoint(x: cx + CGFloat(scale) * 1.4, y: beamScreenY))
                context.stroke(beam, with: .color(Color(red: 0.98, green: 0.72, blue: 0.18).opacity(0.65)), lineWidth: 1.5)
            }

            // Draw projected 3D points colored by laser sweep progress
            for item in projected {
                let distToBeam = abs(item.worldY - sweepY)
                let depthNorm = Double(min(1.0, max(0.2, (item.z + 1.4) / 2.8)))
                let color: Color
                let dotR: CGFloat

                if distToBeam < 0.14 && sweepProgress < 0.98 {
                    color = Color(red: 0.98, green: 0.76, blue: 0.22)
                    dotR = 2.6
                } else if item.worldY <= sweepY {
                    color = Color.white.opacity(0.85 * depthNorm)
                    dotR = 1.9
                } else {
                    color = Color(red: 0.14, green: 0.45, blue: 0.96).opacity(0.32 * depthNorm)
                    dotR = 1.5
                }

                let rect = CGRect(x: item.pt.x - dotR, y: item.pt.y - dotR, width: dotR * 2, height: dotR * 2)
                context.fill(Path(ellipseIn: rect), with: .color(color))
            }
        }
    }

    private var telemetryStrip: some View {
        let pct = Int(min(100.0, (elapsed / 2.8) * 100.0))
        let ptsCount = Int(min(42_800.0, (elapsed / 2.7) * 42_800.0))

        return HStack(spacing: 12) {
            Circle()
                .fill(pct >= 100 ? Color.green : Color(red: 0.96, green: 0.72, blue: 0.18))
                .frame(width: 6, height: 6)
            Text("VOXELS \(ptsCount)")
                .frame(width: 112, alignment: .leading)
            Text("·")
            Text(pct >= 100 ? "LIDAR READY" : "CALIBRATING \(pct)%")
                .frame(width: 118, alignment: .leading)
        }
        .font(.system(size: 10, weight: .bold, design: .monospaced))
        .foregroundStyle(.white.opacity(0.68))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Color(red: 0.08, green: 0.08, blue: 0.09))
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
    }
}
