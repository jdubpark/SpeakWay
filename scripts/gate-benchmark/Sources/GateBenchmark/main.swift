import AVFoundation
import Foundation
import Speech
import SpeakWayCore
import Synchronization

// Measures the on-device voice gate on real speech: how much of the speaker's own
// speech it loses, and how much of another voice it lets through.
// Run it with scripts/benchmark-gate.sh. Nothing leaves this Mac.

let bytesPerMillisecond = 48
let frameBytes = 20 * bytesPerMillisecond

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A clip on disk. Its audio is decoded only for the turn that uses it.
struct Clip {
    let url: URL
    let seconds: Double
    var name: String { url.deletingPathExtension().lastPathComponent }
}

struct Speaker {
    let voiceprints: EnrolledVoiceprints
    let clips: [Clip]
    /// The clips that enrollment did not use.
    let rest: [Clip]
}

/// One synthetic turn. `inserted` marks audio spliced into the user's clip.
struct Turn {
    enum Insert { case none, ownWord, otherVoice }
    let label: String
    let pcm: Data
    var insert = Insert.none
    var inserted = 0..<0
    var clip: String?
    let voiceprints: EnrolledVoiceprints
}

struct Tally {
    var turns = 0, live = 0, cloud = 0, rejected = 0, review = 0
    var ownLostPercent: [Double] = []
    var tailLost = 0
    var leakedSeconds: [Double] = []
    var ownWordsKept = 0, ownWordTurns = 0
    var words = 0, missing = 0, missingUngated = 0
}

func pcm24k(_ url: URL) throws -> Data {
    let file = try AVAudioFile(forReading: url)
    let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: input)
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true)!
    let frames = AVAudioFrameCount(Double(file.length) * 24_000 / file.processingFormat.sampleRate) + 64
    let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    var supplied = false
    var error: NSError?
    AVAudioConverter(from: file.processingFormat, to: format)!.convert(to: output, error: &error) { _, state in
        if supplied { state.pointee = .endOfStream; return nil }
        supplied = true; state.pointee = .haveData
        return input
    }
    if let error { throw error }
    return Data(bytes: output.int16ChannelData![0], count: Int(output.frameLength) * 2)
}

func isActive(_ pcm: Data, _ frame: Int, threshold: Double = 280) -> Bool {
    pcm.withUnsafeBytes { bytes in
        var energy = 0.0
        for offset in stride(from: frame * frameBytes, to: (frame + 1) * frameBytes, by: 2) {
            let sample = Double(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int16.self)))
            energy += sample * sample
        }
        return (energy / Double(frameBytes / 2)).squareRoot() >= threshold
    }
}

/// The stretch of `milliseconds` with the most speech in it. The clip must be at least that long.
func spokenSlice(_ pcm: Data, _ milliseconds: Int) -> Data {
    let length = milliseconds / 20
    let active = (0..<(pcm.count / frameBytes)).map { isActive(pcm, $0, threshold: 500) ? 1 : 0 }
    var count = active.prefix(length).reduce(0, +), best = count, bestStart = 0
    for start in active.indices.dropFirst() where start + length <= active.count {
        count += active[start + length - 1] - active[start - 1]
        if count > best { best = count; bestStart = start }
    }
    return Data(pcm[(bestStart * frameBytes)..<((bestStart + length) * frameBytes)])
}

/// Marks the 20 ms frames of `turn` that the gate released, by locating every chunk in the input.
func releasedFrames(_ chunks: [Data], in pcm: Data) -> [Bool] {
    var released = [Bool](repeating: false, count: pcm.count / frameBytes)
    var cursor = 0
    for chunk in chunks {
        // The gate can put silence in front of a chunk.
        let speech = Data(chunk.drop { $0 == 0 })
        guard let range = pcm.range(of: speech, in: cursor..<pcm.count) else {
            fputs("warning: a released chunk was not found in the input\n", stderr); continue
        }
        for frame in (range.lowerBound / frameBytes)..<min(released.count, (range.upperBound + frameBytes - 1) / frameBytes) {
            released[frame] = true
        }
        cursor = range.upperBound
    }
    return released
}

