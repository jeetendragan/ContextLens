import AppKit
import AVFoundation
import Speech
import SwiftUI

// Voice follow-ups: click the mic in a card's follow-up bar, speak, and the question is asked when you stop.
//
// Speech to text runs on this Mac. Audio comes from `MicCapture` and goes to a `SpeechEngine`:
//   • `AppleSpeechEngine`  — SpeechAnalyzer + SpeechTranscriber (macOS 26+), Apple's newer on-device model.
//   • `LegacySpeechEngine` — SFSpeechRecognizer, on-device where the language allows it (older macOS).
// Another engine (e.g. Whisper large-v3-turbo through WhisperKit, for accents SpeechAnalyzer struggles with)
// only needs to implement `SpeechEngine` and be returned by `SpeechEngines.make()`.

// MARK: - Engine interface

protocol SpeechEngine: AnyObject {
    /// Shown in logs and Settings.
    var name: String { get }
    /// Live text so far (finished words plus the current guess). Called on the main thread.
    var onText: ((String) -> Void)? { get set }
    /// Load the model (downloading it the first time) and get ready for audio.
    /// `hints` are names and terms likely to be said, which the engine may favour. `status` reports slow steps.
    func prepare(hints: [String], status: @escaping @MainActor (String) -> Void) async throws
    /// A chunk of microphone audio, in whatever format the mic delivers. Called on the audio thread.
    func append(_ buffer: AVAudioPCMBuffer)
    /// No more audio: returns the final text.
    func finish() async -> String
    func cancel() async
}

struct VoiceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum SpeechEngines {
    /// The engine to use on this Mac.
    static func make() -> SpeechEngine {
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable {
            return AppleSpeechEngine(localeID: AppSettings.shared.voiceLocale)
        }
        return LegacySpeechEngine(localeID: AppSettings.shared.voiceLocale)
    }

    /// Whether the chosen engine needs the Speech Recognition permission on top of the microphone.
    static var needsSpeechPermission: Bool {
        if #available(macOS 26.0, *), SpeechTranscriber.isAvailable { return false }
        return true
    }
}

// MARK: - Apple SpeechAnalyzer (macOS 26+)

@available(macOS 26.0, *)
final class AppleSpeechEngine: SpeechEngine, @unchecked Sendable {
    let name = "Apple SpeechAnalyzer"
    var onText: ((String) -> Void)?

    private let localeID: String?
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private let lock = NSLock()
    private var format: AVAudioFormat?          // what the analyzer wants
    private var converter: AVAudioConverter?
    private var finalized = ""
    private var volatile = ""

    init(localeID: String?) { self.localeID = localeID }

    /// The supported locale closest to the one asked for (or the system's), else US English.
    static func locale(for id: String?) async -> Locale? {
        let wanted = id.map { Locale(identifier: $0) } ?? Locale.current
        if let l = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) { return l }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    func prepare(hints: [String], status: @escaping @MainActor (String) -> Void) async throws {
        guard let locale = await Self.locale(for: localeID) else {
            throw VoiceError(message: "Speech recognition doesn't support your language yet.")
        }
        // SpeechTranscriber is Apple's newer long-form model. (DictationTranscriber, the older dictation model,
        // was tried too: it dropped words and did worse with names, and ignored contextual hints just the same.)
        let module = SpeechTranscriber(locale: locale,
                                       transcriptionOptions: [],
                                       reportingOptions: [.volatileResults, .fastResults],
                                       attributeOptions: [])
        // The model for each language is downloaded once by macOS and shared by all apps.
        if await AssetInventory.status(forModules: [module]) != .installed {
            await status("Downloading the speech model (one time)…")
            lensLog.notice("voice: installing speech assets for \(locale.identifier, privacy: .public)")
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
        }
        let analyzer = SpeechAnalyzer(modules: [module],
                                      options: .init(priority: .userInitiated, modelRetention: .lingering))
        if !hints.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = hints
            do { try await analyzer.setContext(context) } catch {
                lensLog.notice("voice: hints not accepted: \(error.localizedDescription, privacy: .public)")
            }
        }
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
        try await analyzer.prepareToAnalyze(in: format)

