import Foundation

public enum VoiceSampleKind: String, CaseIterable, Sendable {
    case original
    case english
    case korean
}

/// The independently saved voice samples used to build one speaker reference.
public struct VoiceSamples: Equatable, Sendable {
    private var profiles: [VoiceSampleKind: VoiceProfile] = [:]

    public init() {}

    public subscript(kind: VoiceSampleKind) -> VoiceProfile? {
        get { profiles[kind] }
        set { profiles[kind] = newValue }
    }

    public var isEmpty: Bool { profiles.isEmpty }

    /// Chooses a language-specific sample or builds one bilingual reference.
    public func reference(for locale: String) throws -> VoiceProfile? {
        if locale == "en-US" {
            return profiles[.english] ?? profiles[.original] ?? profiles[.korean]
        }
        if locale == "ko-KR" {
            return profiles[.korean] ?? profiles[.original] ?? profiles[.english]
        }

        if let english = profiles[.english], let korean = profiles[.korean] {
            var pcm = try Self.audibleExcerpt(from: english.pcm, kind: .english)
            pcm.append(try Self.audibleExcerpt(from: korean.pcm, kind: .korean))
            return try VoiceProfile(pcm: pcm, createdAt: max(english.createdAt, korean.createdAt))
        }

        return profiles[.original] ?? profiles[.english] ?? profiles[.korean]
    }

    private struct PCMWindowEnergy {
        let prefixSums: [Double]
        let prefixSquares: [Double]
        let prefixClipped: [Int]

        init(pcm: Data) {
            let frameCount = pcm.count / 2
            var sums = [0.0]
            var squares = [0.0]
            var clipped = [0]
            sums.reserveCapacity(frameCount + 1)
            squares.reserveCapacity(frameCount + 1)
            clipped.reserveCapacity(frameCount + 1)
            var sum = 0.0
            var sumSquares = 0.0
            var clippedCount = 0
            for frame in 0..<frameCount {
                let index = pcm.index(pcm.startIndex, offsetBy: frame * 2)
                let low = UInt16(pcm[index])
                let high = UInt16(pcm[pcm.index(after: index)]) << 8
                let sample = Int16(bitPattern: low | high)
                let value = Double(sample)
                sum += value
                sumSquares += value * value
                if abs(Int(sample)) >= 32_760 { clippedCount += 1 }
                sums.append(sum)
                squares.append(sumSquares)
                clipped.append(clippedCount)
            }
            prefixSums = sums
            prefixSquares = squares
            prefixClipped = clipped
        }

        func centeredEnergy(in range: Range<Int>) -> Double {
            let sum = prefixSums[range.upperBound] - prefixSums[range.lowerBound]
            let sumSquares = prefixSquares[range.upperBound] - prefixSquares[range.lowerBound]
            return max(0, sumSquares - sum * sum / Double(range.count))
        }

        func clippingRatio(in range: Range<Int>) -> Double {
            let count = prefixClipped[range.upperBound] - prefixClipped[range.lowerBound]
            return Double(count) / Double(range.count)
        }
    }

    private static func audibleExcerpt(from pcm: Data, kind: VoiceSampleKind) throws -> Data {
        let frameCount = pcm.count / 2
        let stepFrames = VoiceProfile.sampleRate / 10
        let energy = PCMWindowEnergy(pcm: pcm)

        // Prefer four seconds; a shorter clear window can avoid a distorted peak.
        // Each language must pass its own quality checks before combining them.
        for seconds in [4, 2] {
            let excerptFrames = min(frameCount, seconds * VoiceProfile.sampleRate)
            let lastStart = frameCount - excerptFrames
            var bestStart = 0
            var bestScore = -Double.infinity

            func consider(_ start: Int) {
                let range = start..<(start + excerptFrames)
                let score = energy.centeredEnergy(in: range)
                guard sqrt(score / Double(excerptFrames)) >= 64,
                      energy.clippingRatio(in: range) <= 0.005 else { return }
                if score > bestScore {
                    bestStart = start
                    bestScore = score
                }
            }

            var start = 0
            while start <= lastStart {
                consider(start)
                start += stepFrames
            }
            consider(lastStart)

            if bestScore.isFinite {
                let lower = pcm.index(pcm.startIndex, offsetBy: bestStart * 2)
                let upper = pcm.index(pcm.startIndex, offsetBy: (bestStart + excerptFrames) * 2)
                return Data(pcm[lower..<upper])
            }
        }
        throw SpeakWayError.message("The \(kind.rawValue.capitalized) sample has no clear excerpt. Record it again in Settings.")
    }
}
