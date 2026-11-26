import Foundation

/// The transforms a native block runs on the rows it received (`filter`,
/// `calculate`, `aggregate`, `joinaggregate`, `window`, `fold`, `timeUnit`,
/// `bin`, `regression`, `loess`), with Vega's semantics: `VegaLiteStatistics`
/// ports `vega-statistics` line for line, so bins, fits and smooths are the
/// official engine's numbers. Each checks the deadline as it goes. A `filter
/// {param}` keeps the rows in the document's selection (`empty` keeps all
/// or none while nothing is selected).
extension VegaLiteTable {
    mutating func apply(
        _ transform: VegaLiteSpec.Transform,
        deadline: VegaLiteDeadline,
        selections: VegaLiteSelections,
        nearest: Set<String>
    ) throws(VegaLiteFailure) {
        switch transform {
        case .filter(let filter):
            var matcher: VegaLiteSelectionMatcher?
            if case .selection = filter {
                matcher = VegaLiteSelectionMatcher(table: self, selections: selections, nearest: nearest)
            }
            try self.filter(filter, matcher: matcher, deadline: deadline)
        case .calculate(let expression, let name):
            let column = ensureField(name)
            for i in rows.indices {
                if i & 4095 == 0 { try deadline.check() }
                rows[i][column] = expression.evaluate(lookup(rows[i]))
            }
        case .aggregate(let ops, let groupby):
            self = try aggregated(ops, groupby: groupby, deadline: deadline)
        case .window(let ops, let frame, let sort, let groupby, let ignorePeers):
            try window(ops, frame: frame, sort: sort, groupby: groupby, ignorePeers: ignorePeers, deadline: deadline)
        case .fold(let fieldsToFold, let key, let valueName):
            try fold(fieldsToFold, key: key, value: valueName, deadline: deadline)
        case .timeUnit(let unit, let field, let name):
            let column = ensureField(name)
            for i in rows.indices {
                if i & 4095 == 0 { try deadline.check() }
                rows[i][column] = Self.truncated(value(rows[i], field), unit: unit)
            }
        case .bin(let bin, let field, let names):
            _ = try self.bin(bin, field: field, as: names, deadline: deadline)
        case .joinaggregate(let ops, let groupby):
            try joinAggregate(ops, groupby: groupby, deadline: deadline)
        case .regression(let regression):
            self = try fitted(groupby: regression.groupby, x: regression.x, y: regression.y, outputs: regression.outputs, deadline: deadline) { x, y in
                VegaLiteStatistics.regression(x: x, y: y, method: regression.method, order: regression.order, extent: regression.extent)
            }
        case .loess(let loess):
            self = try fitted(groupby: loess.groupby, x: loess.x, y: loess.y, outputs: loess.outputs, deadline: deadline) { x, y in
                VegaLiteStatistics.loess(x: x, y: y, bandwidth: loess.bandwidth)
            }
        }
    }

    // MARK: bin

    /// Cuts `field` into Vega's bins: each row's bin start and end in `names`
    /// (Vega's `Bin` transform over the field's `Extent`). Nil when the field
    /// has no number to bin, and its rows' bins are null.
    mutating func bin(_ bin: VegaLiteSpec.Bin, field: String, as names: [String], deadline: VegaLiteDeadline) throws(VegaLiteFailure) -> (start: Double, stop: Double, step: Double)? {
        let startColumn = ensureField(names[0])
        let endColumn = names.count > 1 ? ensureField(names[1]) : nil
        func number(_ row: [VegaLiteValue]) -> Double? {
            switch value(row, field) {
            case .null: nil
            case .string(let text) where text.isEmpty: nil
            case let other: other.number
            }
        }
        var extent: (Double, Double)
        if let given = bin.extent {
            extent = (given[0], given[1])
        } else {
            var low = Double.infinity, high = -Double.infinity
            for row in rows {
                guard let n = number(row) else { continue }
                if n < low { low = n }
                if n > high { high = n }
            }
            extent = (low, high)
        }
        guard extent.0.isFinite, extent.1.isFinite else { return nil }
        let bins = VegaLiteStatistics.bins(bin, extent: extent)
        let step = bins.step
        var start = bins.start
        var stop = start + ceil((bins.stop - start) / step) * step
        if let anchor = bin.anchor {
            let shift = anchor - (start + step * floor((anchor - start) / step))
            start += shift
            stop += shift
        }
        for i in rows.indices {
            if i & 4095 == 0 { try deadline.check() }
            guard let v = number(rows[i]) else {
                rows[i][startColumn] = .null
                if let endColumn { rows[i][endColumn] = .null }
                continue
            }
            let binStart: Double
            if v.isNaN {
                binStart = .nan
            } else if v < start {
                binStart = -.infinity
            } else if v > stop {
                binStart = .infinity
            } else {
                let clamped = Swift.max(start, Swift.min(v, stop - step))
                binStart = start + step * floor(1e-14 + (clamped - start) / step)
            }
            rows[i][startColumn] = .number(binStart)
            // Vega's own arithmetic for the end, for the same floating point.
            if let endColumn { rows[i][endColumn] = .number(start + step * (1 + (binStart - start) / step)) }
        }
        return (start, stop, step)
    }