func words(_ text: String) -> [String] {
    text.uppercased().replacingOccurrences(of: "\u{2019}", with: "'")
        .split { !($0.isLetter || $0.isNumber || $0 == "'") }.map(String.init)
}

/// Words of `reference` with no counterpart in `heard` under a minimum-edit alignment.
func missingWords(_ reference: [String], _ heard: [String]) -> Int {
    guard !reference.isEmpty else { return 0 }
    var previous = Array(repeating: (cost: 0, missing: 0), count: heard.count + 1)
    for column in previous.indices { previous[column].cost = column }
    for row in 1...reference.count {
        var current = previous
        current[0] = (row, row)
        for column in heard.indices {
            let same = reference[row - 1] == heard[column] ? 0 : 1
            let options = [(cost: previous[column].cost + same, missing: previous[column].missing),
                           (cost: previous[column + 1].cost + 1, missing: previous[column + 1].missing + 1),
                           (cost: current[column].cost + 1, missing: current[column].missing)]
            current[column + 1] = options.min { $0.cost < $1.cost }!
        }
        previous = current
    }
    return previous[heard.count].missing
}

func transcribe(_ pcm: Data, locale: Locale) async throws -> String {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
    defer { try? FileManager.default.removeItem(at: url) }
    try PCM24KMonoWAV.data(from: pcm).write(to: url)
    let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let collected = Task {
        var text = ""
        for try await result in transcriber.results { text += String(result.text.characters) + " " }
        return text
    }
    if let last = try await analyzer.analyzeSequence(from: AVAudioFile(forReading: url)) {
        try await analyzer.finalizeAndFinish(through: last)
    } else { await analyzer.cancelAndFinishNow() }
    return try await collected.value
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    fputs("usage: GateBenchmark MODEL.mlmodelc SPEECH_DIR [LOCALE] [CLIPS_PER_SPEAKER]\n", stderr); exit(2)
}
let engine = try WeSpeakerEngine(modelURL: URL(fileURLWithPath: arguments[1]))
let root = URL(fileURLWithPath: arguments[2])
let locale = Locale(identifier: arguments.count > 3 ? arguments[3] : "en_US")
let clipsPerSpeaker = arguments.count > 4 ? Int(arguments[4]) ?? 6 : 6
let countWords = await SpeechTranscriber.installedLocales.contains { $0.identifier(.bcp47) == locale.identifier(.bcp47) }

var speakers: [Speaker] = []
var references: [String: [String]] = [:]
for folder in try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() where !folder.hasPrefix(".") {
    let files = FileManager.default.enumerator(at: root.appending(path: folder), includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
    var clips: [Clip] = []
    for file in files {
        if ["flac", "wav"].contains(file.pathExtension) {
            let audio = try AVAudioFile(forReading: file)
            clips.append(Clip(url: file, seconds: Double(audio.length) / audio.processingFormat.sampleRate))
        } else if file.lastPathComponent.hasSuffix(".trans.txt") {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1)
                if parts.count == 2 { references[String(parts[0])] = words(String(parts[1])) }
            }
        }
    }
    guard !clips.isEmpty else { continue }
    clips.sort { $0.name < $1.name }
    do {
        guard clips.count >= 6 else { throw SpeakWayError.message("\(clips.count) clips. A speaker needs six.") }
        var enrollment = Data(), used = 0
        while enrollment.count < 8_000 * bytesPerMillisecond, used < clips.count {
            enrollment.append(try pcm24k(clips[used].url)); used += 1
        }
        let rest = Array(clips[used...])
        // A turn needs a test clip, and a word from another clip of the same speaker.
        guard rest.contains(where: { $0.seconds > 3.5 }), rest.filter({ $0.seconds > 0.5 }).count >= 2 else {
            throw SpeakWayError.message("Too little speech after the first 8 s, which are for enrollment. It needs a clip longer than 3.5 s and one more.")
        }
        var samples = VoiceSamples()
        samples[.english] = try VoiceProfile(pcm: Data(enrollment.prefix(8_000 * bytesPerMillisecond)))
        speakers.append(Speaker(voiceprints: try await EnrolledVoiceprints(samples: samples, engine: engine), clips: clips, rest: rest))
    } catch { fputs("Skipped speaker \(folder): \(error.localizedDescription)\n", stderr) }
}
guard speakers.count >= 2 else { fputs("Need at least two usable speaker folders. Found \(speakers.count).\n", stderr); exit(2) }

