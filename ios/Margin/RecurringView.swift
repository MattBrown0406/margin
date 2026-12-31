import SwiftUI
import SwiftData

/// Plan › Bills: what's due before the next job pays, and the subscriptions and bills Margin found repeating.
struct RecurringChargesSection: View {
    @Environment(\.modelContext) private var context
    @Query private var settingsList: [FinanceSettings]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var trips: [MileageTrip]
    let transactions: [Transaction]; let categories: [BudgetCategory]; let bookedJobs: [BookedJob]

    private var settings: FinanceSettings? { FinanceSettings.pick(settingsList) }
    private var recurring: [RecurringCharge] {
        RecurringDetector.detect(entries: transactions.ledgerEntries, now: .now, ignoredKeys: Set(settings?.ignoredRecurringKeys ?? []))
    }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        let recurring = recurring, facts = MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: settings)
        let until = facts.nextIncome ?? Calendar.books.date(byAdding: .day, value: 30, to: .now) ?? .now
        let entries = facts.entries
        let taxLine = settings?.taxLineName ?? "Tax reserve"
        // Bills only: the tax line and sinking funds are set-asides (Assign Net covers them), not payments that leave.
        let bills = categories.compactMap { c -> (name: String, dueDay: Int, amount: Double, paidThisMonth: Bool)? in
            guard let day = c.dueDay, !c.isFund, c.name.caseInsensitiveCompare(taxLine) != .orderedSame else { return nil }
            return (c.name, day, c.monthlyLimit, BillPayments.isPaid(BillPayments.paid(c.name, dueDay: day, planned: c.monthlyLimit, in: .now, entries: entries, now: .now), planned: c.monthlyLimit))
        }
        let paidEarly = BillPayments.paidEarly(bills, entries: entries, now: .now)
        let upcoming = BillPayments.lessPartPayments(RecurringDetector.upcoming(recurring: recurring, bills: bills, paidEarly: paidEarly, now: .now, until: until), bills: bills, entries: entries, now: .now)
        let active = recurring.filter { !$0.mayHaveStopped }

        VStack(alignment: .leading, spacing: 12) {
            Text(facts.nextIncome.map { "Due before your next job pays (\($0.formatted(.dateTime.month(.abbreviated).day())))" } ?? "Due in the next 30 days").font(.title3.bold())
            Text("Personal bills and recurring charges.").font(.subheadline).foregroundStyle(.secondary)
            if upcoming.isEmpty { Text("Nothing else is due before then.").font(.subheadline).foregroundStyle(.secondary) }
            else {
                VStack(spacing: 8) {
                    ForEach(upcoming) { item in
                        HStack {
                            Text(item.isOverdue ? "Overdue" : item.date.formatted(.dateTime.month(.abbreviated).day())).font(.caption.bold())
                                .foregroundStyle(item.isOverdue ? Color.marginCoral : .primary).frame(width: 58, alignment: .leading)
                            Text(item.name).font(.subheadline); if !item.isBudgetBill { Image(systemName: "repeat").accessibilityLabel("repeats").font(.caption2).foregroundStyle(.secondary) }
                            Spacer(); Text(item.amount.money).font(.subheadline.bold())
                        }.accessibilityElement(children: .combine)
                    }
                    Divider()
                    HStack { Text("Total").bold(); Spacer(); Text(upcoming.reduce(0) { $0 + $1.amount }.money).bold() }
                }.marginCard()
            }

            HStack { Text("Recurring charges").font(.title3.bold()); Spacer(); Text("\(active.reduce(0) { $0 + $1.monthlyCost }.money)/mo").font(.subheadline.bold()) }
            Text("Found in your transactions. Check for ones you no longer use.").font(.subheadline).foregroundStyle(.secondary)
            if recurring.isEmpty { Text("Nothing repeating yet. Stabilis needs a few months of transactions (bank imports help).").font(.subheadline).foregroundStyle(.secondary) }
            ForEach(recurring) { charge in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(charge.name).font(.headline)
                            Text("\(charge.cadence.title) · \(charge.ledgerScope.capitalized) · \(charge.category)\(charge.isFixedAmount ? "" : " · varies")").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) { Text(charge.lastAmount.moneyExact).bold(); Text("≈ \(charge.monthlyCost.money)/mo").font(.caption).foregroundStyle(.secondary) }
                    }.accessibilityElement(children: .combine)
                    if let increase = charge.priceIncrease, let previous = charge.previousAmount {
                        Label("Went up \(increase.moneyExact) (was \(previous.moneyExact))", systemImage: "arrow.up.right").font(.caption.bold()).foregroundStyle(Color.marginCoral)
                    }
                    Text(charge.mayHaveStopped ? "No charge since \(charge.lastDate.formatted(date: .abbreviated, time: .omitted)); it may have stopped."
                         : charge.nextDate < Calendar.books.startOfDay(for: .now) ? "Expected around \(charge.nextDate.formatted(date: .abbreviated, time: .omitted)); not charged yet"
                         : "Next around \(charge.nextDate.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Not recurring") { ignore(charge.id) }.font(.caption.bold()).tint(.marginInk).accessibilityLabel("\(charge.name) is not recurring")
                }.marginCard()
            }
        }
        .task { _ = FinanceSettings.current(in: context) }
    }

    private func ignore(_ key: String) {
        let settings = FinanceSettings.current(in: context)
        if !settings.ignoredRecurringKeys.contains(key) { settings.ignoredRecurringKeys.append(key); try? context.save() }
    }
}
