/**
 * CodexBarSource.swift — Liest AI-Provider-Usage-Daten über das CodexBar-CLI.
 *
 * Ab v1.24.0 nicht mehr über die Datei
 * `~/Library/Group Containers/…com.steipete.codexbar/widget-snapshot.json`,
 * sondern über `codexbar usage --provider <p> --json`.
 *
 * Warum der Wechsel:
 *  - Die Datei setzt voraus, dass die CodexBar-*App* läuft — zwei Menüleisten-
 *    Tools für denselben Zweck. Das CLI läuft eigenständig (verifiziert bei
 *    beendeter App).
 *  - Die Datei enthält nur die in CodexBar aktivierten Provider. Antigravity
 *    fehlte dort komplett, das CLI liefert es (schnellster Provider, ~0,8 s,
 *    weil lokaler Language-Server statt Netzwerk).
 *  - Der Security-Scoped-Bookmark auf einen fremden App-Container entfällt
 *    ersatzlos — damit auch der TCC-Prompt „Daten aus anderen Apps".
 *
 * Datenquelle:
 *  `codexbar usage --provider {claude|codex|antigravity} --json`
 *  → `[{ provider, source, usage: { primary, secondary, tertiary,
 *        updatedAt, loginMethod, extraRateWindows[] } }]`
 *  Fehlerfall: `[{ error: { code, message, kind }, provider, source }]`, Exit 1.
 *
 * Design:
 *  - Poll alle 3 min statt 30 s. Die Abfragen kosten echte Zeit (Claude ~1–2 s,
 *    Codex ~3,5 s) und laufen gegen Endpunkte, die drosseln (429). Für Fenster
 *    von 5 h bzw. 7 Tagen ist Sekundenaktualität ohnehin sinnlos.
 *  - Der Prozess läuft auf einer Hintergrund-Queue mit Timeout; State-Updates
 *    kehren auf den Main-Thread zurück.
 *  - Stale-Check über `usage.updatedAt` wie bisher.
 *  - Kein FileWatcher mehr (nichts zu beobachten).
 */

import Foundation
import Darwin

enum CodexBarProvider: String, CaseIterable {
    case claude
    case codex
    case antigravity
    // Ab App v1.28.0: drei weitere CodexBar-Provider. Alle drei liefern ihre
    // Kontingente in primary/secondary/tertiary (kein extraRateWindows-Modell
    // wie Antigravity), unterscheiden sich aber in Fensterlaenge und Titeln:
    //  - gemini:  Pro / Flash / Flash Lite, je 24-h-Fenster (windowMinutes 1440)
    //  - copilot: Premium Requests / Chat, Monatsfenster, windowMinutes fehlt
    //             im CLI-JSON; Chat ist bei Pro-Plaenen unbegrenzt und dann nil,
    //             primary kann bei reinen Chat-Plaenen nil sein
    //  - cursor:  Plan gesamt / Auto / API ueber den Abrechnungsmonat; alte
    //             Request-Plaene liefern nur primary
    case gemini
    case copilot
    case cursor

    static let defaultProvider: CodexBarProvider = .claude

    static func normalized(_ raw: String) -> CodexBarProvider {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return CodexBarProvider(rawValue: cleaned) ?? defaultProvider
    }

    static func fromSegment(index: Int) -> CodexBarProvider {
        guard index >= 0 && index < allCases.count else { return defaultProvider }
        return allCases[index]
    }

    var segmentIndex: Int {
        CodexBarProvider.allCases.firstIndex(of: self) ?? 0
    }

    var displayLabel: String {
        switch self {
        case .claude:
            return "Claude"
        case .codex:
            return "ChatGPT"
        case .antigravity:
            return "Antigravity"
        case .gemini:
            return "Gemini"
        case .copilot:
            return "Copilot"
        case .cursor:
            return "Cursor"
        }
    }

