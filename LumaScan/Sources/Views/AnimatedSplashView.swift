import SwiftUI

/// 1.65s Light Gallery triptych reveal splash for Wallwright.
struct AnimatedSplashView: View {
    let onFinished: () -> Void

    @State private var frameReveal: CGFloat = 0
    @State private var detailOpacity: Double = 0
    @State private var wordmarkOpacity: Double = 0
    @State private var didComplete = false

    var body: some View {
        ZStack {
            GalleryTheme.canvas.ignoresSafeArea()

            VStack(spacing: 30) {
                Spacer()

                // Gallery Triptych Reveal
                ZStack {
                    // Subtle architectural hanging level line
                    Rectangle()
                        .fill(GalleryTheme.hairline.opacity(0.85))
                        .frame(width: 248, height: 1)
                        .scaleEffect(x: max(0.05, frameReveal), y: 1)
                        .opacity(detailOpacity)

                    HStack(alignment: .center, spacing: 14) {
                        // Left Gallery Frame
                        sideFrame
                            .scaleEffect(0.92 + 0.08 * frameReveal)
                            .opacity(Double(frameReveal))

                        // Center Hero Frame + Above Dimension Bracket
                        VStack(spacing: 8) {
                            dimensionBracket(label: "16\" × 20\"")
                                .opacity(detailOpacity)

                            ZStack {
                                RoundedRectangle(cornerRadius: 2)
                                    .fill(GalleryTheme.surface)
                                    .frame(width: 88, height: 114)
                                    .shadow(color: GalleryTheme.ink.opacity(0.08), radius: 10, y: 4)

                                RoundedRectangle(cornerRadius: 2)
                                    .stroke(GalleryTheme.ink, lineWidth: 2.0)
                                    .frame(width: 88, height: 114)

                                // Warm matte + terracotta abstract artwork
                                Rectangle()
                                    .fill(GalleryTheme.surfaceMuted)
                                    .frame(width: 72, height: 96)

                                LinearGradient(
                                    colors: [
                                        GalleryTheme.accent,
                                        GalleryTheme.accent.opacity(0.72),
                                        GalleryTheme.sage.opacity(0.65)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                .frame(width: 54, height: 74)
                                .scaleEffect(y: max(0.05, CGFloat(detailOpacity)))
                                .opacity(detailOpacity)
                            }
                            .scaleEffect(0.90 + 0.10 * frameReveal)
                            .opacity(Double(frameReveal))

                            Color.clear.frame(height: 12)
                        }

                        // Spacing Gap Tick + Right Gallery Frame
                        HStack(spacing: 6) {
                            gapIndicator(label: "3\"")
                                .opacity(detailOpacity)
                                .offset(x: -10)

                            sideFrame
                                .scaleEffect(0.92 + 0.08 * frameReveal)
                                .opacity(Double(frameReveal))
                        }
                        .padding(.leading, -10)
                    }
                }

                // Editorial Serif Title & Subtitle (Strictly 2-Font System)
                VStack(spacing: 6) {
                    Text("Wallwright")
                        .font(GalleryTheme.title(34, weight: .semibold))
                        .foregroundStyle(GalleryTheme.ink)

                    Text("Wall Art & True-Scale Measure")
                        .font(GalleryTheme.body(13, weight: .medium))
                        .foregroundStyle(GalleryTheme.inkSecondary)
                }
                .opacity(wordmarkOpacity)

                Spacer()
            }
            .padding(.horizontal, 24)
        }
        .task {
            withAnimation(.easeOut(duration: 0.55)) {
                frameReveal = 1.0
            }
            withAnimation(.easeOut(duration: 0.45).delay(0.22)) {
                detailOpacity = 1.0
            }
            withAnimation(.easeOut(duration: 0.45).delay(0.38)) {
                wordmarkOpacity = 1.0
            }
            try? await Task.sleep(nanoseconds: 1_650_000_000)
            finishIfNeeded()
        }
        .onTapGesture {
            if wordmarkOpacity > 0.35 {
                finishIfNeeded()
            }
        }
    }

    private var sideFrame: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2)
                .fill(GalleryTheme.surface)
                .frame(width: 56, height: 74)
                .shadow(color: GalleryTheme.ink.opacity(0.05), radius: 6, y: 2)

            RoundedRectangle(cornerRadius: 2)
                .stroke(GalleryTheme.ink.opacity(0.78), lineWidth: 1.4)
                .frame(width: 56, height: 74)

            Rectangle()
                .fill(GalleryTheme.surfaceMuted)
                .frame(width: 40, height: 56)
                .overlay {
                    Rectangle()
                        .stroke(GalleryTheme.hairline, lineWidth: 0.8)
                }
        }
    }

    private func dimensionBracket(label: String) -> some View {
        VStack(spacing: 3) {
            Text(label)
                .font(GalleryTheme.metric(11, weight: .bold))
                .foregroundStyle(GalleryTheme.accent)

            HStack(spacing: 0) {
                Rectangle().fill(GalleryTheme.accent).frame(width: 1, height: 5)
                Rectangle().fill(GalleryTheme.accent).frame(height: 1)
                Rectangle().fill(GalleryTheme.accent).frame(width: 1, height: 5)
            }
            .frame(width: 86)
        }
    }

    private func gapIndicator(label: String) -> some View {
        Text(label)
            .font(GalleryTheme.metric(10, weight: .semibold))
            .foregroundStyle(GalleryTheme.inkSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(GalleryTheme.surface)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(GalleryTheme.hairline, lineWidth: 0.8))
    }

    private func finishIfNeeded() {
        guard !didComplete else { return }
        didComplete = true
        onFinished()
    }
}
