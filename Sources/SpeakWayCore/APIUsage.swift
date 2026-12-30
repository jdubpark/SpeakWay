import Foundation
import CoreFoundation

public struct TokenUsage: Codable, Equatable, Sendable {
    public let input: Int
    public let cached: Int
    public let cacheWrite: Int
    public let output: Int

    public init(input: Int, cached: Int = 0, cacheWrite: Int = 0, output: Int) {
        self.input = input; self.cached = cached; self.cacheWrite = cacheWrite; self.output = output
    }

    var isValid: Bool {
        input >= 0 && output >= 0 && cached >= 0 && cacheWrite >= 0 && cached <= input && cacheWrite <= input - cached
    }
}

public struct UsageRecord: Codable, Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case speech, text }
    public enum State: String, Codable, Sendable { case pending, completed, interrupted }
    public enum Basis: String, Codable, Sendable { case provider, sentAudio, unavailable }
    public let id: UUID
    public let createdAt: Date
    public let mode: VoiceMode
    public let kind: Kind
    public private(set) var model: String
    public private(set) var state: State = .pending
    public private(set) var basis: Basis = .unavailable
    public private(set) var audioSeconds: Double?
    public private(set) var tokens: TokenUsage?
    public private(set) var searchCalls: Int?
    public private(set) var modelCostUSD: Decimal?
    public private(set) var searchCostUSD: Decimal?
    public private(set) var pricingDate = UsagePricing.checkedOn

    public init(id: UUID = UUID(), createdAt: Date = Date(), mode: VoiceMode, kind: Kind, model: String) {
        self.id = id; self.createdAt = createdAt; self.mode = mode; self.kind = kind; self.model = model
    }

    public var knownCostUSD: Decimal { (modelCostUSD ?? 0) + (searchCostUSD ?? 0) }
    public var hasUnknownCost: Bool { modelCostUSD == nil || (kind == .text && searchCostUSD == nil) }

    /// Capture usage before checking whether the answer is complete or safe to display.
    public mutating func receiveResponse(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            state = .interrupted; return
        }
        if let returnedModel = object["model"] as? String { model = returnedModel }
        if let choices = object["choices"] as? [[String: Any]] {
            // OpenAI-compatible chat completion (the DeepSeek fallback). No tools run, so search
            // costs nothing. DeepSeek prices change by hour, so the model cost stays unknown.
            state = choices.first?["finish_reason"] as? String == "stop" ? .completed : .interrupted
            searchCalls = 0; searchCostUSD = 0
            if let usage = object["usage"] as? [String: Any],
               let input = Self.count(usage["prompt_tokens"]), let output = Self.count(usage["completion_tokens"]),
               let cached = Self.count(usage["prompt_cache_hit_tokens"] ?? 0) {
                let measured = TokenUsage(input: input, cached: cached, output: output)
                if measured.isValid { tokens = measured; basis = .provider }
            }
            return
        }
        state = object["status"] as? String == "completed" ? .completed : .interrupted
        if let usage = object["usage"] as? [String: Any],
           let input = Self.count(usage["input_tokens"]), let output = Self.count(usage["output_tokens"]) {
            let details = usage["input_tokens_details"] as? [String: Any] ?? [:]
            if let cached = Self.count(details["cached_tokens"] ?? 0),
               let written = Self.count(details["cache_write_tokens"] ?? 0) {
                let measured = TokenUsage(input: input, cached: cached, cacheWrite: written, output: output)
                if measured.isValid {
                    tokens = measured; basis = .provider
                    modelCostUSD = UsagePricing.textCost(model: model, usage: measured, tier: object["service_tier"] as? String ?? "default")
                }
            }
        }
        if let items = object["output"] as? [[String: Any]] {
            // Count paid searches, not citations. Opening or searching within a page is not a search,
            // and older responses name no action.
            searchCalls = items.filter {
                $0["type"] as? String == "web_search_call"
                    && ($0["action"] as? [String: Any])?["type"] as? String ?? "search" == "search"
            }.count
            searchCostUSD = Decimal(searchCalls!) / 100
        }
    }

    public mutating func finishSpeech(sentBytes: Int, providerSeconds: Double?, completed: Bool) {
        state = completed ? .completed : .interrupted
        if let seconds = providerSeconds, seconds.isFinite, seconds >= 0 {
            audioSeconds = seconds; basis = .provider
        } else if sentBytes > 0 {
            audioSeconds = Double(sentBytes) / 48_000; basis = .sentAudio
        }
        if let audioSeconds { modelCostUSD = UsagePricing.speechCost(model: model, seconds: audioSeconds) }
    }

    /// OpenAI refused the request (HTTP 4xx), so nothing was processed or billed.
    public mutating func rejected() {
        state = .interrupted
        modelCostUSD = 0; searchCalls = 0; searchCostUSD = 0
    }

    public mutating func interrupt() { if state == .pending { state = .interrupted } }

    private static func count(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value < Double(Int.max), value.rounded(.down) == value else { return nil }
        return Int(value)
    }
}

