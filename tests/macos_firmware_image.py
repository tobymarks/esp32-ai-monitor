#!/usr/bin/env python3
"""Exercise the macOS firmware inspector, optionally against built installer/bin images."""
import pathlib
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
source = (root / "companion/Sources/main.swift").read_text()
model = source[source.index("let kFirmwareAssetName ="):source.index("/// Anzeigename einer Display-Variante")]
harness = r'''
func L(_ key: String, _ args: CVarArg...) -> String {
    ([key] + args.map { String(describing: $0) }).joined(separator: "|")
}
let temp = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("test.bin")
func checkFile(_ data: Data, is expected: FirmwareImageKind) throws {
    try data.write(to: temp)
    precondition(inspectFirmwareImage(at: temp) == expected, "expected \(expected)")
}
func imageHeader(_ chip: FirmwareChip) -> Data {
    var data = Data(repeating: 0, count: 36)
    data[0] = 0xE9
    data[12] = UInt8(chip.imageChipId)
    return data
}
precondition(inspectFirmwareImage(at: temp) == .unreadable)
for chip in [kFirmwareChipESP32, kFirmwareChipESP32S3] {
    let boot = Int(chip.bootloaderOffset)
    var ota = imageHeader(chip)
    ota.replaceSubrange(32..<36, with: [0x32, 0x54, 0xCD, 0xAB])
    try checkFile(ota, is: .ota(chip))
    var merged = Data(repeating: 0xFF, count: 0x11000)
    merged.replaceSubrange(boot..<(boot + 36), with: imageHeader(chip))
    merged.replaceSubrange(0x8000..<0x8002, with: [0xAA, 0x50])
    merged.replaceSubrange(0x10000..<0x10024, with: ota)
    try checkFile(merged, is: .usb(chip))
    for offset in [boot, boot + 12, 0x8000, 0x10000, 0x1000C] {
        var damaged = merged
        damaged[offset] ^= 0xFF
        try checkFile(damaged, is: .invalid)
    }
    try checkFile(merged.prefix(0x10000), is: .invalid)
    merged.count = chip.maxImageBytes + 1
    try checkFile(merged, is: .invalid)
}
try checkFile(Data(), is: .invalid)
for (variant, usb) in kFirmwareAssetByDisplay {
    let chip = firmwareChip(for: variant)
    let ota = usb.replacingOccurrences(of: "ai-monitor", with: "firmware-ota")
    let otaURL = URL(fileURLWithPath: ota)
    precondition(localFirmwareImageError(.usb(chip), at: temp, variant: variant) == nil)
    precondition(localFirmwareImageError(.usb(chip), at: temp, variant: nil) == nil)
    precondition(localFirmwareImageError(.ota(chip), at: otaURL, variant: variant) == "flash.local.ota|" + usb)
    precondition(localFirmwareImageError(.ota(chip), at: otaURL, variant: nil) == "flash.local.ota|" + usb)
    let other = chip == kFirmwareChipESP32 ? kDisplayVariantST7701 : kDisplayVariantILI9341
    precondition(localFirmwareImageError(.ota(chip), at: otaURL, variant: other)
        == "flash.local.ota|" + kFirmwareAssetByDisplay[other]!)
    precondition(localFirmwareImageError(.usb(chip), at: temp, variant: other)
        == "flash.local.chipMismatch|\(chip.displayName)|\(firmwareChip(for: other).displayName)")
    if CommandLine.arguments.count > 2 {
        let directory = URL(fileURLWithPath: CommandLine.arguments[2])
        precondition(inspectFirmwareImage(at: directory.appendingPathComponent(usb)) == .usb(chip), usb)
        precondition(inspectFirmwareImage(at: directory.appendingPathComponent(ota)) == .ota(chip), ota)
    }
}
print("Firmware image checks passed")
'''
with tempfile.TemporaryDirectory(prefix="aimonitor-firmware-test-") as directory:
    path = pathlib.Path(directory) / "main.swift"
    path.write_text("import Foundation\n" + model + harness)
    subprocess.run(["swift", str(path), directory, *sys.argv[1:]], check=True)
