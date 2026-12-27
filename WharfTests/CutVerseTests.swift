import AVFoundation
import Testing
import SwiftUI
import WebKit
@testable import Wharf

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CutVerseTests {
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
            present({time:8.5,rate:1,calm:false,energy},null);
            present({time:9.5,rate:1,calm:false,energy},null);
            const plan=score.themePlan;
            if(plan.source!=='combined'||plan.style!==score.style)return false;
            const look=paint.look, prop=paint.prop;
            present({time:15.1,rate:1,calm:false,energy},null);
            present({time:1.1,rate:0,calm:false},null);
            return score.themePlan===plan&&paint.look===look&&paint.prop===prop&&active===0
            """, arguments: [:], in: nil, contentWorld: .page)
        #expect(stable as? Bool == true)
        changed.visuals.seed += 1
        #expect(changed.payload(after: revision)?["rows"] != nil)
    }
}
