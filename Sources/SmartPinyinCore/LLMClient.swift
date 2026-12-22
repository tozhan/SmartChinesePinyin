import Foundation
import Darwin

/// Local offline IPC client speaking NDJSON over a Unix domain socket (`AF_UNIX`)
/// to the local MLX LLM prediction daemon (`llm_engine/server.py`).
///
/// Guarantees:
/// - Zero TCP/HTTP network calls; purely local filesystem Unix socket.
/// - Strict short timeouts so keystrokes never block if the daemon isn't running.
/// - Graceful degradation to local SQLite lexicon mode when daemon is offline.
public final class LLMClient: @unchecked Sendable {
    public struct PingResponse: Codable, Sendable {
        public let ok: Bool
        public let modelName: String
        public let availableModels: [String]?
        public let offline: Bool
        public let vocabIndexed: Int
        public let kvCacheSlots: Int
        public let activeMemMB: Double?
        public let cacheMemMB: Double?
        public let cacheLimitMB: Int?

        enum CodingKeys: String, CodingKey {
            case ok
            case modelName = "model_name"
            case availableModels = "available_models"
            case offline
            case vocabIndexed = "vocab_indexed"
            case kvCacheSlots = "kv_cache_slots"
            case activeMemMB = "active_mem_mb"
            case cacheMemMB = "cache_mem_mb"
            case cacheLimitMB = "cache_limit_mb"
        }
    }

    public struct TrimMemoryResponse: Codable, Sendable {
        public let ok: Bool
        public let activeMemMB: Double
        public let cacheMemMB: Double
        public let evictedSlots: Int

        enum CodingKeys: String, CodingKey {
            case ok
            case activeMemMB = "active_mem_mb"
            case cacheMemMB = "cache_mem_mb"
            case evictedSlots = "evicted_slots"
        }
    }

    public struct PredictedItem: Codable, Sendable {
        public let text: String
        public let pinyin: String
        public let score: Double
        public let source: String
        public let consumedSyllables: Int?
        public let annotation: String?
        public let llmLogp: Double?

        public init(
            text: String,
            pinyin: String,
            score: Double,
            source: String,
            consumedSyllables: Int? = nil,
            annotation: String? = nil,
            llmLogp: Double? = nil
        ) {
            self.text = text
            self.pinyin = pinyin
            self.score = score
            self.source = source
            self.consumedSyllables = consumedSyllables
            self.annotation = annotation
            self.llmLogp = llmLogp
        }

        enum CodingKeys: String, CodingKey {
            case text, pinyin, score, source, annotation
            case consumedSyllables = "consumed_syllables"
            case llmLogp = "llm_logp"
        }
    }

    public struct PredictPinyinResponse: Codable, Sendable {
        public let ok: Bool
        public let candidates: [PredictedItem]
        public let latencyMs: Double
        public let kvCacheHit: Bool

        enum CodingKeys: String, CodingKey {
            case ok, candidates
            case latencyMs = "latency_ms"
            case kvCacheHit = "kv_cache_hit"
        }
    }

    public struct PredictNextResponse: Codable, Sendable {
        public let ok: Bool
        public let predictions: [PredictedItem]
        public let latencyMs: Double
        public let kvCacheHit: Bool

        enum CodingKeys: String, CodingKey {
            case ok, predictions
            case latencyMs = "latency_ms"
            case kvCacheHit = "kv_cache_hit"
        }
    }

    public var socketPath: String
    private let queue = DispatchQueue(label: "com.smartpinyin.llmclient", qos: .userInitiated)
    private let ticketLock = NSLock()
    private var latestPinyinTicket: UInt64 = 0
    private var latestNextTicket: UInt64 = 0

    public init(socketPath: String = SmartPinyinPaths.defaultSocketPath) {
        self.socketPath = socketPath
    }

    private func nextPinyinTicket() -> UInt64 {
        ticketLock.lock()
        defer { ticketLock.unlock() }
        latestPinyinTicket &+= 1
        return latestPinyinTicket
    }

    private func isCurrentPinyinTicket(_ t: UInt64) -> Bool {
        ticketLock.lock()
        defer { ticketLock.unlock() }
        return latestPinyinTicket == t
    }

    private func nextPredictTicket() -> UInt64 {
        ticketLock.lock()
        defer { ticketLock.unlock() }
        latestNextTicket &+= 1
        return latestNextTicket
    }

    private func isCurrentNextTicket(_ t: UInt64) -> Bool {
        ticketLock.lock()
        defer { ticketLock.unlock() }
        return latestNextTicket == t
    }

    /// Immediately invalidate any queued stale prediction requests (e.g. on rapid keystroke or commit).
    public func cancelQueuedPredictions() {
        ticketLock.lock()
        latestPinyinTicket &+= 1
        latestNextTicket &+= 1
        ticketLock.unlock()
    }

    public func ping(timeoutSec: Double = 0.6) async -> PingResponse? {
        let payload: [String: Any] = ["action": "ping"]
        guard let data = await sendRequest(payload, timeoutSec: timeoutSec) else { return nil }
        return try? JSONDecoder().decode(PingResponse.self, from: data)
    }

