import Foundation

nonisolated enum ExcelReport {
    private static let spreadsheetNS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let noData = Cell.text("Нет данных")

    private enum Style: Int, CaseIterable {
        case blank, plain, title, heading, wholeNumber, percent, share, yellow, green

        var xml: String {
            let (font, fill, border, format): (Int, Int, Int, Int)
            switch self {
            case .blank: (font, fill, border, format) = (0, 0, 0, 0)
            case .plain: (font, fill, border, format) = (0, 0, 1, 0)
            case .title: (font, fill, border, format) = (1, 0, 1, 0)
            case .heading: (font, fill, border, format) = (2, 2, 1, 0)
            case .wholeNumber: (font, fill, border, format) = (0, 0, 1, 3) // #,##0
            case .percent: (font, fill, border, format) = (0, 0, 1, 9) // 0%
            case .share: (font, fill, border, format) = (0, 0, 1, 164) // 0.0%
            case .yellow: (font, fill, border, format) = (0, 3, 1, 0)
            case .green: (font, fill, border, format) = (0, 4, 1, 0)
            }
            return #"<xf numFmtId="\#(format)" fontId="\#(font)" fillId="\#(fill)" borderId="\#(border)" xfId="0" applyNumberFormat="1" applyFont="1" applyFill="1" applyBorder="1"/>"#
        }
    }

    private enum Cell {
        case text(String, Style = .plain)
        case integer(Int, Style = .plain)
        case decimal(Double, Style)

        func xml(at reference: String) -> String {
            switch self {
            case .text(let value, let style):
                let valid = value.unicodeScalars.filter {
                    $0 == "\t" || $0 == "\n" || $0 == "\r" || ($0.value >= 32 && $0.value != 0xFFFE && $0.value != 0xFFFF)
                }
                let escaped = String(String.UnicodeScalarView(valid))
                    .replacingOccurrences(of: "_(?=x[0-9a-fA-F]{4}_)", with: "_x005F_", options: .regularExpression)
                    .replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: ">", with: "&gt;")
                    .replacingOccurrences(of: "\r", with: "&#13;")
                return #"<c r="\#(reference)" s="\#(style.rawValue)" t="inlineStr"><is><t xml:space="preserve">\#(escaped)</t></is></c>"#
            case .integer(let value, let style):
                return #"<c r="\#(reference)" s="\#(style.rawValue)"><v>\#(value)</v></c>"#
            case .decimal(let value, let style):
                guard value.isFinite else { return ExcelReport.noData.xml(at: reference) }
                return #"<c r="\#(reference)" s="\#(style.rawValue)"><v>\#(value)</v></c>"#
            }
        }
    }

    private struct Sheet {
        let name: String
        let widths: [Double]
        let rows: [[Cell]]
        let merges: [String]

        var xml: String {
            let columns = widths.enumerated().map { index, width in
                #"<col min="\#(index + 1)" max="\#(index + 1)" width="\#(width)" customWidth="1"/>"#
            }.joined()
            let columnNames = ["A", "B", "C", "D", "E"]
            let cells = rows.enumerated().compactMap { index, row -> String? in
                guard !row.isEmpty else { return nil }
                let number = index + 1
                let values = zip(columnNames, row).map { column, cell in
                    cell.xml(at: "\(column)\(number)")
                }.joined()
                let height = number == 1 ? #" ht="24" customHeight="1""# : ""
                return #"<row r="\#(number)"\#(height)>\#(values)</row>"#
            }.joined()
            let mergeRanges = merges.map { #"<mergeCell ref="\#($0)"/>"# }.joined()
            return #"<worksheet xmlns="\#(ExcelReport.spreadsheetNS)"><cols>\#(columns)</cols><sheetData>\#(cells)</sheetData><mergeCells count="\#(merges.count)">\#(mergeRanges)</mergeCells></worksheet>"#
        }
    }

    static func data(stats: PeriodStatistics, patient: PatientInfo, exportedAt: Date = Date()) -> Data {
        let days = stats.dailyStats.sorted { $0.dateCode < $1.dateCode }
        return workbook([
            summary(stats: stats, patient: patient, exportedAt: exportedAt)
        ] + days.map(daily) + [hourlySummary(stats)])
    }

    private static func summary(stats: PeriodStatistics, patient: PatientInfo, exportedAt: Date) -> Sheet {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "dd.MM.yyyy HH:mm"

        let largestCount = stats.hourlyCoughs.values.max() ?? 0
        let peak: Cell
        if largestCount > 0, let hour = (0..<24).first(where: { stats.hourlyCoughs[$0] == largestCount }) {
            peak = .text("\(formattedHour(hour)) (\(largestCount) кашлей)")
        } else {
            peak = stats.totalRecordings > 0 ? .text("Нет кашля") : noData
        }

        var rows: [[Cell]] = [
            [.text("МОНИТОРИНГ КАШЛЯ - СВОДНЫЙ ОТЧЕТ", .title)],
            [],
            [.text("Пациент:", .heading), .text(patient.fullName)],
            [.text("Период:", .heading), .text("\(stats.startDate) - \(stats.endDate)")],
            [.text("Дата экспорта:", .heading), .text(formatter.string(from: exportedAt))],
            [],
            [.text("Основные показатели", .heading)],
            [.text("Всего записей:", .heading), .integer(stats.totalRecordings, .wholeNumber)],
            [.text("Всего кашлей:", .heading), .integer(stats.totalCoughs, .wholeNumber)],
            [.text("Средняя вероятность:", .heading),
             stats.totalCoughs > 0 ? .decimal(stats.avgProbability, .percent) : noData],
            [.text("Время мониторинга:", .heading), .text(stats.monitoringTimeFormatted)],
            [],
            [.text("Паттерны кашля", .heading)],
            [.text("Пиковый час:", .heading), peak],
            [.text("Кашля в день:", .heading),
             stats.totalRecordings > 0 ? .decimal(stats.getCoughsPerDay(), .wholeNumber) : noData]
        ]
        var merges = ["A1:D1", "B3:D3", "B4:D4", "B5:D5", "A7:D7", "B8:D8", "B9:D9",
                      "B10:D10", "B11:D11", "A13:D13", "B14:D14", "B15:D15"]
        if !patient.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rows.append([])
            rows.append([.text("Примечание:", .heading), .text(patient.notes)])
            merges.append("B17:D17")
        }
        return Sheet(name: "Сводка", widths: [27, 17, 17, 17], rows: rows, merges: merges)
    }

    private static func daily(_ day: DailyStatistics) -> Sheet {
        let rate: Cell = day.monitoringSeconds > 0 && day.totalRecordings > 0
            ? .decimal(Double(day.totalCoughs) * 3600 / Double(day.monitoringSeconds), .wholeNumber)
            : noData
        var rows: [[Cell]] = [
            [.text("СТАТИСТИКА ЗА \(day.dateString)", .title)],
            [],
            [.text("Основные показатели", .heading)],
            [.text("Всего записей:", .heading), .integer(day.totalRecordings, .wholeNumber)],
            [.text("Всего кашлей:", .heading), .integer(day.totalCoughs, .wholeNumber)],
            [.text("Средняя вероятность:", .heading),
             day.totalCoughs > 0 ? .decimal(day.avgProbability, .percent) : noData],
            [.text("Время мониторинга:", .heading), .text(day.monitoringTimeFormatted)],
            [.text("Среднее кашлей в час:", .heading), rate],
            [],
            [],
            ["Час", "Кашлей", "Записей", "Вероятность", "Активность"].map { .text($0, .heading) }
        ]
        for hour in 0..<24 {
            let coughs = day.hourlyCoughs.indices.contains(hour) ? day.hourlyCoughs[hour] : 0
            let records = recordings(in: day, hour: hour)
            let probability: Cell = coughs > 0 ? .text("с кашлем") : .text("нет данных")
            let activity: Cell
            if records == 0 {
                activity = noData
            } else if coughs == 0 {
                activity = .text("Нет кашля")
            } else if coughs > 25 {
                activity = .text("Активный", .yellow)
            } else {
                activity = .text("Слабый", .green)
            }
            rows.append([.text(formattedHour(hour)), .integer(coughs, coughs > 0 ? .yellow : .plain),
                         .integer(records), records > 0 ? probability : noData, activity])
        }
        // Use the numeric date so sheet names are always safe for Excel and independent of locale.
        let code = day.dateCode
        let sheetName = String(format: "%02d-%02d-%04d", code % 100, code / 100 % 100, code / 10000)
        return Sheet(name: sheetName, widths: [27, 15.625, 15.625, 19.53125, 23.4375], rows: rows,
                     merges: ["A1:D1", "A3:D3", "B4:D4", "B5:D5", "B6:D6", "B7:D7", "B8:D8"])
    }

    private static func hourlySummary(_ stats: PeriodStatistics) -> Sheet {
        var rows: [[Cell]] = [
            [.text("ПОЧАСОВАЯ СТАТИСТИКА ЗА ПЕРИОД", .title)],
            [],
            ["Час", "Всего кашлей", "% от общего"].map { .text($0, .heading) }
        ]
        for hour in 0..<24 {
            let coughs = stats.hourlyCoughs[hour] ?? 0
            let hasRecords = stats.dailyStats.contains { recordings(in: $0, hour: hour) > 0 }
            let fraction = stats.totalCoughs > 0 ? Double(coughs) / Double(stats.totalCoughs) : 0
            rows.append([.text(formattedHour(hour)), .integer(coughs, coughs > 0 ? .yellow : .plain),
                         hasRecords ? .decimal(fraction, .share) : noData])
        }
        return Sheet(name: "Почасовая сводка", widths: [15.625, 19.53125, 20], rows: rows,
                     merges: ["A1:C1"])
    }

    private static func formattedHour(_ hour: Int) -> String {
        String(format: "%02d:00", hour)
    }

    private static func recordings(in day: DailyStatistics, hour: Int) -> Int {
        day.hourlyRecordings.indices.contains(hour) ? day.hourlyRecordings[hour] : 0
    }

    private static func workbook(_ results: [Sheet]) -> Data {
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let parent = "http://schemas.openxmlformats.org/package/2006"
        var archive = StoredZIP()
        let sheets = results.enumerated().map { i, sheet in
            #"<sheet name="\#(sheet.name)" sheetId="\#(i + 1)" r:id="rId\#(i + 1)"/>"#
        }.joined()
        archive.add("xl/workbook.xml", #"<workbook xmlns="\#(spreadsheetNS)" xmlns:r="\#(office)"><sheets>\#(sheets)</sheets></workbook>"#)
        archive.add("_rels/.rels", #"<Relationships xmlns="\#(parent)/relationships"><Relationship Id="rId1" Type="\#(office)/officeDocument" Target="xl/workbook.xml"/></Relationships>"#)
        var workbookRels = #"<Relationship Id="styles" Type="\#(office)/styles" Target="styles.xml"/>"#
        var contentTypes = #"<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>"#
        contentTypes += #"<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>"#
        for (index, result) in results.enumerated() {
            let number = index + 1
            let target = "worksheets/sheet\(number).xml"
            workbookRels += #"<Relationship Id="rId\#(number)" Type="\#(office)/worksheet" Target="\#(target)"/>"#
            contentTypes += #"<Override PartName="/xl/\#(target)" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>"#
            archive.add("xl/\(target)", result.xml)
        }
        archive.add("xl/styles.xml", stylesXML)
        archive.add("xl/_rels/workbook.xml.rels", #"<Relationships xmlns="\#(parent)/relationships">\#(workbookRels)</Relationships>"#)
        archive.add("[Content_Types].xml", #"<Types xmlns="\#(parent)/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>\#(contentTypes)</Types>"#)
        return archive.finish()
    }

    private static var stylesXML: String {
        let fills = ["FFC0C0C0", "FFFFFF99", "FFCCFFCC"].map {
            #"<fill><patternFill patternType="solid"><fgColor rgb="\#($0)"/><bgColor indexed="64"/></patternFill></fill>"#
        }.joined()
        let edges = ["left", "right", "top", "bottom"].map {
            #"<\#($0) style="thin"><color auto="1"/></\#($0)>"#
        }.joined()
        let formats = Style.allCases.map(\.xml).joined()
        return """
        <styleSheet xmlns="\(spreadsheetNS)">
          <numFmts count="1"><numFmt numFmtId="164" formatCode="0.0%"/></numFmts>
          <fonts count="3">
            <font><sz val="11"/><name val="Calibri"/></font>
            <font><b/><sz val="16"/><name val="Calibri"/></font>
            <font><b/><sz val="11"/><name val="Calibri"/></font>
          </fonts>
          <fills count="5"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill>\(fills)</fills>
          <borders count="2"><border><left/><right/><top/><bottom/><diagonal/></border><border>\(edges)<diagonal/></border></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="\(Style.allCases.count)">\(formats)</cellXfs>
          <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
        </styleSheet>
        """
    }
}

// XLSX is a ZIP package. Reports are small, so use the standard stored method.
private nonisolated struct StoredZIP {
    private var body = Data()
    private var directory = Data()
    private var count: UInt16 = 0

    mutating func add(_ name: String, _ xml: String) {
        let filename = Data(name.utf8)
        let contents = Data(xml.utf8)
        let offset = UInt32(body.count)
        let size = UInt32(contents.count)
        var crc: UInt32 = .max
        for byte in contents {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xEDB88320 : 0)
            }
        }
        var header = Data()
        for field: UInt16 in [20, 0, 0, 0, 0x21] { header.putLE(field) }
        for field: UInt32 in [~crc, size, size] { header.putLE(field) }
        header.putLE(UInt16(filename.count))
        header.putLE(UInt16(0))

        body.putLE(UInt32(0x04034B50))
        body.append(header)
        body.append(filename)
        body.append(contents)

        directory.putLE(UInt32(0x02014B50))
        directory.putLE(UInt16(20))
        directory.append(header)
        for _ in 0..<3 { directory.putLE(UInt16(0)) }
        directory.putLE(UInt32(0))
        directory.putLE(offset)
        directory.append(filename)
        count += 1
    }

    mutating func finish() -> Data {
        let offset = UInt32(body.count)
        body.append(directory)
        body.putLE(UInt32(0x06054B50))
        for field: UInt16 in [0, 0, count, count] { body.putLE(field) }
        body.putLE(UInt32(directory.count))
        body.putLE(offset)
        body.putLE(UInt16(0))
        return body
    }
}

private extension Data {
    nonisolated mutating func putLE<T: FixedWidthInteger>(_ input: T) {
        var value = input.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}
