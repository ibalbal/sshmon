import SwiftUI
import SSHMonShared

/// Single-metric Apple Watch Activity-style ring supporting mini (14pt) and detail large (46pt) variants (W2).
struct WatchRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let value: Double?
    var size: CGFloat = 46
    var lineWidth: CGFloat = 5.5
    var showValueLabel: Bool = false
    var stale: Bool = false
    var animateOnAppear: Bool = true
    var drawDelay: Double = 0

    #if os(watchOS)
    @State private var animatedFraction: CGFloat = 0
    @State private var showAttentionColor: Bool = false
    @State private var hasAppeared: Bool = false
    #endif

    private var targetFraction: CGFloat {
        guard let value, value.isFinite else { return 0 }
        return CGFloat(min(100, max(0, value)) / 100.0)
    }

    private var isAttentionValue: Bool {
        guard !stale, let value, value.isFinite else { return false }
        return value >= WatchHostHealth.attentionThreshold
    }

    private var strokeColor: Color {
        if stale || value == nil { return WatchPalette.secondary }
        #if os(watchOS)
        if isAttentionValue && showAttentionColor {
            return WatchPalette.warning
        }
        return WatchPalette.accent
        #else
        return isAttentionValue ? WatchPalette.warning : WatchPalette.accent
        #endif
    }

    private var displayedFraction: CGFloat {
        #if os(watchOS)
        if !animateOnAppear || reduceMotion {
            return targetFraction
        }
        return hasAppeared ? animatedFraction : 0
        #else
        return targetFraction
        #endif
    }

    var body: some View {
        let content = ZStack {
            Circle()
                .stroke(WatchPalette.track, lineWidth: lineWidth)

            Circle()
                .trim(from: 0, to: displayedFraction)
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .watchMotionAware(WatchMotion.value, value: strokeColor)

            if showValueLabel {
                Group {
                    if let value, value.isFinite {
                        Text("\(Int(value.rounded()))")
                            .contentTransition(.numericText(value: value))
                    } else {
                        Text("—")
                    }
                }
                .font(.system(.title3, design: .rounded).bold())
                .monospacedDigit()
                .minimumScaleFactor(0.65)
                .lineLimit(1)
                .foregroundStyle(stale ? WatchPalette.secondary : WatchPalette.text)
                .padding(.horizontal, lineWidth + 2)
            }
        }
        .frame(width: size, height: size)

        #if os(watchOS)
        content
            .onAppear {
                if !animateOnAppear || reduceMotion {
                    hasAppeared = true
                    animatedFraction = targetFraction
                    showAttentionColor = isAttentionValue
                    return
                }
                guard !hasAppeared else { return }
                hasAppeared = true
                animatedFraction = 0
                showAttentionColor = false
                withAnimation(WatchMotion.drawIn.delay(drawDelay)) {
                    animatedFraction = targetFraction
                }
                if isAttentionValue {
                    // Transition color to warning as the ring finishes drawing (Execution §2.3)
                    DispatchQueue.main.asyncAfter(deadline: .now() + drawDelay + 0.55) {
                        withAnimation(WatchMotion.value) {
                            showAttentionColor = true
                        }
                    }
                }
            }
            .onChange(of: targetFraction) { _, newFraction in
                let anim = WatchMotion.animation(for: .value, reduceMotion: reduceMotion)
                withAnimation(anim) {
                    animatedFraction = newFraction
                    showAttentionColor = isAttentionValue
                }
            }
            .onChange(of: stale) { _, _ in
                showAttentionColor = isAttentionValue
            }
        #else
        content
        #endif
    }
}

