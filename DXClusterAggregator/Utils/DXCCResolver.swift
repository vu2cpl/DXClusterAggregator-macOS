import Foundation

/// Maps a callsign to its DXCC entity using data loaded from the ClubLog cty.xml file.
/// Uses longest-prefix matching; exact-call exceptions take priority.
class DXCCResolver {
    /// ADIF id of the United States — where a `KG4` 2×1 or 2×3 call belongs.
    private static let usa = 291

    private var entities: [Int: DXCCEntity] = [:]
    private var exactMap: [String: Int] = [:]     // full call -> DXCC
    private var prefixMap: [String: Int] = [:]    // prefix -> DXCC

    // Pre-sorted prefix list (longest first) for fast longest-match
    private var sortedPrefixes: [String] = []

    var isLoaded: Bool { !entities.isEmpty }
    var entityCount: Int { entities.count }

    func load(entities: [Int: DXCCEntity], rules: [CTYPrefixRule]) {
        self.entities = entities

        exactMap.removeAll()
        prefixMap.removeAll()

        // Only load rules currently active "now". Historical / deleted entity
        // rules (e.g. KARELO-FINN REP ended 1960) must not contaminate today's
        // lookups.
        let now = Date()
        for rule in rules where rule.isActive(at: now) {
            if rule.isExact {
                exactMap[rule.call] = rule.adif
            } else {
                // Only keep the first seen if duplicates (prefixes are usually unique)
                if prefixMap[rule.call] == nil {
                    prefixMap[rule.call] = rule.adif
                }
            }
        }

        sortedPrefixes = prefixMap.keys.sorted { $0.count > $1.count }
    }

    /// Resolve a callsign to a DXCC entity ID.
    /// Returns nil if no data is loaded, there is no match, or the call is
    /// flagged by ClubLog as a non-DX operation (beacons, satellites, Internet
    /// repeaters — those records have adif=0).
    func resolve(_ callsign: String) -> Int? {
        let call = callsign.uppercased()
        let cleanCall = normalizeCall(call)

        // 1) exact match wins (includes ClubLog exception overrides)
        if let adif = exactMap[cleanCall] {
            return adif > 0 ? adif : nil
        }

        // 2) the one rule cty.xml does not carry as data: a KG4 2×1 or 2×3
        //    call is the USA, not Guantanamo Bay (see isUSKG4)
        if Self.isUSKG4(cleanCall), entities[Self.usa] != nil {
            return Self.usa
        }

        // 3) longest prefix match
        for prefix in sortedPrefixes where cleanCall.hasPrefix(prefix) {
            if let adif = prefixMap[prefix] {
                return adif > 0 ? adif : nil
            }
        }

        return nil
    }

    /// True if the callsign is flagged by ClubLog as a non-DX operation
    /// (beacons like OH2B / 4X6TU, ISS / satellites, Internet gateways).
    /// Used to skip alert classification and highlighting for these spots.
    func isNonDXOperation(_ callsign: String) -> Bool {
        let cleanCall = normalizeCall(callsign.uppercased())
        if let adif = exactMap[cleanCall], adif == 0 { return true }
        return false
    }

    /// Look up entity info by ADIF/DXCC id.
    func entity(for adif: Int) -> DXCCEntity? {
        entities[adif]
    }

    /// Return the entity name for a callsign (convenience).
    func entityName(for callsign: String) -> String? {
        guard let adif = resolve(callsign) else { return nil }
        return entities[adif]?.name
    }

    // MARK: - KG4: Guantanamo Bay or the USA

    /// True for `KG4` plus a one- or three-letter suffix: an ordinary US
    /// station in call area 4, not Guantanamo Bay.
    ///
    /// Only `KG4` with a two-letter suffix (`KG4AB`) is Guantanamo. The FCC
    /// issues the 2×3 form (`KG4OJT`) to stateside amateurs, and the 2×1 form
    /// (`KG4R`) to Extra-class vanity applicants. cty.xml has one bare `KG4`
    /// prefix rule for Guantanamo; ClubLog applies the suffix-length rule in
    /// its own code, and its exceptions list only the `KG4` calls that are
    /// somewhere *else* (`KG4TJS` Alaska), never all the ones that are simply
    /// USA. So a plain prefix walk sends them to Guantanamo, a false New Band
    /// or New Mode alert. Exceptions still win: `resolve` checks them first.
    ///
    /// Takes a normalized call: `KG4OJT/P` qualifies, while `KG4/KG4OJT` (a US
    /// station operating from Guantanamo) normalizes to `KG4` and does not.
    /// `KG44WW`, a special-event call, has a digit in its suffix and does not.
    /// The same rule as dxca's `is_us_kg4` (v2.22.1 for 2×3, v2.26.1 for 2×1).
    static func isUSKG4(_ cleanCall: String) -> Bool {
        guard cleanCall.hasPrefix("KG4"), cleanCall.count == 4 || cleanCall.count == 6 else {
            return false
        }
        return cleanCall.dropFirst(3).allSatisfy { $0.isASCII && $0.isUppercase }
    }

    // MARK: - Callsign normalization

    /// Normalize a slash-portable callsign.
    /// - "K1JT/P", "W1AW/4", "N6XX/M" -> drop the suffix
    /// - "VP8/K1JT", "JA1/W1AW" -> use the DX prefix (the shorter side before slash is typically the override)
    private func normalizeCall(_ call: String) -> String {
        guard call.contains("/") else { return call }
        let parts = call.split(separator: "/").map(String.init)
        guard parts.count == 2 else { return parts.first ?? call }

        let a = parts[0]
        let b = parts[1]

        // Simple portable suffixes (including /B = beacon, /LH = lighthouse, etc.)
        let portableSuffixes: Set<String> = [
            "P", "M", "MM", "AM", "QRP", "A", "B", "LH", "BCN"
        ]
        if portableSuffixes.contains(b) { return a }
        if portableSuffixes.contains(a) { return b }

        // Numeric call-area suffix like "W1AW/4"
        if b.count <= 2, b.allSatisfy({ $0.isNumber || $0.isLetter }), b.contains(where: { $0.isNumber }), !b.contains(where: { $0.isLetter && $0.isUppercase == false }) {
            // Numeric or short -> treat as call-area override, keep main call
            return a
        }

        // Prefix override like "VP8/K1JT" -> use VP8 as location
        // Rule: shorter of the two is usually the location prefix
        return a.count <= b.count ? a : b
    }
}
