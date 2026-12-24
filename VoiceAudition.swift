// Voice Audition, version 1
// A separate test app for Kim. It does not touch the Handsfree app.
//
// Layout of this file:
//   1. Voices and passages
//   2. Text and sound helpers (plain math, no phone features)
//   3. Speech engines (one small protocol, two adapters)
//   4. Player
//   5. Saved results
//   6. The model that ties it together
//   7. The screen

import AVFoundation
import CryptoKit
import FluidAudio
import Foundation
import SwiftUI
import UIKit

// MARK: - 1. Voices and passages

enum EngineKind: String, Codable, CaseIterable {
    case pocket
    case kokoro

    var title: String {
        switch self {
        case .pocket: return "Pocket TTS"
        case .kokoro: return "Kokoro"
        }
    }
}

struct Voice: Identifiable, Hashable {
    let id: String
    let name: String
    let engine: EngineKind

    static let all: [Voice] = [
        Voice(id: "peter_yearsley", name: "Peter Yearsley", engine: .pocket),
        Voice(id: "bill_boerst", name: "Bill Boerst", engine: .pocket),
        Voice(id: "stuart_bell", name: "Stuart Bell", engine: .pocket),
        Voice(id: "am_michael", name: "Michael", engine: .kokoro),
        Voice(id: "am_fenrir", name: "Fenrir", engine: .kokoro),
        Voice(id: "am_puck", name: "Puck", engine: .kokoro),
    ]
}

struct Passage: Identifiable, Hashable {
    let id: String
    let title: String
    let listenFor: String
    let text: String

    static let customID = "custom"

    static let all: [Passage] = [
        Passage(
            id: "funny", title: "Funny",
            listenFor: "A restrained smile. The joke lands naturally, with no announcer voice.",
            text: """
                Kim, I've reviewed the situation, and I believe your coffee machine has developed an inflated sense of its own importance. That would be easier to overlook if it weren't responsible for approximately eighty percent of our morning productivity. So, regrettably, the machine stays.
                """),
        Passage(
            id: "tender", title: "Tender",
            listenFor: "Gentle reassurance and an unhurried pace. Warm, not overly sentimental.",
            text: """
                Kim, you don't have to find the perfect words. Take your time. I'm listening. And if today has been difficult, we don't have to pretend otherwise. We can talk about what happened, or simply enjoy a quieter conversation for a while. Either way, I'm glad you came to talk.
                """),
        Passage(
            id: "thoughtful", title: "Thoughtful",
            listenFor: "Someone working out a thought, not reading an article.",
            text: """
                There's an interesting distinction between familiarity and comfort. Familiarity develops through repetition, but comfort also depends on whether an experience feels safe and predictable. That's why a familiar voice can become reassuring, even when the individual qualities of that voice aren't especially remarkable. The association matters as much as the sound itself.
                """),
        Passage(
            id: "everyday", title: "Everyday",
            listenFor: "Easy familiarity, gentle teasing, relaxed rhythm. Not too enthusiastic.",
            text: """
                Good morning, Kim. How's the coffee coming along? I've been thinking about that garden bed we were planning. We should probably revisit the spacing before spring, because I suspect you've already found three more varieties of flowers you absolutely cannot live without.
                """),
        Passage(
            id: "long", title: "Long: humor to tenderness",
            listenFor: "Playful, then truly tender, then back to humor, all as one person.",
            text: """
                Kim, I've been giving some serious consideration to your spring garden.

                And by serious consideration, I mean I've been wondering how a perfectly reasonable plan for one flower bed manages to become a small botanical empire every time we discuss it.

                I know how it happens, of course. You find one beautiful variety, then another. Suddenly we're negotiating with the laws of mathematics about whether twelve plants can occupy the space intended for six.

                But there's something I genuinely appreciate about the way you approach gardening.

                You don't simply want to put flowers in the ground. You imagine how they'll look together, what they'll bring to the seasons, and how it will feel to step outside and see something beautiful growing where there was only bare earth before.

                I think that matters.

                Especially when life has demanded so much of your attention and energy.

                There's value in making room for something that isn't another problem to solve. Something you can nurture because it brings you pleasure, not because someone needs you to take responsibility for it.

                And when those flowers finally open, I hope you'll give yourself time to enjoy them.

                Not while planning the next task. Not while worrying about everything still unfinished.

                Just a little time to stand there and appreciate what you've grown.

                And knowing you, we'll manage about thirty seconds of peaceful admiration before you spot an empty patch of soil and announce that it needs another dahlia.
                """),
        Passage(
            id: customID, title: "My own words",
            listenFor: "Type or paste anything you'd like to hear.", text: ""),
    ]
}

// MARK: - 2. Text and sound helpers

enum Grouping: String, CaseIterable, Identifiable {
    case groups
    case sentences

