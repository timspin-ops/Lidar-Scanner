import SwiftUI

struct CoverageRingView: View {
    let sectorCoverage: [Float]
    let elevationCoverage: [Float]
    let overallCoverage: Float

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 6)
                    .frame(width: 74, height: 74)

                ForEach(0..<12, id: \.self) { index in
                    let startDeg = Double(index) * 30.0 - 90.0 + 2.5
                    let endDeg = Double(index + 1) * 30.0 - 90.0 - 2.5
                    let cov = index < sectorCoverage.count ? CGFloat(sectorCoverage[index]) : 0

                    Circle()
                        .trim(from: CGFloat(startDeg + 90) / 360.0, to: CGFloat(endDeg + 90) / 360.0)
                        .stroke(sectorColor(cov), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 74, height: 74)
                }

                VStack(spacing: 1) {
                    Text("\(Int((overallCoverage * 100).rounded()))%")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("360°")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.65))
                }
            }

            // Low / Mid / High angle indicators
            HStack(spacing: 4) {
                elevationPill(label: "Low", value: elevationCoverage.indices.contains(0) ? elevationCoverage[0] : 0)
                elevationPill(label: "Mid", value: elevationCoverage.indices.contains(1) ? elevationCoverage[1] : 0)
                elevationPill(label: "Top", value: elevationCoverage.indices.contains(2) ? elevationCoverage[2] : 0)
            }
        }
        .padding(10)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private func sectorColor(_ cov: CGFloat) -> Color {
        if cov >= 0.70 { return Color(red: 0.18, green: 0.92, blue: 0.68) }
        if cov >= 0.30 { return Color.yellow }
        return Color.white.opacity(0.18)
    }

    private func elevationPill(label: String, value: Float) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(value > 0.35 ? .black : .white.opacity(0.7))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(value > 0.35 ? Color.mint : Color.white.opacity(0.12))
            .clipShape(Capsule())
    }
}
