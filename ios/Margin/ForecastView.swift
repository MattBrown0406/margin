import SwiftUI
import SwiftData

/// How far received money carries the plan over the next six months, with booked-but-unpaid jobs beside it.
struct ForecastView: View {
    @Environment(\.modelContext) private var context
    let day: Date
    let transactions: [Transaction]
    let categories: [BudgetCategory]
    let bookedJobs: [BookedJob]
    @State private var booking = false
    @Query private var allocations: [NetAllocation]
    @Query private var taxPayments: [EstimatedTaxPayment]
    @Query private var lineChanges: [LineChange]
    @Query private var trips: [MileageTrip]
    @Query private var settingsList: [FinanceSettings]
    @State private var payingJob: BookedJob?
    @State private var editingJob: BookedJob?

    private var openJobs: [BookedJob] { bookedJobs.filter(\.isOpen).sorted { $0.expectedDate < $1.expectedDate } }
    /// Unpaid bookings older than this are no longer listed as on their way.
    private var graceStart: Date { Calendar.books.date(byAdding: .day, value: -CashFlowForecast.overdueGraceDays, to: .now) ?? .distantPast }
    private var entries: [LedgerEntry] { transactions.ledgerEntries }
    /// Payments already recorded (Add, bank import) that look like a booking's; those bookings are no longer waiting.
    private var likelyPayments: [UUID: LedgerEntry] {
        CashFlowForecast.likelyPayments(for: openJobs.map(\.info), entries: entries, claimed: Set(bookedJobs.compactMap(\.paidJobID)))
    }
    private var facts: MoneyFacts {
        MoneyFacts(transactions: transactions, categories: categories, bookedJobs: bookedJobs, allocations: allocations, taxPayments: taxPayments, trips: trips, settings: FinanceSettings.pick(settingsList), months: 7)
    }