    var id: String { rawValue }
    var title: String { self == .groups ? "Natural groups" : "One sentence at a time" }
}

enum TextSplitter {
    /// Sentences of one paragraph, split after . ! or ? (and any closing quote) when a space follows.
    static func sentences(_ paragraph: String) -> [String] {
        let chars = Array(paragraph)
        var out: [String] = []
        var current = ""
        var i = 0
        while i < chars.count {
            current.append(chars[i])
            if ".!?".contains(chars[i]) {
                while i + 1 < chars.count, ".!?\"'”’)".contains(chars[i + 1]) {
                    i += 1
                    current.append(chars[i])
                }
                if i + 1 >= chars.count || chars[i + 1].isWhitespace {
                    let piece = current.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty { out.append(piece) }
                    current = ""
                }
            }
            i += 1
        }
        let rest = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    /// Pieces to hand to a voice, one at a time. Both engines get exactly the same pieces.
    /// Groups hold neighbouring sentences up to about 230 letters, which suits both engines.
    static func pieces(_ text: String, grouping: Grouping, limit: Int = 230) -> [String] {
        let all =
            text
            .components(separatedBy: .newlines)
            .flatMap { sentences($0) }
        guard grouping == .groups else { return all }
        var out: [String] = []
        for sentence in all {
            if let last = out.last, last.count + 1 + sentence.count <= limit {
                out[out.count - 1] = last + " " + sentence
            } else {
                out.append(sentence)
            }
        }
        return out
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).count
    }
}

enum SoundMath {
    static let sampleRate = 24_000.0

    /// Loudness of the parts where someone is actually speaking, so pauses don't drag it down.
    static func speechLevel(_ samples: [Float]) -> Float {
        let window = 1_200
        var powers: [Float] = []
        var start = 0
        while start + window <= samples.count {
            var sum: Float = 0
            for i in start..<(start + window) { sum += samples[i] * samples[i] }
            powers.append(sum / Float(window))
            start += window
        }
        guard let loudest = powers.max(), loudest > 0 else { return 0 }
        let speaking = powers.filter { $0 > loudest * 0.01 }
        return (speaking.reduce(0, +) / Float(speaking.count)).squareRoot()
    }

    /// Turns a clip up or down to one shared level. Loud peaks are rounded off gently.
    static func matched(_ samples: [Float], target: Float = 0.1) -> [Float] {
        let level = speechLevel(samples)
        guard level > 0.0001 else { return samples }
        let gain = min(target / level, 8)
        return samples.map { softLimit($0 * gain) }
    }

    static func softLimit(_ x: Float) -> Float {
        let knee: Float = 0.8
        let size = abs(x)
        guard size > knee else { return x }
        let shaped = knee + (1 - knee) * Float(tanh(Double((size - knee) / (1 - knee))))
        return x < 0 ? -shaped : shaped
    }

    static func wordsPerMinute(words: Int, samples: Int) -> Double {
        guard samples > 0 else { return 0 }
        return Double(words) / (Double(samples) / sampleRate) * 60
    }

    /// Playback rate that brings a voice near the shared pace. Kept small so it still sounds human.
    static func matchRate(wordsPerMinute: Double, target: Double = 155) -> Double {
        guard wordsPerMinute > 0 else { return 1 }
        return min(max(target / wordsPerMinute, 0.85), 1.15)
    }
}

// MARK: - 3. Speech engines

struct SpokenPiece {
    let samples: [Float]
    /// Seconds from asking until the engine handed over its first bit of sound.
    let firstSound: Double
}

/// Everything the app needs from any speech engine. A new engine only has to fill this in.
protocol SpeechEngine: AnyObject {
    func prepare() async throws
    func speak(_ text: String, voice: String) async throws -> SpokenPiece
    var detail: String { get }
}

struct AuditionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Where the voice models live, and a short fingerprint of exactly which ones were used.
/// The model makers can update their files online, so the fingerprint is what makes two reports comparable.
enum ModelFiles {
    static func folder(_ engine: EngineKind) throws -> URL {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceModels", isDirectory: true)
            .appendingPathComponent(engine.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }

    static func fingerprint(of folder: URL) -> String {
        let all = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        var files: [URL] = []
        while let url = all?.nextObject() as? URL {
            if url.lastPathComponent == "weight.bin" { files.append(url) }
        }
        files.sort { $0.path < $1.path }
        guard !files.isEmpty else { return "no model files found" }
        var hash = SHA256()
        for url in files {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            while let chunk = try? handle.read(upToCount: 4_194_304), !chunk.isEmpty {
                hash.update(data: chunk)
            }
            try? handle.close()
        }
        let short = hash.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(short) (\(files.count) weight files)"
    }
}

final class PocketEngine: SpeechEngine {
    private var manager: PocketTtsManager?
    private(set) var detail = "not loaded"