/// Snapshot of published USD prices. Unknown models stay unpriced, never free.
/// https://developers.openai.com/api/docs/pricing (2026-12-30)
public enum UsagePricing {
    public static let checkedOn = "2026-12-30"

    public static func speechCost(model: String, seconds: Double) -> Decimal? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let rate: Decimal
        switch model {
        case "gpt-live-transcribe", "gpt-realtime-whisper": rate = Decimal(string: "0.017")!
        case "gpt-transcribe": rate = Decimal(string: "0.0045")!
        case "gpt-4o-transcribe-diarize", "whisper-1": rate = Decimal(string: "0.006")!
        default: return nil
        }
        return Decimal(seconds) / 60 * rate
    }

    public static func textCost(model: String, usage: TokenUsage, tier: String) -> Decimal? {
        guard usage.isValid, matchesLuna(model) else { return nil }
        let factor: Decimal
        switch tier {
        case "default": factor = 1
        case "flex": factor = Decimal(string: "0.5")!
        case "priority", "fast": factor = 2
        default: return nil
        }
        let long = usage.input > 272_000
        let inputRate = Decimal(string: long ? "0.20" : "0.10")!
        let cachedRate = Decimal(string: long ? "0.02" : "0.01")!
        let writeRate = Decimal(string: long ? "0.25" : "0.125")!
        let outputRate = Decimal(string: long ? "0.75" : "0.50")!
        // Cached and cache-write tokens are subsets of input_tokens. Output
        // already includes reasoning tokens; adding them again would overbill.
        return (Decimal(usage.input - usage.cached - usage.cacheWrite) * inputRate
            + Decimal(usage.cached) * cachedRate + Decimal(usage.cacheWrite) * writeRate
            + Decimal(usage.output) * outputRate) / 1_000_000 * factor
    }

    private static func matchesLuna(_ model: String) -> Bool {
        model == "gpt-6-luna" || model.range(of: #"^gpt-6-luna-\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }
}

public struct UsageSummary {
    public let records: [UsageRecord]
    public init(records: [UsageRecord], interval: DateInterval? = nil) {
        self.records = records.filter { record in
            guard let interval else { return true }
            return record.createdAt >= interval.start && record.createdAt < interval.end
        }
    }
    public var costUSD: Decimal { speechCostUSD + textCostUSD + searchCostUSD }
    public var speechCostUSD: Decimal { records.filter { $0.kind == .speech }.reduce(0) { $0 + ($1.modelCostUSD ?? 0) } }
    public var textCostUSD: Decimal { records.filter { $0.kind == .text }.reduce(0) { $0 + ($1.modelCostUSD ?? 0) } }
    public var searchCostUSD: Decimal { records.reduce(0) { $0 + ($1.searchCostUSD ?? 0) } }
    public var unknownCount: Int { records.filter(\.hasUnknownCost).count }
    public var audioSeconds: Double { records.reduce(0) { $0 + ($1.audioSeconds ?? 0) } }
    public var searchCalls: Int { records.reduce(0) { $0 + ($1.searchCalls ?? 0) } }
}