var random = SeededGenerator(state: 23)
let pause = Data(count: 350 * bytesPerMillisecond)
let cut = 2_500 * bytesPerMillisecond

/// Every turn made from one of the speaker's clips.
@MainActor func turns(from clip: Clip, of index: Int) throws -> [Turn] {
    let speaker = speakers[index]
    let mine = try pcm24k(clip.url)
    let otherSpeaker = speakers[(index + 1 + Int.random(in: 0..<(speakers.count - 1), using: &random)) % speakers.count]
    let other = try pcm24k(otherSpeaker.clips.filter { $0.seconds > 2.5 }.randomElement(using: &random)!.url)
    let otherLong = Data(other.prefix(6_000 * bytesPerMillisecond))
    let word = spokenSlice(try pcm24k(speaker.rest.filter { $0.seconds > 0.5 && $0.url != clip.url }.randomElement(using: &random)!.url), 300)
    func turn(_ label: String, _ before: Data, _ insert: Data, _ after: Data, _ kind: Turn.Insert) -> Turn {
        Turn(label: label, pcm: before + insert + after, insert: kind,
             inserted: before.count..<(before.count + insert.count), voiceprints: speaker.voiceprints)
    }
    let head = Data(mine.prefix(cut)), tail = Data(mine.dropFirst(cut))
    var turns = [Turn(label: "01 user only", pcm: mine, clip: clip.name, voiceprints: speaker.voiceprints),
                 turn("02 user, then other voice, no pause", mine, otherLong, Data(), .otherVoice),
                 turn("03 other voice, pause, user", Data(), otherLong, pause + mine, .otherVoice),
                 turn("04 other voice only", Data(), otherLong, Data(), .otherVoice)]
    for (position, length) in [300, 600, 1_000, 2_000].enumerated() {
        let interjection = spokenSlice(other, length)
        turns.append(turn("1\(position) other voice \(length) ms in mid-speech, no pause", head, interjection, tail, .otherVoice))
        turns.append(turn("2\(position) other voice \(length) ms between 350 ms pauses", head + pause, interjection, pause + tail, .otherVoice))
    }
    turns.append(turn("30 user's 300 ms word, pause, user", Data(), word, pause + mine, .ownWord))
    turns.append(turn("31 user's 300 ms word between pauses", head + pause, word, pause + tail, .ownWord))
    turns.append(turn("32 user, pause, user's 300 ms word", mine + pause, word, Data(), .ownWord))
    turns.append(turn("33 other voice 300 ms after a final pause", mine + pause, spokenSlice(other, 300), Data(), .otherVoice))
    return turns
}

var ungatedMissing: [String: Int] = [:]
var tallies: [Bool: [String: Tally]] = [false: [:], true: [:]]