    /// Paid jobs whose Net transfers so far fall short, with what's still to come — shown so it's never invisible.
    private var awaitingTransfers: [(job: BookedJob, remaining: Double)] {
        let expected = Dictionary(BookedJob.expectedIncome(bookedJobs, entries: entries).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        // Only jobs the forecast still lists (within the overdue grace, measured from when the payment arrived), so
        // the caption below stays true.
        return bookedJobs.filter { $0.status == "paid" }.compactMap { job in expected[job.id].flatMap { $0.expectedDate >= graceStart ? (job, $0.expectedNet) : nil } }
            .sorted { $0.job.expectedDate < $1.job.expectedDate }
    }

    var body: some View {
        let _ = lineChanges.count     // a deleted line's plan may arrive from iCloud after the deletion
        // Include the following month when a four-week delay crosses the end of the calendar.
        let facts = facts, horizon = facts.forecast, likely = likelyPayments, awaiting = awaitingTransfers
        let months = Array(horizon.dropLast())
        VStack(alignment: .leading, spacing: 14) {
            Text("Only Net that has reached your personal account counts. Booked work is listed separately until it pays.").font(.subheadline).foregroundStyle(.secondary)
            CoverageCard(facts: facts)
            BookedCard(months: months)
            NavigationLink {
                let settings = FinanceSettings.pick(settingsList)
                PaymentDelayView(jobs: months.flatMap(\.jobs).filter { $0.expectedNet > 0 }, followingMonthJobs: horizon.last?.jobs ?? [],
                                 entries: entries, lines: categories.map(\.planLine),
                                 taxLine: settings?.taxLineName ?? "Tax reserve", ignoredMerchants: Set(settings?.ignoredRecurringKeys ?? []))
            } label: { Label("What if a payment is late?", systemImage: "calendar.badge.clock") }
            NavigationLink { LeanPlanView() } label: { Label("Lean-month plan", systemImage: "scissors") }.accessibilityIdentifier("leanPlan")
            VStack(spacing: 0) { ForEach(months) { ForecastMonthRow(month: $0); if $0.id != months.last?.id { Divider() } } }.marginCard()

            if !awaiting.isEmpty {
                Text("Waiting on transfers").font(.title3.bold())
                ForEach(awaiting, id: \.job.id) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack { Text(item.job.title).font(.headline); Spacer(); Text("\(item.remaining.money) Net not transferred yet").font(.subheadline.bold()) }
                        Text("It counts once it reaches your personal account. Done moving money for this job? Tell Stabilis so it’s no longer listed as on its way.").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button("Done transferring") { item.job.status = "settled"; try? context.save() }.buttonStyle(.bordered).tint(.marginInk)
                            Button("Edit") { editingJob = item.job }.buttonStyle(.bordered).tint(.marginInk).accessibilityLabel("Edit \(item.job.title)")
                        }
                    }.marginCard()
                }
            }
            HStack { Text("Booked jobs").font(.title3.bold()); Spacer(); Button { booking = true } label: { Label("Book a job", systemImage: "plus") }.font(.subheadline.bold()).tint(.marginInk) }
            if openJobs.isEmpty {
                ContentUnavailableView("Nothing booked", systemImage: "calendar.badge.plus", description: Text("Add jobs you’ve booked to keep them beside your plan until they pay."))
            }
            ForEach(openJobs) { job in
                let overdue = job.expectedDate < Calendar.books.startOfDay(for: .now)
                // A booking whose Gross has arrived keeps counting from the receipt date (see CashFlowForecast.expectedNet).
                let uncounted = job.expectedDate < graceStart && likely[job.id]?.isGross != true
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(job.title).font(.headline)
                            Text("Expected \(job.expectedDate.formatted(date: .abbreviated, time: .omitted))\(uncounted ? " · overdue, no longer listed as on its way" : overdue ? " · overdue" : "")")
                                .font(.caption).foregroundStyle(overdue ? Color.marginCoral : .secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) { Text(job.expectedGross.money).bold(); Text("≈ \(job.expectedNet.money) Net").font(.caption).foregroundStyle(.secondary) }
                    }
                    if let payment = likely[job.id] {
                        Label(payment.isGross
                              ? "Looks paid: \(payment.amount.money) Gross on \(payment.date.formatted(date: .abbreviated, time: .omitted)) (“\(payment.title)”). Its Net counts once you record the transfer."
                              : "Looks paid: \(payment.amount.money) Net on \(payment.date.formatted(date: .abbreviated, time: .omitted)) (“\(payment.title)”). It’s no longer listed as on its way.", systemImage: "checkmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { bookingActions(job, likely: likely[job.id]); Spacer(); bookingMenu(job) }
                        VStack(alignment: .leading) { bookingActions(job, likely: likely[job.id]); bookingMenu(job) }
                    }
                }.marginCard()
            }
        }
        .sheet(isPresented: $booking) { BookJobView(netRate: CashFlowForecast.historicalNetRate(entries: transactions.ledgerEntries, now: .now)) }
        .sheet(item: $editingJob) { BookJobView(netRate: nil, job: $0) }
        .sheet(item: $payingJob) { job in
            MarkJobPaidView(job: job, recordedPayments: recordedPayments(near: job))
        }
    }

    @ViewBuilder private func bookingActions(_ job: BookedJob, likely: LedgerEntry?) -> some View {
        if let payment = likely {
            Button("That’s it") { job.status = "paid"; job.paidJobID = payment.jobID; try? context.save() }.buttonStyle(.borderedProminent).tint(.marginInk)
            Button("Not this one") { if let id = payment.jobID { job.ignoredPaymentIDs.append(id); try? context.save() } }.buttonStyle(.bordered)
        } else {
            Button("Mark paid") { payingJob = job }.buttonStyle(.borderedProminent).tint(.marginInk)
        }
        Button("Edit") { editingJob = job }.buttonStyle(.bordered).tint(.marginInk).accessibilityLabel("Edit or reschedule \(job.title)")
    }
    private func bookingMenu(_ job: BookedJob) -> some View {
        Menu { Button("Cancel booking", role: .destructive) { job.status = "cancelled"; try? context.save() } } label: { Image(systemName: "ellipsis").padding(8) }.accessibilityLabel("More for \(job.title)")
    }
}