    // MARK: joinaggregate

    private mutating func joinAggregate(_ ops: [VegaLiteSpec.Aggregate], groupby: [String], deadline: VegaLiteDeadline) throws(VegaLiteFailure) {
        let grouped = try groups(by: groupby, deadline: deadline)
        let columns = ops.map { ensureField($0.outputName) }
        for group in grouped {
            try deadline.check()
            for (op, column) in zip(ops, columns) {
                let values = op.field.map { field in group.rows.map { value(rows[$0], field) } } ?? []
                let result = Self.aggregate(op.op, values: values, rowCount: group.rows.count)
                for row in group.rows { rows[row][column] = result }
            }
        }
    }

    // MARK: regression and loess

    /// Vega's `Regression` and `Loess` output: per group, the fitted points,
    /// with the group's fields first and `outputs` naming x and y.
    private func fitted(
        groupby: [String], x: String, y: String, outputs: [String], deadline: VegaLiteDeadline,
        fit: ([Double], [Double]) -> [(Double, Double)]
    ) throws(VegaLiteFailure) -> VegaLiteTable {
        var output = VegaLiteTable(fields: groupby + outputs)
        for group in try groups(by: groupby, deadline: deadline) {
            try deadline.check()
            // Vega's `points`: rows whose x and y are both numbers, in row order.
            var xs: [Double] = [], ys: [Double] = []
            for row in group.rows {
                let u = value(rows[row], x), v = value(rows[row], y)
                guard !u.isNull, !v.isNull, case let a = u.number, case let b = v.number, !a.isNaN, !b.isNaN else { continue }
                xs.append(a)
                ys.append(b)
            }
            for point in fit(xs, ys) {
                output.rows.append(group.key + [.number(point.0), .number(point.1)])
            }
        }
        return output
    }

    /// A date value truncated to `unit`; text is parsed as a date first.
    static func truncated(_ value: VegaLiteValue, unit: VegaLiteTimeUnit) -> VegaLiteValue {
        let ms: Double?
        switch value {
        case .number(let n): ms = n
        case .string(let text): ms = VegaLiteDateParser.parse(text)
        default: ms = nil
        }
        guard let ms, let truncated = unit.truncate(ms) else { return .null }
        return .number(truncated)
    }

    // MARK: filter

    private mutating func filter(
        _ filter: VegaLiteSpec.Filter,
        matcher: VegaLiteSelectionMatcher?,
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) {
        var kept: [[VegaLiteValue]] = []
        kept.reserveCapacity(rows.count)
        for (i, row) in rows.enumerated() {
            if i & 4095 == 0 { try deadline.check() }
            if Self.passes(filter, row: row, table: self, matcher: matcher) { kept.append(row) }
        }
        rows = kept
    }

    private static func passes(
        _ filter: VegaLiteSpec.Filter,
        row: [VegaLiteValue],
        table: VegaLiteTable,
        matcher: VegaLiteSelectionMatcher?
    ) -> Bool {
        switch filter {
        case .expression(let expression):
            return expression.evaluate(table.lookup(row)).truthy
        case .selection(let name, let empty):
            return matcher?.test(name, empty: empty, row: row) ?? empty
        case .predicate(let field, let unit, let test):
            var value = table.value(row, field)
            if let unit { value = truncated(value, unit: unit) }
            func operand(_ raw: VegaLiteValue) -> VegaLiteValue {
                // A predicate on a time unit compares dates: its operand is date text.
                guard let unit, case .string(let text) = raw, let ms = VegaLiteDateParser.parse(text) else { return raw }
                return .number(unit.truncate(ms) ?? ms)
            }
            switch test {
            case .equal(let target):
                return VegaLiteValue.looseEquals(value, operand(target))
            case .less(let target, let orEqual):
                let order = VegaLiteValue.compare(value, operand(target))
                return order == .orderedAscending || (orEqual && order == .orderedSame)
            case .greater(let target, let orEqual):
                let order = VegaLiteValue.compare(value, operand(target))
                return order == .orderedDescending || (orEqual && order == .orderedSame)
            case .range(let low, let high):
                guard value.isValid else { return false }
                if let low, let order = VegaLiteValue.compare(value, operand(low)), order == .orderedAscending { return false }
                if let high, let order = VegaLiteValue.compare(value, operand(high)), order == .orderedDescending { return false }
                if let low, VegaLiteValue.compare(value, operand(low)) == nil { return false }
                if let high, VegaLiteValue.compare(value, operand(high)) == nil { return false }
                return true
            case .oneOf(let values):
                return values.contains { VegaLiteValue.looseEquals(value, operand($0)) }
            case .valid(let wanted):
                // Vega-Lite compiles `valid` to isValid(v) && isFinite(+v).
                return (value.isValid && value.number.isFinite) == wanted
            }
        }
    }

