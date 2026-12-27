import ActivityKit
import Combine
import Foundation
import UIKit

/// Only display words leave the app. The media item ID and timestamps are local,
/// and we never replace the system's Now Playing metadata with lyric lines.
struct LyricActivityFrame: Equatable {
    typealias State = WharfLyricsAttributes.ContentState
    let state: State
    let staleDate: Date
    private var rollingDeadline = false

    struct Words {
        let current: String?
        let next: String?
        init(_ excerpt: LyricExcerpt) {
            current = LyricExcerpt.activityText(excerpt.current)
            next = LyricExcerpt.activityText(excerpt.next)
        }
    }

    static func make(_ excerpt: LyricExcerpt, at time: TimeInterval, duration: Double?, rate: Double,
                     paused: Bool, now: Date = .now, filtered: Words? = nil) -> Self {
        let words = filtered ?? Words(excerpt)
        let boundary = [excerpt.nextBoundary, duration].compactMap { $0 }.filter { $0.isFinite && $0 > time }.min()
        // A suspended or terminated app cannot keep a line marked current forever.
        // Allow for the player's periodic catch-up callback at an audio boundary.
        var lifetime = 90.0
        if rate.isFinite, rate > 0, !paused, let boundary {
            lifetime = min(lifetime, max(0.1, (boundary - time) / rate) + 0.6)
        }
        return Self(state: State(current: words.current, next: words.next, paused: paused),
                    staleDate: now.addingTimeInterval(lifetime), rollingDeadline: lifetime == 90)
    }

    func needsUpdate(after other: Self?) -> Bool {
        guard let other, state == other.state else { return true }
        // Suppress clock jitter and capped deadlines. Refresh a very long cue
        // before its safety deadline, never at the half-second clock frequency.
        let shift = staleDate.timeIntervalSince(other.staleDate)
        if rollingDeadline && other.rollingDeadline { return shift > 45 || shift < -0.4 }
        return rollingDeadline != other.rollingDeadline || abs(shift) > 0.4
    }
}

/// Session lifetime belongs to the player, not to its sheet. Only start() may
/// request an activity. Nothing in an update, dismissal or a launch can start one.
@MainActor
final class LyricActivity: ObservableObject {
    typealias Live = Activity<WharfLyricsAttributes>
    typealias Content = ActivityContent<WharfLyricsAttributes.ContentState>
    enum Issue: Equatable { case off, unavailable, unsupported, limit, startFailed, changed, ended, untimed }
    @Published private var activityID: String?
    var showing: Bool { activityID != nil }
    #if DEBUG && targetEnvironment(simulator)
    // Substitute only the system surface, not the session or its writer.
    var testOutput: ((LyricActivityFrame.State) -> Void)?
    #endif
    @Published private(set) var unsupported = false
    @Published var issue: Issue?
    private var activity: Live?
    private var handoverDeadline: ContinuousClock.Instant?
    private var finishingTask = UIBackgroundTaskIdentifier.invalid

    func acceptsTap(id: String) -> Bool {
        reconcile()
        return activity?.id == id && last != nil
    }

    func reconcile() {
        guard let live = activity else { return }
        if let deadline = handoverDeadline, .now >= deadline { stop(); return }
        if live.activityState != .active && live.activityState != .stale { stop() }
    }
    private var ending = false
    private var last: LyricActivityFrame?
    private var pending: (content: Content, authorized: () -> Bool)?
    private var writer: Task<Void, Never>?
    private var observer: Task<Void, Never>?
    private var authorization: Task<Void, Never>?
    private var handover: Task<Void, Never>?

    private static var empty: Content {
        Content(state: .init(current: nil, next: nil, paused: false), staleDate: nil)
    }

    static func cleanUpAbandonedSessions() {
        let old = Live.activities.map(\.id)
        guard !old.isEmpty else { return }
        Task {
            for id in old { await send(id: id, state: empty.state, expires: nil, ending: true) }
        }
    }

    // ActivityKit's activity handle isn't Sendable. Keep the observer on
    // MainActor and resolve the exact ID on the writer's executor. Never let
    // an asynchronous end or update target a newly started activity.
    private nonisolated static func send(id: String, state: WharfLyricsAttributes.ContentState,
                                         expires: Date?, ending: Bool = false) async {
        guard let handle = Live.activities.first(where: { $0.id == id }) else { return }
        let content = Content(state: state, staleDate: expires)
        if ending { await handle.end(content, dismissalPolicy: .immediate) }
        else if !Task.isCancelled { await handle.update(content) }
    }

