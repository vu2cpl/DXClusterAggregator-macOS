import SwiftUI

/// Per-cluster status pill. Must be its own view with @ObservedObject —
/// the parent holds clients in a plain @State dictionary, which does NOT
/// subscribe to each client's @Published properties, so an inline badge
/// only refreshed when something unrelated redrew the parent.
///
/// Indicator AND button (styled after the shack Vue dashboard's cluster
/// pills): a tinted capsule whose colour is the state, whose text is the
/// activity, and whose click drops + redials the session immediately.
///
/// Colour semantics (the whole point — TCP alone proves nothing):
///   green  = proven live (login acked or spots parsed)
///   yellow = TCP connected but nothing proven yet (dead-login trap state)
///   orange = down / reconnecting
private struct ClusterStatusCell: View {
    @ObservedObject var client: DXClusterClient

    private var pillColor: Color {
        client.isAuthenticated ? .green : (client.isConnected ? .yellow : .orange)
    }

    private var compactCount: String {
        let n = client.spotCount
        if n >= 10_000 { return String(format: "%.0fk", Double(n) / 1000) }
        if n >= 1_000  { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    /// Compact one-line pill text. "Reconnect in 30s (try 2)" → "retry 30s";
    /// live sessions show activity (count · age) instead of a state word —
    /// the colour already says "live".
    private var pillLabel: Text {
        if client.isAuthenticated, let last = client.lastSpotAt {
            // `style: .relative` self-updates — no timer needed.
            return Text("\(compactCount) · ") + Text(last, style: .relative)
        }
        if client.isAuthenticated { return Text("live") }
        if client.isConnected { return Text("no spots") }
        var s = client.statusText
        if s.hasPrefix("Reconnect in ") {
            s = "retry " + s.dropFirst("Reconnect in ".count)
            if let r = s.range(of: " (try") { s = String(s[..<r.lowerBound]) }
        }
        return Text(s.lowercased())
    }

    var body: some View {
        Button(action: { client.recycleNow() }) {
            HStack(spacing: 5) {
                Circle()
                    .fill(pillColor)
                    .frame(width: 7, height: 7)
                pillLabel
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(pillColor)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(pillColor.opacity(0.13)))
            .overlay(Capsule().stroke(pillColor.opacity(0.45), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help("\(client.statusText) · \(client.spotCount) spots this session. Click to drop and redial now.")
    }
}

struct ContentView: View {
    @EnvironmentObject var settings: AppSettings
    @StateObject private var tcpServer = ClusterTCPServer()
    @StateObject private var clubLogClient = ClubLogClient()
    @StateObject private var lotwDB = LoTWDatabase()

    @State private var udpListeners: [UUID: WSJTXUDPListener] = [:]
    @State private var dxClusterClients: [UUID: DXClusterClient] = [:]
    @StateObject private var udpBroadcaster = UDPBroadcaster()
    @State private var spots: [SpotMessage] = []
    @State private var isMonitoring = false

    // Collapsible state for the configuration sections (settings panel)
    @AppStorage("showSettings") private var showSettings: Bool = true

    // Notification cooldown tracker: callsign -> last-notified Date
    @State private var notificationCooldown: [String: Date] = [:]

    // Dedupe: "CALL-BAND-MODE" -> last broadcast Date (prevents same spot going out
    // multiple times when received from several upstream sources within seconds).
    @State private var rebroadcastCache: [String: Date] = [:]
    private let rebroadcastDedupeWindow: TimeInterval = 60  // seconds

    // Spots-table sort order (newest first by default)
    @State private var spotsSortOrder: [KeyPathComparator<SpotMessage>] = [
        KeyPathComparator(\SpotMessage.time, order: .reverse)
    ]

    // Inline result text for the per-destination Test buttons,
    // keyed by BroadcastDestination.id so each row has its own message.
    @State private var bcastTestResults: [UUID: String] = [:]

    /// Whether the ClubLog "Advanced" disclosure is open. Starts closed for a
    /// released build, where the shipped API key makes the field pointless for
    /// almost everyone — and open for a build from source, where there is no
    /// shipped key and the field is the only way to get a country file.
    @State private var showClubLogAdvanced = BuiltInCredentials.clubLogAPIKey.isEmpty

    var body: some View {
        VStack(spacing: 12) {
            headerSection
            Divider()
            if showSettings {
                ScrollView {
                    VStack(spacing: 12) {
                        configSection
                        Divider()
                        sourcesSection
                        Divider()
                        dxClusterSection
                        Divider()
                        clubLogSection
                        Divider()
                        notificationsSection
                    }
                }
                .frame(maxHeight: 380)
                Divider()
            }
            controlSection
            Divider()
            spotsTable
            statusBar
        }
        .padding()
        .frame(minWidth: 800, minHeight: showSettings ? 800 : 500)
        .onAppear {
            clubLogClient.loadCachedData()
            lotwDB.loadCached()
            refreshCountryFileIfStale()
            refreshLoTWIfStale()
            if settings.notifications.systemEnabled {
                SystemNotifier.requestAuthorizationIfNeeded()
            }
            // Auto-start monitoring if the user opted in. Small delay so the
            // view is fully set up and the cached data is populated first.
            if settings.autoStartOnLaunch && !isMonitoring {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if !isMonitoring {
                        startMonitoring()
                    }
                }
            }
        }
        // Periodic prune for auto-clear (fires every 30s when enabled)
        .onReceive(autoClearTimer) { _ in pruneOldSpots() }
        .onReceive(dataFileTimer) { _ in
            refreshCountryFileIfStale()
            refreshLoTWIfStale()
        }
    }

    private let autoClearTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// Checks the age of cty.xml and the LoTW users list every 6 h; each
    /// downloads only once it is a week old. A short tick, so an app left running for weeks still
    /// refreshes and a failed attempt is retried the same day.
    private let dataFileTimer = Timer.publish(every: 6 * 60 * 60, on: .main, in: .common)
        .autoconnect()

    private func refreshCountryFileIfStale() {
        Task {
            if await clubLogClient.refreshCountryFileIfStale(config: settings.clubLog) {
                reclassifyAllSpots()
            }
        }
    }

    /// Drop spots older than the user's configured retention window.
    /// No-op when autoClearMinutes is 0. Pruned spots are appended to the
    /// on-disk log file before being removed from memory.
    private func pruneOldSpots() {
        let minutes = settings.autoClearMinutes
        guard minutes > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(minutes) * 60)

        let toRemove = spots.filter { $0.time < cutoff }
        if !toRemove.isEmpty {
            SpotLogger.append(toRemove, maxMB: settings.spotLogMaxMB)
            spots.removeAll { $0.time < cutoff }
        }

        // Also tidy the rebroadcast cache so it doesn't grow forever
        rebroadcastCache = rebroadcastCache.filter { $0.value >= cutoff }
        notificationCooldown = notificationCooldown.filter { $0.value >= cutoff }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack {
            Text("DX Cluster Aggregator")
                .font(.title2)
                .fontWeight(.bold)

            Spacer()

            Button(action: { showSettings.toggle() }) {
                Label(
                    showSettings ? "Hide Settings" : "Show Settings",
                    systemImage: showSettings ? "chevron.up.circle" : "chevron.down.circle"
                )
            }
            .help("Collapse the settings panel for more space")

            Text("v1.8.13 (macOS)")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Configuration

    private var configSection: some View {
        VStack(spacing: 10) {
            HStack(spacing: 16) {
                HStack {
                    Text("Callsign:")
                        .frame(width: 70, alignment: .trailing)
                    TextField("Your callsign", text: $settings.callsign)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .disableAutocorrection(true)
                }

                HStack {
                    Text("TCP Cluster Port:")
                    TextField("7575", text: settings.tcpClusterPortString)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                }

                HStack {
                    Text("Spot Log Cap:")
                    TextField("100", text: settings.spotLogMaxMBString)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 55)
                    Text("MB").foregroundColor(.secondary)
                }
                .help("Size cap for the on-disk spot log (DXC Spots.txt in Application Support). When the file grows past this, the oldest entries are trimmed away. Set to 0 for unlimited.")
            }

            // Own row: the one above is already at the 800 pt minimum width.
            // Check for Updates… is in the app menu, after About.
            HStack {
                UpdateChecker.AutomaticToggle()
                Spacer()
            }

            broadcastDestinationsSection
        }
    }

    // MARK: - Broadcast Destinations (dynamic list)

    private var broadcastDestinationsSection: some View {
        GroupBox("Broadcast Destinations") {
            VStack(spacing: 6) {
                if !settings.broadcastDestinations.isEmpty {
                    HStack(spacing: 8) {
                        Text("Name").frame(width: 110, alignment: .leading)
                        Text("IP").frame(width: 130, alignment: .leading)
                        Text("Port").frame(width: 55, alignment: .leading)
                        Text("Format").frame(width: 110, alignment: .leading)
                        Text("Sources").frame(width: 100, alignment: .leading)
                        Text("Unf").frame(width: 35).help("Unfiltered: send every spot, ignore display filters & dedupe")
                        Text("On").frame(width: 35)
                        Spacer()
                    }
                    .font(.caption.bold())
                    .padding(.horizontal, 4)
                    Divider()
                }

                ForEach(Array(settings.broadcastDestinations.enumerated()), id: \.element.id) { index, dest in
                    broadcastDestinationRow(index: index, dest: dest)
                }

                HStack {
                    Button(action: { settings.addBroadcastDestination() }) {
                        Label("Add Destination", systemImage: "plus.circle")
                    }
                    .disabled(isMonitoring)
                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        }
    }

    private func broadcastDestinationRow(index: Int, dest: BroadcastDestination) -> some View {
        HStack(spacing: 8) {
            TextField("Name", text: Binding(
                get: { settings.broadcastDestinations[safe: index]?.name ?? "" },
                set: { if index < settings.broadcastDestinations.count { settings.broadcastDestinations[index].name = $0 } }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 110)

            TextField("IP", text: Binding(
                get: { settings.broadcastDestinations[safe: index]?.ip ?? "" },
                set: { if index < settings.broadcastDestinations.count { settings.broadcastDestinations[index].ip = $0 } }
            ))
            .textFieldStyle(.roundedBorder)
            .frame(width: 130)
            .disableAutocorrection(true)

            TextField("Port", text: settings.broadcastPortString(at: index))
                .textFieldStyle(.roundedBorder)
                .frame(width: 55)

            Picker("", selection: Binding(
                get: { settings.broadcastDestinations[safe: index]?.format ?? "cluster" },
                set: { if index < settings.broadcastDestinations.count { settings.broadcastDestinations[index].format = $0 } }
            )) {
                Text("DX Cluster").tag("cluster")
                Text("WSJT-X UDP").tag("wsjtx")
                Text("Passthrough").tag("passthrough")
            }
            .labelsHidden()
            .frame(width: 110)
            .help("DX Cluster: text spot line per accepted spot. WSJT-X UDP: synthesised Status+Decode pair per spot. Passthrough: forwards every raw incoming UDP datagram from the allowed sources verbatim — needed for downstream loggers that rely on the decoder's own Status stream (e.g. RUMlog's click-to-fill callsign lookup).")

            broadcastSourceMenuForDestination(index: index)
                .frame(width: 100)

            Toggle("", isOn: Binding(
                get: { settings.broadcastDestinations[safe: index]?.unfiltered ?? false },
                set: { if index < settings.broadcastDestinations.count { settings.broadcastDestinations[index].unfiltered = $0 } }
            ))
            .frame(width: 35)
            .labelsHidden()
            .help("Unfiltered: bypass display filters (Bands / Sources / New Only / Hide /N / Hide Dupes) and dedupe. Use for upstream aggregators (e.g. RBN) that do their own filtering.")

            Toggle("", isOn: Binding(
                get: { settings.broadcastDestinations[safe: index]?.enabled ?? true },
                set: { if index < settings.broadcastDestinations.count { settings.broadcastDestinations[index].enabled = $0 } }
            ))
            .frame(width: 35)
            .labelsHidden()

            Button("Test") { sendTestToDestination(at: index) }
                .help("Fire a single labelled packet to this destination using its configured format.")

            Button(action: { settings.removeBroadcastDestination(at: index) }) {
                Image(systemName: "minus.circle.fill").foregroundColor(.red)
            }
            .buttonStyle(.plain)

            Spacer()

            if let msg = bcastTestResults[dest.id] {
                Text(msg).font(.caption2).foregroundColor(msg.hasPrefix("OK") ? .green : .red).lineLimit(1)
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - UDP Sources

    private var sourcesSection: some View {
        GroupBox("UDP Sources (WSJT-X / JTDX)") {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text("Name").frame(width: 120, alignment: .leading)
                    Text("Listen IP").frame(width: 120, alignment: .leading)
                    Text("Port").frame(width: 60, alignment: .leading)
                    Text("Enabled").frame(width: 60)
                    Text("Status").frame(width: 70, alignment: .leading)
                    Spacer()
                }
                .font(.caption.bold())
                .padding(.horizontal, 4)

                Divider()

                ForEach(Array(settings.udpSources.enumerated()), id: \.element.id) { index, source in
                    HStack(spacing: 8) {
                        TextField("Name", text: Binding(
                            get: { settings.udpSources[safe: index]?.name ?? "" },
                            set: { if index < settings.udpSources.count { settings.udpSources[index].name = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .disabled(isMonitoring)

                        TextField("0.0.0.0", text: Binding(
                            get: { settings.udpSources[safe: index]?.ip ?? "" },
                            set: { if index < settings.udpSources.count { settings.udpSources[index].ip = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .disableAutocorrection(true)
                        .disabled(isMonitoring)

                        TextField("Port", text: settings.sourcePortString(at: index))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 60)
                            .disabled(isMonitoring)

                        Toggle("", isOn: Binding(
                            get: { settings.udpSources[safe: index]?.enabled ?? true },
                            set: { if index < settings.udpSources.count { settings.udpSources[index].enabled = $0 } }
                        ))
                        .frame(width: 60)
                        .disabled(isMonitoring)

                        HStack(spacing: 4) {
                            if isMonitoring, let listener = udpListeners[source.id] {
                                Circle()
                                    .fill(listener.isListening ? .green : .orange)
                                    .frame(width: 8, height: 8)
                                Text(listener.isListening ? "Active" : "...")
                                    .font(.caption2)
                            } else if !source.enabled {
                                Text("Off")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("-")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(width: 70, alignment: .leading)

                        Spacer()

                        Button(action: { settings.removeSource(at: index) }) {
                            Image(systemName: "minus.circle.fill")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .disabled(settings.udpSources.count <= 1 || isMonitoring)
                    }
                    .padding(.horizontal, 4)
                }

                HStack {
                    Button(action: { settings.addSource() }) {
                        Label("Add UDP Source", systemImage: "plus.circle")
                    }
                    .disabled(isMonitoring)
                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - DX Cluster Sources

    private var dxClusterSection: some View {
        GroupBox("DX Cluster Nodes (Telnet)") {
            VStack(spacing: 6) {
                if !settings.dxClusterSources.isEmpty {
                    HStack(spacing: 8) {
                        Text("Name").frame(width: 90, alignment: .leading)
                        Text("Address").frame(width: 130, alignment: .leading)
                        Text("Port").frame(width: 50, alignment: .leading)
                        Text("Username").frame(width: 90, alignment: .leading)
                        Text("Password").frame(width: 80, alignment: .leading)
                        Text("On").frame(width: 35)
                        Text("Status").frame(width: 80, alignment: .leading)
                        Spacer()
                    }
                    .font(.caption.bold())
                    .padding(.horizontal, 4)

                    Divider()
                }

                ForEach(Array(settings.dxClusterSources.enumerated()), id: \.element.id) { index, source in
                    HStack(spacing: 8) {
                        TextField("Name", text: Binding(
                            get: { settings.dxClusterSources[safe: index]?.name ?? "" },
                            set: { if index < settings.dxClusterSources.count { settings.dxClusterSources[index].name = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .disabled(isMonitoring)

                        TextField("host or IP", text: Binding(
                            get: { settings.dxClusterSources[safe: index]?.address ?? "" },
                            set: { if index < settings.dxClusterSources.count { settings.dxClusterSources[index].address = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                        .disableAutocorrection(true)
                        .disabled(isMonitoring)

                        TextField("Port", text: settings.dxClusterPortString(at: index))
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 50)
                            .disabled(isMonitoring)

                        TextField("Callsign", text: Binding(
                            get: { settings.dxClusterSources[safe: index]?.username ?? "" },
                            set: { if index < settings.dxClusterSources.count { settings.dxClusterSources[index].username = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .disableAutocorrection(true)
                        .disabled(isMonitoring)

                        SecureField("Password", text: Binding(
                            get: { settings.dxClusterSources[safe: index]?.password ?? "" },
                            set: { if index < settings.dxClusterSources.count { settings.dxClusterSources[index].password = $0 } }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .disabled(isMonitoring)

                        Toggle("", isOn: Binding(
                            get: { settings.dxClusterSources[safe: index]?.enabled ?? true },
                            set: { if index < settings.dxClusterSources.count { settings.dxClusterSources[index].enabled = $0 } }
                        ))
                        .frame(width: 35)
                        .disabled(isMonitoring)

                        HStack(spacing: 4) {
                            if isMonitoring, let client = dxClusterClients[source.id] {
                                ClusterStatusCell(client: client)
                            } else if !source.enabled {
                                Text("Off")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("-")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .frame(width: 135, alignment: .leading)

                        Spacer()

                        Button(action: { settings.removeDXCluster(at: index) }) {
                            Image(systemName: "minus.circle.fill")
                                .foregroundColor(.red)
                        }
                        .buttonStyle(.plain)
                        .disabled(isMonitoring)
                    }
                    .padding(.horizontal, 4)
                }

                HStack {
                    Button(action: { settings.addDXCluster() }) {
                        Label("Add DX Cluster", systemImage: "plus.circle")
                    }
                    .disabled(isMonitoring)
                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - ClubLog Section

    private var clubLogSection: some View {
        GroupBox("ClubLog Integration") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("Callsign:").frame(width: 70, alignment: .trailing)
                    TextField("VU2CPL", text: $settings.clubLog.callsign)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                        .disableAutocorrection(true)
                        .disabled(clubLogClient.isRefreshing)

                    Text("Email:").frame(width: 50, alignment: .trailing)
                    TextField("you@example.com", text: $settings.clubLog.email)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                        .disableAutocorrection(true)
                        .disabled(clubLogClient.isRefreshing)

                    Spacer()
                }

                HStack(spacing: 8) {
                    Text("App Pwd:").frame(width: 70, alignment: .trailing)
                    SecureField("ClubLog app password", text: $settings.clubLog.appPassword)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 180)
                        .disabled(clubLogClient.isRefreshing)

                    Spacer()
                }

                HStack {
                    Text("Alerts:").bold()
                    Toggle("New DXCC", isOn: $settings.clubLog.alertNewDXCC)
                    Toggle("New Slot", isOn: $settings.clubLog.alertNewSlot)
                    Toggle("New Band", isOn: $settings.clubLog.alertNewBand)
                    Toggle("New Mode", isOn: $settings.clubLog.alertNewMode)
                    Toggle("Inc. Unconfirmed", isOn: $settings.clubLog.alertUnconfirmed)
                        .help("Treat worked-but-unconfirmed (no LOTW/QSL/eQSL) as still needed")
                    Spacer()
                }
                .font(.caption)

                // Band selector for ClubLog import
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Import Bands:").bold().font(.caption)
                        Button("All") {
                            settings.clubLog.importBands = []
                        }
                        .controlSize(.mini)
                        Button("HF Only") {
                            settings.clubLog.importBands = Set(["160M","80M","60M","40M","30M","20M","17M","15M","12M","10M"])
                        }
                        .controlSize(.mini)
                        Button("None") {
                            // Empty selection means "all" by convention; use a sentinel to show "no qsos"
                            // Instead set to a single non-existent band to actually filter out everything
                            settings.clubLog.importBands = ["__NONE__"]
                        }
                        .controlSize(.mini)
                        Spacer()
                        Text(settings.clubLog.importBands.isEmpty ? "All bands" : "\(settings.clubLog.importBands.count) selected")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    bandSelectorGrid
                }
                .padding(.top, 2)

                HStack {
                    Button(action: refreshClubLog) {
                        if clubLogClient.isRefreshing {
                            ProgressView().controlSize(.small).padding(.trailing, 4)
                            Text("Refreshing...")
                        } else {
                            Label("Refresh from ClubLog", systemImage: "arrow.clockwise.circle")
                        }
                    }
                    .disabled(clubLogClient.isRefreshing)

                    Spacer()

                    Text(clubLogClient.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Divider()

                // LoTW user database (shows a green dot after callsigns of
                // known LoTW uploaders in the spots table).
                HStack {
                    Toggle("Mark LoTW users", isOn: $settings.clubLog.markLoTWUsers)
                        .help("Append a green dot after callsigns in the Callsign column for known LoTW users.")
                    Spacer()
                }
                HStack {
                    Text("LoTW URL:").frame(width: 70, alignment: .trailing)
                    TextField("https://...", text: $settings.clubLog.lotwUsersURL)
                        .textFieldStyle(.roundedBorder)
                        .disableAutocorrection(true)
                        .disabled(lotwDB.isRefreshing)
                }
                HStack {
                    Button(action: refreshLoTW) {
                        if lotwDB.isRefreshing {
                            ProgressView().controlSize(.small).padding(.trailing, 4)
                            Text("Refreshing LoTW...")
                        } else {
                            Label("Refresh LoTW users", systemImage: "person.2.circle")
                        }
                    }
                    .disabled(lotwDB.isRefreshing)

                    Spacer()

                    Text(lotwDB.statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Divider()

                clubLogAdvanced
            }
            .padding(.vertical, 4)
        }
    }

    /// The ClubLog developer API key, tucked away.
    ///
    /// A released build ships with a key (injected by `notarize.sh`), so for
    /// virtually every user this field is a leftover that only invites pasting
    /// the wrong secret into it — hence out of the main rows. It stays
    /// reachable because three cases still need it: a build from source, which
    /// has no shipped key; a shipped key that ClubLog ever revokes or
    /// rate-limits, which would otherwise strand every user until a new
    /// release; and operators who would simply rather spend their own quota.
    private var clubLogAdvanced: some View {
        let hasBuiltInKey = !BuiltInCredentials.clubLogAPIKey.isEmpty
        let usingOwnKey = !settings.clubLog.apiKey.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty

        return DisclosureGroup(isExpanded: $showClubLogAdvanced) {
            HStack(spacing: 8) {
                Text("API Key:").frame(width: 70, alignment: .trailing)
                SecureField(hasBuiltInKey ? "Optional - built-in key used"
                                          : "Required in this build",
                            text: $settings.clubLog.apiKey)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 260)
                    .disabled(clubLogClient.isRefreshing)

                Spacer()
            }
            .padding(.top, 4)

            HStack {
                Text(hasBuiltInKey
                     ? "This build ships with a ClubLog developer API key for the country-file "
                       + "download, so you can leave this blank. Enter your own only if you'd "
                       + "rather use it; clearing the field goes back to the built-in one."
                     : "This build has no built-in ClubLog API key — source builds don't, the "
                       + "key is injected at release time. The country file won't download "
                       + "until you enter one (clublog.org/requestapikey.php).")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
            }
        } label: {
            HStack(spacing: 6) {
                Text("Advanced").font(.caption).bold()
                if usingOwnKey {
                    Text("own API key set")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else if !hasBuiltInKey {
                    Text("API key needed")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }
        }
    }

    private func refreshLoTW() {
        let url = settings.clubLog.lotwUsersURL
        Task {
            await lotwDB.refresh(url: url)
            remarkLoTWUsers()
        }
    }

    /// The automatic weekly fetch. Skipped while "Mark LoTW users" is off:
    /// the marks are the list's only use, so there is nothing to keep fresh.
    private func refreshLoTWIfStale() {
        guard settings.clubLog.markLoTWUsers else { return }
        let url = settings.clubLog.lotwUsersURL
        Task {
            if await lotwDB.refreshIfStale(url: url) {
                remarkLoTWUsers()
            }
        }
    }

    /// Re-mark the spots already in the table after a new list loads.
    private func remarkLoTWUsers() {
        for i in spots.indices {
            if let call = spots[i].dxCallsign {
                spots[i].isLoTWUser = lotwDB.isUser(call)
            }
        }
    }

    // MARK: - Notifications Section

    private var notificationsSection: some View {
        GroupBox("Notifications (Telegram + macOS)") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Telegram", isOn: $settings.notifications.telegramEnabled)
                    Toggle("macOS Notifications", isOn: $settings.notifications.systemEnabled)
                        .onChange(of: settings.notifications.systemEnabled) { _, enabled in
                            if enabled { SystemNotifier.requestAuthorizationIfNeeded() }
                        }

                    Spacer()

                    Text("Cooldown:")
                        .font(.caption)
                    TextField("15", text: settings.cooldownMinutesString)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 50)
                    Stepper("", value: $settings.notifications.cooldownMinutes, in: 5...60)
                        .labelsHidden()
                    Text("min").font(.caption).foregroundColor(.secondary)
                }

                HStack {
                    Text("Bot Token:").frame(width: 80, alignment: .trailing)
                    SecureField("123456:ABC-DEF...", text: $settings.notifications.telegramBotToken)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: .infinity)
                        .disabled(!settings.notifications.telegramEnabled)
                }

                HStack {
                    Text("Chat ID:").frame(width: 80, alignment: .trailing)
                    TextField("123456789", text: $settings.notifications.telegramChatId)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                        .disableAutocorrection(true)
                        .disabled(!settings.notifications.telegramEnabled)

                    Spacer()

                    Button("Send Test") { sendTestNotification() }
                        .disabled(!settings.notifications.telegramEnabled && !settings.notifications.systemEnabled)
                }

                HStack {
                    Text("Notify on:").bold().font(.caption)
                    Toggle("New DXCC", isOn: $settings.notifications.notifyNewDXCC)
                    Toggle("New Slot", isOn: $settings.notifications.notifyNewSlot)
                    Toggle("New Band", isOn: $settings.notifications.notifyNewBand)
                    Toggle("New Mode", isOn: $settings.notifications.notifyNewMode)
                    Spacer()
                }
                .font(.caption)

                Text("Cooldown applies per callsign — within the chosen window, repeat spots of the same call do not trigger another notification.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private func sendTestNotification() {
        let cfg = settings.notifications
        let title = "DXClusterAggregator Test"
        let body = "Notifications wired up. Cooldown \(cfg.cooldownMinutes) min."

        if cfg.systemEnabled {
            SystemNotifier.requestAuthorizationIfNeeded()
            SystemNotifier.post(title: title, body: body)
        }
        if cfg.telegramEnabled {
            TelegramNotifier.send(
                botToken: cfg.telegramBotToken,
                chatId: cfg.telegramChatId,
                text: "<b>\(title)</b>\n\(body)"
            )
        }
    }

    private var bandSelectorGrid: some View {
        let allBands = ["160M","80M","60M","40M","30M","20M","17M","15M","12M","10M","6M","4M","2M","70CM"]
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
            ForEach(allBands, id: \.self) { band in
                let isAll = settings.clubLog.importBands.isEmpty
                let isOnlyNone = settings.clubLog.importBands == ["__NONE__"]
                let isSelected = isAll || (settings.clubLog.importBands.contains(band) && !isOnlyNone)
                Toggle(band, isOn: Binding(
                    get: { isSelected },
                    set: { newValue in
                        var current = isAll ? Set(allBands) : settings.clubLog.importBands
                        if isOnlyNone { current = [] }
                        if newValue { current.insert(band) } else { current.remove(band) }
                        // If all selected, normalize to empty (= all)
                        if current == Set(allBands) { current = [] }
                        // If empty, mark as none-sentinel to actually filter everything out
                        if current.isEmpty && !newValue { current = ["__NONE__"] }
                        settings.clubLog.importBands = current
                    }
                ))
                .toggleStyle(.checkbox)
                .font(.caption2)
            }
        }
    }

    private func refreshClubLog() {
        Task {
            await clubLogClient.refresh(config: settings.clubLog)
            // Persist timing info
            settings.clubLog.lastRefresh = clubLogClient.lastRefresh
            settings.clubLog.qsoCount = clubLogClient.qsoCount
            // Re-classify existing spots so the table picks up DXCC + colors
            await MainActor.run { reclassifyAllSpots() }
        }
    }

    /// Apply classifier to every spot currently in memory. Useful after a ClubLog
    /// refresh so the table doesn't need new spots to pick up DXCC names / colors.
    @MainActor
    private func reclassifyAllSpots() {
        for i in spots.indices {
            classifySpot(&spots[i])
        }
    }

    /// Strong foreground color for the Callsign column to make alert level
    /// visible at a glance now that Table doesn't support row backgrounds.
    private func alertTextColor(_ level: AlertLevel) -> Color {
        switch level {
        case .newDXCC: return .red
        case .newSlot: return .orange
        case .newBand: return .blue
        case .newMode: return Color(red: 0.95, green: 0.65, blue: 0.0)  // amber
        case .worked, .none: return .primary
        }
    }

    private func alertColor(_ level: AlertLevel) -> Color {
        switch level {
        case .newDXCC: return Color.red.opacity(0.40)
        case .newSlot: return Color.orange.opacity(0.40)
        case .newBand: return Color.blue.opacity(0.35)
        case .newMode: return Color(red: 1.0, green: 0.75, blue: 0.0).opacity(0.45) // amber
        case .worked:  return Color.clear
        case .none:    return Color.clear
        }
    }

    private func alertIcon(_ level: AlertLevel) -> String {
        switch level {
        case .newDXCC: return "🔴"
        case .newSlot: return "🟠"
        case .newBand: return "🔵"
        case .newMode: return "🟡"
        case .worked:  return "⚪"
        case .none:    return ""
        }
    }

    // MARK: - Controls

    private var controlSection: some View {
        HStack {
            sourceFilterMenu
            bandFilterMenu

            Toggle("New", isOn: $settings.newOnly)
                .fixedSize()
                .help("Show only spots matching an enabled ClubLog alert (new DXCC/slot/band/mode)")
            Toggle("Hide Dupes", isOn: $settings.hideDuplicates)
                .fixedSize()
                .help("Collapse repeat spots of the same call/band/mode within a 60-second window")
            Toggle("Hide /N", isOn: $settings.hidePortableCallAreas)
                .fixedSize()
                .help("Hide call-area portables like W1AW/4, K1JT/5 — they are same-DXCC moves, not new DX. Prefix overrides like VK7/W3LPL still pass.")

            Toggle("Auto Start", isOn: $settings.autoStartOnLaunch)
                .fixedSize()
                .help("Automatically click Start Monitoring when the app launches.")

            Toggle("Hide on Start", isOn: $settings.minimizeOnStart)
                .fixedSize()
                .help("When monitoring starts, hide the main window. Use the menu bar antenna icon to show it again.")

            Spacer()

            // Auto-clear: prune spots older than N minutes (0 = off)
            HStack(spacing: 4) {
                Text("Auto Clear").fixedSize()
                TextField("60", text: settings.autoClearMinutesString)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 44)
                Stepper("", value: $settings.autoClearMinutes, in: 0...120, step: 5)
                    .labelsHidden()
                Text("min").foregroundColor(.secondary).fixedSize()
            }
            .help("Automatically delete spots older than this many minutes. Set to 0 to disable.")

            Button(action: clearSpots) {
                Label("Clear", systemImage: "trash")
            }

            Button(action: toggleMonitoring) {
                Label(isMonitoring ? "Stop" : "Start",
                      systemImage: isMonitoring ? "stop.circle.fill" : "play.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(isMonitoring ? .red : .green)
        }
    }

    // MARK: - Spots Table

    private var spotsTable: some View {
        // Native macOS Table — header and rows share the same column layout, and
        // each column has a draggable resize handle. The user can drag the
        // dividers between column headers to resize, and click any header to
        // sort by that column.
        let visible = displayedSpots.sorted(using: spotsSortOrder)
        return Table(visible, sortOrder: $spotsSortOrder) {
            TableColumn("") { (spot: SpotMessage) in
                Text(spot.isBeacon ? "🔔" : alertIcon(spot.alertLevel))
            }
            .width(min: 20, ideal: 24, max: 32)

            TableColumn("Time", value: \SpotMessage.time) { spot in
                Text(spot.timeString)
                    .font(.system(.caption, design: .monospaced))
            }
            .width(min: 40, ideal: 55, max: 80)

            TableColumn("Source", value: \SpotMessage.sourceName) { spot in
                Text(spot.sourceName).foregroundColor(.secondary)
            }
            .width(min: 50, ideal: 70, max: 140)

            TableColumn("Callsign", value: \SpotMessage.sortCallsign) { spot in
                HStack(spacing: 2) {
                    Text(spot.dxCallsign ?? "-")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(alertTextColor(spot.alertLevel))
                        .bold(spot.alertLevel != .none && spot.alertLevel != .worked)
                    if settings.clubLog.markLoTWUsers && spot.isLoTWUser {
                        Text("•")
                            .font(.system(.caption, design: .monospaced).bold())
                            .foregroundColor(.green)
                            .help("LoTW user")
                    }
                }
            }
            .width(min: 70, ideal: 95, max: 160)

            TableColumn("DXCC", value: \SpotMessage.sortDXCC) { spot in
                Text(spot.dxccName ?? "")
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .width(min: 80, ideal: 130, max: 280)

            TableColumn("Freq (MHz)", value: \SpotMessage.frequencyMHz) { spot in
                Text(String(format: "%.3f", spot.frequencyMHz))
                    .font(.system(.caption, design: .monospaced))
            }
            .width(min: 60, ideal: 85, max: 110)

            TableColumn("Band", value: \SpotMessage.sortBand) { spot in
                Text(spot.bandName ?? "").foregroundColor(.secondary)
            }
            .width(min: 35, ideal: 50, max: 70)

            TableColumn("SNR", value: \SpotMessage.snr) { spot in
                Text("\(spot.snr)")
                    .font(.system(.caption, design: .monospaced))
            }
            .width(min: 30, ideal: 40, max: 60)

            TableColumn("Mode", value: \SpotMessage.mode) { spot in
                Text(spot.mode)
            }
            .width(min: 40, ideal: 55, max: 80)

            TableColumn("Message", value: \SpotMessage.message) { spot in
                Text(spot.displayMessage)
                    .foregroundColor(spot.isBeacon ? .secondary : .primary)
                    .lineLimit(1)
            }
            .width(min: 120, ideal: 250)
        }
        .tableStyle(.inset(alternatesRowBackgrounds: false))
        .font(.system(.caption))
        .frame(minHeight: 200)
        .background(Color(nsColor: .textBackgroundColor))
        .cornerRadius(6)
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))
    }

    // MARK: - Status Bar

    private var statusBar: some View {
        HStack {
            Circle()
                .fill(isMonitoring ? .green : .gray)
                .frame(width: 8, height: 8)
            Text(isMonitoring ? "Monitoring" : "Stopped")
                .font(.caption)

            Spacer()

            if isMonitoring {
                let activeUDP = udpListeners.values.filter { $0.isListening }.count
                let totalUDP = udpListeners.count
                let activeDX = dxClusterClients.values.filter { $0.isAuthenticated }.count
                let totalDX = dxClusterClients.count

                if totalUDP > 0 {
                    Text("UDP: \(activeUDP)/\(totalUDP)")
                        .font(.caption)
                        .foregroundColor(.green)
                }

                if totalDX > 0 {
                    Text("DXC: \(activeDX)/\(totalDX)")
                        .font(.caption)
                        .foregroundColor(.cyan)
                }
            }

            if tcpServer.isRunning {
                Text("TCP: \(tcpServer.clientCount) client(s)")
                    .font(.caption)
                    .foregroundColor(.blue)
            }

            // UDP broadcast packet counters (totals across all destinations).
            if isMonitoring && (udpBroadcaster.totalSent + udpBroadcaster.totalFail) > 0 {
                Text("UDP→: \(udpBroadcaster.totalSent)" +
                     (udpBroadcaster.totalFail > 0 ? " (fails \(udpBroadcaster.totalFail))" : ""))
                    .font(.caption)
                    .foregroundColor(.purple)
                    .help("Total UDP packets sent across all enabled Broadcast Destinations (and failures, if any). Resets when destinations are reconfigured.")
            }

            Spacer()

            Text("\(displayedSpots.count) / \(spots.count) spots")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - Actions

    private func saveBroadcast() {
        if isMonitoring {
            configureBroadcaster()
        }
    }

    /// Fire a single labelled UDP test packet to the broadcast destination at
    /// the given index. Result is shown inline next to its Test button.
    private func sendTestToDestination(at index: Int) {
        guard index < settings.broadcastDestinations.count else { return }
        let dest = settings.broadcastDestinations[index]
        let format = UDPBroadcastFormat(rawString: dest.format)
        let err = udpBroadcaster.sendTest(host: dest.ip, port: UInt16(dest.port), format: format)
        let label = format == .wsjtx ? "WSJT-X" : "Cluster"
        let result = err.map { "Fail: \($0)" } ?? "OK \(label) → \(dest.ip):\(dest.port)"
        bcastTestResults[dest.id] = result
        let id = dest.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            bcastTestResults.removeValue(forKey: id)
        }
        return
    }

    private func toggleMonitoring() {
        if isMonitoring {
            stopMonitoring()
        } else {
            startMonitoring()
        }
    }

    private func startMonitoring() {
        settings.callsign = settings.callsign.uppercased()

        // Start UDP listeners
        for source in settings.udpSources where source.enabled {
            let listener = WSJTXUDPListener(name: source.name, sourceId: source.id)
            let sourceName = source.name

            listener.onDecode = { decode, sourceId in
                DispatchQueue.main.async {
                    self.handleDecode(decode, sourceId: sourceId)
                }
            }

            // Feed every raw datagram to passthrough broadcast destinations.
            // Fires on the listener's own queue, off the main thread — the
            // broadcaster's sendto path is thread-safe (per-socket fd).
            let broadcaster = udpBroadcaster
            listener.onRawDatagram = { data, _ in
                broadcaster.sendRaw(data, sourceName: sourceName)
            }

            listener.start(port: UInt16(source.port))
            udpListeners[source.id] = listener
        }

        // Start DX Cluster clients
        for source in settings.dxClusterSources where source.enabled && !source.address.isEmpty {
            let client = DXClusterClient(name: source.name, sourceId: source.id)

            client.onSpot = { spot in
                DispatchQueue.main.async {
                    self.handleClusterSpot(spot)
                }
            }

            client.connect(
                address: source.address,
                port: UInt16(source.port),
                username: source.username,
                password: source.password
            )
            dxClusterClients[source.id] = client
        }

        // Start TCP cluster server
        tcpServer.start(port: UInt16(settings.tcpClusterPort))

        // Configure UDP broadcaster
        configureBroadcaster()

        isMonitoring = true

        // Hide window if user wants menu-bar-only mode while monitoring.
        if settings.minimizeOnStart {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                WindowManager.hideMainWindow()
            }
        }
    }

    private func stopMonitoring() {
        for listener in udpListeners.values { listener.stop() }
        udpListeners.removeAll()

        for client in dxClusterClients.values { client.disconnect() }
        dxClusterClients.removeAll()

        tcpServer.stop()
        udpBroadcaster.stop()
        isMonitoring = false
    }

    private func configureBroadcaster() {
        let dests = settings.broadcastDestinations
            .filter { $0.enabled }
            .map { d in
                (id: d.id,
                 ip: d.ip,
                 port: UInt16(d.port),
                 format: UDPBroadcastFormat(rawString: d.format),
                 allowedSources: d.allowedSources,
                 unfiltered: d.unfiltered)
            }
        udpBroadcaster.configure(destinations: dests)
    }

    @MainActor
    private func handleDecode(_ decode: WSJTXDecode, sourceId: UUID) {
        let dialFreq = udpListeners[sourceId]?.dialFrequency ?? 0
        let sourceName = udpListeners[sourceId]?.name ?? "Unknown"

        var spot = SpotMessage(
            time: Self.timeFromMilliseconds(decode.time),
            snr: decode.snr,
            deltaTime: decode.deltaTime,
            deltaFrequency: decode.deltaFrequency,
            mode: decode.mode,
            message: decode.message,
            lowConfidence: decode.lowConfidence,
            offAir: decode.offAir,
            dialFrequency: dialFreq,
            sourceName: sourceName
        )

        classifySpot(&spot)

        // Always store the spot; filters below apply to display + rebroadcast.
        spots.append(spot)

        // Push notifications (Telegram + system) for matching alerts, with per-call cooldown
        maybeNotify(spot)

        // A spot with no callsign stays in the table and goes nowhere else.
        // Rebroadcasting it would put a spot of nobody — "UNKNOWN" — on the
        // TCP feed and on every unfiltered UDP destination, which take every
        // spot. What has no callsign: `CP6CL <...> RR73` (see
        // SpotMessage.dxCallsign), free text such as `TNX 73 GL`, and in
        // handleClusterSpot a relayed spot whose call cell is not a call. The
        // verbatim passthrough already relayed the datagram before it was
        // parsed.
        guard let call = spot.dxCallsign else { return }

        // The local TCP server + filtered UDP destinations only get spots
        // that pass display filters AND aren't recent dupes. Unfiltered UDP
        // destinations (e.g. RBN feeds) get every spot — the broadcaster
        // decides per-destination based on its `unfiltered` flag.
        let passesFilters = shouldShow(spot) && !isRecentlyBroadcast(spot)
        let clusterMessage = ClusterFormatter.format(spot: spot, spotter: spot.sourceName)
        if passesFilters {
            tcpServer.broadcast(clusterMessage)
            markBroadcast(spot)
        }
        udpBroadcaster.broadcast(
            clusterLine: clusterMessage,
            sourceName: spot.sourceName,
            callsign: call,
            frequencyHz: spot.dialFrequency + UInt64(spot.deltaFrequency),
            snr: spot.snr,
            mode: spot.mode,
            message: spot.message,
            passesFilters: passesFilters
        )
    }

    /// If the spot's alert level is one the user wants notified, push to Telegram and/or
    /// macOS Notification Center, respecting per-callsign cooldown.
    @MainActor
    private func maybeNotify(_ spot: SpotMessage) {
        let cfg = settings.notifications

        // Quick exit if nothing is enabled
        guard cfg.telegramEnabled || cfg.systemEnabled else { return }

        // Respect the live display filters: Sources, Bands, New Only. If the
        // user has hidden this source/band from the table, don't push a
        // notification for it either.
        guard shouldShow(spot) else { return }

        // Match on user-selected notification levels (separate from highlight toggles)
        let notify: Bool
        switch spot.alertLevel {
        case .newDXCC: notify = cfg.notifyNewDXCC
        case .newSlot: notify = cfg.notifyNewSlot
        case .newBand: notify = cfg.notifyNewBand
        case .newMode: notify = cfg.notifyNewMode
        case .worked, .none: notify = false
        }
        guard notify else { return }

        guard let call = spot.dxCallsign, !call.isEmpty else { return }

        // Cooldown
        let key = call.uppercased()
        let now = Date()
        let cooldown = TimeInterval(max(5, min(60, cfg.cooldownMinutes)) * 60)
        if let last = notificationCooldown[key], now.timeIntervalSince(last) < cooldown {
            return
        }
        // Opportunistic cleanup so this dict can't grow without bound when
        // auto-clear is disabled (autoClearMinutes == 0 skips pruneOldSpots).
        // Mirrors the independent cap on rebroadcastCache. Entries older than
        // the longest possible cooldown window (60 min) can't suppress
        // anything, so dropping them is safe.
        if notificationCooldown.count > 2000 {
            let cutoff = now.addingTimeInterval(-60 * 60)
            notificationCooldown = notificationCooldown.filter { $0.value >= cutoff }
        }
        notificationCooldown[key] = now

        // Build message
        let levelLabel: String
        switch spot.alertLevel {
        case .newDXCC: levelLabel = "🔴 NEW DXCC"
        case .newSlot: levelLabel = "🟠 New Slot"
        case .newBand: levelLabel = "🔵 New Band"
        case .newMode: levelLabel = "🟡 New Mode"
        default: levelLabel = "Alert"
        }

        let dxcc = spot.dxccName ?? ""
        let band = spot.bandName ?? ""
        let freq = String(format: "%.3f MHz", spot.frequencyMHz)

        let title = "\(levelLabel): \(call)"
        let body = "\(dxcc.isEmpty ? "" : dxcc + "  ")\(freq)  \(band)  \(spot.mode)  \(spot.snr) dB"

        if cfg.systemEnabled {
            SystemNotifier.post(title: title, body: body, identifier: "spot-\(key)-\(Int(now.timeIntervalSince1970))")
        }

        if cfg.telegramEnabled {
            // Use HTML formatting for Telegram
            let tgText = "<b>\(escapeHTML(title))</b>\n\(escapeHTML(body))\nSource: \(escapeHTML(spot.sourceName))"
            TelegramNotifier.send(
                botToken: cfg.telegramBotToken,
                chatId: cfg.telegramChatId,
                text: tgText
            )
        }
    }

    private func escapeHTML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// All known source names from current settings (UDP + DX cluster).
    private var allSourceNames: [String] {
        let udp = settings.udpSources.map { $0.name }
        let dxc = settings.dxClusterSources.map { $0.name }
        return Array(Set(udp + dxc)).sorted()
    }

    private var sourceFilterMenu: some View {
        let selected = settings.selectedSources
        let label: String
        if selected.isEmpty {
            label = "Sources: All"
        } else if selected.count == 1 {
            label = "Source: \(selected.first!)"
        } else {
            label = "Sources: \(selected.count)"
        }

        return Menu {
            Button(action: { settings.selectedSources = [] }) {
                Label("All Sources", systemImage: selected.isEmpty ? "checkmark" : "")
            }
            Divider()
            ForEach(allSourceNames, id: \.self) { name in
                Button(action: {
                    if settings.selectedSources.contains(name) {
                        settings.selectedSources.remove(name)
                    } else {
                        settings.selectedSources.insert(name)
                    }
                }) {
                    Label(name, systemImage: selected.contains(name) ? "checkmark" : "")
                }
            }
            if !allSourceNames.isEmpty {
                Divider()
                Button("Clear filter") { settings.selectedSources = [] }
                    .disabled(selected.isEmpty)
            }
        } label: {
            Label(label, systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter the spots table by source. Multi-select supported.")
    }

    /// Per-destination source allowlist menu (works on the new dynamic
    /// broadcastDestinations list, indexed by row).
    private func broadcastSourceMenuForDestination(index: Int) -> some View {
        let selected: Set<String> = settings.broadcastDestinations[safe: index]?.allowedSources ?? []
        let label: String = {
            if selected.isEmpty { return "All" }
            if selected.count == 1 { return selected.first! }
            return "\(selected.count) sel."
        }()

        return Menu {
            Button(action: {
                if index < settings.broadcastDestinations.count {
                    settings.broadcastDestinations[index].allowedSources = []
                }
            }) {
                Label("All Sources", systemImage: selected.isEmpty ? "checkmark" : "")
            }
            Divider()
            ForEach(allSourceNames, id: \.self) { name in
                Button(action: {
                    guard index < settings.broadcastDestinations.count else { return }
                    var s = settings.broadcastDestinations[index].allowedSources
                    if s.contains(name) { s.remove(name) } else { s.insert(name) }
                    settings.broadcastDestinations[index].allowedSources = s
                }) {
                    Label(name, systemImage: selected.contains(name) ? "checkmark" : "")
                }
            }
            if !allSourceNames.isEmpty {
                Divider()
                Button("Clear filter") {
                    if index < settings.broadcastDestinations.count {
                        settings.broadcastDestinations[index].allowedSources = []
                    }
                }
                .disabled(selected.isEmpty)
            }
        } label: {
            Label(label, systemImage: "line.3.horizontal.decrease.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Restrict which spot sources are forwarded to this destination. Useful e.g. to send only your own WSJT-X / SkimSrv spots to RBN and NEVER relay other clusters' spots.")
    }

    /// All common ham-radio bands for the dropdown.
    private static let allBandsForFilter: [String] = [
        "160M","80M","60M","40M","30M","20M","17M","15M","12M","10M",
        "6M","4M","2M","1.25M","70CM"
    ]

    private var bandFilterMenu: some View {
        let selected = settings.displayBands
        let label: String
        if selected.isEmpty {
            label = "Bands: All"
        } else if selected.count == 1 {
            label = "Band: \(selected.first!)"
        } else {
            label = "Bands: \(selected.count)"
        }

        return Menu {
            Button(action: { settings.displayBands = [] }) {
                Label("All Bands", systemImage: selected.isEmpty ? "checkmark" : "")
            }
            Button(action: {
                settings.displayBands = Set(["160M","80M","60M","40M","30M","20M","17M","15M","12M","10M"])
            }) {
                Text("HF Only")
            }
            Divider()
            ForEach(Self.allBandsForFilter, id: \.self) { band in
                Button(action: {
                    if settings.displayBands.contains(band) {
                        settings.displayBands.remove(band)
                    } else {
                        settings.displayBands.insert(band)
                    }
                }) {
                    Label(band, systemImage: selected.contains(band) ? "checkmark" : "")
                }
            }
            Divider()
            Button("Clear filter") { settings.displayBands = [] }
                .disabled(selected.isEmpty)
        } label: {
            Label(label, systemImage: "waveform")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Filter the spots table by band. Multi-select supported.")
    }

    private func isNewAlert(_ level: AlertLevel) -> Bool {
        switch level {
        case .newDXCC, .newSlot, .newBand, .newMode: return true
        case .worked, .none: return false
        }
    }

    private func shouldShow(_ spot: SpotMessage) -> Bool {
        if settings.cqOnly && !spot.isCQ { return false }
        if settings.newOnly && !isNewAlert(spot.alertLevel) { return false }
        if !settings.displayBands.isEmpty,
           let band = spot.bandName,
           !settings.displayBands.contains(band) { return false }
        if !settings.selectedSources.isEmpty,
           !settings.selectedSources.contains(spot.sourceName) { return false }
        if settings.hidePortableCallAreas,
           let call = spot.dxCallsign,
           Self.isCallAreaPortable(call) { return false }
        return true
    }

    /// True for X/N or X/NN where N is digits only (e.g. W1AW/4, K1JT/5,
    /// OE/3). These are within-entity call-area moves, not new DX. Does NOT
    /// match prefix overrides like VK7/W3LPL or JA1/G3XYZ — those have a
    /// non-numeric "suffix" and represent real DX from a different entity.
    static func isCallAreaPortable(_ call: String) -> Bool {
        let upper = call.uppercased()
        guard let slash = upper.firstIndex(of: "/") else { return false }
        let suffix = upper[upper.index(after: slash)...]
        guard !suffix.isEmpty, suffix.count <= 2 else { return false }
        return suffix.allSatisfy { $0.isNumber }
    }

    private var displayedSpots: [SpotMessage] {
        let filtered = spots.filter { shouldShow($0) }
        guard settings.hideDuplicates else { return filtered }

        // Collapse duplicates: same CALL-BAND-MODE within 60s of each other.
        // Keep only the FIRST occurrence in each 60-second window.
        let window: TimeInterval = 60
        var lastSeen: [String: Date] = [:]
        var result: [SpotMessage] = []
        for spot in filtered {
            let key = duplicateKey(for: spot) ?? UUID().uuidString  // unique if no key -> always show
            if let prev = lastSeen[key],
               spot.time.timeIntervalSince(prev) < window {
                continue  // duplicate within window
            }
            lastSeen[key] = spot.time
            result.append(spot)
        }
        return result
    }

    private func duplicateKey(for spot: SpotMessage) -> String? {
        guard let call = spot.dxCallsign?.uppercased() else { return nil }
        let band = spot.bandName ?? ""
        let mode = spot.mode.uppercased()
        return "\(call)-\(band)-\(mode)"
    }

    @MainActor
    private func handleClusterSpot(_ clusterSpot: DXClusterClient.ClusterSpot) {
        // Convert cluster spot to SpotMessage for unified display
        let freqHz = UInt64(clusterSpot.frequencyKHz * 1000.0)

        // Extract SNR from comment if present (e.g., "FT8 -15 dB")
        var snr: Int32 = 0
        if let dbRange = clusterSpot.comment.range(of: #"-?\d+ dB"#, options: .regularExpression) {
            let dbStr = clusterSpot.comment[dbRange].replacingOccurrences(of: " dB", with: "")
            snr = Int32(dbStr) ?? 0
        }

        // Extract mode from comment
        var mode = ""
        let knownModes = ["FT8", "FT4", "CW", "SSB", "RTTY", "PSK31", "JT65", "JT9", "MSK144", "WSPR"]
        for m in knownModes {
            if clusterSpot.comment.uppercased().contains(m) {
                mode = m
                break
            }
        }

        var spot = SpotMessage(
            time: Date(),
            snr: snr,
            deltaTime: 0,
            deltaFrequency: 0,
            mode: mode,
            message: "CQ \(clusterSpot.dxCall)",
            lowConfidence: false,
            offAir: false,
            dialFrequency: freqHz,
            sourceName: clusterSpot.sourceName
        )
        spot.comment = clusterSpot.comment

        classifySpot(&spot)
        spots.append(spot)
        maybeNotify(spot)

        // A call cell that is not a call (VU2OY's RBN Aggregator spotted `EU`,
        // which became `CQ EU`) leaves the spot with no callsign: it stays in
        // the table and goes nowhere else (see handleDecode).
        guard let call = spot.dxCallsign else { return }

        // See note in handleDecode: filtered destinations + TCP server only
        // get spots passing display filters; unfiltered destinations get all.
        let passesFilters = shouldShow(spot) && !isRecentlyBroadcast(spot)
        let clusterMessage = ClusterFormatter.format(spot: spot, spotter: spot.sourceName)
        if passesFilters {
            tcpServer.broadcast(clusterMessage)
            markBroadcast(spot)
        }
        udpBroadcaster.broadcast(
            clusterLine: clusterMessage,
            sourceName: spot.sourceName,
            callsign: call,
            frequencyHz: spot.dialFrequency,
            snr: spot.snr,
            mode: spot.mode,
            message: spot.message,
            passesFilters: passesFilters
        )
    }

    /// Dedupe key: callsign + band + mode (and rough time bucket is implicit in window).
    private func broadcastKey(for spot: SpotMessage) -> String? {
        duplicateKey(for: spot)
    }

    private func isRecentlyBroadcast(_ spot: SpotMessage) -> Bool {
        guard let key = broadcastKey(for: spot) else { return false }
        let now = Date()
        // Opportunistic cleanup of old entries
        if rebroadcastCache.count > 2000 {
            let cutoff = now.addingTimeInterval(-rebroadcastDedupeWindow)
            rebroadcastCache = rebroadcastCache.filter { $0.value >= cutoff }
        }
        if let last = rebroadcastCache[key],
           now.timeIntervalSince(last) < rebroadcastDedupeWindow {
            return true
        }
        return false
    }

    private func markBroadcast(_ spot: SpotMessage) {
        guard let key = broadcastKey(for: spot) else { return }
        rebroadcastCache[key] = Date()
    }

    @MainActor
    private func classifySpot(_ spot: inout SpotMessage) {
        let classifier = AlertClassifier(
            matrix: clubLogClient.matrix,
            resolver: clubLogClient.resolver,
            config: settings.clubLog
        )
        let result = classifier.classify(
            callsign: spot.dxCallsign,
            frequencyMHz: spot.frequencyMHz,
            mode: spot.mode
        )
        spot.alertLevel = result.level
        spot.dxccName = result.dxccName
        spot.bandName = result.band
        spot.isBeacon = result.isBeacon
        if let call = spot.dxCallsign {
            spot.isLoTWUser = lotwDB.isUser(call)
        }
    }

    private func clearSpots() {
        // Persist the current list before wiping so spot history is preserved.
        SpotLogger.append(spots, maxMB: settings.spotLogMaxMB)
        spots.removeAll()
    }

    private static func timeFromMilliseconds(_ ms: UInt32) -> Date {
        let calendar = Calendar.current
        let now = Date()
        var components = calendar.dateComponents(in: TimeZone(identifier: "UTC")!, from: now)
        components.hour = Int(ms / 3_600_000)
        components.minute = Int((ms % 3_600_000) / 60_000)
        components.second = Int((ms % 60_000) / 1_000)
        return calendar.date(from: components) ?? now
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
