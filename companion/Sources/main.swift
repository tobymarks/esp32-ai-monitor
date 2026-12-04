/**
 * AI Monitor v1.25.0 — macOS-Hintergrund-App für ESP32 AI Usage Monitor Display
 *
 * Datenquelle: lokales CodexBar-CLI, KEIN eigener direkter Provider-Poll.
 * Multi-Provider: Claude, ChatGPT oder Antigravity — per Umschalter im Settings-Fenster.
 * UI-Modus: LSUIElement=YES, unsichtbar. Menüleisten-Schnellmenü optional
 * per Settings-Toggle. Settings-Fenster beim Launch und beim Reopen-Event
 * (Spotlight / Finder-Doppelklick).
 * ESP32-Protokoll: Envelope um `provider`-Feld erweitert
 * (String, „claude" | „codex" | „antigravity").
 *
 * v1.15.2: CodexBar-Container-Erkennung erweitert (inkl. Team-ID-präfixierter
 * Group-Container in CodexBar 0.22), damit widget-snapshot.json wieder
 * zuverlässig gelesen wird.
 *
 * Build: ./build.sh
 * Run:   open "build/AI Monitor.app"
 */

import Cocoa
import Security
import ServiceManagement
import Foundation
import UniformTypeIdentifiers

#if canImport(Darwin)
import Darwin
#endif

// ============================================================
// MARK: - Configuration
// ============================================================

let kAppVersion = "1.34.0"
let kSerialBaudRate: speed_t = 115200
let kSerialScanInterval: TimeInterval = 3
/// Legacy-Suite aus v1.x (<= 1.11.1). Wird ab v1.12.0 einmalig migriert und dann
/// nicht mehr beschrieben. Der Suite-Name == Bundle-Identifier hatte eine
/// Foundation-Warning verursacht („Using your own bundle identifier as
/// NSUserDefaults suite name"). Ab v1.12.0 läuft alles über `.standard`.
let kLegacyUserDefaultsSuite = "de.aimonitor.app"
let kGitHubRepo = "tobymarks/esp32-ai-monitor"
let kGitHubReleasesAPI = "https://api.github.com/repos/tobymarks/esp32-ai-monitor/releases"
/// Default-Asset (ILI9341-Variante). Wird als Fallback genutzt, wenn der
/// Release keine variantenspezifischen Assets enthaelt (Releases < v2.10.0).
let kFirmwareAssetName = "ai-monitor.bin"

/// Mapping Display-Controller-ID → Release-Asset-Name.
/// Ab App v1.15.0 / FW v2.10.1: Der User waehlt im Flash-Dialog die Board-
/// Variante (ILI9341 vs. ST7789). Das Dictionary ist bewusst ein simples
/// String→String-Mapping, damit kuenftige Boards (S3-Varianten, 3.5"-
/// Displays) ohne Code-Aenderung ergaenzbar sind — einfach neuen Key
/// hinzufuegen.
let kFirmwareAssetByDisplay: [String: String] = [
    "ili9341": "ai-monitor.bin",
    "st7789":  "ai-monitor-st7789.bin",
    "st7701":  "ai-monitor-st7701.bin",
]

/// Display-Variante: stabile String-IDs. Passen zu den FW-Werten im
/// get_info-`display`-Feld (ab FW v2.10.1).
let kDisplayVariantILI9341 = "ili9341"
let kDisplayVariantST7789  = "st7789"
/// Ab FW 2.19.0: Guition ESP32-S3-4848S040 (480x480, ST7701S).
let kDisplayVariantST7701  = "st7701"
let kDisplayVariantDefault = kDisplayVariantILI9341
/// Ab dieser Firmware liest das Geraet beim Start seinen Display-Controller
/// aus und meldet ihn in get_info als `panel`.
let kFirmwarePanelDetectionMinVersion = "2.23.0-beta.1"
/// Panels, fuer die es eine eigene Firmware-Variante gibt.
let kFlashablePanels: Set<String> = [kDisplayVariantILI9341, kDisplayVariantST7789]
/// `panel`, wenn das Display keine Rueckleitung hat und MISO offen haengt.
/// So beim ST7789-CYD gemessen — ein Indiz, kein Beweis.
let kPanelNoReply = "noreply"
/// Kennung des Banners fuer eine unpassende Firmware-Variante.
let kPanelMismatchBannerID = "panel-mismatch"
let kPanelFixedBannerID = "panel-fixed"
/// Varianten, die jedes Firmware-Release mitbringt. Das S3-Image gibt es erst
/// ab 2.19.0 — fehlt es, bleibt der Flash für die CYDs trotzdem möglich.
let kRequiredFirmwareVariants = [kDisplayVariantILI9341, kDisplayVariantST7789]

/// Chip und Speicherlayout eines Firmware-Images ab 0x0.
struct FirmwareChip: Equatable {
    /// Wert für `esptool --chip`.
    let esptoolName: String
    let displayName: String
    /// `chip_id` im Image-Header (Byte 12–13): 0 = ESP32, 9 = ESP32-S3.
    let imageChipId: UInt16
    let bootloaderOffset: UInt64
    let maxImageBytes: Int
}
let kFirmwareChipESP32   = FirmwareChip(esptoolName: "esp32", displayName: "ESP32", imageChipId: 0, bootloaderOffset: 0x1000, maxImageBytes: 0x400000)
let kFirmwareChipESP32S3 = FirmwareChip(esptoolName: "esp32s3", displayName: "ESP32-S3", imageChipId: 9, bootloaderOffset: 0x0, maxImageBytes: 0x1000000)

func firmwareChip(for variant: String) -> FirmwareChip {
    variant == kDisplayVariantST7701 ? kFirmwareChipESP32S3 : kFirmwareChipESP32
}

enum FirmwareImageKind: Equatable {
    case usb(FirmwareChip)
    case ota(FirmwareChip)
    case invalid
    case unreadable
}

/// Prüft das Layout aus scripts/build_firmware.sh anhand der Datei, unabhängig
/// von Dateiname und Boardauswahl. Der App-Header liegt im USB-Image an 0x10000.
func inspectFirmwareImage(at url: URL) -> FirmwareImageKind {
    do {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        guard length >= 36, length <= UInt64(kFirmwareChipESP32S3.maxImageBytes) else { return .invalid }
        try file.seek(toOffset: 0)
        let count = Int(min(length, 0x10000 + 36))
        guard let header = try file.read(upToCount: count), header.count == count else { return .invalid }

        func chipID(at offset: Int) -> UInt16? {
            guard header[offset] == 0xE9 else { return nil }
            return UInt16(header[offset + 12]) | UInt16(header[offset + 13]) << 8
        }

        let chips = [kFirmwareChipESP32, kFirmwareChipESP32S3]
        // esp_app_desc_t beginnt nach Image- und erstem Segmentheader mit 0xABCD5432.
        if header[0x20..<0x24].elementsEqual([0x32, 0x54, 0xCD, 0xAB]),
           let chip = chips.first(where: { $0.imageChipId == chipID(at: 0) }),
           length <= UInt64(chip.maxImageBytes) {
            return .ota(chip)
        }
        guard length >= 0x11000, header[0x8000..<0x8002].elementsEqual([0xAA, 0x50]),
              let chip = chips.first(where: { $0.imageChipId == chipID(at: 0x10000) }),
              length <= UInt64(chip.maxImageBytes),
              chipID(at: Int(chip.bootloaderOffset)) == chip.imageChipId else { return .invalid }
        return .usb(chip)
    } catch {
        return .unreadable
    }
}

func localFirmwareImageError(_ image: FirmwareImageKind, at url: URL, variant: String?) -> String? {
    switch image {
    case .usb(let chip):
        guard let variant, firmwareChip(for: variant) != chip else { return nil }
        return L("flash.local.chipMismatch", chip.displayName, firmwareChip(for: variant).displayName)
    case .ota(let chip):
        if let variant, let asset = kFirmwareAssetByDisplay[variant] { return L("flash.local.ota", asset) }
        let fileName = url.lastPathComponent.lowercased()
        let matchingAsset = kFirmwareAssetByDisplay.first { panel, asset in
            firmwareChip(for: panel) == chip && asset.replacingOccurrences(of: "ai-monitor", with: "firmware-ota") == fileName
        }?.value
        if let matchingAsset { return L("flash.local.ota", matchingAsset) }
        if chip == kFirmwareChipESP32S3, let asset = kFirmwareAssetByDisplay[kDisplayVariantST7701] {
            return L("flash.local.ota", asset)
        }
        return L("flash.local.otaCYD")
    case .invalid: return L("flash.local.format")
    case .unreadable: return L("flash.err.nofile")
    }
}

/// Anzeigename einer Display-Variante fuer Dialoge.
func displayVariantName(_ variant: String) -> String {
    switch variant {
    case kDisplayVariantST7789: return L("flashdlg.variant.alt")
    case kDisplayVariantST7701: return L("flashdlg.variant.s3")
    default: return L("flashdlg.variant.standard")
    }
}