extension ForecastView {
    /// Recorded payments near a booking's date that no other booking has claimed, so Mark paid can link one
    /// instead of recording the same payment twice: Gross receipts, and Net transfers with no recorded Gross
    /// (for people who only track their personal account).
    func recordedPayments(near job: BookedJob) -> [Transaction] {
        let claimed = Set(bookedJobs.compactMap(\.paidJobID))
        let grossJobIDs = Set(transactions.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap(\.jobID))
        let from = Calendar.books.date(byAdding: .day, value: -60, to: job.expectedDate) ?? .distantPast
        let to = Calendar.books.date(byAdding: .day, value: 60, to: job.expectedDate) ?? .distantFuture
        return transactions.filter { tx in
            guard tx.isIncome, let id = tx.jobID, !claimed.contains(id), tx.date >= from, tx.date <= to else { return false }
            return tx.incomeKind == "gross" || (tx.incomeKind == "net" && !grossJobIDs.contains(id))
        }
            .sorted { abs($0.date.timeIntervalSince(job.expectedDate)) < abs($1.date.timeIntervalSince(job.expectedDate)) }
    }
}

/// How far received money goes. Never a warning: a month that isn't funded yet is normal when pay comes per job.
struct CoverageCard: View {
    let facts: MoneyFacts
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: facts.coverage.nextMonth == nil ? "checkmark.seal.fill" : "calendar").font(.title2).foregroundStyle(Color.marginInk)
            VStack(alignment: .leading, spacing: 4) {
                if facts.tracksPay {
                    Text(facts.coverage.headline(now: .now)).font(.headline)
                    if let detail = facts.coverage.detail(now: .now) { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                    if facts.carry.money > 0.005 { Text("Includes \(facts.carry.money.money) still here from earlier months.").font(.caption).foregroundStyle(.secondary) }
                    if facts.coverage.nextMonth.map({ Calendar.books.isSameMonth($0, .now) }) == true, facts.unspentLastMonth >= 1 {
                        Text("Last month’s everyday money looks \(facts.unspentLastMonth.money) unspent. Safe to Spend can use it; it isn’t counted here, in case some spending wasn’t recorded.").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Record a Net transfer to see how far it goes.").font(.headline)
                    Text("Use Add when money reaches your personal account.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }.frame(maxWidth: .infinity, alignment: .leading).marginCard().accessibilityElement(children: .combine).accessibilityIdentifier("coverage")
    }
}

/// Work that's booked or scheduled, kept apart from money that has arrived.
struct BookedCard: View {
    let months: [ForecastMonth]
    var body: some View {
        let booked = CashFlowForecast.booked(months)
        if booked > 0.005 {
            // Only a month that's covered with everything before it covered too.
            let through = months.allSatisfy({ $0.planned <= 0 }) ? nil : months.prefix { $0.cumulativeIfPaid >= -0.005 }.last
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) { Text("Booked, not received yet").font(.subheadline); Spacer(); Text(booked.money).font(.subheadline.bold()) }
                Text(through.map { "If it all pays on time, your plan would be covered through \($0.monthStart.formatted(.dateTime.month(.wide)))." } ?? "It isn’t counted above.").font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading).marginCard().accessibilityElement(children: .combine).accessibilityIdentifier("booked")
        }
    }
}

private struct ForecastMonthRow: View {
    let month: ForecastMonth
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(month.monthStart.formatted(.dateTime.month(.wide).year())).font(.subheadline.bold())
                Spacer()
                Text(month.isCovered ? "Covered" : "\(month.stillNeeded.money) to go").font(.subheadline.bold()).foregroundStyle(month.isCovered ? Color.green : .primary)
            }
            Text("Plan \(month.planned.money)" + (month.isCovered || month.covered <= 0.005 ? "" : ", \(month.covered.money) covered")).font(.caption).foregroundStyle(.secondary)
            if month.expectedNet > 0.005 { Text("Booked, not received yet: \(month.expectedNet.money)").font(.caption).foregroundStyle(.secondary) }
            if !month.overdueJobs.isEmpty { Text("Includes \(month.overdueJobs.count) overdue job\(month.overdueJobs.count == 1 ? "" : "s")").font(.caption2).foregroundStyle(Color.marginCoral) }
        }.padding(.vertical, 9).accessibilityElement(children: .combine)
    }
}

