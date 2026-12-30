import SwiftUI
import SpeakWayCore

struct UsageView: View {
    @ObservedObject var store: UsageStore
    @State private var period = Period.month
    private enum Period: String, CaseIterable, Identifiable {
        case today = "Today", month = "This month", all = "All time"
        var id: String { rawValue }
        var interval: DateInterval? {
            switch self {
            case .today: Calendar.current.dateInterval(of: .day, for: Date())
            case .month: Calendar.current.dateInterval(of: .month, for: Date())
            case .all: nil
            }
        }
    }
    private var summary: UsageSummary { UsageSummary(records: store.records, interval: period.interval) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("API Usage").font(.system(size: 28, weight: .semibold))
                Spacer()
                Picker("Period", selection: $period) {
                    ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
                }.labelsHidden().frame(width: 140)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(summary.unknownCount == 0 && store.error == nil ? "Estimated cost · USD" : "Known subtotal · USD").foregroundStyle(.secondary)
                        Text(Self.money(summary.costUSD)).font(.system(size: 36, weight: .semibold, design: .rounded)).monospacedDigit()
                        Text("\(summary.records.count) API requests · \(summary.audioSeconds / 60, specifier: "%.1f") audio minutes · \(summary.searchCalls) web \(summary.searchCalls == 1 ? "search" : "searches")")
                            .font(.callout).foregroundStyle(.secondary)
                        if summary.unknownCount > 0 {
                            Label(summary.unknownCount == 1 ? "1 request has an unknown or partial cost." : "\(summary.unknownCount) requests have unknown or partial costs.", systemImage: "exclamationmark.circle")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    HStack(spacing: 24) {
                        amount("Speech", value: summary.speechCostUSD)
                        amount("Text", value: summary.textCostUSD)
                        amount("Web search", value: summary.searchCostUSD)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
                    if let error = store.error {
                        Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Recorded on this Mac").font(.headline)
                        Text("Tracks new SpeakWay requests from this update onward, even with recording history off. Earlier use and other apps are not included. No audio, transcripts, or API keys are stored in usage records.")
                        Text("Estimates use rates checked \(UsagePricing.checkedOn). Interrupted speech may use sent-audio duration. Missing receipts and unsupported models stay unpriced. OpenAI billing is the source of truth; taxes and account discounts are not included.")
                        HStack(spacing: 18) {
                            Link("OpenAI usage", destination: URL(string: "https://platform.openai.com/usage")!)
                            Link("Pricing", destination: URL(string: "https://developers.openai.com/api/docs/pricing")!)
                        }
                    }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Text("Recent requests").font(.headline)
                    if summary.records.isEmpty {
                        Text("No usage recorded for this period. Speak in Dictate, Ask, or Translate to start tracking.")
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(summary.records.sorted { $0.createdAt > $1.createdAt }.prefix(100)) { record in
                                requestRow(record)
                            }
                        }
                        if summary.records.count > 100 {
                            Text("Showing the latest 100 requests. Totals include all requests in this period.").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(30).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func amount(_ title: String, value: Decimal) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(Self.money(value)).font(.headline).monospacedDigit()
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func requestRow(_ record: UsageRecord) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: record.kind == .speech ? "waveform" : "text.alignleft").frame(width: 20).foregroundStyle(speakBlue)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(record.mode.title) · \(record.kind == .speech ? "Speech" : "Text")").fontWeight(.medium)
                Text(record.model).font(.caption).textSelection(.enabled)
                Text(details(record)).font(.caption).foregroundStyle(.secondary)
                Text(record.createdAt, format: .dateTime.month(.abbreviated).day().hour().minute()).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                Text(record.hasUnknownCost ? (record.knownCostUSD > 0 ? Self.money(record.knownCostUSD) + " + ?" : "Unknown") : "≈ " + Self.money(record.knownCostUSD))
                    .monospacedDigit()
                if record.state != .completed {
                    Text(record.state == .pending ? "In progress" : "Interrupted").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.bottom, 8)
    }

    private func details(_ record: UsageRecord) -> String {
        if let seconds = record.audioSeconds {
            return String(format: "%.1f seconds · %@", seconds, record.basis == .provider ? "provider duration" : "sent-audio estimate")
        }
        if let tokens = record.tokens {
            return "\(tokens.input) in · \(tokens.cached) cached · \(tokens.cacheWrite) cache write · \(tokens.output) out · \(record.searchCalls ?? 0) \(record.searchCalls == 1 ? "search" : "searches")"
        }
        return record.hasUnknownCost ? "No usage receipt available" : "Refused by the provider · not billed"
    }

    private static func money(_ value: Decimal) -> String {
        if value > 0 && value < Decimal(string: "0.0001")! { return "< $0.0001" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .currency; formatter.currencyCode = "USD"; formatter.locale = Locale(identifier: "en_US")
        formatter.minimumFractionDigits = 2; formatter.maximumFractionDigits = 4
        return formatter.string(from: value as NSDecimalNumber) ?? "$0.00"
    }
}