/// Chip aus der Ausgabe von `esptool chip_id`. esptool 5 schreibt
/// `Connected to ESP32-S3 on …` und `Chip type: ESP32-S3 (QFN56)`, esptool 4
/// `Detecting chip type... ESP32-S3` und `Chip is ESP32-S3 (QFN56)`.
func detectedFirmwareChip(fromEsptoolOutput output: String) -> FirmwareChip? {
    let chipLines = output.components(separatedBy: .newlines).filter { line in
        let lower = line.lowercased()
        return lower.contains("chip type") || lower.contains("chip is")
            || lower.contains("connected to") || lower.contains("detecting chip type")
    }
    guard let line = chipLines.first(where: { $0.range(of: "ESP32", options: .caseInsensitive) != nil }) else {
        return nil
    }
    let upper = line.uppercased()
    if upper.contains("ESP32-S3") { return kFirmwareChipESP32S3 }
    // C3, S2, C6 usw. unterstuetzt die Firmware nicht.
    if upper.range(of: #"ESP32-[A-Z]\d"#, options: .regularExpression) != nil
        && upper.range(of: #"ESP32-D\d"#, options: .regularExpression) == nil { return nil }
    return kFirmwareChipESP32
}
/// Schreibfortschritt aus einer esptool-Zeile. esptool 4 schreibt
/// `Writing at 0x00010000... (12 %)`, esptool 5 ohne Terminal
/// `Writing at 0x00010000 [===>   ]  12.3% 150.0kB/1.2MB [00:02]`.
func esptoolWritePercent(_ line: String) -> Int? {
    guard line.lowercased().contains("writing at"),
          let range = line.range(of: #"\d+(\.\d+)?(?=\s*%)"#, options: .regularExpression),
          let value = Double(line[range]) else { return nil }
    return min(100, Int(value))
}

let kFirmwareCheckInterval: TimeInterval = 6 * 3600
/// Kennung des Firmware-Update-Banners im Einstellungsfenster.
let kFirmwareUpdateBannerID = "firmware-update"
let kFlashBaudRate = 460800
let kAppAssetName = "AIMonitor.zip"
let kAppUpdateCheckInterval: TimeInterval = 24 * 3600

/// Der Keychain-Eintrag der alten App-Version (<=1.7.x), der beim App-Start
/// best-effort gelöscht wird. Die Anthropic-Auth läuft ab v1.8.0 über CodexBar.
let kLegacyTokenKeychainService = "de.aimonitor.token"

/// Wie oft wir an den ESP32 senden (Session-Display-Clock lebt davon), wenn
/// CodexBar-Daten stabil bleiben.
let kSerialHeartbeatInterval: TimeInterval = 60

extension Notification.Name {
    static let settingsMenuBarQuickMenuChanged = Notification.Name("SettingsMenuBarQuickMenuChanged")
    static let settingsUpdateChannelChanged = Notification.Name("SettingsUpdateChannelChanged")
}

// ============================================================
// MARK: - Localization
// ============================================================

// Die frueheren `Strings`/stringsDE/stringsEN und `S()` sind entfallen.
// Sie deckten nur Flash- und Update-Texte ab und haben die App-Sprache an
// `Settings.shared.language` gekoppelt — also an die Sprache der Labels auf
// dem Display. Wer das Display auf Englisch stellte, bekam damit auch eine
// englische App, und die uebrige Oberflaeche blieb ohnehin deutsch.
// Uebersetzungen laufen jetzt ueber L() und Resources/{de,en}.lproj und
// folgen der macOS-Systemsprache — siehe Localization.swift.

// ============================================================
// MARK: - Device Registry (Per-Device Settings, ab v1.14.0)
// ============================================================

/// Pseudo-MAC für Geräte mit Firmware < v2.10.0 (ohne MAC im `get_info`-Response).
/// Wird bei erstem echten MAC-Roundtrip durch das Profil mit realer MAC ersetzt.
let kLegacyDeviceMAC = "legacy-device"

/// Adjektiv-Pool (30) + Tier-Pool (30) für Auto-Namen. 900 Kombinationen,
/// Kollisions-Check gegen bestehende `friendlyName`s.
///
/// Ab v1.14.1: Genus-Matching. Jedes Tier trägt sein grammatikalisches Geschlecht
/// (m/f/n), Adjektive halten alle drei Nominativ-stark-Formen als Tupel vor.
/// Der Generator pickt die passende Form gemäß Tier-Genus. Vermeidet Unsinn wie
/// „Schlauer Schildkröte" (fem.) oder „Kühner Seepferdchen" (neutr.).
enum DeviceAutoGenus {
    case masc
    case fem
    case neutr
}

/// `(masc, fem, neutr)` Nominativ-stark-Flexion.
private let kDeviceAutoAdjectives: [(String, String, String)] = [
    ("Flinker",       "Flinke",       "Flinkes"),
    ("Funkelnder",    "Funkelnde",    "Funkelndes"),
    ("Mürrischer",    "Mürrische",    "Mürrisches"),
    ("Stolzer",       "Stolze",       "Stolzes"),
    ("Neugieriger",   "Neugierige",   "Neugieriges"),
    ("Gelassener",    "Gelassene",    "Gelassenes"),
    ("Schelmischer",  "Schelmische",  "Schelmisches"),
    ("Mutiger",       "Mutige",       "Mutiges"),
    ("Verträumter",   "Verträumte",   "Verträumtes"),
    ("Pfiffiger",     "Pfiffige",     "Pfiffiges"),
    ("Wuseliger",     "Wuselige",     "Wuseliges"),
    ("Tapferer",      "Tapfere",      "Tapferes"),
    ("Stürmischer",   "Stürmische",   "Stürmisches"),
    ("Leiser",        "Leise",        "Leises"),
    ("Kniffliger",    "Knifflige",    "Kniffliges"),
    ("Flauschiger",   "Flauschige",   "Flauschiges"),
    ("Glücklicher",   "Glückliche",   "Glückliches"),
    ("Schlauer",      "Schlaue",      "Schlaues"),
    ("Ruhiger",       "Ruhige",       "Ruhiges"),
    ("Verrückter",    "Verrückte",    "Verrücktes"),
    ("Zackiger",      "Zackige",      "Zackiges"),
    ("Emsiger",       "Emsige",       "Emsiges"),
    ("Munterer",      "Muntere",      "Munteres"),
    ("Fröhlicher",    "Fröhliche",    "Fröhliches"),
    ("Weiser",        "Weise",        "Weises"),
    ("Frecher",       "Freche",       "Freches"),
    ("Kühner",        "Kühne",        "Kühnes"),
    ("Sanfter",       "Sanfte",       "Sanftes"),
    ("Granteliger",   "Grantelige",   "Granteliges"),
    ("Glitzernder",   "Glitzernde",   "Glitzerndes"),
]

/// `(name, genus)` — Tier mit grammatikalischem Geschlecht.
private let kDeviceAutoAnimals: [(String, DeviceAutoGenus)] = [
    ("Dachs",            .masc),
    ("Otter",            .masc),
    ("Igel",             .masc),
    ("Kolibri",          .masc),
    ("Luchs",            .masc),
    ("Biber",            .masc),
    ("Eichhörnchen",     .neutr),
    ("Fuchs",            .masc),
    ("Waschbär",         .masc),
    ("Hirsch",           .masc),
    ("Wolf",             .masc),
    ("Uhu",              .masc),
    ("Seepferdchen",     .neutr),
    ("Marienkäfer",      .masc),
    ("Tintenfisch",      .masc),
    ("Erdmännchen",      .neutr),
    ("Murmeltier",       .neutr),
    ("Pelikan",          .masc),
    ("Elster",           .fem),
    ("Salamander",       .masc),
    ("Feuersalamander",  .masc),
    ("Seeadler",         .masc),
    ("Kakadu",           .masc),
    ("Kranich",          .masc),
    ("Panda",            .masc),
    ("Koala",            .masc),
    ("Quokka",           .neutr),
    ("Ameisenbär",       .masc),
    ("Schildkröte",      .fem),
    ("Nashorn",          .neutr),
]

/// Standort eines Displays. Plugins mit `requires: ["location"]` erhalten ihn
/// für Abruf-URL und Bindings; er verlässt die App nur über deren Datenquelle.
struct DeviceLocation: Codable, Equatable {
    /// Anzeigename wie „München“; leer bei reinen Koordinaten.
    var name: String
    var latitude: Double
    var longitude: Double

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite && abs(latitude) <= 90 && abs(longitude) <= 180
            && name.count <= 80
    }

    /// Wert für `--location=` des Plugin-Helfers; zugleich Schlüssel dafür,
    /// zu welchem Standort abgerufene Szenen gehören.
    var argument: String {
        let object: [String: Any] = ["name": name, "latitude": latitude, "longitude": longitude]
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    var summary: String {
        let coordinates = String(format: "%.3f, %.3f", latitude, longitude)
        return name.isEmpty ? coordinates : "\(name) (\(coordinates))"
    }
}

enum DisplaySkin: String, CaseIterable {
    case classic
    case neonCoast = "neon-coast"
    case office98 = "office-98"

    var title: String {
        switch self {
        case .classic: return "Classic"
        case .neonCoast: return "Neon Coast"
        case .office98: return "Office 98"
        }
    }
}

/// Per-Device-Settings. Jedes am USB verbundene ESP32 hat genau ein Profil,
/// adressiert über die MAC-Adresse (ab FW v2.10.0 im `get_info`-Response).
/// Geräte mit älterer Firmware werden unter `kLegacyDeviceMAC` geführt — beim
/// ersten Upgrade auf FW v2.10.0 wandert das Profil auf die echte MAC.
struct DeviceProfile: Codable {
    var mac: String
    var friendlyName: String
    /// "system" | "dark" | "light" (analog `Settings.themeMode`)
    var theme: String
    /// Optional so profiles saved before skins still decode as Classic.
    var skin: String? = nil
    /// "portrait" | "landscape_left" | "landscape_right"
    var orientation: String
    /// "de" | "en"
    var language: String
    /// 5..100
    var brightness: Int
    /// Display-Controller-Variante: "ili9341" | "st7789" | nil (unbekannt).
    /// Ab App v1.15.0: Wird im Flash-Dialog vorausgewaehlt (Standard vs.
    /// Alternative). Ab FW v2.10.1 wird das Feld nach einem erfolgreichen
    /// Flash aus dem `display`-Feld des get_info-Response uebernommen.
    /// Geraete mit FW < v2.10.1 behalten `nil` — Fallback ist die zuletzt
    /// manuell gewaehlte Variante des Users. Codable-optional, damit alte
    /// serialisierte Profile ohne Migration weiterhin decodieren.
    var displayVariant: String?
    /// Letzter erfolgreicher `get_info`-Kontakt. Optional, damit Profile aus
    /// älteren App-Versionen ohne Migration weiter decodieren.
    var lastSeenAt: Date?
    /// Zuletzt vom Gerät gemeldete Firmware-Version ohne fuehrendes "v".
    var firmwareVersion: String?
    /// Standort des Displays; `nil`, solange keiner hinterlegt ist. Neue
    /// Geräte erben ihn bewusst nicht vom zuletzt aktiven Profil.
    var location: DeviceLocation? = nil

    static func defaultFor(mac: String, friendlyName: String,
                           theme: String = "system",
                           orientation: String = "portrait",
                           language: String = "de",
                           brightness: Int = 80,
                           displayVariant: String? = nil,
                           lastSeenAt: Date? = nil,
                           firmwareVersion: String? = nil) -> DeviceProfile {
        return DeviceProfile(
            mac: mac,
            friendlyName: friendlyName,
            theme: theme,
            orientation: orientation,
            language: language,
            brightness: brightness,
            displayVariant: displayVariant,
            lastSeenAt: lastSeenAt,
            firmwareVersion: firmwareVersion
        )
    }
}

/// Singleton-Registry aller bekannten Geräte. Serialisiert `[String: DeviceProfile]`
/// als JSON in UserDefaults unter dem Key `devices`. `currentMAC` (persistiert als
/// `lastKnownDeviceMAC`) zeigt auf das gerade verbundene Device — wird beim
/// `get_info`-Response gesetzt.
final class DeviceRegistry {
    static let shared = DeviceRegistry()

    private let defaults = UserDefaults.standard
    private let kDevicesKey = "devices"
    private let kLastKnownDeviceMACKey = "lastKnownDeviceMAC"

    /// MAC des aktuell verbundenen Geräts. `nil` wenn nie verbunden war.
    var currentMAC: String? {
        get { defaults.string(forKey: kLastKnownDeviceMACKey) }
        set {
            if let v = newValue { defaults.set(v, forKey: kLastKnownDeviceMACKey) }
            else { defaults.removeObject(forKey: kLastKnownDeviceMACKey) }
        }
    }

    /// Liefert alle bekannten Profile (MAC → Profile).
    func all() -> [String: DeviceProfile] {
        guard let data = defaults.data(forKey: kDevicesKey) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([String: DeviceProfile].self, from: data) else {
            return [:]
        }
        return decoded
    }

    /// Liefert das Profil für die gegebene MAC oder `nil`.
    func profile(forMAC mac: String) -> DeviceProfile? {
        return all()[mac]
    }

    /// Profil speichern (überschreibt wenn vorhanden).
    func save(_ profile: DeviceProfile) {
        var current = all()
        current[profile.mac] = profile
        persist(current)
    }

    /// Profil entfernen (z.B. nach Legacy→Real-MAC-Umzug).
    func remove(mac: String) {
        var current = all()
        current.removeValue(forKey: mac)
        persist(current)
        if currentMAC == mac { currentMAC = nil }
    }

    /// Das aktuell aktive Profil — `currentMAC` + Lookup. `nil` wenn nichts
    /// verbunden ist.
    func currentProfile() -> DeviceProfile? {
        guard let mac = currentMAC else { return nil }
        return profile(forMAC: mac)
    }

    /// Atomic update des Current-Profiles via Closure. Kein Effekt wenn kein
    /// aktives Profil vorliegt.
    func updateCurrent(_ transform: (inout DeviceProfile) -> Void) {
        guard let mac = currentMAC else { return }
        var profiles = all()
        guard var p = profiles[mac] else { return }
        transform(&p)
        profiles[mac] = p
        persist(profiles)
    }

    /// Erzeugt einen eindeutigen Auto-Namen (Adjektiv + Tier, deutsch).
    /// Kollisions-Check gegen `existing` (alle bestehenden `friendlyName`s).
    /// Hard-Fallback `"Gerät N"` nach 50 Versuchen.
    static func generateAutoName(existing: Set<String>) -> String {
        for _ in 0..<50 {
            let adj = kDeviceAutoAdjectives.randomElement() ?? ("Flinker", "Flinke", "Flinkes")
            let animal = kDeviceAutoAnimals.randomElement() ?? ("Dachs", .masc)
            let adjForm: String
            switch animal.1 {
            case .masc:  adjForm = adj.0
            case .fem:   adjForm = adj.1
            case .neutr: adjForm = adj.2
            }
            let candidate = "\(adjForm) \(animal.0)"
            if !existing.contains(candidate) { return candidate }
        }
        // Hard-Fallback: „Gerät N" mit kleinster freier N ≥ 1.
        var n = 1
        while existing.contains("Gerät \(n)") { n += 1 }
        return "Gerät \(n)"
    }

    /// Prüft, ob `name` bereits an ein anderes Gerät vergeben ist (gegen
    /// `excludeMAC` als Eigen-Match-Bypass beim Rename).
    func isNameTaken(_ name: String, excludeMAC: String?) -> Bool {
        for (mac, p) in all() {
            if mac == excludeMAC { continue }
            if p.friendlyName == name { return true }
        }
        return false
    }

    private func persist(_ dict: [String: DeviceProfile]) {
        guard let data = try? JSONEncoder().encode(dict) else { return }
        defaults.set(data, forKey: kDevicesKey)
    }
}

// ============================================================
// MARK: - Settings Manager
// ============================================================

enum UsagePercentDisplayMode: String, CaseIterable {
    case used
    case remaining

    static let defaultMode: UsagePercentDisplayMode = .used

    static func normalized(_ raw: String?) -> UsagePercentDisplayMode {
        guard let raw else { return defaultMode }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return UsagePercentDisplayMode(rawValue: cleaned) ?? defaultMode
    }
}

enum UpdateChannel: String, CaseIterable {
    case stable
    case beta

    static let defaultChannel: UpdateChannel = .stable

    static func normalized(_ raw: String?) -> UpdateChannel {
        guard let raw else { return defaultChannel }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return UpdateChannel(rawValue: cleaned) ?? defaultChannel
    }

    var displayLabel: String {
        switch self {
        case .stable: return "Stable"
        case .beta: return "Beta"
        }
    }
}

class Settings {
    static let shared = Settings()
    private let defaults: UserDefaults

    var launchAtLogin: Bool {
        get { defaults.bool(forKey: "launchAtLogin") }
        set {
            defaults.set(newValue, forKey: "launchAtLogin")
            updateLaunchAtLogin(newValue)
        }
    }

    var installedFirmwareVersion: String? {
        get { defaults.string(forKey: "installedFirmwareVersion") }
        set { defaults.set(newValue, forKey: "installedFirmwareVersion") }
    }

    var lastFirmwareCheck: Date? {
        get { defaults.object(forKey: "lastFirmwareCheck") as? Date }
        set { defaults.set(newValue, forKey: "lastFirmwareCheck") }
    }

    var lastAppUpdateCheck: Date? {
        get { defaults.object(forKey: "lastAppUpdateCheck") as? Date }
        set { defaults.set(newValue, forKey: "lastAppUpdateCheck") }
    }

    var skippedAppVersion: String? {
        get { defaults.string(forKey: "skippedAppVersion") }
        set { defaults.set(newValue, forKey: "skippedAppVersion") }
    }

    var pendingFirmwareCheckAfterAppUpdate: Bool {
        get { defaults.bool(forKey: "pendingFirmwareCheckAfterAppUpdate") }
        set { defaults.set(newValue, forKey: "pendingFirmwareCheckAfterAppUpdate") }
    }

    var codexBarSnapshotBookmarkData: Data? {
        get { defaults.data(forKey: "codexBarSnapshotBookmarkData") }
        set { defaults.set(newValue, forKey: "codexBarSnapshotBookmarkData") }
    }

    var codexBarSnapshotPath: String? {
        get { defaults.string(forKey: "codexBarSnapshotPath") }
        set { defaults.set(newValue, forKey: "codexBarSnapshotPath") }
    }

    /// Optionales Menüleisten-Schnellmenü. Default: aus.
    var menuBarQuickMenuEnabled: Bool {
        get { defaults.bool(forKey: "menuBarQuickMenuEnabled") }
        set {
            let oldValue = menuBarQuickMenuEnabled
            defaults.set(newValue, forKey: "menuBarQuickMenuEnabled")
            if oldValue != newValue {
                NotificationCenter.default.post(name: .settingsMenuBarQuickMenuChanged, object: self)
            }
        }
    }

    var updateChannel: UpdateChannel {
        get { UpdateChannel.normalized(defaults.string(forKey: "updateChannel")) }
        set {
            let oldValue = updateChannel
            defaults.set(newValue.rawValue, forKey: "updateChannel")
            guard oldValue != newValue else { return }
            lastAppUpdateCheck = nil
            lastFirmwareCheck = nil
            NotificationCenter.default.post(name: .settingsUpdateChannelChanged, object: self)
        }
    }

    /// Ab v1.14.0: Per-Device-Settings. Alle Display-Properties (Sprache,
    /// Orientation, Theme, Brightness) werden im `DeviceProfile` des aktuell
    /// verbundenen Geräts gehalten. Wenn noch kein Profil existiert
    /// (Erstinstallation vor FW v2.10.0-Upgrade), fällt der Lookup auf das
    /// `kLegacyDeviceMAC`-Profil zurück — das die v1.12.0/v1.13.0-Globals
    /// im Migration-Step übernommen hat.
    private func activeProfileMAC() -> String {
        return DeviceRegistry.shared.currentMAC ?? kLegacyDeviceMAC
    }

    private func readProfileString(_ keyPath: (DeviceProfile) -> String, default defaultValue: String) -> String {
        let mac = activeProfileMAC()
        if let p = DeviceRegistry.shared.profile(forMAC: mac) { return keyPath(p) }
        return defaultValue
    }

    private func readProfileInt(_ keyPath: (DeviceProfile) -> Int, default defaultValue: Int) -> Int {
        let mac = activeProfileMAC()
        if let p = DeviceRegistry.shared.profile(forMAC: mac) { return keyPath(p) }
        return defaultValue
    }

    var language: String {
        get { readProfileString({ $0.language }, default: "de") }
        set {
            let mac = activeProfileMAC()
            if var p = DeviceRegistry.shared.profile(forMAC: mac) {
                p.language = newValue
                DeviceRegistry.shared.save(p)
            } else {
                // Fallback: Auto-Legacy-Profil anlegen (extrem selten — sollte
                // durch Migration bereits erledigt sein).
                let existing = Set(DeviceRegistry.shared.all().values.map { $0.friendlyName })
                let name = DeviceRegistry.generateAutoName(existing: existing)
                var p = DeviceProfile.defaultFor(mac: mac, friendlyName: name)
                p.language = newValue
                DeviceRegistry.shared.save(p)
            }
        }
    }

    var orientation: String {
        get { readProfileString({ $0.orientation }, default: "portrait") }
        set {
            DeviceRegistry.shared.updateCurrent { $0.orientation = newValue }
            if DeviceRegistry.shared.currentMAC == nil {
                // Kein verbundenes Gerät — in Legacy-Profil schreiben, falls vorhanden.
                if var p = DeviceRegistry.shared.profile(forMAC: kLegacyDeviceMAC) {
                    p.orientation = newValue
                    DeviceRegistry.shared.save(p)
                }
            }
        }
    }

    /// "system" | "dark" | "light" — steuert, was per set_theme an ESP32 geht.
    var themeMode: String {
        get { readProfileString({ $0.theme }, default: "system") }
        set {
            DeviceRegistry.shared.updateCurrent { $0.theme = newValue }
            if DeviceRegistry.shared.currentMAC == nil {
                if var p = DeviceRegistry.shared.profile(forMAC: kLegacyDeviceMAC) {
                    p.theme = newValue
                    DeviceRegistry.shared.save(p)
                }
            }
        }
    }

    /// Manuell gewählter Serial-Port (/dev/cu.usbserial-...). nil = Autoscan.
    var manualPortPath: String? {
        get { defaults.string(forKey: "manualPortPath") }
        set {
            if let v = newValue { defaults.set(v, forKey: "manualPortPath") }
            else { defaults.removeObject(forKey: "manualPortPath") }
        }
    }

    /// Letzter vom ESP32 gemeldeter Brightness-Wert (0..100). Wird aus `get_info`
    /// gesetzt und für die Settings-UI gecacht. Default 80.
    /// Ab v1.14.0: per-Device gespeichert im `DeviceProfile.brightness`.
    var lastKnownBrightness: Int {
        get { readProfileInt({ $0.brightness }, default: 80) }
        set {
            DeviceRegistry.shared.updateCurrent { $0.brightness = newValue }
            if DeviceRegistry.shared.currentMAC == nil {
                if var p = DeviceRegistry.shared.profile(forMAC: kLegacyDeviceMAC) {
                    p.brightness = newValue
                    DeviceRegistry.shared.save(p)
                }
            }
        }
    }

    /// Aktiver CodexBar-Provider — „claude" | „codex" | „antigravity".
    /// Default: „claude".
    /// Steuert sowohl welches widget-snapshot-Entry gelesen wird als auch das
    /// `provider`-Feld im Envelope an den ESP32 (Header-Label auf dem Display).
    var selectedProvider: String {
        get {
            let raw = defaults.string(forKey: "selectedProvider")
                ?? CodexBarProvider.defaultProvider.rawValue
            return CodexBarProvider.normalized(raw).rawValue
        }
        set {
            let norm = CodexBarProvider.normalized(newValue).rawValue
            defaults.set(norm, forKey: "selectedProvider")
        }
    }

    /// Ab v1.30.0: Display-Fenster (FW ab 2.19.0). Jedes Fenster zeigt einen
    /// Provider (Rohwert wie „codex") oder die Uhr („clock"). Ohne gespeicherte
    /// Liste gilt der gewählte Provider als einziges Fenster — so verhält sich
    /// eine bestehende Installation wie vor der Fensterverwaltung.
    static let maxDisplayViews = 8
    static let clockView = "clock"

    var displayViews: [String] {
        get {
            let stored = (defaults.stringArray(forKey: "displayViews") ?? []).map {
                if $0 == Self.clockView || DisplayPlugins.id(from: $0) != nil { return $0 }
                return CodexBarProvider.normalized($0).rawValue
            }
            return stored.isEmpty ? [selectedProvider] : Array(stored.prefix(Self.maxDisplayViews))
        }
        set {
            let views = newValue.isEmpty ? [selectedProvider] : Array(newValue.prefix(Self.maxDisplayViews))
            defaults.set(views, forKey: "displayViews")
            if activeDisplayView >= views.count { activeDisplayView = views.count - 1 }
        }
    }

    /// Migrates the former two-state setting without changing saved installations.
    var displayViewMode: String {
        get {
            let saved = defaults.string(forKey: "displayViewMode")
            // Older apps only update this Boolean. Honor detectable changes
            // made during a downgrade before using the newer three-state key.
            if defaults.bool(forKey: "displayViewsAutomatic") { return "automatic" }
            if saved == "intelligent" { return "intelligent" }
            return "manual"
        }
        set {
            guard ["manual", "automatic", "intelligent"].contains(newValue) else { return }
            defaults.set(newValue, forKey: "displayViewMode")
            defaults.set(newValue == "automatic", forKey: "displayViewsAutomatic")
        }
    }

    var displayViewInterval: Int {
        get {
            let raw = defaults.integer(forKey: "displayViewInterval")
            return raw == 0 ? 10 : max(2, min(3600, raw))
        }
        set { defaults.set(max(2, min(3600, newValue)), forKey: "displayViewInterval") }
    }

    var activeDisplayView: Int {
        get {
            max(0, min(defaults.integer(forKey: "activeDisplayView"), displayViews.count - 1))
        }
        set { defaults.set(max(0, newValue), forKey: "activeDisplayView") }
    }

    /// Globale Prozent-Logik für alle Provider auf dem ESP32:
    /// `.used` = 0 → 100 verbraucht, `.remaining` = 100 → 0 verbleibend.
    var usagePercentDisplayMode: UsagePercentDisplayMode {
        get { UsagePercentDisplayMode.normalized(defaults.string(forKey: "usagePercentDisplayMode")) }
        set { defaults.set(newValue.rawValue, forKey: "usagePercentDisplayMode") }
    }

    /// Gewählte Zeitzone für `displayTime` auf dem ESP32 und Reset-Berechnungen.
    /// `"auto"` (Default) folgt `TimeZone.current`. Andere Werte sind IANA-Namen
    /// wie „Europe/Berlin" oder „America/New_York".
    var selectedTimeZone: String {
        get { defaults.string(forKey: "selectedTimeZone") ?? "auto" }
        set { defaults.set(newValue, forKey: "selectedTimeZone") }
    }

    /// Löst die effektive TimeZone aus der Settings-Konfiguration auf.
    /// Fällt bei unbekannter IANA-Kennung auf `TimeZone.current` zurück.
    func effectiveTimeZone() -> TimeZone {
        let id = selectedTimeZone
        if id == "auto" { return TimeZone.current }
        return TimeZone(identifier: id) ?? TimeZone.current
    }

    private init() {
        // Ab v1.12.0 läuft alles über `.standard` — das vermeidet die
        // Foundation-Warning und verhält sich sauber unter Sandbox-nahen
        // Defaults. Bestehende Installationen werden einmalig migriert.
        defaults = UserDefaults.standard
        Self.migrateLegacySuiteIfNeeded()
        Self.migrateToPerDeviceIfNeeded()
    }

    /// Einmalige Migration (v1.13.0 → v1.14.0): globale Display-Keys
    /// (`theme`/`themeMode`/`orientation`/`language`/`brightness`) werden in
    /// ein `DeviceProfile` unter `kLegacyDeviceMAC` gepackt. Das Profil dient
    /// als Fallback, solange kein echter MAC-Roundtrip über `get_info`
    /// stattgefunden hat, und wird beim ersten `get_info`-Response mit echter
    /// MAC auf das reale Device umgezogen.
    private static func migrateToPerDeviceIfNeeded() {
        let standard = UserDefaults.standard
        if standard.bool(forKey: "didMigrateToPerDevice_v1140") { return }

        // Globale Keys lesen (Defaults analog zu den alten Gettern)
        let theme = standard.string(forKey: "themeMode") ?? "system"
        let orientation = standard.string(forKey: "orientation") ?? "portrait"
        let language = standard.string(forKey: "language") ?? "de"
        let brightness = (standard.object(forKey: "brightness") as? Int) ?? 80

        // Auto-Name für Legacy-Device (noch keine anderen Devices registriert)
        let existing = Set(DeviceRegistry.shared.all().values.map { $0.friendlyName })
        let friendlyName = DeviceRegistry.generateAutoName(existing: existing)

        let legacyProfile = DeviceProfile(
            mac: kLegacyDeviceMAC,
            friendlyName: friendlyName,
            theme: theme,
            orientation: orientation,
            language: language,
            brightness: brightness,
            displayVariant: nil,
            lastSeenAt: nil,
            firmwareVersion: nil
        )
        DeviceRegistry.shared.save(legacyProfile)

        // Globale Keys aufräumen — alle weiteren Lookups laufen über Profile.
        standard.removeObject(forKey: "themeMode")
        standard.removeObject(forKey: "orientation")
        standard.removeObject(forKey: "language")
        standard.removeObject(forKey: "brightness")

        standard.set(true, forKey: "didMigrateToPerDevice_v1140")
        NSLog("[Settings] Migrated to per-device settings. Legacy profile created: '%@'", friendlyName)
    }

    /// Einmalige Migration: liest alle bekannten Keys aus der alten
    /// Suite (`de.aimonitor.app`), schreibt nach `.standard` wenn dort noch kein
    /// Wert existiert, und entfernt die Suite-Keys anschließend. Idempotent —
    /// sobald das Marker-Flag gesetzt ist, passiert nichts mehr.
    private static func migrateLegacySuiteIfNeeded() {
        let standard = UserDefaults.standard
        if standard.bool(forKey: "didMigrateLegacySuite_v1120") { return }
        guard let legacy = UserDefaults(suiteName: kLegacyUserDefaultsSuite) else {
            standard.set(true, forKey: "didMigrateLegacySuite_v1120")
            return
        }
        let keys = [
            "launchAtLogin",
            "installedFirmwareVersion",
            "lastFirmwareCheck",
            "lastAppUpdateCheck",
            "skippedAppVersion",
            "pendingFirmwareCheckAfterAppUpdate",
            "menuBarQuickMenuEnabled",
            "language",
            "orientation",
            "themeMode",
            "manualPortPath",
            "brightness",
            "selectedProvider",
            "selectedTimeZone",
            "updateChannel",
            "codexBarSnapshotBookmarkData",
            "codexBarSnapshotPath",
        ]
        var copied = 0
        for k in keys {
            guard let v = legacy.object(forKey: k) else { continue }
            if standard.object(forKey: k) == nil {
                standard.set(v, forKey: k)
                copied += 1
            }
            legacy.removeObject(forKey: k)
        }
        legacy.synchronize()
        standard.set(true, forKey: "didMigrateLegacySuite_v1120")
        if copied > 0 {
            NSLog("[Settings] Migrated %d legacy suite keys to UserDefaults.standard", copied)
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            do {
                if enabled { try service.register() } else { try service.unregister() }
            } catch {
                NSLog("[Settings] SMAppService error: %@", error.localizedDescription)
            }
        }
    }
}

// ============================================================
// MARK: - Legacy Keychain Cleanup
// ============================================================

/// Beim App-Start best-effort: den alten `de.aimonitor.token`-Eintrag löschen,
/// der aus v1.5-1.7 stammt und ab v1.8 nicht mehr genutzt wird.
/// Fehler (z. B. Eintrag existiert nicht) werden NICHT als Fehler behandelt.
func cleanupLegacyKeychainEntry() {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: kLegacyTokenKeychainService
    ]
    let status = SecItemDelete(query as CFDictionary)
    if status == errSecSuccess {
        NSLog("[Cleanup] Legacy keychain entry '%@' deleted.", kLegacyTokenKeychainService)
    } else if status == errSecItemNotFound {
        // Best-effort: kein Problem.
    } else {
        NSLog("[Cleanup] Legacy keychain delete returned status %d (ignored).", status)
    }
}

// ============================================================
// MARK: - GitHub Release Models
// ============================================================

struct GitHubRelease: Codable {
    let tag_name: String
    let name: String?
    let html_url: String?
    let body: String?
    let prerelease: Bool
    let assets: [GitHubAsset]
}

struct GitHubAsset: Codable {
    let name: String
    let browser_download_url: String
    let size: Int
}

// ============================================================
// MARK: - Semantic Version
// ============================================================

/// Zentraler Vergleich semantischer Versionen. Ersetzt vier zuvor getrennt
/// gepflegte, leicht abweichende Vergleichs-Implementierungen (AppUpdate-,
/// Firmware-, SerialPort- und UsageMonitor-Manager). Strippt alle bekannten
/// Tag-Praefixe (v / app-v / app-beta-v / fw-beta- / fw-beta-v), schneidet
/// pro Komponente einen `-suffix` ab (z.B. "14-rc1" -> 14) und vergleicht
/// komponentenweise; fehlende Stellen zaehlen als 0.
enum SemVer {
    static func parts(_ raw: String) -> [Int] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["fw-beta-v", "fw-beta-", "app-beta-v", "app-v", "v"] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        return cleaned.split(separator: ".").map { component in
            Int(component.split(separator: "-").first ?? "") ?? 0
        }
    }

    /// Prerelease-Teil hinter dem ersten „-" der Versionsnummer, z. B.
    /// „beta.3" aus „2.15.0-beta.3". Leer, wenn es ein finales Release ist.
    static func prerelease(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["fw-beta-v", "fw-beta-", "app-beta-v", "app-v", "v"] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        guard let dashIndex = cleaned.firstIndex(of: "-") else { return "" }
        return String(cleaned[cleaned.index(after: dashIndex)...])
    }

    /// Vollstaendiger Versionsvergleich inklusive Prerelease.
    ///
    /// `parts()` wirft den Prerelease-Teil weg — ohne die Behandlung hier waeren
    /// 2.15.0-beta.1 und 2.15.0-beta.3 gleichwertig, und Beta-Tester bekaemen
    /// innerhalb einer Serie nie ein Update.
    ///
    /// Regeln nach SemVer:
    ///  - Zuerst die numerischen Stellen (2.15.0).
    ///  - Bei Gleichstand gilt: ein finales Release ist NEUER als jedes
    ///    Prerelease derselben Version (2.15.0 > 2.15.0-beta.3).
    ///  - Zwei Prereleases werden feldweise verglichen, rein numerische Felder
    ///    numerisch (beta.10 > beta.9), sonst lexikalisch.
    /// Nur die numerischen Stellen, ohne Prerelease.
    ///
    /// Nicht `parts()` verwenden: das splittet zuerst an „." und liest dann je
    /// Feld die Zahl vor dem „-". Aus „2.15.0-beta.3" wird dadurch [2,15,0,3] —
    /// die 3 aus „beta.3" rutscht als vierte Stelle durch, und das Prerelease
    /// gilt faelschlich als neuer als das finale 2.15.0.
    static func coreParts(_ raw: String) -> [Int] {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["fw-beta-v", "fw-beta-", "app-beta-v", "app-v", "v"] {
            if cleaned.hasPrefix(prefix) {
                cleaned = String(cleaned.dropFirst(prefix.count))
                break
            }
        }
        if let dashIndex = cleaned.firstIndex(of: "-") {
            cleaned = String(cleaned[..<dashIndex])
        }
        return cleaned.split(separator: ".").map { Int($0) ?? 0 }
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let aParts = coreParts(a)
        let bParts = coreParts(b)
        let count = max(aParts.count, bParts.count)
        for i in 0..<count {
            let av = i < aParts.count ? aParts[i] : 0
            let bv = i < bParts.count ? bParts[i] : 0
            if av > bv { return .orderedDescending }
            if av < bv { return .orderedAscending }
        }

        let aPre = prerelease(a)
        let bPre = prerelease(b)
        if aPre == bPre { return .orderedSame }
        if aPre.isEmpty { return .orderedDescending }   // final > prerelease
        if bPre.isEmpty { return .orderedAscending }

        let aFields = aPre.split(separator: ".").map(String.init)
        let bFields = bPre.split(separator: ".").map(String.init)
        for i in 0..<max(aFields.count, bFields.count) {
            // Fehlendes Feld ist kleiner: beta < beta.1
            guard i < aFields.count else { return .orderedAscending }
            guard i < bFields.count else { return .orderedDescending }
            let af = aFields[i]
            let bf = bFields[i]
            if af == bf { continue }
            if let an = Int(af), let bn = Int(bf) {
                return an < bn ? .orderedAscending : .orderedDescending
            }
            return af < bf ? .orderedAscending : .orderedDescending
        }
        return .orderedSame
    }
}

// ============================================================
// MARK: - Release Fetcher
// ============================================================

/// Kapselt den gemeinsamen GitHub-Releases-Poll von AppUpdateManager und
/// FirmwareManager: Dedup paralleler Aufrufe (isChecking + wartende
/// completions), HTTP-Request mit Header/Timeout, Decode nach [GitHubRelease].
/// Der `handle`-Block (im jeweiligen Manager) bekommt die dekodierten Releases
/// (oder nil bei Netz-/HTTP-/Decode-Fehler), macht Selektion + State-Update und
/// liefert das hasUpdate-Bool, das an alle wartenden completions geht. `handle`
/// läuft — wie zuvor — auf dem URLSession-Background-Thread.
final class ReleaseFetcher {
    private let logPrefix: String
    private var isChecking = false
    private var pendingCompletions: [(Bool) -> Void] = []

    init(logPrefix: String) { self.logPrefix = logPrefix }

    func check(handle: @escaping ([GitHubRelease]?) -> Bool,
               completion: @escaping (Bool) -> Void) {
        if isChecking {
            pendingCompletions.append(completion)
            return
        }
        isChecking = true
        pendingCompletions = [completion]

        guard let url = URL(string: kGitHubReleasesAPI) else { finish(handle(nil)); return }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15

        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                NSLog("[%@] GitHub API error: %@", self.logPrefix, error.localizedDescription)
                self.finish(handle(nil)); return
            }
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200,
                  let data = data else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                NSLog("[%@] GitHub API HTTP %d", self.logPrefix, status)
                self.finish(handle(nil)); return
            }
            do {
                let releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
                self.finish(handle(releases))
            } catch {
                NSLog("[%@] JSON decode error: %@", self.logPrefix, error.localizedDescription)
                self.finish(handle(nil))
            }
        }.resume()
    }

    private func finish(_ hasUpdate: Bool) {
        let completions = pendingCompletions
        pendingCompletions = []
        isChecking = false
        completions.forEach { $0(hasUpdate) }
    }
}

// ============================================================
// MARK: - App Update Manager
// ============================================================

class AppUpdateManager {
    static let shared = AppUpdateManager()

    var latestRelease: GitHubRelease?
    var isDownloading = false
    var onUpdate: (() -> Void)?
    private let releaseFetcher = ReleaseFetcher(logPrefix: "AppUpdate")

    var hasUpdate: Bool {
        guard let release = latestRelease else { return false }
        // Nur echte Updates anbieten, nicht jede Abweichung. Vorher `!=`: wer
        // eine Beta installiert hatte und in den Stable-Kanal wechselte, bekam
        // ein Downgrade als "Update" angeboten.
        return SemVer.compare(currentAppReleaseTag, release.tag_name) == .orderedAscending
    }

    var latestVersionDisplay: String {
        guard let release = latestRelease else { return "unbekannt" }
        return "v\(normalizeVersion(release.tag_name))"
    }

    private var currentAppReleaseTag: String {
        kAppVersion.localizedCaseInsensitiveContains("beta")
            ? "app-beta-v\(kAppVersion)"
            : "app-v\(kAppVersion)"
    }

    func checkForUpdate(completion: @escaping (Bool) -> Void) {
        releaseFetcher.check(handle: { [weak self] releases in
            guard let self = self, let releases = releases else { return false }
            guard let release = self.selectAppRelease(from: releases) else {
                Settings.shared.lastAppUpdateCheck = Date()
                DispatchQueue.main.async { self.onUpdate?() }
                return false
            }
            self.latestRelease = release
            Settings.shared.lastAppUpdateCheck = Date()
            let hasUpdate = self.hasUpdate
            NSLog("[AppUpdate] Channel: %@ | Target: %@ | Current: %@ | Install: %@",
                  Settings.shared.updateChannel.rawValue, release.tag_name,
                  self.currentAppReleaseTag, hasUpdate ? "YES" : "no")
            DispatchQueue.main.async { self.onUpdate?() }
            return hasUpdate
        }, completion: completion)
    }

    private func selectAppRelease(from releases: [GitHubRelease]) -> GitHubRelease? {
        let stableReleases = releases.filter {
            $0.tag_name.hasPrefix("app-v") && !$0.prerelease
        }
        let betaReleases = releases.filter {
            $0.tag_name.hasPrefix("app-beta-v") && $0.prerelease
        }

        switch Settings.shared.updateChannel {
        case .stable:
            return newestAppRelease(from: stableReleases)
        case .beta:
            return newestAppRelease(from: betaReleases) ?? newestAppRelease(from: stableReleases)
        }
    }

    private func newestAppRelease(from releases: [GitHubRelease]) -> GitHubRelease? {
        releases.max {
            compareVersions(normalizeVersion($0.tag_name), normalizeVersion($1.tag_name)) == .orderedAscending
        }
    }

