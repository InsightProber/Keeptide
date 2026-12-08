import Foundation
import IOKit.ps
import Observation

/// How reading one existing image for Recognize Existing Images… ended.
enum ExistingImageReading: Equatable, Sendable {
    /// Its text, or that it has none, is kept; or something else had made or kept it, or is making it.
    case done
    /// It gave way to work that goes ahead of it, and is to be read again.
    case gaveWay
    /// It was stopped before it was done, and is to be read again.
    case stopped
    /// It couldn't be read, or what it made couldn't be kept; nothing is kept of it.
    case failed
    /// The library closed, or this Mac can't read images: nothing more can be read.
    case unavailable
}

/// Recognize Existing Images…: reads the text in the library's images that were never read, one at a time on this Mac
/// in the background, as Extract text automatically reads new ones. It counts the images left to read; a run can be
/// paused, resumed and stopped, and it waits by itself while the Mac runs on a low battery or in Low Power Mode. A run
/// that ends early, as when Keeptide quits, loses nothing: what was read is kept, and the count says what is left. A
/// run holds the model while it reads, so its owner closes it before letting it go, as when the library closes or
/// another one opens.
@MainActor @Observable
final class ExistingImageRecognition {
    enum Phase: Equatable, Sendable {
        /// Nothing is being read.
        case idle
        case running
        /// Reading waits until the person resumes it, or this Mac's power allows it.
        case paused(PauseReason)
    }

    enum PauseReason: Equatable, Sendable {
        case person
        /// The Mac runs on its battery, which is low.
        case lowBattery
        /// Low Power Mode is on while the Mac runs on its battery, or where its power source can't be read.
        case lowPowerMode
    }

    /// How many images have no text extracted, as last counted.
    enum Count: Equatable, Sendable {
        /// Not counted yet: it is being counted.
        case counting
        case counted(Int)
        /// The library couldn't say.
        case unavailable
    }

    /// What reading the library's images takes, from the library open now.
    struct Services {
        /// The images whose text was never read, newest first.
        var images: @MainActor () async throws -> [ContentRef]
        /// Reads one image, keeping its line breaks or not, and says how that ended.
        var read: @MainActor (ContentRef, Bool) async -> ExistingImageReading
        /// Stops what is being read.
        var stopReading: @MainActor () -> Void
        /// Whether recognized text keeps the image's line breaks, as Settings has it now.
        var keepsLineBreaks: @MainActor () -> Bool
        /// What holds work in the background back now, as this Mac's power has it; nil while nothing does.
        var powerHold: @MainActor () -> PauseReason?
        /// Keeps this Mac from napping Keeptide while the run reads, as it would once no window of Keeptide shows;
        /// what it returns lets it nap again.
        var avoidAppNap: @MainActor () -> @MainActor () -> Void = ExistingImageRecognition.appNapActivity
    }

    private(set) var count = Count.counting
    private(set) var phase: Phase = .idle {
        didSet { holdOffAppNap(phase == .running) }
    }
    /// How many images this run has read, and how many there were to read as it started.
    private(set) var done = 0
    private(set) var total = 0
    /// Whether the last run ended before it was done, as the library couldn't be read or this Mac can't read images.
    private(set) var stoppedEarly = false

