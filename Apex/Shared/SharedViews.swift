import SwiftUI

// MARK: - Horizontal meter bar
struct MeterView: View {
    let value: Double      // 0.0–1.0
    let color: Color
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: height / 2)
                    .fill(Theme.surface1)
                RoundedRectangle(cornerRadius: height / 2)
                    .fill(color)
                    .frame(width: geo.size.width * CGFloat(max(0, min(value, 1))))
            }
        }
        .frame(height: height)
    }
}

// MARK: - Lightweight sparkline
/// Draws a filled area + line series directly with `Canvas` instead of Swift
/// Charts. Swift Charts rebuilds the entire chart (and every data point gets a
/// fresh UUID each sample) on every 200 ms collector tick, which pinned a core
/// at ~120 % CPU. A 120-point path is trivial by comparison.
struct SparklineView: View {
    let data: [DataPoint]
    let color: Color
    var domain: ClosedRange<Double>? = nil
    var height: CGFloat = 30

    /// Optional second line series (e.g. disk write over read, or upload).
    var secondary: [DataPoint] = []
    var secondaryColor: Color = .clear
    /// Mirror the secondary series below the zero line (network style).
    var mirrorSecondary = false
    /// Fill areas toward the domain's zero line instead of the bottom edge.
    /// Use for symmetric domains like `-peak...peak` (network up/down).
    var fillToBaseline = false

    var body: some View {
        Canvas { context, size in
            guard size.width > 1, size.height > 1 else { return }
            let bounds = resolvedDomain
            let span = max(bounds.upperBound - bounds.lowerBound, 0.0001)

            func baselineY() -> CGFloat {
                if fillToBaseline {
                    let zeroNormalized = (0 - bounds.lowerBound) / span
                    return size.height * CGFloat(max(0, min(1, 1 - zeroNormalized)))
                }
                return size.height
            }

            func points(for series: [DataPoint], mirrored: Bool) -> [CGPoint] {
                guard series.count > 1 else { return [] }
                let step = size.width / CGFloat(series.count - 1)
                return series.enumerated().map { index, point in
                    let value = mirrored ? -point.value : point.value
                    let normalized = (value - bounds.lowerBound) / span
                    return CGPoint(
                        x: CGFloat(index) * step,
                        y: size.height * CGFloat(max(0, min(1, 1 - normalized)))
                    )
                }
            }

            let baseline = baselineY()

            // Primary filled area + line
            let pts = points(for: data, mirrored: false)
            if pts.count > 1 {
                var area = Path()
                area.move(to: CGPoint(x: pts[0].x, y: baseline))
                for point in pts { area.addLine(to: point) }
                area.addLine(to: CGPoint(x: pts[pts.count - 1].x, y: baseline))
                area.closeSubpath()
                context.fill(
                    area,
                    with: .linearGradient(
                        Gradient(colors: [color.opacity(0.8), color.opacity(0.1)]),
                        startPoint: CGPoint(x: 0, y: fillToBaseline && pts[0].y < baseline ? baseline : 0),
                        endPoint: CGPoint(x: 0, y: fillToBaseline && pts[0].y < baseline ? 0 : size.height)
                    )
                )

                var line = Path()
                line.move(to: pts[0])
                for point in pts.dropFirst() { line.addLine(to: point) }
                context.stroke(line, with: .color(color), lineWidth: 1.5)
            }

            // Secondary line (mirrored for network upload)
            if !secondary.isEmpty {
                let pts2 = points(for: secondary, mirrored: mirrorSecondary)
                if pts2.count > 1 {
                    var area = Path()
                    area.move(to: CGPoint(x: pts2[0].x, y: baseline))
                    for point in pts2 { area.addLine(to: point) }
                    area.addLine(to: CGPoint(x: pts2[pts2.count - 1].x, y: baseline))
                    area.closeSubpath()
                    context.fill(area, with: .color(secondaryColor.opacity(0.18)))

                    var line = Path()
                    line.move(to: pts2[0])
                    for point in pts2.dropFirst() { line.addLine(to: point) }
                    context.stroke(line, with: .color(secondaryColor), lineWidth: 1.5)
                }
            }
        }
        .frame(height: height)
    }

    private var resolvedDomain: ClosedRange<Double> {
        if let domain { return domain }
        let all = data.map(\.value) + secondary.map(\.value)
        let maxVal = all.max() ?? 1
        return 0...max(maxVal, 1)
    }
}

// MARK: - Signal bar indicator (WiFi/BT style)
struct SignalBarView: View {
    let bars: Int     // 0–4 filled
    let total: Int    // usually 4
    let color: Color

    init(bars: Int, total: Int = 4, color: Color = Theme.wifiColor) {
        self.bars = bars
        self.total = total
        self.color = color
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(0..<total, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1)
                    .fill(i < bars ? color : Theme.surface1)
                    .frame(width: 4, height: CGFloat(5 + i * 4))
            }
        }
    }
}

// MARK: - Speed badge
struct SpeedBadge: View {
    let label: String
    let color: Color

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
            .background(color.opacity(0.15))
            .clipShape(RoundedRectangle(cornerRadius: 3))
            .overlay(
                RoundedRectangle(cornerRadius: 3)
                    .stroke(color.opacity(0.4), lineWidth: 0.5)
            )
    }
}

// MARK: - Stat label (key: value)
struct StatLabel: View {
    let key: String
    let value: String
    var valueColor: Color = Theme.text

    var body: some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Theme.overlay1)
            Text(value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(valueColor)
        }
    }
}
