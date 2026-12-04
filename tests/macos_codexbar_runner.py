#!/usr/bin/env python3
"""Exercise the macOS CLI runner with local child processes and no provider accounts."""
import os
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = (root / "companion/Sources/CodexBarSource.swift").read_text()
harness = r'''
func L(_ key: String, _ arguments: CVarArg...) -> String {
    ([key] + arguments.map { String(describing: $0) }).joined(separator: "|")
}
func LD(_ key: String) -> String { key }
extension CodexBarSource {
    static func verifyRunner(_ directory: URL) throws {
        precondition(cliTimeout(for: "claude") == 90)
        precondition(cliTimeout(for: "codex") == 30)
        let path = directory.appendingPathComponent("codexbar").path
        let request = Progress(totalUnitCount: 1)
        let valid = runCLI(path: path, provider: "large-stderr", timeout: 5, request: request)
        guard case .success(let value) = valid, value.usage?.primary?.usedPercent == 20
        else { fatalError("Did not drain stderr before reading JSON") }

        let exitStart = ProcessInfo.processInfo.systemUptime
        let inherited = runCLI(path: path, provider: "inherited", timeout: 5, request: request)
        guard case .success = inherited else { fatalError("A helper blocked the exited CLI") }
        precondition(ProcessInfo.processInfo.systemUptime - exitStart < 1.5)

        let start = ProcessInfo.processInfo.systemUptime
        let expired = runCLI(path: path, provider: "stalled", timeout: 1, request: request)
        guard case .failure(.cliFailed("codex.cli.timeout|1")) = expired
        else { fatalError("Did not identify a timeout") }
        precondition(ProcessInfo.processInfo.systemUptime - start < 3)
        let marker = directory.appendingPathComponent("child.pid")
        let pid = Int32(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        for _ in 0..<20 {
            if kill(pid, 0) < 0 && errno == ESRCH { break }
            usleep(50_000)
        }
        precondition(kill(pid, 0) < 0 && errno == ESRCH, "CLI helper survived timeout")

        let cancellation = Progress(totalUnitCount: 1)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { cancellation.cancel() }
        let cancelStart = ProcessInfo.processInfo.systemUptime
        _ = runCLI(path: path, provider: "stalled", timeout: 90, request: cancellation)
        precondition(ProcessInfo.processInfo.systemUptime - cancelStart < 3, "Cancelled fetch blocked the next provider")
    }
}
try CodexBarSource.verifyRunner(URL(fileURLWithPath: CommandLine.arguments[1]))
print("CodexBar deadlines, stderr, child cleanup and cancellation passed")
'''
fake = '''#!/bin/sh
set -eu
case "$3" in
    large-stderr)
        /usr/bin/head -c 262144 /dev/zero >&2
        echo '[{"usage":{"primary":{"usedPercent":20}}}]'
        ;;
    inherited)
        /bin/sleep 3 &
        echo '[{"usage":{"primary":{"usedPercent":20}}}]'
        ;;
    stalled)
        trap '' TERM
        /bin/sleep 20 &
        echo "$!" > "$(dirname "$0")/child.pid"
        wait
        ;;
esac
'''
with tempfile.TemporaryDirectory(prefix="aimonitor-codexbar-") as directory:
    work = Path(directory)
    (work / "main.swift").write_text(source + "\n" + harness)
    (work / "codexbar").write_text(fake)
    (work / "codexbar").chmod(0o700)
    env = os.environ.copy()
    env.pop("AIMONITOR_CODEXBAR_FIXTURE_DIR", None)
    subprocess.run(["swift", str(work / "main.swift"), directory], env=env, check=True, timeout=120)