    @ObservationIgnored private let services: Services
    /// How often this Mac's power is looked at again while it keeps a run waiting.
    @ObservationIgnored private let powerCheckInterval: Duration
    @ObservationIgnored private var run: Task<Void, Never>?
    /// Whether the person paused the run under way, and what resumes it.
    @ObservationIgnored private var isHeld = false
    @ObservationIgnored private var release: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var counts = 0
    /// The count under way, which another asked for meanwhile waits for, and which of the counts it is.
    @ObservationIgnored private var counting: (id: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var isClosed = false
    @ObservationIgnored private var letsAppNap: (@MainActor () -> Void)?

    init(services: Services, powerCheckInterval: Duration = .seconds(15)) {
        self.services = services
        self.powerCheckInterval = powerCheckInterval
    }

    /// How many images have no text extracted: nil until counted, and while the library can't say. A run counts them
    /// as it lists them, and one fewer for each it reads.
    var remaining: Int? {
        guard case .counted(let found) = count else { return nil }
        return found
    }

    /// Counts the images with no text extracted again. Asked while a count is under way, it waits for that one, which
    /// goes on however long whoever asked first waits. A count that a run overtakes changes nothing, and nor does one
    /// the library closing cuts short.
    func refreshCount() async {
        guard !isClosed else { return }
        if let counting { return await counting.task.value }
        counts += 1
        let round = counts
        let id = UUID()
        let images = services.images
        let task = Task { [weak self] in
            let found: Count?
            do { found = .counted(try await images().count) } catch is CancellationError { found = nil } catch {
                found = .unavailable
            }
            guard let self else { return }
            // A count that `recount()` set aside leaves the one it started to be waited for.
            if counting?.id == id { counting = nil }
            if let found, round == counts { count = found }
        }
        counting = (id, task)
        await task.value
    }

    /// Counts again from the store as it is now, as after every saved result was cleared: a count under way, which may
    /// have read before, says nothing.
    func recount() async {
        counting?.task.cancel()
        counting = nil
        await refreshCount()
    }

    /// The count as a run knows it, which a count under way doesn't overwrite.
    private func runCounted(_ found: Int) {
        counts += 1
        count = .counted(found)
    }

    /// Starts reading the images with no text extracted, newest first, as the library lists them now. Nothing happens
    /// while a run is under way, or once the library has closed.
    func start() {
        guard run == nil, !isClosed else { return }
        isHeld = false
        stoppedEarly = false
        done = 0
        total = 0
        phase = .running
        run = Task { [weak self] in await self?.readAll() }
    }

    /// Pauses the run under way: what is being read stops, and is read first once the run resumes.
    func pause() {
        guard run != nil, !isHeld else { return }
        isHeld = true
        phase = .paused(.person)
        services.stopReading()
    }

    /// Resumes a run the person paused; it still waits while this Mac's power holds it back.
    func resume() {
        guard run != nil, isHeld else { return }
        isHeld = false
        phase = services.powerHold().map(Phase.paused) ?? .running
        letGo()
    }

    /// Ends the run under way: what is being read stops, and the images left are counted again.
    func stop() {
        guard let run else { return }
        run.cancel()
        letGo()
        services.stopReading()
    }

    /// Ends the run under way for good, as the library closes: what is being read stops, and nothing more is read or
    /// counted.
    func close() {
        isClosed = true
        counting?.task.cancel()
        stop()
    }

    private func readAll() async {
        defer { finish() }
        var queue: [ContentRef]
        do {
            queue = try await services.images()
        } catch {
            // Stopped as it lists them, it didn't stop early.
            if !(error is CancellationError), !Task.isCancelled { endEarly() }
            return
        }
        total = queue.count
        runCounted(queue.count)
        while let next = queue.first, !Task.isCancelled {
            if isHeld {
                await withCheckedContinuation { release = $0 }
                continue
            }
            if let hold = services.powerHold() {
                phase = .paused(hold)
                try? await Task.sleep(for: powerCheckInterval)
                continue
            }
            if phase != .running { phase = .running }
            switch await services.read(next, services.keepsLineBreaks()) {
            case .done:
                queue.removeFirst()
                done += 1
                if let remaining { runCounted(max(remaining - 1, 0)) }
            case .failed:
                queue.removeFirst()
                done += 1
            case .gaveWay, .stopped:
                // Read again first, once nothing holds the run.
                continue
            case .unavailable:
                endEarly()
                return
            }
        }
    }

    /// The run can't go on: Settings says so, unless the library is closing.
    private func endEarly() {
        if !isClosed { stoppedEarly = true }
    }

    private func letGo() {
        release?.resume()
        release = nil
    }

    private func finish() {
        run = nil
        isHeld = false
        letGo()
        phase = .idle
        // Counted again, unless the library closed, which counts nothing more.
        Task { await refreshCount() }
    }

    /// While the run reads, and only then, App Nap is held off.
    private func holdOffAppNap(_ isReading: Bool) {
        if isReading {
            if letsAppNap == nil { letsAppNap = services.avoidAppNap() }
        } else {
            letsAppNap?()
            letsAppNap = nil
        }
    }

    /// Holds off App Nap for reading the library's images, as the person asked for it, without keeping the Mac awake.
    static func appNapActivity() -> @MainActor () -> Void {
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Recognizing the text in existing images")
        return { ProcessInfo.processInfo.endActivity(activity) }
    }
}

/// What holds work in the background back, as this Mac's power has it: its battery, while the Mac runs on it and it is
/// low, below `lowCharge` percent, or Low Power Mode then. Plugged in, a UPS included, as macOS counts it, nothing
/// does; where the power source can't be read, Low Power Mode decides.
enum BackgroundPower {
    /// The charge, in percent, below which a battery is low.
    static let lowCharge = 20