    /// Hot-swap the loaded offline MLX model on the local daemon (persisted across restarts).
    public func switchModel(modelName: String, timeoutSec: Double = 15.0) async -> PingResponse? {
        let payload: [String: Any] = ["action": "switch_model", "model_name": modelName]
        guard let data = await sendRequest(payload, timeoutSec: timeoutSec) else { return nil }
        return try? JSONDecoder().decode(PingResponse.self, from: data)
    }
    public func trimMemory(evictAll: Bool = true, timeoutSec: Double = 1.0) async -> TrimMemoryResponse? {
        let payload: [String: Any] = ["action": "trim_memory", "evict_all": evictAll]
        guard let data = await sendRequest(payload, timeoutSec: timeoutSec) else { return nil }
        return try? JSONDecoder().decode(TrimMemoryResponse.self, from: data)
    }

    public func predictPinyin(
        taskId: String,
        context: String,
        scheme: PinyinScheme,
        rawInput: String,
        segmentations: [[String]],
        isCompleteFlags: [[Bool]],
        baseCandidates: [Candidate],
        maxResults: Int = 8,
        englishMode: Bool = false,
        preferEnglish: Bool = false,
        timeoutSec: Double = 0.65
    ) async -> PredictPinyinResponse? {
        let ticket = nextPinyinTicket()
        // Send a wider offline strip so the daemon can pin first-3-pages common chars by base_score.
        let candPayload: [[String: Any]] = baseCandidates.prefix(24).map { c in
            var dict: [String: Any] = [
                "text": c.text,
                "pinyin": c.pinyin,
                "score": c.score,
                "consumed_syllables": c.consumedSyllables,
                "consumed_input_length": c.consumedInputLength,
            ]
            if let ann = c.annotation {
                dict["annotation"] = ann
            }
            return dict
        }
        let payload: [String: Any] = [
            "action": "predict_pinyin",
            "task_id": taskId,
            "context": context,
            "scheme": scheme.rawValue,
            "raw_input": rawInput,
            "segmentations": segmentations,
            "is_complete_flags": isCompleteFlags,
            "base_candidates": candPayload,
            "max_results": maxResults,
            "english_mode": englishMode,
            "prefer_english": preferEnglish,
        ]
        guard let data = await sendRequest(
            payload,
            timeoutSec: timeoutSec,
            shouldProceed: { [weak self] in self?.isCurrentPinyinTicket(ticket) ?? false }
        ) else { return nil }
        return try? JSONDecoder().decode(PredictPinyinResponse.self, from: data)
    }

    public func predictNext(
        taskId: String,
        context: String,
        maxResults: Int = 6,
        englishMode: Bool = false,
        timeoutSec: Double = 0.85
    ) async -> PredictNextResponse? {
        let ticket = nextPredictTicket()
        let payload: [String: Any] = [
            "action": "predict_next",
            "task_id": taskId,
            "context": context,
            "max_results": maxResults,
            "english_mode": englishMode,
        ]
        guard let data = await sendRequest(
            payload,
            timeoutSec: timeoutSec,
            shouldProceed: { [weak self] in self?.isCurrentNextTicket(ticket) ?? false }
        ) else { return nil }
        return try? JSONDecoder().decode(PredictNextResponse.self, from: data)
    }

    public func warmContext(taskId: String, context: String) {
        let payload: [String: Any] = [
            "action": "warm_context",
            "task_id": taskId,
            "context": context,
        ]
        queue.async { [socketPath] in
            _ = Self.sendSync(socketPath: socketPath, payload: payload, timeoutSec: 0.8)
        }
    }

    public func clearContext(taskId: String) {
        let payload: [String: Any] = [
            "action": "clear_context",
            "task_id": taskId,
        ]
        queue.async { [socketPath] in
            _ = Self.sendSync(socketPath: socketPath, payload: payload, timeoutSec: 0.5)
        }
    }

    private func sendRequest(
        _ payload: [String: Any],
        timeoutSec: Double,
        shouldProceed: (@Sendable () -> Bool)? = nil
    ) async -> Data? {
        let path = self.socketPath
        return await withCheckedContinuation { continuation in
            queue.async {
                if let shouldProceed, !shouldProceed() {
                    continuation.resume(returning: nil)
                    return
                }
                let result = Self.sendSync(socketPath: path, payload: payload, timeoutSec: timeoutSec)
                continuation.resume(returning: result)
            }
        }
    }

    private static func sendSync(socketPath: String, payload: [String: Any], timeoutSec: Double) -> Data? {
        guard FileManager.default.fileExists(atPath: socketPath) else { return nil }
        guard var jsonData = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        jsonData.append(0x0A) // newline delimiter

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        // Prevent SIGPIPE crashes if daemon restarts mid-write
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        // Configure send & receive timeouts
        let sec = Int(timeoutSec)
        let usec = Int32((timeoutSec - Double(sec)) * 1_000_000)
        var tv = timeval(tv_sec: sec, tv_usec: usec)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard pathBytes.count <= maxPathLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            for (i, b) in pathBytes.enumerated() {
                ptr[i] = CChar(bitPattern: b)
            }
            ptr[pathBytes.count] = 0
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectRes == 0 else { return nil }

        // Write full payload
        let wroteAll: Bool = jsonData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            var totalSent = 0
            while totalSent < rawBuf.count {
                let sent = Darwin.send(fd, base.advanced(by: totalSent), rawBuf.count - totalSent, 0)
                if sent <= 0 { return false }
                totalSent += sent
            }
            return true
        }
        guard wroteAll else { return nil }

        // Read until newline or EOF
        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(0x0A) { break }
        }
        guard !response.isEmpty else { return nil }
        if let nl = response.firstIndex(of: 0x0A) {
            return response.subdata(in: 0..<nl)
        }
        return response
    }
}
