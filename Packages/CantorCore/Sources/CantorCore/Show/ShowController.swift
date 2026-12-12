import Foundation
import Observation

/// A cue as the show sees it: everything needed to play with no disk or network.
public struct ShowCue: Identifiable, Sendable {
    public var id: CueID
    public var title: String
    public var notes: String
    public var track: Track?
    public var buffer: PCMBuffer?
    public var gainDb: Double

    public init(id: CueID, title: String, notes: String = "", track: Track?, buffer: PCMBuffer?, gainDb: Double = 0) {
        self.id = id
        self.title = title
        self.notes = notes
        self.track = track
        self.buffer = buffer
        self.gainDb = gainDb
    }

    public var isPlayable: Bool { track != nil && buffer != nil }
}

public enum ArmRefusal: Equatable, Sendable {
    case noCue, noHouseOutput, sameOutput, notLoaded(String), notIdle, deviceFailed(String), emptyRange(String)
    case showChanged(String)

    public var message: String {
        switch self {
        case .noCue: "No cue selected."
        case .noHouseOutput: "House output is not available."
        case .sameOutput: "House and cue must use different outputs."
        case .notLoaded(let title): "\(title) is not loaded."
        case .notIdle: "Finish the current cue first."
        case .deviceFailed(let reason): reason
        case .emptyRange(let title): "\(title) has no audio between its start and end points."
        case .showChanged(let title): "Play Now for \(title) was cancelled: the show changed while it loaded."
        }
    }
}

/// The only owner of the house output. Every path to sound runs through `go`.
@MainActor
@Observable
public final class ShowController {
    public private(set) var state: ShowState = .idle
    public private(set) var showMode = false
    public private(set) var cues: [ShowCue] = []
    public var nextIndex = 0
    public private(set) var positionSec = 0.0
    public private(set) var endSec = 0.0
    public private(set) var peakLeft: Float = 0
    public private(set) var peakRight: Float = 0
    public private(set) var armedSince: Date?
    public private(set) var notice: String?
    /// Practice: a click on the waveform moves the engaged cue there, even while it sounds. Off
    /// for a service, where a stray click must never move the song. Loading a service turns it off.
    public var practiceMode = false

    public var routing = OutputRouting()
    public var panicFadeSec = 1.5
    public var onPlayed: ((Track) -> Void)?
    /// `[` or `]` moved a track's end. The owner saves it with the track.
    public var onEndMoved: ((UUID, Double) -> Void)?

    @ObservationIgnored private var machine = ShowStateMachine()
    @ObservationIgnored private var goGuard = GoGuard()
    @ObservationIgnored private var panicGate = PanicGate()
    @ObservationIgnored private var kernel: PlaybackKernel?
    @ObservationIgnored private var retained: [CueID: Int] = [:]
    /// A track played with Play Now. It is not in the cue list, so the list and its pointer are untouched.
    private var playNowCue: ShowCue?
    /// The end this run is heading for, kept here so two nudges inside one render buffer both count.
    @ObservationIgnored private var runEndFrame = 0
    /// F or panic was sent. The operator is ending the cue, so no nudge or resume may bring it back.
    @ObservationIgnored private var stopping = false
    /// How many cues have finished (played out, faded or panic-faded), not counting a disarm or
    /// hard stop, so the Simple queue moves on exactly when the Advanced pointer would.
    @ObservationIgnored public private(set) var finishedCount = 0
    /// Where a practice click sent the cue, until the render thread reports it there. The kernel's
    /// own position is a buffer behind, and never catches up if the device has stopped.
    @ObservationIgnored private var seekingTo: Int?
    /// When the last cue finished. A `[` or `]` meant for a cue that has just ended must not land on
    /// the next one, which the pointer has moved to.
    @ObservationIgnored private var releasedAt: TimeInterval?
    @ObservationIgnored private let house: HouseOutput
    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private let log: RunLog?
    @ObservationIgnored private let deviceAvailable: (String) -> Bool

    public init(
        house: HouseOutput, log: RunLog? = nil, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        deviceAvailable: @escaping (String) -> Bool = { AudioDevices.isAlive(uid: $0) }
    ) {
        self.house = house
        self.log = log
        self.clock = clock
        self.deviceAvailable = deviceAvailable
    }

