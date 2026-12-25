import CryptoKit
import Foundation

/// The native model deliberately models only the fields it owns. This layer
/// overlays native edits onto the original document so that an unrelated save
/// never encodes away PortOS extensions or fields from a newer native app.
enum SharedStoreDocument: Codable, Equatable {
    case boolean(Bool)
    case string(String)
    case number(Decimal)
    case null
    case array([Self])
    case object([String: Self])

    static let replacementKey = "_mortalLoomSync"

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let value = try? c.decode([String: Self].self) { self = .object(value) }
        else if let value = try? c.decode([Self].self) { self = .array(value) }
        else if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else { self = .number(try c.decode(Decimal.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .boolean(let value): try c.encode(value)
        case .string(let value): try c.encode(value)
        case .number(let value): try c.encode(value)
        case .null: try c.encodeNil()
        case .array(let value): try c.encode(value)
        case .object(let value): try c.encode(value)
        }
    }

    private var fields: [String: Self]? {
        guard case .object(let fields) = self else { return nil }
        return fields
    }

    private var rows: [Self]? {
        guard case .array(let rows) = self else { return nil }
        return rows
    }

    private var number: Decimal? {
        guard case .number(let number) = self else { return nil }
        return number
    }

    private var string: String? {
        guard case .string(let string) = self else { return nil }
        return string
    }

    static func encoded<T: Encodable>(_ object: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(object)
    }

    static func parse(_ bytes: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        guard value.fields != nil else { throw Conflict() }
        return value
    }

    struct Conflict: Error {}

    static func signature(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func explicitReplacement(_ bytes: Data, predecessor: Data?) throws -> Data {
        guard var fields = try parse(bytes).fields else { throw Conflict() }
        fields.removeValue(forKey: replacementKey)
        if let predecessor {
            fields[replacementKey] = .object([
                "version": .number(1),
                "parentSHA256": .string(signature(predecessor)),
                "kind": .string("replace")
            ])
        }
        return try encoded(Self.object(fields))
    }

    static func isExplicitReplacement(_ incoming: Data, of predecessor: Data) -> Bool {
        guard let marker = (try? parse(incoming))?.fields?[replacementKey]?.fields else { return false }
        return marker["version"] == .number(1) &&
               marker["kind"] == .string("replace") &&
               marker["parentSHA256"] == .string(signature(predecessor))
    }

    /// Apply only the semantic native change. If the writer did not edit a
    /// field, keep its original raw representation (including an omitted key).
    static func applyingNativeChange(from before: Data, to after: Data, over raw: Data) throws -> Data {
        guard var result = try overlay(parse(raw), parse(before), parse(after))?.fields else {
            throw Conflict()
        }
        // A previous explicit marker must not authorize the contraction of
        // a later unrelated revision.
        result.removeValue(forKey: replacementKey)
        return try encoded(Self.object(result))
    }

    static func withoutReplacementMarker(_ bytes: Data) throws -> Data {
        guard var fields = try parse(bytes).fields else { throw Conflict() }
        fields.removeValue(forKey: replacementKey)
        return try encoded(Self.object(fields))
    }

    /// A definite deletion wins over an unchanged copy, not an independently
    /// edited one. Differences in separate fields/rows can be combined.
    static func merge(base: Data, local: Data, cloud: Data) throws -> Data {
        let rawRemote = try parse(cloud)
        var b = try parse(base).fields ?? [:]
        var l = try parse(local).fields ?? [:]
        var r = rawRemote.fields ?? [:]
        b.removeValue(forKey: replacementKey)
        l.removeValue(forKey: replacementKey)
        r.removeValue(forKey: replacementKey)
        // A side that has not seen the latest genome deletion holds results
        // from the deleted file, so only the other side's scan may survive.
        var deletion: [String: Self] = [:]
        if removalMarker(in: l) != removalMarker(in: r) {
            let newer = removalMarker(in: l) > removalMarker(in: r) ? l : r
            for key in [genomeRemovalKey, "genomeScanRecord"] {
                deletion[key] = newer[key]
                b[key] = nil
                l[key] = nil
                r[key] = nil
            }
        }
        guard var result = try mergeValue(.object(b), .object(l), .object(r))?.fields else {
            throw Conflict()
        }
        // The remote marker describes an actual remote replacement. It is not
        // manufactured by combining local and remote user data.
        result[replacementKey] = rawRemote.fields?[replacementKey]
        result.merge(deletion) { _, deleted in deleted }
        return try encoded(Self.object(result))
    }

    private static let genomeRemovalKey = "genomeDataRemovedAt"

    /// Zero for a missing or ignored marker, matching `AppData` decoding.
    private static func removalMarker(in fields: [String: Self]) -> Decimal {
        guard let marker = fields[genomeRemovalKey]?.number,
              marker < Decimal(AppData.genomeRemovalMarkerLimit) else { return 0 }
        return marker
    }

    /// A replacement document (an older export or backup) must not forget a
    /// later genome deletion, or surviving copies would be read again.
    static func keepingGenomeRemoval(_ bytes: Data, at marker: Int?) throws -> Data {
        guard let marker, var fields = try parse(bytes).fields,
              removalMarker(in: fields) < Decimal(marker) else { return bytes }
        fields[genomeRemovalKey] = .number(Decimal(marker))
        fields["genomeScanRecord"] = nil
        return try encoded(Self.object(fields))
    }

    private static func isTopLevelHealthMetrics(_ path: [String]) -> Bool {
        path == ["healthMetrics"]
    }

    private static func isNestedHealthMetrics(_ path: [String]) -> Bool {
        !isTopLevelHealthMetrics(path) && path.last == "healthMetrics"
    }

    private static func isOptionalNativeHealthMetricField(_ path: [String]) -> Bool {
        path.count == 3 && path[0] == "healthMetrics" && path[1] == "*"
            && HealthMetricEntry.codingFieldNames.contains(path[2])
            && path[2] != "id" && path[2] != "date"
    }

    private static func isTopLevelHealthMetricRow(_ path: [String]) -> Bool {
        path == ["healthMetrics", "*"]
    }

    private static func normalizedHealthMetricRow(_ row: Self?) -> Self? {
        guard let fields = row?.fields else { return row }
        var normalized: [String: Self] = [:]
        for (key, value) in fields {
            let isOptionalNative = HealthMetricEntry.codingFieldNames.contains(key)
                && key != "id" && key != "date"
            if isOptionalNative && value == .null { continue }
            normalized[key] = value
        }
        return .object(normalized)
    }

    private static func identity(
        _ row: Self,
        by path: [String],
        preferDateForNestedHealthMetrics: Bool = false
    ) -> String? {
        if isTopLevelHealthMetrics(path) || (preferDateForNestedHealthMetrics && isNestedHealthMetrics(path)) {
            return row.fields?["date"]?.string
        }
        guard let id = row.fields?["id"]?.string, let uuid = UUID(uuidString: id) else { return nil }
        return uuid.uuidString
    }

    /// Only arrays with unique, stable identities may be merged item by item.
    /// Positional arrays, duplicates and unknown shapes are handled atomically.
    private static func indexed(
        _ rows: [Self],
        by path: [String],
        preferDateForNestedHealthMetrics: Bool = false
    ) -> (order: [String], rows: [String: Self])? {
        var order: [String] = []
        var index: [String: Self] = [:]
        for row in rows {
            guard let id = identity(row, by: path, preferDateForNestedHealthMetrics: preferDateForNestedHealthMetrics),
                  index[id] == nil else { return nil }
            index[id] = row
            order.append(id)
        }
        return (order, index)
    }

    /// Fold duplicate legacy `healthMetrics` rows left-to-right by `"date"`,
    /// mirroring `HealthMetricEntry.deduplicatedByDate(_:)` for known native
    /// fields while preserving unknown extension fields losslessly (rejecting
    /// incompatible values for the same unknown field).
    private static func foldedHealthMetrics(_ rows: [Self]) -> (order: [String], rows: [String: Self])? {
        var order: [String] = []
        var index: [String: Self] = [:]
        for row in rows {
            guard let fields = row.fields, let date = fields["date"]?.string else { return nil }
            if var existing = index[date]?.fields {
                for (field, value) in fields {
                    if field == "id", let existingID = existing["id"], existingID != .null {
                        continue
                    }
                    if HealthMetricEntry.codingFieldNames.contains(field) {
                        if value != .null || existing[field] == nil {
                            existing[field] = value
                        }
                    } else if let prior = existing[field] {
                        guard prior == value else { return nil }
                    } else {
                        existing[field] = value
                    }
                }
                index[date] = .object(existing)
            } else {
                index[date] = row
                order.append(date)
            }
        }
        return (order, index)
    }

    private static func indexedOrFolded(
        _ rows: [Self],
        by path: [String],
        preferDateForNestedHealthMetrics: Bool = false
    ) -> (order: [String], rows: [String: Self])? {
        indexed(rows, by: path, preferDateForNestedHealthMetrics: preferDateForNestedHealthMetrics)
            ?? (isTopLevelHealthMetrics(path) ? foldedHealthMetrics(rows) : nil)
    }

    private static func indexedTriple(
        _ first: [Self],
        _ second: [Self],
        _ third: [Self],
        by path: [String]
    ) -> (
        first: (order: [String], rows: [String: Self]),
        second: (order: [String], rows: [String: Self]),
        third: (order: [String], rows: [String: Self])
    )? {
        if isNestedHealthMetrics(path),
           let i1 = indexed(first, by: path, preferDateForNestedHealthMetrics: true),
           let i2 = indexed(second, by: path, preferDateForNestedHealthMetrics: true),
           let i3 = indexed(third, by: path, preferDateForNestedHealthMetrics: true) {
            let sharedAddedDates = Set(i1.order).intersection(i2.order).subtracting(i3.order)
            let hasDistinctAddedUUIDs = sharedAddedDates.contains { date in
                guard let id1 = i1.rows[date]?.fields?["id"]?.string, let u1 = UUID(uuidString: id1),
                      let id2 = i2.rows[date]?.fields?["id"]?.string, let u2 = UUID(uuidString: id2) else {
                    return false
                }
                return u1 != u2
            }
            if !hasDistinctAddedUUIDs {
                return (i1, i2, i3)
            }
        }
        guard let i1 = indexedOrFolded(first, by: path),
              let i2 = indexedOrFolded(second, by: path),
              let i3 = indexedOrFolded(third, by: path) else {
            return nil
        }
        return (i1, i2, i3)
    }

    private static func sameHealthMetrics(_ lhs: Self?, _ rhs: Self?) -> Bool {
        if lhs == rhs { return true }
        guard let l = lhs?.rows, let r = rhs?.rows,
              let li = indexedOrFolded(l, by: ["healthMetrics"]),
              let ri = indexedOrFolded(r, by: ["healthMetrics"]) else { return false }
        return li.rows.mapValues(normalizedHealthMetricRow) == ri.rows.mapValues(normalizedHealthMetricRow)
    }

    private static func overlay(_ raw: Self?, _ before: Self?, _ after: Self?, path: [String] = []) throws -> Self? {
        let isHealthMetrics = isTopLevelHealthMetrics(path)
        if before == after || (isHealthMetrics && sameHealthMetrics(before, after)) {
            if isHealthMetrics, let rawRows = raw?.rows, indexed(rawRows, by: path) == nil,
               let folded = foldedHealthMetrics(rawRows) {
                return .array(folded.order.compactMap { folded.rows[$0] })
            }
            return raw
        }
        guard let after else { return nil }
        if let now = after.fields, let old = before?.fields {
            var result = raw?.fields ?? [:]
            for field in Set(old.keys).union(now.keys) {
                result[field] = try overlay(result[field], old[field], now[field], path: path + [field])
            }
            return .object(result)
        }
        if let a = after.rows, let b = before?.rows, let raw = raw?.rows {
            if isNestedHealthMetrics(path),
               let ai = indexed(a, by: path, preferDateForNestedHealthMetrics: true),
               let bi = indexed(b, by: path, preferDateForNestedHealthMetrics: true),
               let ri = indexed(raw, by: path, preferDateForNestedHealthMetrics: true) {
                return .array(try ai.order.compactMap { try overlay(ri.rows[$0], bi.rows[$0], ai.rows[$0], path: path + ["*"]) })
            }
            if let ai = indexed(a, by: path), let bi = indexed(b, by: path) {
                // Don't normalize away ambiguous loaded identities on a save,
                // except legacy duplicate-date healthMetrics which AppData already
                // deduplicates on load.
                guard let ri = indexedOrFolded(raw, by: path) else { throw Conflict() }
                // Retain extensions on matching rows but don't resurrect deleted
                // rows. New native rows use the typed encoder's representation.
                return .array(try ai.order.compactMap { try overlay(ri.rows[$0], bi.rows[$0], ai.rows[$0], path: path + ["*"]) })
            }
        }
        return after
    }

    private static func mergeValue(_ base: Self?, _ local: Self?, _ remote: Self?, path: [String] = []) throws -> Self? {
        if local == base && remote == base { return remote }
        let isHealthMetrics = isTopLevelHealthMetrics(path)
        let hasTopLevelHealthMetricsDiff = path.isEmpty && (
            local?.fields?["healthMetrics"] != base?.fields?["healthMetrics"]
            || remote?.fields?["healthMetrics"] != base?.fields?["healthMetrics"]
        )
        if !isHealthMetrics && !hasTopLevelHealthMetricsDiff {
            if local == base { return remote }
            if remote == base || local == remote { return local }
            if isTopLevelHealthMetricRow(path) {
                let normalizedBase = normalizedHealthMetricRow(base)
                let normalizedLocal = normalizedHealthMetricRow(local)
                let normalizedRemote = normalizedHealthMetricRow(remote)
                if normalizedLocal == normalizedBase { return remote }
                if normalizedRemote == normalizedBase || normalizedLocal == normalizedRemote { return local }
            }
            if isOptionalNativeHealthMetricField(path) {
                let normalizedBase = base == .null ? nil : base
                let normalizedLocal = local == .null ? nil : local
                let normalizedRemote = remote == .null ? nil : remote
                if normalizedLocal == normalizedBase { return remote }
                if normalizedRemote == normalizedBase || normalizedLocal == normalizedRemote { return local }
            }
        }
        if let left = local?.fields, let right = remote?.fields, base == nil || base?.fields != nil {
            let previous = base?.fields ?? [:]
            var merged: [String: Self] = [:]
            for field in Set(previous.keys).union(left.keys).union(right.keys) {
                merged[field] = try mergeValue(previous[field], left[field], right[field], path: path + [field])
            }
            return .object(merged)
        }
        if let l = local?.rows, let r = remote?.rows, base == nil || base?.rows != nil,
           let (li, ri, bi) = indexedTriple(l, r, base?.rows ?? [], by: path) {
            let common = Set(bi.order).intersection(li.order).intersection(ri.order)
            let baseOrder = bi.order.filter { common.contains($0) }
            let localOrder = li.order.filter { common.contains($0) }
            let cloudOrder = ri.order.filter { common.contains($0) }
            if !isHealthMetrics,
               localOrder != baseOrder && cloudOrder != baseOrder && localOrder != cloudOrder {
                throw Conflict()
            }
            let order = localOrder != baseOrder && cloudOrder == baseOrder
                ? li.order + ri.order.filter { li.rows[$0] == nil }
                : ri.order + li.order.filter { ri.rows[$0] == nil }
            let merged = try order.compactMap { id -> Self? in
                var localRow = li.rows[id]
                // Two devices can independently create a sample for the same
                // day. The date identifies it, so retain the published UUID
                // while still checking every measurement for conflicts.
                if isHealthMetrics, bi.rows[id] == nil,
                   var fields = localRow?.fields, let remoteID = ri.rows[id]?.fields?["id"] {
                    fields["id"] = remoteID
                    localRow = .object(fields)
                }
                return try mergeValue(bi.rows[id], localRow, ri.rows[id], path: path + ["*"])
            }
            // A goal's latest check-in is consumed via .last, not just a set.
            // Health metrics are a date-keyed set with no user-defined order.
            if path.last == "checkIns" || isHealthMetrics {
                return .array(merged.enumerated().sorted { lhs, rhs in
                    let a = lhs.element.fields?["date"]?.string ?? ""
                    let b = rhs.element.fields?["date"]?.string ?? ""
                    return a == b ? lhs.offset < rhs.offset : a < b
                }.map(\.element))
            }
            return .array(merged)
        }
        if isHealthMetrics {
            if sameHealthMetrics(local, base) { return remote }
            if sameHealthMetrics(remote, base) || sameHealthMetrics(local, remote) { return local }
        }
        throw Conflict()
    }

    /// A suspicious legacy contraction is blocked, not automatically filled
    /// by union (which would revive legitimate deletions). Narrow deletions
    /// still merge normally. A confirmed replacement can carry its exact parent.
    static func suspiciousContraction(previous: AppData, incoming: AppData) -> Bool {
        let p = [previous.goals.count, previous.habits.count, previous.bodyEntries.count,
                 previous.healthMetrics.count, previous.alcoholDrinks.count, previous.nicotineEntries.count,
                 previous.bloodTests.count, previous.bloodDonations.count, previous.saunaSessions.count,
                 previous.eyeExams.count, previous.epigeneticTests.count, previous.genomeVisitNotes.count]
        let i = [incoming.goals.count, incoming.habits.count, incoming.bodyEntries.count,
                 incoming.healthMetrics.count, incoming.alcoholDrinks.count, incoming.nicotineEntries.count,
                 incoming.bloodTests.count, incoming.bloodDonations.count, incoming.saunaSessions.count,
                 incoming.eyeExams.count, incoming.epigeneticTests.count, incoming.genomeVisitNotes.count]
        let erased = zip(p, i).filter { $0.0 >= 2 && $0.1 == 0 }.count
        let reductions = zip(p, i).reduce(0) { $0 + max(0, $1.0 - $1.1) }
        let total = p.reduce(0, +)
        return erased >= 2 || (total >= 3 && !incoming.hasUserData) ||
               (reductions >= 10 && reductions * 2 >= total) ||
               (previous.goals.count >= 3 && incoming.goals.isEmpty)
    }
}