    func downloadAndInstall(completion: @escaping (Bool, String) -> Void) {
        guard let release = latestRelease else { completion(false, L("release.none.title")); return }
        guard let asset = release.assets.first(where: { $0.name == kAppAssetName }) else {
            if let htmlUrl = release.html_url, let url = URL(string: htmlUrl) { NSWorkspace.shared.open(url) }
            completion(true, L("common.open_browser")); return
        }
        guard let downloadUrl = URL(string: asset.browser_download_url) else {
            completion(false, "Invalid download URL"); return
        }

        isDownloading = true
        DispatchQueue.main.async { self.onUpdate?() }

        let task = URLSession.shared.downloadTask(with: downloadUrl) { [weak self] tempUrl, _, error in
            guard let self = self else { return }
            self.isDownloading = false
            if let error = error {
                DispatchQueue.main.async {
                    self.onUpdate?()
                    completion(false, "Download fehlgeschlagen: \(error.localizedDescription)")
                }
                return
            }
            guard let tempUrl = tempUrl else {
                DispatchQueue.main.async { self.onUpdate?(); completion(false, L("download.failed")) }
                return
            }
            let downloadDir = NSTemporaryDirectory() + "AIMonitor-Update"
            let zipPath = downloadDir + "/\(kAppAssetName)"
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: downloadDir) { try fm.removeItem(atPath: downloadDir) }
                try fm.createDirectory(atPath: downloadDir, withIntermediateDirectories: true)
                try fm.moveItem(at: tempUrl, to: URL(fileURLWithPath: zipPath))
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                process.arguments = ["-xk", zipPath, downloadDir]
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    DispatchQueue.main.async {
                        self.onUpdate?()
                        completion(false, "Entpacken fehlgeschlagen (exit \(process.terminationStatus))")
                    }
                    return
                }
                let contents = try fm.contentsOfDirectory(atPath: downloadDir)
                if let appName = contents.first(where: { $0.hasSuffix(".app") }) {
                    let extractedAppPath = downloadDir + "/\(appName)"
                    DispatchQueue.main.async { self.onUpdate?(); completion(true, extractedAppPath) }
                } else {
                    DispatchQueue.main.async { self.onUpdate?(); completion(false, L("update.err.noapp")) }
                }
            } catch {
                DispatchQueue.main.async {
                    self.onUpdate?()
                    completion(false, "\(L("common.error.prefix")) \(error.localizedDescription)")
                }
            }
        }
        task.resume()
    }

    func openReleasePage() {
        let urlStr: String
        if let release = latestRelease, let htmlUrl = release.html_url { urlStr = htmlUrl }
        else { urlStr = "https://github.com/\(kGitHubRepo)/releases" }
        if let url = URL(string: urlStr) { NSWorkspace.shared.open(url) }
    }

    func performAutoUpdate(extractedAppPath: String, completion: @escaping (Bool, String) -> Void) {
        let currentAppPath = Bundle.main.bundlePath
        let pid = ProcessInfo.processInfo.processIdentifier
        let scriptPath = NSTemporaryDirectory() + "aimonitor-update.sh"

        guard currentAppPath.hasSuffix(".app") else { completion(false, "App-Pfad ungültig: \(currentAppPath)"); return }
        guard FileManager.default.fileExists(atPath: extractedAppPath) else {
            completion(false, "Heruntergeladene App nicht gefunden: \(extractedAppPath)"); return
        }

        let script = """
        #!/bin/bash
        CURRENT_PID=\(pid)
        NEW_APP="\(extractedAppPath)"
        OLD_APP="\(currentAppPath)"
        WAITED=0
        while kill -0 "$CURRENT_PID" 2>/dev/null; do
            sleep 0.5
            WAITED=$((WAITED + 1))
            if [ "$WAITED" -ge 60 ]; then exit 1; fi
        done
        sleep 1
        rm -rf "$OLD_APP"
        cp -R "$NEW_APP" "$OLD_APP"
        if [ $? -ne 0 ]; then exit 1; fi
        xattr -cr "$OLD_APP" 2>/dev/null
        open "$OLD_APP"
        rm -rf "$(dirname "$NEW_APP")"
        rm -f "\(scriptPath)"
        """

        do {
            try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            let chmodProcess = Process()
            chmodProcess.executableURL = URL(fileURLWithPath: "/bin/chmod")
            chmodProcess.arguments = ["+x", scriptPath]
            try chmodProcess.run(); chmodProcess.waitUntilExit()

            let updateProcess = Process()
            updateProcess.executableURL = URL(fileURLWithPath: "/bin/bash")
            updateProcess.arguments = [scriptPath]
            updateProcess.standardOutput = FileHandle.nullDevice
            updateProcess.standardError = FileHandle.nullDevice
            updateProcess.qualityOfService = .utility
            try updateProcess.run()
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
        } catch {
            completion(false, "Update script failed: \(error.localizedDescription)")
        }
    }

    private func normalizeVersion(_ version: String) -> String {
        var v = version
        if v.hasPrefix("app-beta-v") { v = String(v.dropFirst(10)) }
        else if v.hasPrefix("app-v") { v = String(v.dropFirst(5)) }
        else if v.hasPrefix("app-") { v = String(v.dropFirst(4)) }
        else if v.hasPrefix("v") { v = String(v.dropFirst(1)) }
        return v
    }

    private func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        SemVer.compare(a, b)
    }
}

// ============================================================
// MARK: - Firmware Manager
// ============================================================

/// Mehrstufige Phase der Firmware-Aktualisierung. Zeigt an, wo genau im
/// Download→Flash→Reboot-Ablauf wir gerade stehen. Das Settings-Fenster rendert
/// das zugehörige Label unter der ProgressBar (v1.12.0).
enum FirmwareFlashPhase {
    case idle
    case downloading        // GitHub-Release wird gezogen
    case connecting         // esptool-Handshake mit ESP32
    case erasing            // Flashspeicher löschen
    case writing            // Write mit Prozentangabe
    case verifying          // Hash-Verify
    case rebooting          // Reset nach Flash
    case done               // Erfolgreich, Firmware aktiv
    case failed             // Abbruch

    /// Deutsches, nutzersichtbares Label unter der ProgressBar.
    func label(percent: Int? = nil, version: String? = nil) -> String {
        switch self {
        case .idle:        return ""
        case .downloading: return L("flash.step.download")
        case .connecting:  return L("flash.step.connect")
        case .erasing:     return L("flash.step.erase")
        case .writing:
            if let p = percent { return "Firmware wird geschrieben … \(p) %" }
            return L("flash.step.write")
        case .verifying:   return L("flash.step.verify")
        case .rebooting:   return "Neustart …"
        case .done:
            if let v = version { return "Fertig. Firmware \(v) aktiv." }
            return "Fertig."
        case .failed:      return "Abgebrochen."
        }
    }
}

class FirmwareManager {
    static let shared = FirmwareManager()

    var latestRelease: GitHubRelease?
    var downloadedBinPath: String?
    var isDownloading = false
    var isFlashing = false
    var flashingLocalImage = false
    /// Laeuft gerade die Chip-Erkennung vor dem Flash-Dialog?
    var isDetectingChip = false
    var downloadProgress: Double = 0
    var flashProgress: String = ""
    /// Aktuelle Phase — wird vom Settings-Fenster live gelesen.
    var flashPhase: FirmwareFlashPhase = .idle
    /// Prozent innerhalb der Write-Phase (nur relevant wenn `.writing`).
    var flashWritePercent: Int = 0
    var lastFlashErrorSummary: String?
    var lastFlashErrorDetail: String?
    var lastFlashPort: String?
    var lastFlashVariant: String?
    var lastFlashAt: Date?
    var onUpdate: (() -> Void)?
    private let releaseFetcher = ReleaseFetcher(logPrefix: "Firmware")

    private var firmwareDir: String {
        let appSupport = NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true).first!
        return (appSupport as NSString).appendingPathComponent("AI Monitor/firmware")
    }

    var missingExpectedAssetNames: [String] {
        guard let release = latestRelease else { return [] }
        let available = Set(release.assets.map { $0.name })
        return kRequiredFirmwareVariants.compactMap { kFirmwareAssetByDisplay[$0] }.filter { !available.contains($0) }
    }

    /// Liegt im aktuellen Release ein Image für diese Variante? Für das S3-Board
    /// erst ab 2.19.0.
    func releaseHasAsset(for variant: String) -> Bool {
        guard let release = latestRelease, let name = kFirmwareAssetByDisplay[variant] else { return false }
        return release.assets.contains { $0.name == name }
    }

    var hasExpectedReleaseAssets: Bool {
        guard latestRelease != nil else { return false }
        return missingExpectedAssetNames.isEmpty
    }

    func localBinPath(for version: String) -> String {
        return localBinPath(for: version, variant: kDisplayVariantDefault)
    }

    /// Variantenspezifischer Cache-Pfad pro Release-Tag. Ab v1.15.0: die App
    /// laed beide Varianten unterschiedlich ab, damit ein Umschalten im
    /// Flash-Dialog keinen erneuten Download von 0 erzwingt.
    func localBinPath(for version: String, variant: String) -> String {
        let assetName = kFirmwareAssetByDisplay[variant] ?? kFirmwareAssetName
        // Dateiname: z. B. "ai-monitor-v2.10.1.bin" oder
        // "ai-monitor-st7789-v2.10.1.bin". Base ohne `.bin`-Suffix.
        let base: String = {
            if assetName.hasSuffix(".bin") {
                return String(assetName.dropLast(4))
            }
            return assetName
        }()
        return (firmwareDir as NSString).appendingPathComponent("\(base)-\(version).bin")
    }

    /// Prueft, ob das Cache-File fuer (version, variant) lokal liegt und setzt
    /// `downloadedBinPath` entsprechend. Wird nach jedem Variant-Switch im
    /// Flash-Dialog aufgerufen. Liefert `true` wenn bereits heruntergeladen.
    @discardableResult
    func checkCachedBin(version: String, variant: String) -> Bool {
        let path = localBinPath(for: version, variant: variant)
        if FileManager.default.fileExists(atPath: path) {
            downloadedBinPath = path
            return true
        }
        return false
    }

    /// Findet das Flash-Werkzeug.
    ///
    /// Bevorzugt wird das mitgelieferte esptool-Binary: es braucht kein Python
    /// und passt zur laufenden Architektur. `#if arch` wird pro Slice des
    /// Universal Binary ausgewertet, der arm64-Slice greift also zu
    /// `esptool-arm64`, der x86_64-Slice zu `esptool-x86_64`.
    ///
    /// Die Python-Pfade bleiben als Rueckfallebene fuer Installationen ohne
    /// gebundeltes Binary (z. B. selbst gebaute Debug-Builds).
    func resolveEsptool() -> (launchPath: String, mode: String)? {
        #if arch(arm64)
        let bundledName = "esptool-arm64"
        #else
        let bundledName = "esptool-x86_64"
        #endif
        if let resourcePath = Bundle.main.resourcePath {
            let toolDir = (resourcePath as NSString).appendingPathComponent("esptool-bin")
            let binary = (toolDir as NSString).appendingPathComponent(bundledName)
            if FileManager.default.isExecutableFile(atPath: binary) {
                return (launchPath: binary, mode: "binary")
            }
        }
        guard let python = findPython3() else { return nil }
        let platformioScript = NSString("~/.platformio/packages/tool-esptoolpy/esptool.py").expandingTildeInPath
        if FileManager.default.fileExists(atPath: platformioScript) {
            return (launchPath: python, mode: "platformio:\(platformioScript)")
        }
        let checkProcess = Process()
        checkProcess.executableURL = URL(fileURLWithPath: python)
        checkProcess.arguments = ["-m", "esptool", "version"]
        checkProcess.standardOutput = Pipe()
        checkProcess.standardError = Pipe()
        do {
            try checkProcess.run(); checkProcess.waitUntilExit()
            if checkProcess.terminationStatus == 0 { return (launchPath: python, mode: "module") }
        } catch {}
        return nil
    }

    /// Setzt Programm und Argumente fuer den jeweiligen esptool-Modus.
    private func configure(_ process: Process,
                           tool: (launchPath: String, mode: String),
                           esptoolArgs: [String]) {
        process.executableURL = URL(fileURLWithPath: tool.launchPath)
        switch tool.mode {
        case "binary":
            // Eigenstaendiges esptool — kein Python, keine PYTHONPATH-Akrobatik.
            process.arguments = esptoolArgs
        case "module":
            process.arguments = ["-m", "esptool"] + esptoolArgs
        default:
            if tool.mode.hasPrefix("platformio:") {
                let scriptPath = String(tool.mode.dropFirst("platformio:".count))
                process.arguments = [scriptPath] + esptoolArgs
            }
        }
    }

    /// Liest ueber esptool aus, welcher Chip am Port haengt, und startet ihn
    /// danach neu. Das trennt das S3-Board von den CYDs. ILI9341 und ST7789
    /// unterscheidet es nicht: beide CYDs tragen denselben ESP32.
    /// `nil`, wenn kein Werkzeug da ist, das Board nicht antwortet oder ein
    /// anderer Chip dranhaengt. Der Aufrufer muss den Port vorher freigeben.
    func detectChip(port: String, completion: @escaping (FirmwareChip?) -> Void) {
        guard let tool = resolveEsptool() else { completion(nil); return }
        isDetectingChip = true
        DispatchQueue.main.async { self.onUpdate?() }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let process = Process()
            let pipe = Pipe()
            // `chip_id` statt `chip-id`: esptool 5 nimmt beide Schreibweisen,
            // das esptool.py aus PlatformIO (Version 4) nur diese.
            self.configure(process, tool: tool,
                           esptoolArgs: ["--port", port, "--baud", "115200", "chip_id"])
            process.standardOutput = pipe
            process.standardError = pipe
            var output = ""
            do {
                try process.run()
                // Haengt der Port, bricht der Timer esptool nach 20 s ab.
                let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timeout)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timeout.cancel()
                output = String(data: data, encoding: .utf8) ?? ""
            } catch {
                NSLog("[Firmware] Chip-Erkennung nicht gestartet: %@", error.localizedDescription)
            }
            let chip = process.terminationReason == .exit && process.terminationStatus == 0
                ? detectedFirmwareChip(fromEsptoolOutput: output) : nil
            NSLog("[Firmware] Chip-Erkennung auf %@: %@", port, chip?.esptoolName ?? "unbekannt")
            DispatchQueue.main.async {
                self.isDetectingChip = false
                self.onUpdate?()
                completion(chip)
            }
        }
    }

    private func findPython3() -> String? {
        let candidates = ["/usr/local/bin/python3", "/opt/homebrew/bin/python3", "/usr/bin/python3"]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    func checkForUpdate(completion: @escaping (Bool) -> Void) {
        releaseFetcher.check(handle: { [weak self] releases in
            guard let self = self, let releases = releases else { return false }
            guard let release = self.selectFirmwareRelease(from: releases) else {
                Settings.shared.lastFirmwareCheck = Date()
                DispatchQueue.main.async { self.onUpdate?() }
                return false
            }
            self.latestRelease = release
            Settings.shared.lastFirmwareCheck = Date()
            let missingAssets = self.missingExpectedAssetNames
            if !missingAssets.isEmpty {
                NSLog("[Firmware] Release %@ missing expected assets: %@",
                      release.tag_name, missingAssets.joined(separator: ", "))
            }
            let installed = Settings.shared.installedFirmwareVersion ?? "unbekannt"
            let hasUpdate = (self.firmwareVersionTag(from: release.tag_name) != self.firmwareVersionTag(from: installed))
            let binPath = self.localBinPath(for: release.tag_name)
            if FileManager.default.fileExists(atPath: binPath) { self.downloadedBinPath = binPath }
            DispatchQueue.main.async { self.onUpdate?() }
            return hasUpdate
        }, completion: completion)
    }

    private func selectFirmwareRelease(from releases: [GitHubRelease]) -> GitHubRelease? {
        let stableReleases = releases.filter {
            $0.tag_name.hasPrefix("v") && !$0.tag_name.hasPrefix("app-") && !$0.prerelease
        }
        let betaReleases = releases.filter {
            $0.tag_name.hasPrefix("fw-beta-v") && $0.prerelease
        }

        switch Settings.shared.updateChannel {
        case .stable:
            return newestFirmwareRelease(from: stableReleases)
        case .beta:
            return newestFirmwareRelease(from: betaReleases) ?? newestFirmwareRelease(from: stableReleases)
        }
    }

    private func firmwareVersionTag(from releaseTag: String) -> String {
        if releaseTag.hasPrefix("fw-beta-") {
            return String(releaseTag.dropFirst("fw-beta-".count))
        }
        return releaseTag
    }

    private func newestFirmwareRelease(from releases: [GitHubRelease]) -> GitHubRelease? {
        releases.max {
            compareFirmwareVersions(firmwareVersionTag(from: $0.tag_name), firmwareVersionTag(from: $1.tag_name)) == .orderedAscending
        }
    }

    private func compareFirmwareVersions(_ a: String, _ b: String) -> ComparisonResult {
        SemVer.compare(a, b)
    }

    func downloadFirmware(completion: @escaping (Bool, String?) -> Void) {
        // Legacy-Aufruf: Default-Variante (ILI9341). Ab v1.15.0 laeuft der
        // Flash-Dialog ueber `downloadFirmware(variant:)`, der Pfad hier
        // bleibt kompatibel.
        downloadFirmware(variant: kDisplayVariantDefault, completion: completion)
    }

    /// Variantenspezifischer Download. Zieht das passende Release-Asset
    /// laut `kFirmwareAssetByDisplay` und cached per-Variant.
    /// Fallback: wenn das variantenspezifische Asset nicht im Release liegt
    /// (z. B. alte Releases < v2.10.0), ziehen wir `kFirmwareAssetName` —
    /// dann aber als Hinweis im `completion`-Text, damit der Dialog den
    /// User warnen kann.
    func downloadFirmware(variant: String, completion: @escaping (Bool, String?) -> Void) {
        guard let release = latestRelease else { completion(false, L("release.none.title")); return }
        let requestedAsset = kFirmwareAssetByDisplay[variant] ?? kFirmwareAssetName
        // Der Rückgriff auf das ILI9341-Image gilt nur für die CYD-Varianten —
        // auf dem S3 liefe ein ESP32-Image nicht.
        let fallbackAllowed = firmwareChip(for: variant).esptoolName == kFirmwareChipESP32.esptoolName
        let asset: GitHubAsset? = release.assets.first(where: { $0.name == requestedAsset })
            ?? (fallbackAllowed ? release.assets.first(where: { $0.name == kFirmwareAssetName }) : nil)
        guard let asset = asset else {
            completion(false, "Kein \(requestedAsset) im Release \(release.tag_name)"); return
        }
        guard let url = URL(string: asset.browser_download_url) else {
            completion(false, "Invalid download URL"); return
        }
        do {
            try FileManager.default.createDirectory(atPath: firmwareDir, withIntermediateDirectories: true)
        } catch {
            completion(false, "Cannot create firmware directory: \(error.localizedDescription)"); return
        }
        let destPath = localBinPath(for: release.tag_name, variant: variant)
        if FileManager.default.fileExists(atPath: destPath) {
            downloadedBinPath = destPath
            completion(true, nil); return
        }
        isDownloading = true
        downloadProgress = 0
        // v1.12.0: Phase-Label im UI setzen, damit der User den GitHub-Download
        // klar von Connect/Erase/Write trennen kann.
        setPhase(.downloading)
        DispatchQueue.main.async { self.onUpdate?() }
        let task = URLSession.shared.downloadTask(with: url) { [weak self] tempURL, _, error in
            guard let self = self else { return }
            self.isDownloading = false
            if let error = error {
                DispatchQueue.main.async { self.onUpdate?() }
                completion(false, error.localizedDescription); return
            }
            guard let tempURL = tempURL else {
                DispatchQueue.main.async { self.onUpdate?() }
                completion(false, L("download.failed")); return
            }
            do {
                if FileManager.default.fileExists(atPath: destPath) { try FileManager.default.removeItem(atPath: destPath) }
                try FileManager.default.moveItem(at: tempURL, to: URL(fileURLWithPath: destPath))
                self.downloadedBinPath = destPath
                self.downloadProgress = 1.0
                // Download fertig — Phase zurücksetzen, damit der anschließende
                // Flash-Start mit `.connecting` beginnt.
                DispatchQueue.main.async {
                    self.flashPhase = .idle
                    self.flashProgress = ""
                    self.onUpdate?()
                }
                completion(true, nil)
            } catch {
                DispatchQueue.main.async {
                    self.flashPhase = .idle
                    self.flashProgress = ""
                    self.onUpdate?()
                }
                completion(false, error.localizedDescription)
            }
        }
        task.resume()
    }

    /// Setzt Phase + Label und triggert UI-Refresh. Muss vom Main-Thread aus
    /// konsistent sein, daher immer via DispatchQueue.main.async.
    private func setPhase(_ phase: FirmwareFlashPhase, percent: Int? = nil) {
        DispatchQueue.main.async {
            self.flashPhase = phase
            if case .writing = phase, let p = percent { self.flashWritePercent = p }
            self.flashProgress = phase.label(
                percent: percent,
                version: self.flashingLocalImage ? nil : self.latestRelease?.tag_name
            )
            self.onUpdate?()
        }
    }

    func flashFirmware(port: String, variant: String, localPath: String? = nil, completion: @escaping (Bool, String) -> Void) {
        guard let binPath = localPath ?? downloadedBinPath else {
            completion(false, recordFlashFailure(L("flash.err.nofile"))); return
        }
        let url = URL(fileURLWithPath: binPath)
        let image = inspectFirmwareImage(at: url)
        if var message = localFirmwareImageError(image, at: url, variant: variant) {
            if localPath == nil && image != .unreadable {
                try? FileManager.default.removeItem(atPath: binPath)
                downloadedBinPath = nil
                message = L("flash.release.corrupt")
            }
            recordFlashFailure(message)
            completion(false, message); return
        }
        let chip = firmwareChip(for: variant)
        guard let tool = resolveEsptool() else {
            completion(false, recordFlashFailure(L("flash.err.notool"))); return
        }
        flashingLocalImage = localPath != nil
        isFlashing = true
        setPhase(.connecting)
        usleep(500_000)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            let process = Process()
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            let esptoolArgs = [
                "--chip", chip.esptoolName,
                "--port", port,
                "--baud", "\(kFlashBaudRate)",
                "write_flash", "0x0", binPath
            ]
            self.configure(process, tool: tool, esptoolArgs: esptoolArgs)
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            var outputText = ""
            var lineBuffer = ""
            outputPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard let str = String(data: data, encoding: .utf8), !str.isEmpty else { return }
                outputText += str
                // Phase-Erkennung anhand von esptool-Output-Markern. esptool
                // schreibt Statuszeilen unmittelbar vor dem jeweiligen Block —
                // das reicht als Trigger für den Phase-Wechsel.
                let lower = str.lowercased()
                if lower.contains("connecting") {
                    self.setPhase(.connecting)
                }
                if lower.contains("erasing flash") || lower.contains("erase") {
                    self.setPhase(.erasing)
                }
                if lower.contains("writing at") || lower.contains("wrote") {
                    // Wir sind in der Write-Phase; konkreter Prozentwert kommt
                    // über das Regex unten.
                    if case .writing = self.flashPhase {} else {
                        self.setPhase(.writing, percent: 0)
                    }
                }
                // Prozentwert nur aus vollständigen Zeilen lesen: ein Lesevorgang
                // kann mitten in einer Zeile enden.
                lineBuffer += str
                let lines = lineBuffer.components(separatedBy: CharacterSet(charactersIn: "\r\n"))
                lineBuffer = lines.last ?? ""
                if let p = lines.dropLast().compactMap(esptoolWritePercent).last {
                    self.setPhase(.writing, percent: p)
                }
                if lower.contains("verifying") || lower.contains("hash of data verified") {
                    self.setPhase(.verifying)
                }
                if lower.contains("hard resetting") || lower.contains("soft reset") || lower.contains("resetting") {
                    self.setPhase(.rebooting)
                }
            }
            var errorText = ""
            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if let str = String(data: data, encoding: .utf8), !str.isEmpty { errorText += str }
            }
            do {
                try process.run()
                process.waitUntilExit()
                outputPipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil
                let exitCode = process.terminationStatus
                if exitCode == 0 {
                    if localPath != nil {
                        Settings.shared.installedFirmwareVersion = nil
                    } else if let release = self.latestRelease {
                        Settings.shared.installedFirmwareVersion = self.firmwareVersionTag(from: release.tag_name)
                    }
                    self.setPhase(.done)
                    DispatchQueue.main.async {
                        self.isFlashing = false
                        self.onUpdate?()
                    }
                    completion(true, L("flash.ok.info"))
                } else {
                    self.setPhase(.failed)
                    DispatchQueue.main.async {
                        self.isFlashing = false
                        self.flashProgress = ""
                        self.flashPhase = .idle
                        self.onUpdate?()
                    }
                    let shortError = errorText.isEmpty ? "esptool Exit-Code \(exitCode)" :
                        (errorText.components(separatedBy: "\n").last(where: { !$0.isEmpty }) ?? errorText)
                    completion(false, self.recordFlashFailure(shortError))
                }
            } catch {
                self.setPhase(.failed)
                DispatchQueue.main.async {
                    self.isFlashing = false
                    self.flashProgress = ""
                    self.flashPhase = .idle
                    self.onUpdate?()
                }
                completion(false, self.recordFlashFailure("esptool konnte nicht gestartet werden: \(error.localizedDescription)"))
            }
        }
    }

    var hasUpdate: Bool {
        guard let release = latestRelease else { return false }
        // Nach einem lokalen Flash bleibt diese Markierung bis zum nächsten Flash gesetzt.
        // Ohne gemeldete Geräteversion darf deshalb kein Release-Update angeboten werden.
        guard let installed = Settings.shared.installedFirmwareVersion else { return !flashingLocalImage }
        // Siehe AppUpdateManager.hasUpdate: `!=` bot Downgrades als Updates an.
        // Ein Downgrade setzt zusaetzlich die Geraete-Einstellungen zurueck.
        return compareFirmwareVersions(firmwareVersionTag(from: installed),
                                       firmwareVersionTag(from: release.tag_name)) == .orderedAscending
    }

    var installedVersionDisplay: String { Settings.shared.installedFirmwareVersion ?? "unbekannt" }
    var latestVersionDisplay: String {
        guard let release = latestRelease else { return "?" }
        return firmwareVersionTag(from: release.tag_name)
    }

    /// Erkennt die Firmware des aktuellen Release ihr Panel selbst?
    var releaseDetectsPanel: Bool {
        guard let latest = latestFirmwareVersionTag else { return false }
        return SemVer.compare(latest, kFirmwarePanelDetectionMinVersion) != .orderedAscending
    }

    var latestFirmwareVersionTag: String? {
        guard let release = latestRelease else { return nil }
        return firmwareVersionTag(from: release.tag_name)
    }

    func isFirmwareVersionOutdated(_ installedVersion: String?) -> Bool {
        guard let installedVersion = installedVersion,
              let latest = latestFirmwareVersionTag else { return false }
        return compareFirmwareVersions(firmwareVersionTag(from: installedVersion), latest) == .orderedAscending
    }

    func canFlash(serialConnected: Bool) -> Bool {
        return !isFlashing && !isDownloading && serialConnected && downloadedBinPath != nil
    }

    func beginFlashAttempt(port: String, variant: String) {
        lastFlashPort = port
        lastFlashVariant = variant
        lastFlashAt = Date()
        lastFlashErrorSummary = nil
        lastFlashErrorDetail = nil
    }

    @discardableResult
    func recordFlashFailure(_ rawMessage: String) -> String {
        let classified = classifyFlashError(rawMessage)
        lastFlashErrorSummary = classified.summary
        lastFlashErrorDetail = classified.detail
        lastFlashAt = Date()
        return "\(classified.summary)\n\n\(classified.detail)"
    }

    private func classifyFlashError(_ rawMessage: String) -> (summary: String, detail: String) {
        let lower = rawMessage.lowercased()
        if rawMessage == L("flash.local.format") || rawMessage == L("flash.release.corrupt") {
            return (L("flash.failed.title"), rawMessage)
        }
        if lower.contains("no serial data received") ||
            lower.contains("failed to connect") ||
            lower.contains("timed out waiting for packet") ||
            lower.contains("invalid head of packet") {
            return (
                L("flash.err.nobootmode"),
                L("flash.err.bootmode.detail")
            )
        }
        if lower.contains("resource busy") || lower.contains("device busy") ||
            lower.contains("could not open") || lower.contains("permission denied") {
            return (
                L("flash.err.busy"),
                L("flash.err.busy.fix")
            )
        }
        if lower.contains("no such file") || lower.contains("keine firmware-datei") ||
            lower.contains("not found") || lower.contains("kein ") {
            return (
                L("flash.err.nofile.title"),
                L("flash.err.nofile.detail")
            )
        }
        if lower.contains("exit-code") || lower.contains("fatal error") || lower.contains("write_flash") {
            return (
                L("flash.err.aborted"),
                L("flash.err.aborted.detail")
            )
        }
        // Achtung: `lower` ist kleingeschrieben, L() nicht — die uebersetzte
        // Meldung muss vor dem Vergleich ebenfalls kleingeschrieben werden.
        // "esptool" faengt zusaetzlich die englischen Originalausgaben ab und
        // bleibt stabil, wenn sich eine Uebersetzung aendert.
        if lower.contains(L("flash.err.notool").lowercased()) || lower.contains("esptool") ||
            lower.contains("could not be started") || lower.contains("konnte nicht gestartet") {
            return (
                L("flash.err.toolstart"),
                L("flash.err.toolstart.detail")
            )
        }
        return (
            L("flash.err.incomplete"),
            "\(rawMessage)\n\nDu kannst denselben Flash erneut versuchen oder die andere Display-Variante wählen."
        )
    }
}

