import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct MarginXLSXDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "xlsx") ?? .data
    static var readableContentTypes: [UTType] { [contentType] }
    private var data: Data

    init(transactions: [Transaction], categories: [BudgetCategory], trips: [MileageTrip], bookings: [BookedJob]) {
        data = XLSXExporter.makeWorkbook(transactions: transactions, categories: categories, trips: trips, bookings: bookings)
    }

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private enum WorkbookCell {
    case text(String)
    case number(Double)
    /// A plain number, not money (miles).
    case quantity(Double)
}

private struct WorkbookSheet {
    let name: String
    let rows: [[WorkbookCell]]
}

enum XLSXExporter {
    struct Reconciliation {
        let date: Date
        let personal: CloseBalance
        let business: CloseBalance
    }
    static func makeWorkbook(transactions: [Transaction], categories: [BudgetCategory], trips: [MileageTrip], bookings: [BookedJob], reportMonth: Date = .now,
                             close: Reconciliation? = nil) -> Data {
        let calendar = Calendar.books
        let periodEnd = calendar.dateInterval(of: .month, for: reportMonth)?.end ?? reportMonth
        let cutoff = close == nil ? calendar.endOfDay(for: reportMonth) : periodEnd
        let reportTransactions = transactions.filter { $0.date < cutoff }
        let month = reportTransactions.filter { calendar.isDate($0.date, equalTo: reportMonth, toGranularity: .month) }
        let grossRows = month.filter { $0.isIncome && $0.incomeKind == "gross" }.sorted { $0.date < $1.date }
        let expenses = month.filter { !$0.isIncome }.sorted { $0.date < $1.date }
        let gross = grossRows.reduce(0) { $0 + $1.amount }
        let netRows = month.filter { $0.isIncome && $0.incomeKind == "net" }.sorted { $0.date < $1.date }
        let net = netRows.reduce(0) { $0 + $1.amount }
        let businessSpend = expenses.filter { $0.ledgerScope == "business" }.reduce(0) { $0 + $1.amount }
        let personalSpend = expenses.filter { $0.ledgerScope == "personal" }.reduce(0) { $0 + $1.amount }

        var incomeRows: [[WorkbookCell]] = [[.text("Date received"), .text("Job"), .text("Gross received by business"), .text("Net transferred personal"), .text("Transfer date"), .text("Income type")]]
        var transfersByJob = Dictionary(grouping: netRows, by: \.jobID)
        for entry in grossRows {
            let transfers = entry.jobID.flatMap { transfersByJob.removeValue(forKey: $0) } ?? []
            incomeRows.append([.text(date(entry.date)), .text(entry.title), .number(entry.amount), transfers.isEmpty ? .text("Not transferred") : .number(transfers.reduce(0) { $0 + $1.amount }), .text(transfers.map { date($0.date) }.joined(separator: ", ")), .text(IncomeTypes.type(of: entry.category))])
        }

        // Transfers from earlier jobs and standalone bank deposits also fund this month.
        for transfer in transfersByJob.values.flatMap({ $0 }).sorted(by: { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }) {
            incomeRows.append([.text(""), .text(transfer.title), .number(0), .number(transfer.amount), .text(date(transfer.date)), .text("")])
        }

        var expenseRows: [[WorkbookCell]] = [[.text("Date"), .text("Ledger"), .text("Description"), .text("Category"), .text("Amount"), .text("Source")]]
        // A split purchase has one row per category, so the sheet adds up both by category and in total.
        expenseRows += expenses.flatMap { expense -> [[WorkbookCell]] in
            let parts = expense.splitParts
            return parts.enumerated().map { index, part -> [WorkbookCell] in
                [.text(date(expense.date)), .text(expense.ledgerScope.capitalized), .text(parts.count > 1 ? "\(expense.title) (part \(index + 1) of \(parts.count))" : expense.title), .text(part.category), .number(part.amount),
                 .text(expense.externalID == nil ? "Manual" : "Bank import")]
            }
        }
        let byCategory = expenses.ledgerEntries
        // Against the budget, a refund of an earlier month's purchase isn't money this month didn't spend: the app's own rule.
        let spentOfBudget = reportTransactions.ledgerEntries.personalSpendingThisMonth(through: cutoff.addingTimeInterval(-1), calendar: calendar)

        var budgetRows: [[WorkbookCell]] = [[.text("Group"), .text("Category"), .text("Planned"), .text("Personal spent"), .text("Remaining")]]
        let monthKey = calendar.monthKey(for: reportMonth)
        // What lines deleted since planned that month: with the line their purchases are under now, or by themselves.
        var gone = Dictionary(NetAssignment.deletedLines(besides: categories).filter { $0.line.past.contains { $0.through >= monthKey } }
            .map { ($0.entriesNow ?? $0.line.name, $0.line.planned(in: monthKey).monthlyLimit) }, uniquingKeysWith: +)
        for category in categories.inPlanOrder {
            let spent = spentOfBudget[category.name] ?? 0, planned = category.planLine.planned(in: monthKey).monthlyLimit + (gone.removeValue(forKey: category.name) ?? 0)
            budgetRows.append([.text(category.groupName), .text(category.name), .number(planned), .number(spent), .number(planned - spent)])
        }
        for (name, planned) in gone.sorted(by: { $0.key < $1.key }) where planned > 0.004 || (spentOfBudget[name] ?? 0) != 0 {
            let spent = spentOfBudget[name] ?? 0
            budgetRows.append([.text("Deleted since"), .text(name), .number(planned), .number(spent), .number(planned - spent)])
        }

        let grouped = Dictionary(grouping: byCategory) { "\($0.ledgerScope.capitalized) — \($0.category)" }
        var categoryRows: [[WorkbookCell]] = [[.text("Ledger and category"), .text("Total spent")]]
        for key in grouped.keys.sorted() { categoryRows.append([.text(key), .number(grouped[key, default: []].reduce(0) { $0 + $1.amount })]) }

        let summaryRows: [[WorkbookCell]] = [
            [.text("STABILIS MONTHLY REPORT")],
            [.text("Report month"), .text(Calendar.books.text(reportMonth, .dateTime.month(.wide).year()))],
            [.text("Business gross received"), .number(gross)],
            [.text("Business expenses"), .number(businessSpend)],
            [.text("Net transferred to personal"), .number(net)],
            [.text("Retained in business"), .number(gross - businessSpend - net)],
            [.text("Personal expenses"), .number(personalSpend)],
            [.text("Personal margin"), .number(net - personalSpend)],
            [.text("Note"), .text("Gross is money received for jobs. Net is money actually transferred from the business account to the personal account.")]
        ]

        let entries = reportTransactions.ledgerEntries, year = calendar.component(.year, from: reportMonth)
        // A job's miles count toward it whenever they were driven; the mileage log and Schedule C go by the year of the trip.
        let allDriven = trips.entries(bookings: bookings).filter { $0.date < cutoff }
        let driven = allDriven.filter { calendar.component(.year, from: $0.date) == year }
        let tripByID = Dictionary(trips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let jobTitles = Dictionary(transactions.filter { $0.isIncome && $0.incomeKind == "gross" }.compactMap { tx in tx.jobID.map { ($0, tx.title) } } + bookings.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
        var mileageRows: [[WorkbookCell]] = [[.text("Date"), .text("Purpose"), .text("Where to"), .text("Job"), .text("Miles"), .text("IRS rate per mile"), .text("Deduction (not cash)")]]
        for trip in driven.sorted(by: { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }) {
            let rate = MileageRate.on(trip.date, calendar: calendar)
            mileageRows.append([.text(date(trip.date)), .text(trip.purpose), .text(tripByID[trip.id]?.destination ?? ""), .text(trip.jobID.flatMap { jobTitles[$0] } ?? ""), .quantity(trip.miles),
                                .text(rate.rate.label + (rate.isPublished ? "" : " (latest known; confirm)")), .number(trip.deduction(calendar: calendar))])
        }
        let mileage = MileageLog.summary(driven, calendar: calendar)
        mileageRows.append([.text("Total"), .text(""), .text(""), .text(""), .quantity(mileage.miles), .text(""), .number(mileage.deduction)])

        var jobRows: [[WorkbookCell]] = [[.text("Date received"), .text("Job"), .text("Gross"), .text("Job expenses"), .text("Mileage deduction"), .text("Profit"), .text("Margin"), .text("Net transferred")]]
        for job in JobProfit.summaries(entries: entries, trips: allDriven, year: year, calendar: calendar).reversed() {
            jobRows.append([.text(date(job.date)), .text(job.title), .number(job.gross), .number(job.expenses), .number(job.mileage), .number(job.profit),
                            job.margin.map { .text($0.wholePercent) } ?? .text(""), .number(job.transferred)])
        }
        let scheduleC = ScheduleC.report(entries: entries, trips: driven, year: year, calendar: calendar)
        var scheduleRows: [[WorkbookCell]] = [[.text("Line"), .text("Schedule C item (\(year), year to date)"), .text("Amount"), .text("Note")],
                                              [.text("1"), .text("Gross receipts"), .number(scheduleC.grossReceipts), .text("")]]
        scheduleRows += scheduleC.lines.map { [.text($0.line), .text($0.label), .number($0.amount), .text($0.note ?? "")] }
        scheduleRows += [[.text("28"), .text("Total expenses"), .number(scheduleC.totalExpenses), .text("")],
                         [.text("31"), .text("Net profit"), .number(scheduleC.netProfit), .text("")],
                         [.text(""), .text("Prepared from your Stabilis business ledger. A starting point for your tax preparer, not tax advice."), .text(""), .text("")]]

        var sheets = [
            WorkbookSheet(name: "Summary", rows: summaryRows),
            WorkbookSheet(name: "Income & Jobs", rows: incomeRows),
            WorkbookSheet(name: "Expenses", rows: expenseRows),
            WorkbookSheet(name: "Budget", rows: budgetRows),
            WorkbookSheet(name: "Category Totals", rows: categoryRows),
            WorkbookSheet(name: "Job Profit", rows: jobRows),
            WorkbookSheet(name: "Mileage", rows: mileageRows),
            WorkbookSheet(name: "Schedule C", rows: scheduleRows)
        ]
        if let close {
            var review: [[WorkbookCell]] = [[.text("Closed at"), .text(close.date.ISO8601Format())],
                                            [.text("Ledger"), .text("Opening statement"), .text("Ledger movement"), .text("Ending statement"), .text("Difference")]]
            for (name, balance) in [("Personal", close.personal), ("Business", close.business)] {
                review.append([.text(name), .number(balance.opening), .number(balance.movement), .number(balance.ending), .number(balance.difference)])
            }
            review.append([.text("Every ledger entry for the month was matched to its statement. Budget amounts are the plan at close.")])
            review.append([.text("Date"), .text("Ledger"), .text("Matched entry"), .text("Signed movement"), .text("Entry ID")])
            for transaction in month.sorted(by: { ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString) }) {
                for ledger in CloseLedger.allCases {
                    guard let amount = ledger.movement(transaction.ledgerEntry) else { continue }
                    review.append([.text(date(transaction.date)), .text(ledger.rawValue.capitalized),
                                   .text(transaction.title), .number(amount), .text(transaction.id.uuidString)])
                }
            }
            sheets.insert(WorkbookSheet(name: "Reconciliation", rows: review), at: 0)
        }
        return package(sheets)
    }

    private static func package(_ sheets: [WorkbookSheet]) -> Data {
        var files: [(String, Data)] = []
        files.append(("[Content_Types].xml", xmlData(contentTypes(sheetCount: sheets.count))))
        files.append(("_rels/.rels", xmlData(rootRelationships)))
        files.append(("docProps/app.xml", xmlData(appProperties(sheetNames: sheets.map(\.name)))))
        files.append(("docProps/core.xml", xmlData(coreProperties(created: .now))))
        files.append(("xl/workbook.xml", xmlData(workbook(sheetNames: sheets.map(\.name)))))
        files.append(("xl/_rels/workbook.xml.rels", xmlData(workbookRelationships(sheetCount: sheets.count))))
        files.append(("xl/styles.xml", xmlData(styles)))
        for (index, sheet) in sheets.enumerated() { files.append(("xl/worksheets/sheet\(index + 1).xml", xmlData(worksheet(sheet.rows)))) }
        return ZipStore.archive(files)
    }

    private static func worksheet(_ rows: [[WorkbookCell]]) -> String {
        let body = rows.enumerated().map { rowIndex, row in
            let cells = row.enumerated().map { columnIndex, cell in
                let reference = "\(columnName(columnIndex + 1))\(rowIndex + 1)"
                let style = rowIndex == 0 ? 1 : (isNumber(cell) ? 2 : 0)
                switch cell {
                case .text(let value): return "<c r=\"\(reference)\" t=\"inlineStr\" s=\"\(style)\"><is><t xml:space=\"preserve\">\(escape(value))</t></is></c>"
                case .number(let value), .quantity(let value): return "<c r=\"\(reference)\" s=\"\(style)\"><v>\(value)</v></c>"
                }
            }.joined()
            return "<row r=\"\(rowIndex + 1)\">\(cells)</row>"
        }.joined()
        let widths = "<cols><col min=\"1\" max=\"1\" width=\"20\" customWidth=\"1\"/><col min=\"2\" max=\"8\" width=\"24\" customWidth=\"1\"/></cols>"
        return xmlHeader + "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">\(widths)<sheetData>\(body)</sheetData></worksheet>"
    }

    private static func isNumber(_ cell: WorkbookCell) -> Bool { if case .number = cell { return true }; return false }
    private static func columnName(_ number: Int) -> String { var n = number, result = ""; while n > 0 { n -= 1; result = String(UnicodeScalar(65 + n % 26)!) + result; n /= 26 }; return result }
    /// Escapes markup and drops characters XML 1.0 forbids (e.g. control codes in bank merchant names),
    /// any of which would make Excel reject the whole workbook as corrupt.
    /// (Literally: an accent or emoji mark after "&" makes one character of both, which isn't found otherwise.)
    static func escape(_ string: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(xmlSafe(string)) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .literal) }
    }
    private static func xmlSafe(_ string: String) -> String {
        String(String.UnicodeScalarView(string.unicodeScalars.filter { [0x9, 0xA, 0xD].contains($0.value) || (0x20...0xD7FF).contains($0.value) || (0xE000...0xFFFD).contains($0.value) || $0.value >= 0x10000 }))
    }
    private static func date(_ value: Date) -> String { Calendar.books.text(value, .dateTime.year().month(.twoDigits).day(.twoDigits)) }
    private static func xmlData(_ string: String) -> Data { Data(string.utf8) }
    private static let xmlHeader = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>"

    private static func contentTypes(sheetCount: Int) -> String { xmlHeader + "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/>" + (1...sheetCount).map { "<Override PartName=\"/xl/worksheets/sheet\($0).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>" }.joined() + "<Override PartName=\"/docProps/core.xml\" ContentType=\"application/vnd.openxmlformats-package.core-properties+xml\"/><Override PartName=\"/docProps/app.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.extended-properties+xml\"/></Types>" }
    private static let rootRelationships = xmlHeader + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/><Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties\" Target=\"docProps/core.xml\"/><Relationship Id=\"rId3\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties\" Target=\"docProps/app.xml\"/></Relationships>"
    private static func workbook(sheetNames: [String]) -> String { xmlHeader + "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets>" + sheetNames.enumerated().map { "<sheet name=\"\(escape($0.element))\" sheetId=\"\($0.offset + 1)\" r:id=\"rId\($0.offset + 1)\"/>" }.joined() + "</sheets></workbook>" }
    private static func workbookRelationships(sheetCount: Int) -> String { xmlHeader + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + (1...sheetCount).map { "<Relationship Id=\"rId\($0)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet\($0).xml\"/>" }.joined() + "<Relationship Id=\"rId\(sheetCount + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>" }
    private static let styles = xmlHeader + "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><numFmts count=\"1\"><numFmt numFmtId=\"164\" formatCode=\"$#,##0.00\"/></numFmts><fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Aptos\"/></font><font><b/><color rgb=\"FFFFFFFF\"/><sz val=\"11\"/><name val=\"Aptos\"/></font></fonts><fills count=\"3\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill><fill><patternFill patternType=\"solid\"><fgColor rgb=\"FF132124\"/><bgColor indexed=\"64\"/></patternFill></fill></fills><borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders><cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs><cellXfs count=\"3\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/><xf numFmtId=\"0\" fontId=\"1\" fillId=\"2\" borderId=\"0\" xfId=\"0\" applyFill=\"1\"/><xf numFmtId=\"164\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyNumberFormat=\"1\"/></cellXfs><cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>"
    private static func coreProperties(created: Date) -> String { xmlHeader + "<cp:coreProperties xmlns:cp=\"http://schemas.openxmlformats.org/package/2006/metadata/core-properties\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:dcterms=\"http://purl.org/dc/terms/\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\"><dc:title>Stabilis Financial Report</dc:title><dc:creator>Stabilis</dc:creator><dcterms:created xsi:type=\"dcterms:W3CDTF\">\(ISO8601DateFormatter().string(from: created))</dcterms:created></cp:coreProperties>" }
    private static func appProperties(sheetNames: [String]) -> String { xmlHeader + "<Properties xmlns=\"http://schemas.openxmlformats.org/officeDocument/2006/extended-properties\" xmlns:vt=\"http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes\"><Application>Stabilis</Application><TitlesOfParts><vt:vector size=\"\(sheetNames.count)\" baseType=\"lpstr\">" + sheetNames.map { "<vt:lpstr>\(escape($0))</vt:lpstr>" }.joined() + "</vt:vector></TitlesOfParts></Properties>" }
}

