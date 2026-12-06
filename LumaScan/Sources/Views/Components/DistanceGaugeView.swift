import SwiftUI

struct DistanceGaugeView: View {
    let distanceMeters: Float?
    let status: DistanceCoachingStatus

    var body: some View {
        VStack(spacing: 6) {
            Text(distanceLabel)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(statusColor)

            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.12))
                    .frame(width: 6, height: 92)

                // Optimal zone tick
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.green.opacity(0.35))
                    .frame(width: 6, height: 42)
                    .offset(y: -24)

                RoundedRectangle(cornerRadius: 2)
                    .fill(statusColor)
                    .frame(width: 14, height: 4)
                    .offset(y: -indicatorOffset)
            }
            .frame(height: 92)

            Text(statusText)
                .font(.system(size: 8, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.75))
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 8)
        .background(Color.black.opacity(0.72))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.white.opacity(0.14), lineWidth: 0.5)
        )
    }

    private var distanceLabel: String {
        guard let d = distanceMeters else { return "--.-m" }
        return String(format: "%.2fm", d)
    }

    private var statusText: String {
        switch status {
        case .tooClose: return "BACK"
        case .optimal: return "IDEAL"
        case .tooFar: return "NEAR"
        case .unknown: return "AIM"
        }
    }

    private var statusColor: Color {
        switch status {
        case .optimal: return Color.green
        case .tooClose, .tooFar: return Color(red: 0.96, green: 0.72, blue: 0.18)
        case .unknown: return Color.white.opacity(0.55)
        }
    }

    private var indicatorOffset: CGFloat {
        guard let d = distanceMeters else { return 44 }
        let clamped = min(3.2, max(0.2, d))
        let normalized = (clamped - 0.2) / 3.0
        return CGFloat(normalized) * 84.0
    }
}
