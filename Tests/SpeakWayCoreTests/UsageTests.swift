import Foundation
import Testing
@testable import SpeakWayCore

// Independent receipt fixture: $0.0003345 for tokens + $0.02 for searches.
private let responseReceipt = Data(#"{"model":"gpt-6-luna","status":"incomplete","service_tier":"default","usage":{"input_tokens":1000,"input_tokens_details":{"cached_tokens":200,"cache_write_tokens":100},"output_tokens":500,"output_tokens_details":{"reasoning_tokens":300}},"output":[{"type":"web_search_call","status":"completed"},{"type":"web_search_call","status":"completed"},{"type":"message","content":[{"type":"output_text","text":"Partial answer","annotations":[{"type":"url_citation","url":"https://example.org"}]}]}]}"#.utf8)

@Test func incompleteResponsesStillPriceCachedWritesReasoningAndActualSearchCalls() throws {
    var record = UsageRecord(mode: .ask, kind: .text, model: "gpt-6-luna")
    record.receiveResponse(responseReceipt)
    #expect(record.state == .interrupted && record.basis == .provider)
    #expect(record.tokens == TokenUsage(input: 1000, cached: 200, cacheWrite: 100, output: 500))
    #expect(record.modelCostUSD == Decimal(string: "0.0003345"))
    #expect(record.knownCostUSD == Decimal(string: "0.0203345"))
    #expect(record.searchCalls == 2 && !record.hasUnknownCost)
    // Output validation must reject the partial answer without discarding cost.
    #expect(throws: (any Error).self) { try ProviderWire.decodeResponse(responseReceipt) }
    record.interrupt()
    #expect(record.knownCostUSD == Decimal(string: "0.0203345"))
}

@Test func onlySearchActionsCountAsPaidSearches() {
    var record = UsageRecord(mode: .ask, kind: .text, model: "gpt-6-luna")
    record.receiveResponse(Data(#"{"model":"gpt-6-luna","status":"completed","usage":{"input_tokens":100,"output_tokens":10},"output":[{"type":"web_search_call","action":{"type":"search"}},{"type":"web_search_call","action":{"type":"open_page"}},{"type":"web_search_call","action":{"type":"find_in_page"}}]}"#.utf8))
    #expect(record.searchCalls == 1 && record.searchCostUSD == Decimal(string: "0.01"))
}

@Test func tierContextThresholdAndUnsupportedModelsHaveExplicitPrices() {
    let tokens = TokenUsage(input: 1000, cached: 200, cacheWrite: 100, output: 500)
    #expect(UsagePricing.textCost(model: "gpt-6-luna-2026-09-01", usage: tokens, tier: "priority") == Decimal(string: "0.000669"))
    #expect(UsagePricing.textCost(model: "gpt-6-luna", usage: tokens, tier: "flex") == Decimal(string: "0.00016725"))
    #expect(UsagePricing.textCost(model: "gpt-6-luna", usage: TokenUsage(input: 272000, output: 1000), tier: "default") == Decimal(string: "0.0277"))
    #expect(UsagePricing.textCost(model: "gpt-6-luna", usage: TokenUsage(input: 272001, output: 1000), tier: "default") == Decimal(string: "0.0551502"))
    #expect(UsagePricing.textCost(model: "gpt-6-luna-custom", usage: tokens, tier: "default") == nil)
    #expect(UsagePricing.textCost(model: "gpt-6-luna", usage: tokens, tier: "unknown") == nil)
    #expect(UsagePricing.speechCost(model: "gpt-live-transcribe", seconds: 30) == Decimal(string: "0.0085"))
    #expect(UsagePricing.speechCost(model: "gpt-4o-transcribe-diarize", seconds: 60) == Decimal(string: "0.006"))
    #expect(UsagePricing.speechCost(model: "custom-speech", seconds: 30) == nil)
}

@Test func missingMalformedOrUnpricedUsageNeverLooksFree() {
    for usage in ["null", #"{"input_tokens":-1,"output_tokens":20}"#,
                  #"{"input_tokens":10,"output_tokens":20,"input_tokens_details":{"cached_tokens":11}}"#,
                  #"{"input_tokens":true,"output_tokens":20}"#,
                  #"{"input_tokens":10,"output_tokens":20,"input_tokens_details":{"cached_tokens":8,"cache_write_tokens":8}}"#] {
        var record = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
        record.receiveResponse(Data("{\"status\":\"completed\",\"usage\":\(usage),\"output\":[]}".utf8))
        #expect(record.hasUnknownCost && record.modelCostUSD == nil)
    }
    var custom = UsageRecord(mode: .ask, kind: .text, model: "custom")
    custom.receiveResponse(Data(#"{"status":"completed","model":"custom","usage":{"input_tokens":100,"output_tokens":20},"output":[{"type":"web_search_call"}]}"#.utf8))
    #expect(custom.hasUnknownCost && custom.searchCalls == 1)
    #expect(custom.knownCostUSD == Decimal(string: "0.01"))
}

@Test @MainActor func usagePersistsOncePerRequestWithoutHistoryAndKeepsUnknownRequests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = UsageStore(directory: root)
    var receipt = UsageRecord(mode: .ask, kind: .text, model: "gpt-6-luna")
    store.record(receipt)
    receipt.receiveResponse(responseReceipt)
    store.record(receipt); store.record(receipt)
    let lostReceipt = UsageRecord(mode: .dictate, kind: .text, model: "gpt-6-luna")
    store.record(lostReceipt)
    await store.flush()
    let restored = UsageStore(directory: root)
    #expect(restored.error == nil && restored.records.count == 2)
    let summary = UsageSummary(records: restored.records)
    #expect(summary.unknownCount == 1 && summary.costUSD == Decimal(string: "0.0203345"))
    #expect(restored.records.first(where: { $0.id == lostReceipt.id })?.state == .interrupted)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
    let path = root.appendingPathComponent(receipt.id.uuidString + ".json")
    #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int == 0o600)
    #expect(!(try String(contentsOf: path, encoding: .utf8)).contains("Partial answer"))
}

@Test @MainActor func speechCancellationAndLateAcknowledgementUpdateOneReceipt() {
    let store = UsageStore(directory: nil)
    let unused = SpeechUsageMeter(store: store, mode: .dictate, model: "gpt-live-transcribe")
    unused.finish(providerSeconds: nil, completed: false)
    #expect(store.records.isEmpty)
    let meter = SpeechUsageMeter(store: store, mode: .dictate, model: "gpt-live-transcribe")
    meter.willSendAudio()
    #expect(store.records.count == 1 && store.records[0].hasUnknownCost)
    meter.didSendAudio(bytes: 48_000 * 30)
    meter.finish(providerSeconds: nil, completed: false)
    meter.didSendAudio(bytes: 48_000)
    meter.finish(providerSeconds: nil, completed: false)
    #expect(store.records.count == 1 && store.records[0].audioSeconds == 31)
    #expect(store.records[0].basis == .sentAudio && store.records[0].state == .interrupted)
    meter.finish(providerSeconds: 32, completed: true)
    meter.finish(providerSeconds: nil, completed: false)
    #expect(store.records.count == 1 && store.records[0].audioSeconds == 32)
    #expect(store.records[0].basis == .provider && store.records[0].state == .completed)
}

@Test @MainActor func aRefusedUploadCostsNothingButACancelledOneKeepsItsEstimate() {
    let store = UsageStore(directory: nil)
    for refused in [true, false] {
        let meter = SpeechUsageMeter(store: store, mode: .dictate, model: "gpt-4o-transcribe-diarize")
        meter.willSendAudio()
        meter.didSendAudio(bytes: 48_000 * 60)
        if refused { meter.reject() } else { meter.finish(providerSeconds: nil, completed: false) }
        let record = store.records[0]
        #expect(!record.hasUnknownCost && record.state == .interrupted)
        #expect(record.knownCostUSD == (refused ? 0 : Decimal(string: "0.006")))
    }
}

@Test @MainActor func corruptUsageFilesArePreservedAndTotalsAreFlagged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let corrupt = root.appendingPathComponent("broken.json")
    try Data("keep this".utf8).write(to: corrupt)
    let store = UsageStore(directory: root)
    #expect(store.error != nil)
    store.record(UsageRecord(mode: .ask, kind: .text, model: "gpt-6-luna"))
    await store.flush()
    #expect(try String(contentsOf: corrupt, encoding: .utf8) == "keep this")
    let restored = UsageStore(directory: root)
    #expect(restored.error != nil && restored.records.count == 1)
}

@Test func usagePeriodIncludesStartButExcludesNextPeriod() {
    let start = Date(timeIntervalSince1970: 1_000)
    let end = start.addingTimeInterval(100)
    let dates = [start.addingTimeInterval(-1), start, end.addingTimeInterval(-1), end]
    let records = dates.map { date in
        var receipt = UsageRecord(createdAt: date, mode: .dictate, kind: .speech, model: "gpt-live-transcribe")
        receipt.finishSpeech(sentBytes: 0, providerSeconds: 60, completed: true)
        return receipt
    }
    let summary = UsageSummary(records: records, interval: DateInterval(start: start, end: end))
    #expect(summary.records.count == 2 && summary.costUSD == Decimal(string: "0.034"))
    #expect(summary.audioSeconds == 120 && summary.unknownCount == 0)
}
