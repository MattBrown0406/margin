import SwiftUI
import SwiftData

/// A kind look back at one week of personal spending, with the "This was necessary" answers.
struct CheckInView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var pauses: [PauseItem]
    @State private var week: DateInterval

    /// - Parameter lastWeek: open on the week just ended (what the reminder is about) rather than this one.
    init(lastWeek: Bool = false) {
        let this = WeeklyCheckIn.week(containing: .now)
        _week = State(initialValue: lastWeek ? WeeklyCheckIn.week(before: this) : this)
    }

    private var isThisWeek: Bool { week.contains(.now) && week.end > .now }
    private var title: String {
        let last = Calendar.current.date(byAdding: .day, value: -1, to: week.end) ?? week.end
        return "\(week.start.formatted(.dateTime.month(.abbreviated).day())) – \(last.formatted(.dateTime.month(.abbreviated).day()))"
    }

    var body: some View {
        let end = min(week.end, Calendar.current.endOfDay(for: .now))
        let shown = transactions.filter { !$0.isIncome && $0.ledgerScope == "personal" && $0.date >= week.start && $0.date < end }
        let summary = WeeklyCheckIn.summary(purchases: transactions.filter { !$0.isIncome }.map { .init(entry: $0.ledgerEntry, necessary: $0.isEssential) }, byCategory: shown.ledgerEntries,
                                            pauses: pauses.map { ($0.status, $0.amount, $0.decidedAt) }, week: week, now: .now)
        List {
            Section {
                HStack {
                    Button { week = WeeklyCheckIn.week(before: week) } label: { Image(systemName: "chevron.left").padding(6) }.accessibilityLabel("Week before")
                    Spacer(); VStack { Text(title).bold(); if isThisWeek { Text("So far").font(.caption).foregroundStyle(.secondary) } }; Spacer()
                    Button { week = WeeklyCheckIn.week(containing: week.end) } label: { Image(systemName: "chevron.right").padding(6) }.accessibilityLabel("Week after").disabled(isThisWeek)
                }.buttonStyle(.borderless)
                VStack(alignment: .leading, spacing: 8) {
                    Text(isThisWeek && summary.count > 0 ? summary.headline.replacingOccurrences(of: "this week", with: "so far this week") : week.end <= .now ? summary.headline.replacingOccurrences(of: "this week", with: "that week") : summary.headline).font(.title3.bold())
                    Text(summary.note).font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityIdentifier("checkInSummary")
            }
            if summary.count > 0 || summary.weekBefore > 0.005 || summary.letGo.count > 0 {
                Section {
                    if summary.notNecessaryCount > 0 { LabeledContent("Nice to have", value: summary.notNecessary.money); LabeledContent("Everything else", value: (summary.spent - summary.notNecessary).money) }
                    if let top = summary.topCategory { LabeledContent("Most went to", value: "\(top.name), \(top.amount.money)") }
                    LabeledContent("The week before", value: summary.weekBefore.money)
                    if summary.letGo.count > 0 { Label("You paused and let go of \(summary.letGo.count) thing\(summary.letGo.count == 1 ? "" : "s"), keeping \(summary.letGo.amount.money).", systemImage: "pause.circle.fill").font(.subheadline).foregroundStyle(.green) }
                }
            }
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { tx in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) { Text(tx.title); Text("\(tx.date.formatted(.dateTime.weekday(.abbreviated))) · \(tx.splitParts.map(\.category).joined(separator: " + "))").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(tx.amount.moneyExact).font(.subheadline.bold())
                                if tx.amount > 0 {
                                    Button { tx.isEssential.toggle(); try? context.save() } label: { Label(tx.isEssential ? "Necessary" : "Nice to have", systemImage: tx.isEssential ? "checkmark" : "sparkles") }
                                        .font(.caption.bold()).buttonStyle(.bordered).tint(.marginInk)
                                        .accessibilityLabel("\(tx.title): \(tx.isEssential ? "necessary" : "nice to have")").accessibilityHint("Changes your answer")
                                }
                            }
                        }
                    }
                } header: { Text("This was…") } footer: { Text("Entries count as necessary until you say otherwise. Tap to change your answer.") }
            }
        }.navigationTitle("Weekly check-in")
    }
}
