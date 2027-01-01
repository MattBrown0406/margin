import Foundation
import SwiftData
import Testing
@testable import Margin

private struct Rng2: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }
private struct Field<T> { let get: (T) -> AnyHashable; let copy: (T, T) -> Void }
@MainActor private func f<T: AnyObject, V: Hashable>(_ kp: ReferenceWritableKeyPath<T, V>) -> Field<T> { Field(get: { AnyHashable($0[keyPath: kp]) }, copy: { from, to in to[keyPath: kp] = from[keyPath: kp] }) }

/// Two devices edit the plan while neither can reach iCloud. Then each field and record that only one of them changed goes to the other, as
/// iCloud does it. Both must show the same, and what one device would show that had made all the edits itself.
@MainActor @Suite struct TwoDeviceEditTests {
    @MainActor final class Dev {
        let container: ModelContainer
        var context: ModelContext { container.mainContext }
        init() throws { container = try ModelContainer(for: MarginStore.schema, configurations: [ModelConfiguration(UUID().uuidString, schema: MarginStore.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)]) }
        func all<T: PersistentModel>(_ t: T.Type) -> [T] { (try? context.fetch(FetchDescriptor<T>())) ?? [] }
        func line(_ n: String) -> BudgetCategory? { all(BudgetCategory.self).first { $0.name == n } }
        func carry() throws -> NetCarry.Carry {
            try context.save()
            return NetAssignment.carry(entries: all(Transaction.self).ledgerEntries, categories: all(BudgetCategory.self), allocations: all(NetAllocation.self), taxPayments: [], settings: FinanceSettings.pick(all(FinanceSettings.self)))
        }
        @discardableResult func tidy() throws -> Bool {
            let c = BudgetEditor.tidy(lines: all(BudgetCategory.self), goals: all(SavingsGoal.self), transactions: all(Transaction.self), changes: all(LineChange.self), in: context); try context.save(); return c
        }
    }
    private static func month(_ o: Int) -> Date { Calendar.books.date(byAdding: .month, value: o, to: Calendar.books.startOfMonth(for: .now))! }

    private static let lineF: [Field<BudgetCategory>] = [f(\.name), f(\.monthlyLimit), f(\.isFlexible), f(\.isFund), f(\.dueDay), f(\.fundBalance), f(\.fundBalanceDate), f(\.fundPaidJSON), f(\.createdAt), f(\.sortOrder), f(\.addedByHand), f(\.pastPlansJSON)]
    private static let txF: [Field<Transaction>] = [f(\.title), f(\.amount), f(\.date), f(\.category), f(\.isIncome), f(\.ledgerScope), f(\.incomeKind), f(\.splitsJSON)]
    private static let alF: [Field<NetAllocation>] = [f(\.batchID), f(\.date), f(\.monthStart), f(\.monthKey), f(\.target), f(\.kind), f(\.amount), f(\.byHand), f(\.paidOut), f(\.movedFrom)]
    private static let chF: [Field<LineChange>] = [f(\.kind), f(\.fromName), f(\.toName), f(\.removed), f(\.changedAt), f(\.pastPlansJSON), f(\.movedEntriesJSON), f(\.checkpointJSON)]
    private static let goF: [Field<SavingsGoal>] = [f(\.name), f(\.target), f(\.saved), f(\.targetDate), f(\.createdAt), f(\.addedByHand)]
    private static let seF: [Field<FinanceSettings>] = [f(\.createdAt), f(\.taxLineName), f(\.surplusTarget)]
    struct Base { var d: [String: [UUID: [AnyHashable]]] = [:] }

