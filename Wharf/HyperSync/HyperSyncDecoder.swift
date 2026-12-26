// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 HyperSync Contributors
// Modified Swift port of HyperAGILab/HyperSync hypersync/{api,decoder}.py
// at 36edbe210f4b23fec8df24fa8dab26264db87fa6. Changes: bounded checkpointed
// and sparse traceback, score validation, cancellation, evidence gates, typed output.

import Foundation

/// Offline v4 blind inference only. No training, LRC hints, adaptive calibration,
/// m10 fusion, FB islands, multi-corridor search or stage 1.5 reanchoring.
enum HyperSyncDecoder {
    /// The post-softplus, clamped crf3_params values, NOT *_raw. As in api.py,
    /// gamma_sus and trans_lp are not used for blind inference.
    struct CRF3: Sendable {
        let betaNV: Float
        let gammaOn: Float
        let gammaOff: Float
    }

    /// One unpadded model output. T = samplesPerChannel24k / 240 + 1;
    /// A = aut_lens[0] (native ~13 Hz, NOT necessarily T/8). Matrices are
    /// time-major, flat [T,N] or [A,N]. Logits are raw; do not apply sigmoid.
    struct Scores: Sendable {
        var mOn, mSus, mOff: [Float]                 // [T,N]
        var bndOnLogit, bndOffLogit: [Float]        // [T]
        var vocalLogit, vgScore: [Float]            // [T]
        var deltaOn, deltaOff: [Float]              // [T], frames in -0.5...0.5
        var m80ms, vocal80Logit: [Float]            // [A,N], [A]
        var crf3: CRF3? = nil                       // nil only if absent in output
    }

    struct Unit: Sendable, Equatable {
        let onFrame, offFrame: Int                  // inclusive 10 ms indices; -1 if skipped
        let startSec, endSec: Double                // subframe-adjusted; 0 if skipped
        let confidence: Float                       // raw m_on + m_off, NOT a probability
        var skipped: Bool { onFrame < 0 }
    }

    struct Line: Sendable, Equatable {
        let unitSpan: Range<Int>
        let startSec, endSec: Double?               // first/last non-skipped unit, or nil
        var skipped: Bool { startSec == nil }
    }

    struct Alignment: Sendable, Equatable {
        let centers80: [Int]                        // -1 for stage-1 SKIP_LINE
        let units: [Unit]                           // original indices, including all skips
        let lines: [Line]
    }

    enum Failure: Error, Equatable {
        case invalidShape, invalidValue, sizeLimit, insufficientEvidence, invalidPath
    }

    /// Pass parsed, nonempty contiguous line spans partitioning 0..<N and one
    /// metadata prior in 0...1 per line. Call off the render/main thread; propagates
    /// CancellationError. The caller must reject silent PCM before normalization:
    /// this score-only check cannot detect a model hallucinating on silent audio.
    static func decode(_ scores: Scores, lineUnitSpans: [Range<Int>], lineMetaPrior: [Float]) throws -> Alignment {
        try Task.checkCancellation()
        let n = try validate(scores, spans: lineUnitSpans, priors: lineMetaPrior)
        let centers = try coarse(scores, n: n, spans: lineUnitSpans, priors: lineMetaPrior)
        let frames = try fine(scores, centers: centers)
        return try assemble(scores, centers: centers, frames: frames, spans: lineUnitSpans)
    }