    /// What this Mac's power holds work in the background back for now, from one look at its power sources; nil while
    /// nothing does.
    static func current() -> ExistingImageRecognition.PauseReason? {
        let power = readPower()
        return hold(onBattery: power.onBattery, lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    charge: power.charge)
    }

    static func hold(onBattery: Bool?, lowPowerMode: Bool, charge: Int?) -> ExistingImageRecognition.PauseReason? {
        switch onBattery {
        case false?: nil
        case nil: lowPowerMode ? .lowPowerMode : nil
        // A low battery is said first: plugging in ends both.
        case true?: (charge ?? lowCharge) < lowCharge ? .lowBattery : lowPowerMode ? .lowPowerMode : nil
        }
    }

    /// Whether this Mac runs on its battery now, and the battery's charge in percent, from one look at its power
    /// sources; nil where either can't be read.
    private static func readPower() -> (onBattery: Bool?, charge: Int?) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return (nil, nil) }
        guard (providing as String) == kIOPSBatteryPowerValue else { return (false, nil) }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue()
                    as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return (true, current * 100 / maximum)
        }
        return (true, nil)
    }
}

/// What Settings › AI says of the library's images without text, and of a run reading them.
enum ExistingImagesWords {
    static let recognize = "Recognize Existing Images…"
    static let confirmMessage = "Keeptide reads them on this Mac, one at a time, giving way to anything you ask for. "
        + "You can pause or stop it here."
    static let stoppedEarly = "Recognition stopped early because the images couldn't be read."
    /// What VoiceOver calls the bar of a run under way, whose value says how far it has got.
    static let progressLabel = "Recognize Existing Images"
    static let pauseHelp = "Pauses recognizing the text in existing images."
    static let resumeHelp = "Resumes recognizing the text in existing images."
    static let stopHelp = "Stops recognizing the text in existing images. What was read is kept."

    /// How many images have no text extracted, or that they are being counted, or couldn't be.
    static func count(_ count: ExistingImageRecognition.Count) -> String {
        switch count {
        case .counting: "Counting images without text…"
        case .counted(0): "Every image has its text extracted."
        case .counted(1): "1 image has no extracted text."
        case .counted(let found): "\(found.formatted()) images have no extracted text."
        case .unavailable: "The images without text couldn't be counted."
        }
    }

    static func confirmTitle(_ count: Int) -> String {
        "Recognize the text in \(images(count))?"
    }

    /// How far a run has got: the image being read, of those it had to read, or where it waits. Before the run has
    /// listed them, there is nothing to count by: it looks for them.
    static func progress(_ phase: ExistingImageRecognition.Phase, done: Int, total: Int) -> String {
        let after = total == 0 ? "" : ", after \(done.formatted()) of \(images(total))"
        return switch phase {
        case .idle, .running:
            total == 0 ? "Looking for images without text…"
                : "Recognizing \(min(done + 1, total).formatted()) of \(images(total))…"
        case .paused(.person):
            total == 0 ? "Paused before the first image." : "Paused after \(done.formatted()) of \(images(total))."
        case .paused(.lowBattery): "Waiting while the battery is low\(after)."
        case .paused(.lowPowerMode): "Waiting while Low Power Mode is on\(after)."
        }
    }

    private static func images(_ count: Int) -> String {
        count == 1 ? "1 image" : "\(count.formatted()) images"
    }
}