    static func recovery(for error: Error) -> Issue {
        switch error as? ActivityAuthorizationError {
        case .denied: .off
        case .unsupported: .unsupported
        case .globalMaximumExceeded, .targetMaximumExceeded: .limit
        default: .startFailed
        }
    }

    func start(_ frame: LyricActivityFrame) {
        guard !showing else { return }
        guard !ending else { issue = .unavailable; return }
        #if DEBUG && targetEnvironment(simulator)
        if let testOutput {
            last = frame
            activityID = UUID().uuidString
            testOutput(frame.state)
            return
        }
        #endif
        // False may mean the device or service is unavailable. Only a denied
        // request justifies directing someone to change their settings.
        do {
            let live = try Live.request(attributes: .init(sessionID: UUID()),
                                        content: Content(state: frame.state, staleDate: frame.staleDate), pushType: nil)
            activity = live
            last = frame
            activityID = live.id
            observer = Task { [weak self] in
                for await state in live.activityStateUpdates {
                    guard let self, self.activity?.id == live.id else { break }
                    if state == .dismissed || state == .ended { self.stop(); break }
                }
            }
            authorization = Task { [weak self] in
                for await enabled in ActivityAuthorizationInfo().activityEnablementUpdates {
                    guard let self, self.activity?.id == live.id else { break }
                    if !enabled { self.stop(); break }
                }
            }
        } catch {
            let reason = Self.recovery(for: error)
            if reason == .unsupported { unsupported = true }
            issue = reason == .startFailed && !ActivityAuthorizationInfo().areActivitiesEnabled ? .unavailable : reason
        }
    }

    /// Forget the old line even if the new song takes time to open. Keep the
    /// same activity only while the player resolves the next eligible track.
    func clearForTransition() {
        reconcile()
        guard let id = activityID, handoverDeadline == nil else { return }
        last = nil
        enqueue(Self.empty, on: id) { true }
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        handoverDeadline = deadline
        handover = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, self.activityID == id, self.handoverDeadline == deadline else { return }
            self.stop()
        }
    }

    func display(_ frame: LyricActivityFrame, force: Bool = false, authorized: @escaping () -> Bool) {
        reconcile()
        guard let id = activityID else { return }
        guard force || frame.needsUpdate(after: last) else { return }
        handover?.cancel()
        handover = nil
        handoverDeadline = nil
        last = frame
        enqueue(Content(state: frame.state, staleDate: frame.staleDate), on: id, authorized: authorized)
    }

    // One in-flight update and at most one queued replacement. Never replay a
    // backlog of lines when a seek or a slow system render skips several cues.
    private func enqueue(_ content: Content, on id: String, authorized: @escaping () -> Bool) {
        pending = (content, authorized)
        guard writer == nil else { return }
        writer = Task { [weak self] in
            while let self, self.activityID == id {
                guard let update = self.pending else { self.writer = nil; return }
                self.pending = nil
                // Account or rendition permission can change while a previous
                // system update is in flight. Never send a stale queued frame.
                guard update.authorized() else { self.stop(); return }
                #if DEBUG && targetEnvironment(simulator)
                if let testOutput = self.testOutput { testOutput(update.content.state); continue }
                #endif
                await Self.send(id: id, state: update.content.state, expires: update.content.staleDate)
            }
        }
    }

    func stop() {
        guard let id = activityID else { return }
        activity = nil
        activityID = nil
        last = nil
        pending = nil
        handover?.cancel(); handover = nil; handoverDeadline = nil
        observer?.cancel(); observer = nil
        authorization?.cancel(); authorization = nil
        writer?.cancel()
        writer = nil
        #if DEBUG && targetEnvironment(simulator)
        if let testOutput { testOutput(Self.empty.state); return }
        #endif
        ending = true
        // Give only the final clear/end call time to finish if the audio session
        // ends in the background. Never keep the app alive for lyric updates.
        finishingTask = UIApplication.shared.beginBackgroundTask(withName: "End lyrics") { [weak self] in
            self?.finishBackgroundTask()
        }
        Task {
            await Self.send(id: id, state: Self.empty.state, expires: nil, ending: true)
            finishBackgroundTask()
            ending = false
        }
    }

    private func finishBackgroundTask() {
        guard finishingTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(finishingTask)
        finishingTask = .invalid
    }
}