struct BookJobView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    /// Share of Gross that has reached the personal account historically; pre-fills the Net estimate.
    let netRate: Double?
    /// The booking being changed; nil books a new one. Changing one keeps the record itself, so its payment, the
    /// payments marked "not this one" and its place in the forecast all stay attached.
    var job: BookedJob? = nil
    @State private var recorded = false
    /// What the booking had when the sheet opened.
    @State private var shown: (title: String, gross: String, net: String, date: Date)?
    @State private var problem: String?
    @State private var title = ""; @State private var gross = ""; @State private var net = ""; @State private var date = Date()
    /// The last Net estimate Margin filled in; once the person types something else, stop overwriting it.
    @State private var autoNet = ""
    @State private var netEdited = false

    private var rate: Double { netRate ?? 0.6 }
    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty && Double(moneyInput: gross) != nil && (job == nil ? net.isEmpty || Double(moneyInput: net) != nil : planningNumber(net) != nil)
    }

    var body: some View {
        if let job, job.modelContext == nil || job.isDeleted { Color.clear.onAppear { dismiss() } } else if job != nil { editForm } else { addForm }
    }

    private var editForm: some View { NavigationStack { Form {
        Section("Job") {
            TextField("Job or client", text: $title).accessibilityIdentifier("bookingTitle")
            DatePicker("Expected to pay", selection: $date, displayedComponents: .date)
        }
        Section {
            amountField("Expected Gross", $gross, id: "bookingGross")
            amountField("Expected Net", $net, id: "bookingNet")
        } footer: {
            Text(job?.status == "paid" ? "This job has paid. Net is the total you expect to reach your personal account for it, transfers already made included."
                 : "Net is what you still expect to reach your personal account. It’s listed as booked, and counts once it arrives.")
        }
    }.numberPadDone().navigationTitle("Edit booking").saveProblem($problem).navigationBarTitleDisplayMode(.inline)
     .onAppear {
        guard let job, shown == nil else { return }
        title = job.title; gross = String(format: "%.2f", job.expectedGross); net = String(format: "%.2f", job.expectedNet); date = job.expectedDate
        shown = (title, gross, net, date)
     }
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { saveEdit() }.disabled(!canSave) }
     } } }
    private func amountField(_ title: String, _ text: Binding<String>, id: String) -> some View {
        LabeledContent(title) { TextField("0", text: text).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel(title).accessibilityIdentifier(id) }
    }
    private func saveEdit() {
        // What the person left alone takes what the booking has now: another device may have changed it while this was open.
        if let job, job.modelContext != nil, !job.isDeleted, let shown {
            if title == shown.title { title = job.title }
            if gross == shown.gross { gross = String(format: "%.2f", job.expectedGross) }
            if net == shown.net { net = String(format: "%.2f", job.expectedNet) }
            if date == shown.date { date = job.expectedDate }
            self.shown = (job.title, String(format: "%.2f", job.expectedGross), String(format: "%.2f", job.expectedNet), job.expectedDate)
        }
        guard let job, job.modelContext != nil, !job.isDeleted, let grossValue = Double(moneyInput: gross), let netValue = planningNumber(net) else { return }
        job.title = title.trimmingCharacters(in: .whitespaces); job.expectedGross = grossValue; job.expectedNet = netValue
        if date != job.expectedDate { job.expectedDate = Calendar.books.entryDate(for: date) }
        close()
    }

    private var addForm: some View { NavigationStack { Form {
        Section("Job") {
            TextField("Job or client", text: $title)
            TextField("Expected Gross", text: $gross).keyboardType(.decimalPad)
                .onChange(of: gross) { if !netEdited, let value = Double(moneyInput: gross) { autoNet = String(format: "%.0f", value * rate); net = autoNet } }
            DatePicker("Expected to pay", selection: $date, displayedComponents: .date)
        }
        Section {
            TextField("Expected Net to personal", text: $net).keyboardType(.decimalPad).onChange(of: net) { netEdited = !net.isEmpty && net != autoNet }
        } footer: {
            Text(netRate.map { "Pre-filled at \(Int(($0 * 100).rounded()))% of Gross, what has reached your personal account over the last year." } ?? "Pre-filled at 60% of Gross until Stabilis learns your usual transfer.")
        }
        Section { Button("Book job") { save() }.frame(maxWidth: .infinity).bold().disabled(!canSave) }
    }.numberPadDone().navigationTitle("Book a job").saveProblem($problem).toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } } } }

    private func save() {
        guard let grossValue = Double(moneyInput: gross) else { return }
        let netValue = Double(moneyInput: net) ?? (grossValue * rate).rounded()
        guard !recorded else { return }     // a second tap while the sheet closes
        recorded = true
        context.insert(BookedJob(title: title.trimmingCharacters(in: .whitespaces), expectedGross: grossValue, expectedNet: netValue, expectedDate: date))
        close()
    }
    private func close() { problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false } }
}

