import SwiftUI
import SwiftData

/// The budget summary sent to Ask Stabilis: totals and category names only, never transactions or merchants.
struct AskContext: Encodable {
    struct Category: Encodable { let name: String; let planned: Double; let spentThisMonth: Double }
    struct Bill: Encodable { let name: String; let amount: Double; let dueDay: Int }
    struct Month: Encodable { let month: String; let stillHereFromEarlier: Double; let receivedNet: Double; let planned: Double; let stillNeeded: Double; let receivedLeftAfterPlan: Double; let bookedNotReceived: Double }
    struct Reserve: Encodable { let saved: Double; let target: Double }
    struct Purchase: Encodable { let description: String; let amount: Double; let month: String }

    let today: String
    let safeToSpendToday: Double
    let dailyAllowance: Double
    /// Flexible money that's really here, and what the plan has left on paper.
    let flexibleLeftThisMonth: Double
    let flexibleLeftInPlan: Double
    let planStillWaitingForPay: Double
    /// Money that went past the plan, spent or saved, so it isn't there for the rest of it.
    let wentPastPlan: Double
    let daysLeftInMonth: Int
    let monthlyPlan: Double
    /// Tells the assistant that only `bookedNotReceived` is money still to come; older app versions mixed it into their totals.
    let incomeCounted = "receivedOnly"
    let flexibleCategories: [Category]
    let bills: [Bill]
    let forecast: [Month]
    let peaceNumber: Reserve?
    let purchase: Purchase
    let verdict: AffordabilityVerdict
}

private struct AskResponse: Decodable { let answer: String }

/// Works out the money once for the form below, not again for each letter typed in it.
struct AffordView: View {
    let transactions: [Transaction]
    let categories: [BudgetCategory]
    let bookedJobs: [BookedJob]
    let goals: [SavingsGoal]
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var settingsList: [FinanceSettings]
    @Query private var trips: [MileageTrip]
    var body: some View {
        AffordForm(categories: categories, goals: goals, facts: MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips,
                                                                           settings: FinanceSettings.pick(settingsList)))
    }
}

private struct AffordForm: View {
    @Environment(\.dismiss) private var dismiss
    let categories: [BudgetCategory]
    let goals: [SavingsGoal]
    let facts: MoneyFacts

    @State private var what = ""
    @State private var amount = ""
    @State private var monthOffset = 0
    @State private var answer: String?
    @State private var asking = false
    @State private var askError: String?
    @Query private var lineChanges: [LineChange]
    /// Ask Stabilis sends budget details to an outside AI provider, so the first use asks permission.
    @AppStorage("askAssistantConsent") private var askConsent = false
    @State private var confirmingAsk = false

    private var now: Date { .now }
    private var targetMonth: Date { Calendar.books.date(byAdding: .month, value: monthOffset, to: Calendar.books.startOfMonth(for: now)) ?? now }
    private var verdict: AffordabilityVerdict? {
        guard let value = Double(moneyInput: amount) else { return nil }
        let safe = SafeToSpend.compute(entries: facts.entries, lines: facts.lines, funding: facts.funding, now: now)
        return Affordability.evaluate(amount: value, in: targetMonth, now: now, safe: safe, forecast: facts.forecast, tracksPay: facts.tracksPay)
    }

