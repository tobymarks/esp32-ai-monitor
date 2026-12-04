// Typen und Aufrufe gegen das Rust-Backend. Die Typen spiegeln die
// serde-Ausgabe von aimonitor-core (camelCase) und die Settings-Struktur.

import { invoke } from "@tauri-apps/api/core";
import { listen, type UnlistenFn } from "@tauri-apps/api/event";

export type ProviderKey = "claude" | "codex" | "antigravity" | "gemini" | "copilot" | "cursor";
export type PercentMode = "used" | "remaining";
export type Language = "system" | "de" | "en";
export type UpdateChannel = "stable" | "beta";
export type ViewContent = { kind: "clock" } | { kind: "provider"; provider: ProviderKey }
  | { kind: "plugin"; provider: string };
export type ViewMode = "manual" | "automatic" | "intelligent";

export type Status =
  | { kind: "ok" }
  | { kind: "notYet" }
  | { kind: "cliMissing" }
  | { kind: "providerUnavailable"; message: string }
  | { kind: "cliFailed"; message: string }
  | { kind: "stale"; ageSeconds: number }
  | { kind: "parseError"; message: string };

export interface Row {
  id: string;
  title: string;
  usedPercent: number;
  resetsAt: string | null;
  windowMinutes: number;
}

export interface RawRun {
  command: string;
  stdout: string;
  stderr: string;
  exitCode: number | null;
  durationMs: number;
  fromFixture: boolean;
}

export interface Snapshot {
  provider: ProviderKey;
  providerLabel: string;
  loginLabel: string;
  status: Status;
  rows: Row[];
  source: string | null;
  updatedAt: string | null;
  fetchedAt: string | null;
  fetching: boolean;
  percentMode: PercentMode;
  cliPath: string | null;
  cliVersion: string | null;
  fixtureDir: string | null;
  lastRun: RawRun | null;
}

export interface Settings {
  provider: ProviderKey;
  views: ViewContent[];
  viewMode: ViewMode;
  viewIntervalSeconds: number;
  activeView: number;
  percentMode: PercentMode;
  language: Language;
  autostart: boolean;
  /** Fest gewählter Port; null heißt automatisch. */
  manualPort: string | null;
  /** "auto" oder IANA-Name. */
  timezone: string;
  updateChannel: UpdateChannel;
  /** Version der zuletzt aus dieser App geflashten Firmware. */
  installedFirmwareVersion: string | null;
  lastUpdateCheck: string | null;
}

export interface ProviderInfo {
  key: ProviderKey;
  label: string;
  loginLabel: string;
}

export interface PluginSettingSpec {
  key: string;
  label: string;
  kind: "number" | "text" | "url";
  default: string | number;
  min: number | null;
  max: number | null;
}

export interface PluginPreview {
  id: string;
  name: string;
  version: string;
  author: string;
  description: string;
  attribution: string | null;
  sourceOrigin: string;
  sha256: string;
  signed: boolean;
  /** Das Plugin sendet den Standort des Displays an `sourceOrigin`. */
  requiresLocation: boolean;
  settingsSpec: PluginSettingSpec[];
  localizations?: Record<string, Record<string, string>>;
}

export function pluginText(plugin: PluginPreview, locale: string, source: string): string {
  return plugin.localizations?.[locale]?.[source] ?? source;
}

export interface PluginInfo extends PluginPreview {
  viewLabel: string;
  settings: Record<string, string | number>;
  fetchedAt: string | null;
  lastError: string | null;
}

export const listPlugins = () => invoke<PluginInfo[]>("list_plugins");

