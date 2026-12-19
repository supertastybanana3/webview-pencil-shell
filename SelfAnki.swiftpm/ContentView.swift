import SwiftUI
import UIKit
import WebKit
import GameController
import AVFoundation

// カードの音声と読み上げを殻で鳴らす。「ほかの音と混ぜる」（.mixWithOthers）なので、裏で流している音楽などを止めずに上に重なる
// （WKWebView の中で鳴らすと WebKit がほかのアプリの再生を止めてしまう）。ページから {audio: play|speak|stop|pause|seek} が届く
final class AudioBridge: NSObject, AVAudioPlayerDelegate, AVSpeechSynthesizerDelegate {
    weak var webView: WKWebView?
    private var player: AVAudioPlayer?
    private let synth = AVSpeechSynthesizer()
    private var token = 0
    override init() { super.init(); synth.delegate = self }
    private func session() {
        let s = AVAudioSession.sharedInstance()
        try? s.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? s.setActive(true)
    }
    func handle(_ d: [String: Any]) {
        switch d["audio"] as? String {
        case "play":
            stop(); session(); token = d["id"] as? Int ?? 0
            guard let b = d["data"] as? String, let data = Data(base64Encoded: b), let p = try? AVAudioPlayer(data: data) else { finished(); return }
            p.delegate = self; player = p; p.play()
        case "speak":
            stop(); session(); token = d["id"] as? Int ?? 0
            let u = AVSpeechUtterance(string: d["text"] as? String ?? "")
            u.voice = AVSpeechSynthesisVoice(language: d["lang"] as? String ?? "ja-JP")
            synth.speak(u)
        case "stop": stop()
        case "pause":
            if let p = player { if p.isPlaying { p.pause() } else { p.play() } }
            else if synth.isSpeaking { if synth.isPaused { synth.continueSpeaking() } else { synth.pauseSpeaking(at: .immediate) } }
        case "seek":
            if let p = player { p.currentTime = max(0, min(p.duration, p.currentTime + (d["d"] as? Double ?? 0))) }
        default: break
        }
    }
    private func stop() {
        player?.stop(); player = nil
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }
    private func finished() {
        let id = token
        DispatchQueue.main.async { [weak self] in self?.webView?.evaluateJavaScript("window.onNative && window.onNative('audioEnded', \(id))", completionHandler: nil) }
    }
    func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully flag: Bool) { if p === player { finished() } }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) { finished() }
}

// 自作の暗記アプリの殻：中身（Web）を全画面で開く。Apple Pencil の書き込みは殻で描く（Ink.swift・0.8〜）。スクイーズでペン⇔消しゴム
// 中身のサイトと合言葉は、組み立てるときに AppConfig（Config.swift・Secret.swift）として入れる（リポジトリには置かない）。中身を直したら開き直すだけで最新になる
// ネットが無いときは中身の Service Worker が端末の控えを出す（WKAppBoundDomains に入れたドメインだけ Service Worker が動く）
let defaultURL = "https://\(AppConfig.host)/app/"
let appHost = AppConfig.host

struct ContentView: View {
    @State private var ready = false
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ready { WebShell().ignoresSafeArea() }
            else { ProgressView().tint(.white) }
        }
        // 起動と同時に WebView を作ると画面が出ないことがあった（試作 v1）ので、最初の描画のあとで作る
        .task { try? await Task.sleep(nanoseconds: 300_000_000); ready = true }
    }
}