/// Turns a booked job into the real Gross receipt (and optionally its first Net transfer).
struct MarkJobPaidView: View {
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let job: BookedJob
    let recordedPayments: [Transaction]
    @State private var gross = ""; @State private var date = Date(); @State private var net = ""; @State private var netDate = Date()
    @State private var existingJobID: UUID?
    @State private var incomeType = IncomeTypes.unsorted
    @State private var recorded = false
    @State private var problem: String?

    private var canSave: Bool { existingJobID != nil || (Double(moneyInput: gross) != nil && (net.isEmpty || Double(moneyInput: net) != nil)) }

    /// iCloud can take this record away while the sheet is open; reading it then could crash.
    var body: some View {
        if job.modelContext == nil || job.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        if !recordedPayments.isEmpty {
            Section {
                Picker("Payment", selection: $existingJobID) {
                    Text("Record a new payment").tag(UUID?.none)
                    ForEach(recordedPayments) { tx in Text("\(tx.incomeKind == "net" ? "Net" : "Gross") · \(tx.title) · \(tx.amount.money) · \(tx.date.formatted(date: .abbreviated, time: .omitted))").tag(tx.jobID) }
                }
            } header: { Text("Already recorded?") } footer: { Text("If this payment came in through Add or a bank import, link it so it isn’t counted twice.") }
        }
        if existingJobID == nil {
        Section("Received by business") { IncomeTypePicker(type: $incomeType); TextField("Gross received", text: $gross).keyboardType(.decimalPad); DatePicker("Date received", selection: $date, displayedComponents: .date) }
        Section { TextField("Net transferred personal", text: $net).keyboardType(.decimalPad); DatePicker("Transfer date", selection: $netDate, displayedComponents: .date) }
            header: { Text("Net transfer — optional") } footer: { Text("Leave blank until money actually moves to your personal account.") }
        }
        Section { Button(existingJobID == nil ? "Record payment" : "Link payment") { save() }.frame(maxWidth: .infinity).bold().disabled(!canSave) }
    }.numberPadDone().navigationTitle(job.title).saveProblem($problem).onAppear { gross = String(format: "%.2f", job.expectedGross) }
     .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } } } }

    private func save() {
        guard job.modelContext != nil, !job.isDeleted else { dismiss(); return }
        if let existingJobID {
            job.status = "paid"; job.paidJobID = existingJobID
            close(); return
        }
        guard let grossValue = Double(moneyInput: gross) else { return }
        guard !recorded else { return }     // a second tap while the sheet closes
        recorded = true
        let jobID = UUID()
        context.insert(Transaction(title: job.title, amount: grossValue, date: date, category: incomeType, isIncome: true, ledgerScope: "business", incomeKind: "gross", jobID: jobID))
        if let netValue = Double(moneyInput: net) { context.insert(Transaction(title: job.title, amount: netValue, date: netDate, category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net", jobID: jobID)) }
        job.status = "paid"; job.paidJobID = jobID
        close()
    }
    private func close() { problem = BudgetEditor.saveProblem(context); if problem == nil { dismiss() } else { recorded = false } }
}
