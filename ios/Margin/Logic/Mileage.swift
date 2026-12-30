import Foundation

/// The IRS optional standard mileage rate for business use of a car, by the date driven.
/// Source: irs.gov/tax-professionals/standard-mileage-rates and the releases named on each row (checked December 30, 2026).
/// No 2027 rate has been announced as of that date, so none is listed here; `on(_:)` falls back to the newest known rate
/// and marks it unpublished rather than guessing at a number the IRS hasn't released.
struct MileageRate: Equatable {
    /// "2026-07-01": the first and last day it applies to, the same in every time zone.
    var from: String
    var through: String
    /// Tenths of a cent per mile, so 72.5 cents is exact.
    var tenthsOfCent: Int
    var source: String

    var perMile: Double { Double(tenthsOfCent) / 1000 }
    /// "72.5¢"
    var label: String { (tenthsOfCent % 10 == 0 ? "\(tenthsOfCent / 10)" : "\(tenthsOfCent / 10).\(tenthsOfCent % 10)") + "¢" }

    /// Newest first. Add the next year's each December, when the IRS announces it.
    static let published: [MileageRate] = [
        MileageRate(from: "2026-07-01", through: "2026-12-31", tenthsOfCent: 760, source: "IRS IR-2026-29"),
        MileageRate(from: "2026-01-01", through: "2026-06-30", tenthsOfCent: 725, source: "IRS IR-2025-128"),
        MileageRate(from: "2025-01-01", through: "2025-12-31", tenthsOfCent: 700, source: "IRS IR-2024-312"),
        MileageRate(from: "2024-01-01", through: "2024-12-31", tenthsOfCent: 670, source: "IRS IR-2023-239"),
        MileageRate(from: "2023-01-01", through: "2023-12-31", tenthsOfCent: 655, source: "IRS IR-2022-234"),
    ]

    /// The rate for a day. `isPublished` is false when the IRS rate for that day isn't in this version of the app; the
    /// nearest one known is used as a stand-in and must be labelled that way.
    static func on(_ day: Date, calendar: Calendar = .current) -> (rate: MileageRate, isPublished: Bool) {
        let key = calendar.dayKey(for: day)
        if let match = published.first(where: { $0.from <= key && key <= $0.through }) { return (match, true) }
        return (key > published[0].through ? published[0] : published[published.count - 1], false)
    }
}

/// One drive for work. `miles` is the whole distance, there and back when it was a round trip.
struct MileageEntry: Equatable, Identifiable {
    var id = UUID()
    var date: Date
    var miles: Double
    var purpose: String = ""
    /// The job it was for: a paid job's id, or a booking's until that booking pays.
    var jobID: UUID? = nil

    /// The standard-rate deduction, to the cent. A deduction, not money spent: it never touches a balance.
    func deduction(calendar: Calendar = .current) -> Double {
        // Hundredths of a mile times tenths of a cent, rounded once.
        let hundredths = (max(0, miles) * 100).rounded()
        return (hundredths * Double(MileageRate.on(date, calendar: calendar).rate.tenthsOfCent) / 1000).rounded() / 100
    }
}

enum MileageLog {
    static let maxMiles = 5_000.0

    /// "42", "42.5" or "1,204": miles to two decimals, nil when it isn't a sensible distance for one trip.
    static func miles(_ text: String, locale: Locale = .current) -> Double? {
        guard text.rangeOfCharacter(from: .decimalDigits) != nil, !text.contains(where: { "$€£¥₹".contains($0) }),
              let value = Double(moneyInput: text, locale: locale), value <= maxMiles else { return nil }
        return value
    }
    static func total(oneWay: Double, roundTrip: Bool) -> Double { ((oneWay * (roundTrip ? 2 : 1)) * 100).rounded() / 100 }

    /// Trips logged for a booking belong to its job once it has paid.
    static func resolve(_ trips: [MileageEntry], paidJobs: [UUID: UUID]) -> [MileageEntry] {
        trips.map { trip in var trip = trip; if let id = trip.jobID, let job = paidJobs[id] { trip.jobID = job }; return trip }
    }

    struct Summary: Equatable {
        var miles = 0.0
        var deduction = 0.0
        /// Some trips fall on days whose IRS rate this version doesn't have.
        var usesFallback = false
    }
    static func summary(_ trips: [MileageEntry], calendar: Calendar = .current) -> Summary {
        Summary(miles: (trips.reduce(0) { $0 + $1.miles } * 100).rounded() / 100,
                deduction: (trips.reduce(0) { $0 + $1.deduction(calendar: calendar) } * 100).rounded() / 100,
                usesFallback: trips.contains { !MileageRate.on($0.date, calendar: calendar).isPublished })
    }

    /// Words in a business expense that suggest the cost of running a car, which the standard rate already includes.
    /// Parking and tolls aren't among them: those are deductible on top.
    private static let carWords: Set<String> = ["gas", "gasoline", "fuel", "diesel", "chevron", "exxon", "exxonmobil", "mobil", "arco", "texaco", "valero", "sunoco", "citgo", "conoco", "maverik", "wawa",
                                                "sheetz", "tire", "tires", "autozone", "midas", "mechanic", "geico"]
    private static let carPhrases = ["oil change", "jiffy lube", "car wash", "auto repair", "car repair", "car insurance", "auto insurance", "les schwab", "auto parts", "circle k", "car payment", "lease payment", "shell oil", "shell service", "phillips 66", "valvoline"]

    static func looksLikeCarCost(_ title: String) -> Bool {
        let words = title.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        if words.contains("parking") || words.contains("toll") || words.contains("tolls") { return false }
        let text = " " + words.joined(separator: " ") + " "
        return words.contains(where: carWords.contains) || words == ["shell"] || carPhrases.contains { text.contains(" \($0) ") }
    }
    /// Business expenses in the same years as the trips that may be counted twice.
    static func possibleDoubleCounts(expenses: [LedgerEntry], trips: [MileageEntry], calendar: Calendar = .current) -> [LedgerEntry] {
        let years = Set(trips.map { calendar.component(.year, from: $0.date) })
        return expenses.filter { $0.isBusinessExpense && $0.amount > 0 && years.contains(calendar.component(.year, from: $0.date)) && looksLikeCarCost($0.title) }
    }
}

extension Sequence where Element == MileageEntry {
    func driven(through day: Date, calendar: Calendar = .current) -> [MileageEntry] {
        let end = calendar.endOfDay(for: day)
        return filter { $0.date < end }
    }
}