/// Three-segment Watch home overview ring (Normal / Attention / Offline) with staggered draw-in (W2).
struct WatchOverviewRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let normalCount: Int
    let attentionCount: Int
    let offlineCount: Int
    var size: CGFloat = 56
    var lineWidth: CGFloat = 6
    var animateOnAppear: Bool = true

    #if os(watchOS)
    @State private var seg1Progress: CGFloat = 0
    @State private var seg2Progress: CGFloat = 0
    @State private var seg3Progress: CGFloat = 0
    @State private var hasAppeared: Bool = false
    #endif

    private var totalCount: Int {
        max(0, normalCount + attentionCount + offlineCount)
    }

    private var onlineCount: Int {
        max(0, normalCount + attentionCount)
    }

    private var activeSegmentCount: Int {
        [normalCount, attentionCount, offlineCount].filter { $0 > 0 }.count
    }

    private var gapFraction: CGFloat {
        activeSegmentCount > 1 ? 0.035 : 0
    }

    private func segmentBounds(startCount: Int, count: Int) -> (start: CGFloat, end: CGFloat) {
        guard totalCount > 0, count > 0 else { return (0, 0) }
        let rawStart = CGFloat(startCount) / CGFloat(totalCount)
        let rawSpan = CGFloat(count) / CGFloat(totalCount)
        let trimmedSpan = max(0.015, rawSpan - gapFraction)
        return (rawStart, min(1.0, rawStart + trimmedSpan))
    }

    private var normalSeg: (start: CGFloat, end: CGFloat) {
        segmentBounds(startCount: 0, count: normalCount)
    }

    private var attentionSeg: (start: CGFloat, end: CGFloat) {
        segmentBounds(startCount: normalCount, count: attentionCount)
    }

    private var offlineSeg: (start: CGFloat, end: CGFloat) {
        segmentBounds(startCount: normalCount + attentionCount, count: offlineCount)
    }

    private func effectiveEnd(for seg: (start: CGFloat, end: CGFloat), progress: CGFloat) -> CGFloat {
        let p = (!animateOnAppear || reduceMotion) ? 1.0 : progress
        return seg.start + (seg.end - seg.start) * p
    }

    var body: some View {
        #if os(watchOS)
        let p1 = seg1Progress
        let p2 = seg2Progress
        let p3 = seg3Progress
        #else
        let p1: CGFloat = 1
        let p2: CGFloat = 1
        let p3: CGFloat = 1
        #endif

        let content = ZStack {
            Circle()
                .stroke(WatchPalette.track, lineWidth: lineWidth)

            if normalCount > 0 {
                Circle()
                    .trim(from: normalSeg.start, to: effectiveEnd(for: normalSeg, progress: p1))
                    .stroke(WatchPalette.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .watchMotionAware(WatchMotion.value, value: normalCount)
            }

            if attentionCount > 0 {
                Circle()
                    .trim(from: attentionSeg.start, to: effectiveEnd(for: attentionSeg, progress: p2))
                    .stroke(WatchPalette.warning, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .watchMotionAware(WatchMotion.value, value: attentionCount)
            }

            if offlineCount > 0 {
                Circle()
                    .trim(from: offlineSeg.start, to: effectiveEnd(for: offlineSeg, progress: p3))
                    .stroke(WatchPalette.critical, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .watchMotionAware(WatchMotion.value, value: offlineCount)
            }

            VStack(spacing: -1) {
                Text("\(onlineCount)/\(totalCount)")
                    .font(.system(.footnote, design: .rounded).bold())
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(WatchPalette.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text("在线")
                    .font(.system(.caption2, design: .rounded))
                    .foregroundStyle(WatchPalette.secondary)
            }
            .padding(.horizontal, lineWidth + 1)
        }
        .frame(width: size, height: size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("在线 \(onlineCount) 共 \(totalCount) 台，需关注 \(attentionCount) 台，离线 \(offlineCount) 台")

        #if os(watchOS)
        content
            .onAppear {
                if !animateOnAppear || reduceMotion {
                    hasAppeared = true
                    seg1Progress = 1
                    seg2Progress = 1
                    seg3Progress = 1
                    return
                }
                guard !hasAppeared else { return }
                hasAppeared = true
                withAnimation(WatchMotion.drawIn) {
                    seg1Progress = 1
                }
                withAnimation(WatchMotion.drawIn.delay(0.1)) {
                    seg2Progress = 1
                }
                withAnimation(WatchMotion.drawIn.delay(0.2)) {
                    seg3Progress = 1
                }
            }
        #else
        content
        #endif
    }
}

#if DEBUG && os(watchOS)
#Preview("Watch Rings") {
    VStack(spacing: 14) {
        WatchOverviewRing(normalCount: 12, attentionCount: 2, offlineCount: 1)
        HStack(spacing: 10) {
            WatchRing(value: 94, size: 46, lineWidth: 5.5, showValueLabel: true, drawDelay: 0.0)
            WatchRing(value: 42, size: 46, lineWidth: 5.5, showValueLabel: true, drawDelay: 0.08)
            WatchRing(value: 63, size: 46, lineWidth: 5.5, showValueLabel: true, drawDelay: 0.16)
        }
        HStack(spacing: 6) {
            WatchRing(value: 94, size: 14, lineWidth: 2.5, animateOnAppear: false)
            WatchRing(value: 42, size: 14, lineWidth: 2.5, animateOnAppear: false)
            WatchRing(value: 63, size: 14, lineWidth: 2.5, animateOnAppear: false)
        }
    }
    .padding()
    .background(Color.black)
}
#endif