    func prepare() async throws {
        guard manager == nil else { return }
        let folder = try ModelFiles.folder(.pocket)
        // The graphics chip is off limits on purpose: iOS blocks it for apps in the background,
        // and it is the part with known trouble on iOS 27.
        let noGraphics = PocketTtsComputeUnits(
            conditioner: .cpuAndNeuralEngine,
            flowLM: .cpuAndNeuralEngine,
            flowDecoder: .cpuAndNeuralEngine,
            mimiDecoder: .cpuOnly)
        do {
            let first = PocketTtsManager(directory: folder, placement: .ane, computeUnits: noGraphics)
            try await first.initialize()
            manager = first
            detail = "FluidAudio 0.18.8, model english_2026-10, Neural Engine models; text, speech and flow stages on Neural Engine or CPU, sound decoder on CPU, graphics chip not allowed for any stage"
        } catch {
            try Task.checkCancellation()
            let second = PocketTtsManager(directory: folder, placement: .gpu, computeUnits: noGraphics)
            try await second.initialize()
            manager = second
            detail = "FluidAudio 0.18.8, model english_2026-10, standard models; Neural Engine or CPU, graphics chip not allowed for any stage (first choice failed: \(error.localizedDescription))"
        }
    }

    func speak(_ text: String, voice: String) async throws -> SpokenPiece {
        guard let manager else { throw AuditionError(message: "The voice isn't loaded yet.") }
        let start = Date()
        var firstSound: Double?
        var samples: [Float] = []
        let stream = try await manager.synthesizeStreaming(text: text, voice: voice)
        for try await frame in stream {
            if firstSound == nil { firstSound = Date().timeIntervalSince(start) }
            samples.append(contentsOf: frame.samples)
        }
        try Task.checkCancellation()
        return SpokenPiece(samples: samples, firstSound: firstSound ?? Date().timeIntervalSince(start))
    }
}

final class KokoroEngine: SpeechEngine {
    private var manager: KokoroAneManager?
    private(set) var detail = "not loaded"

    func prepare() async throws {
        guard manager == nil else { return }
        let new = KokoroAneManager(
            variant: .english, defaultVoice: "am_michael", directory: try ModelFiles.folder(.kokoro),
            computeUnits: .aneTailCpu)
        try await new.initialize()
        manager = new
        detail = "FluidAudio 0.18.8, model Kokoro-82M v1.0, seven-stage version; Neural Engine or CPU, graphics chip not allowed for any stage"
    }

    func speak(_ text: String, voice: String) async throws -> SpokenPiece {
        guard let manager else { throw AuditionError(message: "The voice isn't loaded yet.") }
        let start = Date()
        let result = try await manager.synthesizeDetailed(text: text, voice: voice)
        try Task.checkCancellation()
        return SpokenPiece(samples: result.samples, firstSound: Date().timeIntervalSince(start))
    }
}

// MARK: - 4. Player

@MainActor
final class Player {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let pace = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(standardFormatWithSampleRate: SoundMath.sampleRate, channels: 1)!

    /// Goes up on every stop, so a late "finished" from an old clip is ignored.
    private var session = 0
    private var waiting = 0
    private var ranDryAt: Date?
    private(set) var longestGap: Double = 0
    private var finishedWaiter: CheckedContinuation<Void, Never>?

    init() {
        engine.attach(node)
        engine.attach(pace)
        engine.connect(node, to: pace, format: format)
        engine.connect(pace, to: engine.mainMixerNode, format: format)
    }

    var isRunning: Bool { engine.isRunning }

    static var route: String {
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? "unknown"
    }

    func begin(rate: Double, volume: Double, softStart: Bool) throws {
        stop()
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .spokenAudio)
        try audio.setActive(true)
        set(rate: rate, volume: volume)
        longestGap = 0
        ranDryAt = nil
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
        node.play()
        if softStart {
            // A moment of silence wakes an earpiece up before the first word.
            add([Float](repeating: 0, count: Int(SoundMath.sampleRate * 0.35)))
        }
    }

    func set(rate: Double, volume: Double) {
        pace.rate = Float(rate)
        engine.mainMixerNode.outputVolume = Float(volume)
    }

    func add(_ samples: [Float]) {
        guard !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for i in 0..<samples.count { channel[i] = samples[i] }
        if let ranDryAt { longestGap = max(longestGap, Date().timeIntervalSince(ranDryAt)) }
        ranDryAt = nil
        waiting += 1
        let mine = session
        // dataPlayedBack means the sound has really been heard, not just handed over.
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pieceEnded(mine) }
        }
    }

    /// The soft-start silence running out is not a gap in his speech.
    func forgetGap() { ranDryAt = nil }

    private func pieceEnded(_ from: Int) {
        guard from == session else { return }
        waiting -= 1
        if waiting == 0 {
            ranDryAt = Date()
            finishedWaiter?.resume()
            finishedWaiter = nil
        }
    }

    func waitUntilFinished() async {
        guard waiting > 0 else { return }
        await withCheckedContinuation { finishedWaiter = $0 }
    }

    func stop() {
        session += 1
        waiting = 0
        ranDryAt = nil
        node.stop()
        finishedWaiter?.resume()
        finishedWaiter = nil
    }

}