    private static func validate(_ s: Scores, spans: [Range<Int>], priors: [Float]) throws -> Int {
        let t = s.vocalLogit.count, a = s.vocal80Logit.count
        guard let n = spans.last?.upperBound, n > 0, t >= 8, a > 0,
              priors.count == spans.count else { throw Failure.invalidShape }
        // Bound untrusted dimensions BEFORE any product, span.count or allocation.
        // At most 48M cells per fine input head and 8M in the native coarse head.
        guard n <= 4_096, t <= 120_001, a <= 16_384, spans.count <= n,
              t * n <= 48_000_000, a * n <= 8_000_000 else { throw Failure.sizeLimit }
        var end = 0
        for (i, span) in spans.enumerated() {
            guard span.lowerBound == end, span.upperBound > end, span.upperBound <= n else {
                throw Failure.invalidShape
            }
            guard priors[i].isFinite, (0...1).contains(priors[i]) else { throw Failure.invalidValue }
            end = span.upperBound
        }
        guard s.mOn.count == t * n, s.mSus.count == t * n, s.mOff.count == t * n,
              s.bndOnLogit.count == t, s.bndOffLogit.count == t, s.vgScore.count == t,
              s.deltaOn.count == t, s.deltaOff.count == t, s.m80ms.count == a * n else {
            throw Failure.invalidShape
        }
        if let c = s.crf3 {
            guard c.betaNV.isFinite, c.gammaOn.isFinite, c.gammaOff.isFinite,
                  (0.05...6).contains(c.betaNV), (0.1...3.5).contains(c.gammaOn),
                  (0.1...3.5).contains(c.gammaOff) else { throw Failure.invalidValue }
        }
        // V4 caps scaled cosine heads at 50. Allow FP rounding; reject extreme
        // raw heads as well. Even 120001 consecutive emissions cannot overflow.
        let coarseMatch = try check(s.m80ms, limit: 51, width: n)
        let coarseVocal = try check(s.vocal80Logit, limit: 1_024)
        var fineVaries = false
        for head in [s.mOn, s.mSus, s.mOff] {
            if try check(head, limit: 51, width: n) { fineVaries = true }
        }
        for head in [s.vocalLogit, s.bndOnLogit, s.bndOffLogit] {
            if try check(head, limit: 1_024) { fineVaries = true }
        }
        _ = try check(s.vgScore, limit: 1_024)
        _ = try check(s.deltaOn, limit: 0.5)
        _ = try check(s.deltaOff, limit: 0.5)
        // Flat predictions cannot locate vocal events, even with high logits.
        guard fineVaries, t / 8 == 1 || coarseMatch || coarseVocal,
              s.vocalLogit.contains(where: { $0 > 0 }), s.vocal80Logit.contains(where: { $0 > 0 }) else {
            throw Failure.insufficientEvidence
        }
        return n
    }

    /// Validate all values (even off-band), returning whether any column varies over time.
    private static func check(_ values: [Float], limit: Float, width: Int = 1) throws -> Bool {
        var varies = false
        for i in values.indices {
            if i % 65_536 == 0 { try Task.checkCancellation() }
            guard abs(values[i]) <= limit else { throw Failure.invalidValue }
            if !varies && i >= width && values[i] != values[i - width] { varies = true }
        }
        return varies
    }

    private static func sigmoid(_ x: Float) -> Float {
        x < -88 ? 0 : 1 / (1 + exp(-x))
    }

    private static func clipped(_ p: Float) -> Double {
        min(1 - 1e-5, max(1e-5, Double(p)))
    }

    // Preserve first-winner tie ordering and the upstream FP32 score buffers.
    // Transition penalties and intermediate comparisons use double precision.
    fileprivate struct Best<Edge> {
        var value: Double
        var edge: Edge

        init(_ score: Float, _ edge: Edge, cost: Double = 0) {
            value = Double(score) - cost
            self.edge = edge
        }

        mutating func offer(_ score: Float, _ edge: Edge, cost: Double = 0) {
            let v = Double(score) - cost
            if v > value { value = v; self.edge = edge }
        }
    }
}

// MARK: - Stage 1: native m80, NV (non-vocal), VG (unannotated vocal), SKIP_LINE

private extension HyperSyncDecoder {
    enum CEdge: UInt8 { case unit, nv, vg, skip, hold }
    struct CLink {
        var unit: CEdge = .unit, nv: CEdge = .nv, vg: CEdge = .vg, skip: CEdge = .skip
    }
    struct CState {
        var unit: Float = -.infinity, nv: Float = -.infinity
        var vg: Float = -.infinity, skip: Float = -.infinity
        var duration = 0, gap = 0

        func best(initialSkip: Bool = false) -> Best<CEdge> {
            var b = initialSkip ? Best<CEdge>(nv, .nv) : Best<CEdge>(unit, .unit)
            if initialSkip { b.offer(unit, .unit) } else { b.offer(nv, .nv) }
            b.offer(vg, .vg)
            b.offer(skip, .skip)
            return b
        }
    }

