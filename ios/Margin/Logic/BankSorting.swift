import Foundation

/// What a job payment (Gross) was for. Stored as the income entry's category; no total depends on it.
enum IncomeTypes {
    static let all = ["Interventions", "Travel reimbursement", "Coaching", "Consulting"]
    /// A payment nobody has given a type yet.
    static let unsorted = "Job income"
    static let options = all + [unsorted]
    /// The type an entry has now. Payments recorded before there were types ("Intervention income") have none.
    static func type(of category: String) -> String { all.contains(category) ? category : unsorted }

    /// Gross received by type, in the order above; nothing until something has a type.
    static func totals(_ entries: [LedgerEntry]) -> [(type: String, amount: Double)] {
        let byType = Dictionary(grouping: entries.filter(\.isGross)) { type(of: $0.category) }
        guard byType.keys.contains(where: { $0 != unsorted }) else { return [] }
        return options.compactMap { name in byType[name].map { (name, $0.total) } }
    }
}

/// What Claude made of a bank transaction that waits for review: a suggestion, until the person imports it.
struct SortedTransaction: Codable, Equatable {
    var id: String
    /// The ledger its account had when it was sorted. The answer means nothing in the other one.
    var ledger: String
    /// "expense", "income" (to the business), "pay" (to personal), "refund" or "transfer".
    var kind: String
    var category: String?
    var sure: Bool

    /// Whether it still answers the question: the account may have changed ledgers, or a budget line its name.
    func fits(ledger now: String, incoming: Bool, options: [String]) -> Bool {
        guard ledger == now else { return false }
        switch kind {
        case "transfer": return true
        case "pay": return incoming && now == "personal"
        case "income": return incoming && now == "business" && category.map(IncomeTypes.all.contains) == true
        case "expense", "refund": return incoming == (kind == "refund") && category.map(options.contains) == true
        default: return false
        }
    }
    /// The Gross, Net or Refund choice it stands for. A transfer is none of them: it's one to skip.
    var creditKind: String? { ["income": "gross", "pay": "net", "refund": "refund"][kind] }
}

enum BankSorting {
    /// The most the service takes at once.
    static let batch = 50
    /// Names the service accepts: it counts in UTF-16, and takes up to 100 of up to 80.
    static func names(_ all: [String]) -> [String] {
        Array(all.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf16.count <= 80 }.prefix(100))
    }
}