// ハードウェアキーボードのキーを、iPad の日本語入力より先に受け取る（UIKeyCommand・システムより優先）。
// 日本語入力のままだと、ページで止めても数字やスペースが変換に回り、以後のキーが全部吸われていた（11/05〜06）。
// 文字を打つ欄にいる間（ページが typing を知らせる）は何も取らない＝ふつうに入力できる
final class KeyWebView: WKWebView {
    var typing = false
    var onKey: ((String, UIKeyModifierFlags) -> Void)?
    private lazy var commands: [UIKeyCommand] = {
        var list: [(String, UIKeyModifierFlags)] = []
        for k in [" ", "\r", "1", "2", "3", "4", "5", "6", "7", "u", "z", "r", "m", "i", "-", "=", "@", "*", UIKeyCommand.inputEscape] { list.append((k, [])) }
        for k in ["1", "2", "3", "4", "5", "6", "7"] { list.append((k, .control)) }
        list += [("z", .command), ("z", .control), ("i", [.control, .alternate]), ("1", .shift), (":", .shift), ("-", .shift), ("8", .shift)]
        list.append((UIKeyCommand.f5, []))
        return list.map { k, m in
            let c = UIKeyCommand(input: k, modifierFlags: m, action: #selector(handleKey(_:)))
            c.wantsPriorityOverSystemBehavior = true
            return c
        }
    }()
    override var keyCommands: [UIKeyCommand]? { typing ? super.keyCommands : (super.keyCommands ?? []) + commands }
    @objc func handleKey(_ c: UIKeyCommand) {
        var k = c.input ?? ""
        let m = c.modifierFlags
        if m.contains(.shift) { k = ["1": "!", ":": "*", "-": "=", "8": "*"][k] ?? k }   // 記号は日本語配列（! ＝ Shift+1・* ＝ Shift+:・= ＝ Shift+-）と英語配列（* ＝ Shift+8）
        if k == "\r" { k = "Enter" } else if k == UIKeyCommand.inputEscape { k = "Escape" } else if k == UIKeyCommand.f5 { k = "F5" }
        onKey?(k, m)
    }
}

struct WebShell: UIViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    // ページの描き直し（requestAnimationFrame）を 120 コマに。WebKit は既定で 60 コマに抑えていて、紙を指で動かす・つまむのが
    // ネイティブの拡大（120 コマ）よりぎこちなかった（12/19 本人「拡大縮小もあまりヌルヌルしない」）。Safari の機能フラグ
    // 「Prefer Page Rendering Updates near 60fps」と同じ設定。公開の口が無いので、WKPreferences の非公開の口が有る版でだけ切る（無ければ何もしない）
    static func allow120fps(_ prefs: WKPreferences) {
        let key = "PreferPageRenderingUpdatesNear60FPSEnabled"
        let cls: AnyObject = WKPreferences.self
        typealias SetFn = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        for (list, setter) in [("_features", "_setEnabled:forFeature:"), ("_internalDebugFeatures", "_setEnabled:forInternalDebugFeature:"), ("_experimentalFeatures", "_setEnabled:forExperimentalFeature:")] {
            let ls = NSSelectorFromString(list), ss = NSSelectorFromString(setter), ks = NSSelectorFromString("key")
            guard cls.responds(to: ls), prefs.responds(to: ss),
                  let arr = cls.perform(ls)?.takeUnretainedValue() as? [NSObject] else { continue }
            for f in arr where f.responds(to: ks) && (f.perform(ks)?.takeUnretainedValue() as? String) == key {
                unsafeBitCast(prefs.method(for: ss), to: SetFn.self)(prefs, ss, false, f)
                return
            }
        }
    }

