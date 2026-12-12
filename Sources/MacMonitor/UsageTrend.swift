#if os(macOS)
import SwiftUI
import Charts

struct UsageTrend: View {
    let daily: [Int64]
    @AppStorage("trendDays") private var days = 7

    var body: some View {
        let samples = Array(daily.suffix(days))
        VStack(spacing: 6) {
            HStack {
                Text("每日 Token · UTC").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("趋势范围", selection: $days) {
                    Text("7 天").tag(7)
                    Text("30 天").tag(30)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 120)
            }
            Chart(samples.indices, id: \.self) { index in
                let ago = samples.count - index - 1
                BarMark(x: .value("距今天数", -ago), y: .value("Token", samples[index]))
                    .foregroundStyle(Color.accentColor.opacity(ago == 0 ? 1 : 0.55))
                    .accessibilityLabel(ago == 0 ? "今日" : "\(ago) 天前")
                    .accessibilityValue("\(samples[index]) Token")
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .frame(height: 52)
            HStack {
                Text("峰值 \(samples.max() ?? 0)")
                Spacer()
                Text("今日 \(samples.last ?? 0)")
            }.font(.caption2).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
#endif