    // MARK: aggregate

    private struct GroupKey: Hashable {
        let values: [VegaLiteValue]
    }

    func groups(by fields: [String], deadline: VegaLiteDeadline) throws(VegaLiteFailure) -> [(key: [VegaLiteValue], rows: [Int])] {
        var order: [GroupKey] = []
        var members: [GroupKey: [Int]] = [:]
        for (i, row) in rows.enumerated() {
            if i & 4095 == 0 { try deadline.check() }
            let key = GroupKey(values: fields.map { value(row, $0) })
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(i)
        }
        return order.map { ($0.values, members[$0] ?? []) }
    }

    static func aggregate(_ op: String, values: [VegaLiteValue], rowCount: Int) -> VegaLiteValue {
        switch op {
        case "count":
            return .number(Double(rowCount))
        case "distinct":
            return .number(Double(Set(values).count))
        default:
            break
        }
        let numbers = values.compactMap { value -> Double? in
            guard value.isValid else { return nil }
            let n = value.number
            return n.isNaN ? nil : n
        }
        switch op {
        case "sum":
            return .number(numbers.reduce(0, +))
        case "mean", "average":
            return numbers.isEmpty ? .null : .number(numbers.reduce(0, +) / Double(numbers.count))
        case "median", "q1", "q3":
            guard !numbers.isEmpty else { return .null }
            let p = op == "q1" ? 0.25 : (op == "q3" ? 0.75 : 0.5)
            return .number(VegaLiteStatistics.quantile(numbers.sorted(), p))
        case "variance", "variancep", "stdev", "stdevp", "stderr":
            // Vega's running deviation (Welford), and its definitions of each.
            var mean = 0.0, dev = 0.0
            for (i, v) in numbers.enumerated() {
                let delta = v - mean
                mean += delta / Double(i + 1)
                dev += delta * (v - mean)
            }
            let n = Double(numbers.count)
            let sample = numbers.count > 1, population = numbers.count > 0
            let deviation = Swift.max(0, dev)
            switch op {
            case "variance": return sample ? .number(deviation / (n - 1)) : .null
            case "variancep": return population ? .number(deviation / n) : .null
            case "stdev": return sample ? .number((deviation / (n - 1)).squareRoot()) : .null
            case "stdevp": return population ? .number((deviation / n).squareRoot()) : .null
            default: return sample ? .number((deviation / (n * (n - 1))).squareRoot()) : .null
            }
        case "ci0", "ci1":
            guard !numbers.isEmpty else { return .null }
            let interval = VegaLiteStatistics.bootstrapCI(numbers)
            return .number(op == "ci0" ? interval.0 : interval.1)
        case "min":
            return numbers.min().map { .number($0) } ?? .null
        case "max":
            return numbers.max().map { .number($0) } ?? .null
        default:
            return .null
        }
    }

    func aggregated(_ ops: [VegaLiteSpec.Aggregate], groupby: [String], deadline: VegaLiteDeadline) throws(VegaLiteFailure) -> VegaLiteTable {
        let grouped = try groups(by: groupby, deadline: deadline)
        var output = VegaLiteTable(fields: groupby + ops.map(\.outputName))
        output.rows = grouped.map { group in
            group.key + ops.map { op in
                let values = op.field.map { field in group.rows.map { value(rows[$0], field) } } ?? []
                return Self.aggregate(op.op, values: values, rowCount: group.rows.count)
            }
        }
        return output
    }

    // MARK: window