    var loginLabel: String {
        switch self {
        case .claude:
            return "Claude Max"
        case .codex:
            return "ChatGPT"
        case .antigravity:
            return "Antigravity"
        case .gemini:
            return "Gemini CLI"
        case .copilot:
            return "GitHub Copilot"
        case .cursor:
            return "Cursor"
        }
    }

    /// `true`, wenn der Provider drei feste Modell-Zeilen (IDs primary/secondary/
    /// tertiary) statt der generischen Session/Weekly/Tertiary-Fenster nutzt.
    /// Steuert den Row-Aufbau im Envelope. Neuer Provider dieser Art: hier ergänzen.
    var usesModelRows: Bool {
        switch self {
        case .antigravity: return true
        case .claude, .codex, .gemini, .copilot, .cursor: return false
        }
    }

    /// Default-Titel je Zeilenindex; ein neuer Provider definiert seine Titel
    /// ausschliesslich hier statt in verstreuten switch-Bloecken.
    var defaultRowTitles: [String] {
        switch self {
        case .antigravity: return ["Claude", "Gemini Pro", "Gemini Flash"]
        case .claude, .codex: return ["Session", "Weekly", "Tertiary"]
        case .gemini: return ["Pro", "Flash", "Flash Lite"]
        case .copilot: return ["Premium", "Chat", "Extra"]
        case .cursor: return ["Plan", "Auto", "API"]
        }
    }

    /// Titel fuer Zeilen jenseits von `defaultRowTitles`.
    var fallbackRowTitle: String {
        switch self {
        case .antigravity, .gemini: return "Model"
        case .copilot: return "Quota"
        case .claude, .codex, .cursor: return "Window"
        }
    }

    /// Default-Titel fuer einen konkreten Zeilenindex (mit Fallback).
    func defaultRowTitle(at index: Int) -> String {
        index >= 0 && index < defaultRowTitles.count ? defaultRowTitles[index] : fallbackRowTitle
    }

    /// Fensterlaenge in Minuten, wenn das CLI keine liefert. Die Firmware
    /// leitet daraus den Fortschritt bis zum Reset ab; ein falscher Default
    /// (frueher pauschal 5 h / 7 Tage) verzerrt die Anzeige, bei Copilot
    /// fehlt `windowMinutes` im CLI-JSON grundsaetzlich.
    func defaultWindowMinutes(at index: Int) -> Int {
        switch self {
        case .claude, .codex, .antigravity:
            return index == 0 ? 300 : 10080
        case .gemini:
            return 1440
        case .copilot, .cursor:
            return 43200
        }
    }
}


// MARK: - Status-Enum

enum CodexBarStatus: Equatable {
    case ok
    case notYet                          // Initialzustand vor dem ersten Lauf
    case cliMissing                      // codexbar-Binary nicht gefunden
    case providerUnavailable(String)     // CLI erreichbar, Provider liefert nicht
    case cliFailed(String)               // Aufruf fehlgeschlagen / Timeout
    case stale(ageSeconds: Int)
    case parseError(String)

    var shortLabel: String {
        switch self {
        case .ok: return "OK"
        case .notYet: return "…"
        case .cliMissing: return L("codex.short.climissing")
        case .providerUnavailable: return L("codex.short.offline")
        case .cliFailed: return L("codex.short.failed")
        case .stale(let ageSec): return "stale (\(ageSec / 60)m alt)"
        case .parseError: return L("codex.short.parse")
        }
    }

    var isOK: Bool {
        if case .ok = self { return true }
        return false
    }

    /// Kurztext für das Display, wenn keine Daten vorliegen.
    ///
    /// WICHTIG: nur ASCII. Die LVGL-Montserrat-Fonts der Firmware enthalten
    /// keine Umlaute und kein „…“ — solche Zeichen erscheinen als Kästchen.
    /// Deshalb enthält auch localization.cpp durchgehend keine Umlaute.
    /// `sendNoticeToESP32` säubert zusätzlich, das hier ist die erste Instanz.
    var displayNotice: String? {
        switch self {
        case .ok: return nil
        case .notYet: return nil
        case .cliMissing: return LD("dsp.notice.climissing")
        case .providerUnavailable: return LD("dsp.notice.startapp")
        case .cliFailed: return LD("dsp.notice.failed")
        case .stale: return LD("dsp.notice.stale")
        case .parseError: return LD("dsp.notice.parse")
        }
    }