// ============================================================
// MARK: - Serial Port Manager
// ============================================================

/// Ab v1.14.2: Expliziter Lebenszyklus der USB-Serial-Verbindung. Ersetzt das
/// implizite „verbunden == antwortet" der Vorgaenger. Wichtig fuer Geraete mit
/// Fremd-Firmware (z. B. Hersteller-Vorschau-FW auf CYD), die zwar den
/// USB-CDC-Port oeffnen, aber auf `get_info` nicht antworten — fuer die
/// Display-Settings/Profil-Zuordnung liefen sonst cache-basierte Fehlwerte.
///
/// Transitions:
///   disconnected → probing           (Port geoeffnet, `get_info` gesendet)
///   probing      → connected         (parsebare info-Response, ggf. mit MAC)
///   probing      → foreignFirmware   (5s-Timeout oder unparsebare Antwort)
///   foreignFirmware → connected      (seltene Spaet-Response waehrend
///                                     weiterhin offener Session)
///   *            → disconnected      (Port verschwunden / disconnect())
enum DeviceConnectionState {
    case disconnected
    case probing
    case connected
    case foreignFirmware
}

struct SerialFrameReceipt {
    let frameId: Int
    let type: String
    let date: Date
    let message: String?
    let bytes: Int?
    let schemaVersion: Int?
}

class SerialPortManager {
    private var fileDescriptor: Int32 = -1
    private(set) var connectedPort: String?
    /// Port, dessen letzter Öffnungsversuch mit EBUSY scheiterte (ein anderer
    /// Prozess hält ihn exklusiv, siehe `TIOCEXCL` in `connect(to:)`). Nur
    /// Anzeige-Zustand: der Scan-Timer versucht es beim nächsten Tick erneut.
    private(set) var busyPort: String?
    private var scanTimer: Timer?
    private var lastDisconnectAt: Date?
    private let ioLock = NSLock()
    // Nach einem Firmware-Reboot (Legacy-Pfad) dauerte das Wiederherstellen der
    // USB-CDC-Schnittstelle ~2-3 s. Frueher: 5 s Blockwindow = spuerbarer Delay.
    // v1.9.0: auf 1 s reduziert, da v2.8.0-Firmware orientation/theme ohne Reboot
    // handhabt und reale Reconnects nur nach Flash oder Hard-Reset auftreten.
    private let kReconnectBlockWindow: TimeInterval = 1
    /// Hartes Response-Deadline fuer `get_info` nach Connect. Bei Fremd-FW
    /// (keine AI-Monitor-Firmware) bleibt die UART stumm — wir muessen den
    /// Probe abbrechen, um nicht mit Cache-Werten fremde Geraete zu
    /// ueberschreiben. 5 s deckt auch langsamere CYD-Klone ab.
    private let kGetInfoTimeout: TimeInterval = 5
    var onConnect: (() -> Void)?
    /// Ab v1.30.0: Das Geraet meldet einen Fensterwechsel per Touch als
    /// `view_state`-Zeile, ohne dass wir gefragt haben. Wird auf dem
    /// Main-Thread aufgerufen.
    var onViewState: (([String: Any]) -> Void)?
    /// Angefangene Zeile aus `drainInput()`, damit ein Ereignis, das genau
    /// waehrend des Leerens ankommt, nicht zerschnitten verloren geht.
    private var unsolicitedLine = [UInt8]()
    var deviceFirmwareVersion: String?
    var deviceSerialTransport: String?
    var deviceMaxFrameBytes: Int?
    private(set) var deviceSkins: Set<DisplaySkin> = []
    fileprivate(set) var activeSkin: DisplaySkin?
    var deviceSceneProtocol: Int?
    var deviceStandaloneProtocol: Int?
    /// Vom Geraet ausgelesener Display-Controller (`panel`, ab FW 2.23.0).
    /// Anders als `display` beschreibt er die Hardware, nicht die Firmware.
    var devicePanel: String?
    private(set) var reportedDisplayVariant: String?
    private(set) var lastFrameReceipt: SerialFrameReceipt?
    private(set) var lastConfirmedFrameReceipt: SerialFrameReceipt?

    /// Ab v1.14.2: Lebenszyklus-Status der aktuellen Verbindung. Die UI (und
    /// alle `set_*`-Sends) muessen hier draufhoeren, nicht nur auf `isConnected`.
    private(set) var state: DeviceConnectionState = .disconnected
    private(set) var connectionGeneration = 0
    /// Ab v1.28.4: Lesefehler auf dem offenen Port (Geraet hat sich kurz
    /// abgemeldet, z. B. Spannungseinbruch beim ersten Start nach einem
    /// Flash). Taucht der Port unter demselben Namen wieder auf, sieht
    /// `scanForPort()` das an der Existenz des Pfads nicht, deshalb dieses Flag.
    private var portLost = false
    private let framedTransportName = "aim1"
    private let framedTransportFirmwareVersion = "2.12.3"

    /// `true` nur, wenn eine vollstaendige `get_info`-Handshake lief und das
    /// Geraet als AI-Monitor-Firmware identifiziert wurde. Ersatz fuer
    /// alle Push-Gates, die frueher auf `isConnected` standen.
    var isReadyForCommands: Bool { state == .connected }

    var isConnected: Bool { fileDescriptor >= 0 }

    private func compareSemanticVersion(_ a: String, _ b: String) -> ComparisonResult {
        SemVer.compare(a, b)
    }

    private func supportsFramedJSONTransport() -> Bool {
        if deviceSerialTransport == framedTransportName { return true }
        guard let version = deviceFirmwareVersion else { return false }
        return compareSemanticVersion(version, framedTransportFirmwareVersion) != .orderedAscending
    }

    private func encodeJSONForTransport(_ jsonString: String, frameId: Int?) -> Data? {
        guard let payload = jsonString.data(using: .utf8) else { return nil }
        if supportsFramedJSONTransport() {
            if let maxFrameBytes = deviceMaxFrameBytes, payload.count > maxFrameBytes {
                NSLog("[Serial] Payload too large for framed transport (%d > %d bytes)",
                      payload.count, maxFrameBytes)
                return nil
            }
            let header = "AIM1 \(payload.count) \(frameId ?? -1)\n"
            guard var data = header.data(using: .utf8) else { return nil }
            data.append(payload)
            data.append(0x0A)
            return data
        }
        return (jsonString + "\n").data(using: .utf8)
    }