    private mutating func window(
        _ ops: [VegaLiteSpec.WindowOp],
        frame: (Int?, Int?),
        sort: [VegaLiteSpec.SortField],
        groupby: [String],
        ignorePeers: Bool,
        deadline: VegaLiteDeadline
    ) throws(VegaLiteFailure) {
        let grouped = try groups(by: groupby, deadline: deadline)
        let columns = ops.map { ensureField($0.outputName) }
        let sortColumns = sort.map { (column($0.field), $0.descending) }

        func compare(_ a: Int, _ b: Int) -> Int {
            for (column, descending) in sortColumns {
                let x = column.map { rows[a][$0] } ?? .null
                let y = column.map { rows[b][$0] } ?? .null
                if VegaLiteValue.ascending(x, y) { return descending ? 1 : -1 }
                if VegaLiteValue.ascending(y, x) { return descending ? -1 : 1 }
            }
            return 0
        }

        for group in grouped {
            try deadline.check()
            // Stable sort of the partition by the window's sort fields.
            let order = sortColumns.isEmpty ? group.rows : group.rows.enumerated().sorted { lhs, rhs in
                let c = compare(lhs.element, rhs.element)
                return c != 0 ? c < 0 : lhs.offset < rhs.offset
            }.map(\.element)
            let n = order.count
            // Peers share sort values; with a sort and ignorePeers false, a
            // frame edge widens to take its peers.
            var peerStart = Array(0..<n), peerEnd = Array(0..<n)
            if !sortColumns.isEmpty, !ignorePeers {
                var start = 0
                while start < n {
                    var end = start
                    while end + 1 < n, compare(order[end + 1], order[start]) == 0 { end += 1 }
                    for i in start...end { peerStart[i] = start; peerEnd[i] = end }
                    start = end + 1
                }
            }
            var rank = 1
            for (position, rowIndex) in order.enumerated() {
                if position & 4095 == 0 { try deadline.check() }
                var low = frame.0.map { max(0, position + $0) } ?? 0
                var high = frame.1.map { min(n - 1, position + $0) } ?? (n - 1)
                if !sortColumns.isEmpty, !ignorePeers {
                    if frame.0 != nil, low < n { low = peerStart[low] }
                    if frame.1 != nil, high >= 0 { high = peerEnd[high] }
                }
                if position > 0, sortColumns.isEmpty || compare(order[position - 1], rowIndex) != 0 {
                    rank = position + 1
                }
                for (op, column) in zip(ops, columns) {
                    rows[rowIndex][column] = windowValue(
                        op, order: order, position: position, low: low, high: high, rank: rank
                    )
                }
            }
        }
    }

    private func windowValue(
        _ op: VegaLiteSpec.WindowOp,
        order: [Int],
        position: Int,
        low: Int,
        high: Int,
        rank: Int
    ) -> VegaLiteValue {
        let field = op.field
        func fieldValue(_ position: Int) -> VegaLiteValue {
            guard let field, order.indices.contains(position) else { return .null }
            return value(rows[order[position]], field)
        }
        switch op.op {
        case "row_number": return .number(Double(position + 1))
        case "rank": return .number(Double(rank))
        case "lag": return fieldValue(position - (op.param ?? 1))
        case "lead": return fieldValue(position + (op.param ?? 1))
        default: break
        }
        guard low <= high else {
            return op.op == "count" || op.op == "sum" ? .number(0) : .null
        }
        switch op.op {
        case "first_value": return fieldValue(low)
        case "last_value": return fieldValue(high)
        case "count": return .number(Double(high - low + 1))
        default:
            let values = (low...high).map(fieldValue)
            return Self.aggregate(op.op, values: values, rowCount: high - low + 1)
        }
    }

    // MARK: fold

    private mutating func fold(_ foldFields: [String], key: String, value valueName: String, deadline: VegaLiteDeadline) throws(VegaLiteFailure) {
        var output = VegaLiteTable(fields: fields)
        let keyColumn = output.ensureField(key)
        let valueColumn = output.ensureField(valueName)
        let width = output.fields.count
        output.rows.reserveCapacity(rows.count * foldFields.count)
        for (i, row) in rows.enumerated() {
            if i & 1023 == 0 { try deadline.check() }
            for field in foldFields {
                var newRow = row
                if newRow.count < width { newRow.append(contentsOf: repeatElement(.null, count: width - newRow.count)) }
                newRow[keyColumn] = .string(field)
                newRow[valueColumn] = value(row, field)
                output.rows.append(newRow)
            }
        }
        guard output.rows.count <= VegaLiteBudget.parsedRows else {
            throw .tooLarge("fold makes \(output.rows.count) rows (cap \(VegaLiteBudget.parsedRows))")
        }
        self = output
    }
}