    func makeUIView(context: Context) -> UIView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []   // 音声の自動再生
        cfg.websiteDataStore = .default()                    // 端末に残す保存（IndexedDB・localStorage・Service Worker）
        cfg.limitsNavigationsToAppBoundDomains = true        // これが無いと WKWebView では Service Worker が動かない
        cfg.userContentController.add(context.coordinator, name: "sa")   // ページ → 殻（文字を打つ欄に入った・出た）
        Self.allow120fps(cfg.preferences)
        let wv = KeyWebView(frame: .zero, configuration: cfg)
        wv.isInspectable = true   // Mac の Safari から中身を調べられるように（iPad の設定で Web インスペクタを入れたときだけ）
        wv.onKey = { [weak coord = context.coordinator] k, m in coord?.sendKey(k, m) }
        wv.isOpaque = false
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.contentInsetAdjustmentBehavior = .never  // 画面の端は中身の env(safe-area-inset-*) で調整
        wv.scrollView.bounces = false
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator   // 中身の alert / confirm を iPad の小窓で出す（無いと何も出ない）
        let pi = UIPencilInteraction()
        pi.delegate = context.coordinator
        wv.addInteraction(pi)
        context.coordinator.webView = wv
        context.coordinator.ink.sendJS = { [weak wv] js in wv?.evaluateJavaScript(js, completionHandler: nil) }
        // 書き込みの受け口は WKWebView の外側（入れ物）に付ける。WKWebView の中に付けたジェスチャは、ページの JS がタッチを
        // preventDefault すると WebKit に止められる（0.8 の最初の版で書き始めしか出なかった）
        let host = UIView(frame: .zero)
        host.backgroundColor = .black
        wv.frame = host.bounds
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(wv)
        context.coordinator.ink.attach(wv, container: host)
        context.coordinator.watchKeyboard()
        context.coordinator.load()
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIPencilInteractionDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let audio = AudioBridge()
        let ink = InkController()
        func userContentController(_ uc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let d = message.body as? [String: Any] else { return }
            if let t = d["typing"] as? Bool { (webView as? KeyWebView)?.typing = t }
            if d["audio"] != nil { audio.webView = webView; audio.handle(d) }
            if d["ink"] != nil { ink.handle(d) }
        }
        func sendKey(_ k: String, _ m: UIKeyModifierFlags) {
            let js = "window.onNative && window.onNative('key', {key: \(jsString(k)), ctrl: \(m.contains(.control)), meta: \(m.contains(.command)), alt: \(m.contains(.alternate)), shift: \(m.contains(.shift))})"
            webView?.evaluateJavaScript(js, completionHandler: nil)
        }
        private func jsString(_ s: String) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
            return String(String(data: d, encoding: .utf8)!.dropFirst().dropLast())
        }
        weak var webView: WKWebView?

        // 合言葉のクッキーを置いてから開く（/login を通さないので、ネットが無くても開ける）
        func load() {
            let s = UserDefaults.standard.string(forKey: "url") ?? defaultURL
            guard let u = URL(string: s), let wv = webView else { return }
            let props: [HTTPCookiePropertyKey: Any] = [.domain: appHost, .path: "/", .name: "sa", .value: SelfAnkiSecret.token,
                                                        .secure: "TRUE", .expires: Date(timeIntervalSinceNow: 390 * 86400)]
            if let c = HTTPCookie(properties: props) {
                wv.configuration.websiteDataStore.httpCookieStore.setCookie(c) { wv.load(URLRequest(url: u)) }
            } else { wv.load(URLRequest(url: u)) }
        }
        private func send(_ kind: String) {
            webView?.evaluateJavaScript("window.onNative && window.onNative('\(kind)')", completionHandler: nil)
        }
        // スクイーズ（Pencil Pro）: ペン⇔消しゴム。iPad の設定が「なし」「ショートカット」なら何もしない。
        // 中身が殻で描いているときは、握った瞬間（.began）に殻の中で切り替える（離すのを待たない・ページへ往復しない）。
        // 握りが取り消されたら（.cancelled）元に戻す。古い中身には今までどおり握り終えたときに 'squeeze' を渡す
        // カードを出していないとき（一覧・設定など）は何もしない。握ったあとにペン先が触れていたら、取り消しが来ても戻さない
        // （握ったまま画面に当てたときに取り消し扱いになると、消しゴムのはずが書けてしまうため）
        private var squeezeFlipped = false
        private var squeezeContact = 0
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
            let pref = UIPencilInteraction.preferredSqueezeAction
            if pref == .ignore || pref == .runSystemShortcut { return }
            guard ink.ready else { if squeeze.phase == .ended { send("squeeze") }; return }
            switch squeeze.phase {
            case .began:
                squeezeFlipped = false
                guard ink.on else { return }
                ink.toggleEraser(at: squeeze.hoverPose?.location); squeezeFlipped = true; squeezeContact = ink.contactCount
            case .ended:
                if !squeezeFlipped && ink.on { ink.toggleEraser(at: squeeze.hoverPose?.location) }   // .began が来なかったとき
                squeezeFlipped = false
            case .cancelled:
                if squeezeFlipped && ink.contactCount == squeezeContact { ink.toggleEraser(at: nil) }
                squeezeFlipped = false
            default: break
            }
        }
        // ダブルタップは何もしない（誤作動が多いので割り当てない）
        func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {}
        // ハードウェアキーボード（Bluetooth・Magic Keyboard など）のつなぎ／外しを中身へ知らせる（1＝つながっている）。
        // 中身はつながったらキーボードモードを ON にする（⌨ で手で切れる）
        private var observers: [NSObjectProtocol] = []
        func watchKeyboard() {
            let nc = NotificationCenter.default
            for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect, UIApplication.didBecomeActiveNotification] {
                observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.sendKeyboard(); self?.takeKeys() }
                })
            }
        }
        func sendKeyboard() {
            let on = GCKeyboard.coalesced != nil
            webView?.evaluateJavaScript("window.onNative && window.onNative('kbd', \(on ? 1 : 0))", completionHandler: nil)
        }
        // ハードウェアキーボードのキーは、入力を受け取る相手（ファーストレスポンダ）にしか届かない。Safari と違って自作の殻では
        // 誰も指定しないので、キーがページに届かなかった（0.4 まで）。開いたとき・前面に戻ったとき・キーボードをつないだとき・小窓を閉じたときに受け取り役にする
        func takeKeys() {
            guard let wv = webView, wv.window != nil else { return }
            var ok = wv.isFirstResponder
            if !ok { ok = wv.becomeFirstResponder() }
            wv.evaluateJavaScript("window.onNative && window.onNative('fr', \(ok ? 1 : 0))", completionHandler: nil)   // 受け取り役になれたか（確かめる用）
        }
        // 新しいページに決まったら（開き直し・更新）、書き込みは中身がまた hello と言うまで止める（読み込みが取りやめになった場合は今のまま）
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { ink.reset(); squeezeFlipped = false }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("window.onNative && window.onNative('caps', {audio: true, keys: true})", completionHandler: nil)   // 殻が音声とキーを受け持てる
            sendKeyboard()
            takeKeys()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.takeKeys() }
        }
        private func topVC() -> UIViewController? {
            var vc = webView?.window?.rootViewController
            while let p = vc?.presentedViewController { vc = p }
            return vc
        }
        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let vc = topVC() else { completionHandler(); return }
            let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in completionHandler(); self?.takeKeys() })
            vc.present(ac, animated: true)
        }
        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let vc = topVC() else { completionHandler(false); return }
            let ac = UIAlertController(title: nil, message: message, preferredStyle: .alert)
            ac.addAction(UIAlertAction(title: "キャンセル", style: .cancel) { [weak self] _ in completionHandler(false); self?.takeKeys() })
            ac.addAction(UIAlertAction(title: "OK", style: .default) { [weak self] _ in completionHandler(true); self?.takeKeys() })
            vc.present(ac, animated: true)
        }
        // つながらないときは、理由と「もう一度」を出す
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let msg = error.localizedDescription.replacingOccurrences(of: "<", with: "&lt;")
            webView.loadHTMLString("""
            <html><head><meta name=viewport content='width=device-width,initial-scale=1'></head>
            <body style='background:#000;color:#eee;font:17px -apple-system;padding:60px 24px'>
            <h2>開けませんでした</h2><p>\(msg)</p><p>最初の1回だけはネットが要ります（そのあとはオフラインでも開けます）。</p>
            <p><a href='\(UserDefaults.standard.string(forKey: "url") ?? defaultURL)' style='color:#77ccff;font-size:20px'>もう一度</a></p></body></html>
            """, baseURL: nil)
        }
    }
}