    /// Hinweis waehrend eines laufenden Abrufs. Getrennt von `displayNotice`,
    /// weil hier nichts falsch ist — es dauert nur einen Moment.
    static var loadingNotice: String { LD("dsp.notice.loading") }
}

// MARK: - Datenmodelle

struct CodexBarWindow: Codable {
    let usedPercent: Double
    let resetsAt: String?
    let resetDescription: String?
    let windowMinutes: Int?
}

struct CodexBarUsageRow {
    let id: String?
    let title: String?
    let percentLeft: Double?
}

/// Zusatzfenster aus `extraRateWindows` — bei Antigravity die eigentlichen
/// Modell-Kontingente (Gemini 5h/weekly, Claude/GPT 5h/weekly).
struct CodexBarExtraWindow {
    let id: String
    let title: String
    let window: CodexBarWindow
}

/// Zusatz-Credits (Codex): ob ein Credit-Pool gemeldet ist und, falls lesbar,
/// wie viel uebrig ist. Den Workspace-Stand liefert OpenAI nur Owner und Admins;
/// fuer Mitglieder bleibt `balance` deshalb meist nil.
struct CodexBarCredits {
    let available: Bool
    let balance: Double?
}

/// Einloesbare Limit-Zuruecksetzungen („Reset credits"): Anzahl plus Ablauf
/// des naechsten Credits. Kein Nutzungsfenster, daher kein Balken.
struct CodexBarResetCredits {
    let count: Int
    let nextExpiresAt: String?
}

struct CodexBarEntry {
    let provider: String?
    let updatedAt: String?
    let primary: CodexBarWindow?
    let secondary: CodexBarWindow?
    let tertiary: CodexBarWindow?
    let usageRows: [CodexBarUsageRow]?
    let extraWindows: [CodexBarExtraWindow]?
    var credits: CodexBarCredits? = nil
    var resetCredits: CodexBarResetCredits? = nil
}

// MARK: - CLI-Antwortformat

private struct CLIExtraWindow: Codable {
    let id: String?
    let title: String?
    let window: CodexBarWindow?
}

private struct CLIResetCredit: Codable {
    let status: String?
    let expiresAt: String?

    enum CodingKeys: String, CodingKey {
        case status
        case expiresAt = "expires_at"
    }
}

private struct CLIResetCredits: Codable {
    let availableCount: Int?
    let credits: [CLIResetCredit]?
}

private struct CLIUsage: Codable {
    let primary: CodexBarWindow?
    let secondary: CodexBarWindow?
    let tertiary: CodexBarWindow?
    let updatedAt: String?
    let extraRateWindows: [CLIExtraWindow]?
    let codexResetCredits: CLIResetCredits?
}

private struct CLICreditLimit: Codable {
    let remaining: Double?
}

/// Block `credits` auf oberster Ebene (nur Codex).
private struct CLICredits: Codable {
    let remaining: Double?
    /// Fehlt bei aelteren CLI-Versionen; dann galt jeder Wert als gelesen.
    let balanceReadSucceeded: Bool?
    /// `true`: Pool vorhanden, auch wenn der Stand zurueckgehalten wird.
    let creditsAvailable: Bool?
    let balanceIsWorkspace: Bool?
    let codexCreditLimit: CLICreditLimit?
}

private struct CLIError: Codable {
    let code: Int?
    let message: String?
    let kind: String?
}

private struct CLIResult: Codable {
    let provider: String?
    let source: String?
    let usage: CLIUsage?
    let error: CLIError?
    let credits: CLICredits?
}

// MARK: - Source

final class CodexBarSource {

    /// Poll-Intervall. Bewusst gross: die CLI-Abfragen dauern real 1–4 s und
    /// laufen gegen drosselnde Endpunkte (429). Fenster von 5 h / 7 Tagen
    /// brauchen keine Sekundenaktualitaet.
    static let kPollInterval: TimeInterval = 180