@MainActor func measure(_ turn: Turn, strict: Bool) async throws {
    let released = Mutex<[Data]>([])
    let gate = LocalSpeakerGate(engine: engine, voiceprints: turn.voiceprints) { chunk in released.withLock { $0.append(chunk) } }
    if strict { await gate.setStrictMode(true) }
    for start in stride(from: 0, to: turn.pcm.count, by: 4_800) {
        await gate.append(pcm24k: Data(turn.pcm[start..<min(start + 4_800, turn.pcm.count)]))
    }
    let outcome = await gate.finish()
    let chunks = released.withLock { $0 }
    var tally = tallies[strict]![turn.label] ?? Tally()
    tally.turns += 1
    switch ProtectedSpeechRouting.decideForLocalGate(outcome: outcome, verifiedPCMBytes: chunks.reduce(0) { $0 + $1.count }) {
    case .cloudSpeakerMatch: tally.cloud += 1
    case .rejectUnmatched: tally.rejected += 1
    default:
        tally.live += 1
        if await gate.snapshot().mayLackOwnWords { tally.review += 1 }
        let frames = releasedFrames(chunks, in: turn.pcm)
        var own = 0, ownLost = 0, lastOwn = -1, lastKept = -1, inserted = 0, insertedReleased = 0
        for frame in frames.indices where isActive(turn.pcm, frame) {
            if turn.inserted.contains(frame * frameBytes) {
                inserted += 1; if frames[frame] { insertedReleased += 1 }
            } else {
                own += 1; lastOwn = frame
                if frames[frame] { lastKept = frame } else { ownLost += 1 }
            }
        }
        if own > 0 { tally.ownLostPercent.append(Double(ownLost) / Double(own) * 100) }
        if (lastOwn - lastKept) * 20 >= 100 { tally.tailLost += 1 }
        if turn.insert == .otherVoice { tally.leakedSeconds.append(Double(insertedReleased) * 0.02) }
        if turn.insert == .ownWord {
            tally.ownWordTurns += 1
            if insertedReleased * 2 >= inserted { tally.ownWordsKept += 1 }
        }
        if countWords, let clip = turn.clip, let reference = references[clip] {
            if ungatedMissing[clip] == nil {
                ungatedMissing[clip] = missingWords(reference, words(try await transcribe(turn.pcm, locale: locale)))
            }
            tally.words += reference.count
            tally.missingUngated += ungatedMissing[clip]!
            tally.missing += missingWords(reference, words(try await transcribe(chunks.reduce(Data(), +), locale: locale)))
        }
    }
    tallies[strict]![turn.label] = tally
}

var clipCount = 0
for (index, speaker) in speakers.enumerated() {
    for clip in speaker.rest.filter({ $0.seconds > 3.5 }).shuffled(using: &random).prefix(clipsPerSpeaker) {
        clipCount += 1
        for turn in try turns(from: clip, of: index) {
            for strict in [false, true] { try await measure(turn, strict: strict) }
        }
    }
}

print("\(speakers.count) speakers, \(clipCount) clips, words counted: \(countWords ? locale.identifier : "no (speech model not installed)")")
for strict in [false, true] {
    func quantile(_ values: [Double], _ fraction: Double) -> String {
        values.isEmpty ? "-" : String(format: "%.1f", values.sorted()[min(values.count - 1, Int(Double(values.count) * fraction))])
    }
    func row(_ label: String, _ columns: [String]) {
        print(label.padding(toLength: 48, withPad: " ", startingAt: 0)
            + columns.map { String(repeating: " ", count: max(1, 13 - $0.count)) + $0 }.joined())
    }
    print("\n\(strict ? "Always match (strict)" : "Adaptive in a quiet room (relaxed)")")
    row("", ["live/cloud", "none matched", "review", "own lost %", "p90", "end cut", "leak s p50", "p90", "max", "leaky turns", "word kept"])
    for (label, tally) in tallies[strict]!.sorted(by: { $0.key < $1.key }) {
        let leaks = tally.leakedSeconds
        row(String(label.dropFirst(3)),
            ["\(tally.live)/\(tally.cloud)", "\(tally.rejected)", "\(tally.review)", quantile(tally.ownLostPercent, 0.5), quantile(tally.ownLostPercent, 0.9),
             "\(tally.tailLost)", quantile(leaks, 0.5), quantile(leaks, 0.9), quantile(leaks, 1),
             leaks.isEmpty ? "-" : "\(leaks.filter { $0 > 0.1 }.count)", tally.ownWordTurns == 0 ? "-" : "\(tally.ownWordsKept)/\(tally.ownWordTurns)"])
    }
    for tally in tallies[strict]!.values where tally.words > 0 {
        print("Words missing on the live turns of the user only: \(tally.missing) of \(tally.words) (\(tally.missingUngated) without the gate)")
    }
}
print("""

review: live turns with a note that some words may be missing.
own lost: the user's own speech that was dropped, on turns that stay live. end cut: turns that lost 100 ms or more at the end.
leak: the other voice sent on, on turns that stay live. leaky turns: more than 0.1 s sent on.
""")