/** Eingebautes Fenster „Claude Code wartet“, Fensterschlüssel `plugin:builtin.claude-code`. */
export const CLAUDE_CODE_VIEW = "builtin.claude-code";
export const pluginViewLabel = (id: string) => id === CLAUDE_CODE_VIEW ? "Claude Code" : id;
export interface ClaudeCodeStatus {
  listener: "starting" | "running" | "failed";
  error: string | null;
  port: number;
  hooks: "missing" | "installed" | "outdated" | null;
  settingsPath: string | null;
  receiving: boolean;
  waiting: { project: string; state: "permission" | "input" | "done"; since: number }[];
}
export const claudeCodeStatus = () => invoke<ClaudeCodeStatus>("claude_code_status");
export const claudeCodeSetHooks = (install: boolean) => invoke<ClaudeCodeStatus>("claude_code_set_hooks", { install });
export const inspectPlugin = (source: string) => invoke<PluginPreview>("inspect_plugin", { source });
export const installPlugin = (source: string, expectedSha256: string) =>
  invoke<PluginInfo>("install_plugin", { source, expectedSha256 });
export const configurePlugin = (id: string, settings: Record<string, string | number>) =>
  invoke<PluginInfo>("configure_plugin", { id, settings });
export const removePlugin = (id: string) => invoke<void>("remove_plugin", { id });
export function onPlugins(handler: (plugins: PluginInfo[]) => void): Promise<UnlistenFn> {
  return listen<PluginInfo[]>("plugins-changed", (event) => handler(event.payload));
}

export const getSnapshot = () => invoke<Snapshot>("get_snapshot");
export const setProvider = (provider: ProviderKey) => invoke<void>("set_provider", { provider });
export const refresh = () => invoke<void>("refresh");
export const getSettings = () => invoke<Settings>("get_settings");
export const setSettings = (patch: Partial<Settings>) => invoke<Settings>("set_settings", { patch });
export const listProviders = () => invoke<ProviderInfo[]>("list_providers");
export const rescanCli = () => invoke<void>("rescan_cli");

export function onSnapshot(handler: (snapshot: Snapshot) => void): Promise<UnlistenFn> {
  return listen<Snapshot>("snapshot-changed", (event) => handler(event.payload));
}

export function onSettingsChanged(handler: (settings: Settings) => void): Promise<UnlistenFn> {
  return listen<Settings>("settings-changed", (event) => handler(event.payload));
}

export function onSettingsOpened(handler: () => void): Promise<UnlistenFn> {
  return listen("settings-opened", handler);
}

// ---------------------------------------------------------------------------
// Verbindung und Display (Phase 2). Typen spiegeln aimonitor_core::protocol,
// aimonitor_core::device, aimonitor_serial und serial_service.rs.
// ---------------------------------------------------------------------------

export type ConnectionState = "disconnected" | "probing" | "connected" | "foreignFirmware";
export type Orientation = "portrait" | "landscape_left" | "landscape_right";
export type ThemeSetting = "system" | "dark" | "light";
export type DisplaySkin = "classic" | "neon-coast" | "office-98";
export type DisplayLanguage = "de" | "en";
export type DisplayVariant = "ili9341" | "st7789" | "st7701";

export interface DeviceInfo {
  standaloneProtocol?: number | null;
  version: string;
  mac: string;
  display: DisplayVariant | null;
  /** Aus dem Panel gelesener Controller (ab FW 2.23.0), z. B. "st7789" oder "noreply". */
  panel: string | null;
  panelId: string | null;
  orientation: Orientation | null;
  theme: "dark" | "light" | null;
  skin: string | null;
  skins: string[];
  language: DisplayLanguage | null;
  brightness: number | null;
  serialTransport: string | null;
  maxFrameBytes: number | null;
  sceneProtocol: number | null;
  wifiConfigured: boolean | null;
  wifiConnected: boolean | null;
  timeSynced: boolean | null;
  uptime: number | null;
  heap: number | null;
}

/** Standort eines Displays; `name` darf leer sein (nur Koordinaten). */
export interface DeviceLocation {
  name: string;
  latitude: number;
  longitude: number;
}

/** Treffer der Ortssuche; `detail` nennt Region und Land. */
export interface Place extends DeviceLocation {
  detail: string;
}

export interface DeviceProfile {
  mac: string;
  friendlyName: string;
  theme: ThemeSetting;
  skin: string;
  orientation: Orientation;
  language: DisplayLanguage;
  brightness: number;
  displayVariant: DisplayVariant | null;
  lastSeenAt: string | null;
  firmwareVersion: string | null;
  location: DeviceLocation | null;
}