    struct CoarseFrame {
        let base0, base1: Int
        let w0, w1: Float
        let vocal, nv: Float
        let vg: Double

        init(_ s: Scores, t: Int, n: Int) {
            // np.linspace with endpoint alignment. Sigmoid BEFORE resampling;
            // the 10 ms remainder is excluded from this stage only.
            let count = s.vocalLogit.count / 8, a = s.vocal80Logit.count
            let fraction = t > 0 && t == count - 1 ? 1.0 : Double(t) * (1 / Double(max(1, count - 1)))
            let x = a == count ? Double(t) : (fraction * Double(a - 1))
            let i = min(Int(x), a - 1), j = min(i + 1, a - 1)
            base0 = i * n
            base1 = j * n
            w1 = Float(x - Double(i))
            w0 = 1 - w1
            let p = clipped(sigmoid(s.vocal80Logit[i]) * w0 + sigmoid(s.vocal80Logit[j]) * w1)
            vocal = Float(log(p))
            nv = Float(log(1 - p) + 0.40)
            let k = 8 * t, v = s.vgScore
            let first = (v[k] + v[k + 1]) + (v[k + 2] + v[k + 3])
            let last = (v[k + 4] + v[k + 5]) + (v[k + 6] + v[k + 7])
            vg = Double(vocal + (first + last) / 8) - 3
        }

        func match(_ s: Scores, _ u: Int) -> Float {
            s.m80ms[base0 + u] * w0 + s.m80ms[base1 + u] * w1
        }
    }

