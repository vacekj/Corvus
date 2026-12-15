import CorvusCore
import Foundation
import os

/// Transcripts of voice messages and other audio, sent and received, made on this Mac by corvus-whisper
/// (Whisper large-v3 on Core ML, language detected per message). One at a time; the helper process, and the
/// model it holds in memory, ends after a few minutes without work.
@MainActor @Observable
final class Transcriber {
    static let enabledKey = "media.transcribeAudio"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    struct Job: Equatable {
        let conv: String
        let ts: Int64
        let author: String
        let index: Int
        let token: String
    }

    /// Attachment tokens queued or being transcribed.
    private(set) var pending: Set<String> = []
    /// The model in use ("openai_whisper-large-v3…") and where it was found.
    private(set) var modelName = ""
    private(set) var modelSource = ""
    private(set) var downloading = false

    @ObservationIgnored private var queue: [Job] = []
    @ObservationIgnored var running = false
    /// Attachments that could not be transcribed (unreadable format, no file): not tried again this session.
    @ObservationIgnored private(set) var failed: Set<String> = []

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var input: FileHandle?
    @ObservationIgnored private var buffer = Data()
    @ObservationIgnored private var waiting: [String: CheckedContinuation<(String, String), Error>] = [:]
    @ObservationIgnored private var nextId = 0
    @ObservationIgnored private var idleTask: Task<Void, Never>?

    private static let log = Logger(subsystem: "io.github.corvus.mac", category: "transcription")
    private static let idleSeconds = 300.0

    func enqueue(_ job: Job, first: Bool = false) {
        guard !pending.contains(job.token), !failed.contains(job.token) else { return }
        pending.insert(job.token)
        if first { queue.insert(job, at: 0) } else { queue.append(job) }
    }

    func next() -> Job? { queue.isEmpty ? nil : queue.removeFirst() }

    func finish(_ job: Job, failed didFail: Bool) {
        pending.remove(job.token)
        if didFail { failed.insert(job.token) }
    }

    /// Drops the queue (the setting was switched off). The note being transcribed finishes.
    func cancelQueued() {
        for j in queue { pending.remove(j.token) }
        queue.removeAll()
    }

    /// Text and detected language of an audio file.
    func transcribe(_ file: URL) async throws -> (text: String, language: String) {
        idleTask?.cancel()
        try startIfNeeded()
        nextId += 1
        let id = String(nextId)
        let line = try JSONSerialization.data(withJSONObject: ["id": id, "path": file.path]) + Data("\n".utf8)
        defer { scheduleIdleStop() }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<(String, String), Error>) in
            waiting[id] = c
            do { try input?.write(contentsOf: line) } catch {
                waiting[id] = nil
                c.resume(throwing: error)
            }
        }
    }

    func stop() {
        idleTask?.cancel()
        try? input?.close()
        input = nil
        process = nil
    }

    private func startIfNeeded() throws {
        if let process, process.isRunning { return }
        guard let exe = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("corvus-whisper"),
              FileManager.default.isExecutableFile(atPath: exe.path) else {
            throw RpcError("The transcription helper is missing.")
        }
        let p = Process()
        p.executableURL = exe
        let stdin = Pipe(), stdout = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = FileHandle.nullDevice
        stdout.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            Task { @MainActor in self?.received(d) }
        }
        p.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            Task { @MainActor in self?.ended(proc, status: status) }
        }
        try p.run()
        process = p
        input = stdin.fileHandleForWriting
        buffer.removeAll()
    }

    private func received(_ d: Data) {
        guard !d.isEmpty else { return }
        buffer.append(d)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let o = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else { continue }
            if let event = o["event"] as? String {
                switch event {
                case "downloading": downloading = true
                case "model":
                    downloading = false
                    modelName = o["name"] as? String ?? ""
                    modelSource = o["source"] as? String ?? ""
                default: break
                }
                continue
            }
            guard let id = o["id"] as? String, let c = waiting.removeValue(forKey: id) else { continue }
            if let e = o["error"] as? String {
                Self.log.error("transcription failed: \(e, privacy: .public)")
                c.resume(throwing: RpcError("Transcription failed."))
            } else {
                c.resume(returning: (o["text"] as? String ?? "", o["language"] as? String ?? ""))
            }
        }
    }

    private func ended(_ p: Process, status: Int32) {
        guard p === process || process == nil else { return }
        if status != 0 { Self.log.error("corvus-whisper ended with status \(status)") }
        process = nil
        input = nil
        downloading = false
        let w = waiting
        waiting.removeAll()
        for c in w.values { c.resume(throwing: RpcError("The transcription helper stopped.")) }
    }

    private func scheduleIdleStop() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleSeconds))
            guard !Task.isCancelled, let self, self.waiting.isEmpty, !self.running else { return }
            self.stop()
        }
    }
}