/** Felder bleiben snake_case, so serialisiert aimonitor_serial::FrameReceipt. */
export type FrameReceipt =
  | { kind: "ack"; frameId: number; bytes: number; rows: number; provider: string }
  | { kind: "error"; frameId: number; message: string }
  | { kind: "timeout"; frameId: number };

export interface ConnectionSnapshot {
  state: ConnectionState;
  /** Scan angehalten, weil gerade geflasht wird. */
  paused: boolean;
  port: string | null;
  manualPort: string | null;
  info: DeviceInfo | null;
  profile: DeviceProfile | null;
  lastReceipt: FrameReceipt | null;
  lastFrameBytes: number | null;
  lastFrameAt: string | null;
  unackedCount: number;
  framesSent: number;
  framesAcked: number;
  log: string[];
}

export interface PortCandidate {
  name: string;
  vid: number | null;
  pid: number | null;
  serialNumber: string | null;
  product: string | null;
  chip: string | null;
}

export interface TimeZoneOption {
  id: string;
  label: string;
  offsetMinutes: number;
}

export const getConnection = () => invoke<ConnectionSnapshot>("get_connection");
export interface WifiStatus { configured: boolean; connected: boolean; ssid: string; ip: string; rssi: number; timeSynced: boolean; error?: string }
export interface WifiNetwork { ssid: string; rssi: number; secure: boolean }
export interface WifiScan { networks: WifiNetwork[] }
export const wifiStatus = () => invoke<WifiStatus>("wifi_command", { action: "status" });
export const wifiScan = () => invoke<WifiScan>("wifi_command", { action: "scan" });
export const wifiSet = (ssid: string, password: string) => invoke<WifiStatus>("wifi_command", { action: "set", ssid, password });
export const wifiForget = () => invoke<WifiStatus>("wifi_command", { action: "forget" });
export const listPorts = () => invoke<PortCandidate[]>("list_ports");
export const setManualPort = (port: string | null) => invoke<void>("set_manual_port", { port });
export const getDevices = () => invoke<DeviceProfile[]>("get_devices");
export const renameDevice = (mac: string, name: string) => invoke<DeviceProfile>("rename_device", { mac, name });
export const updateProfile = (mac: string, theme: ThemeSetting, orientation: Orientation, language: DisplayLanguage) =>
  invoke<DeviceProfile>("update_profile", { mac, theme, orientation, language });
export const setSkin = (mac: string, skin: DisplaySkin) => invoke<void>("set_skin", { mac, skin });
export const setDeviceLocation = (mac: string, location: DeviceLocation | null) =>
  invoke<DeviceProfile>("set_device_location", { mac, location });
export const searchPlaces = (query: string, language: string) => invoke<Place[]>("search_places", { query, language });
export const setBrightness = (value: number, persist: boolean) => invoke<void>("set_brightness", { value, persist });
export const getTimezones = () => invoke<TimeZoneOption[]>("get_timezones");
export const setTimezone = (timezone: string) => invoke<void>("set_timezone", { timezone });
export const sendDiagnosticFrame = () => invoke<void>("send_diagnostic_frame");

export function onConnection(handler: (snapshot: ConnectionSnapshot) => void): Promise<UnlistenFn> {
  return listen<ConnectionSnapshot>("connection-changed", (event) => handler(event.payload));
}

// ---------------------------------------------------------------------------
// Updates und Firmware-Flash (Phase 3). Typen spiegeln updates.rs und flash.rs.
// ---------------------------------------------------------------------------

export interface AppUpdate {
  currentVersion: string;
  latestVersion: string | null;
  latestTag: string | null;
  hasUpdate: boolean;
  htmlUrl: string | null;
  assetAvailable: boolean;
}

export interface FirmwareUpdate {
  latestTag: string | null;
  latestVersion: string | null;
  deviceVersion: string | null;
  deviceVariant: DisplayVariant | null;
  devicePanel: string | null;
  /** Erkennt die Release-Firmware ihr Panel selbst? */
  panelDetection: boolean;
  installedVersion: string | null;
  hasUpdate: boolean;
  missingAssets: string[];
  s3Available: boolean;
  cached: { ili9341: boolean; st7789: boolean; st7701: boolean };
}