    static func coarse(_ s: Scores, n: Int, spans: [Range<Int>], priors: [Float]) throws -> [Int] {
        let count = s.vocalLogit.count / 8, width = n + 1
        var intra = [Bool](repeating: false, count: width)
        var skipSource = [Int](repeating: -1, count: width)
        var penalties = [Float]()
        for (l, span) in spans.enumerated() {
            skipSource[span.upperBound] = span.lowerBound
            penalties.append(Float(Double(span.count) * 8 * (1 - 0.94 * Double(priors[l]))))
            if span.count <= 32 {
                for i in (span.lowerBound + 1)..<span.upperBound { intra[i] = true }
            }
        }

        // One slot per consumed-unit count. Checkpoint rolling states, then
        // replay a block at a time instead of storing [T80,N+1,4] backpointers.
        let block = 128
        var links = [CLink](repeating: CLink(), count: min(count, block) * width)
        var prev = [CState](repeating: CState(), count: width)
        var next = prev
        var checkpoints = [[CState]]()

        func advance(_ t: Int) throws {
            try Task.checkCancellation()
            let frame = CoarseFrame(s, t: t, n: n)
            let base = (t % block) * width
            for i in 0...n {
                var state = CState(), link = CLink()
                if t == 0 {
                    if i == 0 { state.nv = frame.nv; state.vg = Float(frame.vg) }
                    if i == 1 { state.unit = frame.match(s, 0) + frame.vocal; state.duration = 1 }
                } else {
                    let p = prev[i]
                    let penalty = intra[i] && p.gap >= 35 ? 0.15 : 0.0
                    var nv = Best<CEdge>(p.nv, .nv, cost: penalty)
                    var vg = Best<CEdge>(p.vg, .vg, cost: penalty)
                    if i == 0 {
                        nv.offer(p.vg, .vg, cost: 0.5)
                        vg.offer(p.nv, .nv, cost: 0.5)
                    } else {
                        var unit = prev[i - 1].best()
                        if p.duration < 60 && Double(p.unit) >= unit.value {
                            unit = Best(p.unit, .hold)
                        }
                        state.unit = Float(unit.value + Double(frame.match(s, i - 1) + frame.vocal))
                        state.duration = unit.edge == .hold ? p.duration + 1 : 1
                        link.unit = unit.edge
                        nv.offer(p.unit, .unit, cost: 0.1)
                        nv.offer(p.vg, .vg, cost: 0.3 + penalty)
                        nv.offer(p.skip, .skip)
                        vg.offer(p.unit, .unit, cost: 0.5)
                        vg.offer(p.nv, .nv, cost: 0.5 + penalty)
                        vg.offer(p.skip, .skip, cost: 0.5)
                        // Upstream shares the larger of the two reachable gap counters.
                        if nv.value.isFinite { state.gap = nv.edge == .nv || nv.edge == .vg ? p.gap + 1 : 1 }
                        if vg.value.isFinite {
                            let gap = vg.edge == .nv || vg.edge == .vg ? p.gap + 1 : 1
                            state.gap = max(state.gap, gap)
                        }
                    }
                    state.nv = Float(nv.value + Double(frame.nv))
                    state.vg = Float(vg.value + frame.vg)
                    link.nv = nv.edge
                    link.vg = vg.edge
                }
                next[i] = state
                links[base + i] = link
            }
            // Forward order permits multiple adjacent lines to skip on one frame.
            for (l, span) in spans.enumerated() {
                let source = next[span.lowerBound].best(initialSkip: t == 0)
                next[span.upperBound].skip = Float(source.value) - penalties[l]
                links[base + span.upperBound].skip = source.edge
            }
            swap(&prev, &next)
        }

        for t in 0..<count {
            if t % block == 0 { checkpoints.append(prev) }
            try advance(t)
        }
        let final = prev[n].best()
        guard final.value.isFinite else { throw Failure.invalidPath }
        var i = n, edge = final.edge
        var sums = [Int](repeating: 0, count: n), visits = sums
        for b in checkpoints.indices.reversed() {
            let interval = (b * block)..<min((b + 1) * block, count)
            if b != checkpoints.count - 1 {
                prev = checkpoints[b]
                for t in interval { try advance(t) }
            }
            for t in interval.reversed() {
                let base = (t % block) * width
                while edge == .skip {
                    guard skipSource[i] >= 0, skipSource[i] < i else { throw Failure.invalidPath }
                    edge = links[base + i].skip
                    i = skipSource[i]
                }
                let link = links[base + i]
                switch edge {
                case .unit:
                    guard i > 0 else { throw Failure.invalidPath }
                    sums[i - 1] += t
                    visits[i - 1] += 1
                    if link.unit != .hold { edge = link.unit; i -= 1 }
                case .nv: edge = link.nv
                case .vg: edge = link.vg
                case .hold, .skip: throw Failure.invalidPath
                }
            }
        }
        guard i == 0 else { throw Failure.invalidPath }
        var centers = [Int](repeating: -1, count: n)
        for u in 0..<n where visits[u] > 0 { centers[u] = sums[u] / visits[u] }
        return centers
    }
}

// MARK: - Stage 2: banded ON -> SUS* -> OFF, NV/VG and single-unit omissions

private extension HyperSyncDecoder {
    enum FEdge: UInt8 { case on, sus, off, nv, vg, skipOff, skipNV }
    struct FLink {
        var on: FEdge = .off, sus: FEdge = .on, off: FEdge = .sus
        var nv: FEdge = .nv, vg: FEdge = .vg
    }
    struct FState {
        var on: Float = -.infinity, sus: Float = -.infinity, off: Float = -.infinity
        var nv: Float = -.infinity, vg: Float = -.infinity
        var held = 0
    }
    struct Band {
        let unit: Int
        let frames: Range<Int>
    }
    struct Row {
        let slots: ClosedRange<Int>
        let base: Int
    }
    struct Frames {
        var on = -1, off = -1
    }
    struct FineFrame {
        let on, sus, off, vocal, nv, vg: Float

        init(_ s: Scores, t: Int, beta: Double, gamma: Double) {
            let a = clipped(sigmoid(s.bndOnLogit[t])), b = clipped(sigmoid(s.bndOffLogit[t]))
            let p = clipped(sigmoid(s.vocalLogit[t]))
            on = Float(gamma * log(a))
            off = Float(gamma * log(b))
            sus = Float(0.2 * log(max(1e-5, 1 - a * b)))
            vocal = Float(log(p))
            nv = Float(log(1 - p) + beta)
            vg = Float(Double(vocal + s.vgScore[t]) - 3)
        }
    }