extension AppModel {
    /// Queues the audio attachments of `m` that have no transcript yet. `first`: ahead of the queue (shown now).
    func transcribeAudio(_ key: String, _ m: Message, first: Bool = false) {
        guard Transcriber.enabled, !m.deleted, !m.viewOnce, let c = chats.convs[key] else { return }
        let author = chats.effectiveAuthor(c, m)
        for (i, a) in m.attachments.enumerated() where a.isAudio && !a.isSticker && a.transcript == nil {
            transcriber.enqueue(.init(conv: key, ts: m.ts, author: author, index: i, token: attachmentToken(m, i)), first: first)
        }
        pumpTranscriptions()
    }

    private func pumpTranscriptions() {
        guard !transcriber.running, let job = transcriber.next() else { return }
        transcriber.running = true
        Task {
            var failed = false
            defer {
                transcriber.running = false
                transcriber.finish(job, failed: failed)
                pumpTranscriptions()
            }
            guard Transcriber.enabled, let att = audioAttachment(job), att.transcript == nil else { return }
            do {
                let data = try await fetchAttachmentData(job.conv, att)
                guard !data.isEmpty else { throw RpcError("The audio file is empty.") }
                let suffix = AttachmentPolicy.mediaSuffix(filename: att.filename, contentType: att.contentType, fallback: "m4a")
                let url = try Media.writeTemp(data, name: "transcribe." + suffix)
                defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
                let r = try await transcriber.transcribe(url)
                // The message may have moved (or gone) while Whisper worked.
                guard let c = chats.convs[job.conv], let mi = chats.findMessage(c, ts: job.ts, authors: [job.author]),
                      job.index < c.msgs[mi].attachments.count,
                      WaveformStore.key(c.msgs[mi].attachments[job.index]) == WaveformStore.key(att) else { return }
                chats.convs[job.conv]!.msgs[mi].attachments[job.index].transcript = r.text
                chats.convs[job.conv]!.msgs[mi].attachments[job.index].transcriptLanguage = r.language
                persist(Records.attachmentsUpdate(job.conv, chats.convs[job.conv]!.msgs[mi]))
                if job.conv == current { updateSearch() }
            } catch {
                failed = true
            }
        }
    }

    private func audioAttachment(_ job: Transcriber.Job) -> Attachment? {
        guard let c = chats.convs[job.conv], let mi = chats.findMessage(c, ts: job.ts, authors: [job.author]),
              job.index < c.msgs[mi].attachments.count else { return nil }
        return c.msgs[mi].attachments[job.index]
    }
}

enum TranscriberModel {
    /// "openai_whisper-large-v3-v20240930_626MB", "MacWhisper" → "large-v3 turbo, compressed (MacWhisper)".
    static func label(_ name: String, _ source: String) -> String {
        var s = name.contains("v20240930") || name.contains("turbo") ? "large-v3 turbo" : "large-v3"
        if name.range(of: #"_\d+MB$"#, options: .regularExpression) != nil { s += ", compressed" }
        return source.isEmpty ? s : "\(s) (\(source))"
    }
}