    /// Stale-Schwelle — aelter als das heisst: nichts Neues mehr senden.
    static let kStaleThresholdSeconds: TimeInterval = 15 * 60

    /// Claude can take over 40 seconds to return valid quotas through CodexBar.
    static func cliTimeout(for provider: String) -> TimeInterval {
        provider == CodexBarProvider.claude.rawValue ? 90 : 30
    }

    /// Suchpfade fuer das Binary.
    ///
    /// Wichtig: Das CLI ist KEIN eigenstaendiges Homebrew-Formula, sondern liegt
    /// im App-Bundle (`CodexBar.app/Contents/Helpers/CodexBarCLI`, ~32 MB); das
    /// Cask legt in /opt/homebrew/bin nur einen Symlink dorthin. Deshalb steht
    /// der direkte Bundle-Pfad mit in der Liste — dann funktioniert es auch bei
    /// Nutzern ohne Homebrew, die die App per DMG installiert haben.
    static let cliSearchPaths = [
        "/opt/homebrew/bin/codexbar",
        "/usr/local/bin/codexbar",
        "/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI",
        NSString("~/Applications/CodexBar.app/Contents/Helpers/CodexBarCLI").expandingTildeInPath,
        "/usr/bin/codexbar",
    ]

    private(set) var provider: String
    private(set) var status: CodexBarStatus = .notYet
    private(set) var lastEntry: CodexBarEntry?
    private(set) var lastLoadedAt: Date?
    private(set) var lastSuccessfulAt: Date?
    private(set) var lastSnapshotGeneratedAt: Date?
    /// Quelle, die das CLI benutzt hat („web", „oauth", „app", …) — nur Anzeige.
    private(set) var lastSource: String?

    var onChange: (() -> Void)?

    private var pollTimer: Timer?
    private let runQueue = DispatchQueue(label: "de.aimonitor.codexbar-cli")
    private var activeFetch: Progress?

    /// Waehrend eines laufenden Abrufs kam eine neue Anforderung (Provider-
    /// Wechsel oder Poll). Ohne dieses Merkmal ging sie verloren: `loadOnce()`
    /// stieg am `isRunning`-Guard aus, und das Ergebnis des laufenden Abrufs
    /// wurde anschliessend verworfen, weil der Provider inzwischen ein anderer
    /// war — die Anzeige blieb dann bis zum naechsten Poll auf „Lade Provider".
    private var pendingReload = false

    /// Letzter erfolgreicher Stand je Provider — fuer den sofortigen Wechsel,
    /// bevor der neue Abruf durch ist.
    private var cachedEntries: [String: (entry: CodexBarEntry, fetchedAt: Date)] = [:]

    /// `true`, solange fuer den aktiven Provider noch nie Daten vorlagen und ein
    /// Abruf laeuft — dann zeigt das Display den Lade-Hinweis statt fremder Werte.
    var isLoadingWithoutData: Bool { isFetching && lastEntry == nil }

    /// `true`, solange ein Abruf laeuft. Geht als `fetching` mit ins Envelope:
    /// das Display zeigt dann ein Refresh-Symbol im Kopf. Wichtig bei mehreren
    /// Geraeten — nach einem Wechsel sind die angezeigten Werte womoeglich vom
    /// vorherigen Abruf, und der Nutzer soll sehen, dass gerade nachgeladen wird.
    var isFetching: Bool { activeFetch != nil }

    deinit { stop() }

    init(provider: String = CodexBarProvider.defaultProvider.rawValue) {
        self.provider = Self.normalizeProvider(provider)
    }

    // MARK: - Lifecycle