    static func fine(_ s: Scores, centers: [Int]) throws -> [Frames] {
        let tCount = s.vocalLogit.count, n = centers.count
        let beta = s.crf3.map { Double($0.betaNV) } ?? 0.75
        let gamma = s.crf3.map { 0.5 * (Double($0.gammaOn) + Double($0.gammaOff)) } ?? 1.2
        var bands = [Band]()
        var lastCenter = -1
        for (u, c) in centers.enumerated() where c >= 0 {
            guard c > lastCenter, c < tCount / 8 else { throw Failure.invalidPath }
            let mid = c * 8 + 4
            bands.append(Band(unit: u, frames: max(0, mid - 120)..<min(tCount, mid + 120)))
            lastCenter = c
        }
        let active = bands.count
        guard active > 0 else { throw Failure.insufficientEvidence }
        var prev = [FState](repeating: FState(), count: active + 1), next = prev
        var rows = [Row](), links = [FLink]()
        rows.reserveCapacity(tCount)
        // Each unit contributes at most 240 singing slots, plus up to three
        // boundary slots per frame to carry gaps, skips and intro/outro states.
        links.reserveCapacity(240 * active + 3 * tCount)
        var left = 0, right = 0
        for t in 0..<tCount {
            if t % 128 == 0 { try Task.checkCancellation() }
            while left < active && bands[left].frames.upperBound <= t { left += 1 }
            while right < active && bands[right].frames.lowerBound <= t { right += 1 }
            let slots = max(0, left - 1)...min(active, right + 1)
            let previous = rows.last?.slots ?? (0...0)
            rows.append(Row(slots: slots, base: links.count))
            let f = FineFrame(s, t: t, beta: beta, gamma: gamma)
            // Outside the previous sparse row the rolling buffer may be stale.
            func prior(_ i: Int) -> FState { previous.contains(i) ? prev[i] : FState() }
            for i in slots {
                var state = FState(), link = FLink()
                let sings = i > 0 && bands[i - 1].frames.contains(t)
                if t == 0 {
                    if i == 0 { state.nv = f.nv; state.vg = f.vg }
                    if i == 1 && sings { state.on = s.mOn[bands[0].unit] + f.on + f.vocal }
                } else {
                    let p = prior(i)
                    if sings {
                        let k = t * n + bands[i - 1].unit
                        let a = prior(i - 1)
                        var on = Best<FEdge>(a.off, .off)
                        on.offer(a.nv, .nv, cost: 0.05)
                        on.offer(a.vg, .vg, cost: 0.05)
                        if i >= 2 {
                            let b = prior(i - 2)
                            on.offer(b.off, .skipOff, cost: 22)
                            on.offer(b.nv, .skipNV, cost: 22)
                        }
                        var sus = Best<FEdge>(p.on, .on)
                        if p.held < 480 { sus.offer(p.sus, .sus) }
                        var off = Best<FEdge>(p.sus, .sus)
                        off.offer(p.on, .on, cost: 0.25) // fast 20 ms arc
                        state.on = Float(on.value + Double(s.mOn[k]) + Double(f.on) + Double(f.vocal))
                        state.sus = Float(sus.value + Double(s.mSus[k]) + Double(f.sus) + Double(f.vocal))
                        state.off = Float(off.value + Double(s.mOff[k]) + Double(f.off) + Double(f.vocal))
                        state.held = sus.edge == .on ? 1 : p.held + 1
                        link.on = on.edge
                        link.sus = sus.edge
                        link.off = off.edge
                    }
                    var nv = Best<FEdge>(p.nv, .nv)
                    nv.offer(p.off, .off, cost: 0.05)
                    nv.offer(p.vg, .vg, cost: 0.3)
                    var vg = Best<FEdge>(p.vg, .vg)
                    vg.offer(p.off, .off, cost: 0.4)
                    vg.offer(p.nv, .nv, cost: 0.4)
                    state.nv = Float(nv.value + Double(f.nv))
                    state.vg = Float(vg.value + Double(f.vg))
                    link.nv = nv.edge
                    link.vg = vg.edge
                }
                next[i] = state
                links.append(link)
            }
            swap(&prev, &next)
        }

        var i = active
        var best = Best<FEdge>(prev[i].off, .off)
        best.offer(prev[i].nv, .nv)
        best.offer(prev[i].vg, .vg)
        let beforeSkip = best.value
        best.offer(prev[i - 1].off, .off, cost: 22)
        best.offer(prev[i - 1].nv, .nv, cost: 22)
        best.offer(prev[i - 1].vg, .vg, cost: 22)
        if best.value > beforeSkip { i -= 1 }
        guard best.value.isFinite else { throw Failure.invalidPath }
        var edge = best.edge
        var frames = [Frames](repeating: Frames(), count: n)
        for t in rows.indices.reversed() {
            if t % 512 == 0 { try Task.checkCancellation() }
            let row = rows[t]
            guard row.slots.contains(i) else { throw Failure.invalidPath }
            let link = links[row.base + i - row.slots.lowerBound]
            switch edge {
            case .on:
                guard i > 0 else { throw Failure.invalidPath }
                frames[bands[i - 1].unit].on = t
                switch link.on {
                case .skipOff: edge = .off; i -= 2
                case .skipNV: edge = .nv; i -= 2
                default: edge = link.on; i -= 1
                }
            case .sus: edge = link.sus
            case .off:
                guard i > 0 else { throw Failure.invalidPath }
                frames[bands[i - 1].unit].off = t
                edge = link.off
            case .nv: edge = link.nv
            case .vg: edge = link.vg
            case .skipOff, .skipNV: throw Failure.invalidPath
            }
        }
        guard i == 0 else { throw Failure.invalidPath }
        return frames
    }

