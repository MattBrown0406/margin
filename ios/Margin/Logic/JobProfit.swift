import Foundation

/// One intervention's economics: what the business received, what it spent on that job, and what
/// reached the personal account.
struct JobSummary: Equatable, Identifiable {
    var id: UUID { jobID }
    var jobID: UUID
    var title: String
    var date: Date
    var gross: Double
    var expenses: Double
    var transferred: Double
    /// The standard mileage deduction for its trips: a cost of the job on paper, not cash that left the business.
    var mileage: Double = 0

    var profit: Double { gross - expenses - mileage }
    var margin: Double? { gross > 0 ? profit / gross : nil }
}

enum JobProfit {
    /// Jobs (Gross receipts) dated in the requested year, newest first. Business expenses count toward a job
    /// when they carry its jobID; refunds are negative expenses and reduce the total.
    /// - Parameter trips: with bookings already resolved to their jobs (`MileageLog.resolve`).
    static func summaries(entries: [LedgerEntry], trips: [MileageEntry] = [], year: Int? = nil, calendar: Calendar = .current) -> [JobSummary] {
        entries.filter { entry in
            entry.isGross && entry.jobID != nil && (year.map { calendar.component(.year, from: entry.date) == $0 } ?? true)
        }
            .map { job in
                JobSummary(jobID: job.jobID!, title: job.title, date: job.date, gross: job.amount,
                           expenses: entries.filter { $0.isBusinessExpense && $0.jobID == job.jobID }.total,
                           transferred: entries.filter { $0.isNet && $0.jobID == job.jobID }.total,
                           mileage: MileageLog.summary(trips.filter { $0.jobID == job.jobID }, calendar: calendar).deduction)
            }
            .sorted { $0.date > $1.date }
    }

    struct Totals: Equatable {
        var jobs: Int
        var gross: Double
        var expenses: Double
        var mileage: Double = 0
        var profit: Double { gross - expenses - mileage }
        var averageProfit: Double { jobs > 0 ? profit / Double(jobs) : 0 }
        var best: JobSummary?
    }

    static func totals(_ summaries: [JobSummary]) -> Totals {
        Totals(jobs: summaries.count, gross: summaries.reduce(0) { $0 + $1.gross }, expenses: summaries.reduce(0) { $0 + $1.expenses },
               mileage: summaries.reduce(0) { $0 + $1.mileage },
               best: summaries.max { $0.profit < $1.profit })
    }
}

/// Business-ledger totals arranged like IRS Schedule C (Profit or Loss From Business). A starting point
/// for a tax preparer, not tax advice.
struct ScheduleCLine: Equatable {
    var line: String
    var label: String
    var amount: Double
    var note: String? = nil
}

struct ScheduleCReport: Equatable {
    var year: Int
    var grossReceipts: Double
    var lines: [ScheduleCLine]
    var totalExpenses: Double { lines.reduce(0) { $0 + $1.amount } }
    var netProfit: Double { grossReceipts - totalExpenses }
}

enum ScheduleC {
    /// Margin's business categories mapped to Schedule C expense lines. Anything unmapped is "Other expenses".
    static let lineForCategory: [String: (line: String, label: String)] = [
        "Marketing": ("8", "Advertising"),
        "Contractor": ("11", "Contract labor"),
        "Insurance": ("15", "Insurance (other than health)"),
        "Professional fees": ("17", "Legal and professional services"),
        "Travel": ("24a", "Travel"),
        "Lodging": ("24a", "Travel"),
        "Meals": ("24b", "Deductible meals"),
    ]
    static let otherLine = (line: "27b", label: "Other expenses")   // 27a is the energy-efficient buildings deduction
    /// Business meals are generally 50% deductible.
    static let mealsDeductibleShare = 0.5

    /// Line 9: the standard mileage rate times business miles.
    static let carLine = (line: "9", label: "Car and truck expenses")

    static func report(entries: [LedgerEntry], trips: [MileageEntry] = [], year: Int, calendar: Calendar = .current) -> ScheduleCReport {
        let inYear = entries.filter { calendar.component(.year, from: $0.date) == year }
        var spent: [String: (label: String, amount: Double, meals: Double)] = [:]
        for expense in inYear where expense.isBusinessExpense {
            let mapped = lineForCategory[expense.category] ?? otherLine
            var row = spent[mapped.line] ?? (mapped.label, 0, 0)
            if mapped.line == "24b" { row.meals += expense.amount; row.amount += (expense.amount * mealsDeductibleShare * 100).rounded() / 100 } else { row.amount += expense.amount }
            spent[mapped.line] = row
        }
        let order = ["8", "9", "11", "15", "17", "24a", "24b", "27b"]
        var lines = spent.sorted { (order.firstIndex(of: $0.key) ?? 99) < (order.firstIndex(of: $1.key) ?? 99) }.map { key, row in
            ScheduleCLine(line: key, label: row.label, amount: row.amount, note: key == "24b" ? "50% of \(row.meals.moneyExact) spent on meals" : nil)
        }
        let driven = MileageLog.summary(trips.filter { calendar.component(.year, from: $0.date) == year }, calendar: calendar)
        if driven.miles > 0 {
            let car = ScheduleCLine(line: carLine.line, label: carLine.label, amount: driven.deduction,
                                    note: "\(driven.miles.formatted(.number.precision(.fractionLength(0...2)))) miles at the IRS standard rate\(driven.usesFallback ? " (latest known rate; confirm the official one)" : "")")
            let place = lines.firstIndex { (order.firstIndex(of: $0.line) ?? 99) > (order.firstIndex(of: carLine.line) ?? 0) } ?? lines.endIndex
            lines.insert(car, at: place)
        }
        return ScheduleCReport(year: year, grossReceipts: inYear.filter(\.isGross).total, lines: lines)
    }
}
