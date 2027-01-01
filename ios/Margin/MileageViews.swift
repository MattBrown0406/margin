import SwiftUI
import SwiftData

/// Drives for work and the standard mileage deduction they add up to.
struct MileageView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \MileageTrip.date, order: .reverse) private var trips: [MileageTrip]
    @Query(sort: \Transaction.date, order: .reverse) private var transactions: [Transaction]
    @Query private var bookedJobs: [BookedJob]
    @State private var year = Calendar.books.component(.year, from: .now)
    @State private var adding = false
    @State private var editing: MileageTrip?
    @State private var editingTx: Transaction?

    private func yearOf(_ date: Date) -> Int { Calendar.books.component(.year, from: date) }

    var body: some View {
        let entries = trips.entries(bookings: bookedJobs), mine = entries.filter { yearOf($0.date) == year }
        let summary = MileageLog.summary(mine), byID = Dictionary(trips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let jobs = jobNames
        let years = Set(trips.map { yearOf($0.date) } + [yearOf(.now), year]).sorted(by: >)
        let carCosts = transactions.filter { !$0.isIncome && $0.ledgerScope == "business" && $0.amount > 0 && yearOf($0.date) == year && MileageLog.looksLikeCarCost($0.title) }
        List {
            Section {
                if years.count > 1 { Picker("Year", selection: $year) { ForEach(years, id: \.self) { Text(String($0)).tag($0) } } }
                VStack(alignment: .leading, spacing: 6) {
                    Text("\(String(year)) DEDUCTION").font(.caption.bold()).foregroundStyle(.secondary)
                    Text(summary.deduction.money).font(.system(.largeTitle, design: .rounded).bold())
                    Text("\(summary.miles.formatted(.number.precision(.fractionLength(0...1)))) business miles").font(.subheadline).foregroundStyle(.secondary)
                }.padding(.vertical, 4).accessibilityElement(children: .combine).accessibilityIdentifier("mileageTotal")
                Button { adding = true } label: { Label("Log a drive", systemImage: "plus.circle.fill") }.accessibilityIdentifier("logDrive")
            } footer: { Text("Lowers your taxable profit on Schedule C and each job’s profit. It isn’t money spent, so no balance changes.") }
            if !mine.isEmpty, !carCosts.isEmpty {
                Section {
                    Label("These may be counted twice", systemImage: "exclamationmark.triangle.fill").font(.subheadline.bold()).foregroundStyle(Color.marginCoral)
                    ForEach(carCosts.prefix(8)) { tx in
                        Button { editingTx = tx } label: { HStack { VStack(alignment: .leading) { Text(tx.title); Text(tx.date.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary) }; Spacer(); Text(tx.amount.moneyExact) }.contentShape(Rectangle()) }.buttonStyle(.plain)
                    }
                    if carCosts.count > 8 { Text("…and \(carCosts.count - 8) more.").font(.caption) }
                } footer: { Text("The standard rate already includes gas, repairs, insurance and wear. If these were for the car you logged, tap one and change it to Personal, or delete it. Parking and tolls can stay. A rental car’s costs can stay too, but don’t log its miles.") }
            }
            if !mine.isEmpty {
                Section("Drives") {
                    ForEach(mine) { entry in
                        if let trip = byID[entry.id] {
                            Button { editing = trip } label: { row(trip, entry, job: entry.jobID.flatMap { jobs[$0] }) }.buttonStyle(.plain)
                        }
                    }.onDelete { offsets in offsets.compactMap { byID[mine[$0].id] }.forEach(context.delete); try? context.save() }
                }
            }
            Section {
                ForEach(MileageRate.published.filter { $0.from.hasPrefix(String(year)) }, id: \.from) { rate in
                    LabeledContent { Text("\(rate.label) a mile").bold() } label: { VStack(alignment: .leading) { Text(period(rate)); Text(rate.source).font(.caption).foregroundStyle(.secondary) } }
                }
                if !MileageRate.published.contains(where: { $0.from.hasPrefix(String(year)) }) { Text(MileageRateNote.text(year: year)).font(.subheadline).foregroundStyle(Color.marginCoral) }
                if let url = URL(string: "https://www.irs.gov/tax-professionals/standard-mileage-rates") { Link("IRS standard mileage rates", destination: url) }
            } header: { Text("IRS rate for \(String(year))") } footer: { Text("For a car you own or lease and use for work; commuting doesn’t count. To use this rate for a car you own, you generally have to choose it in the car’s first year in business. A planning figure, not tax advice; check with your tax preparer.") }
        }
        .navigationTitle("Mileage")
        .sheet(isPresented: $adding) { TripEditView(trip: nil, jobs: jobChoices(for: nil)) }
        .sheet(item: $editing) { TripEditView(trip: $0, jobs: jobChoices(for: $0)) }
        .sheet(item: $editingTx) { TransactionEditView(tx: $0) }
    }

    private func period(_ rate: MileageRate) -> String {
        func day(_ key: String) -> String { ISO8601DateFormatter.marginDate.date(from: key)?.formatted(.dateTime.month(.abbreviated).day()) ?? key }
        return "\(day(rate.from)) – \(day(rate.through))"
    }
    private func row(_ trip: MileageTrip, _ entry: MileageEntry, job: String?) -> some View {
        let rate = MileageRate.on(trip.date)
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(trip.purpose).font(.subheadline.bold())
                Text([trip.date.formatted(date: .abbreviated, time: .omitted), trip.destination.isEmpty ? nil : trip.destination, job].compactMap { $0 }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                Text("\(trip.miles.formatted(.number.precision(.fractionLength(0...1)))) miles\(trip.isRoundTrip ? " round trip" : "") at \(rate.rate.label)\(rate.isPublished ? "" : " (latest known rate)")").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(); Text(entry.deduction().moneyExact).font(.subheadline.bold())
        }.contentShape(Rectangle())
    }

    private var jobNames: [UUID: String] {
        Dictionary(transactions.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap { tx in tx.jobID.map { ($0, tx.title) } } + bookedJobs.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
    }
    /// Paid jobs from the last year and bookings still to pay, plus whichever one the drive is already on.
    private func jobChoices(for trip: MileageTrip?) -> [TripEditView.Job] {
        let cutoff = Calendar.books.date(byAdding: .year, value: -1, to: .now) ?? .distantPast
        let paid = transactions.filter { $0.isIncome && $0.incomeKind == "gross" && $0.jobID != nil && ($0.date >= cutoff || $0.jobID == trip?.jobID) }
            .map { TripEditView.Job(id: $0.jobID!, name: "\($0.title) · \($0.date.formatted(date: .abbreviated, time: .omitted))") }
        let booked = bookedJobs.filter { $0.isOpen || $0.id == trip?.jobID }.sorted { $0.expectedDate < $1.expectedDate }
            .map { TripEditView.Job(id: $0.id, name: "\($0.title) · \($0.isOpen ? "booked for" : "booking,") \($0.expectedDate.formatted(date: .abbreviated, time: .omitted))") }
        return booked + paid
    }
}

enum MileageRateNote {
    static func text(year: Int) -> String {
        let used = MileageRate.on(Calendar.books.date(from: DateComponents(year: year, month: 1, day: 1)) ?? .now).rate
        return "This version of Stabilis doesn’t have the IRS rate for \(String(year)). It uses \(used.label), the nearest one it knows, as a stand-in, so treat the deduction as an estimate until you update the app or check irs.gov."
    }
}

struct TripEditView: View {
    struct Job: Identifiable, Hashable { let id: UUID; let name: String }
    @Environment(\.dismiss) private var dismiss; @Environment(\.modelContext) private var context
    let trip: MileageTrip?; let jobs: [Job]
    @State private var date = Date.now; @State private var miles = ""; @State private var roundTrip = false
    @State private var purpose = ""; @State private var destination = ""; @State private var jobID: UUID?
    @State private var saved = false
    @State private var loaded = false; @State private var error: String?
    /// What the drive had when the sheet opened.
    @State private var shown: Fields?

    private struct Fields: Equatable {
        var date: Date, miles: String, roundTrip: Bool, purpose: String, destination: String, jobID: UUID?
        init(_ trip: MileageTrip) {
            date = trip.date; roundTrip = trip.isRoundTrip; purpose = trip.purpose; destination = trip.destination; jobID = trip.jobID
            miles = String(format: "%.2f", trip.isRoundTrip ? trip.miles / 2 : trip.miles)
        }
    }

    private var total: Double? { MileageLog.miles(miles).map { MileageLog.total(oneWay: $0, roundTrip: roundTrip) } }
    private var reason: String { purpose.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if let trip, trip.modelContext == nil || trip.isDeleted { Color.clear.onAppear { dismiss() } } else { form }
    }
    private var form: some View { NavigationStack { Form {
        Section {
            DatePicker("Date", selection: $date, in: ...Date.now, displayedComponents: .date)
            LabeledContent(roundTrip ? "Miles one way" : "Miles") { TextField("0", text: $miles).keyboardType(.decimalPad).multilineTextAlignment(.trailing).accessibilityLabel("Miles").accessibilityIdentifier("tripMiles") }
            Toggle("Round trip", isOn: $roundTrip).accessibilityIdentifier("roundTrip")
            if let total {
                let rate = MileageRate.on(date), entry = MileageEntry(date: date, miles: total)
                LabeledContent("\(total.formatted(.number.precision(.fractionLength(0...2)))) miles at \(rate.rate.label)", value: entry.deduction().moneyExact).bold().accessibilityIdentifier("tripDeduction")
                if !rate.isPublished { Text(MileageRateNote.text(year: Calendar.books.component(.year, from: date))).font(.caption).foregroundStyle(Color.marginCoral) }
            } else if !miles.isEmpty { Text("Enter miles as a number, up to \(Int(MileageLog.maxMiles).formatted()) for one drive.").font(.caption).foregroundStyle(Color.marginCoral) }
        } footer: { Text(roundTrip ? "Enter the distance there; Stabilis counts it both ways." : "The IRS rate for the date you drove is used.") }
        Section {
            TextField("Purpose, e.g. client visit", text: $purpose).accessibilityIdentifier("tripPurpose")
            TextField("Where to (optional)", text: $destination).accessibilityIdentifier("tripDestination")
            Picker("For job", selection: $jobID) {
                Text("Not tied to a job").tag(UUID?.none)
                ForEach(jobs) { Text($0.name).tag(Optional($0.id)) }
                if let jobID, !jobs.contains(where: { $0.id == jobID }) { Text("A job no longer listed").tag(Optional(jobID)) }
            }
        } footer: { Text("The IRS asks for the date, miles, place and purpose of each drive.") }
        if let error { Text(error).foregroundStyle(.red) }
    }.numberPadDone().navigationTitle(trip == nil ? "Log a drive" : "Edit drive").navigationBarTitleDisplayMode(.inline).onAppear(perform: load)
     .toolbar {
        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(total == nil || reason.isEmpty) }
     } } }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let trip else { return }
        let now = Fields(trip); shown = now
        date = now.date; miles = now.miles; roundTrip = now.roundTrip; purpose = now.purpose; destination = now.destination; jobID = now.jobID
    }
    /// What the person left alone takes what the drive has now: another device may have changed it while this was open.
    private func takeNewer() {
        guard let trip, trip.modelContext != nil, !trip.isDeleted, let shown, case let now = Fields(trip), now != shown else { return }
        if date == shown.date { date = now.date }
        if miles == shown.miles, roundTrip == shown.roundTrip { miles = now.miles; roundTrip = now.roundTrip }      // one distance
        if purpose == shown.purpose { purpose = now.purpose }
        if destination == shown.destination { destination = now.destination }
        if jobID == shown.jobID { jobID = now.jobID }
        self.shown = now
    }
    private func save() {
        takeNewer()
        guard let total, !reason.isEmpty, !saved else { return }     // a second tap while the sheet closes
        let place = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trip {
            guard trip.modelContext != nil, !trip.isDeleted else { dismiss(); return }
            if date != trip.date { trip.date = Calendar.books.entryDate(for: date) }
            trip.miles = total; trip.isRoundTrip = roundTrip; trip.purpose = reason; trip.destination = place; trip.jobID = jobID
        } else { context.insert(MileageTrip(date: date, miles: total, isRoundTrip: roundTrip, purpose: reason, destination: place, jobID: jobID)) }
        do { try BudgetEditor.save(context); saved = true; dismiss() } catch { self.error = "That wasn’t saved. \(BudgetEditor.tryAgain)" }
    }
}