        lock.withLock {
            self.format = format
            finalized = ""
            volatile = ""
        }
        resultsTask = Task { [weak self] in
            await self?.collect(module.results.map { (String($0.text.characters), $0.isFinal) })
        }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        self.analyzer = analyzer
        try await analyzer.start(inputSequence: stream)
        lensLog.notice("voice: SpeechAnalyzer ready, locale=\(locale.identifier, privacy: .public) format=\(format?.description ?? "native", privacy: .public) hints=\(hints.count)")
    }

    /// Finished pieces are appended; the latest unfinished guess replaces the previous one.
    private func collect<S: AsyncSequence>(_ results: S) async where S.Element == (String, Bool) {
        do {
            for try await (piece, isFinal) in results {
                let text: String = lock.withLock {
                    if isFinal {
                        finalized += piece
                        volatile = ""
                    } else {
                        volatile = piece
                    }
                    return finalized + volatile
                }
                await MainActor.run { self.onText?(text.trimmed) }
            }
        } catch {
            lensLog.error("voice: results failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let input else { return }
        guard let out = convert(buffer) else { return }
        input.yield(AnalyzerInput(buffer: out))
    }

    func finish() async -> String {
        input?.finish()
        input = nil
        do { try await analyzer?.finalizeAndFinishThroughEndOfInput() } catch {
            lensLog.error("voice: finalize failed: \(error.localizedDescription, privacy: .public)")
        }
        // The results stream ends once the analyzer has finished; don't wait forever for it.
        if let resultsTask {
            let done = Task { await resultsTask.value }
            let timeout = Task { try? await Task.sleep(for: .seconds(3)); resultsTask.cancel() }
            await done.value
            timeout.cancel()
        }
        analyzer = nil
        return lock.withLock { (finalized + volatile).trimmed }
    }

    func cancel() async {
        input?.finish()
        input = nil
        resultsTask?.cancel()
        await analyzer?.cancelAndFinishNow()
        analyzer = nil
    }

    /// Microphone audio → the analyzer's format (usually 16 kHz mono).
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let format, buffer.format != format else { return buffer }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}

// MARK: - SFSpeechRecognizer (older macOS)

final class LegacySpeechEngine: SpeechEngine, @unchecked Sendable {
    let name = "Apple SFSpeechRecognizer"
    var onText: ((String) -> Void)?

    private let localeID: String?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var transcript = ""
    private var finalWaiter: CheckedContinuation<Void, Never>?
    private var isFinal = false

    init(localeID: String?) { self.localeID = localeID }

    func prepare(hints: [String], status: @escaping @MainActor (String) -> Void) async throws {
        let wanted = localeID.map { Locale(identifier: $0) } ?? Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: wanted) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else {
            throw VoiceError(message: "Speech recognition isn't available for your language right now.")
        }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        req.contextualStrings = hints
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        request = req
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = (result?.isFinal ?? false) || error != nil
            DispatchQueue.main.async {
                guard let self else { return }
                if let text {
                    self.transcript = text
                    self.onText?(text)
                }
                if final {
                    self.isFinal = true
                    self.finalWaiter?.resume()
                    self.finalWaiter = nil
                }
            }
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) { request?.append(buffer) }

    @MainActor
    func finish() async -> String {
        request?.endAudio()
        if !isFinal {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                finalWaiter = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.finalWaiter?.resume()
                    self?.finalWaiter = nil
                }
            }
        }
        task?.cancel()
        task = nil
        request = nil
        return transcript.trimmed
    }

    @MainActor
    func cancel() async {
        task?.cancel()
        task = nil
        request = nil
        finalWaiter?.resume()
        finalWaiter = nil
    }
}

// MARK: - Microphone

/// The default input device, tapped with AVAudioEngine. Buffers go to `onBuffer` on the audio thread.
final class MicCapture {
    private let engine = AVAudioEngine()
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    var onLevel: ((Float) -> Void)?

