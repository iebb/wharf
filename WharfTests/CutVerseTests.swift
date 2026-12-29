import AVFoundation
import Testing
import SwiftUI
import WebKit
@testable import Wharf

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CutVerseTests {
    @Test func visualizerRequiresTheSelectedTimedAudioTrack() {
        let source = TrackLyrics(contents: "[00:00]Sky", source: "Loaded")
        let cache = TrackLyrics(contents: "[00:01]Bay", source: "Cached")
        let plain = TrackLyrics(contents: "Untimed", source: "Fixture")
        func selected(_ state: LyricsLoadState, status: NowPlayingStatus = .ready, offline: Bool = false,
                      cached: TrackLyrics? = nil, video: Bool = false, email: Bool = false) -> TrackLyrics? {
            KaraokeContent(status: status, offline: offline, cached: cached, lyrics: state)
                .visualizerTrack(video: video, email: email)
        }
        #expect(selected(.loaded(source), status: .buffering) == source)
        #expect(selected(.loaded(source), offline: true, cached: cache) == cache)
        #expect(selected(.loaded(source), offline: true) == nil)
        #expect(selected(.loaded(source), video: true) == nil)
        #expect(selected(.loaded(source), email: true) == nil)
        #expect(selected(.loaded(source), status: .opening) == nil)
        #expect(selected(.loaded(source), status: .inactive) == nil)
        for state in [LyricsLoadState.idle, .loading, .failed, .instrumental, .unavailable, .loaded(plain)] {
            #expect(selected(state) == nil)
        }
    }

    @Test func reservedAreasNeverCrossTheFilm() throws {
        let size = CGSize(width: 780, height: 740)
        let flat = CutVersePanes(size: size, division: nil)
        #expect(flat.film.size == size && flat.deck == nil)
        for split in [CGRect(x: 381, y: 0, width: 18, height: 740),
                      CGRect(x: 0, y: 356, width: 780, height: 28)] {
            let panes = CutVersePanes(size: size, division: split)
            let deck = try #require(panes.deck)
            #expect(!panes.film.intersects(split))
            #expect(!deck.intersects(split))
            #expect(!deck.intersects(panes.film))
        }
        let narrow = CutVersePanes(size: size, division: CGRect(x: 140, y: 0, width: 10, height: 740))
        #expect(narrow.deck == nil && narrow.film.minX == 150)
    }

    @Test func offlineFeaturesRemainCompactAndSkipStreams() async throws {
        let remote = try #require(URL(string: "https://example.invalid/audio"))
        #expect(!CutVerseBands.canMeasure(remote))
        #expect(!CutVerseBands.canMeasure(URL(fileURLWithPath: "/tmp/item.M3U8")))
        let refused = try await CutVerseBands.read(remote)
        #expect(refused == nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        buffer.frameLength = 44100
        let samples = try #require(buffer.floatChannelData)[0]
        for i in 0..<44100 { samples[i] = i % 22050 < 256 ? Float(i % 7) * 0.08 : 0 }
        try file.write(from: buffer)
        try file.write(from: buffer)
        file.close()
        let result = try await CutVerseBands.read(url)
        let bands = try #require(result)
        #expect(bands.seconds == 2)
        #expect(Data(base64Encoded: bands.levels)?.count == 600)
    }

    @Test func bundledBackgroundsAreSelectable() {
        let catalog = CutVerseStyleDeck.backgrounds
        #expect(catalog.count == 24)
        #expect(Set(CutVerseStyleDeck.objects.keys) == Set(catalog.keys))
        #expect(CutVerseStyleDeck.objects.values.allSatisfy { $0.count == 3 && Set($0).count == 3 })
        #expect(catalog.values.allSatisfy { $0.count == 5 && Set($0).count == 5 })
        #expect(catalog["Pixel"]?.last == "Cloud Islands")
        #expect(catalog["Typewriter"]?.first == "Ribbon")
        #expect(Set(CutVerseStyleDeck.looks).count == 30)
    }

    @Test func shuffleAvoidsRepeatsAndUsesEveryStyle() {
        var deck = CutVerseStyleDeck()
        var current = "Auto"
        for _ in 0..<20 {
            var drawn = Set<String>()
            for _ in CutVerseStyleDeck.looks {
                let next = deck.next(avoiding: current)
                #expect(next != current)
                drawn.insert(next)
                current = next
            }
            #expect(drawn == Set(CutVerseStyleDeck.looks))
        }
    }

    @Test func typographyShuffleKeepsIndependentDecks() {
        var deck = CutVerseStyleDeck()
        var scene = "Auto", treatment = "Auto"
        var scenes = Set<String>(), treatments = Set<String>()
        for i in CutVerseStyleDeck.looks.indices {
            let nextScene = deck.next(avoiding: scene)
            #expect(nextScene != scene)
            scene = nextScene
            scenes.insert(scene)
            if i < CutVerseStyleDeck.treatments.count {
                let nextType = deck.next(avoiding: treatment, typographyOnly: true)
                #expect(nextType != treatment)
                treatment = nextType
                treatments.insert(treatment)
            }
        }
        #expect(scenes == Set(CutVerseStyleDeck.looks))
        #expect(treatments.count == 12)
        #expect(treatments == Set(CutVerseStyleDeck.treatments))
    }

    @Test func typographyToggleRestoresSceneryWithoutRecompiling() throws {
        let track = TrackLyrics(contents: "[00:00.00]Start\n[00:03.00]End", source: "Lyrics file")
        var scene = CutVerseDocument(track: track, duration: 6, style: "Auto")
        scene.visuals.look = "Pixel"
        scene.visuals.variant = 3
        scene.visuals.prop = 2
        #expect(scene.payload()?["typography"] as? String == "Scenic")
        var text = scene
        text.visuals.typographyOnly = true
        let automatic = try #require(text.payload(after: scene))
        #expect(automatic["appearanceOnly"] as? Bool == true)
        #expect(automatic["typography"] as? String == "Auto")
        #expect(automatic["look"] as? String == "Auto")
        #expect(automatic["variant"] as? Int == -1 && automatic["prop"] as? Int == -1)
        text.visuals.treatment = "Outline"
        #expect(text.payload()?["typography"] as? String == "Outline")
        var restored = text
        restored.visuals.typographyOnly = false
        let patch = try #require(restored.payload(after: text))
        #expect(patch["appearanceOnly"] as? Bool == true)
        #expect(patch["rows"] == nil && patch["levels"] == nil)
        #expect(patch["typography"] as? String == "Scenic")
        #expect(patch["look"] as? String == "Pixel")
        #expect(patch["variant"] as? Int == 3 && patch["prop"] as? Int == 2)
    }

    @Test func coverSwatchesFollowCurrentPalette() throws {
        let palette = LyricMVPalette(base: .paper, swatches: [
            .init(red: 1, green: 0, blue: 0.5), .init(red: 0, green: 1, blue: 0),
            .init(red: 0, green: 0, blue: 1)
        ])
        let track = TrackLyrics(contents: "[00:03.00]First\n[00:14.00]Second", source: "Lyrics file")
        var doc = CutVerseDocument(track: track, duration: .infinity, style: "Auto", palette: palette)
        let info = try #require(doc.payload())
        #expect(info["look"] as? String == "Auto")
        #expect(info["duration"] as? Double == 24)
        #expect(info["colors"] as? [String] == ["#ff0080", "#00ff00", "#0000ff"])
        #expect(info["levels"] == nil)
        #expect(JSONSerialization.isValidJSONObject(info))
        doc.visuals.useCover = false
        #expect(doc.payload()?["colors"] as? [String] == [])
        doc.visuals.useCover = true
        doc.palette = nil
        #expect(doc.payload()?["colors"] as? [String] == [])
    }

    @Test func savedTimingAndLateReadingsUseTheSameOccurrence() async throws {
        typealias Store = SyncedLyricsStore
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = TrackLyrics(contents: "[00:01.00]電車へ\n[00:05.00]電車へ", source: "Lyrics file").original
        let version = Store.Version.complete(size: 1, sha256: Data(repeating: 4, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "timed", version: version, currentVersion: { version })
        let alignment = Store.Alignment(duration: 10, lines: [
            .init(start: 2, end: 4, words: [.init(location: 0, length: 2, start: 2, end: 3),
                                            .init(location: 2, length: 1, start: 3, end: 4)]),
            .init(start: 6, end: 8, words: [.init(location: 0, length: 2, start: 6, end: 7),
                                            .init(location: 2, length: 1, start: 7, end: 8)])
        ])
        let saved = try await Store(applicationSupport: folder).synchronize(recording, original: source,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { source }, align: { alignment })
        let selected = TrackLyrics(saved: saved)
        let original = CutVerseDocument(track: selected.asOriginal, duration: 10, style: "Auto")
        var doc = CutVerseDocument(track: selected, duration: 10, style: "Auto")
        let timed = try #require(doc.payload(after: original)?["rows"] as? [[String: Any]])
        #expect(timed.compactMap { $0["t"] as? Double } == [2, 6])
        #expect(timed.compactMap { $0["end"] as? Double } == [4, 8])
        let beforeReadings = doc
        let reader = TrackReadingPass(directory: .temporaryDirectory) { _ in
            { _ in [.init(base: NSRange(location: 0, length: 2), reading: "でんしゃ", confidence: 0.99)] }
        }
        doc.suggestions = try await reader.run(source, alignment: alignment)
        let rows = try #require(doc.payload(after: beforeReadings)?["rows"] as? [[String: Any]])
        let group = try #require((rows[1]["groups"] as? [[Any]])?.first)
        #expect(group.last as? String == "でんしゃ")
        #expect(rows[1]["words"] as? [[Double]] == [[0, 6, 2, 7], [2, 7, 1, 8]])
        let restored = try #require(original.payload(after: doc)?["rows"] as? [[String: Any]])
        #expect(restored.compactMap { $0["t"] as? Double } == [1, 5])
        #expect(restored.allSatisfy { $0["words"] == nil })
    }

    private var gateTrack: TrackLyrics {
        TrackLyrics(contents: """
        [00:01]North gate
        [00:01]<00:01>Blue <00:01.5>gate<00:02>
        [00:02.20]South gate
        [00:02.38]North gate
        [00:03]
        [00:12]Last gate
        """, source: "Fixture")
    }

    private var passageTrack: TrackLyrics {
        TrackLyrics(contents: """
        [00:04]Lost
        [00:04]
        [00:08]
        [00:08]｜空《そら》
        [00:08]<00:08>｜海《うみ》<00:08.5>灯<00:09>
        [00:16]Open circles around the harbor
        [00:24]End
        """, source: "Fixture")
    }

    @Test func previewCaptionsFollowSourceOccurrences() {
        let gates = gateTrack, passage = passageTrack
        func check(_ track: TrackLyrics, _ time: Double, _ current: [Int], _ next: [Int],
                   speed: Double = 1, preview: Bool = true, ended: Bool = false) {
            let labels = CutVerseCaptions(track: track, time: time, ended: ended, speed: speed,
                                          duration: 14, preview: preview)
            #expect(labels.current.map(\.id) == current, "current at \(time)")
            #expect(labels.next.map(\.id) == next, "next at \(time), speed \(speed)")
        }
        check(gates, 0.999, [], [1])
        check(gates, 1, [0, 1], [2])
        check(gates, 1.5, [0, 1], [], preview: false)
        check(gates, 2, [], [2])
        check(gates, 2.2, [2], [3])
        check(gates, 2.38, [3], [])
        check(gates, 3, [], [])
        for speed in [1.0, 2.0] {
            let edge = 12 - 2 * speed
            check(gates, edge - 0.001, [], [], speed: speed)
            check(gates, edge, [], [5], speed: speed)
            check(gates, edge + 0.001, [], [5], speed: speed)
        }
        check(gates, 12, [5], [])
        check(gates, 14, [], [])
        check(gates, 1, [], [], ended: true)
        check(passage, 3, [], []) // Last row at 4 is blank; first row at 8 is blank.
        check(passage, 6, [], [4])
        check(passage, 8, [3, 4], [])
        check(passage, 13, [], [], speed: 2) // Next occurrence is beyond the duration.
    }

    private func previewSurface() async throws -> (WKWebView, UIWindow) {
        let file = try #require(Bundle.main.url(forResource: "CutVerse", withExtension: "html"))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 760))
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try #require(scenes.first))
        let root = UIViewController()
        window.rootViewController = root
        root.view.addSubview(web)
        window.isHidden = false
        web.loadFileURL(file, allowingReadAccessTo: file)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(75))
            let ready = try? await web.evaluateJavaScript("typeof present === 'function' && !document.hidden")
            if ready as? Bool == true { break }
        }
        return (web, window)
    }

    @Test func delayedDoubleSpeedClockDiagnostic() async throws {
        let track = TrackLyrics(contents: """
        [00:10]<00:10>A<00:10.24>
        [00:10.26]<00:10.26>B<00:10.48>
        [00:10.50]C
        """, source: "Fixture")
        var poster = CutVerseDocument(track: track, duration: 11, style: "Rap")
        poster.visuals.look = "Poster"
        poster.visuals.previewEarly = true
        let doc = try #require(poster.payload())
        func clock(_ time: Double, seek: UInt64, rate: Double = 2) -> [String: Any] {
            CutVerseSurface(document: poster, time: time, rate: rate, calm: false,
                            failed: .constant(false), speed: 2, seekEpoch: seek).clock
        }
        let (web, window) = try await previewSurface()
        defer { window.isHidden = true }
        let failures = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            const ctx=surface.getContext('2d'), {clearRect,fillText}=ctx, errors=[];
            const {requestAnimationFrame,cancelAnimationFrame}=window;
            ctx.save(); ctx.fillStyle='#ffce4a'; const accent=ctx.fillStyle; ctx.restore(); // Poster
            let now=0, next, lit='', preview='';
            const tick=ms=>{now+=ms; const fn=next; next=null; fn?.(now)};
            const check=(label,time,word,upcoming)=>{
                const t=+current(now).toFixed(3), cue=score.cues[active]?.text??'';
                if(t!==time||cue!==word||lit!==word||preview!==upcoming)
                    errors.push(`${label}: ${t} cue=${cue} lit=${lit} preview=${preview}, expected ${time} ${word}/${upcoming}`)
            };
            try {
                performance.now=()=>now;
                window.requestAnimationFrame=fn=>{next=fn;return 1};
                window.cancelAnimationFrame=()=>{next=null};
                ctx.clearRect=(...a)=>{lit=preview='';clearRect.apply(ctx,a)};
                ctx.fillText=(s,...a)=>{
                    if(ctx.globalAlpha>0){if(ctx.fillStyle===accent)lit+=s;else preview+=s}
                    fillText.call(ctx,s,...a)
                };
                present({...running,time:10},doc);
                tick(100); check('sampled',10.2,'A','B');
                tick(100); check('before 100 ms delivery',10.4,'B','C');
                present(running,null); check('100 ms late',10.4,'B','C');
                tick(20); present({...running,time:10.44},null); check('timely update',10.44,'B','C');

                present({...running,time:10},null);
                tick(100); check('sampled again',10.2,'A','B');
                tick(60); check('before delivery',10.32,'B','C');
                present(running,null); check('60 ms late',10.32,'B','C');

                // Identical timestamp and rate; the seek completed between pushes.
                present(rewind,null); check('120 ms rewind',10.2,'A','B');
                tick(60); check('after rewind',10.32,'B','C');
                present(hold,null); tick(500); check('pending seek',10.32,'B','C');
                present(landed,null); check('seek completed',10.2,'A','B');
                tick(60); check('before stall',10.32,'B','C');
                present(landed,null); tick(500); check('stalled at source',10.2,'A','B');
                present(landed,null); tick(500); check('still stalled',10.2,'A','B');
                present({...landed,time:10.22},null); tick(50); check('unstalled',10.32,'B','C');

                present({...landed,rate:0},null); tick(500); check('paused',10.2,'A','B');
                present(landed,null); tick(60); check('resumed',10.32,'B','C');
                present(hold,null); tick(500); check('buffering',10.32,'B','C');
                present({...hold,rate:2},null); tick(20); check('buffered',10.36,'B','C');
                present({...landed,calm:true},null); tick(80); check('reduced motion',10.36,'B','C');
                present({...landed,time:10.24,calm:true},null); check('reduced motion delay',10.36,'B','C');
                tick(80); check('still running after delay',10.4,'B','C');
                present({...landed,time:10.4},null);
                present({...landed,time:10.32},null); check('raw regression',10.32,'B','C');
                present({...landed,time:10},null); check('large correction',10,'A','B');
                tick(160); check('before replacement',10.32,'B','C');
                const rows=doc.rows.map((row,i)=>({...row,text:'XYZ'[i]}));
                present(landed,{...doc,rows}); check('replacement',10.2,'X','Y');
                present({...landed,time:11,rate:0},null); tick(500); check('end',11,'','');
                return errors
            } finally {
                delete ctx.clearRect; delete ctx.fillText; delete performance.now;
                Object.assign(window,{requestAnimationFrame,cancelAnimationFrame})
            }
            """, arguments: ["doc": doc, "running": clock(10.2, seek: 0), "rewind": clock(10.2, seek: 1),
                              "hold": clock(10.32, seek: 2, rate: 0), "landed": clock(10.2, seek: 2)],
            in: nil, contentWorld: .page)
        #expect(failures as? [String] == [])
    }

    @Test func previewAndPeersKeepTheDrawnWordClock() async throws {
        var poster = CutVerseDocument(track: gateTrack, duration: 14, style: "Rap")
        poster.visuals.look = "Poster"
        poster.palette = LyricMVPalette(base: .paper, swatches: [.paper, .paper, .paper])
        var enabled = poster
        enabled.visuals.previewEarly = true
        let base = try #require(poster.payload())
        let on = try #require(enabled.payload(after: poster))
        let off = try #require(poster.payload(after: enabled))
        #expect(base["previewEarly"] as? Bool == false)
        #expect(on["previewEarly"] as? Bool == true && off["previewEarly"] as? Bool == false)
        for patch in [on, off] {
            #expect(patch["appearanceOnly"] as? Bool == true && patch["rows"] == nil && patch["levels"] == nil)
        }
        var writer = CutVerseDocument(track: passageTrack, duration: 26, style: "Rap")
        writer.visuals.previewEarly = true
        writer.visuals.typographyOnly = true
        writer.visuals.treatment = "Typewriter"
        var columns = writer
        columns.visuals.treatment = "Columns"
        var plain = columns
        plain.visuals.ruby = false
        let replacement = try #require(writer.payload(after: enabled))
        let vertical = try #require(columns.payload(after: writer))
        let bare = try #require(plain.payload(after: columns))

        let (web, window) = try await previewSurface()
        defer { window.isHidden = true }
        let failures = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            const ctx=surface.getContext('2d'), {clearRect,fillRect,fillText}=ctx, errors=[];
            let marks=[], speed=1, calm=true, ink=[20,44,760,300];
            // Cached stills keep their ink. Only a clear or a full type-only repaint replaces it.
            ctx.clearRect=(...a)=>{marks=[];clearRect.apply(ctx,a)};
            ctx.fillRect=(x,y,w,h)=>{
                if(!x&&!y&&w===surface.width&&h===surface.height)marks=[];
                fillRect.call(ctx,x,y,w,h)
            };
            const tight=s=>s.replace(/\\s/g,'');
            ctx.fillText=(s,x,y,...args)=>{
                const p=ctx.getTransform().transformPoint({x,y});
                if(ctx.globalAlpha>0&&p.x>=0&&p.x<=surface.width&&p.y>=0&&p.y<=surface.height)
                    for(const ch of tight(s))marks.push({ch,ink:ctx.fillStyle,alpha:ctx.globalAlpha,x:p.x,y:p.y});
                fillText.call(ctx,s,x,y,...args)
            };
            const text=()=>marks.map(m=>m.ch).join('');
            const at=(time,main,visible,doc=null)=>{
                present({time,rate:0,speed,calm,ink},doc);
                const actual=text(), cue=score.cues[active]?.text??'';
                // Match complete phrases once each, independent of which layer painted first.
                const extra=visible.reduce((s,part)=>s.replace(tight(part),''),actual);
                if(cue!==main||(!main&&active!==-1)||extra||actual.length!==tight(visible.join('')).length)
                    errors.push(`${paint.typography} ${speed}x at ${time}: ${cue}/${actual}, expected ${main}/${visible}`)
            };
            const blue=()=>{
                const i=text().indexOf('Bluegate');
                return [marks[i]?.ink,marks[i+4]?.ink]
            };
            try {
                const pair=['North gate','Blue gate'], live=[...pair,'South gate'];
                at(1.25,'Blue gate',pair,base);
                if(paint.look!=='Poster'||!score.colors.length)errors.push('missing bright Poster');
                const cues=score.cues, groups=score.groups, original=blue();
                at(1.25,'Blue gate',live,on);
                const first=blue();
                at(1.5,'Blue gate',live);
                const second=blue();
                at(1.25,'Blue gate',pair,off);
                if(opts.previewEarly||score.cues!==cues||score.groups!==groups||
                   first.join()!==original.join()||blue().join()!==first.join())errors.push('toggle changed active ink or timing');
                at(.999,'',[]);
                at(.999,'',['Blue gate'],on);
                const early=blue();
                if(!opts.previewEarly||!first[0]||first[0]!==second[1]||second[0]===first[0]||
                   first[1]===first[0]||early.includes(first[0]))errors.push('early or missing word accent');
                at(1,'Blue gate',live);
                at(2,'',['South gate']);
                at(2.2,'South gate',['South gate','North gate']);
                at(2.379,'South gate',['South gate','North gate']);
                at(2.38,'North gate',['North gate']);
                at(3,'',[]);
                for(speed of [1,2]){
                    const edge=12-2*speed;
                    at(edge-.001,'',[]);
                    at(edge,'',['Last gate']);
                    at(edge+.001,'',['Last gate']);
                    at(12,'Last gate',['Last gate']);
                    at(14,'',[]);
                    at(edge,'',['Last gate']);
                    at(edge-.001,'',[])
                }
                calm=false; speed=2; ink=[10,44,780,200];
                at(1.25,'Blue gate',live,{...on,motion:0});
                at(8,'',['Last gate']);
                speed=1;
                at(8,'',[]);
                at(10,'',['Last gate']);

                // Replace the track mid-preview. A trailing blank vetoes Lost, a leading one doesn't veto the pair.
                ink=[190,44,420,640];
                const upcoming=['海','うみ','灯'], ruby=['空','そら',...upcoming];
                at(10,'',[],replacement);
                if(paint.typography!=='Typewriter')errors.push('missing Typewriter');
                at(0,'',[]);
                at(3,'',[]);
                at(4,'',[]);
                for(speed of [1,2]){
                    const edge=8-2*speed;
                    at(edge-.001,'',[]);
                    at(edge,'',upcoming);
                    const quiet=JSON.stringify(marks);
                    at(edge+.001,'',upcoming);
                    at(7.999,'',upcoming);
                    if(JSON.stringify(marks)!==quiet)errors.push('intro ran the word animation');
                    at(8,'海灯',ruby.slice(0,-1));
                    at(8.5,'海灯',ruby);
                    at(9,'',[])
                }
                speed=1;
                at(7,'',upcoming,vertical);
                if(paint.typography!=='Columns')errors.push('missing Columns');
                at(8,'海灯',ruby);
                at(8,'海灯',['空','海','灯'],bare);
                at(7,'',['海','灯']);

                // Keep the director's two active shots, but show the complete source line across the cut.
                ink=[20,44,760,640];
                const whole='Open circles around the harbor';
                at(14,'',[whole]);
                const cuts=score.cues.filter(c=>c.t>=16&&c.t<24);
                if(cuts.length!==2||score.groups.length!==3||cuts.map(c=>c.text).join(' ')!==whole)
                    errors.push('missing split or extra occurrence');
                else {
                    const [left,right]=cuts.map(c=>c.text);
                    at(cuts[1].t-.001,left,[whole]);
                    at(cuts[1].t,right,[whole]);
                    at(22,right,[whole,'End'])
                }
            } finally {delete ctx.clearRect;delete ctx.fillRect;delete ctx.fillText}
            return errors
            """, arguments: ["base": base, "on": on, "off": off, "replacement": replacement,
                              "vertical": vertical, "bare": bare], in: nil, contentWorld: .page)
        #expect(failures as? [String] == [])
    }

    @Test func landscapePreviewKeepsTheMainLyricReadableBetweenCaptions() async throws {
        let track = TrackLyrics(contents: """
        [00:00]｜潮風《しおかぜ》に｜白《しろ》い｜帆《ほ》がひらく
        [00:00]<00:00>｜朝日《あさひ》<00:00.27>の<00:00.42>｜港《みなと》<00:00.60>を<00:00.76>｜小舟《こぶね》<00:01.03>が<00:01.17>｜渡《わた》<00:01.35>る<00:01.60>
        [00:01.60]<00:01.60>｜群青《ぐんじょう》<00:02.10>の<00:02.30>｜水平線《すいへいせん》<00:02.90>の<00:03.10>｜向《む》<00:03.50>こうへ<00:04>
        """, source: "Fixture")
        let poster = CutVerseDocument(track: track, duration: 4, style: "Auto", visuals: .init(look: "Poster", motion: 0))
        var enabled = poster
        enabled.visuals.previewEarly = true
        let base = try #require(poster.payload())
        let on = try #require(enabled.payload(after: poster))
        let (web, window) = try await previewSurface()
        defer { window.isHidden = true }
        web.frame.size = CGSize(width: 667, height: 375)
        let failures = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            const ctx=surface.getContext('2d'), {fillText}=ctx, marks=[], errors=[];
            const clock={time:0,rate:0,calm:true,ink:[0,52,667,248]};
            ctx.fillText=(s,x,y,...args)=>{
                const m=ctx.getTransform(), p=m.transformPoint({x,y}), box=ctx.measureText(s);
                const unit=surface.clientHeight/surface.height, scale=Math.hypot(m.a,m.b)*unit;
                const size=parseFloat(ctx.font.match(/[\\d.]+px/)[0])*scale, tilt=Math.abs(m.b)*box.width/2;
                if(ctx.globalAlpha>0)marks.push({s,size,ink:ctx.fillStyle,x:p.x*surface.clientWidth/surface.width,
                    y:p.y*unit,half:box.width*scale/2,top:(p.y-m.d*box.actualBoundingBoxAscent-tilt)*unit,
                    bottom:(p.y+m.d*box.actualBoundingBoxDescent+tilt)*unit});
                fillText.call(ctx,s,x,y,...args)
            };
            // The captions share の and が with the larger main line.
            const find=s=>marks.filter(g=>g.s.includes(s)).sort((a,b)=>b.size-a.size)[0];
            let marker;
            try {
                present(clock,base); marker=find('朝')?.ink;
                marks.length=0; present(clock,on)
            } finally {delete ctx.fillText}
            const peer=find('潮'), preview=find('群'), note=find('ぐんじょう');
            const main=[...'朝日の港を小舟が渡る'].map(find), ruby=['あさひ','みなと','こぶね','わた'].map(find);
            const line=[...main,...ruby];
            if(![peer,preview,note,...line].every(Boolean))return [`missing ink: ${marks.map(g=>g.s)}`];
            const size=Math.min(...main.map(g=>g.size)), ys=main.map(g=>g.y);
            if(Math.abs(preview.size-20)>.25||size<30||size<1.45*preview.size||ruby[0].size<11)
                errors.push(`main ${size}, ruby ${ruby[0].size}, preview ${preview.size}`);
            if(!marker||main[0].ink!==marker||main[1].ink!==marker||main[3].ink===marker)errors.push('word accent');
            if(Math.max(...ys)-Math.min(...ys)>1.5*size||main.some((g,i)=>i&&g.x<=main[i-1].x))errors.push('wrapped lyric');
            const top=Math.max(0,peer.bottom), bottom=Math.min(surface.clientHeight,note.top);
            for(const g of line)if(g.x<g.half||g.x+g.half>surface.clientWidth||g.top<top||g.bottom>bottom)
                errors.push(`${g.s} outside main lane: ${g.x}, ${g.top}–${g.bottom} in ${top}–${bottom}`);
            return errors
            """, arguments: ["base": base, "on": on], in: nil, contentWorld: .page)
        #expect(failures as? [String] == [])
    }

    @Test func uprightPreviewKeepsJapanesePhrasesTogetherWithoutLosingKana() async throws {
        func poster(_ next: String) throws -> [String: Any] {
            let track = TrackLyrics(contents: """
            [00:00]Let’s go home together
            [00:00]<00:00>｜一緒《いっしょ》に<00:00.7>｜帰《かえ》ろう<00:01.6>
            [00:01.60]\(next)
            """, source: "Fixture")
            let settings = CutVerseSettings(look: "Poster", motion: 0, previewEarly: true)
            return try #require(CutVerseDocument(track: track, duration: 6, style: "Auto", visuals: settings).payload())
        }
        let long = "｜古《ふる》い｜灯台《とうだい》の｜下《した》で｜君《きみ》が｜手《て》を｜振《ふ》るまで｜歌《うた》い｜続《つづ》ける"
        let kana = "あさのひかりがみなとのまどをそめてゆく"
        let docs = try [poster(long), poster(kana)]
        let (web, window) = try await previewSurface()
        defer { window.isHidden = true }
        web.frame.size = CGSize(width: 375, height: 667)
        let result = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            const ctx=surface.getContext('2d'), {fillText}=ctx, rows=new Map();
            ctx.fillText=(s,x,y,...args)=>{
                fillText.call(ctx,s,x,y,...args);
                if(!s||!ctx.globalAlpha||ctx.textBaseline!=='alphabetic')return;
                const m=ctx.getTransform(), p=m.transformPoint({x,y}), box=ctx.measureText(s);
                if(p.y<surface.height/2||p.y+m.d*box.actualBoundingBoxDescent>surface.height||
                   p.x-m.a*box.width/2<0||p.x+m.a*box.width/2>surface.width)return;
                const baseline=Math.round(p.y);
                if(!rows.has(baseline))rows.set(baseline,[]);
                rows.get(baseline).push({s,x:p.x})
            };
            try {
                return docs.map((doc,i)=>{
                    rows.clear(); present({time:0,rate:0,calm:true,ink:[0,44,375,486]},doc);
                    // Only the first fixture has separate kana readings above its base rows.
                    return [...rows].sort(([a],[b])=>a-b)
                        .map(([,runs])=>runs.sort((a,b)=>a.x-b.x).map(g=>g.s).join(''))
                        .filter(text=>i===1||/[古君手振]/.test(text))
                })
            } finally {delete ctx.fillText}
            """, arguments: ["docs": docs], in: nil, contentWorld: .page)
        let rows = try #require(result as? [[String]])
        #expect(rows.first == ["古い灯台の下で君が", "手を振るまで歌い続ける"])
        #expect(rows.last?.count == 2)
        #expect(rows.last?.joined(separator: "") == kana)
    }

    @Test func playerUsesTimedLinesAndKeepsMarkupAsData() async throws {
        let source = "[00:00.00]Start\n[00:02.00]🪩 </script>\n[00:04.00]\n[00:06.00]終了"
        let track = TrackLyrics(contents: source, source: "Lyrics file")
        let doc = CutVerseDocument(track: track, duration: nil, style: "Rap")
        let file = try #require(Bundle.main.url(forResource: "CutVerse", withExtension: "html"))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 850, height: 390))
        // WebKit suspends animation in an offscreen document.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = UIWindow(windowScene: try #require(scenes.first))
        let root = UIViewController()
        window.rootViewController = root
        root.view.addSubview(web)
        window.isHidden = false
        defer { window.isHidden = true }
        let coordinator = CutVerseSurface.Coordinator()
        web.navigationDelegate = coordinator
        coordinator.latest = CutVerseSurface(document: doc, time: 2.43, rate: 0, calm: false, failed: .constant(false))
        web.loadFileURL(file, allowingReadAccessTo: file)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(75))
            let ok = try? await web.evaluateJavaScript("typeof score !== 'undefined' && !!score && active !== -2")
            if ok as? Bool == true { break }
        }
        let active = try await web.evaluateJavaScript("active")
        #expect(active as? Int == 1)
        let text = try await web.evaluateJavaScript("score.cues[active].text")
        #expect(text as? String == "🪩 </script>")
        let clock = try await web.evaluateJavaScript("score.clock")
        #expect(clock as? String == "lyrics")
        let count = try await web.evaluateJavaScript("score.cues.length")
        #expect(count as? Int == 3)
        for (t, expected) in [(5.1, -1), (8.0, 2), (1.0, 0)] {
            let index = try await web.callAsyncJavaScript(
                "present({time:t,rate:0,calm:true},null);return active", arguments: ["t": t], in: nil, contentWorld: .page)
            #expect(index as? Int == expected)
        }

        let reactive = try await web.callAsyncJavaScript("""
            const cues = score.cues;
            const energy = {first:0, levels:btoa('\\x00'.repeat(750) + '\\x60'.repeat(900))};
            const sample = (time, calm=false, packet=energy) => {
                present({time,rate:0,calm,energy:packet},null);
                return [opts.level,opts.liveGain]
            };
            const [quiet,low]=sample(1);
            const [loud,high]=sample(5.1);
            const trained=Number.isFinite(trend) && Math.abs(trend)>0;
            const reduced=sample(5.1,true), seek=sample(9), missing=sample(1,false,null);
            return quiet===0 && loud>0.5 && high>low && trained && score.cues===cues &&
                    [reduced,seek,missing].every(([level,gain])=>level===0 && gain===1)
            """, arguments: [:], in: nil, contentWorld: .page)
        #expect(reactive as? Bool == true)

        let lyric = TrackLyrics(contents: "[00:00.00]｜待つ《まつ》\n[00:02.00]<00:02.00>電車<00:03.00>へ<00:04.00>", source: "Lyrics file")
        let range = NSRange(location: 0, length: 2)
        let kana = LyricWordText.Ruby(source: range, base: range, reading: "でんしゃ")
        var revision = CutVerseDocument(track: lyric, duration: 5, style: "Rap")
        revision.suggestions = [lyric.lines[1].id: [kana]]
        revision.visuals.look = "Atlas"
        revision.palette = .fallback
        revision.bands = CutVerseBands(levels: Data(repeating: 80, count: 1500).base64EncodedString(), seconds: 5)
        let payload = try #require(revision.payload())
        let projection = try await web.callAsyncJavaScript("""
            present({time:2.5,rate:0,calm:false},doc)
            const [a,b]=score.cues;
            return [a.text,a.ruby[0].reading,a.ruby[0].end,b.text,b.ruby[0].reading,b.words[0].t,
                    b.words[0].until,b.words[0].end,b.at[0],b.at[1],opts.look,score.clock].join('|')
            """, arguments: ["doc": payload], in: nil, contentWorld: .page)
        #expect(projection as? String == "待つ|ま|1|電車へ|でんしゃ|2|3|2|0|0|Atlas|audio")
        let pigments = try await web.evaluateJavaScript("score.colors")
        #expect(pigments as? [String] == payload["colors"] as? [String])
        var changed = revision
        changed.visuals.look = "Signal"
        changed.visuals.ruby = false
        changed.visuals.useCover = false
        let patch = try #require(changed.payload(after: revision))
        #expect(patch["rows"] == nil && patch["levels"] == nil)
        let sameCue = try await web.callAsyncJavaScript("""
            const previous=score.cues;
            present({time:2.5,rate:0,calm:false},doc);
            return score.cues===previous && opts.look==='Signal' && opts.ruby===false &&
                   !score.colors.length && active===1 && position===2.5 &&
                   score.cues[1].words[0].until===3 && score.cues[1].ruby[0].reading==='でんしゃ'
            """, arguments: ["doc": patch], in: nil, contentWorld: .page)
        #expect(sameCue as? Bool == true)
        let catalogue = try await web.evaluateJavaScript("CutVerseRender.variants")
        #expect(catalogue as? [String: [String]] == CutVerseStyleDeck.backgrounds)
        changed.visuals.look = "Pixel"
        let objects = try await web.evaluateJavaScript("CutVerseRender.objects")
        #expect(objects as? [String: [String]] == CutVerseStyleDeck.objects)
        changed.visuals.variant = 3
        changed.visuals.prop = 2
        let selected = try #require(changed.payload(after: revision))
        #expect(selected["appearanceOnly"] as? Bool == true)
        let pixel = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            const cues=score.cues, names=Array.from(document.fonts,f=>f.family);
            present({time:2.5,rate:0,calm:false},doc);
            if(paint.look!=='Pixel'||paint.variant!==3||paint.prop!==2||score.cues!==cues)return false;
            present({time:0.9,rate:0,calm:true},{...doc,look:'Typewriter',variant:2});
            if(paint.look!=='Typewriter'||paint.variant!==2)return false;
            present({time:2.5,rate:0,calm:false},{...doc,look:'Auto',variant:-1});
            const k=paint.variant;
            present({time:0.4,rate:0,calm:false},null);
            return ['CVType','CVPen','CVPixel','CVDot'].every(x=>names.includes(x)) &&
                score.themePlan.source==='combined' && score.style==='Rap' &&
                paint.look===score.themePlan.look && paint.variant===k && score.cues===cues && active===0
            """, arguments: ["doc": selected], in: nil, contentWorld: .page)
        #expect(pixel as? Bool == true)
        let treatments = try await web.evaluateJavaScript("CutVerseRender.typography")
        #expect(treatments as? [String] == CutVerseStyleDeck.treatments)
        var textOnly = changed
        textOnly.visuals.typographyOnly = true
        let textPatch = try #require(textOnly.payload(after: changed))
        let typeBridge = try await web.callAsyncJavaScript("""
            const cues=score.cues, clock={time:2.5,rate:0,calm:false};
            present(clock,doc);
            if(!CutVerseRender.typography.includes(paint.typography))return false;
            for(const treatment of CutVerseRender.typography) {
                present(clock,{...doc,typography:treatment});
                if(paint.typography!==treatment || score.cues!==cues || active!==1)return false;
            }
            present(clock,scene);
            return paint.typography==='Scenic' && paint.look==='Pixel' && paint.variant===3 &&
                   paint.prop===2 && score.cues===cues && position===2.5;
            """, arguments: ["doc": textPatch, "scene": selected], in: nil, contentWorld: .page)
        #expect(typeBridge as? Bool == true)
        let stable = try await web.callAsyncJavaScript("""
            const fresh = {rows:[{t:0,text:'First sample'},{t:9,text:'Turn the page'},{t:15,text:'Change'}],
                           style:'Auto',look:'Auto',seed:7,randomness:.4,duration:20,colors:[],motion:.6};
            const energy = {first:0,levels:btoa('\\x30\\x41\\x09'.repeat(450) + '\\x74\\x32\\x40'.repeat(550))};
            present({time:0,rate:1,calm:false},fresh);
            if(score.themePlan.source!=='lyrics')return false;
            const original=[paint.look,paint.variant,paint.prop].join();
            present({time:8.5,rate:1,calm:false,energy},null);
            present({time:9.5,rate:1,calm:false,energy},null);
            const plan=score.themePlan;
            if(plan.source!=='combined'||plan.style!==score.style||
               original!==[paint.look,paint.variant,paint.prop].join())return false;
            const look=paint.look, prop=paint.prop;
            present({time:15.1,rate:1,calm:false,energy},null);
            present({time:1.1,rate:0,calm:false},null);
            return score.themePlan===plan&&paint.look===look&&paint.prop===prop&&active===0
            """, arguments: [:], in: nil, contentWorld: .page)
        #expect(stable as? Bool == true)
        changed.visuals.seed += 1
        #expect(changed.payload(after: revision)?["rows"] != nil)
        try await checkCanvasPlayback(web)
        try await checkPunctuation(web)
        try await checkRubyInk(web)
    }

    private func checkRubyInk(_ web: WKWebView) async throws {
        let failures = try await web.callAsyncJavaScript("""
            await CutVerseRender.fonts;
            // Two unbreakable phrases on a square stage exercise alternating row/column inks.
            const sample=CueStage.compile({duration:5,seed:12,colors:['#123456','#975426','#227755'],
                rows:[{t:0,end:5,text:'砂の箱　霧の鍵',words:[[0,1,3,2],[4,3,3,4]],
                       groups:[[0,1,0,1,0,1,'すな'],[4,5,4,5,4,5,'きり']]}]
            },MODEL,MOVES);
            const layer=()=>{const c=document.createElement('canvas');c.width=c.height=320;return c};
            const canvas=layer(),ctx=canvas.getContext('2d'),render=CutVerseRender.makeRenderer(canvas,layer());
            const font=document.createElement('span').style,calls=[],errors=[];
            for(const [method,style] of [['fillText','fillStyle'],['strokeText','strokeStyle']]){
                const draw=ctx[method];
                ctx[method]=function(text,x,y,...args){
                    font.font=this.font;
                    calls.push({text,x,y,method,face:font.fontFamily,weight:font.fontWeight,
                                size:parseFloat(font.fontSize),color:this[style],alpha:this.globalAlpha});
                    return draw.call(this,text,x,y,...args)
                }
            }
            const check=(look,typography,motion=0)=>{
                const vertical=look==='Atlas'||typography==='Columns';
                sample.cues[0].op=vertical?'Vertical':'Impact';
                // Reuse the layout when seeking from a highlighted word back before its onset.
                for(const time of [.99,1,.99,1,2,3,4]){
                    calls.length=0;
                    render(sample,time,{look,typography,motion,ruby:true});
                    const label=`${look}/${typography} motion=${motion} t=${time}`;
                    if(ctx.globalAlpha!==1)errors.push(`${label}: leaked alpha ${ctx.globalAlpha}`);
                    for(const [ch,reading,start] of [['砂','すな',1],['霧','きり',3]]){
                        const pair=calls.filter(g=>g.text===ch||reading.includes(g.text));
                        const lit=time>=start&&time<start+1;
                        const hidden=motion&&(look==='Typewriter'||typography==='Typewriter')&&time<start;
                        // Ignore offset shadows, glow and outlines except the unlit Outline face.
                        const front=typography==='Outline'&&!lit?'strokeText':'fillText';
                        const base=pair.find(g=>g.text===ch&&g.method===front&&!g.x&&!g.y);
                        const marks=(vertical?[...reading]:[reading]).map(text=>
                            pair.findLast(g=>g.text===text&&g.method==='fillText'));
                        const matches=base?.alpha>0&&marks.every(g=>g?.size>0&&g.size<base.size&&
                            g.face===base.face&&g.weight===base.weight&&g.color===base.color&&g.alpha===base.alpha);
                        if(hidden?pair.length!==0:!matches){
                            errors.push(`${label} ${ch}/${reading} expected ${hidden?'hidden':front}: ${JSON.stringify(pair)}`);
                            return
                        }
                    }
                }
            };
            try {
                for(const look of ['Poster','Ink','Signal','Atlas','Typewriter','Pixel'])check(look,'Scenic');
                for(const mode of CutVerseRender.typography)check('Auto',mode);
                check('Typewriter','Scenic',1);
                check('Auto','Typewriter',1);
                check('Auto','Wave',1);
                check('Auto','Outline',1);
            } finally {delete ctx.fillText;delete ctx.strokeText}
            return errors
            """, arguments: [:], in: nil, contentWorld: .page)
        #expect(failures as? [String] == [])
    }

    private func checkPunctuation(_ web: WKWebView) async throws {
        for (look, vertical) in [("Atlas", true), ("Ink", false)] {
            let doc = try await punctuationPayload(look, web: web)
            let errors = try await web.callAsyncJavaScript("""
                const ink=surface.getContext('2d'), samples=[], errors=[];
                for(const name of ['fillText','strokeText']){
                    const base=ink[name];
                    ink[name]=function(ch,...args){
                        const m=this.getTransform();
                        samples.push([name,ch,Math.atan2(m.b,m.a)]);
                        return base.call(this,ch,...args)
                    }
                }
                try {
                    present({time:1,rate:0,calm:true,ink:[50,44,750,267]},doc);
                } finally {delete ink.fillText;delete ink.strokeText}
                const c=score.cues[active], shape=surface.getBoundingClientRect();
                if(c.text!=='(駅)（港）「ローカル」'||c.ruby.length!==2||!c.words.some(w=>w.t<=1&&1<w.until))errors.push('timing');
                if(shape.width!==750||shape.height!==267||shape.x!==50||shape.y!==44||
                   getComputedStyle(surface).objectFit!=='contain'||getComputedStyle(ground).objectFit!=='cover')errors.push('fit');
                const ref=samples.find(([name,ch])=>name==='fillText'&&ch==='駅')?.[2];
                const drawn=vertical?'（駅）（港）「ローカル」':c.text;
                if(samples.filter(s=>s[0]==='fillText'&&drawn.includes(s[1])).map(s=>s[1]).join('')!==drawn)errors.push('order');
                for(const ch of drawn){
                    const target=ref+(vertical&&'()（）ー「」'.includes(ch)?Math.PI/2:0);
                    const angles=samples.filter(row=>row[1]===ch);
                    if(!angles.some(([name])=>name==='fillText')||!angles.some(([name])=>name==='strokeText')||
                       !angles.every(row=>Math.abs(row[2]-target)<0.01))errors.push(ch);
                }
                return errors.join(',')
                """, arguments: ["doc": doc, "vertical": vertical], in: nil, contentWorld: .page)
            let actual = try #require(errors as? String)
            #expect(actual.isEmpty, "\(look): \(actual)")
        }
    }

    fileprivate func punctuationPayload(_ look: String, web: WKWebView) async throws -> [String: Any] {
        let source = "[00:00]<00:00>(<00:00.50>駅<00:01.50>)<00:02>（<00:02.50>港<00:03.50>）<00:04>「ローカル」<00:04.90>"
        let track = TrackLyrics(contents: source, source: "Fixture")
        let line = try #require(track.lines.first)
        let settings = CutVerseSettings(look: look, seed: 12, randomness: 0.58, variety: 0.83)
        var document = CutVerseDocument(track: track, duration: 5, style: "Rap", visuals: settings)
        document.suggestions = [line.id: [(1, "えき"), (4, "みなと")].map { index, reading in
            let range = NSRange(location: index, length: 1)
            return LyricWordText.Ruby(source: range, base: range, reading: reading)
        }]
        var payload = try #require(document.payload())
        if look == "Ink" || look == "Atlas" || look == "Poster" {
            // Select a real Remix with the intended orientation, not an assumed one.
            let seed = try await web.callAsyncJavaScript("""
                for(let seed=1;seed<=64;seed++){
                    const input={...doc,seed,randomness:1};
                    const candidate=CueStage.compile(input,MODEL,MOVES);
                    const choice=CutVerseScenes.select(candidate,input);
                    const down=candidate.cues[0].op==='Vertical';
                    if(doc.look==='Atlas'?choice.seed%2===0:doc.look==='Poster'?down:!down)return seed
                }
                return null
                """, arguments: ["doc": payload], in: nil, contentWorld: .page)
            payload["seed"] = try #require(seed as? Int)
            payload["randomness"] = 1.0
        }
        return payload
    }

    private func checkCanvasPlayback(_ web: WKWebView) async throws {
        let track = TrackLyrics(contents: """
        [00:00]A
        [00:01]B
        [00:02]C
        [00:03]D
        [00:04.30]<00:04.30>Q<00:04.45> <00:04.60>Q<00:05>
        """, source: "Fixture")
        let settings = CutVerseSettings(look: "Mix", seed: 12, randomness: 0.58, variety: 0.83)
        let mix = CutVerseDocument(track: track, duration: 11, style: "Auto", visuals: settings)
        var covered = mix
        covered.palette = .fallback
        let doc = try #require(mix.payload())
        let cover = try #require(covered.payload(after: mix))
        covered.bands = CutVerseBands(levels: Data(repeating: 80, count: 3300).base64EncodedString(), seconds: 11)
        let analysis = try #require(covered.payload())
        let failures = try await web.callAsyncJavaScript("""
            const ctx=surface.getContext('2d'), art=ground.getContext('2d'), errors=[];
            const pixels=(layer,...r)=>new Uint32Array(layer.getImageData(...r).data.buffer);
            const same=(a,b)=>a.length===b.length && a.every((v,i)=>v===b[i]);
            const plate=()=>pixels(art,0,0,ground.width,ground.height);
            // Song default: the very first Mix frame must survive the chorus and late revisions.
            present({time:0,rate:0,calm:false},doc);
            const activeLook=paint.look, variant=paint.variant, first=plate();
            const songVariant=CutVerseRender.variants[activeLook], firstProp=paint.prop;
            if (activeLook!==score.themePlan.look || (songVariant
                ? !songVariant[variant] || !CutVerseRender.objects[activeLook]?.[firstProp]
                : !['Poster','Atlas','Nebula','Prism','Ink','Signal'].includes(activeLook) || variant!==-1 || firstProp!==-1))
                errors.push('Wrong Mix background or object');
            score.cues[1].section='Verse';
            score.cues[2].section='Chorus';
            score.cues[3].section='Verse';
            const fill=art.fillRect;
            let repainted=false;
            try {
                art.fillRect=(...args)=>{ repainted=true; fill.apply(art,args) };
                for (const [time,patch] of [[1],[2],[3],[3,cover],[3,analysis]]) {
                    present({time,rate:0,calm:false},patch);
                    if (score.cues[active]?.t!==time || paint.look!==activeLook || paint.variant!==variant || paint.prop!==firstProp ||
                        repainted || !same(first,plate())) errors.push(`Mix changed at ${time} (${score.clock})`);
                }
            } finally { delete art.fillRect }
            if (score.clock!=='audio' || !score.colors.length) errors.push('Missing late analysis or cover');

            // Compare packed edge pixels, not full-canvas strings, for every picker style.
            const {width:w,height:h}=surface, edges=[[0,0,w,2],[0,h-2,w,2],[0,0,2,h],[w-2,0,2,h]];
            const border=()=>[art,ctx].flatMap(layer=>edges.map(r=>pixels(layer,...r)));
            const stable=baseline=>border().every((r,i)=>same(r,baseline[i]));
            for (const look of ['Mix','Auto','Celestial',...looks]) {
                let baseline;
                for (const calm of [false,true]) {
                    const bare={...cover,look,colors:[]};
                    for (const [time,patch] of [[0,bare],[1],[2],[3],[4.30],[4.30,{...cover,look}],[4.45],[5],[6]]) {
                        present({time,rate:0,calm},patch);
                        if (!baseline) baseline=border();
                        else if (!stable(baseline)) errors.push(`${look} calm=${calm} border at ${time}`);
                    }
                }
            }

            // A very wide Poster rest lasts past the former four-second scene change.
            try {
                for (const layer of [ground,details,surface]) CutVerseRender.fit(layer,1280,400);
                present({time:4.30,rate:0,calm:false},{...cover,look:'Poster'});
                const wide=plate();
                present({time:10,rate:0,calm:false},null);
                if (active!==-1 || !same(wide,plate())) errors.push('Wide Poster rest');
            } finally { resize() }

            // A manual choice changes the actual plate. Song default brings it back.
            const bloom={...cover,look:'Bloom'}, paused={time:1,rate:0,calm:false};
            present(paused,bloom);
            const song=plate(), choice=paint.variant, manual=(choice+1)%5;
            present(paused,{...bloom,variant:manual});
            if (paint.look!=='Bloom' || paint.variant!==manual || same(song,plate())) errors.push('Manual background');
            present(paused,bloom);
            if (paint.variant!==choice || !same(song,plate())) errors.push('Song default');

            // One second of media is a normal line at 1×, but just half a second
            // at 2×. The paused clock must keep the chosen speed on direct seeks.
            const inkAt=(time,speed)=>{
                present({time,speed,rate:0,calm:false},null);
                return pixels(ctx,0,0,surface.width,surface.height);
            };
            const regular=inkAt(1.15,1), rapid=inkAt(1.15,2);
            if (!rapid.some(v=>v) || !same(rapid,inkAt(1.55,2)) || same(regular,inkAt(1.55,1)) ||
                !same(rapid,inkAt(1.15,2))) errors.push('Rate-sensitive steady line');

            // Change an object on the paused artwork, then return to Song default.
            present(paused,bloom);
            const object=paint.prop, baseInk=inkAt(1,1), previous=plate();
            present(paused,{...bloom,prop:(object+1)%3});
            if (paint.variant!==choice || paint.prop!==(object+1)%3 || same(previous,plate()) ||
                !same(baseInk,inkAt(1,1))) errors.push('Paused object');
            present(paused,bloom);
            if (paint.prop!==object || !same(previous,plate())) errors.push('Song object');

            // In type-only mode the two artwork canvases are hidden. Even a
            // round trip to the original size erases their backing buffers.
            const contents=canvas=>pixels(canvas.getContext('2d'),0,0,canvas.width,canvas.height);
            for (const [calm,motion] of [[false,.84],[true,.84],[false,0]]) {
                const held={...paused,calm},manualScene={...bloom,prop:(object+1)%3,variant:manual,motion};
                present(held,manualScene);
                const chosen=plate(),chosenInk=contents(surface),decor=contents(details),originalCues=score.cues;
                present(held,{...cover,typography:'Pixel',motion});
                try {
                    for (const layer of [ground,details,surface]) CutVerseRender.fit(layer,1280,400);
                    present(held,null);
                } finally { resize() }
                present(held,manualScene);
                if (score.cues!==originalCues || position!==1 || rate!==0 || paint.look!=='Bloom' ||
                    paint.variant!==manual || paint.prop!==manualScene.prop || !same(chosen,plate()) ||
                    !same(decor,contents(details)) || !same(chosenInk,contents(surface)))
                    errors.push(`Rotated text-only return calm=${calm}, motion=${motion}`);
            }
            present(paused,bloom);

            const {clearRect,drawImage,fillRect,fillText}=ctx, {requestAnimationFrame,cancelAnimationFrame}=window;
            let now=0, next, glyphs=[], marks=[];
            const advance=t=>{ now=t; const tick=next; next=null; tick?.(now) };
            try {
                performance.now=()=>now;
                window.requestAnimationFrame=f=>{ next=f; return 1 };
                window.cancelAnimationFrame=()=>{ next=null };
                const fine=()=>pixels(details.getContext('2d'),0,0,details.width,details.height);
                for (const [calm,motion] of [[false,doc.motion],[true,doc.motion],[false,0]]) {
                    present({time:1,rate:1,calm},{...bloom,motion});
                    const before=fine();
                    advance(now+500);
                    if (same(before,fine())!==(!motion||calm) || !same(song,plate()))
                        errors.push(`Bloom calm=${calm} motion=${motion}`);
                }

                // Only a clear replaces a held frame. No outgoing layer may cover a word.
                ctx.clearRect=(...args)=>{ glyphs=[]; marks=[]; clearRect.apply(ctx,args) };
                ctx.drawImage=(...args)=>{ errors.push('Image over lyrics'); drawImage.apply(ctx,args) };
                ctx.fillRect=(x,y,w,h)=>{
                    if (y===56) marks.push({x,w,h,color:ctx.fillStyle,row:ctx.getTransform().inverse()});
                    fillRect.call(ctx,x,y,w,h);
                };
                ctx.fillText=(s,x,y,max)=>{
                    // Ignore Pixel's offset shadow. Store the face center in device pixels.
                    if (!x && !y) glyphs.push({s,color:ctx.fillStyle,alpha:ctx.globalAlpha,width:max/1.07,
                                              center:ctx.getTransform().transformPoint({x,y})});
                    fillText.call(ctx,s,x,y,max);
                };
                for (const look of ['Ink','Pixel','Typewriter']) for (const calm of [false,true])
                for (const motion of [doc.motion,0]) {
                    const start=now, early=look==='Typewriter' && motion && !calm?'Q':'QQ';
                    ctx.save(); ctx.fillStyle=look==='Pixel'?'#fff':'#aa3627';
                    const accent=ctx.fillStyle; ctx.restore();
                    present({time:4.25,rate:2,calm},{...cover,look,motion});
                    if (paint.look!==look) errors.push(`Missing ${look}`);
                    const baseline=border();
                    // At 2x [4.30,4.45) is [25,100) ms. Masks distinguish equal occurrences.
                    const frames=[[24,'D',0],[25,early,1],[99,early,1],[100,early,0],[174,early,0],
                                  [175,'QQ',2],[374,'QQ',2],[375,'',0]];
                    for (const [ms,text,mask] of frames) {
                        advance(start+ms);
                        const label=`${look} calm=${calm} motion=${motion} +${ms}ms`;
                        let colored=0, underlined=0;
                        glyphs.forEach((g,i)=>{
                            if (g.color===accent) colored|=1<<i;
                            if (g.s==='Q' && g.alpha!==1) errors.push(`${label}: dim glyph`);
                            for (const m of marks) {
                                // Project each center into the rotated row, not paint order.
                                const p=m.row.transformPoint(g.center);
                                if (Math.abs(p.x-m.x-m.w/2)<1 && Math.abs(p.y)<1 && m.color===accent &&
                                    m.h===4 && m.w>0 && Math.abs(m.w-(g.width-6))<1) underlined|=1<<i;
                            }
                        });
                        const drawn=glyphs.map(g=>g.s).join('');
                        if (drawn!==text || marks.length!==Number(!!mask) || colored!==mask || underlined!==mask)
                            errors.push(`${label}: ${drawn} ink=${colored} line=${underlined}, expected ${text}/${mask}`);
                        if (!stable(baseline)) errors.push(`${label}: border changed`);
                    }
                }
                present({time:5,rate:0,calm:false},null);
            } finally {
                delete ctx.clearRect; delete ctx.drawImage; delete ctx.fillRect; delete ctx.fillText;
                delete performance.now;
                Object.assign(window,{requestAnimationFrame,cancelAnimationFrame});
            }
            return errors;
            """, arguments: ["doc": doc, "cover": cover, "analysis": analysis, "looks": CutVerseStyleDeck.looks],
            in: nil, contentWorld: .page)
        #expect(failures as? [String] == [])
    }
}