    var body: some View { NavigationStack { Form {
        Section("What is it?") {
            TextField("Flight to Denver, new tires…", text: $what)
            TextField("Amount", text: $amount).keyboardType(.decimalPad)
            Picker("When", selection: $monthOffset) {
                ForEach(0..<6, id: \.self) { offset in
                    Text(offset == 0 ? "This month" : (Calendar.books.date(byAdding: .month, value: offset, to: now) ?? now).formatted(.dateTime.month(.wide).year())).tag(offset)
                }
            }
        }
        if let verdict {
            Section {
                Label(verdict.headline, systemImage: icon(verdict.level)).font(.headline).foregroundStyle(color(verdict.level))
                ForEach(verdict.details, id: \.self) { Text($0).font(.subheadline) }
            } header: { Text("Stabilis says") } footer: { Text("Based on your flexible budget and money you’ve received. Booked work is never counted. Your Peace Number is never counted as spendable.") }
            Section {
                if let answer { Text(answer).font(.subheadline) }
                if let askError { Text(askError).font(.subheadline).foregroundStyle(.red) }
                if MarginAPI.signedIn() != nil {
                    Button { if askConsent { Task { await ask(verdict) } } else { confirmingAsk = true } } label: { Label(answer == nil ? "Ask Stabilis for a plan" : "Ask again", systemImage: "sparkles") }.disabled(asking)
                    if asking { ProgressView() }
                } else {
                    NavigationLink("Sign in to get a personal plan") { AccountView() }
                }
            } header: { Text("Ask Stabilis") } footer: { Text("Sends a summary of your budget totals and this purchase, never your transactions, to Claude, an AI model by Anthropic, to write the plan.") }
        }
    }.numberPadDone().navigationTitle("Can I afford it?")
     // On the Form, not a Section: a presentation attached inside a Form section never shows.
     .alert("Share with Anthropic’s AI?", isPresented: $confirmingAsk) {
         Button("Share and ask") { askConsent = true; if let verdict { Task { await ask(verdict) } } }
         Button("Cancel", role: .cancel) {}
     } message: {
         Text("To answer, Stabilis sends your budget totals, bills, forecast and this purchase to Claude, an AI model made by Anthropic. Your transactions and bank details are never sent.")
     }
     .onChange(of: amount) { answer = nil; askError = nil }.onChange(of: monthOffset) { answer = nil; askError = nil }.onChange(of: what) { answer = nil; askError = nil }
     .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } } } }

    private func icon(_ level: AffordabilityVerdict.Level) -> String { switch level { case .comfortable: "checkmark.circle.fill"; case .tight: "exclamationmark.circle.fill"; case .notYet: "clock.fill" } }
    private func color(_ level: AffordabilityVerdict.Level) -> Color { switch level { case .comfortable: .green; case .tight: .orange; case .notYet: .marginCoral } }

    private func ask(_ verdict: AffordabilityVerdict) async {
        guard let api = MarginAPI.signedIn(), let value = Double(moneyInput: amount) else { return }
        asking = true; askError = nil; defer { asking = false }
        let askedAmount = amount, askedMonth = monthOffset, askedWhat = what
        let description = String(what.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        let monthLabel = monthOffset == 0 ? "this month" : targetMonth.formatted(.dateTime.month(.wide).year())
        let question = "Can I afford \(description.isEmpty ? "this" : description) for \(value.moneyExact) \(monthOffset == 0 ? "this month" : "in \(monthLabel)")?"
        do {
            let encoder = JSONEncoder()
            // Calendar days in the person's time zone; .iso8601 is UTC and can shift a month start into the previous month.
            encoder.dateEncodingStrategy = .formatted(ISO8601DateFormatter.marginDate)
            let data = try encoder.encode(context(verdict: verdict, description: description.isEmpty ? "Unnamed purchase" : description, amount: value))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            let reply = try await api.request("/v1/ask", method: "POST", body: ["question": question, "context": json], timeout: 60, as: AskResponse.self).answer
            // Ignore a reply for a purchase the person has since changed.
            guard amount == askedAmount, monthOffset == askedMonth, what == askedWhat else { return }
            answer = reply
        } catch { if amount == askedAmount, monthOffset == askedMonth, what == askedWhat { askError = error.localizedDescription } }
    }

    private func context(verdict: AffordabilityVerdict, description: String, amount: Double) -> AskContext {
        let calendar = Calendar.books, iso = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()   // UTC by default: "today" would be tomorrow after 5 PM Pacific
        let monthSpend = facts.entries.filter { $0.isPersonalExpense && calendar.isSameMonth($0.date, now) && $0.date < calendar.endOfDay(for: now) && !$0.undoesPurchase(before: calendar.startOfMonth(for: now)) }
        let goal = goals.main(lineChanges.history(.goal))
        // The service takes a limited summary: in a very long budget, the lines that matter least to the answer are left out.
        let largest = categories.sorted { ($0.monthlyLimit, $1.name) > ($1.monthlyLimit, $0.name) }
        let safe = SafeToSpend.compute(entries: facts.entries, lines: facts.lines, funding: facts.funding, now: now)
        return AskContext(
            today: now.formatted(iso), safeToSpendToday: safe.safeToday, dailyAllowance: safe.dailyAllowance,
            flexibleLeftThisMonth: safe.flexibleHere, flexibleLeftInPlan: safe.flexibleLeft, planStillWaitingForPay: safe.awaitingPay, wentPastPlan: safe.beyondPlan, daysLeftInMonth: safe.daysLeft, monthlyPlan: categories.reduce(0) { $0 + $1.monthlyLimit },
            flexibleCategories: largest.filter(\.isFlexible).prefix(35).sorted { $0.name < $1.name }.map { c in .init(name: c.name, planned: c.monthlyLimit, spentThisMonth: monthSpend.filter { $0.category == c.name }.total) },
            bills: largest.filter { $0.dueDay != nil }.prefix(35).compactMap { c in c.dueDay.map { .init(name: c.name, amount: c.monthlyLimit, dueDay: $0) } }.sorted { $0.dueDay < $1.dueDay },
            forecast: facts.forecast.map { .init(month: $0.monthStart.formatted(.dateTime.year().month(.twoDigits)), stillHereFromEarlier: $0.carriedIn, receivedNet: $0.receivedNet, planned: $0.planned, stillNeeded: $0.stillNeeded, receivedLeftAfterPlan: max(0, $0.cumulative), bookedNotReceived: $0.expectedNet) },
            peaceNumber: goal.map { .init(saved: $0.saved, target: $0.target) },
            purchase: .init(description: description, amount: amount, month: targetMonth.formatted(.dateTime.year().month(.twoDigits))),
            verdict: verdict)
    }
}
