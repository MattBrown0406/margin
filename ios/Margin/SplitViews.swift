import SwiftUI

/// Shares one purchase between categories. The entry's own category takes whatever the others don't, so it always adds up.
/// Used inside a form section and on a bank review card.
struct SplitEditor: View {
    @Binding var draft: SplitDraft
    /// Nil until a valid amount is typed.
    let total: Double?
    let main: String
    let options: [String]

    @FocusState private var typing: SplitDraft.Row.ID?
    @Environment(\.scrollToSplitField) private var scrollTo

    private func choices(for row: SplitDraft.Row) -> [String] { options.contains(row.category) ? options : options + [row.category] }
    private var unused: String? { let used = Set(draft.rows.map(\.category) + [main]); return options.first { !used.contains($0) } }

    var body: some View {
        if draft.isSplit {
            HStack { Text(main); Spacer(); Text(total.map { draft.rest(total: $0).moneyExact } ?? "—").bold() }
                .accessibilityElement(children: .combine).accessibilityIdentifier("splitRest").accessibilityHint("Gets what the other categories don’t")
            ForEach($draft.rows) { $row in
                Picker("Category", selection: $row.category) { ForEach(choices(for: row), id: \.self) { Text($0).tag($0) } }
                HStack {
                    TextField("Amount", text: $row.amount).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).focused($typing, equals: row.id)
                        .accessibilityLabel("Amount for \(row.category)").accessibilityIdentifier("splitAmount")
                    Button { draft.rows.removeAll { $0.id == row.id } } label: { Image(systemName: "minus.circle.fill").foregroundStyle(Color.marginCoral).padding(6) }
                        .buttonStyle(.borderless).accessibilityLabel("Remove \(row.category) from the split")
                }.id("split-\(row.id)")
            }
            if let message { Text(message).font(.caption).foregroundStyle(Color.marginCoral) }
            if let unused { Button { draft.rows.append(.init(category: unused)) } label: { Label("Add another category", systemImage: "plus.circle").fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading) }.buttonStyle(.borderless) }
            Button("Don’t split") { draft.rows = [] }.buttonStyle(.borderless)
                // Forms don't scroll a field this far down all the way above the number pad by themselves.
                .task(id: typing) {
                    guard let typing else { return }
                    try? await Task.sleep(for: .milliseconds(400))      // once the keyboard is up
                    if !Task.isCancelled { scrollTo("split-\(typing)") }
                }
        } else if let unused {
            Button { draft.rows = [.init(category: unused)] } label: { Label("Split across categories", systemImage: "arrow.triangle.branch") }
                .buttonStyle(.borderless).accessibilityIdentifier("splitPurchase")
        }
    }

    private var message: String? {
        guard let total else { return "Enter the full amount first." }
        switch draft.problem(total: total, main: main) {
        case .sameCategory(let name): return "\(name) is listed twice."
        case .tooMuch: return "The parts come to the whole \(total.moneyExact) or more. Leave some for \(main)."
        case .amountMissing: return draft.rows.contains { !$0.amount.isEmpty && Double(moneyInput: $0.amount) == nil } ? "Check the amounts." : nil
        case nil: return nil
        }
    }
}

extension SplitDraft {
    func isValid(total: Double?, main: String) -> Bool { !isSplit || total.map { problem(total: $0, main: main) == nil } ?? false }
}

private struct ScrollToSplitField: EnvironmentKey { static let defaultValue: (String) -> Void = { _ in } }
extension EnvironmentValues {
    var scrollToSplitField: (String) -> Void { get { self[ScrollToSplitField.self] } set { self[ScrollToSplitField.self] = newValue } }
}
extension View {
    /// Around a form or scroll view with a `SplitEditor` in it: keeps the amount being typed in view.
    func keepsSplitFieldInView() -> some View {
        ScrollViewReader { proxy in environment(\.scrollToSplitField) { id in withAnimation { proxy.scrollTo(id, anchor: .center) } } }
    }
}
