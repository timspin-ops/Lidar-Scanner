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
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.white.opacity(0.14))
                    .frame(width: 10, height: 110)

                // Optimal zone band
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.mint.opacity(0.32))
                    .frame(width: 10, height: 50)
                    .offset(y: -30)

                Circle()
                    .fill(statusColor)
                    .frame(width: 14, height: 14)
                    .shadow(color: statusColor.opacity(0.7), radius: 5)
                    .offset(y: -indicatorOffset)
            }
            .frame(height: 110)

            Text(statusText)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 8)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    private var distanceLabel: String {
        guard let d = distanceMeters else { return "-- m" }
        return String(format: "%.2fm", d)
    }

    private var statusText: String {
        switch status {
        case .tooClose: return "BACK UP"
        case .optimal: return "IDEAL"
        case .tooFar: return "CLOSER"
        case .unknown: return "AIM"
        }
    }

    private var statusColor: Color {
        switch status {
        case .optimal: return Color(red: 0.20, green: 0.94, blue: 0.68)
        case .tooClose, .tooFar: return Color.orange
        case .unknown: return Color.white.opacity(0.6)
        }
    }

    private var indicatorOffset: CGFloat {
        guard let d = distanceMeters else { return 48 }
        let clamped = min(3.0, max(0.2, d))
        let normalized = (clamped - 0.2) / 2.8
        return CGFloat(normalized) * 96.0
    }
}
