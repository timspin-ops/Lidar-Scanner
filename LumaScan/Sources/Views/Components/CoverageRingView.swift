import SwiftUI

struct CoverageRingView: View {
    let sectorCoverage: [Float]
    let elevationCoverage: [Float]
    let overallCoverage: Float

    private let amber = Color(red: 0.96, green: 0.72, blue: 0.18)

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.12), lineWidth: 4.5)
                    .frame(width: 68, height: 68)

                ForEach(0..<12, id: \.self) { index in
                    let startDeg = Double(index) * 30.0 - 90.0 + 3.0
                    let endDeg = Double(index + 1) * 30.0 - 90.0 - 3.0
                    let cov = index < sectorCoverage.count ? CGFloat(sectorCoverage[index]) : 0

                    Circle()
                        .trim(from: CGFloat(startDeg + 90) / 360.0, to: CGFloat(endDeg + 90) / 360.0)
                        .stroke(sectorColor(cov), style: StrokeStyle(lineWidth: 4.5, lineCap: .butt))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 68, height: 68)
                }

                VStack(spacing: 1) {
                    Text("\(Int((overallCoverage * 100).rounded()))%")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                    Text("360°")
                        .font(.system(size: 8, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            HStack(spacing: 4) {
                elevationPill(label: "L", value: elevationCoverage.indices.contains(0) ? elevationCoverage[0] : 0)
                elevationPill(label: "M", value: elevationCoverage.indices.contains(1) ? elevationCoverage[1] : 0)
                elevationPill(label: "H", value: elevationCoverage.indices.contains(2) ? elevationCoverage[2] : 0)
            }
        }
        .padding(9)
        .background(Color.black.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        )
    }

    private func sectorColor(_ cov: CGFloat) -> Color {
        if cov >= 0.65 { return Color.green }
        if cov >= 0.28 { return amber }
        return Color.white.opacity(0.16)
    }

    private func elevationPill(label: String, value: Float) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(value > 0.35 ? .black : .white.opacity(0.55))
            .frame(width: 18, height: 14)
            .background(value > 0.35 ? Color.white : Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