export interface UpdateStatus {
  checkedAt: string | null;
  error: string | null;
  channel: UpdateChannel;
  checking: boolean;
  app: AppUpdate;
  firmware: FirmwareUpdate;
}

export interface DownloadProgress {
  asset: string;
  received: number;
  total: number | null;
  done: boolean;
}

export interface FirmwareFile {
  path: string;
  tag: string;
  version: string;
  asset: string;
  fallback: boolean;
  fromCache: boolean;
  bytes: number;
}

export type FlashPhase =
  | "downloading"
  | "connecting"
  | "connected"
  | "erasing"
  | "writing"
  | "verifying"
  | "rebooting"
  | "done"
  | "failed";

export interface FlashProgress {
  phase: FlashPhase;
  variant: DisplayVariant;
  percent: number | null;
  message: string | null;
  /** Nur bei failed: Schlüssel flash.err.* */
  summary: string | null;
  detail: string | null;
}

export interface FlashOutcome {
  variant: DisplayVariant;
  version: string;
  tag: string;
  port: string;
  seconds: number;
}

export type InstallOutcome = "installerStarted" | "openedBrowser";

export const checkUpdates = (force: boolean) => invoke<UpdateStatus>("check_updates", { force });
export const getUpdateStatus = () => invoke<UpdateStatus>("get_update_status");
export const downloadFirmware = (variant: DisplayVariant) => invoke<FirmwareFile>("download_firmware", { variant });
export const flashFirmware = (variant: DisplayVariant, autoPicked = false) =>
  invoke<FlashOutcome>("flash_firmware", { variant, autoPicked });
export type DetectedChip = "esp32" | "esp32s3";
export const detectChip = () => invoke<DetectedChip | null>("detect_chip");
export const flashLocalFirmware = (variant: DisplayVariant, path: string) => invoke<FlashOutcome>("flash_local_firmware", { variant, path });
export const installAppUpdate = () => invoke<InstallOutcome>("install_app_update");
export const openReleasePage = () => invoke<void>("open_release_page");

export function onUpdates(handler: (status: UpdateStatus) => void): Promise<UnlistenFn> {
  return listen<UpdateStatus>("updates-changed", (event) => handler(event.payload));
}
export function onFirmwareDownload(handler: (progress: DownloadProgress) => void): Promise<UnlistenFn> {
  return listen<DownloadProgress>("firmware-download", (event) => handler(event.payload));
}
/// Die App flasht nach: `from` passte nicht zum Display, `to` wird aufgespielt.
export interface PanelCorrection {
  from: DisplayVariant;
  to: DisplayVariant;
}
export function onPanelCorrection(handler: (correction: PanelCorrection) => void): Promise<UnlistenFn> {
  return listen<PanelCorrection>("panel-correction", (event) => handler(event.payload));
}
export function onFlashProgress(handler: (progress: FlashProgress) => void): Promise<UnlistenFn> {
  return listen<FlashProgress>("flash-progress", (event) => handler(event.payload));
}
export function onUpdateProgress(handler: (progress: DownloadProgress) => void): Promise<UnlistenFn> {
  return listen<DownloadProgress>("update-progress", (event) => handler(event.payload));
}

export interface StandaloneExport {
  profile: string; sha256: string; pluginId: string; name: string; version: string;
  origin: string; sendsLocation: boolean; refreshSeconds: number;
}
export interface StandaloneStatus {
  available: boolean; storageReady: boolean; enabled: boolean; profileId: string;
  pluginVersion: string; digest: string; intervalSeconds: number; state: string;
  lastSuccessAgeSeconds: number | null; experimental: boolean; error?: string | null;
}
export const standalonePreview = (mac: string, id: string) => invoke<StandaloneExport>("standalone_preview", { mac, id });
export const standaloneAction = (mac: string, action: string, id?: string, expectedSha256?: string) =>
  invoke<StandaloneStatus>("standalone_action", { mac, action, id, expectedSha256 });
