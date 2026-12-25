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
        let cleanCall = place(call)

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
        let cleanCall = place(callsign.uppercased())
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
    /// Takes a `place` result: `KG4OJT/P` qualifies, while `KG4/KG4OJT` (a US
    /// station operating from Guantanamo) normalizes to `KG4` and does not.
    /// `KG44WW`, a special-event call, has a digit in its suffix and does not.
    /// The same rule as dxca's `is_us_kg4` (v2.22.1 for 2×3, v2.26.1 for 2×1).
    static func isUSKG4(_ cleanCall: String) -> Bool {
        guard cleanCall.hasPrefix("KG4"), cleanCall.count == 4 || cleanCall.count == 6 else {
            return false
        }
        return cleanCall.dropFirst(3).allSatisfy { $0.isASCII && $0.isUppercase }
    }

    // MARK: - Where a slashed call is

    /// The form of `call` that says where the station **is**: what the exact
    /// and prefix rules are looked up with. `call` is uppercase. The same
    /// rules as dxca's `DxccResolver::place` (v2.26.3).
    ///
    /// Two steps come before `normalizeCall`, because both need the loaded
    /// rules:
    ///
    /// 1. A slashed call ClubLog lists as an exception is used whole.
    ///    Normalizing first dropped or swapped a part, so an exception with a
    ///    slash in it could never match: `LU8EKC/D` (Argentina) was looked up
    ///    as `D` and had no entity.
    /// 2. A suffix of one letter and one digit is a prefix when some rule
    ///    matches it: `K1ABC/P4` is Aruba. `normalizeCall` drops every
    ///    two-character suffix as a call area, which hid a real new one
    ///    behind the operator's home country. With no matching rule (`/1M`)
    ///    it is still dropped.
    ///
    /// Step 2 needs step 1: ClubLog lists `VE2EDK/Z2` as Canada precisely
    /// because the suffix rule alone says Zimbabwe.
    private func place(_ call: String) -> String {
        guard call.contains("/") else { return call }
        if exactMap[call] != nil { return call }
        if let suffix = Self.twoCharPrefixSuffix(call),
           let prefix = sortedPrefixes.first(where: { suffix.hasPrefix($0) }),
           prefixMap[prefix, default: 0] > 0 {
            return suffix
        }
        return normalizeCall(call)
    }

    /// The `P4` of `K1ABC/P4`: the suffix of a two-part call when it is
    /// exactly one letter and one digit, in either order (`P4`, `4X`).
    ///
    /// The base has to be longer than two characters: in `P4/W1` neither side
    /// is a callsign, so there is no suffix to read.
    private static func twoCharPrefixSuffix(_ call: String) -> String? {
        let parts = call.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count > 2, parts[1].count == 2,
              let a = parts[1].first, let b = parts[1].last else { return nil }
        let letters: ClosedRange<Character> = "A"..."Z"
        let digits: ClosedRange<Character> = "0"..."9"
        let mixed = (letters.contains(a) && digits.contains(b))
            || (digits.contains(a) && letters.contains(b))
        return mixed ? String(parts[1]) : nil
    }

    /// The states of each US call area, for `usAreaState`.
    private static let statesByArea: [Character: Set<String>] = [
        "1": ["CT", "MA", "ME", "NH", "RI", "VT"],
        "2": ["NJ", "NY"],
        "3": ["DC", "DE", "MD", "PA"],
        "4": ["AL", "FL", "GA", "KY", "NC", "SC", "TN", "VA"],
        "5": ["AR", "LA", "MS", "NM", "OK", "TX"],
        "6": ["CA"],
        "7": ["AZ", "ID", "MT", "NV", "OR", "UT", "WA", "WY"],
        "8": ["MI", "OH", "WV"],
        "9": ["IL", "IN", "WI"],
        "0": ["CO", "IA", "KS", "MN", "MO", "ND", "NE", "SD"],
    ]

    /// `W1AW/4AL` → `W4`: a US call whose suffix is a call-area digit plus a
    /// state in that area. `nil` for anything else.
    ///
    /// Without it the suffix falls through to the prefix override and `4AL`
    /// is read as Mexico's `4A`, `4VA` as Haiti's `4V`: false New Band alerts
    /// in dxca on 2026-12-23. The state has to belong to the area and the
    /// base has to be a US call, or a real prefix such as `K1ABC/3DA`
    /// (Eswatini) would be swallowed too. Answers with the area, not the base
    /// call, because the suffix says where the station is: `KH6XYZ/4AL` is in
    /// Alabama, not Hawaii. The same rule as dxca's `us_area_state` (v2.26.2).
    private static func usAreaState(base: String, suffix: String) -> String? {
        let head = Array(base.prefix(2))
        guard base.count >= 3, suffix.count == 3, let area = suffix.first else { return nil }
        let aToL: ClosedRange<Character> = "A"..."L"
        let isUSCall = ["K", "N", "W"].contains(head[0])
            || (head[0] == "A" && aToL.contains(head[1]))
        guard isUSCall,
              statesByArea[area]?.contains(String(suffix.dropFirst())) == true else { return nil }
        return "W\(area)"
    }

    // MARK: - Callsign normalization

    /// Normalize a slash-portable callsign.
    /// - "K1JT/P", "W1AW/4", "N6XX/M" -> drop the suffix
    /// - "W1AW/4AL" -> the US call area (see `usAreaState`)
    /// - "VP8/K1JT", "JA1/W1AW" -> use the DX prefix (the shorter side before slash is typically the override)
    ///
    /// `place` runs first and keeps the two-character suffixes that are
    /// country prefixes (`K1ABC/P4`) from reaching here.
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

        if let area = Self.usAreaState(base: a, suffix: b) { return area }

        // Prefix override like "VP8/K1JT" -> use VP8 as location
        // Rule: shorter of the two is usually the location prefix
        return a.count <= b.count ? a : b
    }
}