    static var status: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .audio) }

    func start() throws {
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw VoiceError(message: "No microphone found.")
        }
        node.removeTap(onBus: 0)
        node.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.onBuffer?(buffer)
            let level = Self.level(of: buffer)
            DispatchQueue.main.async { self?.onLevel?(level) }
        }
        engine.prepare()
        try engine.start()
    }

    func stop() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
    }

    /// Rough loudness, about −50 dB … −10 dB → 0…1.
    static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        return min(1, max(0, (20 * log10(max(rms, 1e-6)) + 50) / 40))
    }
}

enum VoicePermissions {
    static var speechStatus: SFSpeechRecognizerAuthorizationStatus { SFSpeechRecognizer.authorizationStatus() }

    static var granted: Bool {
        MicCapture.status == .authorized && (!SpeechEngines.needsSpeechPermission || speechStatus == .authorized)
    }

    /// Asks for whatever is still undecided. True when everything needed is allowed.
    static func request() async -> Bool {
        if MicCapture.status == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        if SpeechEngines.needsSpeechPermission, speechStatus == .notDetermined {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                SFSpeechRecognizer.requestAuthorization { _ in c.resume() }
            }
        }
        return granted
    }
}

// MARK: - Follow-up by voice (one per card)

@MainActor
final class VoiceFollowUp: ObservableObject {
    enum Phase: Equatable { case idle, preparing(String), listening, finishing }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var transcript = ""
    @Published private(set) var level: Float = 0
    /// A short note shown in the bar for a few seconds (a problem, or nothing heard).
    @Published private(set) var note: String?

    /// Receives the finished question.
    var onQuestion: ((String) -> Void)?
    /// Names and terms on the card, to help the recognizer with them.
    var hints: () -> [String] = { [] }

    /// Only one card listens at a time.
    private static weak var active: VoiceFollowUp?

    private var mic: MicCapture?
    private var engine: SpeechEngine?
    private var startedAt = Date()
    private var lastChange = Date()
    private var timer: Timer?
    private var escMonitor: Any?
    private var session = 0

    var isBusy: Bool { phase != .idle }

    func toggle() {
        switch phase {
        case .idle: Task { await start() }
        case .listening: Task { await stop(send: true) }
        case .preparing: Task { await stop(send: false) }
        case .finishing: break
        }
    }

    func cancel() {
        guard phase != .idle else { return }
        Task { await stop(send: false) }
    }

