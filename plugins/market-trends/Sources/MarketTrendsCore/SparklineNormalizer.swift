import Foundation

public struct NormalizedSparkline: Sendable, Equatable {
    public let primary: [Double]
    public let secondary: [Double]?

    public init(primary: [Double], secondary: [Double]?) {
        self.primary = primary
        self.secondary = secondary
    }
}

/// Downsamples raw price series to at most 60 points (matching host `PluginUISanitizer.maxSparklinePoints`)
/// and normalizes both the price curve and optional reference baseline (e.g., previous close) into `0...1`.
public enum SparklineNormalizer {
    public static let maxPoints = 60

    public static func normalize(
        prices rawPrices: [Double],
        referencePrice: Double?,
        livePrice: Double? = nil,
        maxCount: Int = maxPoints
    ) -> NormalizedSparkline? {
        var series = rawPrices.filter { $0.isFinite && $0 > 0 }
        if let livePrice, livePrice.isFinite, livePrice > 0 {
            if let last = series.last {
                if abs(last - livePrice) > 1e-6 {
                    series.append(livePrice)
                }
            } else {
                series.append(livePrice)
            }
        }
        guard series.count >= 2 else { return nil }

        let sampled = downsample(series, maxCount: max(2, min(maxPoints, maxCount)))
        guard sampled.count >= 2 else { return nil }

        let validRef: Double? = referencePrice.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        var minVal = sampled.min() ?? 0
        var maxVal = sampled.max() ?? 0
        if let validRef {
            minVal = min(minVal, validRef)
            maxVal = max(maxVal, validRef)
        }

        let span = maxVal - minVal
        if span <= 1e-9 {
            let flat = Array(repeating: 0.5, count: sampled.count)
            let refLine = validRef != nil ? [0.5, 0.5] : nil
            return NormalizedSparkline(primary: flat, secondary: refLine)
        }

        // Keep 6% breathing room top & bottom so strokes never clip against the oscilloscope boundary.
        let pad = span * 0.06
        let lower = minVal - pad
        let denom = (maxVal + pad) - lower

        let primary = sampled.map { value -> Double in
            let v = (value - lower) / denom
            return min(1.0, max(0.0, (v * 10_000).rounded() / 10_000))
        }

        let secondary: [Double]?
        if let validRef {
            let r = min(1.0, max(0.0, (((validRef - lower) / denom) * 10_000).rounded() / 10_000))
            secondary = [r, r]
        } else {
            secondary = nil
        }

        return NormalizedSparkline(primary: primary, secondary: secondary)
    }

    public static func downsample(_ values: [Double], maxCount: Int) -> [Double] {
        guard values.count > maxCount, maxCount >= 2 else { return values }
        var output: [Double] = []
        output.reserveCapacity(maxCount)
        let lastIndex = values.count - 1
        for i in 0..<maxCount {
            let pos = Double(i) * Double(lastIndex) / Double(maxCount - 1)
            let idx = min(lastIndex, max(0, Int(pos.rounded())))
            output.append(values[idx])
        }
        output[0] = values[0]
        output[maxCount - 1] = values[lastIndex]
        return output
    }
}