    private static func snap<T: PersistentModel>(_ x: Dev, _ id: KeyPath<T, UUID>, _ fs: [Field<T>]) -> [UUID: [AnyHashable]] { Dictionary(uniqueKeysWithValues: x.all(T.self).map { o in (o[keyPath: id], fs.map { $0.get(o) }) }) }
    private static func snapshot(_ x: Dev) -> Base { Base(d: ["l": snap(x, \BudgetCategory.id, lineF), "t": snap(x, \Transaction.id, txF), "a": snap(x, \NetAllocation.id, alF), "c": snap(x, \LineChange.id, chF), "g": snap(x, \SavingsGoal.id, goF), "s": snap(x, \FinanceSettings.id, seF)]) }
    private static func merge<T: PersistentModel>(_ a: Dev, _ b: Dev, _ base: [UUID: [AnyHashable]], _ id: ReferenceWritableKeyPath<T, UUID>, _ fs: [Field<T>], _ make: () -> T) {
        let ma = Dictionary(uniqueKeysWithValues: a.all(T.self).map { ($0[keyPath: id], $0) }), mb = Dictionary(uniqueKeysWithValues: b.all(T.self).map { ($0[keyPath: id], $0) })
        for key in Set(ma.keys).union(mb.keys) {
            switch (ma[key], mb[key]) {
            case let (x?, y?):
                let was = base[key]
                for (i, field) in fs.enumerated() where field.get(x) != field.get(y) { if let was, field.get(y) == was[i] { field.copy(x, y) } else { field.copy(y, x) } }
            case let (x?, nil): if base[key] != nil { a.context.delete(x) } else { let n = make(); n[keyPath: id] = key; fs.forEach { $0.copy(x, n) }; b.context.insert(n) }
            case let (nil, y?): if base[key] != nil { b.context.delete(y) } else { let n = make(); n[keyPath: id] = key; fs.forEach { $0.copy(y, n) }; a.context.insert(n) }
            default: break
            }
        }
    }
    private static func sync(_ a: Dev, _ b: Dev, _ base: Base) throws -> Base {
        try a.context.save(); try b.context.save()
        merge(a, b, base.d["l"] ?? [:], \BudgetCategory.id, lineF) { BudgetCategory(name: "", icon: "circle", monthlyLimit: 0, colorHex: "0") }
        merge(a, b, base.d["t"] ?? [:], \Transaction.id, txF) { Transaction(title: "", amount: 0, category: "") }
        merge(a, b, base.d["a"] ?? [:], \NetAllocation.id, alF) { NetAllocation(batchID: UUID(), date: .now, monthStart: .now, target: "", kind: "", amount: 0) }
        merge(a, b, base.d["c"] ?? [:], \LineChange.id, chF) { LineChange(kind: .line, from: "", to: nil, removed: false) }
        merge(a, b, base.d["g"] ?? [:], \SavingsGoal.id, goF) { SavingsGoal(name: "", target: 0, targetDate: .now) }
        merge(a, b, base.d["s"] ?? [:], \FinanceSettings.id, seF) { FinanceSettings() }
        try a.context.save(); try b.context.save()
        return snapshot(a)
    }
    enum Op: Sendable { case amount(String, Double), delete(String, String?), rename(String, String), kind(String, LineKind), typed(String, Double), add(String, Double, LineKind), give(String, Double), late(String, Double, Int), lateNet(Double, Int) }
    private static func apply(_ op: Op, _ x: Dev) throws {
        let c = x.context
        switch op {
        case let .amount(n, v): if let l = x.line(n) { BudgetEditor.edit(in: c) { BudgetEditor.keepPast(of: l); l.monthlyLimit = v } }
        case let .delete(n, to): if let l = x.line(n) { BudgetEditor.delete(l, movingTo: to.flatMap { x.line($0) }, in: c) }
        case let .rename(n, new): if let l = x.line(n) { BudgetEditor.rename(l, to: new, in: c) }
        case let .kind(n, k): if let l = x.line(n), l.kind != k { BudgetEditor.edit(in: c) { let was = l.kind, held = l.isFund ? l.fundBalance : nil; BudgetEditor.keepPast(of: l); l.isFund = k == .fund; l.isFlexible = k == .everyday; BudgetEditor.kindChanged(l, from: was, in: c); if k == .fund { BudgetEditor.balanceTyped(l, was: held, in: c) } } }
        case let .typed(n, v): if let l = x.line(n), l.isFund { BudgetEditor.edit(in: c) { let held = l.fundBalance; l.fundBalance = v; BudgetEditor.balanceTyped(l, was: held, in: c) } }
        case let .add(n, v, k): let l = BudgetCategory(name: n, icon: "circle", monthlyLimit: v, colorHex: "0"); BudgetEditor.edit(in: c) { c.insert(l); BudgetEditor.takeName(n, in: c); l.isFund = k == .fund; l.isFlexible = k == .everyday; l.addedByHand = true; BudgetEditor.startPlan(of: l, in: c); if k == .fund { BudgetEditor.balanceTyped(l, was: nil, in: c) } }
        case let .give(n, v): if let l = x.line(n), l.isFund { c.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: n, kind: "fund", amount: v)); l.fundBalance += v }
        case let .late(n, v, back): if x.line(n) != nil { c.insert(Transaction(title: "Late", amount: v, date: month(-back).addingTimeInterval(12 * 86_400), category: n, ledgerScope: "personal")) }
        case let .lateNet(v, back): c.insert(Transaction(title: "Late pay", amount: v, date: month(-back).addingTimeInterval(3 * 86_400), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net"))
        }
        try c.save()
    }
    private static func setUp(_ x: Dev, _ r: inout Rng2) throws {
        let c = x.context
        let specs: [(String, Double, LineKind)] = [("Rent", 1500, .fixed), ("Food", 800, .everyday), ("Car", 200, .fund), ("Trip", 100, .fund), ("Gym", 100, .fixed), ("Fun", 300, .everyday), ("Home", 150, .fund), ("Pet", 60, .fund)]
        for (i, s) in specs.enumerated() { let l = BudgetCategory(name: s.0, icon: "circle", monthlyLimit: s.1, colorHex: "0", isFlexible: s.2 == .everyday, isFund: s.2 == .fund); l.createdAt = month(-9).addingTimeInterval(Double(i)); c.insert(l) }
        func roll(_ q: ClosedRange<Int>) -> Double { Double(Int.random(in: q, using: &r)) }
        // (Net is put in on the day it's recorded, so never later than today: that matters in the first days of a month.)
        for back in 0...6 {
            c.insert(Transaction(title: "Pay", amount: roll(3300...4300), date: month(-back).addingTimeInterval(86_400), category: "Owner transfer", isIncome: true, ledgerScope: "personal", incomeKind: "net"))
            for s in specs { let l = x.line(s.0)!
                if s.2 == .fund { if roll(0...9) < 8 { let v = roll(10...Int(s.1)); c.insert(NetAllocation(batchID: UUID(), date: min(.now, month(-back).addingTimeInterval(9 * 86_400)), monthStart: month(-back), target: s.0, kind: "fund", amount: v)); l.fundBalance += v }; if back > 0, roll(0...9) < 2 { c.insert(Transaction(title: "Use", amount: roll(5...60), date: month(-back).addingTimeInterval(15 * 86_400), category: s.0, ledgerScope: "personal")) } }
                else if roll(0...9) < 9 { c.insert(Transaction(title: "Shop", amount: roll(Int(s.1) / 2...Int(s.1) * 11 / 10), date: month(-back).addingTimeInterval(5 * 86_400), category: s.0, ledgerScope: "personal")) }
            }
        }
        try c.save()
    }
    private static func ops(_ mine: [String], _ tag: String, _ r: inout Rng2, _ n: Int) -> [Op] {
        var out: [Op] = [], names = mine
        for i in 0..<n {
            func roll(_ q: ClosedRange<Int>) -> Double { Double(Int.random(in: q, using: &r)) }
            let name = names.randomElement(using: &r)!, others = names.filter { $0 != name }
            switch Int(roll(0...10)) {
            case 0...1: out.append(.amount(name, roll(0...900)))
            case 2...3 where names.count > 2: out.append(.delete(name, roll(0...9) < 6 ? others.randomElement(using: &r) : nil)); names.removeAll { $0 == name }
            case 4: let new = "\(tag)\(i)"; out.append(.rename(name, new)); names = names.map { $0 == name ? new : $0 }
            case 5...6: out.append(.kind(name, LineKind.allCases.randomElement(using: &r)!))
            case 7: out.append(.typed(name, roll(0...1200)))
            case 8: let new = "\(tag) new \(i)"; out.append(.add(new, roll(10...300), LineKind.allCases.randomElement(using: &r)!)); names.append(new)
            case 9: out.append(.give(name, roll(10...90)))
            default: out.append(.give(name, roll(10...90)))
            }
        }
        return out
    }
    private static func close(_ a: NetCarry.Carry, _ b: NetCarry.Carry) -> Bool {
        abs(a.money - b.money) < 0.02 && abs(a.unspent - b.unspent) < 0.02 && Set(a.held.keys).union(b.held.keys).allSatisfy { abs((a.held[$0] ?? 0) - (b.held[$0] ?? 0)) < 0.02 }
    }
    private static func total(_ c: NetCarry.Carry) -> Double { c.money + c.unspent + c.held.values.reduce(0, +) }