    func start() {
        loadOnce()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Self.kPollInterval, repeats: true) { [weak self] _ in
            self?.loadOnce()
        }
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        cancelFetch()
    }

    private func cancelFetch() {
        activeFetch?.cancel()
        activeFetch = nil
        pendingReload = false
    }

    func setProvider(_ newProvider: String) {
        let norm = Self.normalizeProvider(newProvider)
        if norm == provider { return }
        cancelFetch()
        provider = norm
        NSLog("[CodexBar] Provider switched to '%@'", norm)

        // Ein CLI-Abruf dauert 1–4 s. Ohne Zwischenspeicher waere das Display in
        // dieser Zeit entweder leer oder — schlimmer — zeigte weiter die Werte
        // des vorherigen Providers. Deshalb: zuletzt bekannten Stand dieses
        // Providers sofort anzeigen, sofern er nicht veraltet ist, und im
        // Hintergrund aktualisieren.
        if let cached = cachedEntries[norm],
           Date().timeIntervalSince(cached.fetchedAt) <= Self.kStaleThresholdSeconds {
            lastEntry = cached.entry
            status = .ok
        } else {
            lastEntry = nil
            status = .notYet
        }
        loadOnce()
        notify()
    }

    /// Ab v1.30.0: Stand eines anderen Abrufs (Zusatzfenster) uebernehmen, damit
    /// ein folgendes `setProvider` sofort Daten hat statt „Lade Provider".
    func seedCache(from other: CodexBarSource) {
        guard let cached = other.cachedEntries[other.provider] else { return }
        if let own = cachedEntries[other.provider], own.fetchedAt >= cached.fetchedAt { return }
        cachedEntries[other.provider] = cached
    }

    private static func normalizeProvider(_ raw: String) -> String {
        CodexBarProvider.normalized(raw).rawValue
    }

    // MARK: - CLI-Pfad

    /// Findet das codexbar-Binary; nil, wenn nicht installiert.
    static func resolveCLIPath() -> String? {
        let fm = FileManager.default
        for path in cliSearchPaths where fm.isExecutableFile(atPath: path) {
            return path
        }
        // GUI-Apps erben den Login-PATH nicht zuverlaessig — deshalb erst die
        // festen Pfade oben, PATH nur als Ergaenzung.
        if let env = ProcessInfo.processInfo.environment["PATH"] {
            for dir in env.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("codexbar")
                if fm.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    static var isCLIAvailable: Bool { resolveCLIPath() != nil }

    // MARK: - Abruf

    @discardableResult
    func loadOnce() -> CodexBarStatus {
        // Ueberlappende Laeufe vermeiden: ein Codex-Abruf kann mehrere Sekunden
        // dauern, der Timer darf nicht danebenschiessen. Die Anforderung wird
        // aber gemerkt und direkt nach dem laufenden Abruf nachgeholt.
        guard !isFetching else {
            pendingReload = true
            return status
        }

        guard let cliPath = Self.resolveCLIPath() else {
            apply(status: .cliMissing, entry: nil, source: nil)
            return status
        }

        let request = Progress(totalUnitCount: 1)
        activeFetch = request
        pendingReload = false
        let requestedProvider = provider
        lastLoadedAt = Date()
        // Sofort melden, dass ein Abruf laeuft — daraus entsteht ein Frame mit
        // `fetching: true`, und das Display zeigt sein Refresh-Symbol.
        notify()

        runQueue.async { [weak self] in
            guard !request.isCancelled else { return }
            let outcome = Self.runCLI(path: cliPath, provider: requestedProvider,
                                      timeout: Self.cliTimeout(for: requestedProvider), request: request)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeFetch === request else { return }
                self.activeFetch = nil
                self.handle(outcome: outcome)
                if self.pendingReload {
                    self.pendingReload = false
                    self.loadOnce()
                }
            }
        }
        return status
    }

    private enum CLIOutcome {
        case success(CLIResult)
        case failure(CodexBarStatus)
    }

    /// Entwicklermodus: Ist `AIMONITOR_CODEXBAR_FIXTURE_DIR` gesetzt, wird statt
    /// des CLI die Datei `<dir>/<provider>.json` gelesen (gleiches Format wie
    /// `codexbar usage --provider <p> --json`). So laesst sich der komplette
    /// Weg bis aufs Display fuer Provider pruefen, fuer die kein Konto vorliegt.
    static let fixtureDirEnv = "AIMONITOR_CODEXBAR_FIXTURE_DIR"

    private static func runCLI(path: String, provider: String, timeout: TimeInterval, request: Progress) -> CLIOutcome {
        // Nur Provider mit vorhandener Datei werden ersetzt — die uebrigen
        // laufen weiter ueber das echte CLI, so laesst sich ein Mix aus echten
        // und simulierten Providern durchspielen.
        if let dir = ProcessInfo.processInfo.environment[fixtureDirEnv], !dir.isEmpty {
            let file = (dir as NSString).appendingPathComponent("\(provider).json")
            if let data = FileManager.default.contents(atPath: file) {
                NSLog("[CodexBar] Fixture statt CLI: %@", file)
                return decodeCLIOutput(data, errData: Data(), exitStatus: 0)
            }
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["usage", "--provider", provider, "--json"]
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr

        do {
            try process.run()
        } catch {
            return .failure(.cliFailed("Start fehlgeschlagen: \(error.localizedDescription)"))
        }

        // Drain both streams as they become readable. A helper spawned by CodexBar can
        // inherit a pipe and keep it open after the CLI exits. Waiting for EOF there
        // would defeat the timeout and block the next provider on this queue.
        let deadline = DispatchTime.now() + timeout
        let pid = process.processIdentifier
        var fds = [stdout, stderr].map {
            pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let running = process.isRunning
            if request.isCancelled || DispatchTime.now() >= deadline {
                // Foundation normally starts the CLI in its own process group. Only
                // signal the group while its leader is this live child.
                if running {
                    let target = getpgid(pid) == pid ? -pid : pid
                    Darwin.kill(target, SIGKILL)
                }
                return .failure(.cliFailed(L("codex.cli.timeout", Int(timeout))))
            }
            let ready = poll(&fds, nfds_t(fds.count), running ? 100 : 0)
            if ready < 0 && errno == EINTR { continue }
            if ready < 0 {
                if running { process.terminate() }
                return .failure(.cliFailed(String(cString: strerror(errno))))
            }
            if !running && ready == 0 { break }
            for index in fds.indices where fds[index].revents != 0 {
                let count = Darwin.read(fds[index].fd, &buffer, buffer.count)
                if count > 0 {
                    output[index].append(contentsOf: buffer.prefix(count))
                } else if count == 0 || errno != EINTR {
                    fds[index].fd = -1
                }
            }
        }
        return decodeCLIOutput(output[0], errData: output[1], exitStatus: process.terminationStatus)
    }

    private static func decodeCLIOutput(_ data: Data, errData: Data, exitStatus: Int32) -> CLIOutcome {
        guard !data.isEmpty else {
            let msg = String(data: errData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .failure(.cliFailed(msg.isEmpty ? "Keine Ausgabe (Exit \(exitStatus))" : String(msg.prefix(160))))
        }

        do {
            let results = try JSONDecoder().decode([CLIResult].self, from: data)
            guard let first = results.first else {
                return .failure(.parseError("Leeres Ergebnis-Array"))
            }
            return .success(first)
        } catch {
            return .failure(.parseError(error.localizedDescription))
        }
    }

    private func handle(outcome: CLIOutcome) {
        switch outcome {
        case .failure(let failureStatus):
            NSLog("[CodexBar] %@ (%@)", failureStatus.shortLabel, provider)
            apply(status: failureStatus, entry: nil, source: nil)

        case .success(let result):
            if let err = result.error {
                let message = err.message ?? L("err.unknown")
                NSLog("[CodexBar] Provider '%@' unavailable: %@", provider, message)
                apply(status: .providerUnavailable(message), entry: nil, source: result.source)
                return
            }

            guard let usage = result.usage else {
                apply(status: .parseError("Antwort ohne usage-Objekt"), entry: nil, source: result.source)
                return
            }

            let extras: [CodexBarExtraWindow] = (usage.extraRateWindows ?? []).compactMap { raw in
                guard let id = raw.id, let window = raw.window else { return nil }
                return CodexBarExtraWindow(id: id, title: raw.title ?? id, window: window)
            }

            var entry = CodexBarEntry(
                provider: result.provider ?? provider,
                updatedAt: usage.updatedAt,
                primary: usage.primary,
                secondary: usage.secondary,
                tertiary: usage.tertiary,
                usageRows: nil,
                extraWindows: extras.isEmpty ? nil : extras
            )
            entry.credits = result.credits.flatMap(Self.credits(from:))
            entry.resetCredits = usage.codexResetCredits.flatMap(resetCredits(from:))

            // Alle Fenster leer? Dann hat der Provider zwar geantwortet, aber
            // nichts Verwertbares — genauso behandeln wie „nicht verfuegbar",
            // damit das Display nicht stumm alte Werte weiterzeigt.
            if usage.primary == nil && usage.secondary == nil && usage.tertiary == nil && extras.isEmpty {
                apply(status: .providerUnavailable(L("codex.noquota")), entry: nil, source: result.source)
                return
            }

            let updated = usage.updatedAt.flatMap { parseISO8601($0) }
            lastSnapshotGeneratedAt = updated
            if let ref = updated {
                let age = Date().timeIntervalSince(ref)
                if age > Self.kStaleThresholdSeconds {
                    NSLog("[CodexBar] Stale (%@): %.0f min", provider, age / 60)
                    apply(status: .stale(ageSeconds: Int(age)), entry: entry, source: result.source)
                    return
                }
            }

            apply(status: .ok, entry: entry, source: result.source)
        }
    }

    private func apply(status newStatus: CodexBarStatus,
                       entry: CodexBarEntry?,
                       source: String?) {
        status = newStatus
        if let entry, newStatus.isOK {
            let fetchedAt = Date()
            cachedEntries[provider] = (entry: entry, fetchedAt: fetchedAt)
            lastSuccessfulAt = fetchedAt
        }
        // Bei einem Fehler den Zwischenspeicher dieses Providers verwerfen —
        // sonst wuerde ein spaeterer Wechsel wieder veraltete Werte zeigen,
        // obwohl der Provider nachweislich nichts mehr liefert.
        if entry == nil, !newStatus.isOK {
            cachedEntries.removeValue(forKey: provider)
        }
        lastEntry = entry
        lastSource = source
        notify()
    }

    // MARK: - Helpers

    private func notify() {
        if Thread.isMainThread {
            onChange?()
        } else {
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
        }
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Wie `CreditsSnapshot.displayRemaining` in CodexBar: ein nicht gelesener
    /// Stand ist unbekannt, keine Null. nil heisst „Quelle sagt nichts dazu".
    private static func credits(from c: CLICredits) -> CodexBarCredits? {
        let read = c.balanceReadSucceeded ?? true
        let balance: Double?
        if read && c.balanceIsWorkspace == true {
            balance = c.remaining
        } else {
            balance = c.codexCreditLimit?.remaining ?? (read ? c.remaining : nil)
        }
        let available = c.creditsAvailable == true || (balance ?? 0) > 0
        if !available && c.creditsAvailable != false { return nil }
        return CodexBarCredits(available: available, balance: available ? balance : nil)
    }

    private func resetCredits(from r: CLIResetCredits) -> CodexBarResetCredits? {
        guard let count = r.availableCount, count > 0 else { return nil }
        let now = Date()
        let next = (r.credits ?? [])
            .filter { $0.status == "available" }
            .compactMap { credit -> (String, Date)? in
                guard let raw = credit.expiresAt, let date = parseISO8601(raw), date > now else { return nil }
                return (raw, date)
            }
            .min { $0.1 < $1.1 }
        return CodexBarResetCredits(count: count, nextExpiresAt: next?.0)
    }

    private func parseISO8601(_ s: String) -> Date? {
        Self.isoFractional.date(from: s) ?? Self.isoPlain.date(from: s)
    }
}