    static func assemble(_ s: Scores, centers: [Int], frames: [Frames], spans: [Range<Int>]) throws -> Alignment {
        let n = frames.count
        var units = [Unit](), lines = [Line]()
        var previousOff = -1
        for span in spans {
            try Task.checkCancellation()
            var first: Double?, last: Double?
            var supported = false
            for u in span {
                let a = frames[u].on, b = frames[u].off
                if a == -1 && b == -1 {
                    units.append(Unit(onFrame: -1, offFrame: -1, startSec: 0, endSec: 0, confidence: 0))
                    continue
                }
                guard a > previousOff, b > a, b < s.vocalLogit.count else { throw Failure.invalidPath }
                previousOff = b
                let start = max(0, 0.010 * (Double(a) - 0.5 + Double(s.deltaOn[a])))
                let end = max(start + 0.010, 0.010 * (Double(b) + 0.5 + Double(s.deltaOff[b])))
                let score = s.mOn[a * n + u] + s.mOff[b * n + u]
                let unit = Unit(onFrame: a, offFrame: b, startSec: seconds(start), endSec: seconds(end), confidence: score)
                units.append(unit)
                if first == nil { first = unit.startSec }
                last = unit.endSec
                // Additional fail-closed policy, not an upstream confidence score:
                // require some positive match on a vocal-positive chosen frame per
                // retained line. Never fill gaps with invented/interpolated units.
                if !supported {
                    for t in a...b where s.vocalLogit[t] > 0 {
                        let k = t * n + u
                        let match = t == a ? s.mOn[k] : (t == b ? s.mOff[k] : s.mSus[k])
                        if match > 0 { supported = true; break }
                    }
                }
            }
            guard first == nil || supported else { throw Failure.insufficientEvidence }
            lines.append(Line(unitSpan: span, startSec: first, endSec: last))
        }
        guard previousOff >= 0 else { throw Failure.insufficientEvidence }
        try Task.checkCancellation()
        return Alignment(centers80: centers, units: units, lines: lines)
    }

    static func seconds(_ value: Double) -> Double {
        let scaled = value * 10_000
        // Python round(x, 4) rounds the original binary value, not an
        // intermediate product which may itself have rounded to a tie.
        if scaled - scaled.rounded(.down) == 0.5 {
            let residual = (-scaled).addingProduct(value, 10_000)
            if residual != 0 { return scaled.rounded(residual > 0 ? .up : .down) / 10_000 }
        }
        return scaled.rounded(.toNearestOrEven) / 10_000
    }
}