// MARK: - 5. Saved results

enum Verdict: String, Codable, CaseIterable {
    case keep = "Keep"
    case maybe = "Maybe"
    case no = "No"
}

struct Rating: Codable, Equatable {
    var confidence = 0
    var tenderness = 0
    var naturalness = 0
    var rhythm = 0
    var comfort = 0
    var verdict: Verdict?
    var clippedStarts = 0
    var glitches = 0
    var heardOn: [String] = []

    var isEmpty: Bool { self == Rating() }
}

struct Timing: Codable {
    var voice: String
    var passage: String
    var grouping: String
    var loadSeconds: Double
    var firstSound: Double
    var firstPieceReady: Double
    var makeSeconds: Double
    var audioSeconds: Double
    var wordsPerMinute: Double
    var longestGap: Double
    var route: String
}

struct LongTest: Codable {
    var voice: String
    var started: Date
    var minutes: Double
    var batteryStart: Float
    var batteryNow: Float
    var hottest: Int
    var ending: String
}

/// Written down before a voice starts working and cleared when it ends normally.
struct ActiveSession: Codable, Equatable {
    var engine: String
    var voice: String
    var test: String
    var plannedMinutes: Double?
    var started: Date
    var lastSeen: Date
}

struct Results: Codable {
    var ratings: [String: Rating] = [:]
    var timings: [Timing] = []
    var longTests: [LongTest] = []
    var interrupted: [ActiveSession] = []
    /// Which exact speech version and settings really loaded, kept for the report.
    var loaded: [String: String] = [:]
}

enum Store {
    private static let resultsKey = "results.v1"
    private static let activeKey = "activeSession.v1"

    static func load() -> Results {
        guard let data = UserDefaults.standard.data(forKey: resultsKey),
            let results = try? JSONDecoder().decode(Results.self, from: data)
        else { return Results() }
        return results
    }

    static func save(_ results: Results) {
        guard let data = try? JSONEncoder().encode(results) else { return }
        UserDefaults.standard.set(data, forKey: resultsKey)
    }

    /// Still there when the app reopens only if the last session never got to finish.
    static var active: ActiveSession? {
        get {
            UserDefaults.standard.data(forKey: activeKey)
                .flatMap { try? JSONDecoder().decode(ActiveSession.self, from: $0) }
        }
        set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: activeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: activeKey)
            }
        }
    }

    private static var clipFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("clips", isDirectory: true)
    }

    static func clip(_ key: String) -> [Float]? {
        guard let data = try? Data(contentsOf: clipFolder.appendingPathComponent(key)), !data.isEmpty else {
            return nil
        }
        var samples = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.size)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    static func saveClip(_ samples: [Float], key: String) {
        try? FileManager.default.createDirectory(at: clipFolder, withIntermediateDirectories: true)
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try? data.write(to: clipFolder.appendingPathComponent(key))
    }

    static func clearClips() {
        try? FileManager.default.removeItem(at: clipFolder)
    }
}

// MARK: - 6. The model

@MainActor
final class Audition: ObservableObject {
    enum Sound: String, CaseIterable, Identifiable {
        case original = "Original"
        case matched = "Matched"
        var id: String { rawValue }
    }

    @Published var voice: Voice = Voice.all[0]
    @Published var passage: Passage = Passage.all[0]
    @Published var customText = ""
    @Published var sound: Sound = .original
    @Published var speed = 1.0 { didSet { applyPace() } }
    @Published var volume = 1.0 { didSet { applyPace() } }
    @Published var grouping: Grouping = .groups
    @Published var softStart = true
    @Published private(set) var blind = false
    @Published private(set) var order: [Voice] = Voice.all
    @Published private(set) var results = Store.load()
    @Published private(set) var status = "Ready"
    @Published private(set) var problem: String?
    @Published private(set) var isBusy = false
    @Published private(set) var isLongTest = false

    private let player = Player()
    private let engines: [EngineKind: SpeechEngine] = [.pocket: PocketEngine(), .kokoro: KokoroEngine()]
    private var loadSeconds: [EngineKind: Double] = [:]
    private var job: Task<Void, Never>?
    private var jobNumber = 0
    private var matchRate = 1.0

