import Foundation

/// Part of one purchase that belongs to a category. Whole cents, so the parts always add up exactly.
struct SplitPart: Codable, Equatable {
    var category: String
    var cents: Int
    var amount: Double { Double(cents) / 100 }
}

/// One purchase shared between categories of one ledger. The entry keeps its own category and full amount; what's saved
/// with it is only what goes to the *other* categories, and its own category gets the rest. So the parts add up to the
/// total by construction, even after the amount is changed by a version of the app that doesn't know about splits.
enum PurchaseSplit {
    private struct Stored: Codable { var scope: String; var parts: [SplitPart] }

    /// (An amount no one can have, say from Shortcuts, stops at the largest the app takes: converting it would crash.)
    static func cents(_ amount: Double) -> Int { amount.isFinite ? Int((min(max(amount, -Double.largestMoney), Double.largestMoney) * 100).rounded()) : 0 }

    /// - Parameter others: what goes to categories other than the entry's own. Nil (nothing to save) when there are none.
    static func encode(_ others: [SplitPart], scope: String) -> String? {
        guard !others.isEmpty else { return nil }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(Stored(scope: scope, parts: others))).flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func stored(_ text: String?) -> Stored? { text.flatMap { try? JSONDecoder().decode(Stored.self, from: Data($0.utf8)) } }

    /// The whole purchase by category, its own category first; one part when it isn't split. A saved split that no longer
    /// fits (the ledger was changed, or the total is now smaller than the parts) is ignored rather than guessed at.
    static func parts(amount: Double, category: String, stored text: String?, scope: String) -> [SplitPart] {
        let total = cents(amount), whole = [SplitPart(category: category, cents: total)]
        guard let saved = stored(text), saved.scope == scope, total != 0 else { return whole }
        let sign = total < 0 ? -1 : 1
        guard saved.parts.allSatisfy({ ($0.cents > 0) == (sign > 0) && $0.cents != 0 && $0.cents != .min && !$0.category.isEmpty }) else { return whole }
        var left = total * sign
        for part in saved.parts {
            let (rest, overflow) = left.subtractingReportingOverflow(part.cents * sign)
            guard !overflow, rest > 0 else { return whole }   // the entry's own category always keeps something
            left = rest
        }
        var result = [SplitPart(category: category, cents: left * sign)]
        for part in saved.parts {
            if let same = result.firstIndex(where: { $0.category == part.category }) { result[same].cents += part.cents } else { result.append(part) }
        }
        return result
    }

    /// The saved split after a personal category was renamed or its entries moved. Business categories are never renamed.
    static func renaming(_ text: String?, from old: String, to new: String) -> String? {
        guard var saved = stored(text), saved.scope == "personal", saved.parts.contains(where: { $0.category == old }) else { return text }
        for index in saved.parts.indices where saved.parts[index].category == old { saved.parts[index].category = new }
        return encode(saved.parts, scope: saved.scope)
    }

    static func categories(_ text: String?, scope: String) -> [String] {
        guard let saved = stored(text), saved.scope == scope else { return [] }
        return saved.parts.map(\.category)
    }
}

extension LedgerEntry {
    /// One entry per category for a split expense, so every total that groups by category honors the split.
    func split(_ stored: String?) -> [LedgerEntry] {
        guard !isIncome, stored != nil else { return [self] }
        let parts = PurchaseSplit.parts(amount: amount, category: category, stored: stored, scope: ledgerScope)
        guard parts.count > 1 else { return [self] }
        return parts.map { part in var entry = self; entry.category = part.category; entry.amount = part.amount; return entry }
    }
}

/// What the split form holds while it's being typed: rows for the other categories. The entry's own category takes the rest.
struct SplitDraft: Equatable {
    struct Row: Equatable, Identifiable {
        var id = UUID()
        var category: String
        var amount: String = ""
    }
    enum Problem: Equatable { case amountMissing, sameCategory(String), tooMuch }

    var rows: [Row] = []
    var isSplit: Bool { !rows.isEmpty }

    init(rows: [Row] = []) { self.rows = rows }
    /// - Parameter parts: `PurchaseSplit.parts`, the entry's own category first.
    init(parts: [SplitPart]) {
        rows = parts.dropFirst().map { Row(category: $0.category, amount: String(format: "%d.%02d", abs($0.cents) / 100, abs($0.cents) % 100)) }
    }

    /// The same split, however its rows were made.
    func isSame(as other: SplitDraft) -> Bool { rows.map(\.category) == other.rows.map(\.category) && rows.map(\.amount) == other.rows.map(\.amount) }

    func problem(total: Double, main: String, locale: Locale = .current) -> Problem? {
        var seen: Set<String> = [main], used = 0
        for row in rows {
            guard seen.insert(row.category).inserted else { return .sameCategory(row.category) }
            guard let value = Double(moneyInput: row.amount, locale: locale) else { return .amountMissing }
            used += PurchaseSplit.cents(value)
        }
        return !rows.isEmpty && used >= PurchaseSplit.cents(total) ? .tooMuch : nil
    }
    /// What's left for the entry's own category (rows not filled in yet count as nothing).
    func rest(total: Double, locale: Locale = .current) -> Double {
        Double(PurchaseSplit.cents(total) - rows.reduce(0) { $0 + PurchaseSplit.cents(Double(moneyInput: $1.amount, locale: locale) ?? 0) }) / 100
    }
    /// The text to save with the entry; nil when it isn't split. Call only when `problem` is nil.
    func stored(scope: String, isRefund: Bool, locale: Locale = .current) -> String? {
        PurchaseSplit.encode(rows.compactMap { row in
            Double(moneyInput: row.amount, locale: locale).map { SplitPart(category: row.category, cents: PurchaseSplit.cents($0) * (isRefund ? -1 : 1)) }
        }, scope: scope)
    }
}
