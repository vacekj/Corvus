import Darwin
import Foundation
import WhisperKit

// corvus-whisper: Whisper large-v3 (WhisperKit, Core ML) in a process of its own, for transcripts of voice
// messages. Corvus writes requests to stdin as JSON lines, {"id": "…", "path": "/…/audio.m4a"}, and reads
// {"id": "…", "text": "…", "language": "cs"} or {"id": "…", "error": "…"} from stdout, plus
// {"event": "model", "name": "…", "source": "…"} and {"event": "downloading"}. The process ends when Corvus
// closes stdin, which lets go of the model (gigabytes of memory).
//
// The model is taken from where it already is: the Hugging Face cache, MacWhisper's and Hex's model folders,
// or Corvus's own folder. Only when none has it is it downloaded: with the `hf` command (Xet transfers) into
// the Hugging Face cache, else over HTTPS into Corvus's folder; with the Hugging Face token when there is one.

setvbuf(stdout, nil, _IOLBF, 0)
let fm = FileManager.default
let home = fm.homeDirectoryForCurrentUser
let env = ProcessInfo.processInfo.environment
let modelRepo = "argmaxinc/whisperkit-coreml"
let fullVariant = "openai_whisper-large-v3"
let corvusDir = home.appendingPathComponent("Library/Application Support/Corvus/whisper")

let outLock = NSLock()
func emit(_ o: [String: Any]) {
    guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
    outLock.lock()
    FileHandle.standardOutput.write(d + Data("\n".utf8))
    outLock.unlock()
}

func log(_ s: String) { FileHandle.standardError.write(Data("corvus-whisper: \(s)\n".utf8)) }

// MARK: - Finding the model

struct Candidate {
    let url: URL
    let source: String
    let full: Bool      // large-v3 (32 decoder layers), not the large-v3 turbo (4)
    let quantized: Bool // "…_626MB": compressed weights

    var rank: Int { (full ? 0 : 2) + (quantized ? 1 : 0) }
    var name: String { url.lastPathComponent }
}

func exists(_ u: URL, _ p: String) -> Bool { fm.fileExists(atPath: u.appendingPathComponent(p).path) }

/// A complete WhisperKit model folder (an unfinished download lacks some of these files).
func isModel(_ u: URL) -> Bool {
    ["MelSpectrogram", "AudioEncoder", "TextDecoder"].allSatisfy {
        exists(u, "\($0).mlmodelc/coremldata.bin") && exists(u, "\($0).mlmodelc/model.mil")
    } && exists(u, "AudioEncoder.mlmodelc/weights/weight.bin") && exists(u, "TextDecoder.mlmodelc/weights/weight.bin")
}

func candidate(_ u: URL, source: String) -> Candidate? {
    let name = u.lastPathComponent
    guard name.hasPrefix(fullVariant), isModel(u) else { return nil }
    var layers = name.contains("v20240930") || name.contains("turbo") ? 4 : 32
    if let d = try? Data(contentsOf: u.appendingPathComponent("config.json")),
       let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let n = o["decoder_layers"] as? Int {
        layers = n
    }
    let quantized = name.range(of: #"_\d+MB$"#, options: .regularExpression) != nil
    return Candidate(url: u, source: source, full: layers > 4, quantized: quantized)
}

/// Model folders below `root`, at most `depth` levels down; `enter` decides which folders are searched.
func scan(_ root: URL, source: String, depth: Int, enter: (URL, Int) -> Bool = { _, _ in true }) -> [Candidate] {
    var found: [Candidate] = []
    func walk(_ dir: URL, _ level: Int) {
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                                                       options: [.skipsHiddenFiles]) else { return }
        for u in items {
            guard (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  !u.lastPathComponent.hasSuffix(".mlmodelc") else { continue }
            if let c = candidate(u, source: source) { found.append(c); continue }
            if level < depth, enter(u, level) { walk(u, level + 1) }
        }
    }
    walk(root, 0)
    return found
}

/// The Hugging Face hub caches, as huggingface_hub finds them.
func hubCaches() -> [URL] {
    var dirs: [String] = []
    if let c = env["HF_HUB_CACHE"], !c.isEmpty { dirs.append(c) }
    if let h = env["HF_HOME"], !h.isEmpty { dirs.append(h + "/hub") }
    if let x = env["XDG_CACHE_HOME"], !x.isEmpty { dirs.append(x + "/huggingface/hub") }
    dirs.append(home.path + "/.cache/huggingface/hub")
    var seen = Set<String>()
    return dirs.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).standardized }.filter { seen.insert($0.path).inserted }
}

let appSupport = home.appendingPathComponent("Library/Application Support")

func findModels() -> [Candidate] {
    var all: [Candidate] = []
    for hub in hubCaches() {
        // models--<org>--<repo>/snapshots/<revision>/<variant>
        all += scan(hub, source: "Hugging Face cache", depth: 3) { u, level in
            level > 0 || u.lastPathComponent.lowercased().contains("whisper")
        }
    }
    // MacWhisper: models/whisperkit/models/argmaxinc/whisperkit-coreml/<variant>
    all += scan(appSupport.appendingPathComponent("MacWhisper/models"), source: "MacWhisper", depth: 5)
    // Hex: Core ML models from WhisperKit (its GGUF files are for another engine)
    for dir in ["hex", "com.kitlangton.Hex"] {
        all += scan(appSupport.appendingPathComponent(dir), source: "Hex", depth: 6)
    }
    all += scan(corvusDir, source: "Corvus", depth: 5)
    // Stable sort: the best model, and among equals the first source above.
    return all.enumerated().sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }.map(\.element)
}