private enum ZipStore {
    private struct Entry { let name: Data; let payload: Data; let crc: UInt32; let offset: UInt32 }
    static func archive(_ files: [(String, Data)]) -> Data {
        var output = Data(), entries: [Entry] = []
        for (nameString, payload) in files {
            let name = Data(nameString.utf8), crc = crc32(payload), offset = UInt32(output.count)
            output.appendLE(UInt32(0x04034b50)); output.appendLE(UInt16(20)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(crc); output.appendLE(UInt32(payload.count)); output.appendLE(UInt32(payload.count)); output.appendLE(UInt16(name.count)); output.appendLE(UInt16(0)); output.append(name); output.append(payload)
            entries.append(Entry(name: name, payload: payload, crc: crc, offset: offset))
        }
        let centralOffset = UInt32(output.count)
        for entry in entries {
            output.appendLE(UInt32(0x02014b50)); output.appendLE(UInt16(20)); output.appendLE(UInt16(20)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(entry.crc); output.appendLE(UInt32(entry.payload.count)); output.appendLE(UInt32(entry.payload.count)); output.appendLE(UInt16(entry.name.count)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt32(0)); output.appendLE(entry.offset); output.append(entry.name)
        }
        let centralSize = UInt32(output.count) - centralOffset
        output.appendLE(UInt32(0x06054b50)); output.appendLE(UInt16(0)); output.appendLE(UInt16(0)); output.appendLE(UInt16(entries.count)); output.appendLE(UInt16(entries.count)); output.appendLE(centralSize); output.appendLE(centralOffset); output.appendLE(UInt16(0))
        return output
    }
    private static func crc32(_ data: Data) -> UInt32 { var crc: UInt32 = 0xffffffff; for byte in data { crc ^= UInt32(byte); for _ in 0..<8 { crc = (crc >> 1) ^ (0xedb88320 & (0 &- (crc & 1))) } }; return crc ^ 0xffffffff }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) { var little = value.littleEndian; Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) } }
}