    func start() async {
        guard phase == .idle else { return }
        if let other = Self.active, other !== self { other.cancel() }
        Self.active = self
        session += 1
        let mySession = session
        note = nil
        transcript = ""
        phase = .preparing("Getting the mic ready…")

        if !VoicePermissions.granted {
            phase = .preparing("Asking for microphone access…")
            guard await VoicePermissions.request() else {
                phase = .idle
                show(note: "Context Lens needs the Microphone permission. Allow it in System Settings › Privacy & Security.")
                return
            }
        }
        guard mySession == session else { return }

        let engine = SpeechEngines.make()
        engine.onText = { [weak self] text in
            guard let self, self.session == mySession, self.phase == .listening || self.phase == .finishing else { return }
            if text != self.transcript {
                self.transcript = text
                self.lastChange = Date()
            }
        }
        self.engine = engine
        let t0 = Date()
        do {
            try await engine.prepare(hints: hints()) { [weak self] s in
                if self?.session == mySession, case .preparing = self?.phase { self?.phase = .preparing(s) }
            }
        } catch {
            lensLog.error("voice: prepare failed: \(error.localizedDescription, privacy: .public)")
            guard mySession == session else { return }
            await engine.cancel()
            self.engine = nil
            phase = .idle
            show(note: error.localizedDescription)
            return
        }
        guard mySession == session, case .preparing = phase else { await engine.cancel(); return }

        let mic = MicCapture()
        mic.onBuffer = { [weak engine] buffer in engine?.append(buffer) }
        mic.onLevel = { [weak self] level in
            if self?.session == mySession { self?.level = level }
        }
        do {
            try mic.start()
        } catch {
            lensLog.error("voice: mic failed: \(error.localizedDescription, privacy: .public)")
            await engine.cancel()
            self.engine = nil
            phase = .idle
            show(note: error.localizedDescription)
            return
        }
        self.mic = mic
        startedAt = Date()
        lastChange = Date()
        phase = .listening
        lensLog.notice("voice: listening (\(engine.name, privacy: .public)), ready in \(Int(Date().timeIntervalSince(t0) * 1000))ms")

        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Esc stops listening even if you've clicked into another app meanwhile.
        escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard e.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.cancel() }
        }
    }

    /// Sends after a pause once something was said; gives up on silence; caps a question at a minute.
    private func tick() {
        guard phase == .listening else { return }
        let elapsed = Date().timeIntervalSince(startedAt)
        let quiet = Date().timeIntervalSince(lastChange)
        if !transcript.isEmpty && quiet > 1.8 && level < 0.55 {
            Task { await stop(send: true) }
        } else if transcript.isEmpty && elapsed > 10 {
            Task { await stop(send: true) }
        } else if elapsed > 60 {
            Task { await stop(send: true) }
        }
    }

    private func stop(send: Bool) async {
        guard phase != .idle, phase != .finishing else { return }
        let wasListening = phase == .listening
        timer?.invalidate()
        timer = nil
        if let escMonitor { NSEvent.removeMonitor(escMonitor) }
        escMonitor = nil
        mic?.stop()
        mic = nil
        level = 0
        guard let engine else {
            session += 1
            phase = .idle
            return
        }
        self.engine = nil
        if !send || !wasListening {
            session += 1
            await engine.cancel()
            phase = .idle
            transcript = ""
            lensLog.notice("voice: cancelled")
            return
        }
        phase = .finishing
        let t0 = Date()
        let text = await engine.finish()
        session += 1
        phase = .idle
        transcript = ""
        lensLog.notice("voice: heard \(text.count) chars, final text in \(Int(Date().timeIntervalSince(t0) * 1000))ms")
        if text.isEmpty {
            show(note: "Didn't catch that. Click the mic and try again.")
        } else {
            onQuestion?(text)
        }
    }

    private func show(note: String) {
        self.note = note
        let n = note
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.note == n { self?.note = nil }
        }
    }

    /// For offscreen renders of the card: show the listening state.
    func debugShow(transcript: String, level: Float) {
        phase = .listening
        self.transcript = transcript
        self.level = level
    }

    /// For the debug harness: run an audio file through the same engine path, in real time-ish chunks.
    static func transcribe(file url: URL, hints: [String]) async throws -> (text: String, engine: String, prepareMs: Int, finishMs: Int) {
        let engine = SpeechEngines.make()
        let t0 = Date()
        try await engine.prepare(hints: hints) { _ in }
        let prepareMs = Int(Date().timeIntervalSince(t0) * 1000)
        let file = try AVAudioFile(forReading: url)
        let chunk: AVAudioFrameCount = 4096
        while file.framePosition < file.length {
            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk) else { break }
            try file.read(into: buf, frameCount: chunk)
            if buf.frameLength == 0 { break }
            engine.append(buf)
            try? await Task.sleep(for: .milliseconds(Int(Double(buf.frameLength) / file.processingFormat.sampleRate * 1000 / 4)))
        }
        let t1 = Date()
        let text = await engine.finish()
        return (text, engine.name, prepareMs, Int(Date().timeIntervalSince(t1) * 1000))
    }
}

/// Names and bold terms on a card, for the recognizer.
enum VoiceHints {
    static func from(markdown: String) -> [String] {
        var out: [String] = []
        if let title = CardContent(markdown).title { out.append(title) }
        if let re = try? NSRegularExpression(pattern: #"\*\*([^*]{2,40})\*\*"#) {
            let ns = markdown as NSString
            for m in re.matches(in: markdown, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range(at: 1))
                if raw.trimmed.hasSuffix(":") { continue }   // a label, like **Role:**
                let s = raw.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
                if !s.isEmpty, !out.contains(s) { out.append(s) }
            }
        }
        return Array(out.prefix(20))
    }
}