    private func writeAllLocked(_ data: Data) -> Int {
        guard fileDescriptor >= 0 else { return -1 }
        var total = 0
        let result = data.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return -1 }
            while total < rawBuffer.count {
                let written = Darwin.write(fileDescriptor,
                                           base.advanced(by: total),
                                           rawBuffer.count - total)
                if written < 0 { return -1 }
                if written == 0 { return total }
                total += written
            }
            return total
        }
        return result
    }

    func startScanning() {
        scanTimer = Timer.scheduledTimer(withTimeInterval: kSerialScanInterval, repeats: true) { [weak self] _ in
            self?.scanForPort()
        }
        scanForPort()
    }

    func stopScanning() {
        scanTimer?.invalidate()
        scanTimer = nil
        disconnect()
    }

    /// Liste aller aktuell am System anliegenden USB-Serial-Ports.
    func availablePortPaths() -> [String] {
        let devPath = "/dev"
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: devPath) else { return [] }
        return files.filter { $0.hasPrefix("cu.usbserial-") }.map { "\(devPath)/\($0)" }.sorted()
    }

    /// Wird vom SettingsWindow aufgerufen, wenn der User den Port-Popup ändert.
    /// Trennt aktuelle Verbindung sauber und triggert einen Rescan.
    func requestReconnect() {
        disconnect()
        scanForPort()
    }

    func scanForPort() {
        if let port = connectedPort {
            if !FileManager.default.fileExists(atPath: port) {
                NSLog("[Serial] Port %@ disappeared, reconnecting...", port)
                disconnect()
            } else if portLost {
                NSLog("[Serial] Port %@ lost (read error), reconnecting...", port)
                disconnect()
            } else {
                return
            }
        }
        let available = availablePortPaths()
        guard !available.isEmpty else { return }
        let candidate: String
        if let manual = Settings.shared.manualPortPath, available.contains(manual) {
            candidate = manual
        } else {
            candidate = available.first!
        }
        if let lastDisc = lastDisconnectAt {
            let elapsed = Date().timeIntervalSince(lastDisc)
            if elapsed < kReconnectBlockWindow {
                NSLog("[Serial] Reconnect blocked — last disconnect %.1fs ago", elapsed)
                return
            }
        }
        connect(to: candidate)
    }

    private func connect(to port: String) {
        NSLog("[Serial] Connecting to %@...", port)
        let fd = Darwin.open(port, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == EBUSY {
                // Ein anderer Prozess hält den Port exklusiv (z.B. esptool oder
                // die Windows-Companion-App im Dev-Modus). Kein Dauerfehler:
                // `connectedPort` bleibt nil, der Scan-Timer probiert es beim
                // nächsten Tick wieder. Nur beim ersten Treffer loggen, sonst
                // füllt der 3-s-Scan das Log.
                if busyPort != port {
                    NSLog("[Serial] Port %@ is busy (EBUSY) — held by another process, retrying on next scan", port)
                    busyPort = port
                }
                return
            }
            busyPort = nil
            NSLog("[Serial] Failed to open %@: errno %d", port, err)
            return
        }

        // Exklusives Lock: Ohne TIOCEXCL kann ein zweiter Prozess denselben
        // /dev/cu.* gleichzeitig öffnen und ebenfalls Frames ans Gerät schreiben
        // (beobachtet mit der Windows-Companion-App im Dev-Modus). Mit dem Lock
        // scheitern weitere open()-Aufrufe mit EBUSY. close() gibt das Lock
        // wieder frei, ein TIOCNXCL vor dem Schließen ist daher nicht nötig —
        // der Flash-Pfad ruft `stopScanning()`/`disconnect()` auf, bevor
        // esptool den Port selbst öffnet.
        if ioctl(fd, TIOCEXCL) != 0 {
            NSLog("[Serial] TIOCEXCL on %@ failed: errno %d (continuing without exclusive lock)", port, errno)
        }
        busyPort = nil

        var options = termios()
        tcgetattr(fd, &options)
        cfsetispeed(&options, kSerialBaudRate)
        cfsetospeed(&options, kSerialBaudRate)
        options.c_cflag &= ~tcflag_t(PARENB)
        options.c_cflag &= ~tcflag_t(CSTOPB)
        options.c_cflag &= ~tcflag_t(CSIZE)
        options.c_cflag |= tcflag_t(CS8)
        options.c_cflag &= ~tcflag_t(CRTSCTS)
        options.c_cflag |= tcflag_t(CLOCAL)
        options.c_lflag &= ~tcflag_t(ICANON | ECHO | ECHOE | ISIG)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        options.c_oflag &= ~tcflag_t(OPOST)
        tcsetattr(fd, TCSANOW, &options)
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)

        ioLock.lock()
        fileDescriptor = fd
        connectedPort = port
        portLost = false
        state = .probing
        ioLock.unlock()
        NSLog("[Serial] Connected to %@ at 115200 baud (state=probing)", port)

        let newline: [UInt8] = [0x0A]
        newline.withUnsafeBufferPointer { buf in _ = Darwin.write(fd, buf.baseAddress!, 1) }
        usleep(200_000)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self, self.fileDescriptor >= 0 else { return }
            self.drainInput()
            let writeResult = self.sendGetInfo()
            NSLog("[Serial] Sent get_info (%d bytes)", writeResult)
            var handled = false
            if writeResult > 0 {
                // Hartes Gesamt-Timeout `kGetInfoTimeout`. readLine() nutzt
                // intern ein eigenes Deadline-Fenster; wir begrenzen die Summe.
                // Ab v1.28.4: get_info jede Sekunde wiederholen. Direkt nach
                // einem Flash bootet das Board langsamer (Einstellungen neu
                // angelegt); eine einzelne, zu frueh gesendete Anfrage ging
                // verloren und die App meldete „keine AI-Monitor-Firmware".
                let probeDeadline = Date().addingTimeInterval(self.kGetInfoTimeout)
                var lastGetInfo = Date()
                while Date() < probeDeadline && self.fileDescriptor >= 0 {
                    let remaining = probeDeadline.timeIntervalSinceNow
                    if remaining <= 0 { break }
                    if Date().timeIntervalSince(lastGetInfo) >= self.kGetInfoRetryInterval {
                        _ = self.sendGetInfo()
                        lastGetInfo = Date()
                    }
                    guard let line = self.readLine(timeout: min(remaining, self.kGetInfoRetryInterval)) else { continue }
                    NSLog("[Serial] read: %@", line)
                    guard line.hasPrefix("{") else { continue }
                    guard let jsonData = line.data(using: .utf8),
                          let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                          let type = json["type"] as? String, type == "info",
                          let version = json["version"] as? String else {
                        continue
                    }
                    self.deviceFirmwareVersion = version
                    self.deviceSerialTransport = (json["serialTransport"] as? String)?
                        .lowercased()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    self.deviceMaxFrameBytes = json["maxFrameBytes"] as? Int
                    self.deviceSceneProtocol = json["sceneProtocol"] as? Int
                    self.deviceStandaloneProtocol = json["standaloneProtocol"] as? Int
                    self.readSkins(in: json)
                    self.devicePanel = Self.reportedPanel(in: json)
                    Settings.shared.installedFirmwareVersion = "v\(version)"
                    NSLog("[Serial] ESP32 firmware: v%@ (state=connected)", version)

                    // Ab FW v2.10.0: MAC extrahieren und Per-Device-
                    // Registry-Lookup machen. Alte FW (ohne `mac`):
                    // Pseudo-MAC `kLegacyDeviceMAC` nutzen.
                    let reportedMAC = (json["mac"] as? String)?
                        .lowercased()
                        .trimmingCharacters(in: .whitespaces)
                    let effectiveMAC: String = (reportedMAC?.isEmpty ?? true)
                        ? kLegacyDeviceMAC
                        : reportedMAC!
                    self.state = .connected
                    // Ab FW v2.10.1: `display`-Feld liefert die
                    // Board-Variante (ili9341|st7789). Wird ins Profil
                    // uebernommen, damit der Flash-Dialog die Variante
                    // beim naechsten Flash korrekt vorwaehlt.
                    let reportedDisplay = (json["display"] as? String)?
                        .lowercased()
                        .trimmingCharacters(in: .whitespaces)
                    self.resolveDeviceProfile(forMAC: effectiveMAC,
                                             reportedBrightness: json["brightness"] as? Int,
                                             reportedDisplay: reportedDisplay,
                                             reportedFirmwareVersion: version)
                    handled = true
                    break
                }
            }

            if !handled && self.fileDescriptor >= 0 {
                // Kein parsebarer info-Response innerhalb `kGetInfoTimeout`
                // erhalten → Fremd-Firmware. WICHTIG: KEIN
                // resolveDeviceProfile, KEIN currentMAC-Update, KEINE neue
                // Profilanlage, KEIN Legacy-Migrate. Der letzte bekannte
                // aktive DeviceProfile-Kontext (currentMAC) bleibt
                // unveraendert — aber das SettingsWindow zeigt in diesem
                // State bewusst keine Profil-Werte an (siehe updateDeviceRow
                // / UI-Gates).
                self.state = .foreignFirmware
                NSLog("[Serial] get_info timeout (%.1fs) — treating as foreign firmware", self.kGetInfoTimeout)
                // Grenzfall: Fremd-FW, die spaeter doch antwortet (z. B. der
                // User hat in der Zwischenzeit einen anderen CYD auf AI-
                // Monitor-FW angeschlossen). Wir lauschen noch ein paar
                // Sekunden hintergrundig — wenn ein info-Response kommt,
                // stufen wir auf .connected hoch.
                self.watchForLateInfoResponse()
            }

            DispatchQueue.main.async { self.onConnect?() }
        }
    }

    /// Wird nach `.foreignFirmware` einmal gestartet. Hoert maximal
    /// `kLateResponseWindow` Sekunden auf weiteren Input — falls doch noch
    /// eine `info`-Response reinkommt (User hat zwischendurch flashen
    /// gestartet, oder ein Device bootet spaet), stufen wir auf
    /// `.connected` hoch und loesen onConnect erneut aus.
    private func watchForLateInfoResponse() {
        let kLateResponseWindow: TimeInterval = 8
        let probeFD = self.fileDescriptor
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let deadline = Date().addingTimeInterval(kLateResponseWindow)
            // Ab v1.28.4 weiter nachfragen statt nur zu lauschen: Bis v1.28.3
            // kam eine spaete Antwort nur, wenn die erste Anfrage noch im
            // Puffer lag, und die App blieb bis zum Neustart auf „Fremd-FW".
            var lastGetInfo = Date.distantPast
            while Date() < deadline && self.fileDescriptor == probeFD && self.state == .foreignFirmware {
                let remaining = deadline.timeIntervalSinceNow
                if remaining <= 0 { break }
                if Date().timeIntervalSince(lastGetInfo) >= self.kGetInfoRetryInterval {
                    _ = self.sendGetInfo()
                    lastGetInfo = Date()
                }
                guard let line = self.readLine(timeout: min(remaining, self.kGetInfoRetryInterval)) else { continue }
                guard line.hasPrefix("{") else { continue }
                guard let jsonData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                      let type = json["type"] as? String, type == "info",
                      let version = json["version"] as? String else { continue }
                self.deviceFirmwareVersion = version
                self.deviceSerialTransport = (json["serialTransport"] as? String)?
                    .lowercased()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                self.deviceMaxFrameBytes = json["maxFrameBytes"] as? Int
                self.deviceSceneProtocol = json["sceneProtocol"] as? Int
                self.deviceStandaloneProtocol = json["standaloneProtocol"] as? Int
                self.readSkins(in: json)
                self.devicePanel = Self.reportedPanel(in: json)
                Settings.shared.installedFirmwareVersion = "v\(version)"
                let reportedMAC = (json["mac"] as? String)?
                    .lowercased()
                    .trimmingCharacters(in: .whitespaces)
                let effectiveMAC: String = (reportedMAC?.isEmpty ?? true)
                    ? kLegacyDeviceMAC
                    : reportedMAC!
                self.state = .connected
                NSLog("[Serial] Late info-response received — upgrading foreignFirmware → connected (v%@)", version)
                let reportedDisplay = (json["display"] as? String)?
                    .lowercased()
                    .trimmingCharacters(in: .whitespaces)
                self.resolveDeviceProfile(forMAC: effectiveMAC,
                                         reportedBrightness: json["brightness"] as? Int,
                                         reportedDisplay: reportedDisplay,
                                         reportedFirmwareVersion: version)
                DispatchQueue.main.async { self.onConnect?() }
                return
            }
        }
    }

    private func readSkins(in info: [String: Any]) {
        deviceSkins = Set((info["skins"] as? [String] ?? []).compactMap(DisplaySkin.init(rawValue:)))
        activeSkin = (info["skin"] as? String).flatMap(DisplaySkin.init(rawValue:))
    }

    /// `panel` aus get_info; „unknown" und leere Werte zaehlen als nicht erkannt.
    private static func reportedPanel(in json: [String: Any]) -> String? {
        guard let panel = (json["panel"] as? String)?
            .lowercased()
            .trimmingCharacters(in: .whitespaces),
              !panel.isEmpty, panel != "unknown" else { return nil }
        if let raw = json["panelId"] as? String, !raw.isEmpty {
            NSLog("[Serial] Panel %@ (%@)", panel, raw)
        }
        return panel
    }

    /// Abstand, in dem der Handshake `get_info` wiederholt, bis eine Antwort kommt.
    private let kGetInfoRetryInterval: TimeInterval = 1.0

    /// Schreibt `{"cmd":"get_info"}` im Zeilenmodus; liefert die geschriebenen Bytes.
    @discardableResult
    private func sendGetInfo() -> Int {
        let fd = self.fileDescriptor
        guard fd >= 0, let cmdData = "{\"cmd\":\"get_info\"}\n".data(using: .utf8) else { return -1 }
        return cmdData.withUnsafeBytes { rawBuffer -> Int in
            guard let ptr = rawBuffer.baseAddress else { return -1 }
            return Darwin.write(fd, ptr, rawBuffer.count)
        }
    }

    func disconnect() {
        // A queued standalone command must never follow this descriptor onto
        // another device. Publication, invalidation and command I/O share a lock.
        ioLock.lock()
        defer { ioLock.unlock() }
        // close() hebt das TIOCEXCL-Lock aus `connect(to:)` auf.
        if fileDescriptor >= 0 { Darwin.close(fileDescriptor); fileDescriptor = -1 }
        connectedPort = nil
        busyPort = nil
        deviceFirmwareVersion = nil
        deviceSerialTransport = nil
        deviceMaxFrameBytes = nil
        deviceSceneProtocol = nil
        deviceStandaloneProtocol = nil
        deviceSkins.removeAll()
        activeSkin = nil
        devicePanel = nil
        reportedDisplayVariant = nil
        lastDisconnectAt = Date()
        connectionGeneration &+= 1
        state = .disconnected
    }

    /// Mappt eine per `get_info` gemeldete MAC auf ein `DeviceProfile`. Legt ein
    /// neues Profil an, wenn noch keines existiert. Wenn ein Gerät mit echter
    /// MAC dort ankommt, wo bisher das `kLegacyDeviceMAC`-Fallback-Profil
    /// seine Settings getragen hat, werden die Settings aus dem Legacy-Profil
    /// übernommen und das Legacy-Profil entfernt.
    /// Setzt am Ende `currentMAC` auf das gefundene/neue Profil.
    /// `reportedBrightness` (FW v2.8.0+) wird in das Profil geschrieben, damit
    /// der Slider beim Öffnen des Settings-Fensters den echten ESP32-Stand zeigt.
    fileprivate func resolveDeviceProfile(forMAC mac: String,
                                          reportedBrightness: Int?,
                                          reportedDisplay: String?,
                                          reportedFirmwareVersion: String?) {
        let registry = DeviceRegistry.shared
        // Nur bekannte Varianten akzeptieren; "unknown" / Fremdwerte ignorieren,
        // damit ein altes Profil mit gutem Wert nicht ueberschrieben wird.
        let validDisplay: String? = {
            guard let d = reportedDisplay, !d.isEmpty else { return nil }
            return kFirmwareAssetByDisplay.keys.contains(d) ? d : nil
        }()
        reportedDisplayVariant = validDisplay

        if var existing = registry.profile(forMAC: mac) {
            // Profil bereits bekannt — Brightness + Display-Variante nachziehen
            // und `currentMAC` auf das Profil setzen, damit Settings-Reads/
            // -Writes auf dem richtigen Objekt landen.
            var changed = false
            if let br = reportedBrightness, br != existing.brightness {
                existing.brightness = br
                changed = true
            }
            if let d = validDisplay, d != existing.displayVariant {
                existing.displayVariant = d
                changed = true
            }
            existing.lastSeenAt = Date()
            existing.firmwareVersion = reportedFirmwareVersion
            changed = true
            if changed { registry.save(existing) }
            registry.currentMAC = mac
            NSLog("[Device] Matched existing profile: %@ (mac=%@, display=%@)",
                  existing.friendlyName, mac, existing.displayVariant ?? "nil")
            return
        }

        // Profil existiert noch nicht.
        // Spezialfall: Gerät meldet eine ECHTE MAC, aber wir haben ein
        // Legacy-Device-Profil — dann transferiere Settings vom Legacy-Profil,
        // damit der User seinen bisherigen Setup-Stand behält.
        let useLegacyTransfer = (mac != kLegacyDeviceMAC)
            && (registry.profile(forMAC: kLegacyDeviceMAC) != nil)

        if useLegacyTransfer, let legacy = registry.profile(forMAC: kLegacyDeviceMAC) {
            var moved = legacy
            moved.mac = mac
            // A first launch can also create the anonymous legacy profile.
            // Keep the new display's choice if that profile has no skin.
            moved.skin = moved.skin ?? activeSkin?.rawValue
            if let br = reportedBrightness { moved.brightness = br }
            if let d = validDisplay { moved.displayVariant = d }
            moved.lastSeenAt = Date()
            moved.firmwareVersion = reportedFirmwareVersion
            registry.save(moved)
            registry.remove(mac: kLegacyDeviceMAC)
            registry.currentMAC = mac
            NSLog("[Device] Migrated legacy profile to real MAC: %@ → %@ (mac=%@, display=%@)",
                  kLegacyDeviceMAC, moved.friendlyName, mac, moved.displayVariant ?? "nil")
            return
        }

        // Komplett neues Gerät — Auto-Name + Default-Settings aus aktuell
        // aktivem Profil (falls es eins gibt), sonst App-Defaults.
        let existingNames = Set(registry.all().values.map { $0.friendlyName })
        let autoName = DeviceRegistry.generateAutoName(existing: existingNames)

        let template = registry.currentProfile()
        var fresh = DeviceProfile.defaultFor(
            mac: mac,
            friendlyName: autoName,
            theme: template?.theme ?? "system",
            orientation: template?.orientation ?? "portrait",
            language: template?.language ?? "de",
            brightness: reportedBrightness ?? template?.brightness ?? 80,
            displayVariant: validDisplay,
            lastSeenAt: Date(),
            firmwareVersion: reportedFirmwareVersion
        )
        fresh.skin = activeSkin?.rawValue
        if let br = reportedBrightness { fresh.brightness = br }
        registry.save(fresh)
        registry.currentMAC = mac
        NSLog("[Device] Created new profile: '%@' (mac=%@, display=%@)",
              fresh.friendlyName, mac, fresh.displayVariant ?? "nil")
    }

    func send(data: Data) -> Bool {
        ioLock.lock()
        guard fileDescriptor >= 0 else {
            ioLock.unlock()
            return false
        }
        let result = writeAllLocked(data)
        ioLock.unlock()
        if result != data.count {
            NSLog("[Serial] Write failed: errno %d", errno)
            disconnect(); return false
        }
        return true
    }

    func sendJSON(_ jsonString: String) -> Bool {
        guard let data = (jsonString + "\n").data(using: .utf8) else { return false }
        return send(data: data)
    }

    @discardableResult
    func sendJSONAndWaitForFrameAck(_ jsonString: String,
                                    frameId: Int,
                                    timeout: TimeInterval = 0.8) -> SerialFrameReceipt? {
        guard let data = encodeJSONForTransport(jsonString, frameId: frameId) else { return nil }

        ioLock.lock()
        defer { ioLock.unlock() }

        guard fileDescriptor >= 0 else { return nil }
        drainInput()
        let writeResult = writeAllLocked(data)
        if writeResult != data.count {
            NSLog("[Serial] Write failed: errno %d", errno)
            DispatchQueue.main.async { self.disconnect() }
            return nil
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && fileDescriptor >= 0 {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            guard let line = readLine(timeout: min(remaining, 0.25)) else { continue }
            routeUnsolicited(line)
            guard line.hasPrefix("{"),
                  let jsonData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let type = json["type"] as? String,
                  (type == "ack" || type == "error"),
                  let ackFrameId = json["frameId"] as? Int,
                  ackFrameId == frameId else {
                continue
            }

            let receipt = SerialFrameReceipt(
                frameId: frameId,
                type: type,
                date: Date(),
                message: json["message"] as? String,
                bytes: json["bytes"] as? Int,
                schemaVersion: json["schemaVersion"] as? Int
            )
            lastFrameReceipt = receipt
            if type == "ack" {
                lastConfirmedFrameReceipt = receipt
            }
            return receipt
        }

        let receipt = SerialFrameReceipt(
            frameId: frameId,
            type: "timeout",
            date: Date(),
            message: "No ACK received",
            bytes: data.count,
            schemaVersion: nil
        )
        lastFrameReceipt = receipt
        return receipt
    }

    func performJSONCommand(_ payload: [String: Any],
                            acceptedTypes: Set<String>,
                            timeout: TimeInterval = 5.0,
                            completion: @escaping ([String: Any]?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self, self.isReadyForCommands else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let response = self.performJSONCommandSync(payload,
                                                       acceptedTypes: acceptedTypes,
                                                       timeout: timeout)
            DispatchQueue.main.async { completion(response) }
        }
    }

    /// Run on the serial send queue. The generation guard is checked under
    /// the I/O lock so a queued selection cannot reach the next display.
    func applySkin(_ skin: DisplaySkin, generation: Int) -> Bool {
        let response = performJSONCommandSync(["cmd": "set_skin", "value": skin.rawValue],
                                              acceptedTypes: ["ok", "error"], timeout: 1.5,
                                              expectedGeneration: generation)
        return response?["type"] as? String == "ok"
    }

    private func performJSONCommandSync(_ payload: [String: Any],
                                        acceptedTypes: Set<String>,
                                        timeout: TimeInterval,
                                        framed: Bool = false,
                                        expectedGeneration: Int? = nil) -> [String: Any]? {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard fileDescriptor >= 0 else { return nil }
        if let expectedGeneration {
            guard connectionGeneration == expectedGeneration, isReadyForCommands,
                  (!framed || deviceStandaloneProtocol == 1), !portLost else { return nil }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              var jsonString = String(data: data, encoding: .utf8) else {
            return nil
        }
        jsonString.append("\n")
        guard let wireData = framed ? encodeJSONForTransport(String(jsonString.dropLast()), frameId: nil) : jsonString.data(using: .utf8) else { return nil }

        drainInput()
        let writeResult = writeAllLocked(wireData)
        guard writeResult == wireData.count else { return nil }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline && fileDescriptor >= 0 && !portLost {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            guard let line = readLine(timeout: min(remaining, 1.0)) else { continue }
            if !acceptedTypes.contains("view_state") { routeUnsolicited(line) }
            guard line.hasPrefix("{"),
                  let jsonData = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
                  let type = json["type"] as? String,
                  acceptedTypes.contains(type) else {
                continue
            }
            if payload["cmd"] as? String == "set_skin" {
                guard json["cmd"] as? String == "set_skin" else { continue }
                if type == "ok", json["value"] as? String != payload["value"] as? String { continue }
            }
            if framed && type == "standalone_ack" {
                guard json["command"] as? String == payload["cmd"] as? String else { continue }
                if let transaction = payload["transaction"] as? String,
                   json["transaction"] as? String != transaction { continue }
            }
            return json
        }
        return nil
    }

    /// Bounded snapshot upload. No settings are installed until commit readback agrees.
    func performStandalone(action: String, export: [String: Any]? = nil,
                           completion: @escaping (Result<[String: Any], Error>) -> Void) {
        let generation = connectionGeneration
        DispatchQueue.global(qos: .userInitiated).async {
            func failure(_ key: String) -> NSError {
                let translated = L(key)
                let message = translated == key ? L("standalone.failed") + " (" + key.replacingOccurrences(of: "standalone.error.", with: "") + ")" : translated
                return NSError(domain: "Standalone", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
            }
            func request(_ payload: [String: Any]) throws -> [String: Any] {
                let deadline = ProcessInfo.processInfo.systemUptime + 15
                while true {
                    guard self.connectionGeneration == generation, self.isReadyForCommands,
                          self.deviceStandaloneProtocol == 1 else { throw failure("standalone.connect") }
                    let type = payload["cmd"] as? String == "standalone_status" ? "standalone_status" : "standalone_ack"
                    guard let response = self.performJSONCommandSync(payload, acceptedTypes: [type], timeout: 10,
                                                                     framed: true, expectedGeneration: generation) else {
                        throw failure("standalone.timeout")
                    }
                    if type == "standalone_ack", response["ok"] as? Bool != true {
                        if response["error"] as? String == "worker_busy", ProcessInfo.processInfo.systemUptime < deadline {
                            Thread.sleep(forTimeInterval: 0.2)
                            continue
                        }
                        throw failure("standalone.error." + (response["error"] as? String ?? "unknown"))
                    }
                    return response
                }
            }
            let result = Result { () -> [String: Any] in
                switch action {
                case "install":
                    guard let export, let profile = export["profile"] as? String,
                          let hash = export["sha256"] as? String,
                          !profile.isEmpty, profile.utf8.count <= 8192 else { throw failure("standalone.invalid") }
                    let transaction = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                    do {
                        _ = try request(["cmd": "standalone_begin", "transaction": transaction, "bytes": profile.utf8.count, "sha256": hash])
                        let bytes = Array(profile.utf8)
                        var offset = 0
                        while offset < bytes.count {
                            var end = min(offset + 512, bytes.count)
                            while end < bytes.count && bytes[end] & 0xC0 == 0x80 { end -= 1 }
                            let chunk = String(decoding: bytes[offset..<end], as: UTF8.self)
                            let ack = try request(["cmd": "standalone_chunk", "transaction": transaction, "offset": offset, "data": chunk])
                            guard ack["offset"] as? Int == end else { throw failure("standalone.invalidAck") }
                            offset = end
                        }
                        _ = try request(["cmd": "standalone_commit", "transaction": transaction])
                        let status = try request(["cmd": "standalone_status"])
                        guard status["digest"] as? String == hash, status["enabled"] as? Bool == true else {
                            throw failure("standalone.readback")
                        }
                        return status
                    } catch {
                        _ = try? request(["cmd": "standalone_abort", "transaction": transaction])
                        throw error
                    }
                case "status": break
                case "setup", "remove": _ = try request(["cmd": "standalone_" + action])
                case "enable", "disable": _ = try request(["cmd": "standalone_enabled", "value": action == "enable"])
                default: throw failure("standalone.invalid")
                }
                return try request(["cmd": "standalone_status"])
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func readLine(timeout: TimeInterval = 2.0) -> String? {
        guard fileDescriptor >= 0 else { return nil }
        var buffer = [UInt8]()
        let deadline = Date().addingTimeInterval(timeout)
        var byte: UInt8 = 0
        while Date() < deadline {
            var pfd = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
            let pollResult = Darwin.poll(&pfd, 1, 100)
            let hangup = Int16(POLLHUP) | Int16(POLLERR) | Int16(POLLNVAL)
            if pollResult > 0 && (pfd.revents & hangup) != 0 && (pfd.revents & Int16(POLLIN)) == 0 {
                markPortLost()
                return nil
            }
            if pollResult > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                let readResult = Darwin.read(fileDescriptor, &byte, 1)
                if readResult == 1 {
                    if byte == 0x0A { return String(bytes: buffer, encoding: .utf8) }
                    if byte != 0x0D { buffer.append(byte) }
                } else {
                    // 0 = Gegenstelle weg, -1 mit ENXIO/EIO = USB-Geraet abgemeldet.
                    let err = errno
                    if readResult == 0 || err == ENXIO || err == EIO || err == EBADF { markPortLost() }
                    return nil
                }
            }
        }
        return nil
    }

    private func markPortLost() {
        guard !portLost else { return }
        portLost = true
        NSLog("[Serial] Read error on %@ — port will be reopened", connectedPort ?? "?")
    }

    /// Liest alles Anstehende. Alte Antworten werden verworfen, Touch-Ereignisse
    /// (`view_state`) aber weitergereicht — sonst gingen sie vor jedem Frame verloren.
    private func drainInput() {
        var byte: UInt8 = 0
        while true {
            var pfd = pollfd(fd: fileDescriptor, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, 10) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                guard Darwin.read(fileDescriptor, &byte, 1) == 1 else { break }
                if byte == 0x0A {
                    if let line = String(bytes: unsolicitedLine, encoding: .utf8) { routeUnsolicited(line) }
                    unsolicitedLine.removeAll(keepingCapacity: true)
                } else if byte != 0x0D && unsolicitedLine.count < 4096 {
                    unsolicitedLine.append(byte)
                }
            } else { break }
        }
    }

    /// Reicht eine `view_state`-Zeile an `onViewState` weiter; alles andere
    /// bleibt unbeachtet.
    private func routeUnsolicited(_ line: String) {
        guard line.hasPrefix("{"), line.contains("\"view_state\""),
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["type"] as? String == "view_state" else { return }
        DispatchQueue.main.async { [weak self] in self?.onViewState?(json) }
    }

    /// Ab v1.30.0: regelmaessig aufgerufen, damit Touch-Wechsel am Geraet auch
    /// ohne laufenden Frame-Versand ankommen.
    func pollUnsolicitedInput() {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard fileDescriptor >= 0 else { return }
        drainInput()
    }
}

// ============================================================
// MARK: - Usage Monitor (CodexBar -> Serial)
// ============================================================

class UsageMonitor {
    private static let serialSchemaVersion = 1
    private static let serialAckFirmwareVersion = "2.12.1"
    private static let serialBrightnessPreviewFirmwareVersion = "2.12.4"
    private static let serialAutoRepairThreshold = 3
    private static let serialAutoRepairCooldown: TimeInterval = 60
    /// Fensterverwaltung ab FW 2.19.0. `-0` ist das kleinste Prerelease, damit
    /// auch `2.19.0-dev` und `2.19.0-beta.x` als faehig gelten.
    private static let serialViewsFirmwareVersion = "2.19.0-0"

    let serialPort: SerialPortManager
    let codexBar: CodexBarSource
    var lastUpdateDate: Date?
    var onUpdate: (() -> Void)?
    private var skinRequestGeneration: Int?
    private(set) var skinChangeFailed = false
    var applyingSkin: Bool { skinRequestGeneration == serialPort.connectionGeneration }

    // Serielle Queue fuer den blockierenden Usage-Frame-Versand. Der Envelope
    // wird auf dem Main-Thread gebaut (liest Settings/CodexBar gefahrlos),
    // nur der bis zu ~0.8 s blockierende send+ACK-Zyklus laeuft hier — so
    // friert die UI beim 60-s-Heartbeat und bei Provider-Wechseln nicht ein.
    // Reihenfolge bleibt durch die serielle Queue erhalten; der ioLock im
    // SerialPortManager schuetzt zusaetzlich gegen Command-Sends vom Main-Thread.
    private let serialSendQueue = DispatchQueue(label: "de.aimonitor.serial-send")
    var onOutdatedFirmwareDetected: ((_ deviceName: String, _ installedVersion: String, _ latestVersion: String) -> Void)?
    /// Nach jedem Connect: gemeldetes Panel und laufende Firmware-Variante.
    var onPanelReported: ((_ panel: String?, _ firmwareVariant: String?) -> Void)?
    private var heartbeatTimer: Timer?
    private var pluginRefreshTimer: Timer?
    /// Ausstehender, gebuendelter Usage-/Notice-Frame (siehe scheduleUsageSend).
    private var pendingUsageSend: DispatchWorkItem?
    private var nextFrameId = 1
    private var pendingDiagnosticAfterNextConnect = false
    private(set) var serialConsecutiveUnconfirmedFrames = 0
    private(set) var lastSerialAutoRepairDate: Date?
    private(set) var serialLinkDetail: String?
    /// Zusatz-Sources fuer Fenster, deren Provider nicht der gewaehlte ist.
    private var viewSources: [String: CodexBarSource] = [:]
    private var pollingViewProviders = Set<String>()
    /// Erst nach `set_views` in dieser Verbindung gehen Frames mit `viewIndex`
    /// raus — sonst verwirft das Geraet sie als unbekanntes Fenster.
    private var viewsConfigured = false
    private var configuredConnectionGeneration = -1
    private var viewEventTimer: Timer?
    private let intelligentViews = IntelligentViews()

    init() {
        self.serialPort = SerialPortManager()
        self.codexBar = CodexBarSource(provider: Settings.shared.selectedProvider)
    }

    /// Vom SettingsWindow aufgerufen, wenn der Provider-Picker geändert wurde.
    /// Persistiert, aktualisiert die CodexBar-Source und pusht sofort den neuen
    /// Snapshot an den ESP32 (kein Warten auf den nächsten Heartbeat).
    func setSelectedProvider(_ newProvider: String) {
        let norm = CodexBarProvider.normalized(newProvider).rawValue
        // Im manuellen Modus zeigt das Display das aktive Fenster. Die Wahl im
        // Kopf oder im Menue springt auf ein Fenster mit dieser Quelle oder
        // belegt das aktive neu — sonst bliebe das Display beim alten Provider.
        let settings = Settings.shared
        var viewsChanged = false
        if settings.displayViewMode != "automatic" {
            var views = settings.displayViews
            let active = settings.activeDisplayView
            if views[active] != norm {
                if let index = views.firstIndex(of: norm) {
                    settings.activeDisplayView = index
                } else {
                    views[active] = norm
                    settings.displayViews = views
                }
                viewsChanged = true
            }
        }
        if viewsChanged && settings.displayViewMode == "intelligent" { intelligentViews.touch() }
        switchMainProvider(to: norm)
        if viewsChanged { displayViewsChanged() }
        // Wenn die CodexBar-Source bereits einen OK-Entry für den neuen Provider
        // hat (setProvider() hat loadOnce() getriggert, das auch onChange feuert
        // und damit sendUsageToESP32 bereits ausgelöst hat), ist das hier
        // redundant aber harmlos — garantiert aber den Resend falls onChange
        // noch nicht drin war (z. B. während das Settings-Fenster updatet).
        // Auch ohne Daten senden: sendUsageToESP32() schickt dann einen
        // Hinweis-Frame. Vorher blieb hier das Bild des alten Providers stehen.
        scheduleUsageSend()
    }

    /// Haupt-Source umstellen. Liegt fuer den Provider schon ein Stand aus einem
    /// Zusatzfenster vor, startet sie damit statt mit „Lade Provider".
    private func switchMainProvider(to provider: String) {
        Settings.shared.selectedProvider = provider
        if let extra = viewSources[provider] { codexBar.seedCache(from: extra) }
        codexBar.setProvider(provider)
        reconcileViewSources()
    }

    // ---- Display-Fenster (FW ab 2.19.0) ----

    /// Fensterliste setzen, z. B. aus dem Reiter Display. Im manuellen Modus
    /// folgt der gewaehlte Provider dem aktiven Fenster.
    func updateDisplayViews(_ views: [String], active: Int? = nil) {
        let settings = Settings.shared
        let previousViews = settings.displayViews
        settings.displayViews = views
        if settings.displayViewMode == "intelligent" && previousViews != settings.displayViews {
            intelligentViews.reset()
            let currentViews = settings.displayViews
            let previousPlugins = Set(previousViews.compactMap(DisplayPlugins.id(from:)))
            let currentPlugins = Set(currentViews.compactMap(DisplayPlugins.id(from:)))
            DisplayPlugins.shared.resetAttentionBaseline(for: currentPlugins.subtracting(previousPlugins))
            observeIntelligentSources(views: currentViews)
            _ = DisplayPlugins.shared.takeAttentionEvents()
        }
        if let active {
            let previousActive = settings.activeDisplayView
            settings.activeDisplayView = active
            if settings.displayViewMode == "intelligent"
                && settings.activeDisplayView != previousActive {
                intelligentViews.touch()
            }
        }
        let current = settings.displayViews[settings.activeDisplayView]
        if settings.displayViewMode != "automatic", current != Settings.clockView,
           DisplayPlugins.id(from: current) == nil, current != codexBar.provider {
            switchMainProvider(to: current)
        }
        displayViewsChanged()
    }

    func setDisplayViewMode(_ mode: String, interval: Int) {
        let previousMode = Settings.shared.displayViewMode
        let previousInterval = Settings.shared.displayViewInterval
        guard mode != previousMode || interval != previousInterval else { return }
        Settings.shared.displayViewMode = mode
        Settings.shared.displayViewInterval = interval
        intelligentViews.reset()
        if mode == "intelligent" {
            let views = Settings.shared.displayViews
            if previousMode != "intelligent" {
                DisplayPlugins.shared.resetAttentionBaseline(
                    for: Set(views.compactMap(DisplayPlugins.id(from:))))
            }
            observeIntelligentSources(views: views)
        }
        _ = DisplayPlugins.shared.takeAttentionEvents()
        updateDisplayViews(Settings.shared.displayViews)
    }

    private func displayViewsChanged() {
        reconcileViewSources()
        sendViewsToESP32()
        onUpdate?()
        scheduleUsageSend()
    }

    /// Zusatzfenster mit anderem Provider bekommen eine eigene Source. Nicht
    /// mehr benoetigte pollen nicht weiter, behalten aber ihren Stand.
    private func reconcileViewSources() {
        let selected = codexBar.provider
        let needed = Set(Settings.shared.displayViews.filter {
            $0 != Settings.clockView && $0 != selected && DisplayPlugins.id(from: $0) == nil
        })
        for provider in needed where !pollingViewProviders.contains(provider) {
            let source = viewSources[provider] ?? CodexBarSource(provider: provider)
            source.onChange = { [weak self] in self?.scheduleUsageSend() }
            viewSources[provider] = source
            source.start()
            pollingViewProviders.insert(provider)
        }
        for provider in pollingViewProviders.subtracting(needed) {
            viewSources[provider]?.stop()
            pollingViewProviders.remove(provider)
        }
    }

    /// Fuer den Hinweis im Reiter Display: verbunden, aber Firmware ohne Fenster.
    var connectedFirmwareLacksViews: Bool {
        serialPort.isReadyForCommands && !firmwareSupportsViews()
    }

    var connectedFirmwareLacksPluginScenes: Bool {
        serialPort.isReadyForCommands && (serialPort.deviceSceneProtocol ?? 0) < 1
    }

    private func firmwareSupportsViews() -> Bool {
        guard let version = serialPort.deviceFirmwareVersion else { return false }
        return compareSemanticVersion(version, Self.serialViewsFirmwareVersion) != .orderedAscending
    }

    /// Fensterliste, Modus und aktives Fenster ans Geraet.
    func sendViewsToESP32() {
        guard serialPort.isReadyForCommands, firmwareSupportsViews() else { return }
        let settings = Settings.shared
        if settings.displayViews.contains(where: { DisplayPlugins.id(from: $0) != nil })
            && connectedFirmwareLacksPluginScenes { return }
        let payload: [String: Any] = [
            "cmd": "set_views",
            "views": settings.displayViews,
            "mode": settings.displayViewMode == "automatic" ? "automatic" : "manual",
            "interval": settings.displayViewInterval,
            "active": settings.activeDisplayView,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return }
        if serialPort.sendJSON(json) {
            configuredConnectionGeneration = serialPort.connectionGeneration
            viewsConfigured = true
            NSLog("[Serial] Sent set_views: %@", json)
        }
    }

    /// Nach dem Verbinden erst die Auswahl am Geraet abfragen (dort kann per
    /// Touch ein anderes Fenster gewaehlt worden sein), dann konfigurieren.
    private func configureViewsAfterConnect() {
        viewsConfigured = false
        configuredConnectionGeneration = -1
        guard firmwareSupportsViews() else { return }
        serialPort.performJSONCommand(["cmd": "get_views"], acceptedTypes: ["view_state"], timeout: 1.0) { [weak self] response in
            guard let self = self else { return }
            if let response { self.applyDeviceViewState(response) }
            self.sendViewsToESP32()
            self.scheduleUsageSend()
        }
    }

    /// Touch-Wechsel am Geraet uebernehmen — nur wenn dessen Konfiguration zur
    /// eigenen passt. Sonst gilt beim naechsten `set_views` die App-Auswahl.
    private func applyDeviceViewState(_ json: [String: Any]) {
        let settings = Settings.shared
        guard let views = json["views"] as? [String], views == settings.displayViews,
              json["mode"] as? String == (settings.displayViewMode == "automatic" ? "automatic" : "manual"),
              json["interval"] as? Int == settings.displayViewInterval,
              let active = json["active"] as? Int, active >= 0, active < views.count,
              active != settings.activeDisplayView else { return }
        settings.activeDisplayView = active
        if settings.displayViewMode == "intelligent" { intelligentViews.touch() }
        if views[active] != Settings.clockView,
           DisplayPlugins.id(from: views[active]) == nil {
            switchMainProvider(to: views[active])
        }
        NSLog("[Views] Touch-Auswahl übernommen: Fenster %d", active + 1)
        onUpdate?()
        scheduleUsageSend()
    }

    /// Nach einem Providerwechsel laedt die Haupt-Source eventuell noch; bis
    /// dahin den Stand des Zusatzfensters senden, damit die Werte stehen bleiben.
    private func sourceForView(_ provider: String) -> CodexBarSource? {
        if provider == codexBar.provider {
            if codexBar.lastEntry == nil, let extra = viewSources[provider], extra.lastEntry != nil { return extra }
            return codexBar
        }
        return viewSources[provider]
    }

    /// Ein Frame je Provider-Fenster, jeweils mit `viewIndex`. Uhr-Fenster
    /// brauchen keine Daten.
    private func sendViewFramesToESP32() {
        guard viewsConfigured,
              configuredConnectionGeneration == serialPort.connectionGeneration else { return }
        for (index, view) in Settings.shared.displayViews.enumerated() where view != Settings.clockView {
            if let pluginID = DisplayPlugins.id(from: view) {
                sendPluginSceneToESP32(id: pluginID, viewIndex: index)
                continue
            }
            guard let source = sourceForView(view) else { continue }
            if let entry = source.lastEntry {
                let frameId = allocateFrameId()
                transmitUsage(buildUsageEnvelope(entry: entry, source: source, frameId: frameId, viewIndex: index),
                              frameId: frameId)
            } else {
                sendNoticeToESP32(source: source, viewIndex: index)
            }
        }
    }

    private func sendPluginSceneToESP32(id: String, viewIndex: Int) {
        guard (serialPort.deviceSceneProtocol ?? 0) >= 1 else { return }
        let frameId = allocateFrameId()
        let layout: String
        if DeviceRegistry.shared.currentProfile()?.displayVariant == kDisplayVariantST7701 {
            layout = "square"
        } else if Settings.shared.orientation == "portrait" {
            layout = "portrait"
        } else {
            layout = "landscape"
        }
        let rendered = id == ClaudeCodeWindow.viewID
            ? ClaudeCodeWindow.shared.scene(layout: layout, language: Settings.shared.language,
                                            theme: DisplayPlugins.resolvedTheme())
            : DisplayPlugins.shared.scene(for: id, layout: layout, language: Settings.shared.language)
        let scene = DisplayPlugins.sceneForDevice(rendered,
                                                  sceneProtocol: serialPort.deviceSceneProtocol ?? 1)
        let envelope: [String: Any] = [
            "schemaVersion": 2,
            "frameId": frameId,
            "data": [["pluginId": id, "viewIndex": viewIndex, "scene": scene]]
        ]
        guard let bytes = try? JSONSerialization.data(withJSONObject: envelope),
              bytes.count <= min(serialPort.deviceMaxFrameBytes ?? 4095, 4095),
              let json = String(data: bytes, encoding: .utf8) else { return }
        serialSendQueue.async { [weak self] in
            guard let self = self else { return }
            let receipt = self.serialPort.sendJSONAndWaitForFrameAck(json, frameId: frameId)
            DispatchQueue.main.async {
                if self.registerFrameReceipt(receipt, source: "plugin") {
                    self.lastUpdateDate = Date()
                    self.onUpdate?()
                }
            }
        }
    }

    /// Traegt `viewIndex` in `data[0]` ein.
    private static func withViewIndex(_ envelope: [String: Any], _ viewIndex: Int?) -> [String: Any] {
        guard let viewIndex, var data = envelope["data"] as? [[String: Any]], !data.isEmpty else { return envelope }
        var out = envelope
        data[0]["viewIndex"] = viewIndex
        out["data"] = data
        return out
    }

    func start() {
        DisplayPlugins.shared.onChange = { [weak self] in
            guard let self = self else { return }
            let attentionResets = DisplayPlugins.shared.takeAttentionResets()
            let attentionEvents = DisplayPlugins.shared.takeAttentionEvents()
            if Settings.shared.displayViewMode == "intelligent" {
                for id in attentionResets {
                    self.intelligentViews.resetPlugin(id, views: Settings.shared.displayViews)
                }
                for id in attentionEvents {
                    self.intelligentViews.pluginEvent(id, views: Settings.shared.displayViews)
                }
                self.applyIntelligentView()
            }
            self.onUpdate?()
            self.scheduleUsageSend()
        }
        ClaudeCodeWindow.shared.onChange = { [weak self] in
            guard let self = self else { return }
            if Settings.shared.displayViewMode == "intelligent" {
                self.intelligentViews.observeClaudeCode(
                    waiting: ClaudeCodeWindow.shared.waiting(now: Date()),
                    views: Settings.shared.displayViews)
                self.applyIntelligentView()
            }
            self.onUpdate?()
            if Settings.shared.displayViews.contains(ClaudeCodeWindow.view) {
                self.scheduleUsageSend()
            }
        }
        ClaudeCodeWindow.shared.start()
        // CodexBar-Source: liefert neue Daten → Push an ESP32
        codexBar.onChange = { [weak self] in
            guard let self = self else { return }
            self.onUpdate?()
            // Immer senden — bei fehlenden Daten geht ein Hinweis-Frame raus
            // ("Bitte App starten"). Frueher wurde hier nichts gesendet und das
            // Display zeigte weiter die Werte des vorherigen Providers.
            //
            // Gebuendelt: ein Provider-Wechsel loest mehrere Zustandswechsel
            // kurz hintereinander aus (Wechsel -> Abruf startet -> Ergebnis).
            // Ohne Buendelung gingen dafuer 3–4 Frames raus, von denen nur der
            // letzte zaehlt.
            self.scheduleUsageSend()
        }

        // Serial: bei Connect Theme/Language/Orientation + aktuellen Usage pushen.
        // ACHTUNG: Die einzelnen set_*-Commands rufen intern ebenfalls
        // sendLastUsageSnapshotIfAvailable() — Mehrfach-Sends sind ok (ESP32
        // dedupliziert via Timestamp), garantieren aber, dass jede Variante
        // sofort sichtbare Daten bekommt.
        serialPort.onConnect = { [weak self] in
            guard let self = self else { return }
            self.onUpdate?()
            // Ab v1.14.0: bei Connect ALLE Per-Device-Settings pushen
            // (Theme/Language/Orientation/Brightness), damit ein Gerät, das
            // anderswo verwendet wurde, sofort auf das hier hinterlegte
            // Profil springt. Die einzelnen set_*-Pushes triggern intern
            // sendLastUsageSnapshotIfAvailable — kein Verlust des Dashboards.
            self.skinChangeFailed = false
            let storedSkin = DeviceRegistry.shared.currentProfile()?.skin ?? DisplaySkin.classic.rawValue
            if let skin = DisplaySkin(rawValue: storedSkin), skin != self.serialPort.activeSkin {
                self.selectSkin(skin)
            }
            self.sendThemeToESP32()
            self.sendLanguageToESP32()
            self.sendOrientationToESP32()
            self.sendBrightnessToESP32(Settings.shared.lastKnownBrightness)
            self.configureViewsAfterConnect()
            self.sendUsageToESP32()
            if self.pendingDiagnosticAfterNextConnect && self.serialPort.state == .connected {
                self.pendingDiagnosticAfterNextConnect = false
                self.serialLinkDetail = L("serial.testframe.sending")
                DispatchQueue.main.async { self.onUpdate?() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    _ = self?.sendDiagnosticTestFrame()
                }
            }
            self.checkConnectedFirmwareVersionForUpdateNotice()
            if self.serialPort.state == .connected {
                let panel = self.serialPort.devicePanel
                let variant = DeviceRegistry.shared.currentProfile()?.displayVariant
                DispatchQueue.main.async { [weak self] in self?.onPanelReported?(panel, variant) }
            }
        }
        serialPort.startScanning()

        // CodexBar zuletzt starten (nachdem Callbacks gesetzt sind)
        codexBar.start()
        reconcileViewSources()

        // Touch-Wechsel am Geraet kommen unaufgefordert; ohne laufenden
        // Frame-Versand liest sie sonst niemand.
        serialPort.onViewState = { [weak self] json in self?.applyDeviceViewState(json) }
        viewEventTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.serialPort.isReadyForCommands, self.firmwareSupportsViews() else { return }
            self.serialSendQueue.async { self.serialPort.pollUnsolicitedInput() }
        }

        // Heartbeat: Display-Uhr aktuell halten, auch wenn CodexBar nicht neu schreibt
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: kSerialHeartbeatInterval, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.sendUsageToESP32()
        }

        // Plugins dürfen ab Format 3 alle 20 Sekunden abrufen; der Heartbeat
        // allein käme nur einmal pro Minute vorbei. Fällig ist ein Abruf erst
        // nach dem Intervall des jeweiligen Plugins.
        pluginRefreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            DisplayPlugins.shared.refresh(views: Settings.shared.displayViews)
        }
    }

    func stop() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pluginRefreshTimer?.invalidate()
        pluginRefreshTimer = nil
        viewEventTimer?.invalidate()
        viewEventTimer = nil
        codexBar.stop()
        viewSources.values.forEach { $0.stop() }
        pollingViewProviders.removeAll()
        serialPort.stopScanning()
    }

    func checkConnectedFirmwareVersionForUpdateNotice() {
        guard serialPort.state == .connected,
              FirmwareManager.shared.isFirmwareVersionOutdated(serialPort.deviceFirmwareVersion),
              let latest = FirmwareManager.shared.latestFirmwareVersionTag else { return }
        let installed = serialPort.deviceFirmwareVersion.map { "v\($0)" } ?? "unbekannt"
        let deviceName = DeviceRegistry.shared.currentProfile()?.friendlyName ?? "Display"
        DispatchQueue.main.async { [weak self] in
            self?.onOutdatedFirmwareDetected?(deviceName, installed, latest)
        }
    }

    private func allocateFrameId() -> Int {
        let id = nextFrameId
        nextFrameId += 1
        if nextFrameId > 999_999 { nextFrameId = 1 }
        return id
    }

    private func logFrameReceipt(_ receipt: SerialFrameReceipt?, source: String) {
        guard let receipt else {
            NSLog("[Serial] %@ frame sent without receipt", source)
            return
        }
        switch receipt.type {
        case "ack":
            NSLog("[Serial] %@ frame #%d ACK (%@ bytes=%d schema=%d)",
                  source,
                  receipt.frameId,
                  receipt.message ?? "accepted",
                  receipt.bytes ?? 0,
                  receipt.schemaVersion ?? 0)
        case "error":
            NSLog("[Serial] %@ frame #%d ERROR: %@",
                  source,
                  receipt.frameId,
                  receipt.message ?? "unknown")
        default:
            NSLog("[Serial] %@ frame #%d unconfirmed: %@",
                  source,
                  receipt.frameId,
                  receipt.message ?? receipt.type)
        }
    }

    func queueDiagnosticTestFrameAfterNextConnect() {
        pendingDiagnosticAfterNextConnect = true
        serialLinkDetail = L("serial.testframe.waiting")
        onUpdate?()
    }

    private func registerFrameReceipt(_ receipt: SerialFrameReceipt?, source: String) -> Bool {
        logFrameReceipt(receipt, source: source)

        guard let receipt else {
            serialLinkDetail = "Senden fehlgeschlagen"
            DispatchQueue.main.async { self.onUpdate?() }
            return false
        }

        switch receipt.type {
        case "ack":
            serialConsecutiveUnconfirmedFrames = 0
            serialLinkDetail = nil
        case "error":
            serialConsecutiveUnconfirmedFrames = 0
            serialLinkDetail = "Firmware meldet Fehler: \(receipt.message ?? "unbekannt")"
        default:
            handleUnconfirmedFrame(receipt)
        }

        DispatchQueue.main.async { self.onUpdate?() }
        return receipt.type != "error"
    }

    private func handleUnconfirmedFrame(_ receipt: SerialFrameReceipt) {
        if firmwareSupportsFrameAck() {
            serialConsecutiveUnconfirmedFrames += 1
            if serialConsecutiveUnconfirmedFrames >= Self.serialAutoRepairThreshold {
                triggerSerialAutoRepair(frameId: receipt.frameId)
            } else {
                serialLinkDetail = "warte auf Bestätigung (\(serialConsecutiveUnconfirmedFrames)/\(Self.serialAutoRepairThreshold))"
            }
        } else {
            serialConsecutiveUnconfirmedFrames = 0
            let version = serialPort.deviceFirmwareVersion.map { "v\($0)" }
                ?? Settings.shared.installedFirmwareVersion
                ?? "unbekannt"
            serialLinkDetail = "Firmware \(version) bestätigt Frames noch nicht, Update empfohlen"
        }
    }

    private func triggerSerialAutoRepair(frameId: Int) {
        let now = Date()
        if let last = lastSerialAutoRepairDate,
           now.timeIntervalSince(last) < Self.serialAutoRepairCooldown {
            serialLinkDetail = "Auto-Reconnect pausiert nach Frame #\(frameId)"
            return
        }

        lastSerialAutoRepairDate = now
        serialConsecutiveUnconfirmedFrames = 0
        serialLinkDetail = L("serial.reconnecting")
        NSLog("[Serial] Auto-repair: reconnecting after unconfirmed frame #%d", frameId)

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.onUpdate?()
            self.serialPort.disconnect()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self else { return }
                self.serialPort.scanForPort()
                self.serialLinkDetail = L("serial.reconnected")
                self.onUpdate?()
            }
        }
    }

    private func firmwareSupportsFrameAck() -> Bool {
        let version = serialPort.deviceFirmwareVersion
            ?? Settings.shared.installedFirmwareVersion
            ?? ""
        return compareSemanticVersion(version, Self.serialAckFirmwareVersion) != .orderedAscending
    }

    private func firmwareSupportsBrightnessPreview() -> Bool {
        let version = serialPort.deviceFirmwareVersion
            ?? Settings.shared.installedFirmwareVersion
            ?? ""
        return compareSemanticVersion(version, Self.serialBrightnessPreviewFirmwareVersion) != .orderedAscending
    }

    private func compareSemanticVersion(_ a: String, _ b: String) -> ComparisonResult {
        SemVer.compare(a, b)
    }

    // ---- Sende-Funktionen ----

    func selectSkin(_ skin: DisplaySkin) {
        guard serialPort.isReadyForCommands, serialPort.deviceSkins.contains(skin),
              !applyingSkin, let mac = DeviceRegistry.shared.currentMAC else { return }
        let generation = serialPort.connectionGeneration
        skinRequestGeneration = generation
        skinChangeFailed = false
        onUpdate?()
        serialSendQueue.async { [weak self] in
            guard let self else { return }
            let success = self.serialPort.applySkin(skin, generation: generation)
            DispatchQueue.main.async {
                guard self.serialPort.connectionGeneration == generation,
                      DeviceRegistry.shared.currentMAC == mac else { return }
                self.skinRequestGeneration = nil
                self.skinChangeFailed = !success
                if success {
                    self.serialPort.activeSkin = skin
                    DeviceRegistry.shared.updateCurrent { $0.skin = skin.rawValue }
                }
                self.onUpdate?()
            }
        }
    }

    func sendThemeToESP32() {
        guard serialPort.isReadyForCommands else { return }
        let mode = Settings.shared.themeMode
        let resolvedDark: Bool
        switch mode {
        case "dark":  resolvedDark = true
        case "light": resolvedDark = false
        default:      resolvedDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        let theme = resolvedDark ? "dark" : "light"
        let cmd = "{\"cmd\":\"set_theme\",\"value\":\"\(theme)\"}"
        if serialPort.sendJSON(cmd) { NSLog("[Serial] Sent set_theme: %@", theme) }
        // Nach Theme-Wechsel (ESP32 recreated dashboard) den letzten Snapshot
        // sofort re-pushen — sonst zeigt das Display bis zum nächsten
        // CodexBar-Tick "--%".
        sendLastUsageSnapshotIfAvailable()
        DisplayPlugins.shared.refresh(views: Settings.shared.displayViews)
    }

    func sendLanguageToESP32() {
        guard serialPort.isReadyForCommands else { return }
        let lang = Settings.shared.language
        let cmd = "{\"cmd\":\"set_language\",\"value\":\"\(lang)\"}"
        if serialPort.sendJSON(cmd) { NSLog("[Serial] Sent set_language: %@", lang) }
        sendLastUsageSnapshotIfAvailable()
    }

    func sendOrientationToESP32() {
        guard serialPort.isReadyForCommands else { return }
        let orient = Settings.shared.orientation
        let cmd = "{\"cmd\":\"set_orientation\",\"value\":\"\(orient)\"}"
        if serialPort.sendJSON(cmd) { NSLog("[Serial] Sent set_orientation: %@", orient) }
        // Firmware v2.8.0+ wechselt live (kein Reboot). Sofort neuen Snapshot
        // hinterherschicken, damit das neu aufgebaute Dashboard Daten hat.
        sendLastUsageSnapshotIfAvailable()
    }

    /// Wird aus dem SettingsWindow aufgerufen, wenn die Zeitzone geändert wurde.
    /// Der nächste `sendUsageToESP32` nutzt die neue TZ via `Settings.shared
    /// .effectiveTimeZone()`, deshalb reicht ein sofortiger Resend.
    func sendUsageSnapshotForTimeZoneChange() {
        sendLastUsageSnapshotIfAvailable()
    }

    /// Wird aus dem SettingsWindow aufgerufen, wenn die Prozent-Logik (used vs
    /// remaining) geändert wurde. Ein sofortiger Resend aktualisiert alle
    /// Provider-Ansichten konsistent ohne auf den Heartbeat zu warten.
    func sendUsageSnapshotForPercentModeChange() {
        sendLastUsageSnapshotIfAvailable()
    }

    // Gecachte Formatter — werden bei jedem Frame-Send genutzt; die Erzeugung
    // eines DateFormatter ist teuer. Der HH:mm-Formatter bekommt seine
    // timeZone pro Aufruf gesetzt (sie kann sich aendern); alle Zugriffe
    // laufen auf dem Main-Thread.
    private static let frameISOFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let frameTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    /// Schickt ein synthetisches, klar erkennbares Testbild ans Display. Das ist
    /// fuer Setup/Diagnose gedacht und nutzt dasselbe Envelope-Format wie echte
    /// CodexBar-Daten.
    @discardableResult
    func sendDiagnosticTestFrame() -> Bool {
        guard serialPort.isReadyForCommands else { return false }

        var provider = CodexBarProvider.normalized(Settings.shared.selectedProvider)
        // Mit Fenstern (FW ab 2.19.0) ins aktive Provider-Fenster schreiben — ein
        // Frame ohne viewIndex schaltet die Firmware auf ein einzelnes Fenster.
        var viewIndex: Int?
        if firmwareSupportsViews() {
            let views = Settings.shared.displayViews
            let active = Settings.shared.activeDisplayView
            viewIndex = views[active] != Settings.clockView ? active : views.firstIndex { $0 != Settings.clockView }
            if let viewIndex { provider = CodexBarProvider.normalized(views[viewIndex]) }
        }
        let activeProvider = provider.rawValue

        let isoFormatter = Self.frameISOFormatter
        let now = Date()
        let nowISO = isoFormatter.string(from: now)
        let frameId = allocateFrameId()
        let primaryReset = isoFormatter.string(from: now.addingTimeInterval(35 * 60))
        let secondaryReset = isoFormatter.string(from: now.addingTimeInterval(2 * 24 * 3600 + 4 * 3600))
        let tertiaryReset = isoFormatter.string(from: now.addingTimeInterval(6 * 3600))

        let timeFmt = Self.frameTimeFormatter
        timeFmt.timeZone = Settings.shared.effectiveTimeZone()
        let localTime = timeFmt.string(from: now)
        let tzOffsetMinutes = Settings.shared.effectiveTimeZone().secondsFromGMT(for: now) / 60

        func rowTitle(_ index: Int) -> String {
            if provider.usesModelRows {
                return provider.defaultRowTitle(at: index)
            }
            switch index {
            case 0: return "Test Session"
            case 1: return "Test Weekly"
            default: return "Test Extra"
            }
        }

        let rowsPayload: [[String: Any]] = [
            [
                "id": "primary",
                "title": rowTitle(0),
                "usedPercent": 42,
                "resetsAt": primaryReset,
                "windowMinutes": 300
            ],
            [
                "id": "secondary",
                "title": rowTitle(1),
                "usedPercent": 68,
                "resetsAt": secondaryReset,
                "windowMinutes": 10080
            ],
            [
                "id": "tertiary",
                "title": rowTitle(2),
                "usedPercent": 17,
                "resetsAt": tertiaryReset,
                "windowMinutes": 1440
            ],
        ]

        let envelope: [String: Any] = [
            "schemaVersion": Self.serialSchemaVersion,
            "frameId": frameId,
            "sentAt": nowISO,
            "time": nowISO,
            "displayTime": localTime,
            "tzOffsetMinutes": tzOffsetMinutes,
            "data": [
                [
                    "source": "diagnostic",
                    "provider": activeProvider,
                    "usage": [
                        "primary": [
                            "usedPercent": 42,
                            "resetsAt": primaryReset,
                            "windowMinutes": 300
                        ],
                        "secondary": [
                            "usedPercent": 68,
                            "resetsAt": secondaryReset,
                            "windowMinutes": 10080
                        ],
                        "tertiary": [
                            "usedPercent": 17,
                            "resetsAt": tertiaryReset,
                            "windowMinutes": 1440
                        ],
                        "rows": rowsPayload,
                        "loginMethod": "AI Monitor Test"
                    ]
                ]
            ]
        ]

        do {
            let jsonData = try JSONSerialization.data(withJSONObject: Self.withViewIndex(envelope, viewIndex))
            guard let jsonString = String(data: jsonData, encoding: .utf8) else { return false }
            let receipt = serialPort.sendJSONAndWaitForFrameAck(jsonString, frameId: frameId)
            let accepted = registerFrameReceipt(receipt, source: "diagnostic")
            if accepted {
                lastUpdateDate = Date()
                onUpdate?()
            }
            NSLog("[Serial] Sent diagnostic test frame #%d (%d bytes) provider=%@",
                  frameId, jsonData.count, activeProvider)

            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                self?.sendLastUsageSnapshotIfAvailable()
            }
            return accepted
        } catch {
            NSLog("[Serial] Diagnostic JSON encode error: %@", error.localizedDescription)
            return false
        }
    }

    /// Sendet den aktuellen Brightness-Wert (0..100) an den ESP32.
    /// `persist=false` nutzt neue Firmware als Live-Preview ohne NVS-Write.
    func sendBrightnessToESP32(_ percent: Int, persist: Bool = true) {
        let clamped = max(5, min(100, percent))
        Settings.shared.lastKnownBrightness = clamped
        guard serialPort.isReadyForCommands else { return }
        if !persist && !firmwareSupportsBrightnessPreview() {
            return
        }
        let cmd = "{\"cmd\":\"set_brightness\",\"value\":\(clamped),\"persist\":\(persist ? "true" : "false")}"
        if serialPort.sendJSON(cmd) {
            NSLog("[Serial] Sent set_brightness: %d persist=%@", clamped, persist ? "true" : "false")
        }
    }

    func sendStandbyToESP32() {
        guard serialPort.isReadyForCommands else { return }
        if serialPort.sendJSON("{\"cmd\":\"standby\"}") {
            NSLog("[Serial] Sent standby")
        }
    }

    /// Falls CodexBar-Daten vorliegen, wird der letzte Snapshot direkt an den
    /// ESP32 gesendet — ohne auf den nächsten Heartbeat zu warten. Verwendet
    /// von allen set_*-Commands und beim Serial-Connect, um Delay zu minimieren.
    fileprivate func sendLastUsageSnapshotIfAvailable() {
        // Gebuendelt: beim Verbinden feuern set_theme/language/orientation/
        // brightness kurz hintereinander und riefen das hier jeweils direkt auf
        // — das ergab vier identische Frames.
        scheduleUsageSend()
    }

    /// Buendelt schnell aufeinanderfolgende Zustandswechsel zu einem Frame.
    ///
    /// 120 ms sind kurz genug, dass der Lade-Hinweis beim Provider-Wechsel
    /// weiterhin praktisch sofort erscheint, fassen aber die Kette
    /// „Wechsel -> Abruf laeuft -> Ergebnis" zusammen, wenn sie schneller
    /// durchlaeuft. Ein 3-Sekunden-Abruf wird dadurch NICHT verschluckt — der
    /// Lade-Hinweis geht raus und das Ergebnis spaeter als eigener Frame.
    private func scheduleUsageSend() {
        pendingUsageSend?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingUsageSend = nil
            self.sendUsageToESP32()
        }
        pendingUsageSend = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func observeIntelligentSources(views: [String]) {
        intelligentViews.observe(codexBar, views: views)
        for provider in pollingViewProviders where provider != codexBar.provider && views.contains(provider) {
            if let source = viewSources[provider] {
                intelligentViews.observe(source, views: views)
            }
        }
        intelligentViews.observeClaudeCode(
            waiting: ClaudeCodeWindow.shared.waiting(now: Date()), views: views)
    }

    private func applyIntelligentView() {
        guard Settings.shared.displayViewMode == "intelligent",
              serialPort.isReadyForCommands, firmwareSupportsViews(), viewsConfigured,
              configuredConnectionGeneration == serialPort.connectionGeneration,
              !(Settings.shared.displayViews.contains { DisplayPlugins.id(from: $0) != nil }
                && connectedFirmwareLacksPluginScenes),
              let next = intelligentViews.choose(active: Settings.shared.activeDisplayView) else { return }
        Settings.shared.activeDisplayView = next
        let current = Settings.shared.displayViews[next]
        if current != Settings.clockView, DisplayPlugins.id(from: current) == nil,
           current != codexBar.provider {
            switchMainProvider(to: current)
        }
        sendViewsToESP32()
        onUpdate?()
    }

    fileprivate func sendUsageToESP32() {
        if Settings.shared.displayViewMode == "intelligent" {
            let views = Settings.shared.displayViews
            observeIntelligentSources(views: views)
            applyIntelligentView()
        }
        // Keep assigned plugin data ready even while USB is disconnected.
        // onChange schedules a fresh frame when a fetch completes.
        DisplayPlugins.shared.refresh(views: Settings.shared.displayViews)
        guard serialPort.isReadyForCommands else { return }
        if firmwareSupportsViews() {
            if Settings.shared.displayViews.contains(where: { DisplayPlugins.id(from: $0) != nil })
                && connectedFirmwareLacksPluginScenes { return }
            sendViewFramesToESP32()
            return
        }
        // Kein Eintrag heisst NICHT „nichts tun". Vorher kehrte die Funktion
        // hier einfach zurueck — das Display zeigte dann weiter die Werte des
        // zuvor gewaehlten Providers, obwohl der neue gar keine Daten liefert.
        // Stattdessen geht ein Hinweis-Frame raus.
        guard let entry = codexBar.lastEntry else {
            sendNoticeToESP32()
            return
        }

        let frameId = allocateFrameId()
        transmitUsage(buildUsageEnvelope(entry: entry, source: codexBar, frameId: frameId, viewIndex: nil),
                      frameId: frameId)
    }

    private func transmitUsage(_ built: BuiltUsageEnvelope, frameId: Int) {
        // Envelope + Serialisierung laufen hier auf dem Main-Thread (schnell,
        // liest State gefahrlos). Nur der blockierende send+ACK wird auf die
        // serielle Queue ausgelagert; das Ergebnis-Handling (State/UI) kehrt
        // auf den Main-Thread zurueck.
        let jsonData: Data
        do {
            jsonData = try JSONSerialization.data(withJSONObject: built.dict)
        } catch {
            NSLog("[Serial] JSON encode error: %@", error.localizedDescription)
            return
        }
        guard let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        serialSendQueue.async { [weak self] in
            guard let self = self else { return }
            let receipt = self.serialPort.sendJSONAndWaitForFrameAck(jsonString, frameId: frameId)
            DispatchQueue.main.async {
                if self.registerFrameReceipt(receipt, source: "usage") {
                    self.lastUpdateDate = Date()
                    NSLog("[Serial] Sent usage frame #%d (%d bytes) provider=%@ s=%d%% w=%d%% t=%d%% rows=%d",
                          frameId, jsonData.count, built.activeProvider,
                          built.primaryPercent, built.secondaryPercent, built.tertiaryPercent, built.rowCount)
                }
            }
        }
    }

    /// Macht Text fuer das ESP32-Display darstellbar.
    ///
    /// Die Firmware nutzt die eingebauten LVGL-Montserrat-Fonts. Die enthalten
    /// nur ASCII — Umlaute und typografische Zeichen wie „…" erscheinen als
    /// leere Kaestchen. Genau deshalb kommt in localization.cpp der Firmware
    /// kein einziger Umlaut vor. Damit das nicht bei jedem neuen Text erneut
    /// auffaellt, wird hier zentral transliteriert statt sich auf Disziplin zu
    /// verlassen.
    static func displaySafeText(_ text: String) -> String {
        var out = text
        let map: [(String, String)] = [
            ("ä", "ae"), ("ö", "oe"), ("ü", "ue"),
            ("Ä", "Ae"), ("Ö", "Oe"), ("Ü", "Ue"),
            ("ß", "ss"),
            ("…", "..."), ("–", "-"), ("—", "-"),
            ("„", "\""), ("“", "\""), ("”", "\""), ("‚", "'"), ("‘", "'"), ("’", "'"),
            ("·", "-"), ("→", "->"),
        ]
        for (from, to) in map {
            out = out.replacingOccurrences(of: from, with: to)
        }
        // Alles, was danach noch ausserhalb von druckbarem ASCII liegt, fliegt
        // raus — lieber ein fehlendes Zeichen als ein Kaestchen.
        return String(out.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F })
    }

    /// Sendet einen Hinweis-Frame, wenn fuer den aktiven Provider keine Daten
    /// vorliegen (z. B. Antigravity-IDE nicht gestartet, CLI fehlt).
    ///
    /// Das Envelope traegt dieselbe Struktur wie ein Usage-Frame, aber mit
    /// leeren Zeilen und einem `notice`-Text. Firmware ab v2.15.0 rendert den
    /// Text; aeltere Firmware ignoriert das unbekannte Feld und zeigt durch die
    /// leeren Zeilen zumindest keine falschen Zahlen mehr.
    fileprivate func sendNoticeToESP32(source: CodexBarSource? = nil, viewIndex: Int? = nil) {
        guard serialPort.isReadyForCommands else { return }
        let codexBar = source ?? self.codexBar
        // Laeuft gerade ein Abruf ohne vorhandene Daten, ist nichts kaputt —
        // dann „Lädt …" statt einer Fehlermeldung. Ohne diesen Zweig bliebe in
        // den 1–4 s des CLI-Aufrufs das Bild des vorherigen Providers stehen.
        let rawNotice: String
        if let statusNotice = codexBar.status.displayNotice {
            rawNotice = statusNotice
        } else if codexBar.isLoadingWithoutData {
            rawNotice = CodexBarStatus.loadingNotice
        } else {
            return
        }
        let notice = Self.displaySafeText(rawNotice)

        let provider = CodexBarProvider.normalized(codexBar.provider)
        let frameId = allocateFrameId()
        let now = Date()
        let nowISO = Self.frameISOFormatter.string(from: now)
        let timeFmt = Self.frameTimeFormatter
        timeFmt.timeZone = Settings.shared.effectiveTimeZone()

        let envelope: [String: Any] = Self.withViewIndex([
            "schemaVersion": Self.serialSchemaVersion,
            "frameId": frameId,
            "sentAt": nowISO,
            "time": nowISO,
            "displayTime": timeFmt.string(from: now),
            "tzOffsetMinutes": Settings.shared.effectiveTimeZone().secondsFromGMT(for: now) / 60,
            "data": [
                [
                    "source": "codexbar",
                    "provider": provider.rawValue,
                    "notice": notice,
                    "fetching": codexBar.isFetching,
                    "usage": [
                        "rows": [] as [[String: Any]],
                        "loginMethod": provider.loginLabel
                    ]
                ]
            ]
        ], viewIndex)

        guard let jsonData = try? JSONSerialization.data(withJSONObject: envelope),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        serialSendQueue.async { [weak self] in
            guard let self = self else { return }
            let receipt = self.serialPort.sendJSONAndWaitForFrameAck(jsonString, frameId: frameId)
            DispatchQueue.main.async {
                if self.registerFrameReceipt(receipt, source: "notice") {
                    NSLog("[Serial] Sent notice frame #%d provider=%@ notice=%@",
                          frameId, provider.rawValue, notice)
                }
            }
        }
    }

    /// Ergebnis von `buildUsageEnvelope`: das fertige Wire-Dictionary plus die
    /// Kennzahlen, die `sendUsageToESP32` nur fuer sein Log braucht.
    private struct BuiltUsageEnvelope {
        let dict: [String: Any]
        let activeProvider: String
        let primaryPercent: Int
        let secondaryPercent: Int
        let tertiaryPercent: Int
        let rowCount: Int
    }

    /// Baut den JSON-Envelope fuer einen CodexBar-Eintrag — seiteneffektfreie
    /// Konstruktion, exakt das Format, das zuvor inline in sendUsageToESP32
    /// erzeugt wurde (Wire-kompatibel).
    private func buildUsageEnvelope(entry: CodexBarEntry, source: CodexBarSource, frameId: Int, viewIndex: Int?) -> BuiltUsageEnvelope {
        // Provider aus der Source (normalisiert), nicht direkt aus Settings —
        // das hält Envelope und tatsächlich gelesene Daten konsistent.
        let provider = CodexBarProvider.normalized(source.provider)
        let activeProvider = provider.rawValue
        let fetching = source.isFetching
        let loginMethodLabel = provider.loginLabel

        let percentMode = Settings.shared.usagePercentDisplayMode

        func toDisplayPercentFromUsed(_ used: Int) -> Int {
            let clampedUsed = max(0, min(100, used))
            switch percentMode {
            case .used:
                return clampedUsed
            case .remaining:
                return 100 - clampedUsed
            }
        }

        func toDisplayPercentFromRow(windowUsed: Int, rowPercentLeft: Double?) -> Int {
            if let leftRaw = rowPercentLeft {
                let left = max(0, min(100, Int(leftRaw.rounded())))
                switch percentMode {
                case .used:
                    return 100 - left
                case .remaining:
                    return left
                }
            }
            return toDisplayPercentFromUsed(windowUsed)
        }

        let primaryUsed = Int((entry.primary?.usedPercent ?? 0).rounded())
        let secondaryUsed = Int((entry.secondary?.usedPercent ?? 0).rounded())
        let tertiaryUsed = Int((entry.tertiary?.usedPercent ?? 0).rounded())
        let primaryPercent = toDisplayPercentFromUsed(primaryUsed)
        let secondaryPercent = toDisplayPercentFromUsed(secondaryUsed)
        let tertiaryPercent = toDisplayPercentFromUsed(tertiaryUsed)
        let primaryResetsAt = entry.primary?.resetsAt ?? ""
        let secondaryResetsAt = entry.secondary?.resetsAt ?? ""
        let tertiaryResetsAt = entry.tertiary?.resetsAt ?? ""
        // Fehlende Fensterlaengen provider-spezifisch ergaenzen (Copilot
        // liefert grundsaetzlich keine, Cursor je nach Plan).
        let primaryWindow = entry.primary?.windowMinutes ?? provider.defaultWindowMinutes(at: 0)
        let secondaryWindow = entry.secondary?.windowMinutes ?? provider.defaultWindowMinutes(at: 1)
        let tertiaryWindow = entry.tertiary?.windowMinutes ?? provider.defaultWindowMinutes(at: 2)

        let isoFormatter = Self.frameISOFormatter
        let now = Date()
        let nowISO = isoFormatter.string(from: now)

        let timeFmt = Self.frameTimeFormatter
        // Ab v1.12.0 berücksichtigt `displayTime` die im Settings-Fenster
        // gewählte Zeitzone. „auto" folgt weiterhin der System-Zeitzone.
        timeFmt.timeZone = Settings.shared.effectiveTimeZone()
        let localTime = timeFmt.string(from: now)
        let tzOffsetMinutes = Settings.shared.effectiveTimeZone().secondsFromGMT(for: now) / 60

        func defaultRowTitle(_ index: Int) -> String {
            provider.defaultRowTitle(at: index)
        }

        let windows: [CodexBarWindow?] = [entry.primary, entry.secondary, entry.tertiary]
        var rowsPayload: [[String: Any]] = []
        var rowsById: [String: CodexBarUsageRow] = [:]
        for row in (entry.usageRows ?? []) {
            guard let id = row.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !id.isEmpty else { continue }
            rowsById[id] = row
        }

        if provider.usesModelRows {
            // Ab v1.24.0 kommen die Modell-Kontingente aus `extraRateWindows`
            // des CodexBar-CLI (z. B. „Gemini 5-hour", „Claude/GPT weekly") —
            // inklusive der Titel. Die frueheren festen Titel (Claude / Gemini
            // Pro / Gemini Flash) passten nicht mehr zu dem, was geliefert wird.
            if let extras = entry.extraWindows, !extras.isEmpty {
                for extra in extras.prefix(3) {
                    let used = Int(extra.window.usedPercent.rounded())
                    rowsPayload.append([
                        "id": extra.id,
                        "title": extra.title,
                        "usedPercent": toDisplayPercentFromUsed(used),
                        "resetsAt": extra.window.resetsAt ?? "",
                        "windowMinutes": extra.window.windowMinutes ?? 0
                    ])
                }
            } else {
                let antigravityIds = ["primary", "secondary", "tertiary"]
                for idx in 0..<3 {
                    let id = antigravityIds[idx]
                    let w = (idx < windows.count) ? windows[idx] : nil
                    let used = Int((w?.usedPercent ?? 0).rounded())
                    let row = rowsById[id]
                    let displayPercent = toDisplayPercentFromRow(windowUsed: used, rowPercentLeft: row?.percentLeft)

                    rowsPayload.append([
                        "id": id,
                        "title": defaultRowTitle(idx),
                        "usedPercent": displayPercent,
                        "resetsAt": w?.resetsAt ?? "",
                        "windowMinutes": w?.windowMinutes ?? 0
                    ])
                }
            }
        } else {
            if let rows = entry.usageRows, !rows.isEmpty {
                for (idx, row) in rows.prefix(3).enumerated() {
                    let fallbackWindow: CodexBarWindow? = (idx < windows.count) ? windows[idx] : nil
                    let fallbackUsed = Int((fallbackWindow?.usedPercent ?? 0).rounded())
                    let displayPercent = toDisplayPercentFromRow(windowUsed: fallbackUsed, rowPercentLeft: row.percentLeft)

                    let title = (row.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? row.title!
                        : defaultRowTitle(idx)

                    rowsPayload.append([
                        "id": row.id ?? "row\(idx)",
                        "title": title,
                        "usedPercent": displayPercent,
                        "resetsAt": fallbackWindow?.resetsAt ?? "",
                        "windowMinutes": fallbackWindow?.windowMinutes ?? 0
                    ])
                }
            }

            if rowsPayload.isEmpty {
                for idx in 0..<3 {
                    guard idx < windows.count, let w = windows[idx] else { continue }
                    let used = Int(w.usedPercent.rounded())
                    let displayPercent = toDisplayPercentFromUsed(used)
                    rowsPayload.append([
                        "id": "row\(idx)",
                        "title": defaultRowTitle(idx),
                        "usedPercent": displayPercent,
                        "resetsAt": w.resetsAt ?? "",
                        "windowMinutes": w.windowMinutes ?? provider.defaultWindowMinutes(at: idx)
                    ])
                }
            }

            // CodexBar liefert provider-spezifische Zusatzlimits nicht in
            // primary/secondary/tertiary, sondern in extraRateWindows. Bei
            // Claude ist das aktuell z. B. das separate Wochenlimit fuer
            // Fable. Diese Fenster gingen bisher auf dem Weg zum ESP32
            // verloren, obwohl CodexBarSource sie bereits eingelesen hatte.
            if rowsPayload.count < 3, let extras = entry.extraWindows {
                for extra in extras.prefix(3 - rowsPayload.count) {
                    let used = Int(extra.window.usedPercent.rounded())
                    rowsPayload.append([
                        "id": extra.id,
                        "title": extra.title,
                        "usedPercent": toDisplayPercentFromUsed(used),
                        "resetsAt": extra.window.resetsAt ?? "",
                        "windowMinutes": extra.window.windowMinutes ?? 0
                    ])
                }
            }
        }

        // Nur Fenster senden, die CodexBar tatsaechlich geliefert hat. Zuvor
        // wurden fehlende Fenster als 0 % (im Restmodus sogar 100 %) serialisiert.
        // Besonders beim Codex-OAuth-Fallback sah das wie ein echter Stand aus,
        // obwohl lediglich kein Session-Fenster vorhanden war.
        // `percentMode` sagt dem Gerät, ob `usedPercent` verbraucht oder
        // verbleibend meint; die Tempo-Marke auf dem S3 läuft danach.
        var usagePayload: [String: Any] = [
            "rows": rowsPayload,
            "loginMethod": loginMethodLabel,
            "percentMode": percentMode.rawValue
        ]
        if entry.primary != nil {
            usagePayload["primary"] = [
                "usedPercent": primaryPercent,
                "resetsAt": primaryResetsAt,
                "windowMinutes": primaryWindow
            ]
        }
        if entry.secondary != nil {
            usagePayload["secondary"] = [
                "usedPercent": secondaryPercent,
                "resetsAt": secondaryResetsAt,
                "windowMinutes": secondaryWindow
            ]
        }
        if entry.tertiary != nil {
            usagePayload["tertiary"] = [
                "usedPercent": tertiaryPercent,
                "resetsAt": tertiaryResetsAt,
                "windowMinutes": tertiaryWindow
            ]
        }

        // Zusatz-Credits als Kennzeichen statt Balken. `balance` nur, wenn
        // CodexBar den Stand lesen durfte (Workspace-Stand nur fuer Admins).
        if let credits = entry.credits {
            var creditsPayload: [String: Any] = ["available": credits.available]
            if let balance = credits.balance {
                creditsPayload["balance"] = (balance * 100).rounded() / 100
            }
            usagePayload["credits"] = creditsPayload
        }
        if let reset = entry.resetCredits {
            usagePayload["resetCredits"] = [
                "count": reset.count,
                "nextExpiresAt": reset.nextExpiresAt ?? ""
            ]
        }

        // JSON-Envelope: strukturgleich zum alten Format, ab v1.10.0 mit
        // `provider`-Feld (FW v2.9.0 rendert darauf das Header-Label; ältere FW
        // ignoriert unbekannte Felder und zeigt „CLAUDE" statisch).
        let envelope: [String: Any] = [
            "schemaVersion": Self.serialSchemaVersion,
            "frameId": frameId,
            "sentAt": nowISO,
            "time": nowISO,
            "displayTime": localTime,
            "tzOffsetMinutes": tzOffsetMinutes,
            "data": [
                [
                    "source": "codexbar",
                    "provider": activeProvider,
                    // Laeuft parallel ein Abruf? Dann zeigt das Display sein
                    // Refresh-Symbol im Kopf — wichtig, wenn hier gerade noch
                    // zwischengespeicherte Werte stehen.
                    "fetching": fetching,
                    "usage": usagePayload
                ]
            ]
        ]

        return BuiltUsageEnvelope(
            dict: Self.withViewIndex(envelope, viewIndex),
            activeProvider: activeProvider,
            primaryPercent: primaryPercent,
            secondaryPercent: secondaryPercent,
            tertiaryPercent: tertiaryPercent,
            rowCount: rowsPayload.count
        )
    }
}