    public var activeCue: ShowCue? {
        state.cueID.flatMap { id in playNowCue?.id == id ? playNowCue : cues.first { $0.id == id } }
    }
    public var pointedCue: ShowCue? { cues.indices.contains(nextIndex) ? cues[nextIndex] : nil }
    public var upcomingCue: ShowCue? {
        guard let id = state.cueID, let index = cues.firstIndex(where: { $0.id == id }) else { return pointedCue }
        return cues.indices.contains(index + 1) ? cues[index + 1] : nil
    }
    public var remainingSec: Double { max(endSec - positionSec, 0) }
    public var isFading: Bool { if case .fading = state { true } else { false } }

    // MARK: Setup

    /// Replaces the cue list with a newly loaded service. Returns false, changing nothing, while a
    /// cue is engaged (a Play Now started during the load), so the caller can try again once idle.
    @discardableResult
    public func load(cues: [ShowCue]) -> Bool {
        guard !state.holdsHouseEngine else { return false }
        self.cues = cues
        nextIndex = 0
        retained = [:]
        practiceMode = false
        return true
    }

    /// Applies edits to the same service, keeping the pointer. Returns false while a cue is engaged.
    /// `renamed` maps old cue ids to the ids the same items have now (Planning Center re-added a
    /// song), so the pointer and a kept position follow the song. When the pointed cue is gone, the
    /// pointer goes to the next cue that is still there, never to whatever moved into its place.
    @discardableResult
    public func refresh(cues: [ShowCue], renamed: [CueID: CueID] = [:]) -> Bool {
        guard !state.holdsHouseEngine else { return false }
        let follow = { (id: CueID) in renamed[id] ?? id }
        let oldCues = self.cues.map { cue in
            var cue = cue
            cue.id = follow(cue.id)
            return cue
        }
        let pointed = pointedCue.map { follow($0.id) }
        retained = Dictionary(retained.map { (follow($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        // A kept position only means something in the audio it was taken from.
        for cue in cues where retained[cue.id] != nil {
            if let old = oldCues.first(where: { $0.id == cue.id }), Self.sameAudio(old, cue) { continue }
            retained[cue.id] = nil
        }
        retained = retained.filter { id, _ in cues.contains { $0.id == id } }
        let after = oldCues.indices.contains(nextIndex) ? oldCues[(nextIndex + 1)...].map(\.id) : []
        self.cues = cues
        nextIndex = cues.firstIndex { $0.id == pointed }
            ?? after.lazy.compactMap { id in cues.firstIndex { $0.id == id } }.first
            ?? min(nextIndex, max(cues.count - 1, 0))
        return true
    }

    private static func sameAudio(_ a: ShowCue, _ b: ShowCue) -> Bool {
        a.track?.id == b.track?.id && a.track?.contentID == b.track?.contentID
            && a.track?.files.map(\.path) == b.track?.files.map(\.path)
            && a.buffer?.frames == b.buffer?.frames && a.buffer?.sampleRate == b.buffer?.sampleRate
    }

    /// Where the pointed cue will start if it is not at its start point.
    public var resumeSec: Double? {
        guard let cue = activeCue ?? pointedCue, let frame = retained[cue.id], let rate = cue.buffer?.sampleRate else { return nil }
        return Double(frame) / rate
    }

    @discardableResult
    public func setShowMode(_ enabled: Bool) -> Bool {
        if !enabled, state.holdsHouseEngine {
            notice = "Stop the cue before leaving Show Mode."
            return false
        }
        showMode = enabled
        // Show Mode is for the service, where a stray click must never move the song. Practice
        // can be turned back on in Show Mode, but only on purpose.
        if enabled { practiceMode = false }
        notice = nil
        return true
    }

    public func movePointer(by delta: Int) {
        guard !state.isAudible, case .idle = state, !cues.isEmpty else { return }
        nextIndex = min(max(nextIndex + delta, 0), cues.count - 1)
        notice = nil
    }

    /// Points at a cue clicked in the list, so the choir can sing in another order than the plan.
    /// Like the arrow keys, only while nothing is engaged, and it never plays.
    public func point(at index: Int) {
        guard case .idle = state, cues.indices.contains(index) else { return }
        nextIndex = index
        notice = nil
    }

    // MARK: Transport

    /// A while a cue is armed or playing changes nothing and says nothing, so pressing it again
    /// to be sure never puts a warning in front of the operator.
    @discardableResult
    public func arm() -> ArmRefusal? {
        guard !state.holdsHouseEngine else { return .notIdle }
        let refusal = attemptArm()
        notice = refusal?.message
        return refusal
    }

    private func attemptArm() -> ArmRefusal? {
        guard case .idle = state else { return .notIdle }
        guard let cue = pointedCue else { return .noCue }
        return start(cue)
    }

    /// What the show looked like when Play Now was pressed.
    public struct Moment: Equatable, Sendable {
        public var state: ShowState
        public var showMode: Bool
    }

    public var moment: Moment { Moment(state: state, showMode: showMode) }

    /// Emergency: arms a track from outside the cue list and plays it at once, skipping the arm-to-GO
    /// delay. Anything armed is disarmed first. It never cuts off a cue that is sounding.
    ///
    /// `pressedAt` is the show as it was when the operator asked. A track can take seconds to load,
    /// and if the operator armed a cue, entered Show Mode or a fault came in meanwhile, the request
    /// is out of date: playing it would replace what they chose since, so it is cancelled.
    @discardableResult
    public func playNow(_ cue: ShowCue, pressedAt: Moment? = nil) -> ArmRefusal? {
        engage(cue, pressedAt: pressedAt, andGo: true)
    }

    /// The Simple view's Arm: arms a library track from outside the cue list and leaves it armed, so
    /// GO keeps its dwell and its own button. Like Play Now it replaces anything armed, never
    /// anything sounding, and is dropped when the show changed while the track loaded.
    @discardableResult
    public func armStandalone(_ cue: ShowCue, pressedAt: Moment? = nil) -> ArmRefusal? {
        engage(cue, pressedAt: pressedAt, andGo: false)
    }

    private func engage(_ cue: ShowCue, pressedAt: Moment?, andGo: Bool) -> ArmRefusal? {
        if let pressedAt, pressedAt != moment {
            notice = ArmRefusal.showChanged(cue.title).message
            return .showChanged(cue.title)
        }
        switch state {
        case .idle: break
        case .armed: apply(.disarm)
        case .faulted: apply(.acknowledgeFault)
        default:
            notice = ArmRefusal.notIdle.message
            return .notIdle
        }
        playNowCue = cue
        if let refusal = start(cue) {
            playNowCue = nil
            notice = refusal.message
            return refusal
        }
        if andGo {
            apply(.go)
            log?.record("play-now", cue: cue.title)
            if let track = cue.track { onPlayed?(track) }
        }
        notice = nil
        return nil
    }

    /// Opens the house output on a cue and leaves it armed.
    private func start(_ cue: ShowCue) -> ArmRefusal? {
        guard let track = cue.track, let buffer = cue.buffer else { return .notLoaded(cue.title) }
        guard !routing.sharesOutputs else { return .sameOutput }
        guard let uid = routing.houseDeviceUID, deviceAvailable(uid) else { return .noHouseOutput }

        var parameters = PlaybackParameters(track: track, sampleRate: buffer.sampleRate, frames: buffer.frames, gainDb: cue.gainDb)
        let runStart = parameters.startFrame
        if let frame = retained[cue.id] {
            // A kept position inside the end fade or past the end leaves nothing worth hearing,
            // so the cue starts from the top instead of becoming impossible to arm.
            if frame < parameters.endFrame - PlaybackKernel.fadeLeadFrames(parameters, sampleRate: buffer.sampleRate) {
                parameters.startFrame = max(frame, 0)
            } else {
                retained[cue.id] = nil
            }
        }
        guard parameters.startFrame < parameters.endFrame else { return .emptyRange(cue.title) }
        let kernel = PlaybackKernel(buffer: buffer, parameters: parameters, runStartFrame: runStart)
        do {
            try house.start(kernel: kernel, deviceUID: uid, firstChannel: routing.houseFirstChannel)
        } catch {
            return .deviceFailed(error.localizedDescription)
        }
        self.kernel = kernel
        runEndFrame = kernel.currentEndFrame
        stopping = false
        apply(.arm(cue.id))
        goGuard.noteArmed(at: clock())
        armedSince = Date()
        refreshTelemetry()
        log?.record("arm", cue: cue.title)
        return nil
    }

    /// An EQ edit heard right away on the armed or playing cue when it is that track. The cue list
    /// itself catches up once nothing is engaged, so the next arm plays the edit too.
    public func setLiveEQ(_ eq: TrackEQ?, trackID: UUID) {
        guard state.holdsHouseEngine, activeCue?.track?.id == trackID, let kernel else { return }
        kernel.setEQ(EQCoefficients(eq, sampleRate: kernel.buffer.sampleRate))
        log?.record("eq", cue: activeCue?.title ?? "")
    }

    /// Also forgets a kept position, so disarm then arm starts the cue from the top. With nothing
    /// armed, it clears the mid-track start shown on the cue.
    public func disarm() {
        switch state {
        case .armed, .idle, .faulted:
            if let id = (activeCue ?? pointedCue)?.id { retained[id] = nil }
        default:
            break
        }
        apply(.disarm)
    }

    /// `isRepeat` comes from the key event. A held key must never start a track.
    public func go(isRepeat: Bool = false) {
        guard goGuard.allowsGo(at: clock(), isRepeat: isRepeat) else { return }
        let isNewStart: Bool
        switch state {
        case .armed: isNewStart = true
        case .held: isNewStart = false
        default: return
        }
        apply(.go)
        if let cue = activeCue {
            log?.record("go", cue: cue.title)
            if isNewStart, retained[cue.id] == nil, let track = cue.track { onPlayed?(track) }
            retained[cue.id] = nil
        }
    }

    public func hold() {
        guard kernel?.phase != .fading else { return }
        apply(.hold)
        goGuard.noteArmed(at: clock())
    }

    public func fadeOut() {
        if case .fading = state, !stopping {
            // F during the automatic end fade: the operator is ending it now, and `]` must not undo that.
            startFade()
            return
        }
        apply(.fade)
    }

    /// Works in every mode and view. A second press within a second stops hard.
    public func panicPressed() {
        guard state.holdsHouseEngine else { return }
        switch panicGate.press(at: clock()) {
        case .fade: apply(.panic)
        case .hardStop: apply(.hardStop)
        }
    }

    public func jumpMarker(forward: Bool) {
        switch state {
        case .armed, .held: break
        default: return
        }
        guard let track = activeCue?.track, let kernel else { return }
        let rate = kernel.buffer.sampleRate
        let stops = ([track.startSec] + track.markers.map(\.seconds)).sorted().map { Int($0 * rate) }
        let here = currentFrame(kernel)
        let target = forward ? stops.first { $0 > here + 1 } : stops.last { $0 < here - Int(rate / 2) }
        guard let target else { return }
        kernel.seek(toFrame: target)
        seekingTo = nil
        positionSec = Double(target) / rate
        log?.record("marker", cue: track.title)
    }

    /// Practice only: moves the engaged cue to `seconds`, anywhere before its end, also ahead of its saved start. While it
    /// sounds it carries on from there; armed or held, GO plays from there. Never after F or panic.
    public func seek(toSec seconds: Double) {
        guard practiceMode, !stopping else { return }
        switch state {
        case .armed, .held, .live, .fading: break
        default: return
        }
        guard let track = activeCue?.track, let kernel else { return }
        let rate = kernel.buffer.sampleRate
        let declick = PlaybackKernel.declickFrames(sampleRate: rate)
        // Anywhere in the recording, also before the saved start: practice may need the bars
        // ahead of it. Arm and GO still begin at the saved start.
        let target = max(Int(seconds * rate), 0)
        // A click at or past the end would only end the cue.
        guard target < runEndFrame - 2 * declick else { return }
        kernel.jump(toFrame: target)
        seekingTo = target
        positionSec = Double(target) / rate
        log?.record("seek", cue: track.title)
    }

    /// Moves the end and saves it with the track, so the next time the track plays it ends there
    /// too. From arm to the end the run hears it at once, including through the automatic end fade,
    /// where `]` brings the cue back up, but never after F or panic. With nothing armed it moves the
    /// pointed cue's end.
    public func nudgeEnd(seconds: Double) {
        switch state {
        case .armed, .live, .held: break
        case .fading where !stopping: break
        case .idle:
            if let releasedAt, clock() - releasedAt < Self.nudgeSettleSec { return }
            nudgePointedEnd(seconds: seconds)
            return
        default: return
        }
        guard let kernel, let track = activeCue?.track else { return }
        let rate = kernel.buffer.sampleRate
        // The kernel keeps at least a declick of fade; this keeps the next nudge counting from there.
        // After a practice click the kernel lands first and keeps room for its rise too.
        let room = PlaybackKernel.declickFrames(sampleRate: rate) * (seekingTo == nil ? 1 : 2)
        let nearest = currentFrame(kernel) + room
        runEndFrame = min(max(runEndFrame + Int(seconds * rate), nearest), kernel.buffer.frames)
        kernel.setEnd(toFrame: runEndFrame)
        saveEnd(Double(runEndFrame) / rate, of: track, length: Double(kernel.buffer.frames) / rate)
    }

    /// How long after a cue ends `[` and `]` stay off, so presses meant for its fade don't move the next song.
    static let nudgeSettleSec = 2.0

    private func nudgePointedEnd(seconds: Double) {
        guard let cue = pointedCue, let track = cue.track else { return }
        let length = cue.buffer.map { Double($0.frames) / $0.sampleRate } ?? track.durationSec
        guard length > 0 else { return }
        let end = min(max((track.endSec ?? length) + seconds, track.startSec + 0.1), length)
        saveEnd(end, of: track, length: length)
    }

    /// Updates every copy of the track here at once, so the readout and the next arm use the new end
    /// before the owner's save reaches the cue list.
    private func saveEnd(_ end: Double, of track: Track, length: Double) {
        guard abs(end - (track.endSec ?? length)) > 0.001 else { return }
        for index in cues.indices where cues[index].track?.id == track.id {
            cues[index].track?.endSec = end
        }
        if playNowCue?.track?.id == track.id { playNowCue?.track?.endSec = end }
        log?.record("end", cue: track.title)
        onEndMoved?(track.id, end)
    }

    public func acknowledgeFault() {
        apply(.acknowledgeFault)
        notice = nil
    }

    /// A late notification from an engine that has already stopped must not fault an idle show.
    public func deviceLost() {
        guard state.holdsHouseEngine else { return }
        if let id = state.cueID, let kernel {
            // During F or panic the operator was stopping the cue, so the next arm starts from the top.
            retained[id] = stopping ? nil : currentFrame(kernel)
        }
        let lostCue = activeCue
        apply(.deviceLost)
        notice = "House output stopped. Press Return to acknowledge, then re-arm."
        log?.record("device-lost", cue: lostCue?.title)
    }

    /// Call from a display-rate timer. Reads render-thread telemetry and notices the end of a cue.
    public func tick() {
        if let target = seekingTo, let kernel {
            let here = kernel.positionFrames
            if here >= target, here < target + Int(kernel.buffer.sampleRate) { seekingTo = nil }
        }
        refreshTelemetry()
        switch kernel?.phase {
        case .finished: apply(.finished)
        case .fading: apply(.autoFadeStarted)
        case .playing:
            if case .fading = state, !stopping { apply(.autoFadeCancelled) }
        default: break
        }
    }

    /// Call about once a second and on device changes. This goes to Core Audio, so it stays off the display timer.
    /// An engine that stopped by itself counts as lost too, even if its device came straight back.
    public func checkDevice() {
        guard state.holdsHouseEngine, let uid = routing.houseDeviceUID else { return }
        if !deviceAvailable(uid) || !house.isRunning {
            deviceLost()
        }
    }

    /// Where the cue is, counting a practice click the render thread has not reached yet.
    private func currentFrame(_ kernel: PlaybackKernel) -> Int {
        seekingTo ?? kernel.positionFrames
    }

    private func refreshTelemetry() {
        guard let kernel else {
            peakLeft = 0
            peakRight = 0
            return
        }
        let rate = kernel.buffer.sampleRate
        positionSec = Double(kernel.positionFrames) / rate
        endSec = Double(kernel.currentEndFrame) / rate
        let peaks = kernel.takePeaks()
        peakLeft = peaks.left
        peakRight = peaks.right
    }

    private func apply(_ event: ShowEvent) {
        let finishedCue = activeCue
        let effects = machine.handle(event)
        state = machine.state
        for effect in effects {
            switch effect {
            case .prepare:
                break
            case .start:
                kernel?.play()
            case .hold:
                kernel?.hold()
            case .fade:
                startFade()
            case .panic:
                stopping = true
                kernel?.panic(seconds: panicFadeSec)
                log?.record("panic", cue: activeCue?.title)
            case .hardStop:
                kernel?.stop()
                log?.record("hard-stop", cue: finishedCue?.title)
            case .teardown:
                house.stop()
                kernel = nil
                playNowCue = nil
                stopping = false
                seekingTo = nil
                goGuard.clear()
                armedSince = nil
                positionSec = 0
                endSec = 0
                refreshTelemetry()
            }
        }
        // A cue that played to its end, faded or stopped moved the pointer on, so a `[` or `]` still
        // meant for it must wait. A disarm or hard stop leaves the pointer where it was.
        if event == .finished {
            releasedAt = clock()
            finishedCount += 1
        }
        if event == .finished, let finishedCue {
            log?.record("finished", cue: finishedCue.title)
            if let index = cues.firstIndex(where: { $0.id == finishedCue.id }), index + 1 < cues.count {
                nextIndex = index + 1
            }
        }
    }

    private func startFade() {
        stopping = true
        kernel?.fade(seconds: max(activeCue?.track?.fadeOutSec ?? 3, 0.05))
        log?.record("fade", cue: activeCue?.title)
    }
}