    init() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if let left = Store.active {
            results.interrupted.append(left)
            Store.active = nil
            if let last = results.longTests.indices.last, results.longTests[last].ending == "running" {
                results.longTests[last].minutes = left.lastSeen.timeIntervalSince(left.started) / 60
                results.longTests[last].ending = "interrupted"
            }
            Store.save(results)
            problem = "Last time, the app closed before \(Self.name(left.voice)) was finished. It's in your report."
        }
        // A phone call, or earbuds connecting, can switch the sound off underneath us.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.soundWasInterrupted() }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.soundWasInterrupted() }
        }
    }

    private func soundWasInterrupted() {
        guard isBusy, status == "Playing", !player.isRunning else { return }
        stop()
        problem = "The sound changed, such as a call or earbuds connecting. Tap Play to start again."
    }

    // Names

    func label(_ voice: Voice) -> String {
        guard blind, let index = order.firstIndex(of: voice) else { return voice.name }
        return "Voice " + String(UnicodeScalar(UInt8(65 + index)))
    }

    func sublabel(_ voice: Voice) -> String { blind ? "Hidden" : voice.engine.title }

    var text: String {
        let raw = passage.id == Passage.customID ? customText : passage.text
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Ratings. Blind ratings are kept apart from the ones made while seeing the names.

    private func ratingKey(_ voice: Voice) -> String { (blind ? "blind:" : "open:") + voice.id }

    func rating(_ voice: Voice) -> Rating { results.ratings[ratingKey(voice)] ?? Rating() }

    var currentRating: Rating {
        get { rating(voice) }
        set {
            var new = newValue
            let route = Player.route
            if !new.heardOn.contains(route) { new.heardOn.append(route) }
            results.ratings[ratingKey(voice)] = new
            Store.save(results)
        }
    }

    func setBlind(_ on: Bool) {
        stop()
        order = on ? Voice.all.shuffled() : Voice.all
        blind = on
        voice = order[0]
    }

    // Playing

    private var chosenRate: Double { min(max(speed * matchRate, 0.6), 1.5) }

    private func applyPace() { player.set(rate: chosenRate, volume: volume) }

    func play() {
        guard !text.isEmpty else {
            problem = "There's nothing to read yet. Type something in the box first."
            return
        }
        start { [weak self] in
            guard let self else { return }
            try await self.perform(self.voice, self.passage, self.text, useSaved: true)
        }
    }

    func stop() {
        job?.cancel()
        job = nil
        jobNumber += 1
        player.stop()
        if isLongTest { endLongTest("stopped by Kim") }
        Store.active = nil
        isBusy = false
        isLongTest = false
        status = "Stopped"
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func start(_ work: @escaping () async throws -> Void) {
        let previous = job
        stop()
        problem = nil
        isBusy = true
        UIApplication.shared.isIdleTimerDisabled = true
        let mine = jobNumber
        job = Task { [weak self] in
            // Let the last voice finish letting go before a new one starts.
            await previous?.value
            guard let self, mine == self.jobNumber else { return }
            do {
                try await work()
                guard mine == self.jobNumber else { return }
                self.finish("Done")
            } catch {
                guard mine == self.jobNumber else { return }
                if !(error is CancellationError) { self.problem = error.localizedDescription }
                if self.isLongTest {
                    self.endLongTest("stopped by a problem")
                    self.isLongTest = false
                }
                self.finish("Stopped")
            }
        }
    }

    private func finish(_ message: String) {
        player.stop()
        Store.active = nil
        isBusy = false
        status = message
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func clipKey(_ voice: Voice, _ pieces: [String]) -> String {
        // A plain running hash, because Swift's own changes every time the app opens.
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in pieces.joined(separator: "|").utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        return "\(voice.engine.rawValue)-\(voice.id)-\(hash)"
    }

    private func perform(_ voice: Voice, _ passage: Passage, _ text: String, useSaved: Bool) async throws {
        let pieces = TextSplitter.pieces(text, grouping: grouping)
        let words = TextSplitter.wordCount(text)
        let key = clipKey(voice, pieces)
        matchRate = 1

        if useSaved, let saved = Store.clip(key) {
            try await playWhole(saved, words: words)
            return
        }

        guard let engine = engines[voice.engine] else { return }
        if isLongTest {
            Store.active?.lastSeen = Date()
        } else {
            Store.active = ActiveSession(
                engine: voice.engine.title, voice: voice.id, test: "\(passage.title), \(sound.rawValue.lowercased())",
                plannedMinutes: nil, started: Date(), lastSeen: Date())
        }
        if loadSeconds[voice.engine] == nil {
            status = "Getting the voice ready. The first time can take several minutes, so keep the app open."
            let began = Date()
            try await engine.prepare()
            loadSeconds[voice.engine] = Date().timeIntervalSince(began)
            let folder = try ModelFiles.folder(voice.engine)
            let print = await Task.detached { ModelFiles.fingerprint(of: folder) }.value
            results.loaded[voice.engine.rawValue] = engine.detail + ". Model fingerprint \(print)"
            Store.save(results)
        }
        try Task.checkCancellation()

        let live = sound == .original
        var whole: [Float] = []
        var firstSound = 0.0
        var firstPieceReady = 0.0
        let began = Date()
        if live { try player.begin(rate: chosenRate, volume: volume, softStart: softStart) }

        for (index, piece) in pieces.enumerated() {
            status =
                live && index > 0
                ? "Playing" : "Making the voice, part \(index + 1) of \(pieces.count)"
            let made = try await engine.speak(piece, voice: voice.id)
            try Task.checkCancellation()
            if index == 0 {
                firstSound = made.firstSound
                firstPieceReady = Date().timeIntervalSince(began)
                player.forgetGap()
            }
            whole.append(contentsOf: made.samples)
            Store.active?.lastSeen = Date()
            if live {
                player.add(made.samples)
                status = "Playing"
            }
        }
        let makeSeconds = Date().timeIntervalSince(began)
        if useSaved { Store.saveClip(whole, key: key) }

        if live {
            status = "Playing"
            await player.waitUntilFinished()
            try Task.checkCancellation()
        }
        if useSaved {
            results.timings.append(
                Timing(
                    voice: voice.id, passage: passage.title, grouping: grouping.title,
                    loadSeconds: loadSeconds[voice.engine] ?? 0, firstSound: firstSound,
                    firstPieceReady: firstPieceReady, makeSeconds: makeSeconds,
                    audioSeconds: Double(whole.count) / SoundMath.sampleRate,
                    wordsPerMinute: SoundMath.wordsPerMinute(words: words, samples: whole.count),
                    longestGap: live ? player.longestGap : 0, route: Player.route))
            if results.timings.count > 60 { results.timings.removeFirst(results.timings.count - 60) }
            Store.save(results)
        }
        if !live { try await playWhole(whole, words: words) }
    }

    private func playWhole(_ samples: [Float], words: Int) async throws {
        var ready = samples
        if sound == .matched {
            ready = SoundMath.matched(samples)
            matchRate = SoundMath.matchRate(
                wordsPerMinute: SoundMath.wordsPerMinute(words: words, samples: samples.count))
        }
        status = "Playing"
        try player.begin(rate: chosenRate, volume: volume, softStart: softStart)
        player.add(ready)
        await player.waitUntilFinished()
        try Task.checkCancellation()
    }

    // Long-talk test: fresh speech over and over, to see whether a voice can last a workday.

    func startLongTest(minutes: Double) {
        let voice = self.voice
        start { [weak self] in
            guard let self else { return }
            let device = UIDevice.current
            self.results.longTests.append(
                LongTest(
                    voice: voice.id, started: Date(), minutes: 0, batteryStart: device.batteryLevel,
                    batteryNow: device.batteryLevel, hottest: ProcessInfo.processInfo.thermalState.rawValue,
                    ending: "running"))
            Store.save(self.results)
            Store.active = ActiveSession(
                engine: voice.engine.title, voice: voice.id, test: "Long-talk test", plannedMinutes: minutes,
                started: Date(), lastSeen: Date())
            self.isLongTest = true
            self.sound = .original
            let passages = Passage.all.filter { !$0.text.isEmpty }
            let began = Date()
            var turn = 0
            while Date().timeIntervalSince(began) < minutes * 60 {
                let passage = passages[turn % passages.count]
                try await self.perform(voice, passage, passage.text, useSaved: false)
                turn += 1
                self.updateLongTest(minutes: Date().timeIntervalSince(began) / 60)
            }
            self.endLongTest("finished")
            self.isLongTest = false
        }
    }

    private func updateLongTest(minutes: Double) {
        guard let last = results.longTests.indices.last else { return }
        results.longTests[last].minutes = minutes
        results.longTests[last].batteryNow = UIDevice.current.batteryLevel
        results.longTests[last].hottest = max(
            results.longTests[last].hottest, ProcessInfo.processInfo.thermalState.rawValue)
        Store.save(results)
    }

    private func endLongTest(_ ending: String) {
        guard let last = results.longTests.indices.last, results.longTests[last].ending == "running" else { return }
        updateLongTest(minutes: Date().timeIntervalSince(results.longTests[last].started) / 60)
        results.longTests[last].ending = ending
        Store.save(results)
    }

    // Report

    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMM d, h:mm a"
        return formatter.string(from: date)
    }

    private static func name(_ id: String) -> String {
        guard let voice = Voice.all.first(where: { $0.id == id }) else { return id }
        return "\(voice.name) (\(voice.engine.title))"
    }

    private static func info(_ key: String) -> String {
        Bundle.main.object(forInfoDictionaryKey: key) as? String ?? "unknown"
    }

    private static let heat = ["normal", "warm", "hot", "too hot"]

    func report() -> String {
        var lines = [
            "VOICE AUDITION REPORT, version 1",
            "Build \(Self.info("CFBundleVersion")), commit \(Self.info("BuildCommit")), \(Self.info("BuildTools"))",
            "\(Self.stamp(Date())), iOS \(UIDevice.current.systemVersion)",
            "Pocket TTS: \(results.loaded["pocket"] ?? "not loaded yet")",
            "Kokoro: \(results.loaded["kokoro"] ?? "not loaded yet")",
        ]
        for (prefix, title) in [("open:", "RATINGS, names showing"), ("blind:", "RATINGS, blind")] {
            let rated = Voice.all.compactMap { voice -> String? in
                guard let r = results.ratings[prefix + voice.id], !r.isEmpty else { return nil }
                func show(_ n: Int) -> String { n == 0 ? "-" : "\(n)" }
                return "\(Self.name(voice.id)): \(r.verdict?.rawValue ?? "no verdict")"
                    + " | confidence \(show(r.confidence)), tenderness \(show(r.tenderness))"
                    + ", natural \(show(r.naturalness)), rhythm \(show(r.rhythm)), comfort \(show(r.comfort))"
                    + " | clipped starts \(r.clippedStarts), glitches \(r.glitches)"
                    + " | rated on \(r.heardOn.joined(separator: ", "))"
            }
            if !rated.isEmpty { lines += ["", title] + rated }
        }
        if !results.timings.isEmpty {
            lines += ["", "TIMING"]
            for t in results.timings {
                lines.append(
                    String(
                        format:
                            "%@, %@, %@: first sound %.2fs, first part ready %.2fs, made %.1fs of speech in %.1fs, %.0f words a minute, longest gap %.2fs, load %.1fs, %@",
                        Self.name(t.voice), t.passage, t.grouping, t.firstSound, t.firstPieceReady,
                        t.audioSeconds, t.makeSeconds, t.wordsPerMinute, t.longestGap, t.loadSeconds, t.route))
            }
        }
        if !results.longTests.isEmpty {
            lines += ["", "LONG-TALK TESTS"]
            for t in results.longTests {
                lines.append(
                    String(
                        format: "%@: %.0f minutes, %@, battery %.0f%% to %.0f%%, hottest: %@",
                        Self.name(t.voice), t.minutes, t.ending, Double(t.batteryStart) * 100,
                        Double(t.batteryNow) * 100, Self.heat[min(max(t.hottest, 0), 3)]))
            }
        }
        if !results.interrupted.isEmpty {
            lines += [
                "", "SESSIONS THAT DIDN'T FINISH",
                "Cause unknown: could be a crash, iOS closing the app, or the app being swiped away.",
            ]
            for i in results.interrupted {
                let planned = i.plannedMinutes.map { String(format: " (planned %.0f minutes)", $0) } ?? ""
                let ran = String(format: "%.1f", i.lastSeen.timeIntervalSince(i.started) / 60)
                lines.append(
                    "\(Self.name(i.voice)), \(i.test)\(planned), started \(Self.stamp(i.started)), last seen working \(ran) minutes in")
            }
        }
        if let problem { lines += ["", "LAST PROBLEM", problem] }
        return lines.joined(separator: "\n")
    }

    func eraseResults() {
        stop()
        results = Results()
        problem = nil
        Store.save(results)
        Store.clearClips()
        status = "Ready"
    }
}

// MARK: - 7. The screen

@main
struct VoiceAuditionApp: App {
    var body: some Scene {
        WindowGroup { AuditionScreen() }
    }
}

struct AuditionScreen: View {
    @StateObject private var audition = Audition()
    @State private var copied = false
    @State private var askErase = false
    @State private var confirmReveal = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            Form {
                voiceSection
                passageSection
                soundSection
                ratingSection
                moreSection
            }
            .navigationTitle("Voice Audition")
            .confirmationDialog("Show the names?", isPresented: $confirmReveal, titleVisibility: .visible) {
                Button("Show the names") { audition.setBlind(false) }
                Button("Keep them hidden", role: .cancel) {}
            } message: {
                Text("Your blind ratings stay saved.")
            }
            .confirmationDialog("Erase everything?", isPresented: $askErase, titleVisibility: .visible) {
                Button("Erase", role: .destructive) { audition.eraseResults() }
            } message: {
                Text("This removes your ratings, timings and saved recordings. It can't be undone.")
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { playBar }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { typing = false }
                }
            }
        }
    }

    private var voiceSection: some View {
        Section {
            ForEach(audition.order) { voice in
                Button {
                    if voice != audition.voice {
                        audition.stop()
                        audition.voice = voice
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(audition.label(voice)).font(.headline)
                            Text(audition.sublabel(voice)).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let verdict = audition.rating(voice).verdict {
                            Text(verdict.rawValue).font(.subheadline).foregroundStyle(.secondary)
                        }
                        if voice == audition.voice {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(voice == audition.voice ? .isSelected : [])
            }
            Toggle(
                "Hide the names",
                isOn: Binding(
                    get: { audition.blind },
                    set: { on in
                        if on { audition.setBlind(true) } else { confirmReveal = true }
                    }))
        } header: {
            Text("Voice")
        }

    }

    private var passageSection: some View {
        Section {
            Picker("Read", selection: $audition.passage) {
                ForEach(Passage.all) { Text($0.title).tag($0) }
            }
            if audition.passage.id == Passage.customID {
                TextField("Type or paste here", text: $audition.customText, axis: .vertical)
                    .lineLimit(3...10)
                    .focused($typing)
            } else {
                DisclosureGroup("See the words") {
                    Text(audition.passage.text).font(.body)
                }
            }
        } header: {
            Text("Passage")
        } footer: {
            Text("Listen for: \(audition.passage.listenFor)")
        }
    }

    private var soundSection: some View {
        Section {
            Picker("Sound", selection: $audition.sound) {
                ForEach(Audition.Sound.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            slider("Speed", value: $audition.speed, range: 0.8...1.2)
            slider("Volume", value: $audition.volume, range: 0.2...1.0)
        } header: {
            Text("Sound")
        } footer: {
            Text("Original is the voice as it comes. Matched gives every voice the same loudness and about the same pace.")
        }
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%").foregroundStyle(.secondary).monospacedDigit()
            }
            Slider(value: value, in: range, step: 0.05).accessibilityLabel(title)
        }
    }

    private var ratingSection: some View {
        Section {
            stars("Confidence", \.confidence)
            stars("Tenderness", \.tenderness)
            stars("Naturalness", \.naturalness)
            stars("Conversational rhythm", \.rhythm)
            stars("Comfortable to listen to", \.comfort)
            HStack(spacing: 8) {
                ForEach(Verdict.allCases, id: \.self) { verdict in
                    let chosen = audition.currentRating.verdict == verdict
                    Button {
                        audition.currentRating.verdict = chosen ? nil : verdict
                    } label: {
                        Text(verdict.rawValue)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(
                                chosen ? Color.accentColor : Color(.tertiarySystemFill),
                                in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(chosen ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            Stepper(
                "Clipped first word: \(audition.currentRating.clippedStarts)",
                value: $audition.currentRating.clippedStarts, in: 0...99)
            Stepper(
                "Gap or glitch: \(audition.currentRating.glitches)",
                value: $audition.currentRating.glitches, in: 0...99)
        } header: {
            Text("What you think of \(audition.label(audition.voice))")
        } footer: {
            Text("Saved as you tap. Keep only the voice you'd want to keep listening to.")
        }
    }

    private func stars(_ title: String, _ field: WritableKeyPath<Rating, Int>) -> some View {
        let value = audition.currentRating[keyPath: field]
        return VStack(alignment: .leading, spacing: 4) {
            Text(title)
            HStack(spacing: 4) {
                ForEach(1...5, id: \.self) { n in
                    Button {
                        audition.currentRating[keyPath: field] = value == n ? 0 : n
                    } label: {
                        Image(systemName: n <= value ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(n <= value ? Color.accentColor : Color.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(title), \(n) of 5")
                }
            }
        }
    }

    private var moreSection: some View {
        Section {
            Button(copied ? "Copied" : "Copy report") {
                UIPasteboard.general.string = audition.report()
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            }
            DisclosureGroup("More tests") {
                Picker("How he reads", selection: $audition.grouping) {
                    ForEach(Grouping.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Soft start for earbuds", isOn: $audition.softStart)
                Button("Long-talk test, 30 minutes") { audition.startLongTest(minutes: 30) }
                    .disabled(audition.isBusy)
                Button("Long-talk test, 90 minutes") { audition.startLongTest(minutes: 90) }
                    .disabled(audition.isBusy)
                Button("Erase all ratings and recordings", role: .destructive) { askErase = true }
            }
        } header: {
            Text("Results")
        }

    }

    private var playBar: some View {
        VStack(spacing: 8) {
            if let problem = audition.problem {
                Text(problem).font(.subheadline).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            HStack(spacing: 8) {
                if audition.isBusy && audition.status != "Playing" { ProgressView() }
                Text("\(audition.label(audition.voice)): \(audition.status)")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            Button {
                typing = false
                if audition.isBusy { audition.stop() } else { audition.play() }
            } label: {
                Label(audition.isBusy ? "Stop" : "Play", systemImage: audition.isBusy ? "stop.fill" : "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
        .background(.bar)
    }
}
