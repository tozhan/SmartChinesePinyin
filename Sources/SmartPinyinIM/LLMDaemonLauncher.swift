import Foundation
import SmartPinyinCore

/// Self-healing launcher for the bundled 100% offline MLX LLM daemon inside `SmartPinyin.app`.
///
/// Ensures that even if the user hasn't rebooted or LaunchAgent was stopped/restarted,
/// `SmartPinyinIM` automatically spawns its embedded relocatable Python + MLX + Qwen2.5-0.5B-4bit
/// daemon from `Contents/Resources/` with zero dependency on any developer workspace directory!
@MainActor
final class LLMDaemonLauncher {
    static let shared = LLMDaemonLauncher()

    private var lastLaunchAttemptUptime: TimeInterval = 0
    private var launchInFlight: Bool = false
    private let minRetryInterval: TimeInterval = 12.0

    private init() {}

    /// Checks whether the local offline LLM socket responds; if not and an embedded runtime exists
    /// inside `SmartPinyin.app/Contents/Resources/`, launches it cleanly in the background.
    func ensureDaemonRunning(socketPath: String, onReady: (@MainActor () -> Void)? = nil) {
        guard !launchInFlight else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastLaunchAttemptUptime) >= minRetryInterval else { return }

        guard let resourcesURL = Bundle.main.resourceURL else { return }
        let pythonURL = resourcesURL.appendingPathComponent("python/bin/python3")
        let serverURL = resourcesURL.appendingPathComponent("llm_engine/server.py")
        let mlxModelURL = resourcesURL.appendingPathComponent("models/Qwen2.5-0.5B-4bit")
        let ggufModelURL = resourcesURL.appendingPathComponent("models/Qwen2.5-0.5B-GGUF/qwen2.5-0.5b-instruct-q4_k_m.gguf")
        let dataURL = resourcesURL.appendingPathComponent("data")
        let pythonHomeURL = resourcesURL.appendingPathComponent("python")

        let fm = FileManager.default
        let resolvedModelURL: URL?
        if fm.fileExists(atPath: mlxModelURL.appendingPathComponent("config.json").path) {
            resolvedModelURL = mlxModelURL
        } else if fm.fileExists(atPath: ggufModelURL.path) {
            resolvedModelURL = ggufModelURL
        } else {
            resolvedModelURL = nil
        }

        guard fm.isExecutableFile(atPath: pythonURL.path),
              fm.fileExists(atPath: serverURL.path),
              let modelURL = resolvedModelURL else {
            // Dev build without embedded Python runtime — relies on workspace LaunchAgent
            return
        }

        launchInFlight = true
        lastLaunchAttemptUptime = now

        Task.detached(priority: .utility) {
            let client = LLMClient(socketPath: socketPath)
            if let ping = await client.ping(), ping.ok {
                await MainActor.run {
                    self.launchInFlight = false
                }
                return
            }

            // Spawn bundled offline daemon cleanly detached from IMKit's lifecycle
            let logPath = "/tmp/smart_pinyin_llm.log"
            if !fm.fileExists(atPath: logPath) {
                fm.createFile(atPath: logPath, contents: nil)
            }
            let logHandle = FileHandle(forWritingAtPath: logPath)
            logHandle?.seekToEndOfFile()

            let proc = Process()
            proc.executableURL = pythonURL
            proc.arguments = [
                serverURL.path,
                "--model", modelURL.path,
                "--cache-dir", dataURL.path,
                "--socket", socketPath
            ]
            var env = ProcessInfo.processInfo.environment
            env["HF_HUB_OFFLINE"] = "1"
            env["TRANSFORMERS_OFFLINE"] = "1"
            env["PYTHONDONTWRITEBYTECODE"] = "1"
            env["PYTHONNOUSERSITE"] = "1"
            env["PYTHONHOME"] = pythonHomeURL.path
            env.removeValue(forKey: "PYTHONPATH")
            proc.environment = env
            proc.standardInput = FileHandle.nullDevice
            if let logHandle {
                proc.standardOutput = logHandle
                proc.standardError = logHandle
            }

            do {
                try proc.run()
                NSLog("[SmartPinyinIM] Auto-started bundled offline MLX LLM daemon (pid=%d)", proc.processIdentifier)
            } catch {
                NSLog("[SmartPinyinIM] Failed to auto-start bundled LLM daemon: %@", error.localizedDescription)
                await MainActor.run {
                    self.launchInFlight = false
                }
                return
            }

            // Poll up to 15s for the model to finish loading into unified memory
            for _ in 0..<30 {
                try? await Task.sleep(nanoseconds: 500_000_000)
                if let ping = await client.ping(), ping.ok {
                    await MainActor.run {
                        self.launchInFlight = false
                        onReady?()
                    }
                    return
                }
            }

            await MainActor.run {
                self.launchInFlight = false
            }
        }
    }
}