/// The tokenizer of large-v3 (the turbo model uses the same one): next to the model, or in the hub cache.
func findTokenizer(near model: URL) -> URL? {
    var dirs: [URL] = [model, model.appendingPathComponent("models/openai/whisper-large-v3")]
    var up = model
    for _ in 0..<5 {
        up = up.deletingLastPathComponent()
        dirs.append(up.appendingPathComponent("openai/whisper-large-v3"))
        dirs.append(up.appendingPathComponent("models/openai/whisper-large-v3"))
    }
    for hub in hubCaches() {
        for repo in ["models--openai--whisper-large-v3", "models--openai--whisper-large-v3-turbo"] {
            let snaps = hub.appendingPathComponent(repo + "/snapshots")
            dirs += ((try? fm.contentsOfDirectory(at: snaps, includingPropertiesForKeys: nil)) ?? [])
        }
    }
    dirs.append(corvusDir.appendingPathComponent("models/openai/whisper-large-v3"))
    return dirs.first { exists($0, "tokenizer.json") }
}

// MARK: - Downloading

func hfToken() -> String? {
    for k in ["HF_TOKEN", "HUGGING_FACE_HUB_TOKEN"] {
        if let t = env[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
    }
    var files: [String] = []
    if let p = env["HF_TOKEN_PATH"], !p.isEmpty { files.append(p) }
    if let h = env["HF_HOME"], !h.isEmpty { files.append(h + "/token") }
    files.append(home.path + "/.cache/huggingface/token")
    for f in files {
        if let t = try? String(contentsOfFile: (f as NSString).expandingTildeInPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
    }
    return nil
}

/// The `hf` command of huggingface_hub (Xet transfers when hf_xet is installed, which it is by default).
func hfCommand() -> URL? {
    let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
    let dirs = path + [home.path + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", home.path + "/.cargo/bin"]
    for name in ["hf", "huggingface-cli"] {
        for d in dirs where fm.isExecutableFile(atPath: d + "/" + name) { return URL(fileURLWithPath: d + "/" + name) }
    }
    return nil
}

/// `hf download …`: the snapshot folder it prints last, or nil.
func hfDownload(_ args: [String]) -> URL? {
    guard let exe = hfCommand() else { return nil }
    let p = Process()
    p.executableURL = exe
    p.arguments = ["download"] + args
    var e = env
    if let t = hfToken() { e["HF_TOKEN"] = t }
    e["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    p.environment = e
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.standardError
    do { try p.run() } catch { log("hf: \(error.localizedDescription)"); return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { log("hf download failed (\(p.terminationStatus))"); return nil }
    let last = String(decoding: data, as: UTF8.self).split(separator: "\n").last.map(String.init)?
        .trimmingCharacters(in: .whitespaces)
    guard let last, last.hasPrefix("/") else { return nil }
    return URL(fileURLWithPath: last)
}

func downloadModel() async throws -> URL {
    emit(["event": "downloading"])
    if let snap = hfDownload([modelRepo, "--include", "\(fullVariant)/*"]) {
        let u = snap.appendingPathComponent(fullVariant)
        if isModel(u) { return u }
    }
    log("downloading over HTTPS")
    try fm.createDirectory(at: corvusDir, withIntermediateDirectories: true)
    return try await WhisperKit.download(variant: fullVariant, downloadBase: corvusDir, from: modelRepo, token: hfToken())
}

func tokenizerFolder(for model: URL) -> URL {
    if let t = findTokenizer(near: model) { return t }
    if let snap = hfDownload(["openai/whisper-large-v3", "tokenizer.json", "tokenizer_config.json", "config.json"]),
       exists(snap, "tokenizer.json") { return snap }
    return corvusDir // WhisperKit downloads it there
}

// MARK: - Transcribing

var whisper: WhisperKit?

func load() async throws -> WhisperKit {
    if let whisper { return whisper }
    let model: URL
    let source: String
    if let best = findModels().first {
        model = best.url
        source = best.source
    } else {
        model = try await downloadModel()
        source = "Downloaded"
    }
    log("model \(model.path)")
    let config = WhisperKitConfig(modelFolder: model.path, tokenizerFolder: tokenizerFolder(for: model),
                                  verbose: false, logLevel: .error, prewarm: false, load: true, download: false)
    let w = try await WhisperKit(config)
    whisper = w
    emit(["event": "model", "name": model.lastPathComponent, "source": source])
    return w
}

func transcribe(_ path: String) async throws -> (String, String) {
    let w = try await load()
    // Language detected per file; long notes are cut at pauses.
    let options = DecodingOptions(task: .transcribe, language: nil, temperatureFallbackCount: 3, usePrefillPrompt: true,
                                  detectLanguage: true, skipSpecialTokens: true, chunkingStrategy: .vad)
    let results = try await w.transcribe(audioPath: path, decodeOptions: options)
    let text = results.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        .joined(separator: " ")
    return (text, results.first?.language ?? "")
}

let lines = AsyncStream<String> { continuation in
    Thread.detachNewThread {
        while let line = readLine(strippingNewline: true) { continuation.yield(line) }
        continuation.finish()
    }
}

Task {
    for await line in lines {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              let id = o["id"] as? String else { continue }
        if o["load"] as? Bool == true { // warm up without a file
            do { _ = try await load(); emit(["id": id, "text": ""]) } catch { emit(["id": id, "error": "\(error)"]) }
            continue
        }
        guard let path = o["path"] as? String else { continue }
        do {
            let (text, language) = try await transcribe(path)
            emit(["id": id, "text": text, "language": language])
        } catch {
            emit(["id": id, "error": "\(error)"])
        }
    }
    _exit(0) // stdin closed: Corvus quit or let go of the model
}
dispatchMain()
