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
        // Most common first: every failed attempt throws, and numbers dominate.
        if c.decodeNil() { self = .null }
        else if let value = try? c.decode(Decimal.self) { self = .number(value) }
        else if let value = try? c.decode(String.self) { self = .string(value) }
        else if let value = try? c.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? c.decode([String: Self].self) { self = .object(value) }
        else { self = .array(try c.decode([Self].self)) }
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

    /// Compares what the user stored, ignoring sync bookkeeping.
    static func sameContent(_ lhs: Data, _ rhs: Data) throws -> Bool {
        var l = try parse(lhs).fields
        var r = try parse(rhs).fields
        l?.removeValue(forKey: replacementKey)
        r?.removeValue(forKey: replacementKey)
        return l == r
    }

    // MARK: - Lineage

    private static let ancestorsKey = "ancestors"
    /// Room for a device that stays offline while others keep saving.
    static let lineageLimit = 256

    private static func revisionID(_ bytes: Data) -> String { String(signature(bytes).prefix(16)) }

    /// Revisions this document was built from, oldest first. Older app versions
    /// and PortOS drop the sync marker on every edit, so a list that is present
    /// was maintained by each writer since it began.
    private static func ancestors(of bytes: Data) -> [String] {
        (try? JSONDecoder().decode(LineageOnly.self, from: bytes))?.sync?.ancestors?
            .split(separator: " ").map(String.init) ?? []
    }

    /// Reads the marker without building the whole document, which every save would pay for.
    private struct LineageOnly: Decodable {
        struct Marker: Decodable { let ancestors: String? }
        let sync: Marker?
        enum CodingKeys: String, CodingKey { case sync = "_mortalLoomSync" }
    }

    /// Record the exact revisions that a new document replaces or combines, so
    /// that a later conflict can prove which revision two devices last shared.
    static func recordingLineage(_ bytes: Data, replacing parents: [Data]) throws -> Data {
        guard var fields = try parse(bytes).fields else { throw Conflict() }
        var seen: Set<String> = []
        let lineage = (parents.flatMap(ancestors) + parents.map(revisionID)).filter { seen.insert($0).inserted }
        var marker = fields[replacementKey]?.fields ?? ["version": .number(1), "kind": .string("edit")]
        marker[ancestorsKey] = .string(lineage.suffix(lineageLimit).joined(separator: " "))
        fields[replacementKey] = .object(marker)
        return try encoded(Self.object(fields))
    }

    /// A restored backup replaces whatever was there. It must not claim to
    /// continue the history it was once part of.
    static func withoutLineage(_ bytes: Data) throws -> Data {
        ancestors(of: bytes).isEmpty ? bytes : try withoutReplacementMarker(bytes)
    }

    enum ConflictPlan: Equatable {
        /// This device wrote `own` from `base` and can combine it with `other`.
        case merge(base: Data, own: Data, other: Data)
        /// The device that made the offline edit has to combine the versions.
        case wait
        /// Nothing proves a safe merge, so the user has to choose.
        case review
    }

    /// `written` holds the revisions this device last wrote or verified.
    static func conflictPlan(current: Data, conflicts: [Data], written: [Data], lastUploaded: Data?) -> ConflictPlan {
        guard conflicts.count == 1, let conflict = conflicts.first, !written.isEmpty else { return .review }
        if current == conflict {
            return written.contains(current) ? .merge(base: current, own: current, other: current) : .wait
        }
        // Both can be ours if the app stopped after publishing a merge. Lineage
        // then shows that the merge replaces the earlier edit.
        guard let own = [current, conflict].first(where: { written.contains($0) && $0 != lastUploaded }) else {
            // Without a common revision no device can merge, for example when
            // PortOS or an older app version wrote one side. Don't wait for it.
            let histories = [current, conflict].map { Set(ancestors(of: $0) + [revisionID($0)]) }
            return histories[0].isDisjoint(with: histories[1]) ? .review : .wait
        }
        let other = own == current ? conflict : current
        guard let base = sharedBase(own, other, uploaded: lastUploaded) else { return .review }
        return .merge(base: base, own: own, other: other)
    }

    /// The latest revision both documents descend from. A base that only one
    /// of them has seen would turn unseen records into deletions, and one that
    /// is too old would bring deleted records back.
    private static func sharedBase(_ own: Data, _ other: Data, uploaded: Data?) -> Data? {
        let ours = Set(ancestors(of: own))
        let theirs = Set(ancestors(of: other))
        if ours.contains(revisionID(other)) { return other }
        if theirs.contains(revisionID(own)) { return own }
        guard let uploaded else { return nil }
        let shared = ours.intersection(theirs)
        guard shared.contains(revisionID(uploaded)),
              shared.subtracting(ancestors(of: uploaded)) == [revisionID(uploaded)] else { return nil }
        return uploaded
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

    /// A value that Health imports write. `record` is the sibling key that
    /// shows an import wrote it: either `true` or a copy of the imported value.
    /// Nil if nothing else writes the value.
    private typealias ImportedField = (value: String, record: String?)

    /// Imported values by containing object. Each list is one reading, whose
    /// values make sense only together. A value that can also be typed must be
    /// listed here with its record, or a merge would drop typed edits.
    private static let importedReadings: [[String]: [[ImportedField]]] = [
        ["profile", "lifestyle"]: [
            [("sleepHoursPerNight", "sleepHoursFromHealthKit")],
            [("exerciseMinutesPerWeek", "exerciseMinutesFromHealthKit")],
            [("bmi", "bmiFromHealthKit")]
        ],
        ["bodyEntries", "*"]: [
            [("weightLbs", "weightFromHealthKit")],
            [("bodyFatPct", "bodyFatFromHealthKit")]
        ],
        ["healthMetrics", "*"]: [
            [("bloodPressureSystolic", "systolicFromHealthKit"), ("bloodPressureDiastolic", "diastolicFromHealthKit")],
            [("sleepHours", nil), ("sleepDeepHours", nil), ("sleepRemHours", nil), ("sleepCoreHours", nil),
             ("sleepStagesRecorded", nil)]
        ]
    ]

    /// The merged values of one reading, with their records. Two imports that differ
    /// aren't a conflict, since both read Apple Health and nobody typed either
    /// value: keep the cloud's whole reading. A value typed or cleared by the
    /// user on either side needs review.
    private static func mergedReading(
        _ reading: [ImportedField], base: [String: Self], local: [String: Self], remote: [String: Self]
    ) throws -> [String: Self] {
        func stored(_ field: ImportedField, _ side: [String: Self]) -> Self? {
            side[field.value] == .null ? nil : side[field.value]
        }
        func matchesRecord(_ field: ImportedField, _ side: [String: Self]) -> Bool {
            let value = stored(field, side)
            if field.value == "sleepStagesRecorded" {
                return value == nil || value == .boolean(true) || value == .boolean(false)
            }
            guard let key = field.record else { return value == nil || value?.number != nil }
            guard let value, value.number != nil, let record = side[key] else { return false }
            return record == .boolean(true) || record == value
        }
        // A record that was already out of date in the base proves nothing: a
        // writer that doesn't know about records may have typed that old value.
        func isImported(_ field: ImportedField, _ side: [String: Self]) -> Bool {
            guard matchesRecord(field, side) else { return false }
            guard let key = field.record, !matchesRecord(field, base) else { return true }
            return side[key] != base[key]
        }
        // Typing the imported value again removes its record, so it is an edit.
        func isUnchanged(_ field: ImportedField, _ side: [String: Self]) -> Bool {
            stored(field, side) == stored(field, base) && (isImported(field, side) || !isImported(field, base))
        }
        func holdsNoTypedEdit(_ field: ImportedField, _ side: [String: Self]) -> Bool {
            isUnchanged(field, side) || isImported(field, side)
        }
        // A record the side's value only happens to match would pass for an
        // import in the next merge, so it isn't kept.
        func merged(_ sources: [[String: Self]]) -> [String: Self] {
            var result: [String: Self] = [:]
            for (field, side) in zip(reading, sources) {
                result[field.value] = side[field.value]
                if let key = field.record, isImported(field, side) || !matchesRecord(field, side) {
                    result[key] = side[key]
                }
            }
            return result
        }
        let cloudReading = reading.map { _ in remote }
        // Two imports of the reading: take one whole, even where they agree on
        // the value that changed.
        let bothImported = [local, remote].allSatisfy { side in
            reading.allSatisfy { holdsNoTypedEdit($0, side) }
                && reading.contains { !isUnchanged($0, side) }
        }
        if bothImported { return merged(cloudReading) }
        var importsDiffer = false, usesLocal = false, usesRemote = false
        let sources = try reading.map { field in
            if stored(field, local) == stored(field, remote) {
                return isImported(field, remote) && !isImported(field, local) ? local : remote
            }
            if isUnchanged(field, local) {
                usesRemote = true
                return remote
            }
            if isUnchanged(field, remote) {
                usesLocal = true
                return local
            }
            guard isImported(field, local), isImported(field, remote) else { throw Conflict() }
            importsDiffer = true
            return remote
        }
        guard importsDiffer || (usesLocal && usesRemote) else { return merged(sources) }
        // The cloud's whole reading must not drop an edit made here, not even
        // one that only marks an equal value as typed. Without two differing
        // imports, a value typed there combines instead, as it would if the
        // devices had uploaded in the other order.
        let takesCloud = reading.allSatisfy {
            holdsNoTypedEdit($0, local)
                || (stored($0, local) == stored($0, remote) && !isImported($0, remote))
        } && (importsDiffer || reading.allSatisfy { holdsNoTypedEdit($0, remote) })
        if takesCloud { return merged(cloudReading) }
        // Edits to different values still combine.
        guard !importsDiffer else { throw Conflict() }
        return merged(sources)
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
                if case .boolean = fields["sleepStagesRecorded"] {
                    // Match mergeFields: a fresh sleep import replaces all stages.
                    for key in ["sleepDeepHours", "sleepRemHours", "sleepCoreHours"] { existing[key] = nil }
                }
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
                // Only Health imports write these measurements, so a difference
                // is never a lost edit. Blood pressure can be typed and doesn't
                // get here: `importedReadings` settles it with its row.
                if [normalizedLocal, normalizedRemote].allSatisfy({ $0 == nil || $0?.number != nil }) { return remote }
            }
        }
        // The scan record is recounted from the genome file, so two devices
        // redoing it is not a conflict: keep the later scan, and between two
        // counts of one scan the newer marker rules.
        if path == ["genomeScanRecord"], let left = local?.fields, let right = remote?.fields {
            // A recount of the original import must not supersede a
            // replacement, even if the two devices' clocks disagree.
            let original = base?.fields?["importID"]
            if left["importID"] != right["importID"] {
                if left["importID"] == original, right["importID"] != nil { return remote }
                if right["importID"] == original, left["importID"] != nil { return local }
            }
            func age(_ record: [String: Self]) -> (Decimal, Decimal) {
                (record["scannedAt"]?.number ?? 0, record["rulesRevision"]?.number ?? 0)
            }
            return age(left) > age(right) ? local : remote
        }
        if let left = local?.fields, let right = remote?.fields, base == nil || base?.fields != nil {
            let previous = base?.fields ?? [:]
            var merged: [String: Self] = [:]
            var settled: Set<String> = []
            for reading in importedReadings[path] ?? [] {
                let values = try mergedReading(reading, base: previous, local: left, remote: right)
                merged.merge(values) { _, new in new }
                settled.formUnion(reading.flatMap { [$0.value, $0.record].compactMap { $0 } })
            }
            for field in Set(previous.keys).union(left.keys).union(right.keys).subtracting(settled) {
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
        let p = previous.trackedCollectionCounts
        let i = incoming.trackedCollectionCounts
        let erased = zip(p, i).filter { $0.0 >= 2 && $0.1 == 0 }.count
        let reductions = zip(p, i).reduce(0) { $0 + max(0, $1.0 - $1.1) }
        let total = p.reduce(0, +)
        return erased >= 2 || (total >= 3 && !incoming.hasUserData) ||
               (reductions >= 10 && reductions * 2 >= total) ||
               (previous.goals.count >= 3 && incoming.goals.isEmpty)
    }
}
