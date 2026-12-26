import Foundation

/// Only called off main with an authorized recording and a verified, immutable data package.
enum HyperSyncRuntime {
    enum Failure: Error { case invalidInput, failedStage(Int32), invalidOutput, noReliableMatch }
    struct Input: Sendable {
        let tokens, spanEnd, jamo, bytes, byteLens: [Int32]
        let lines: [Range<Int>]
        let priors: [Float]
    }
    static func compute(_ audio: HyperSyncAudio, _ text: Input, model: URL) throws -> HyperSyncDecoder.Scores {
        try Task.checkCancellation()
        let n = text.spanEnd.count
        guard model.isFileURL, (1...1024).contains(n), (n...4096).contains(text.tokens.count),
              text.jamo.count == n*3, text.bytes.count == n*16, text.byteLens.count == n,
              audio.left.count == audio.right.count, (HyperSyncAudio.sampleRate...HyperSyncAudio.sampleLimit).contains(audio.left.count) else {throw Failure.invalidInput}
        var error: Int32 = 0
        let value: OpaquePointer? = model.withUnsafeFileSystemRepresentation { folder in
            audio.left.withUnsafeBufferPointer { l in audio.right.withUnsafeBufferPointer { r in
                text.tokens.withUnsafeBufferPointer { t in text.spanEnd.withUnsafeBufferPointer { y in
                    text.jamo.withUnsafeBufferPointer { j in text.bytes.withUnsafeBufferPointer { b in
                        text.byteLens.withUnsafeBufferPointer { k in
                            var input = HSInput()
                            input.folder=folder; input.left=l.baseAddress; input.right=r.baseAddress
                            input.sampleCount=Int32(l.count); input.tokenCount=Int32(t.count); input.unitCount=Int32(n)
                            input.tokens=t.baseAddress; input.spanEnd=y.baseAddress; input.jamo=j.baseAddress
                            input.bytes=b.baseAddress; input.byteLens=k.baseAddress
                            input.cancelled = { Task.isCancelled ? 1 : 0 }
                            return HSCompute(&input,&error)
                        }
                    }}
                }}
            }}
        }
        defer { if let value { HSRelease(value) } }
        try Task.checkCancellation()
        guard let value else { throw Failure.failedStage(error) }
        func load(_ index: Int32) throws -> [Float] {
            try Task.checkCancellation()
            defer { HSDiscard(value, index) }
            var count: Int32 = 0
            guard let ptr=HSData(value,index,&count), (1...25_601_024).contains(count) else {throw Failure.invalidOutput}
            return Array(UnsafeBufferPointer(start:ptr,count:Int(count)))
        }
        let c=try load(11); guard c.count==3 else {throw Failure.invalidOutput}
        return try .init(mOn:load(0),mSus:load(1),mOff:load(2),bndOnLogit:load(3),bndOffLogit:load(4),vocalLogit:load(5),vgScore:load(6),deltaOn:load(7),deltaOff:load(8),m80ms:load(9),vocal80Logit:load(10),crf3:.init(betaNV:c[0],gammaOn:c[1],gammaOff:c[2]))
    }
    // Conservative stop conditions for the feasibility test. Neither the alignment path
    // nor a positive speech detector by itself is evidence that these were the words sung.
    static func supported(_ path: HyperSyncDecoder.Alignment, scores: HyperSyncDecoder.Scores) -> Bool {
        let active=path.units.filter{!$0.skipped}
        guard active.count>=3,active.count*4>=path.units.count*3 else{return false}
        let stats=active.map(\.confidence).sorted()
        guard stats[stats.count/2] >= 10,stats[stats.count/4] >= 7 else {return false}
        let voiced=active.filter{ unit in
            let vs=scores.vocalLogit[unit.onFrame...unit.offFrame]
            return vs.filter{$0>0}.count*2>=vs.count
        }.count
        return voiced*3>=active.count*2
    }
}
