import SwiftUI
import WebKit

// The official player occupies its own visible area and receives no library credentials.
struct YouTubePlayerView: UIViewRepresentable {
    let player: YouTubePlayback
    // Explicit values make SwiftUI deliver every command even though the model identity is unchanged.
    let requestSession: UUID
    let requestPlayback: Bool
    let requestRevision: Int
    let requestSeek: UUID?
    let requestTime: Double
    let onUpdate: @MainActor () -> Void

    init(player: YouTubePlayback, onUpdate: @escaping @MainActor () -> Void = {}) {
        self.player = player; requestSession = player.session
        requestPlayback = player.wantsPlayback && player.visible
        requestRevision = player.playbackRevision
        requestSeek = player.seekRevision; requestTime = player.seekTime
        self.onUpdate = onUpdate
    }

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }
    func makeUIView(context: Context) -> PlayerWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "youtube")
        let view = PlayerWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator; view.uiDelegate = context.coordinator
        view.isOpaque = false; view.backgroundColor = .black; view.scrollView.isScrollEnabled = false
        view.accessibilityIdentifier = "youtubeEmbeddedPlayer"
        context.coordinator.view = view
        view.viewportDidChange = { [weak coordinator = context.coordinator] in coordinator?.update() }
        return view
    }
    func updateUIView(_ view: PlayerWebView, context: Context) { context.coordinator.input = self; context.coordinator.update() }
    static func dismantleUIView(_ view: PlayerWebView, coordinator: Coordinator) {
        coordinator.view = nil
        view.viewportDidChange = nil
        view.configuration.userContentController.removeScriptMessageHandler(forName: "youtube")
        view.navigationDelegate = nil; view.uiDelegate = nil
        view.pauseAllMediaPlayback(completionHandler: nil)
        view.evaluateJavaScript("window.FoliaYouTube?.stop()", completionHandler: nil)
        view.stopLoading()
    }

    final class PlayerWebView: WKWebView {
        var viewportDidChange: (@MainActor () -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            viewportDidChange?()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            viewportDidChange?()
        }

        var hasVisibleViewport: Bool {
            guard let window, !isHidden, alpha > 0, bounds.width >= 200, bounds.height >= 200 else { return false }
            let frame = convert(bounds, to: window)
            let visible = frame.intersection(window.bounds)
            return !visible.isNull && visible.width * visible.height > frame.width * frame.height / 2
        }
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        var input: YouTubePlayerView
        var player: YouTubePlayback { input.player }
        weak var view: PlayerWebView?
        var session: UUID?
        var loaded = false
        var sentRevision: Int?
        private var retriedRevision: Int?
        var sentSeek: UUID?
        var pausedRevision: Int?
        #if DEBUG
        private var rejectedResumeFixture = false
        private var lastPrintedSnapshot: String?
        private let tracesPlayback = ProcessInfo.processInfo.arguments.contains("--youtube-device-playback-regression")
        #endif
        init(input: YouTubePlayerView) { self.input = input }

        func update() {
            guard let view, let video = player.current,
                  input.requestSession == player.session, input.requestRevision == player.playbackRevision else { return }
            if session != input.requestSession {
                guard player.visible, view.hasVisibleViewport else { return }
                session = input.requestSession; loaded = false; sentRevision = nil; pausedRevision = nil
                retriedRevision = nil
                #if DEBUG
                lastPrintedSnapshot = nil
                #endif
                // An unsettled user seek still needs a seekTo command and its own acknowledgment.
                let start = player.isSeeking ? 0 : player.position
                sentSeek = player.isSeeking ? nil : input.requestSeek
                let bundle = (Bundle.main.bundleIdentifier ?? "org.folia.community.ios").lowercased()
                let origin = "https://" + bundle
                view.loadHTMLString(Self.html(video: video.id, session: input.requestSession.uuidString,
                                              origin: origin, start: start, seek: sentSeek), baseURL: URL(string: origin))
                return
            }
            // WebKit pauses the actual media immediately, even before the IFrame API is ready.
            if sentRevision != nil, pausedRevision != input.requestRevision, !input.requestPlayback {
                let revision = input.requestRevision
                let pauseSession = session
                pausedRevision = revision
                view.pauseAllMediaPlayback { [weak self, weak view] in
                    guard let self, let view, self.view === view, session == pauseSession else { return }
                    // A slow WebKit pause must not land after a newer resume and leave it silent.
                    if revision != player.playbackRevision, input.requestPlayback { sentRevision = nil; update() }
                    reportMediaState()
                }
            }
            guard loaded else { return }
            if input.requestPlayback, !view.hasVisibleViewport || UIApplication.shared.applicationState != .active { return }
            if sentRevision != input.requestRevision {
                sendPlayback(in: view)
            }
            if let seek = input.requestSeek, sentSeek != seek, player.visible, view.hasVisibleViewport {
                sentSeek = seek
                view.callAsyncJavaScript("window.FoliaYouTube.seek(time, command)",
                    arguments: ["time": input.requestTime, "command": seek.uuidString], in: nil, in: .page) { [weak self, weak view] result in
                        guard case .failure = result, let self, let view, self.view === view,
                              player.session == session, sentSeek == seek else { return }
                        sentSeek = nil
                    }
            }
        }

        private func sendPlayback(in view: PlayerWebView) {
            let requestedSession = input.requestSession
            let revision = input.requestRevision
            let wants = input.requestPlayback
            sentRevision = revision
            var script = "window.FoliaYouTube.setPlayback(wants, revision)\nreturn true"
            #if DEBUG
            if tracesPlayback { NSLog("[SyllumeYouTube] send revision=\(revision) wants=\(wants)") }
            let rejectedForTest = wants && input.requestSeek != nil && !rejectedResumeFixture &&
                ProcessInfo.processInfo.arguments.contains("--youtube-reject-resume-fixture")
            if rejectedForTest {
                rejectedResumeFixture = true
                script = "throw new Error('Syllume test fixture: playback command was not delivered')"
            }
            #endif
            view.callAsyncJavaScript(script, arguments: ["wants": wants, "revision": revision], in: nil, in: .page) { [weak self, weak view] result in
                guard case .failure = result, let self, let view, self.view === view,
                      session == requestedSession, player.session == requestedSession,
                      player.playbackRevision == revision, sentRevision == revision, retriedRevision != revision else { return }
                // The document only asks for a fresh command while it is becoming visible.
                // Recover a failed later dispatch without resending an obsolete intent.
                retriedRevision = revision
                sentRevision = nil
                #if DEBUG
                if rejectedForTest { player.recordPlaybackDispatchRetry() }
                #endif
                update()
            }
        }

        private func reportMediaState() {
            #if DEBUG
            let session = input.requestSession, revision = input.requestRevision
            view?.requestMediaPlaybackState { [weak self] state in
                let label: String
                switch state { case .paused: label = "paused"; case .playing: label = "playing"; case .suspended: label = "suspended"; case .none: label = "none"; @unknown default: label = "unknown" }
                self?.player.recordMediaState(label, session: session, revision: revision)
            }
            #endif
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let view, message.webView === view, message.frameInfo.isMainFrame,
                  let body = message.body as? [String: Any], let session = body["session"] as? String,
                  session == self.session?.uuidString, session == player.session.uuidString,
                  let type = body["type"] as? String else { return }
            if type == "loaded" || type == "visible" {
                #if DEBUG
                if tracesPlayback { NSLog("[SyllumeYouTube] bridge \(type)") }
                #endif
                loaded = true
                if type == "visible" { sentRevision = nil }
                update()
                return
            }
            #if DEBUG
            if type == "fixture-media" {
                if tracesPlayback, let event = body["event"] as? String, let ready = body["readyState"] as? Int,
                   let network = body["networkState"] as? Int, let paused = body["paused"] as? Bool,
                   let time = body["time"] as? Double, let hidden = body["hidden"] as? Bool {
                    NSLog("[SyllumeYouTube] fixture \(event) ready=\(ready) network=\(network) paused=\(paused) time=\(time) hidden=\(hidden)")
                }
                return
            }
            #endif
            if type == "blocked" { player.autoplayBlocked(revision: body["commandRevision"] as? Int) }
            else if type == "error" {
                let code = body["code"] as? Int ?? -1
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--youtube-playback-fixture") {
                    print("YouTube playback fixture: \(body["reason"] as? String ?? "player readiness deadline") (\(code))")
                }
                #endif
                player.failed(code, session: session)
            }
            else if type == "snapshot", let data = try? JSONSerialization.data(withJSONObject: body),
                    let snapshot = try? JSONDecoder().decode(YouTubeSnapshot.self, from: data) {
                #if DEBUG
                if tracesPlayback {
                    let sample = "\(snapshot.commandRevision ?? -1)|\(snapshot.state)"
                    if sample != lastPrintedSnapshot {
                        lastPrintedSnapshot = sample
                        NSLog("[SyllumeYouTube] snapshot revision/state=\(sample) time=\(snapshot.time)")
                    }
                }
                #endif
                player.receive(snapshot)
                // A presentation transition can settle without another layout or SwiftUI update.
                if (input.requestPlayback && sentRevision != input.requestRevision) || sentSeek != input.requestSeek { update() }
            }
            input.onUpdate()
        }
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard webView === view, let session, session == player.session else { return }
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--youtube-playback-fixture") {
                print("YouTube playback fixture: WebKit content process terminated")
            }
            #endif
            player.failed(-1, session: session.uuidString)
            input.onUpdate()
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme ?? "") { UIApplication.shared.open(url) }
            return nil
        }

        private static let transportScript: String = {
            guard let url = Bundle.main.url(forResource: "player", withExtension: "js", subdirectory: "SyllumeYouTube"),
                  let script = try? String(contentsOf: url, encoding: .utf8) else { return "throw new Error('Player resource missing');" }
            return script
        }()

        private static var apiLoader: String {
            #if DEBUG
            let arguments = ProcessInfo.processInfo.arguments
            if arguments.contains("--youtube-playback-fixture"),
               let url = Bundle.main.url(forResource: "tide", withExtension: "m4a"), let data = try? Data(contentsOf: url) {
                let tracesPlayback = arguments.contains("--youtube-device-playback-regression")
                return """
                <script>
                window.YT={Player:class {
                  constructor(id,options){
                    this.o=options;this.a=new Audio();this.a.loop=true;this.a.preload='auto';
                    // Keep the video timeline while the repeating fixture starts at the beginning of its clip.
                    this.clockOffset=0;this.lastMediaTime=0;this.cued=false;
                    this.display=document.getElementById(id);this.display.textContent='本機播放測試';
                    if(\(tracesPlayback)) {
                      for(const event of ['loadedmetadata','canplay','waiting','stalled','playing','pause']) {
                        this.a.addEventListener(event,()=>this.trace(event));
                      }
                    }
                    this.a.addEventListener('error',()=>emit('error',{code:-1,reason:'audio fixture failed to load'}));
                    this.a.addEventListener('loadedmetadata',()=>options.events.onReady(),{once:true});
                    this.a.src='data:audio/mp4;base64,\(data.base64EncodedString())';
                  }
                  trace(event){
                    if(!\(tracesPlayback)) return;
                    emit('fixture-media',{event,readyState:this.a.readyState,networkState:this.a.networkState,
                      paused:this.a.paused,time:this.a.currentTime,hidden:document.hidden});
                  }
                  cueVideoById({startSeconds}){
                    this.clockOffset=startSeconds;this.lastMediaTime=0;this.cued=true;
                    this.display.textContent='本機待播位置 '+startSeconds.toFixed(3);
                    this.o.events.onStateChange({data:5});
                  }
                  playVideo(){
                    this.cued=false;
                    this.trace('play-request');
                    this.a.play().then(()=>this.o.events.onStateChange()).catch(error=>{
                      if(error.name==='AbortError') this.trace('play-aborted');
                      if(error.name==='NotAllowedError') this.o.events.onAutoplayBlocked();
                      else if(error.name!=='AbortError') emit('error',{code:-1,reason:'audio fixture play() failed'});
                    });
                  }
                  pauseVideo(){this.a.pause();this.o.events.onStateChange();}
                  getVideoData(){return {video_id:videoID,title:'本機播放測試',author:'Syllume'};}
                  getPlayerState(){return this.cued?5:(this.a.paused?2:(this.a.seeking || this.a.readyState<3?3:1));}
                  getCurrentTime(){
                    if(this.cued) return 0;
                    const time=this.a.currentTime;
                    // The short fixture clip repeats underneath a longer simulated video timeline.
                    if(this.lastMediaTime-time>this.a.duration/2) this.clockOffset+=this.a.duration;
                    this.lastMediaTime=time;
                    return this.clockOffset+time;
                  }
                  getDuration(){return {'6AR6Oc0-4NQ':236,'3NNhrqHZqlI':256,'z2tDtdHHAHg':188}[videoID] || (Number.isFinite(this.a.duration)?this.a.duration:30);}
                  seekTo(time){
                    this.cued=false;
                    const mediaTime=time % this.a.duration;
                    this.clockOffset=time-mediaTime;this.lastMediaTime=mediaTime;this.a.currentTime=mediaTime;
                  }
                  destroy(){this.a.pause();this.a.src='';}
                }};window.onYouTubeIframeAPIReady();
                </script>
                """
            }
            #endif
            return "<script src=\"https://www.youtube.com/iframe_api\" onerror=\"emit('error',{code:-1})\"></script>"
        }

        static func html(video: String, session: String, origin: String, start: Double, seek: UUID?) -> String {
            // The strings are validated identifiers, never free-form titles or lyrics.
            """
            <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
            <meta name="referrer" content="strict-origin-when-cross-origin">
            <style>html,body,#player{margin:0;width:100%;height:100%;background:#000;overflow:hidden}</style></head><body>
            <div id="player"></div><script>
            const session='\(session)',videoID='\(video)',origin='\(origin)',startSeconds=\(start),initialSeek='\(seek?.uuidString ?? "")';
            \(transportScript)
            </script>\(apiLoader)</body></html>
            """
        }
    }
}