    /// The edits of A and of B, made in either order.
    nonisolated private static let cases: [(name: String, a: [Op], b: [Op])] = [
        ("a fund made a bill and a fund again", [.amount("Food", 700)], [.kind("Home", .fixed), .kind("Home", .fund)]),
        ("a fund made a bill", [.amount("Food", 700)], [.kind("Home", .fixed)]),
        ("a fund deleted into a bill just made a fund", [.amount("Food", 700)], [.kind("Gym", .fund), .delete("Pet", "Gym")]),
        ("a fund deleted into a new one", [.amount("Food", 700)], [.add("Vacation", 100, .fund), .delete("Pet", "Vacation")]),
        ("a fund deleted and its name used again", [.amount("Food", 700)], [.delete("Home", nil), .add("Home", 100, .fund)]),
        ("a fund deleted into another", [.amount("Food", 700)], [.delete("Home", "Pet")]),
        ("a fund renamed and its name used again", [.amount("Food", 700)], [.rename("Home", "House"), .add("Home", 50, .fund)]),
        ("a balance typed lower", [.amount("Food", 700)], [.typed("Home", 100)]),
        ("a balance typed higher", [.amount("Food", 700)], [.typed("Home", 2000)]),
        ("two funds that swap names", [.amount("Food", 700)], [.rename("Home", "X"), .rename("Pet", "Home"), .rename("X", "Pet")]),
        ("a line deleted into a fund, and renamed", [.delete("Food", "Car")], [.rename("Food", "Groceries")]),
        ("a line deleted, and renamed", [.delete("Food", nil)], [.rename("Food", "Groceries")]),
        ("a line deleted into another, and renamed", [.delete("Food", "Fun")], [.rename("Food", "Groceries")]),
        ("a fund deleted into another, and renamed", [.delete("Home", "Pet")], [.rename("Home", "House")]),
        ("a fund deleted into another, and deleted", [.delete("Car", "Trip")], [.delete("Car", nil)]),
        ("two funds deleted into each other", [.delete("Car", "Trip")], [.delete("Trip", "Car")]),
        ("a line renamed twice", [.rename("Food", "Groceries")], [.rename("Food", "Eats")]),
        ("a fund made a bill on both", [.kind("Home", .fixed)], [.kind("Home", .fixed)]),
        ("a fund made a bill, and its balance typed", [.kind("Home", .fixed)], [.typed("Home", 400)]),
    ]
    private static let removedTwice = ["a fund deleted into another, and renamed", "a fund deleted into another, and deleted"]
    @Test(arguments: cases.indices, [false, true]) func bothCount(index: Int, bFirst: Bool) throws {
        let (name, onA, onB) = Self.cases[index]; var r = Rng2(s: 0x1234567)
        let a = try Dev(), b = try Dev(), one = try Dev(), other = try Dev(); try Self.setUp(a, &r)
        for device in [b, one, other] { _ = try Self.sync(a, device, Base()) }
        var base = Self.snapshot(a)
        for (ops, device) in bFirst ? [(onB, b), (onA, a)] : [(onA, a), (onB, b)] { for op in ops { try Self.apply(op, device) } }
        for op in onA + onB { try Self.apply(op, one) }; for op in onB + onA { try Self.apply(op, other) }
        for _ in 1...2 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        let onlyA = try a.carry(), onlyB = try b.carry(), truths = [try one.carry(), try other.carry()]
        #expect(Self.close(onlyA, onlyB), "\(name): \(onlyA) and \(onlyB)")
        // A fund that's gone in two ways: one device moved what was put in it to the other fund, and one erased it. Nothing tells the rest of that
        // fund's balance from money typed in by hand, so it's taken at its word.
        guard !Self.removedTwice.contains(name) else { return }
        #expect(truths.contains { abs(Self.total($0) - Self.total(onlyA)) < 0.02 }, "\(name): \(Self.total(onlyA)) not \(truths.map(Self.total))")
        #expect(truths.contains { Self.close($0, onlyA) }, "\(name): \(onlyA) not \(truths)")
    }
    private static func drop(_ which: (Transaction) -> Bool, _ x: Dev) throws {
        let gone = x.all(Transaction.self).filter { !$0.isIncome && $0.date < month(0) && which($0) }
        BudgetEditor.deleting(gone, in: x.context); gone.forEach(x.context.delete); try x.context.save(); try x.tidy()
    }
    /// After both changed an amount, an old purchase that's deleted or recorded late counts where it would with one device.
    @Test(arguments: ["Rent", "Food", "Gym", "Car"], 1...3) func correctingAnOldMonthAfterBothEdited(name: String, back: Int) throws {
        for late in [false, true] {
            var r = Rng2(s: 0xABCDEF1); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r); try Self.apply(.late(name, 90, back), a)
            _ = try Self.sync(a, one, Base()); let base = try Self.sync(a, b, Base())
            for op in [Op.amount("Trip", 120), .amount("Fun", 280)] { try Self.apply(op, one) }
            try Self.apply(.amount("Trip", 120), a); try Self.apply(.amount("Fun", 280), b); _ = try Self.sync(a, b, base); try a.tidy()
            for x in [a, one] { if late { try Self.apply(.late(name, 70, back), x) } else { try Self.drop({ $0.title == "Late" }, x) } }
            let both = try a.carry(), alone = try one.carry(); #expect(Self.close(both, alone), "\(late ? "late" : "deleted"): \(both) not \(alone)")
        }
    }
    /// All of a line's old purchases deleted, though another device had renamed it, or they'd been moved from a deleted line: they're deleted, not moved.
    @Test(arguments: ["renamed", "moved"]) func deletingAllOfALinesOldPurchases(how: String) throws {
        var r = Rng2(s: 0xABCDEF1); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        _ = try Self.sync(a, one, Base()); let base = try Self.sync(a, b, Base()), ids = Set(a.all(Transaction.self).filter { $0.category == "Gym" }.map(\.id)); #expect(ids.count > 3)
        let start = try a.carry(); try Self.apply(.amount("Trip", 120), one); try Self.drop({ ids.contains($0.id) }, one); let more = Self.total(try one.carry()) - Self.total(start)
        if how == "renamed" { try Self.apply(.rename("Gym", "Club"), b); try Self.drop({ ids.contains($0.id) }, a); _ = try Self.sync(a, b, base); try a.tidy(); try b.tidy(); #expect(Self.close(try a.carry(), try b.carry())) }
        else { try Self.apply(.delete("Gym", "Fun"), a); try Self.drop({ ids.contains($0.id) }, a) }
        let now = Self.total(try a.carry()) - Self.total(start); #expect(abs(now - more) < 0.02, "\(now) not \(more)")
    }
    /// The same fund put in the same other one on both devices: what was in it came along once, next month as well.
    @Test(arguments: 1...6) func theSameMergeOnBothCountsOnce(seed: Int) throws {
        var r = Rng2(s: UInt64(seed) &* 0x9E3779B97F4A7C15 | 1); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        for (i, name) in ["Car", "Trip", "Car", "Trip"].enumerated() {
            let fund = a.line(name)!, cost = (fund.fundBalance / 4).rounded(.down); a.context.insert(Transaction(title: "Use \(i)", amount: cost, date: .now, category: name, ledgerScope: "personal"))
            if (seed + i) % 3 > 0 { try Self.apply(.typed(name, fund.fundBalance - cost), a) }
        }
        _ = try Self.sync(a, one, Base()); let base = try Self.sync(a, b, Base()), next = Calendar.books.date(byAdding: .month, value: 1, to: Calendar.books.startOfMonth(for: .now))!
        for device in [a, b, one] { try Self.apply(.delete("Car", "Trip"), device) }
        _ = try Self.sync(a, b, base); try a.tidy(); try b.tidy(); #expect(Self.close(try a.carry(), try b.carry())); #expect(abs(Self.total(try a.carry()) - Self.total(try one.carry())) < 0.02)
        #expect(abs(Self.total(NetAssignment.carry(in: a.context, now: next)) - Self.total(NetAssignment.carry(in: one.context, now: next))) < 0.02)
    }
    /// One device put it in yet another fund from there: what both moved is where that one has it, once, next month as well.
    @Test(arguments: 1...4, [false, true]) func theSameMergeAndOneMoreCountsOnce(seed: Int, bFirst: Bool) throws {
        var r = Rng2(s: UInt64(seed) &* 0x9E3779B97F4A7C15 | 1); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        for name in ["Car", "Trip", "Home"] { try Self.apply(.typed(name, a.line(name)!.fundBalance), a) }
        _ = try Self.sync(a, one, Base()); let base = try Self.sync(a, b, Base()), next = Calendar.books.date(byAdding: .month, value: 1, to: Calendar.books.startOfMonth(for: .now))!
        for device in bFirst ? [b, a, one] : [a, b, one] { try Self.apply(.delete("Car", "Trip"), device); if device !== b { try Self.apply(.delete("Trip", "Home"), device) } }
        var known = base; for _ in 1...2 { known = try Self.sync(a, b, known); try a.tidy(); try b.tidy() }
        let truth = Self.total(NetAssignment.carry(in: one.context, now: next))
        for device in [a, b] { let has = Self.total(NetAssignment.carry(in: device.context, now: next)); #expect(abs(has - truth) < 0.02, "\(has) not \(truth)") }
    }
    /// Edits both devices know of already count once, when each then makes one of its own.
    nonisolated private static let after: [(name: String, first: [Op], a: [Op], b: [Op])] = [
        ("a balance typed", [.typed("Home", 2000)], [.amount("Food", 700)], [.amount("Fun", 200)]),
        ("a fund deleted", [.delete("Home", nil)], [.amount("Food", 700)], [.amount("Fun", 200)]),
        ("a fund deleted into another", [.delete("Home", "Pet")], [.amount("Food", 700)], [.amount("Fun", 200)]),
        ("a fund made a bill", [.kind("Home", .fixed)], [.amount("Food", 700)], [.typed("Pet", 50)]),
        ("a new fund with a balance", [.add("Vacation", 100, .fund), .typed("Vacation", 900)], [.amount("Food", 700)], [.delete("Pet", nil)]),
        ("an amount", [.amount("Rent", 1400)], [.delete("Home", nil)], [.delete("Pet", nil)]),
        ("an amount and a balance", [.amount("Trip", 429), .typed("Car", 23)], [.amount("Rent", 1200)], [.kind("Home", .fixed)]),
    ]
    @Test(arguments: after.indices, [false, true]) func editsBothKnowCountOnce(index: Int, bFirst: Bool) throws {
        let (name, first, onA, onB) = Self.after[index]; var r = Rng2(s: 0x1234567)
        try Self.inTurns(name, [(first, []), bFirst ? (onB, onA) : (onA, onB), ([.amount("Gym", 90)], [.amount("Fun", 210)]), ([.typed("Car", 700)], [.typed("Trip", 20)])], &r)
    }
    @Test func randomEditsInTurns() throws {
        for seed in 1...30 {
            var r = Rng2(s: UInt64(seed * 1000 + 7) &* 0x9E3779B97F4A7C15 | 1), rounds: [([Op], [Op])] = [], a = ["Rent", "Food", "Car", "Trip"], b = ["Gym", "Fun", "Home", "Pet"]
            for turn in 0..<4 {
                func some(_ names: [String], _ tag: String) -> [Op] { Self.ops(names, tag + "\(turn) ", &r, 1) }
                let onA = some(a, "A"), onB = some(b, "B"); rounds.append((onA, onB))
                for op in onA + onB { switch op {
                    case let .delete(name, _): a.removeAll { $0 == name }; b.removeAll { $0 == name }
                    case let .rename(name, new): a = a.map { $0 == name ? new : $0 }; b = b.map { $0 == name ? new : $0 }
                    default: break
                } }
            }
            try Self.inTurns("seed \(seed): \(rounds)", rounds, &r)
        }
    }
    /// In each round both edit without knowing of the other's edits of it, and then they sync.
    private static func inTurns(_ name: String, _ rounds: [([Op], [Op])], _ r: inout Rng2) throws {
        let a = try Dev(), b = try Dev(), one = try Dev(); try setUp(a, &r); for device in [b, one] { _ = try sync(a, device, Base()) }
        var base = snapshot(a)
        for (turn, (onA, onB)) in rounds.enumerated() {
            for op in onA { try apply(op, a); try apply(op, one) }; for op in onB { try apply(op, b); try apply(op, one) }
            for _ in 1...2 { base = try sync(a, b, base); try a.tidy(); try b.tidy() }
            base = try sync(a, b, base)
            let onlyA = try a.carry(), onlyB = try b.carry(), truth = try one.carry()
            #expect(close(onlyA, onlyB) && close(onlyA, truth), "\(name), round \(turn + 1): \(onlyA) and \(onlyB) not \(truth)")
            let left = [a, one].map { NetAssignment.leftToAssign(in: $0.context) }; #expect(abs(left[0] - left[1]) < 0.02, "\(name), round \(turn + 1): left \(left)")
        }
    }
    /// However many edits one device made since, what both have counts once.
    @Test(arguments: [3, 16, 31, 32, 45]) func manyEditsSinceTheLastBothHave(count: Int) throws {
        var r = Rng2(s: 0x1234567)
        try Self.inTurns("\(count) edits", [([.typed("Home", 2000)], []), ((0..<count).map { .typed("Car", Double(100 + $0 * 7)) }, [.amount("Food", 700)]), ([.amount("Gym", 90)], [.typed("Pet", 10)])], &r)
    }
    @Test func manyEditsOnBothSinceTheLastBothHave() throws {
        var r = Rng2(s: 0x1234567)
        try Self.inTurns("both", [([.typed("Home", 2000)], []), ((0..<20).map { .typed("Car", Double(100 + $0 * 7)) }, (0..<20).map { .typed("Trip", Double(90 + $0 * 5)) }), ([.amount("Gym", 90)], [.typed("Pet", 10)])], &r)
    }
    /// Net given to the everyday lines together, which each device then moves or frees part of.
    nonisolated private static let shared: [(name: String, a: [Op], b: [Op])] = [
        ("the same line made a bill", [.kind("Food", .fixed)], [.kind("Food", .fixed)]),
        ("the same line made a fund", [.kind("Food", .fund)], [.kind("Food", .fund)]),
        ("two lines made bills", [.kind("Food", .fixed)], [.kind("Fun", .fixed)]),
        ("two lines made funds", [.kind("Food", .fund)], [.kind("Fun", .fund)]),
        ("one made a bill and one lowered", [.kind("Food", .fixed)], [.amount("Fun", 200)]),
        ("both lowered", [.amount("Food", 700)], [.amount("Fun", 200)]),
        ("one deleted and one lowered", [.delete("Food", nil)], [.amount("Fun", 200)]),
    ]
    @Test(arguments: shared.indices, [false, true]) func sharedNetCountsOnce(index: Int, spent: Bool) throws {
        let (name, onA, onB) = Self.shared[index]; var r = Rng2(s: 0x1234567)
        let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        if !spent { for tx in a.all(Transaction.self) where tx.date >= Self.month(0) && !tx.isIncome { a.context.delete(tx) } }
        a.context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: Self.month(0), target: NetAllocator.flexibleName, kind: "flexible", amount: 1100))
        for device in [b, one] { _ = try Self.sync(a, device, Base()) }
        var base = Self.snapshot(a)
        for op in onA { try Self.apply(op, a); try Self.apply(op, one) }; for op in onB { try Self.apply(op, b); if name.hasPrefix("the same") == false { try Self.apply(op, one) } }
        for _ in 1...3 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        let left = [a, b, one].map { NetAssignment.leftToAssign(in: $0.context) }
        #expect(abs(left[0] - left[1]) < 0.02 && abs(left[0] - left[2]) < 0.02, "\(name): left \(left)")
        #expect(try !a.tidy() && !b.tidy(), "\(name): settled")
    }
    /// Different lines on each, at random. Once both know everything, one more edit changes nothing either.
    @Test(arguments: 1...3) func randomEditsToDifferentLines(count: Int) throws {
        for seed in 1...20 {
            var r = Rng2(s: UInt64(seed * 1000 + count) &* 0x9E3779B97F4A7C15 | 1)
            let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r); _ = try Self.sync(a, b, Base()); _ = try Self.sync(a, one, Base())
            var base = Self.snapshot(a); let onA = Self.ops(["Rent", "Food", "Car", "Trip"], "A", &r, count), onB = Self.ops(["Gym", "Fun", "Home", "Pet"], "B", &r, count)
            for op in onA { try Self.apply(op, a); try Self.apply(op, one) }; for op in onB { try Self.apply(op, b); try Self.apply(op, one) }
            for _ in 1...2 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
            let synced = try a.carry(); #expect(try Self.close(synced, b.carry()) && Self.close(synced, one.carry()), "seed \(seed): \(onA) and \(onB): \(synced)")
            guard let line = a.all(BudgetCategory.self).filter({ !$0.isFund }).sorted(by: { $0.name < $1.name }).first else { continue }
            try Self.apply(.amount(line.name, line.monthlyLimit + 10), a); #expect(try Self.close(a.carry(), synced), "seed \(seed): then \(line.name)")
        }
    }

    private static func give(_ x: Dev, _ target: String, _ kind: String, _ amount: Double) { x.context.insert(NetAllocation(batchID: UUID(), date: .now, monthStart: month(0), target: target, kind: kind, amount: amount)) }
    private static func assigned(_ x: Dev) -> [String: Double] { Dictionary(x.all(NetAllocation.self).filter { $0.monthKey == Calendar.books.monthKey(for: .now) }.map { ("\($0.target) \($0.kind)", $0.amount) }, uniquingKeysWith: +) }

    /// A phone that gets both devices' edits before one of the lines, its new amount or a purchase takes nothing from what was assigned to it.
    @Test(arguments: ["Rent", "Food", "Gym", "purchase"], [false, true]) func whatHasNotArrivedKeepsItsNet(late: String, editedBefore: Bool) throws {
        var r = Rng2(s: 0x1234567); let a = try Dev(), b = try Dev(), c = try Dev(); try Self.setUp(a, &r)
        for tx in a.all(Transaction.self) where tx.date >= Self.month(0) && !tx.isIncome { a.context.delete(tx) }
        a.context.insert(Transaction(title: "Repair", amount: 1700, date: .now, category: "Rent", ledgerScope: "personal"))
        Self.give(a, "Rent", "planned", 1700); Self.give(a, NetAllocator.flexibleName, "flexible", 1100)
        if editedBefore { try Self.apply(.amount("Gym", 150), a) }
        var base = try Self.sync(a, b, Base())
        try Self.apply(.amount("Gym", 250), a); Self.give(a, "Gym", "planned", 250); try Self.apply(.amount("Pet", 70), b)
        for _ in 1...2 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        let whole = Self.assigned(a); #expect(whole["Rent planned"] == 1700 && whole["Gym planned"]! >= 250 && whole["\(NetAllocator.flexibleName) flexible"] == 1100)
        _ = try Self.sync(a, c, Base())
        switch late {
        case "purchase": c.context.delete(c.all(Transaction.self).first { $0.title == "Repair" }!)
        case "Gym": c.line("Gym")!.monthlyLimit = editedBefore ? 150 : 100
        default: c.context.delete(c.line(late)!)
        }
        try c.context.save(); let then = Self.snapshot(c)
        try c.tidy(); #expect(Self.assigned(c) == whole)
        _ = try Self.sync(a, c, then); try c.tidy(); try a.tidy()
        #expect(Self.assigned(c) == whole && Self.assigned(a) == whole)
    }
    /// What was done before or after the two edits doesn't keep the Net both moved from being put right.
    @Test(arguments: ["plain", "a purchase deleted", "the same line", "back to the first amount", "renamed", "another edit first"]) func netBothMovedIsPutRight(how: String) throws {
        var r = Rng2(s: 0x1234567); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        for tx in a.all(Transaction.self) where tx.date >= Self.month(0) && !tx.isIncome { a.context.delete(tx) }
        for (name, amount) in [("Food", 200.0), ("Rent", 5)] { a.context.insert(Transaction(title: name, amount: amount, date: .now, category: name, ledgerScope: "personal")) }
        Self.give(a, NetAllocator.flexibleName, "flexible", 1100); if how == "back to the first amount" { try Self.apply(.amount("Gym", 150), a) }
        for device in [b, one] { _ = try Self.sync(a, device, Base()) }; var base = Self.snapshot(a)
        var onA = [Op.kind("Food", .fixed)], onB = [Op.kind("Fun", .fixed)]
        switch how {
        case "the same line": onB = [.amount("Food", 700)]
        case "back to the first amount": onA.append(.amount("Gym", 100))
        case "renamed": onA.append(.rename("Gym", "Club")); onB.append(.amount("Gym", 120))
        default: break
        }
        for op in onA { try Self.apply(op, a); try Self.apply(op, one) }; for op in onB { try Self.apply(op, b); try Self.apply(op, one) }
        if how == "a purchase deleted" { for device in [b, one] { device.context.delete(device.all(Transaction.self).first { $0.title == "Rent" }!) } }
        if how == "another edit first" { base = try Self.sync(a, b, base); for device in [a, one] { try Self.apply(.amount("Pet", 90), device) } }
        for _ in 1...3 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        let left = [a, b, one].map { NetAssignment.leftToAssign(in: $0.context) }; #expect(abs(left[0] - left[2]) < 0.02 && abs(left[1] - left[2]) < 0.02, "\(how): \(left) \(Self.assigned(a)) \(Self.assigned(one))")
    }
    /// The same edit on both moves the same Net once.
    @Test(arguments: [Op.kind("Food", .fixed), .kind("Food", .fund), .delete("Food", nil)]) func theSameEditOnBothMovesNetOnce(op: Op) throws {
        var r = Rng2(s: 0x1234567); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        for tx in a.all(Transaction.self) where tx.date >= Self.month(0) && !tx.isIncome { a.context.delete(tx) }
        a.context.insert(Transaction(title: "Shop", amount: 200, date: .now, category: "Food", ledgerScope: "personal")); Self.give(a, NetAllocator.flexibleName, "flexible", 300)
        for device in [b, one] { _ = try Self.sync(a, device, Base()) }; var base = Self.snapshot(a)
        for device in [a, b, one] { try Self.apply(op, device) }
        for _ in 1...3 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        #expect(Self.assigned(a) == Self.assigned(one) && Self.assigned(b) == Self.assigned(one)); #expect(abs(NetAssignment.leftToAssign(in: a.context) - NetAssignment.leftToAssign(in: one.context)) < 0.02)
    }
    @Test func theSameTaxLineOnBothMovesNetOnce() throws {
        var r = Rng2(s: 0x1234567); let a = try Dev(), b = try Dev(), one = try Dev(); try Self.setUp(a, &r)
        for tx in a.all(Transaction.self) where tx.date >= Self.month(0) && !tx.isIncome { a.context.delete(tx) }
        let settings = FinanceSettings(); settings.taxLineName = "Rent"; a.context.insert(settings)
        a.context.insert(Transaction(title: "Tax", amount: 400, date: .now, category: "Rent", ledgerScope: "personal")); Self.give(a, "Rent", "tax", 900)
        for device in [b, one] { _ = try Self.sync(a, device, Base()) }; var base = Self.snapshot(a)
        for device in [a, b, one] { BudgetEditor.chooseTaxLine("Gym", settings: device.all(FinanceSettings.self)[0], in: device.context); try device.context.save() }
        for _ in 1...3 { base = try Self.sync(a, b, base); try a.tidy(); try b.tidy() }
        #expect(Self.assigned(a) == Self.assigned(one) && Self.assigned(b) == Self.assigned(one))
    }
    /// What an earlier version saved is still read when a later one keeps more.
    @Test func aMonthSavedWithFewerFieldsIsStillRead() throws {
        let old = #"{"month":"2026-11","state":{"carry":{"money":12.5}},"steps":[{"edits":[""],"state":{}}]}"#
        let point = try JSONDecoder().decode(NetCarry.Checkpoint.self, from: Data(old.utf8)); #expect(point.state.carry.money == 12.5 && point.steps.count == 1 && point.plans.isEmpty)
        var full = point; full.dropped = ["x"]; full.plans = [.init(edit: "", lines: ["1": .init(name: "Rent", kind: "fixed", amount: 1)])]; full.spent = ["1": 3]; full.state.gone = ["Car": "2026-10"]; full.state.carry.paysThisMonth = ["Car": 1]; full.ownThen = ["Car": 2]; full.typedThen = ["Car": Date(timeIntervalSince1970: 5)]
        #expect(try JSONDecoder().decode(NetCarry.Checkpoint.self, from: JSONEncoder().encode(full)) == full)
    }
}