// ============================================================
// MARK: - App Delegate
// ============================================================

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    var monitor: UsageMonitor!
    var settingsController: SettingsWindowController!
    var appearanceObservation: NSKeyValueObservation?
    var firmwareCheckTimer: Timer?
    var appUpdateCheckTimer: Timer?
    private var menuBarStatusItem: NSStatusItem?
    private var menuBarQuickMenuObservation: NSObjectProtocol?
    private var updateChannelObservation: NSObjectProtocol?
    private var shownFirmwareUpdateNoticeKeys = Set<String>()
    /// Flash, der schon automatisch korrigiert wurde. Liegt die Erkennung
    /// daneben, flasht die App so nicht endlos hin und her.
    private var panelCorrectionFlashAt: Date?
    /// Laufendes Nachflashen: welche Variante nicht passte und welche jetzt
    /// aufgespielt wird. Meldet sich das Board danach mit der neuen Variante,
    /// nennt ein Hinweis beide.
    private var pendingPanelCorrection: (from: String, to: String)?
    /// Flash, bei dem die App die CYD-Variante selbst gewaehlt hat (Standard,
    /// weil nur der Chip bekannt war). Nur diese Wahl darf sie auf blossen
    /// Verdacht („noreply") hin korrigieren.
    private var autoPickedFlashAt: Date?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Best-effort Aufraeumen der alten Keychain-Eintraege (Anthropic OAuth Cache).
        cleanupLegacyKeychainEntry()

        // UsageMonitor initialisieren
        monitor = UsageMonitor()
        monitor.onUpdate = { [weak self] in
            self?.settingsController?.update()
        }
        monitor.onOutdatedFirmwareDetected = { [weak self] deviceName, installedVersion, latestVersion in
            self?.presentFirmwareUpdateNotice(deviceName: deviceName,
                                              installedVersion: installedVersion,
                                              latestVersion: latestVersion)
        }
        monitor.onPanelReported = { [weak self] panel, variant in
            self?.handlePanelReport(panel: panel, firmwareVariant: variant)
        }
        monitor.start()

        // Firmware + App-Update Manager
        FirmwareManager.shared.onUpdate = { [weak self] in self?.settingsController?.update() }
        if Settings.shared.pendingFirmwareCheckAfterAppUpdate {
            Settings.shared.pendingFirmwareCheckAfterAppUpdate = false
            Settings.shared.lastFirmwareCheck = nil
            FirmwareManager.shared.latestRelease = nil
            FirmwareManager.shared.downloadedBinPath = nil
            NSLog("[Update] App was just updated; forcing firmware update check")
        }
        checkFirmwareUpdate()
        scheduleFirmwareCheckTimer()

        AppUpdateManager.shared.onUpdate = { [weak self] in self?.settingsController?.update() }
        checkAppUpdate()
        scheduleAppUpdateCheckTimer()

        menuBarQuickMenuObservation = NotificationCenter.default.addObserver(
            forName: .settingsMenuBarQuickMenuChanged,
            object: Settings.shared,
            queue: .main
        ) { [weak self] _ in
            self?.refreshMenuBarQuickMenu()
        }

        updateChannelObservation = NotificationCenter.default.addObserver(
            forName: .settingsUpdateChannelChanged,
            object: Settings.shared,
            queue: .main
        ) { [weak self] _ in
            AppUpdateManager.shared.latestRelease = nil
            FirmwareManager.shared.latestRelease = nil
            FirmwareManager.shared.downloadedBinPath = nil
            self?.checkAppUpdate()
            self?.checkFirmwareUpdate()
            self?.settingsController?.update()
        }

        // macOS-Appearance-Observer (für themeMode=system)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            if Settings.shared.themeMode == "system" {
                self?.monitor.sendThemeToESP32()
            }
        }

        // Unsichtbares Shortcut-Menue: macOS rendert unter .accessory/LSUIElement
        // keine System-Menueleiste, liest aber Key-Equivalents aus NSApp.mainMenu.
        // Daher legen wir ein minimales Menue an, das nie gezeigt wird, aber ⌘Q
        // (Beenden) und ⌘W (Fenster schliessen) funktionsfaehig haelt.
        installShortcutMenu()

        // Settings-Fenster bauen + initial zeigen. App-Aktionen (Über, Updates)
        // liegen direkt im Footer — kein sichtbarer Main-Menu-Pfad.
        settingsController = SettingsWindowController()
        settingsController.monitor = monitor
        settingsController.show()
        refreshMenuBarQuickMenu()

        NSLog("[App] AI Monitor v%@ started (LSUIElement, CodexBar source)", kAppVersion)
    }

    /// Wird aufgerufen, wenn die App aus Spotlight/Finder erneut gestartet wird.
    /// Liefert true und öffnet das Settings-Fenster.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        settingsController?.show()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor?.sendStandbyToESP32()
        monitor?.stop()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenuBarQuickMenu(menu)
    }

    private func refreshMenuBarQuickMenu() {
        if Settings.shared.menuBarQuickMenuEnabled {
            ensureMenuBarStatusItem()
        } else {
            removeMenuBarStatusItem()
        }
    }

    private func ensureMenuBarStatusItem() {
        if menuBarStatusItem != nil {
            if let menu = menuBarStatusItem?.menu {
                rebuildMenuBarQuickMenu(menu)
            }
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = item.button else { return }

        if let image = NSImage(named: "MenuBarIconTemplate") {
            image.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
        } else {
            button.title = "AI"
        }
        button.toolTip = "AI Monitor"

        let menu = NSMenu(title: "AI Monitor")
        menu.delegate = self
        item.menu = menu
        menuBarStatusItem = item
        rebuildMenuBarQuickMenu(menu)
    }

    private func removeMenuBarStatusItem() {
        if let item = menuBarStatusItem {
            NSStatusBar.system.removeStatusItem(item)
        }
        menuBarStatusItem = nil
    }

    private func rebuildMenuBarQuickMenu(_ menu: NSMenu) {
        menu.autoenablesItems = false
        menu.removeAllItems()

        let currentProvider = CodexBarProvider.normalized(Settings.shared.selectedProvider)
        for provider in CodexBarProvider.allCases {
            let item = NSMenuItem(title: provider.displayLabel,
                                  action: #selector(selectMenuBarProvider(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = provider.rawValue as NSString
            item.state = provider == currentProvider ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Einstellungen",
                                      action: #selector(openSettingsFromMenu),
                                      keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("app.quit"),
                                  action: #selector(NSApplication.terminate(_:)),
                                  keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        menu.addItem(quitItem)
    }

    @objc private func selectMenuBarProvider(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        monitor.setSelectedProvider(raw)
        settingsController?.update()
        refreshMenuBarQuickMenu()
    }

    @objc private func openSettingsFromMenu() {
        settingsController?.show()
    }

    @objc private func showAboutFromMenu() {
        settingsController?.showAbout()
    }

    @objc private func showSectionFromMenu(_ sender: NSMenuItem) {
        guard let section = SettingsWindowController.SettingsSection(rawValue: sender.tag) else { return }
        settingsController?.show()
        settingsController?.showSection(section)
    }

    // ---- App-Menue (sichtbar, sobald das Einstellungsfenster aktiv ist) ----

    private func installShortcutMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "AI Monitor")

        // HIG: „Display the About menu item first. Include a separator after
        // the About menu item so that it appears by itself in a group."
        let aboutItem = NSMenuItem(title: L("app.about"),
                                   action: #selector(showAboutFromMenu),
                                   keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())

        // HIG: Einstellungen gehoeren ins App-Menue, Shortcut ⌘,
        let settingsItem = NSMenuItem(title: L("app.settings"),
                                      action: #selector(openSettingsFromMenu),
                                      keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: L("app.quit"),
                                  action: #selector(NSApplication.terminate(_:)),
                                  keyEquivalent: "q")
        quitItem.keyEquivalentModifierMask = [.command]
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        // HIG: „For apps with tab-style navigation, consider adding each tab as
        // a menu item in the View menu [...] consider assigning key bindings to
        // each tab." Unter .accessory rendert macOS das Menue zwar nicht, liest
        // aber die Key-Equivalents — ⌘1 bis ⌘5 funktionieren also.
        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "Darstellung")
        for section in SettingsWindowController.SettingsSection.allCases {
            let item = NSMenuItem(title: section.title,
                                  action: #selector(showSectionFromMenu(_:)),
                                  keyEquivalent: String(section.rawValue + 1))
            item.keyEquivalentModifierMask = [.command]
            item.tag = section.rawValue
            item.target = self
            viewMenu.addItem(item)
        }
        viewMenuItem.submenu = viewMenu

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Fenster")

        let closeItem = NSMenuItem(title: "Schließen",
                                   action: #selector(NSWindow.performClose(_:)),
                                   keyEquivalent: "w")
        closeItem.keyEquivalentModifierMask = [.command]
        windowMenu.addItem(closeItem)

        windowMenuItem.submenu = windowMenu
        NSApp.mainMenu = mainMenu
    }

    // ---- Firmware Check Timer ----

    func scheduleFirmwareCheckTimer() {
        firmwareCheckTimer = Timer.scheduledTimer(withTimeInterval: kFirmwareCheckInterval, repeats: true) { [weak self] _ in
            self?.checkFirmwareUpdate()
        }
    }

    func checkFirmwareUpdate() {
        if let lastCheck = Settings.shared.lastFirmwareCheck,
           Date().timeIntervalSince(lastCheck) < kFirmwareCheckInterval,
           FirmwareManager.shared.latestRelease != nil {
            FirmwareManager.shared.onUpdate?()
            monitor?.checkConnectedFirmwareVersionForUpdateNotice()
            return
        }
        FirmwareManager.shared.checkForUpdate { [weak self] _ in
            self?.monitor?.checkConnectedFirmwareVersionForUpdateNotice()
        }
    }

    // ---- App Update Timer ----

    func scheduleAppUpdateCheckTimer() {
        appUpdateCheckTimer = Timer.scheduledTimer(withTimeInterval: kAppUpdateCheckInterval, repeats: true) { [weak self] _ in
            self?.checkAppUpdate()
        }
    }

    func checkAppUpdate() {
        if let lastCheck = Settings.shared.lastAppUpdateCheck,
           Date().timeIntervalSince(lastCheck) < kAppUpdateCheckInterval,
           AppUpdateManager.shared.latestRelease != nil {
            AppUpdateManager.shared.onUpdate?()
            return
        }
        AppUpdateManager.shared.checkForUpdate { _ in }
    }

    // ---- Actions, vom Settings-Fenster aufgerufen ----

    /// Flash mit automatischer Board-Erkennung.
    /// Ablauf:
    ///   1. Release muss bekannt sein → sonst Warn-Alert.
    ///   2. Port muss verbunden sein → sonst Warn-Alert.
    ///   3. Laeuft schon AI-Monitor-Firmware, meldet sie ihre Display-Variante
    ///      (get_info `display`). Dann nur noch bestaetigen, keine Auswahl.
    ///   4. Sonst (fremde Firmware, Variante unbekannt) den Chip per esptool
    ///      auslesen: ESP32-S3 → Guition-Board, fertig. ESP32 → einer der
    ///      beiden CYDs; welches Panel verbaut ist, verraet der Chip nicht,
    ///      deshalb bleibt dort die Auswahl ILI9341/ST7789.
    ///   5. Variantenspezifisches Asset herunterladen (falls nicht gecached),
    ///      Variant im Profil persistieren, flashen.
    func runFirmwareFlash() {
        let fw = FirmwareManager.shared
        guard fw.latestRelease != nil else {
            alert(title: L("release.none.title"), info: L("release.none.info"), style: .warning)
            return
        }
        guard let port = monitor.serialPort.connectedPort else {
            alert(title: L("esp32.none.title"), info: L("esp32.none.info"), style: .warning); return
        }
        guard !fw.isFlashing && !fw.isDownloading && !fw.isDetectingChip else { return }

        // Das ausgelesene Panel schlaegt die gemeldete Firmware-Variante: laeuft
        // die falsche Variante, flasht das Update gleich die richtige.
        let reportedVariant: String? = {
            guard monitor.serialPort.state == .connected else { return nil }
            if let panel = monitor.serialPort.devicePanel, kFlashablePanels.contains(panel) { return panel }
            return DeviceRegistry.shared.currentProfile()?.displayVariant
        }()
        if let variant = reportedVariant, flashPreflight(port: port).canStart,
           variant != kDisplayVariantST7701 || fw.releaseHasAsset(for: kDisplayVariantST7701) {
            confirmFlash(port: port, variant: variant)
            return
        }

        // Ohne esptool gibt es nichts zu erkennen; der Dialog zeigt dann,
        // was fehlt.
        guard fw.resolveEsptool() != nil else {
            presentFlashDialog(port: port, detectedChip: nil)
            return
        }
        monitor.serialPort.stopScanning()
        fw.detectChip(port: port) { [weak self] chip in
            guard let self = self else { return }
            self.monitor.serialPort.startScanning()
            if chip?.esptoolName == kFirmwareChipESP32S3.esptoolName,
               fw.releaseHasAsset(for: kDisplayVariantST7701),
               self.flashPreflight(port: port).canStart {
                // Fuer den S3 gibt es genau ein Image — nichts zu waehlen.
                self.confirmFlash(port: port, variant: kDisplayVariantST7701, detectedByChip: true)
            } else if chip?.esptoolName == kFirmwareChipESP32.esptoolName,
                      fw.releaseDetectsPanel,
                      self.flashPreflight(port: port).canStart {
                // Einer der CYDs. Die Firmware liest ihr Panel nach dem Start
                // selbst aus; passt es nicht, flasht handlePanelReport nach.
                self.confirmFlash(port: port, variant: kDisplayVariantDefault, detectedCYD: true)
            } else {
                self.presentFlashDialog(port: port, detectedChip: chip)
            }
        }
    }

    private func flashPreflight(port: String) -> (items: [String], canStart: Bool) {
        let fw = FirmwareManager.shared
        let shortPort = (port as NSString).lastPathComponent
        let missingAssets = fw.missingExpectedAssetNames
        let esptoolReady = fw.resolveEsptool() != nil
        let canStart = fw.hasExpectedReleaseAssets && esptoolReady && !fw.isFlashing && !fw.isDownloading
        let items = [
            "USB: \(shortPort) erkannt",
            fw.hasExpectedReleaseAssets
                ? L("flash.pre.files.ok")
                : "Firmware-Dateien fehlen: \(missingAssets.joined(separator: ", "))",
            esptoolReady ? L("flash.pre.tool.ok") : L("flash.pre.tool.missing"),
            L("flash.hint.cable")
        ]
        return (items, canStart)
    }

    /// Kurze Rueckfrage, wenn die Variante feststeht. „Andere Variante …"
    /// fuehrt in den vollen Dialog — etwa wenn das Display nach einem Flash
    /// mit der falschen Variante rauscht.
    private func confirmFlash(port: String, variant: String,
                              detectedByChip: Bool = false, detectedCYD: Bool = false) {
        let fw = FirmwareManager.shared
        let alert = NSAlert()
        alert.messageText = L("flash.confirm.title", fw.latestVersionDisplay)
        alert.informativeText = detectedCYD
            ? L("flash.confirm.cyd")
            : L(detectedByChip ? "flash.confirm.chip" : "flash.confirm.reported",
                displayVariantName(variant))
        alert.informativeText += "\n\n" + L("flash.hint.reset")
        alert.alertStyle = .informational
        alert.addButton(withTitle: L("flash.action.plain"))
        alert.addButton(withTitle: L("common.cancel"))
        // Das S3-Board hat genau ein Panel, dort gibt es nichts umzustellen.
        if variant != kDisplayVariantST7701 {
            alert.addButton(withTitle: L("flash.confirm.other"))
        }
        present(alert) { [weak self] response in
            guard let self = self else { return }
            switch response {
            case .alertFirstButtonReturn:
                // Bewusst der Port von vorhin: nach der Chip-Erkennung verbindet
                // sich der Scanner gerade erst neu.
                self.performFlash(port: port, variant: variant)
                if detectedCYD { self.autoPickedFlashAt = fw.lastFlashAt }
            case .alertThirdButtonReturn:
                self.presentFlashDialog(port: port, detectedChip: firmwareChip(for: variant))
            default:
                break
            }
        }
    }

    /// Voller Dialog mit Variantenwahl. `detectedChip` sperrt die Optionen,
    /// die zum ausgelesenen Chip nicht passen.
    private func presentFlashDialog(port: String, detectedChip: FirmwareChip?) {
        let fw = FirmwareManager.shared
        let profileVariant = DeviceRegistry.shared.currentProfile()?.displayVariant
        var defaultVariant = profileVariant ?? kDisplayVariantDefault
        if let chip = detectedChip, firmwareChip(for: defaultVariant).esptoolName != chip.esptoolName {
            defaultVariant = chip.esptoolName == kFirmwareChipESP32S3.esptoolName
                ? kDisplayVariantST7701 : kDisplayVariantDefault
        }

        let version = fw.latestVersionDisplay != "?" ? fw.latestVersionDisplay : fw.installedVersionDisplay
        let shortPort = (port as NSString).lastPathComponent
        let info = "ESP32 \(shortPort) — Firmware \(version)"
        let preflight = flashPreflight(port: port)
        let warning = preflight.canStart
            ? L("flash.hint.reset")
            : L("flash.hint.reset") + "\n\n" + L("flash.hint.ready")

        FlashDialogController.presentModal(info: info,
                                           defaultVariant: defaultVariant,
                                           preflightItems: preflight.items,
                                           warning: warning,
                                           canStart: preflight.canStart,
                                           s3Available: fw.releaseHasAsset(for: kDisplayVariantST7701),
                                           detectedChip: detectedChip) { [weak self] chosenVariant in
            guard let self = self else { return }
            guard let variant = chosenVariant else { return }  // Abbrechen
            self.performFlash(port: port, variant: variant)
        }
    }

    func chooseLocalFirmware() {
        let serial = monitor.serialPort
        guard let port = serial.connectedPort else {
            alert(title: L("esp32.none.title"), info: L("esp32.none.info"), style: .warning)
            return
        }
        let generation = serial.connectionGeneration
        let panel = NSOpenPanel()
        if let binType = UTType(filenameExtension: "bin") {
            panel.allowedContentTypes = [binType]
        }
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, url.pathExtension.lowercased() == "bin" else { return }
            self?.confirmLocalFirmware(url, port: port, generation: generation)
        }
    }

    private func localFlashTargetIsReady(port: String, generation: Int) -> Bool {
        let fw = FirmwareManager.shared
        guard !fw.isFlashing && !fw.isDownloading && !fw.isDetectingChip else { return false }
        guard monitor.serialPort.connectedPort == port, monitor.serialPort.connectionGeneration == generation else {
            alert(title: L("flash.local.deviceChanged"), info: L("flash.local.retry"), style: .warning)
            return false
        }
        return true
    }

    private func confirmLocalFirmware(_ url: URL, port: String, generation: Int) {
        guard localFlashTargetIsReady(port: port, generation: generation) else { return }
        let serial = monitor.serialPort
        let image = inspectFirmwareImage(at: url)
        let panel = serial.devicePanel.flatMap { kFirmwareAssetByDisplay[$0] == nil ? nil : $0 }
        let board = panel ?? serial.reportedDisplayVariant
        if let message = localFirmwareImageError(image, at: url, variant: board) {
            alert(title: L("flash.local.choose"), info: message, style: .warning)
            return
        }
        guard case .usb(let chip) = image else { return }
        let namedVariant = kFirmwareAssetByDisplay.first { $0.value == url.lastPathComponent.lowercased() }?.key
        if let namedVariant, firmwareChip(for: namedVariant) != chip {
            alert(title: L("flash.local.choose"), info: L("flash.local.nameMismatch", url.lastPathComponent, chip.displayName), style: .warning)
            return
        }
        if let panel, let namedVariant, panel != namedVariant, let expectedFile = kFirmwareAssetByDisplay[panel] {
            alert(title: L("flash.local.choose"), info: L("flash.local.panelMismatch", panel.uppercased(), expectedFile), style: .warning)
            return
        }
        guard FirmwareManager.shared.resolveEsptool() != nil else {
            alert(title: L("flash.err.notool"), info: L("flash.err.toolstart.detail"), style: .warning)
            return
        }
        let start = { [weak self] (variant: String) in
            guard let self, self.localFlashTargetIsReady(port: port, generation: generation) else { return }
            self.performLocalFlash(port: port, variant: variant, path: url.path)
        }
        let shortPort = (port as NSString).lastPathComponent
        let profile = serial.isReadyForCommands ? DeviceRegistry.shared.currentProfile() : nil
        let target = profile.map { "\($0.friendlyName) (\(shortPort))" } ?? shortPort
        if let fileVariant = chip == kFirmwareChipESP32S3 ? kDisplayVariantST7701 : namedVariant {
            let confirmation = NSAlert()
            confirmation.messageText = L("flash.local.confirm")
            confirmation.informativeText = L("flash.local.target", url.lastPathComponent, displayVariantName(fileVariant), target)
                + "\n\n" + L("flash.hint.reset")
            confirmation.addButton(withTitle: L("flashdlg.start"))
            confirmation.addButton(withTitle: L("common.cancel"))
            present(confirmation) { response in
                if response == .alertFirstButtonReturn { start(fileVariant) }
            }
        } else {
            // Both CYD panels use the same chip. A custom filename does not identify the panel.
            let info = "\(url.lastPathComponent) — \(target)"
            FlashDialogController.presentModal(info: info,
                                               defaultVariant: board ?? kDisplayVariantDefault,
                                               preflightItems: [L("flash.local.cyd"), L("flash.hint.cable")],
                                               warning: L("flash.hint.reset"),
                                               canStart: true, s3Available: true,
                                               detectedChip: kFirmwareChipESP32) { chosenVariant in
                if let chosenVariant { start(chosenVariant) }
            }
        }
    }

    private func performLocalFlash(port: String, variant: String, path: String) {
        let fw = FirmwareManager.shared
        fw.beginFlashAttempt(port: port, variant: variant)
        monitor.serialPort.stopScanning()
        fw.flashFirmware(port: port, variant: variant, localPath: path) { [weak self] success, message in
            DispatchQueue.main.async {
                self?.monitor.serialPort.startScanning()
                if success {
                    DeviceRegistry.shared.updateCurrent { $0.displayVariant = variant }
                    self?.monitor.queueDiagnosticTestFrameAfterNextConnect()
                } else {
                    // Bei lokalen Dateien wäre "andere Variante" mit derselben Binärdatei irreführend.
                    self?.alert(title: L("flash.failed.title"), info: message, style: .warning)
                }
            }
        }
    }

    /// Eigentliches Flashen inkl. Download des variantenspezifischen Assets.
    /// Ausgelagert aus `runFirmwareFlash`, damit der Dialog-Callback klar bleibt.
    fileprivate func performFlash(port: String, variant: String) {
        let fw = FirmwareManager.shared
        fw.beginFlashAttempt(port: port, variant: variant)

        // Variant im aktiven Profil persistieren (falls Gerät bekannt ist),
        // damit der Dialog beim naechsten Flash dieselbe Wahl vorauswaehlt.
        // Bei `.foreignFirmware` haben wir keine aktuell gueltige currentMAC-
        // Zuordnung fuer DAS Geraet, das geflasht wird — dort schreibt
        // `resolveDeviceProfile` nach dem naechsten get_info dann den
        // finalen Display-Wert aus der FW. Die User-Wahl ist der Fallback,
        // falls die FW das `display`-Feld nicht liefert (alte FW < 2.10.1).
        DeviceRegistry.shared.updateCurrent { profile in
            profile.displayVariant = variant
        }

        let proceed: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.monitor.serialPort.stopScanning()
            fw.flashFirmware(port: port, variant: variant) { [weak self] success, message in
                DispatchQueue.main.async {
                    self?.monitor.serialPort.startScanning()
                    if success {
                        self?.monitor.queueDiagnosticTestFrameAfterNextConnect()
                    } else {
                        self?.abandonPanelCorrection()
                        self?.presentFlashRecovery(message: message, port: port, variant: variant)
                    }
                }
            }
        }

        // Variantenspezifischer Cache-Check + Download falls noetig.
        if let release = fw.latestRelease,
           fw.checkCachedBin(version: release.tag_name, variant: variant) {
            proceed(); return
        }

        fw.downloadFirmware(variant: variant) { [weak self] success, error in
            DispatchQueue.main.async {
                if success { proceed() }
                else {
                    self?.abandonPanelCorrection()
                    self?.alert(title: L("download.failed"),
                                info: error ?? "Unknown error",
                                style: .warning)
                }
            }
        }
    }

    /// Vergleicht das ausgelesene Panel mit der laufenden Firmware-Variante.
    /// Direkt nach einem Flash aus der App wird ohne Rueckfrage nachgeflasht —
    /// das ist der Normalfall beim ersten Flash eines CYD, bei dem die App nur
    /// den Chip kennt. Sonst gibt es einen Hinweis mit Flash-Knopf.
    private func handlePanelReport(panel: String?, firmwareVariant: String?) {
        if let fixed = pendingPanelCorrection, firmwareVariant == fixed.to {
            pendingPanelCorrection = nil
            settingsController?.showBanner(
                state: .ok,
                title: L("panel.fix.done.title"),
                detail: L("panel.fix.done.detail", displayVariantName(fixed.from), displayVariantName(fixed.to)),
                noticeID: kPanelFixedBannerID)
        }
        guard let panel = panel, let variant = firmwareVariant, panel != variant else {
            settingsController?.dismissBanner(kPanelMismatchBannerID)
            return
        }
        let fw = FirmwareManager.shared
        guard let port = monitor.serialPort.connectedPort,
              !fw.isFlashing, !fw.isDownloading, fw.latestRelease != nil else { return }

        // Ohne Rueckleitung gibt es keine ID, nur den Verdacht auf ST7789.
        // Korrigiert wird dann nur die Standard-Wahl der App selbst, nie eine
        // bewusste Wahl des Nutzers — und es gibt keinen Hinweis.
        if panel == kPanelNoReply {
            settingsController?.dismissBanner(kPanelMismatchBannerID)
            if variant == kDisplayVariantILI9341,
               let pickedAt = autoPickedFlashAt, fw.lastFlashAt == pickedAt,
               isRecentUncorrectedFlash(variant: variant) {
                NSLog("[Firmware] Panel ohne Rueckleitung nach Standard-Flash — flashe ST7789")
                flashMatchingPanel(port: port, panel: kDisplayVariantST7789, from: variant)
            }
            return
        }

        guard kFlashablePanels.contains(panel), kFlashablePanels.contains(variant) else {
            NSLog("[Firmware] Panel %@ ohne passende Firmware-Variante (laeuft: %@)", panel, variant)
            return
        }
        NSLog("[Firmware] Panel %@, Firmware-Variante %@ — passt nicht", panel, variant)

        if isRecentUncorrectedFlash(variant: variant) {
            flashMatchingPanel(port: port, panel: panel, from: variant)
            return
        }

        settingsController?.showBanner(
            state: .attention,
            title: L("panel.mismatch.title"),
            detail: L("panel.mismatch.detail", displayVariantName(panel), displayVariantName(variant)),
            actionTitle: L("panel.mismatch.action"),
            noticeID: kPanelMismatchBannerID
        ) { [weak self] in
            guard let self = self, let current = self.monitor.serialPort.connectedPort else { return }
            self.performFlash(port: current, variant: panel)
        }
    }

    /// Kam die laufende Variante eben erst aus einem Release-Flash der App,
    /// der noch nicht nachkorrigiert wurde?
    private func isRecentUncorrectedFlash(variant: String) -> Bool {
        let fw = FirmwareManager.shared
        guard let flashedAt = fw.lastFlashAt else { return false }
        return Date().timeIntervalSince(flashedAt) < 300
            && fw.lastFlashVariant == variant
            && !fw.flashingLocalImage
            && panelCorrectionFlashAt != flashedAt
    }

    private func flashMatchingPanel(port: String, panel: String, from variant: String) {
        settingsController?.showBanner(
            state: .info,
            title: L("panel.fix.running.title"),
            detail: L("panel.fix.running.detail", displayVariantName(variant), displayVariantName(panel)),
            noticeID: kPanelMismatchBannerID)
        pendingPanelCorrection = (from: variant, to: panel)
        performFlash(port: port, variant: panel)
        panelCorrectionFlashAt = FirmwareManager.shared.lastFlashAt
    }

    /// Das Nachflashen ist gescheitert; der Fehlerdialog uebernimmt.
    private func abandonPanelCorrection() {
        guard pendingPanelCorrection != nil else { return }
        pendingPanelCorrection = nil
        settingsController?.dismissBanner(kPanelMismatchBannerID)
    }

    private func presentFlashRecovery(message: String, port: String, variant: String) {
        let alert = NSAlert()
        alert.messageText = L("flash.failed.title")
        // Die andere Display-Variante gibt es nur bei den CYDs; das S3-Board hat
        // genau ein Panel.
        let offerOtherVariant = variant != kDisplayVariantST7701
        alert.informativeText = offerOtherVariant
            ? "\(message)\n\nRecovery: Du kannst denselben Flash erneut versuchen oder die andere Display-Variante flashen."
            : "\(message)\n\nRecovery: Du kannst denselben Flash erneut versuchen."
        alert.alertStyle = .critical
        alert.addButton(withTitle: L("flash.retry"))
        if offerOtherVariant { alert.addButton(withTitle: L("flash.othervariant.short")) }
        alert.addButton(withTitle: "Schließen")
        present(alert) { [weak self] response in
            guard let self = self else { return }
            switch response {
            case .alertFirstButtonReturn:
                self.performFlash(port: port, variant: variant)
            case .alertSecondButtonReturn where offerOtherVariant:
                self.performFlash(port: port, variant: self.oppositeDisplayVariant(variant))
            default:
                break
            }
        }
    }

    private func oppositeDisplayVariant(_ variant: String) -> String {
        return variant == kDisplayVariantST7789 ? kDisplayVariantILI9341 : kDisplayVariantST7789
    }

    private func presentFirmwareUpdateNotice(deviceName: String,
                                             installedVersion: String,
                                             latestVersion: String) {
        let deviceKey = DeviceRegistry.shared.currentMAC
            ?? monitor.serialPort.connectedPort
            ?? deviceName
        let noticeKey = "\(deviceKey)|\(installedVersion)|\(latestVersion)"
        guard !shownFirmwareUpdateNoticeKeys.contains(noticeKey) else { return }

        guard settingsController != nil else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.presentFirmwareUpdateNotice(deviceName: deviceName,
                                                  installedVersion: installedVersion,
                                                  latestVersion: latestVersion)
            }
            return
        }

        shownFirmwareUpdateNoticeKeys.insert(noticeKey)

        // Vorher: settingsController.show() + app-modaler NSAlert — der Dialog
        // holte sich unaufgefordert den Fokus und blockierte alles andere.
        // Jetzt ein Banner im Fenster: sichtbar, aber ohne Unterbrechung. Es
        // bleibt stehen, bis der Nutzer handelt oder es schliesst.
        settingsController?.showBanner(
            state: .info,
            title: L("fw.update.available"),
            detail: L("fw.update.device", deviceName, installedVersion, latestVersion),
            actionTitle: L("flash.action.plain"),
            noticeID: kFirmwareUpdateBannerID
        ) { [weak self] in
            self?.runFirmwareFlash()
        }
    }

    func runAppUpdateCheck() {
        let appMgr = AppUpdateManager.shared
        if appMgr.hasUpdate { downloadAppUpdate(); return }
        appMgr.checkForUpdate { [weak self] hasUpdate in
            DispatchQueue.main.async {
                if hasUpdate { self?.showAppUpdateAlert() }
                else {
                    self?.alert(title: L("update.none.title"),
                                info: "AI Monitor v\(kAppVersion) \(L("update.none.suffix"))",
                                style: .informational)
                }
            }
        }
    }

    func showAppUpdateAlert() {
        let appMgr = AppUpdateManager.shared
        guard appMgr.hasUpdate else { return }
        let alert = NSAlert()
        alert.messageText = L("update.available.title")
        let assetNames = appMgr.latestRelease?.assets.map(\.name).joined(separator: ", ") ?? "—"
        let hasZip = appMgr.latestRelease?.assets.contains { $0.name == kAppAssetName } ?? false
        let hasDMG = appMgr.latestRelease?.assets.contains { $0.name == "AIMonitor.dmg" } ?? false
        var info = """
        Version: \(appMgr.latestVersionDisplay)
        Installiert: v\(kAppVersion)
        Paket: \(hasZip ? "AIMonitor.zip gefunden" : "AIMonitor.zip fehlt")
        DMG: \(hasDMG ? "gefunden" : "fehlt")
        macOS prüft Signatur und Notarisierung beim Start der App.
        Assets: \(assetNames)
        """
        if let body = appMgr.latestRelease?.body, !body.isEmpty {
            let plain = body
                .replacingOccurrences(of: "## ", with: "")
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "- ", with: "• ")
                .replacingOccurrences(of: "\\n", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let truncated = plain.count > 300 ? String(plain.prefix(300)) + "…" : plain
            info += "\n\n\(truncated)"
        }
        alert.informativeText = info
        alert.alertStyle = .informational
        alert.addButton(withTitle: hasZip ? L("common.download") : L("common.open_browser"))
        alert.addButton(withTitle: L("common.later"))
        alert.addButton(withTitle: L("update.skip"))
        present(alert) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                self?.downloadAppUpdate()
            case .alertThirdButtonReturn:
                if let tag = appMgr.latestRelease?.tag_name { Settings.shared.skippedAppVersion = tag }
            default: break
            }
        }
    }

    func downloadAppUpdate() {
        let appMgr = AppUpdateManager.shared
        let hasAsset = appMgr.latestRelease?.assets.contains { $0.name == kAppAssetName } ?? false
        if !hasAsset { appMgr.openReleasePage(); return }
        appMgr.downloadAndInstall { [weak self] success, extractedPathOrError in
            DispatchQueue.main.async {
                guard success else {
                    self?.alert(title: L("update.failed.title"), info: extractedPathOrError, style: .critical); return
                }
                let alert = NSAlert()
                alert.messageText = String(format: L("update.confirm.title"), appMgr.latestVersionDisplay)
                alert.informativeText = L("update.confirm.info")
                alert.alertStyle = .informational
                alert.addButton(withTitle: L("common.install"))
                alert.addButton(withTitle: L("common.later"))
                self?.present(alert) { response in
                    guard response == .alertFirstButtonReturn else { return }
                    Settings.shared.pendingFirmwareCheckAfterAppUpdate = true
                    appMgr.performAutoUpdate(extractedAppPath: extractedPathOrError) { _, errorMessage in
                        DispatchQueue.main.async {
                            self?.alert(title: L("update.failed.title"), info: errorMessage, style: .critical)
                        }
                    }
                }
            }
        }
    }

    private func alert(title: String, info: String, style: NSAlert.Style) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.alertStyle = style
        a.addButton(withTitle: "OK")
        present(a)
    }

    /// Zeigt einen Alert als Sheet am Einstellungsfenster statt app-modal.
    ///
    /// `runModal()` blockiert die gesamte App; ein Sheet haengt am Fenster, zu
    /// dem es gehoert, und laesst den Rest weiterlaufen. Nur wenn kein Fenster
    /// sichtbar ist (z. B. Fehler beim Start), bleibt der modale Weg — sonst
    /// waere der Hinweis unsichtbar.
    private func present(_ alert: NSAlert,
                         completion: ((NSApplication.ModalResponse) -> Void)? = nil) {
        if let window = settingsController?.window, window.isVisible {
            alert.beginSheetModal(for: window) { response in completion?(response) }
        } else {
            completion?(alert.runModal())
        }
    }
}

// ============================================================
// MARK: - App Entry Point
// ============================================================

let app = NSApplication.shared
// Accessory: kein Dock-Icon. LSUIElement in Info.plist ergänzt dies für den Launch.
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
