import Foundation
import Compression

/// Handles downloading the user's ADIF log and the ClubLog cty.xml country file,
/// parsing them, and persisting the resulting LogMatrix and DXCC data locally.
@MainActor
class ClubLogClient: ObservableObject {
    @Published var isRefreshing = false
    @Published var statusMessage = "Not loaded"
    @Published var lastRefresh: Date? = nil
    @Published var qsoCount: Int = 0
    @Published var dxccCount: Int = 0

    private(set) var matrix = LogMatrix()
    private(set) var resolver = DXCCResolver()

    // MARK: - Paths

    private var appSupportDir: URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("DXClusterAggregator", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var adifPath: URL { appSupportDir.appendingPathComponent("log.adi") }
    private var ctyPath: URL { appSupportDir.appendingPathComponent("cty.xml") }
    private var matrixPath: URL { appSupportDir.appendingPathComponent("matrix.json") }
    private var metaPath: URL { appSupportDir.appendingPathComponent("clublog_meta.json") }

    struct Meta: Codable {
        let lastRefresh: Date
        let qsoCount: Int
        let dxccCount: Int
    }

    // MARK: - Load cached data on startup

    func loadCachedData() {
        // Load cty.xml if present
        if FileManager.default.fileExists(atPath: ctyPath.path) {
            if let data = try? Data(contentsOf: ctyPath) {
                let parser = CTYParser()
                if parser.parse(data: data) {
                    resolver.load(entities: parser.entities, rules: parser.prefixRules)
                }
            }
        }

        // Load cached matrix
        if let data = try? Data(contentsOf: matrixPath),
           let cached = try? JSONDecoder().decode(LogMatrix.self, from: data) {
            matrix = cached
        }

        // Load metadata
        if let data = try? Data(contentsOf: metaPath),
           let meta = try? JSONDecoder().decode(Meta.self, from: data) {
            lastRefresh = meta.lastRefresh
            qsoCount = meta.qsoCount
            dxccCount = meta.dxccCount
        }

        updateStatusText()
    }

    // MARK: - Refresh

    /// Download cty.xml and ADIF log, parse, and save.
    func refresh(config: ClubLogConfig) async {
        isRefreshing = true
        defer { isRefreshing = false }

        statusMessage = "Refreshing..."

        // 1. Download cty.xml. The app ships with a ClubLog developer key, so
        //    this needs nothing from the user; a key typed into Settings
        //    overrides the built-in one.
        guard await downloadCountryFile(apiKey: config.effectiveAPIKey) != .stop else { return }

        // 2. Download ADIF log (requires callsign + email + app password)
        guard !config.callsign.isEmpty, !config.email.isEmpty, !config.appPassword.isEmpty else {
            statusMessage = "Need callsign, email and app password"
            return
        }

        let logCredentials = [config.callsign, config.email, config.appPassword]
        if ClubLogRejection.isRejected(.logCredentials, credentials: logCredentials) {
            statusMessage = "ClubLog rejected these credentials - check the email and app password"
            return
        }

        statusMessage = "Downloading log..."
        do {
            let adifData = try await downloadADIF(
                callsign: config.callsign,
                email: config.email,
                password: config.appPassword
            )
            ClubLogRejection.clear(.logCredentials)
            try adifData.write(to: adifPath)

            statusMessage = "Parsing log..."
            let content = String(data: adifData, encoding: .utf8)
                ?? String(data: adifData, encoding: .isoLatin1)
                ?? ""
            let records = ADIFParser.parse(content)

            // Build matrix
            var newMatrix = LogMatrix()
            let bandFilter = config.importBands  // empty = include all
            for record in records {
                guard let call = record.call,
                      let band = record.band,
                      let mode = record.mode else { continue }

                // Apply band filter (empty = all; sentinel "__NONE__" = filter everything out)
                if bandFilter == ["__NONE__"] { continue }
                if !bandFilter.isEmpty && !bandFilter.contains(band) { continue }

                // Prefer explicit DXCC in ADIF, else resolve from callsign
                let dxcc: Int?
                if let d = record.dxcc {
                    dxcc = d
                } else {
                    dxcc = resolver.resolve(call)
                }

                if let d = dxcc {
                    // Skip QSOs whose DXCC is not a real, currently-recognised
                    // entity. This filters out:
                    //   - adif <= 0  (ClubLog's 'invalid operation' tag)
                    //   - deleted / unknown adif codes (e.g. 997) that the
                    //     current cty.xml doesn't have an entity record for
                    // Otherwise these would inflate the matrix's DXCC count.
                    guard d > 0, resolver.entity(for: d) != nil else { continue }

                    // Collapse FT8/FT4/JT*/RTTY/etc. → DATA; CW / PHONE separate.
                    // This matches how DXCC/LOTW/ClubLog award tracking groups modes.
                    let canonicalMode = ModeNormalizer.canonical(mode)
                    newMatrix.record(
                        dxcc: d, band: band, mode: canonicalMode,
                        call: call, confirmed: record.isConfirmed
                    )
                }
            }

            matrix = newMatrix
            qsoCount = records.count
            dxccCount = matrix.totalDXCCCount
            lastRefresh = Date()

            // Save matrix + metadata
            if let data = try? JSONEncoder().encode(matrix) {
                try? data.write(to: matrixPath)
            }

            let meta = Meta(lastRefresh: lastRefresh!, qsoCount: qsoCount, dxccCount: dxccCount)
            if let data = try? JSONEncoder().encode(meta) {
                try? data.write(to: metaPath)
            }

            statusMessage = "Loaded \(qsoCount) QSOs, \(dxccCount) DXCCs"
        } catch let error as ClubLogError where error.isForbidden {
            ClubLogRejection.record(.logCredentials, credentials: logCredentials)
            statusMessage = "ClubLog rejected the email / app password (403) - it will not be "
                + "retried until you change one of them"
        } catch {
            statusMessage = "Log download failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Country file

    /// How old the cached cty.xml may get before the app fetches a new one on
    /// its own. Weekly, the same cadence as dxca's `cty_refresh_days = 7`.
    /// Before 2026-12-15 cty.xml came only with the manual "Refresh from ClubLog"
    /// button, so on this Mac it sat at 2026-08-23 for 16 weeks and missed
    /// 504 exceptions (new DXpeditions and special-event calls) — each one a
    /// spot resolved by bare prefix, i.e. a wrong entity or a false alert.
    static let countryFileMaxAge: TimeInterval = 7 * 24 * 60 * 60

    /// True when the cached cty.xml is missing or at least `countryFileMaxAge`
    /// old. Age is the file's modification time, which only a download that
    /// parsed can set (`downloadCountryFile` writes after parsing), so a
    /// truncated or HTML error body never counts as a fresh file.
    static func countryFileIsStale(modified: Date?, now: Date) -> Bool {
        guard let modified else { return true }
        return now.timeIntervalSince(modified) >= countryFileMaxAge
    }

    enum CountryFileOutcome { case loaded, skipped, stop }

    /// Download, parse and install cty.xml. `.stop` means the caller must not
    /// go on to the log: a 403 (latched, never retried — retrying a rejected
    /// key is what gets a host firewalled) or a failed download.
    private func downloadCountryFile(apiKey: String) async -> CountryFileOutcome {
        if ClubLogRejection.isRejected(.ctyAPIKey, credentials: [apiKey]) {
            statusMessage = "ClubLog rejected this API key - enter a different one under Advanced"
            return .stop
        }
        guard !apiKey.isEmpty else {
            statusMessage = "Note: no API key available - skipping country file"
            return .skipped
        }
        statusMessage = "Downloading country file..."
        do {
            let ctyData = try await downloadCTY(apiKey: apiKey)
            ClubLogRejection.clear(.ctyAPIKey)

            let parser = CTYParser()
            guard parser.parse(data: ctyData) else {
                // Keep the old file: writing this one would reset its age and
                // hold off the next automatic attempt for a week.
                statusMessage = "CTY parse failed"
                return .skipped
            }
            try ctyData.write(to: ctyPath)
            resolver.load(entities: parser.entities, rules: parser.prefixRules)
            return .loaded
        } catch let error as ClubLogError where error.isForbidden {
            ClubLogRejection.record(.ctyAPIKey, credentials: [apiKey])
            statusMessage = "ClubLog rejected the API key (403) - it will not be retried "
                + "until you change it under Advanced"
            return .stop
        } catch {
            statusMessage = "CTY download failed: \(error.localizedDescription)"
            return .stop
        }
    }

    /// Fetch cty.xml alone when the cached copy is stale. Called at launch and
    /// on a timer. Only the country file: the log download needs the
    /// operator's ClubLog password and stays on the button. Returns true when
    /// a new file was loaded, so the caller can reclassify the spots it holds.
    ///
    /// The timer that calls this ticks every few hours, not weekly, so a
    /// failed download (offline at launch) is retried later that day rather
    /// than a week on; a 403 is latched and never retried.
    func refreshCountryFileIfStale(config: ClubLogConfig, now: Date = Date()) async -> Bool {
        // No key (a source build, nothing typed under Advanced): stay quiet
        // rather than overwrite the status line with a note every tick.
        guard !isRefreshing, !config.effectiveAPIKey.isEmpty else { return false }
        let modified = (try? FileManager.default.attributesOfItem(atPath: ctyPath.path))?[
            .modificationDate] as? Date
        guard Self.countryFileIsStale(modified: modified, now: now) else { return false }

        isRefreshing = true
        defer { isRefreshing = false }
        let outcome = await downloadCountryFile(apiKey: config.effectiveAPIKey)
        guard outcome == .loaded else { return false }
        updateStatusText()
        return true
    }

    // MARK: - HTTP downloads

    private func downloadCTY(apiKey: String) async throws -> Data {
        let urlString = "https://cdn.clublog.org/cty.php?api=\(apiKey)"
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "ClubLog", code: -1, userInfo: [NSLocalizedDescriptionKey: "Bad CTY URL"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 60

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClubLogError.other("CTY download: no HTTP response")
        }
        // 403 is not just another failure: it means ClubLog rejected the key,
        // and they ask that a rejected credential stop being sent rather than
        // be retried.
        if http.statusCode == 403 {
            throw ClubLogError.forbidden("ClubLog rejected the API key (HTTP 403)")
        }
        guard http.statusCode == 200 else {
            throw ClubLogError.other("CTY download: HTTP \(http.statusCode)")
        }

        // Response is gzipped XML. Decompress if needed.
        if data.count >= 2 && data[0] == 0x1f && data[1] == 0x8b {
            return try gunzip(data)
        }
        return data
    }

    private func downloadADIF(callsign: String, email: String, password: String) async throws -> Data {
        let urlString = "https://clublog.org/getadif.php"
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "ClubLog", code: -1, userInfo: [NSLocalizedDescriptionKey: "Bad ADIF URL"])
        }

        let params = [
            "email": email,
            "password": password,
            "call": callsign
        ]
        let body = params.map { key, value in
            let encKey = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
            let encVal = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
            return "\(encKey)=\(encVal)"
        }.joined(separator: "&")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = body.data(using: .utf8)
        req.timeoutInterval = 120

        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw ClubLogError.other("ADIF download: no HTTP response")
        }
        if http.statusCode == 403 {
            throw ClubLogError.forbidden(
                "ClubLog rejected the email / app password (HTTP 403)")
        }
        guard http.statusCode == 200 else {
            throw ClubLogError.other("ADIF download: HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - gzip decompression using Apple Compression framework

    private func gunzip(_ data: Data) throws -> Data {
        // Strip the gzip header to get the raw deflate stream
        guard data.count > 18 else {
            throw NSError(domain: "gunzip", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Data too short"])
        }

        var offset = 10
        let flags = data[3]
        if (flags & 0x08) != 0 {  // FNAME
            while offset < data.count && data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x10) != 0 {  // FCOMMENT
            while offset < data.count && data[offset] != 0 { offset += 1 }
            offset += 1
        }
        if (flags & 0x02) != 0 { offset += 2 } // FHCRC

        // Trailing 8 bytes are CRC32 + ISIZE
        guard data.count > offset + 8 else {
            throw NSError(domain: "gunzip", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Malformed gzip"])
        }
        let deflateData = data.subdata(in: offset..<(data.count - 8))

        // Use streaming decode so we don't have to guess the output size up-front.
        let streamPtr = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { streamPtr.deallocate() }

        var status = compression_stream_init(streamPtr, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard status != COMPRESSION_STATUS_ERROR else {
            throw NSError(domain: "gunzip", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "stream init failed"])
        }
        defer { compression_stream_destroy(streamPtr) }

        let chunkSize = 256 * 1024
        let destBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { destBuffer.deallocate() }

        var output = Data()

        try deflateData.withUnsafeBytes { (rawBuf: UnsafeRawBufferPointer) -> Void in
            guard let srcBase = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            // Initial source pointer setup
            streamPtr.pointee.src_ptr = srcBase
            streamPtr.pointee.src_size = deflateData.count
            streamPtr.pointee.dst_ptr = destBuffer
            streamPtr.pointee.dst_size = chunkSize

            while true {
                status = compression_stream_process(streamPtr, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                switch status {
                case COMPRESSION_STATUS_OK, COMPRESSION_STATUS_END:
                    let produced = chunkSize - streamPtr.pointee.dst_size
                    if produced > 0 {
                        output.append(destBuffer, count: produced)
                    }
                    if status == COMPRESSION_STATUS_END { return }
                    // Reset destination buffer for next iteration
                    streamPtr.pointee.dst_ptr = destBuffer
                    streamPtr.pointee.dst_size = chunkSize
                case COMPRESSION_STATUS_ERROR:
                    throw NSError(domain: "gunzip", code: -4,
                                  userInfo: [NSLocalizedDescriptionKey: "decode error"])
                default:
                    return
                }
            }
        }

        return output
    }

    // MARK: - Helpers

    private func updateStatusText() {
        if let date = lastRefresh {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            statusMessage = "Last: \(formatter.string(from: date))  |  \(qsoCount) QSOs, \(dxccCount) DXCCs"
        } else {
            statusMessage = "Not loaded"
        }
    }
}
