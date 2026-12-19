import UIKit
import UIKit.UIGestureRecognizerSubclass
import WebKit

// Apple Pencil の書き込みを殻（ネイティブ）で描く（0.8〜）。中身（Web）の app/pen.mjs と同じ決まりを Swift で持つ
// ・Pencil の 240Hz の点（coalesced）を全部拾い、先読み（predicted）を少しだけ足してペン先との遅れを詰める
// ・線は点の列（ベクター）のまま持ち、拡大・縮小のたびに描き直す（ぼやけない）。太さは一定（ボールペン・補正なし）
// ・消しゴムは線ごと。当たりは消しゴムが動いた線分と線の各区間の距離。丸の大きさは画面で一定
// ・描いて止める（0.5秒）と図形（InkShapes）。図形になったあとの一画戻すは、まず手描きの形に戻す。直線は離すまで終わりの点がついてくる
// ・囲って選択（GoodNotes の Circle to Select）: ペンのまま手描きで囲み、離して、その囲みの線を長押し → 選択（図形の線は不可）
// ・投げ縄の道具: 囲んだ線を選ぶ。選んだものは Pencil か指でつかんで動かす。ページの「削除」で消す
// ・一画戻す／先に進む: 書いた・消した・動かした・全部消した・囲って選択 の前の状態を積む（200回）
// 中身とのやり取り: ページ → 殻 {ink: hello | zone | tool | style | clear | undo | redo | image | delsel | loopsel}、殻 → ページ onNative('ink', {...})
// 位置はページの CSS px で持ち、カードの枠（zone）の左上を原点にする

struct InkStroke {
    var id: Int
    var pts: [CGPoint]
    var color: UIColor
    var width: CGFloat
    var box: CGRect
    var shape: String?
    var hex = ""          // 色（ページから届いた hex のまま。書き出し用）
    var t0: Double = 0    // 書き始めの時刻（ミリ秒）
    var dur: Double = 0   // 書いていた長さ（ミリ秒）
}

final class InkOverlay: UIView {
    var onLayout: (() -> Void)?
    override func layoutSubviews() { super.layoutSubviews(); onLayout?() }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
}

// Pencil の触れ始めから離すまでを1本として受け取る。指は、選んだものをつかむときだけ受け取る（ほかはページへ）
final class InkGesture: UIGestureRecognizer {
    weak var ink: InkController?
    private var tracked: UITouch?
    private var active = false
    init(ink: InkController) { self.ink = ink; super.init(target: nil, action: nil) }
    // 手のひらが先に触れてページのスクロールなどが始まっていても、Pencil の線を負けさせない
    override func canBePrevented(by preventing: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if tracked != nil { for t in touches { ignore(t, for: event) }; return }
        guard let t = touches.first else { return }
        for o in touches where o !== t { ignore(o, for: event) }
        tracked = t
        state = .began
        guard state == .began else { tracked = nil; return }
        active = true
        ink?.began(t, event)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard active, let t = tracked, touches.contains(t) else { return }
        ink?.moved(t, event)
        state = .changed
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        guard active, let t = tracked, touches.contains(t) else { return }
        active = false
        ink?.ended(t, event, cancelled: false)
        state = .ended
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        guard active, let t = tracked, touches.contains(t) else { return }
        active = false
        ink?.ended(t, event, cancelled: true)
        state = .cancelled
    }
    // 終わりを知らせずに外された（ほかのジェスチャに負けた等）ときも、書きかけを片付ける
    override func reset() {
        if active { ink?.abortTouch() }
        active = false; tracked = nil
        super.reset()
    }
}

@MainActor
final class InkController: NSObject, UIGestureRecognizerDelegate {
    enum Mode { case none, draw, erase, lasso, drag, pressed }
    var sendJS: ((String) -> Void)?
    private weak var webView: WKWebView?
    private let overlay = InkOverlay()
    private let box = CALayer()            // 画面に見えている範囲のカードの枠（はみ出た分・ページの部品の下は描かない）
    private let content = CALayer()        // カードの枠そのもの（box の中で位置を合わせる）
    private let boxMask = CAShapeLayer()
    private var layers: [CAShapeLayer] = []
    private let liveLayer = CAShapeLayer()
    private let lassoLayer = CAShapeLayer()
    private let selLayer = CAShapeLayer()
    private let ring = CAShapeLayer()
    private(set) var ready = false
    private(set) var on = false
    private var zone = CGRect.zero
    private var holes: [CGRect] = []
    private(set) var tool = "pen"
    private var prevTool = "pen"
    private var color = UIColor.black
    private var colorHex = "#000000"
    private var width: CGFloat = 2
    private var strokes: [InkStroke] = []
    private var nextId = 1
    private var undoStack: [[InkStroke]] = []
    private var redoStack: [[InkStroke]] = []
    private var mode = Mode.none
    private var suppress = false           // 触れている途中で全部消した・戻した等 → 離すまで何もしない
    private var live: [CGPoint] = []
    private var liveRaw: [CGPoint] = []
    private var liveShape: String?
    // 図形になったあと、離すまでペン先で大きさ・向きを変える（GoodNotes の「描いて止める」）。base＝図形になった時の形、pivot＝軸、v0＝軸からペン先へ（画面で 4pt 離れるまでは nil）
    private var shapeHold: (base: [CGPoint], pivot: CGPoint, rot: Bool, v0: CGVector?)?
    // Pencil（または選択をつかんだ指）が触れている間に紙のカードから届いた位置。書いている間は線を動かさず、離したときに合わせる
    private var touching = false
    private var heldScroll: (p: CGPoint, k: CGFloat)?
    private var liveColor = UIColor.black
    private var liveHex = "#000000"
    private var liveT0: Double = 0
    private var liveWidth: CGFloat = 2
    private var lassoPts: [CGPoint] = []
    private var selIds = Set<Int>()
    private var selBox: CGRect?
    // 囲んだ形（投げ縄・囲みの線の、見えている線の点）。選択はこの形を点線で出し、内側と輪郭の近くでつかめる（GoodNotes と同じ。前は線を包む長方形）
    private var selOutline: [CGPoint] = []
    private var dragLast = CGPoint.zero
    private var dragFrom = CGPoint.zero
    private var pressedAt: CGPoint?   // 囲みの長押しで選択に変えた点（離すまで。そのまま動かせば移動）
    private var erasedThisTouch = false
    private var lastEraser: CGPoint?
    private var holdWork: DispatchWorkItem?
    private var holdAnchor: CGPoint?
    private var pressWork: DispatchWorkItem?
    private var pressAnchor: CGPoint?
    // 囲みの長押しの間の見せ方（iPad の GoodNotes と同じ。本人 12/19 のスクショ）: 押して pressVisSecs 動かなければ、囲みの線を太い青の線に替え、
    // 押した所から点線を両側へ伸ばす（まだ点線になっていない所は青い線のまま）。伸びきると選択。押した所の点（ペン先の跡）は選択に変わるまで見せる
    private var pressVisWork: DispatchWorkItem?
    private let sweepLayer = CAShapeLayer(), loopHL = CAShapeLayer()
    private weak var sweepLoop: CAShapeLayer?
    private var near = false
    private var nearSent: CFTimeInterval = 0
    // カードの中のスクロール（iframe の文書の scrollLeft/Top。ページが知らせてくる）。線はカードの文書の座標で持ち、スクロールに付いて動く。
    // 前は枠（zone）の座標で持っていて、裏面のような長いカードをスクロールすると、カードの中身だけ動いて書き込みが置いていかれた（本人 12/14）
    private var cardScroll = CGPoint.zero
    // カードの中の拡大率（紙のカード: 紙を GoodNotes のように拡大縮小する。線は紙の座標で持ち、ここに付いて大きさも変わる。ふつうのカードは 1）
    // 紙の点 P は、枠の中で P × cardK − cardScroll に見える。回しても・つまんでも、線は紙と一緒に動く（12/19 本人「PDF への書き込みと違う」）
    private var cardK: CGFloat = 1
    private var zoomUntil: CFTimeInterval = 0   // 紙をつまんで拡大率が変わっている最中（この時刻まで。線は作り直さず、層ごと拡大する）
    private var scaleWork: DispatchWorkItem?
    private var ringSeen: CFTimeInterval = 0   // 消しゴムの丸を最後に出した（浮かせた Pencil の動き・消している点が届いた）時刻
    private var ringWatch: DispatchWorkItem?
    private var deselTap = false           // 選択の外に触れて選択を外した（そのまま離せば点を残さない）
    private(set) var contactCount = 0      // Pencil が触れた回数（スクイーズの取り消しで戻してよいかの判断に使う）
    private var obs: [NSKeyValueObservation] = []
    private var lastScale: CGFloat = 0
    private var maskKey = ""
    private var link: CADisplayLink?
    private var linkUntil: CFTimeInterval = 0
    private let eraserR: CGFloat = 14       // 画面での半径（pt）
    private let holdSecs = 0.5, holdMove: CGFloat = 3, pressSecs = 0.45, pressVisSecs = 0.1, pressMove: CGFloat = 4
    private var diagLeft = 12, diagMoves = 0, diagStart: CFTimeInterval = 0
    private func diag(_ ev: String, _ extra: [String: Any] = [:]) {
        guard diagLeft > 0 else { return }
        diagLeft -= 1
        var o: [String: Any] = ["ev": ev, "moves": diagMoves, "ms": Int((CACurrentMediaTime() - diagStart) * 1000), "mode": "\(mode)", "pts": live.count, "sup": suppress, "tool": tool]
        for (k, v) in extra { o[k] = v }
        send(["diag": o])
    }

    func attach(_ wv: WKWebView, container: UIView) {
        webView = wv
        let scale = wv.traitCollection.displayScale > 0 ? wv.traitCollection.displayScale : 2
        overlay.frame = container.bounds
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = .clear
        overlay.onLayout = { [weak self] in self?.relayout() }
        container.addSubview(overlay)
        for l in [box, content, boxMask, liveLayer, lassoLayer, selLayer, ring] as [CALayer] { l.contentsScale = scale; l.rasterizationScale = scale }
        box.masksToBounds = true
        box.mask = boxMask
        box.isHidden = true
        overlay.layer.addSublayer(box)
        content.anchorPoint = .zero   // つまんでいる間の拡大（content.transform）の原点を紙の左上に
        box.addSublayer(content)
        style(liveLayer)
        content.addSublayer(liveLayer)
        loopHL.fillColor = nil; loopHL.lineWidth = 4.6; loopHL.lineCap = .round; loopHL.lineJoin = .round
        loopHL.strokeColor = UIColor(red: 63 / 255, green: 121 / 255, blue: 184 / 255, alpha: 1).cgColor
        for l in [lassoLayer, selLayer, sweepLayer] {
            l.fillColor = nil   // 投げ縄は塗らない。青の破線（画面で幅 2.4・7.5 引いて 4 空ける）。iPad の GoodNotes と同じ（本人 12/19 のスクショで測った）
            l.strokeColor = UIColor(red: 48 / 255, green: 112 / 255, blue: 198 / 255, alpha: 1).cgColor
            l.lineWidth = 2.4; l.lineDashPattern = [7.5, 4]
            content.addSublayer(l)
        }
        content.insertSublayer(loopHL, below: liveLayer); content.insertSublayer(sweepLayer, below: liveLayer)   // 押した所の点が上に来るように
        ring.fillColor = UIColor(white: 0.5, alpha: 0.12).cgColor
        ring.strokeColor = UIColor(white: 0.55, alpha: 0.95).cgColor
        ring.lineWidth = 1
        ring.isHidden = true
        overlay.layer.addSublayer(ring)

        let g = InkGesture(ink: self)
        g.delegate = self
        g.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue), NSNumber(value: UITouch.TouchType.direct.rawValue)]
        g.cancelsTouchesInView = true
        g.delaysTouchesBegan = true      // 受け取った Pencil の触れはページに渡さない（すぐ .began になるので遅れはない）
        g.delaysTouchesEnded = false
        container.addGestureRecognizer(g)
        let h = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
        h.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]   // トラックパッドのポインタは数えない
        h.delegate = self
        container.addGestureRecognizer(h)

        let sv = wv.scrollView
        obs = [
            sv.observe(\.contentOffset) { [weak self] _, _ in MainActor.assumeIsolated { self?.kick() } },
            sv.observe(\.contentSize) { [weak self] _, _ in MainActor.assumeIsolated { self?.kick() } },
            sv.observe(\.zoomScale) { [weak self] _, _ in MainActor.assumeIsolated { self?.kick() } },
        ]
    }

    // 拡大・スクロールの動きについていく: 何か動いたら、少しのあいだ毎フレーム位置を合わせる（拡大の跳ね返りなど KVO が来ない動きも拾う）
    private func kick() {
        relayout()
        linkUntil = CACurrentMediaTime() + 0.6
        if link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)   // 120Hz の iPad で線がページに 1 コマ遅れない
            l.add(to: .main, forMode: .common); link = l
        }
    }
    @objc private func tick() {
        relayout()
        // 拡大縮小の跳ね返り・スクロールの惰性など、動きが続いている間は止めない
        let sv = webView?.scrollView
        let moving = sv.map { $0.isZooming || $0.isZoomBouncing || $0.isDragging || $0.isDecelerating } ?? false
        let animating = contentView().map { !($0.layer.animationKeys() ?? []).isEmpty || !(($0.superview?.layer.animationKeys()) ?? []).isEmpty } ?? false
        if moving || animating { linkUntil = max(linkUntil, CACurrentMediaTime() + 0.2) }
        if CACurrentMediaTime() > linkUntil { link?.invalidate(); link = nil }
    }
    private func contentView() -> UIView? {
        webView?.scrollView.subviews.first(where: { NSStringFromClass(type(of: $0)).contains("WKContentView") })
    }

    // ---- 線の座標（カードの文書・紙）⇔ 画面（overlay）: 画面 = o + 線の座標 × s ----
    // wo・ws はアプリのページ（WKWebView の中身）⇔ 画面。o・s はそこに枠の位置・カードの中のスクロール・拡大率（cardK）を足したもの
    struct Map { var o: CGPoint; var s: CGFloat; var wo: CGPoint; var ws: CGFloat }
    // 画面に今見えている位置（presentation layer）で測る。拡大縮小の跳ね返りなどのアニメーション中は、ふつうの位置（行き先）と
    // 見えている位置が違い、書き込みだけ先に行き先へ飛んで背景とずれていた（本人 12/14「稀に背景と独立に動く」）
    private func mapping() -> Map? {
        guard let wv = webView else { return nil }
        let sv = wv.scrollView
        let ol = overlay.layer.presentation() ?? overlay.layer
        var web: (o: CGPoint, s: CGFloat)?
        if let cv = contentView() {
            let cl = cv.layer.presentation() ?? cv.layer
            let o = cl.convert(CGPoint.zero, to: ol), a = cl.convert(CGPoint(x: 1000, y: 0), to: ol)
            let s = (a.x - o.x) / 1000
            if s > 0.01 { web = (o, s) }
        }
        if web == nil { let sl = sv.layer.presentation() ?? sv.layer; web = (sl.convert(CGPoint.zero, to: ol), max(sv.zoomScale, 0.01)) }
        let wo = web!.o, ws = web!.s
        return Map(o: CGPoint(x: wo.x + (zone.minX - cardScroll.x) * ws, y: wo.y + (zone.minY - cardScroll.y) * ws), s: ws * cardK, wo: wo, ws: ws)
    }
    private func local(_ q: CGPoint, _ m: Map) -> CGPoint {
        CGPoint(x: (q.x - m.o.x) / m.s, y: (q.y - m.o.y) / m.s)
    }
    private func inZone(_ p: CGPoint) -> Bool {
        let g = CGPoint(x: p.x * cardK - cardScroll.x + zone.minX, y: p.y * cardK - cardScroll.y + zone.minY)
        return zone.contains(g) && !holes.contains { $0.contains(g) }
    }
    private var scale: CGFloat { max(lastScale, 0.01) }

    // ---- 描く ----
    private func style(_ l: CAShapeLayer) {
        l.fillColor = nil; l.lineCap = .round; l.lineJoin = .round
        l.contentsScale = overlay.layer.contentsScale
    }
    // 点を中点でつなぐ2次曲線（ページの pen.mjs と同じ形）
    static func path(_ pts: [CGPoint], _ s: CGFloat) -> CGPath {
        let p = CGMutablePath()
        guard let f = pts.first else { return p }
        func sc(_ q: CGPoint) -> CGPoint { CGPoint(x: q.x * s, y: q.y * s) }
        p.move(to: sc(f))
        if pts.count < 3 { p.addLine(to: sc(pts.last!)); return p }
        for i in 1..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            p.addQuadCurve(to: sc(CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)), control: sc(a))
        }
        p.addLine(to: sc(pts.last!))
        return p
    }
    private func paint(_ l: CAShapeLayer, _ st: InkStroke, _ s: CGFloat) {
        l.path = Self.path(st.pts, s)
        l.strokeColor = st.color.cgColor
        l.lineWidth = st.width * s
        l.shadowOpacity = 0   // 選んだ線に光彩は付けない（GoodNotes は線の見た目を変えず、囲みの破線だけを出す）
    }
    private func newLayer(_ st: InkStroke) -> CAShapeLayer {
        let l = CAShapeLayer(); style(l); paint(l, st, scale); content.insertSublayer(l, below: liveLayer); return l
    }
    // 線の並びが大きく変わったとき（戻した・進んだ・全部消した）は作り直す
    private func syncLayers() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in layers { l.removeFromSuperlayer() }
        layers = strokes.map { newLayer($0) }
        paintSel()
        CATransaction.commit()
    }
    func relayout() {
        guard let m = mapping() else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if overlay.superview?.subviews.last !== overlay { overlay.superview?.bringSubviewToFront(overlay) }
        let s = m.ws, show = ready && on
        box.isHidden = !show
        // 枠は画面に見えている所だけ（5倍に拡大しても、隠すための重ね合わせが画面より大きくならない）
        let zoneScreen = CGRect(x: m.wo.x + zone.minX * s, y: m.wo.y + zone.minY * s, width: zone.width * s, height: zone.height * s)
        let vis = zoneScreen.intersection(overlay.bounds)
        let visR = vis.isNull ? CGRect.zero : vis
        box.frame = visR
        // 線の座標の原点（紙の左上）＝枠の左上からスクロールを引いた所。transform を掛けている間は frame を書けないので bounds と position で置く
        content.bounds = CGRect(origin: .zero, size: zoneScreen.size)
        content.position = CGPoint(x: m.o.x - visR.minX, y: m.o.y - visR.minY)
        let key = "\(visR)|\(zoneScreen.origin)|\(s)|\(holes)"
        if key != maskKey {
            maskKey = key
            var path = CGPath(rect: CGRect(origin: .zero, size: visR.size), transform: nil)
            for h in holes {
                let r = CGRect(x: m.wo.x + h.minX * s - visR.minX, y: m.wo.y + h.minY * s - visR.minY, width: h.width * s, height: h.height * s)
                path = path.subtracting(CGPath(rect: r, transform: nil))
            }
            boxMask.path = path
        }
        if abs(m.s - lastScale) > 0.0001 {   // 線を描く倍率＝ページの拡大 × カードの中の拡大
            if (CACurrentMediaTime() < zoomUntil || webView?.scrollView.isZooming == true) && lastScale > 0 && mode == .none {   // ページそのものを指で拡大している間も同じ
                // 紙をつまんでいる最中（12/19 本人「拡大縮小もあまりヌルヌルしない」）: 毎コマ全部の線の形を作り直さず、層ごと拡大する。
                // 拡大率の知らせが 0.12 秒来なくなったら、その倍率で描き直す（くっきり）
                let r = m.s / lastScale
                content.transform = CATransform3DMakeScale(r, r, 1)
                scaleWork?.cancel()
                let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.relayout() } }
                scaleWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: w)
            } else {
                scaleWork?.cancel(); scaleWork = nil
                lastScale = m.s
                content.transform = CATransform3DIdentity
                for (l, st) in zip(layers, strokes) { paint(l, st, m.s) }
                drawLive([]); drawLasso(); paintSel()
            }
        } else if !CATransform3DIsIdentity(content.transform) {
            scaleWork?.cancel(); scaleWork = nil
            content.transform = CATransform3DIdentity
        }
        if !show { ring.isHidden = true }
        CATransaction.commit()
    }
    private func drawLive(_ predicted: [CGPoint]) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if live.isEmpty { liveLayer.path = nil }
        else { paint(liveLayer, InkStroke(id: 0, pts: live + predicted, color: liveColor, width: liveWidth, box: .zero, shape: nil), scale) }
        CATransaction.commit()
    }
    private func drawLasso() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if lassoPts.count < 2 { lassoLayer.path = nil }
        else { lassoLayer.path = Self.path(lassoPts, scale) }   // 描いている間は閉じない
        CATransaction.commit()
    }
    private func paintSel() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if !selOutline.isEmpty, selBox != nil {
            let s = scale, p = CGMutablePath()
            p.addLines(between: selOutline.map { CGPoint(x: $0.x * s, y: $0.y * s) }); p.closeSubpath(); selLayer.path = p
        } else if let b = selBox { let s = scale, m: CGFloat = 6; selLayer.path = CGPath(rect: CGRect(x: (b.minX - m) * s, y: (b.minY - m) * s, width: (b.width + 2 * m) * s, height: (b.height + 2 * m) * s), transform: nil) }
        else { selLayer.path = nil }
        CATransaction.commit()
    }
    private func showRing(at q: CGPoint?, _ m: Map?) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let q, let m, tool == "eraser", ready, on, inZone(local(q, m)) {
            let r = eraserR
            ring.path = CGPath(ellipseIn: CGRect(x: q.x - r, y: q.y - r, width: 2 * r, height: 2 * r), transform: nil)
            ring.isHidden = false
            ringSeen = CACurrentMediaTime(); armRingWatch()
        } else { ring.isHidden = true }
        CATransaction.commit()
    }
    // Pencil が離れたのに「離れた」の知らせが来ないことがある（丸が前の位置に残っていた。本人 12/14）→ 動きが 0.6 秒届かなければ消す
    private func armRingWatch() {
        ringWatch?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated {
            guard let self, !self.ring.isHidden, self.mode != .erase else { return }
            if CACurrentMediaTime() - self.ringSeen >= 0.6 { self.showRing(at: nil, nil) } else { self.armRingWatch() }
        } }
        ringWatch = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: w)
    }

    // ---- 入力 ----
    func accepts(_ t: UITouch) -> Bool {
        guard ready, on, let m = mapping() else { return false }
        let p = local(t.preciseLocation(in: overlay), m)
        if t.type == .direct {   // 指: 選んだものの上だけ
            return selGrab(p, m.s) && inZone(p)
        }
        return inZone(p)
    }
    private func points(_ ts: [UITouch], _ m: Map) -> [CGPoint] { ts.map { local($0.preciseLocation(in: overlay), m) } }
    // 先読みは先頭2点まで、最後の本当の点から画面で 12pt 以内だけ（漢字の折れで先走って戻るチラつきを抑える）
    private func predicted(_ t: UITouch, _ e: UIEvent, _ m: Map) -> [CGPoint] {
        guard let last = live.last else { return [] }
        return points(Array((e.predictedTouches(for: t) ?? []).prefix(2)), m).filter { hypot($0.x - last.x, $0.y - last.y) * m.s <= 12 }
    }
    func began(_ t: UITouch, _ e: UIEvent) {
        touching = true; heldScroll = nil
        send(["down": 1, "x": Double(cardScroll.x), "y": Double(cardScroll.y), "k": Double(cardK)])   // 紙のカードは滑り・戻りを止めて、この位置に合わせる
        diagMoves = 0; diagStart = CACurrentMediaTime()
        if t.type == .pencil { contactCount += 1 }
        suppress = false
        guard let m = mapping() else { suppress = true; return }
        if abs(m.s - lastScale) > 0.0001 || !CATransform3DIsIdentity(content.transform) { zoomUntil = 0; relayout() }   // つまんだ直後に書き始めた: その倍率で描き直してから
        let pts = points(e.coalescedTouches(for: t) ?? [t], m)
        guard let p0 = pts.last else { suppress = true; return }
        if selBox != nil {
            if selGrab(p0, m.s) { startDrag(p0); return }
            if t.type == .direct { suppress = true; return }
            clearSel(); deselTap = true
        } else { deselTap = false }
        if t.type == .direct { suppress = true; return }
        switch tool {
        case "eraser":
            mode = .erase; erasedThisTouch = false; lastEraser = nil
            eraseAlong(pts, m.s); showRing(at: t.preciseLocation(in: overlay), m)
        case "lasso":
            mode = .lasso; lassoPts = pts; drawLasso()
        default:
            mode = .draw; live = []; liveRaw = []; liveShape = nil; liveColor = color; liveHex = colorHex; liveWidth = width
            liveT0 = Date().timeIntervalSince1970 * 1000
            add(pts, m.s); drawLive(predicted(t, e, m))
            holdAnchor = nil; armHold(p0, m.s)
            armPress(p0, m.s)
        }
    }
    func moved(_ t: UITouch, _ e: UIEvent) {
        diagMoves += 1
        if suppress { return }
        guard let m = mapping() else { return }
        let pts = points(e.coalescedTouches(for: t) ?? [t], m)
        guard let p = pts.last else { return }
        switch mode {
        case .drag: moveDrag(p)
        case .erase: eraseAlong(pts, m.s); showRing(at: t.preciseLocation(in: overlay), m)
        case .lasso: lassoPts += pts; drawLasso()
        case .draw:
            if let a = pressAnchor, hypot(p.x - a.x, p.y - a.y) * m.s >= pressMove { cancelPress() }
            if let shape = liveShape {   // 図形になったあと: 直線は終わりの点がペン先についてくる。ほかは軸の周りで大きさ・向きが変わる
                if shape == "line", live.count == 2 { live[1] = InkShapes.snapLine(live[0], p); drawLive([]) }
                else { shapeHoldMove(p, m.s) }
                return
            }
            add(pts, m.s); drawLive(predicted(t, e, m)); armHold(p, m.s)
        case .pressed:   // 長押しで選択に変えたあと、そのまま 6pt 以上動かしたら移動に入る（変えたときのペン先の小さな揺れでは動かさない）
            if let a = pressedAt, selBox != nil, hypot(p.x - a.x, p.y - a.y) * m.s >= 6 { pressedAt = nil; startDrag(a); moveDrag(p) }
        case .none: break
        }
    }
    func ended(_ t: UITouch, _ e: UIEvent, cancelled: Bool) {
        diag(cancelled ? "cancelled" : "ended")
        defer { send(["up": 1]); mode = .none; suppress = false; touching = false; applyHeldScroll() }
        holdWork?.cancel(); holdWork = nil; holdAnchor = nil
        cancelPress()
        if suppress { live = []; drawLive([]); lassoPts = []; drawLasso(); return }
        pressedAt = nil
        switch mode {
        case .drag: if cancelled { cancelDrag() } else { endDrag() }
        case .erase:
            if !cancelled, let m = mapping() { eraseAlong(points(e.coalescedTouches(for: t) ?? [t], m), m.s) }
            lastEraser = nil; showRing(at: nil, nil)
            if erasedThisTouch { sendCount() }
        case .lasso:
            if !cancelled, let m = mapping() { lassoPts += points(e.coalescedTouches(for: t) ?? [t], m) }
            let poly = lassoPts; lassoPts = []; drawLasso()
            if !cancelled { setSel(lassoPick(poly), outline: Self.curvePts(poly)) }
        case .draw:
            if !cancelled, liveShape == nil, let m = mapping() { add(points(e.coalescedTouches(for: t) ?? [t], m), m.s) }
            if deselTap, let f = live.first, live.allSatisfy({ hypot($0.x - f.x, $0.y - f.y) * scale < 4 }) { live = [] }   // 選択を外すためのタップは点を残さない
            deselTap = false
            if !live.isEmpty && !cancelled { commitLive() }
            live = []; liveRaw = []; liveShape = nil; shapeHold = nil; drawLive([])
        case .pressed, .none: break
        }
    }
    func abortTouch() {
        diag("abort")
        holdWork?.cancel(); holdWork = nil; holdAnchor = nil; cancelPress()
        if mode == .drag { cancelDrag() }   // 動かしている途中で切れた → 動かす前に戻す
        pressedAt = nil
        live = []; liveRaw = []; liveShape = nil; drawLive([]); lassoPts = []; drawLasso()
        lastEraser = nil; showRing(at: nil, nil)
        if mode == .erase && erasedThisTouch { sendCount() }
        mode = .none; suppress = false; shapeHold = nil
        send(["up": 1])
        touching = false; applyHeldScroll()
    }
    private func commitLive() {
        pushUndo()
        if liveShape != nil, !liveRaw.isEmpty {   // 一画戻すで、まず手描きの形に戻るように（手描きを置いた状態を1つはさむ）
            undoStack.append(strokes + [InkStroke(id: nextId, pts: liveRaw, color: liveColor, width: liveWidth, box: bounds(liveRaw), shape: nil, hex: liveHex, t0: liveT0)])
            nextId += 1
        }
        let st = InkStroke(id: nextId, pts: live, color: liveColor, width: liveWidth, box: bounds(live), shape: liveShape,
                           hex: liveHex, t0: liveT0, dur: Date().timeIntervalSince1970 * 1000 - liveT0)
        nextId += 1
        strokes.append(st)
        CATransaction.begin(); CATransaction.setDisableActions(true); layers.append(newLayer(st)); CATransaction.commit()
        sendCount()
    }
    private func add(_ pts: [CGPoint], _ s: CGFloat) {
        let min2 = pow(0.3 / max(s, 0.01), 2)
        for p in pts {
            if let q = live.last, (q.x - p.x) * (q.x - p.x) + (q.y - p.y) * (q.y - p.y) < min2 { continue }
            live.append(p)
        }
    }
    private func bounds(_ pts: [CGPoint]) -> CGRect {
        var r = CGRect.null
        for p in pts { r = r.union(CGRect(x: p.x, y: p.y, width: 0, height: 0)) }
        return r
    }
    private func pushUndo() {
        undoStack.append(strokes)
        if undoStack.count > 200 { undoStack.removeFirst(undoStack.count - 200) }
        redoStack = []
    }

    // ---- 描いて止める（図形）----
    private func armHold(_ p: CGPoint, _ s: CGFloat) {
        if let a = holdAnchor, hypot(p.x - a.x, p.y - a.y) * s < holdMove { return }
        holdWork?.cancel(); holdAnchor = p
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.holdFired() } }
        holdWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + holdSecs, execute: w)
    }
    private func holdFired() {
        holdWork = nil
        let s = scale   // 画面の上の大きさで判定する（拡大して書いた小さい図形も、画面で同じ大きさなら同じに認識する。12/15 本人「ペンを止めてるのに図形にならない」）
        guard mode == .draw, liveShape == nil, pressWork == nil,
              let r = InkShapes.recognize(live.map { CGPoint(x: $0.x * s, y: $0.y * s) }) else { return }
        liveRaw = live; live = r.pts.map { CGPoint(x: $0.x / s, y: $0.y / s) }; liveShape = r.kind; drawLive([])
        shapeHold = nil
        let b = bounds(live)
        if r.kind != "line", !b.isNull, !live.isEmpty {
            let open = r.kind == "arc" || r.kind == "parabola"
            shapeHold = (base: live, pivot: open ? live[0] : CGPoint(x: b.midX, y: b.midY), rot: r.kind != "circle", v0: nil)
            if let pen = liveRaw.last { shapeHoldMove(pen, s) }
        }
    }
    // 軸からペン先までの長さの比で拡大・縮小し、向きの差で回す（円は回さない。4° 未満は回さない）。毎回、図形になった時の形から計算し直す
    private func shapeHoldMove(_ p: CGPoint, _ s: CGFloat) {
        guard let h = shapeHold else { return }
        let v = CGVector(dx: p.x - h.pivot.x, dy: p.y - h.pivot.y), len = hypot(v.dx, v.dy)
        guard let v0 = h.v0 else { if len * s >= 4 { shapeHold?.v0 = v }; return }
        let k = max(0.05, len / max(hypot(v0.dx, v0.dy), 1e-6))
        var a = h.rot ? atan2(v0.dx * v.dy - v0.dy * v.dx, v0.dx * v.dx + v0.dy * v.dy) : 0
        if abs(a) < 4 * .pi / 180 { a = 0 }
        let ca = cos(a) * k, sa = sin(a) * k, c = h.pivot
        live = h.base.map { q in CGPoint(x: c.x + (q.x - c.x) * ca - (q.y - c.y) * sa, y: c.y + (q.x - c.x) * sa + (q.y - c.y) * ca) }
        drawLive([])
    }

    // ---- 囲って選択（手描きで閉じた囲みの線を長押し）----
    private func isLoop(_ s: InkStroke) -> Bool {
        if s.shape != nil || s.pts.count < 8 { return false }
        let size = max(s.box.width, s.box.height); if size * scale < 24 { return false }   // 画面の上で 24pt
        let a = s.pts[0], b = s.pts[s.pts.count - 1]
        return hypot(a.x - b.x, a.y - b.y) < 0.3 * size
    }
    private func loopAt(_ p: CGPoint, rScreen: CGFloat) -> (loopId: Int, inside: Set<Int>)? {
        let r = rScreen / scale
        for s in strokes.reversed() where isLoop(s) && hits(s, p, p, r + s.width / 2) {
            let inside = lassoPick(s.pts, excluding: s.id)
            if !inside.isEmpty { return (s.id, inside) }
        }
        return nil
    }
    private func armPress(_ p: CGPoint, _ s: CGFloat) {
        cancelPress()
        guard loopAt(p, rScreen: 12) != nil else { return }
        pressAnchor = p
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.pressFired() } }
        pressWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + pressSecs, execute: w)
        let v = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.sweepStart() } }
        pressVisWork = v
        DispatchQueue.main.asyncAfter(deadline: .now() + pressVisSecs, execute: v)
    }
    private func cancelPress() {
        pressWork?.cancel(); pressWork = nil; pressAnchor = nil
        sweepStop()
    }
    // 囲みの線を太い青の線に替え、押した所から点線を両側へ伸ばす。点線は「押した所の真向かい（弧の長さで半周先）から一周する輪郭」を
    // 真ん中（0.5）から両端へ、青い線は「押した所から一周する輪郭」を両端から真ん中へ、strokeStart/End で同じ速さで縮める（点線の模様は動かない）
    private func sweepStart() {
        pressVisWork = nil
        guard mode == .draw, let a = pressAnchor, let L = loopAt(a, rScreen: 12),
              let i = strokes.firstIndex(where: { $0.id == L.loopId }), i < layers.count else { return }
        let o = Self.curvePts(strokes[i].pts), n = o.count
        guard n >= 3 else { return }
        var cum: [CGFloat] = [0]
        for j in 1...n { let p = o[j - 1], q = o[j % n]; cum.append(cum[j - 1] + hypot(q.x - p.x, q.y - p.y)) }
        let total = cum[n]
        guard total > 0 else { return }
        var k = 0, best = CGFloat.infinity
        for j in 0..<n { let d = hypot(o[j].x - a.x, o[j].y - a.y); if d < best { best = d; k = j } }
        let s = scale
        func at(_ u0: CGFloat) -> CGPoint {   // 弧の長さ u0 の所の点（周回する）
            var u = u0.truncatingRemainder(dividingBy: total); if u < 0 { u += total }
            var j = 0; while j < n - 1 && cum[j + 1] < u { j += 1 }
            let p = o[j], q = o[(j + 1) % n], seg = cum[j + 1] - cum[j], t = seg > 0 ? (u - cum[j]) / seg : 0
            return CGPoint(x: p.x + (q.x - p.x) * t, y: p.y + (q.y - p.y) * t)
        }
        func ring(from u0: CGFloat) -> CGPath {   // 弧の長さ u0 から一周する輪郭
            var pts = [at(u0)]
            for w in 0...1 { for j in 0..<n { let u = cum[j] + CGFloat(w) * total; if u > u0 && u < u0 + total { pts.append(o[j]) } } }
            pts.append(at(u0))
            let path = CGMutablePath(); path.addLines(between: pts.map { CGPoint(x: $0.x * s, y: $0.y * s) }); return path
        }
        let s0 = cum[k]
        CATransaction.begin(); CATransaction.setDisableActions(true)
        sweepLayer.path = ring(from: s0 + total / 2); sweepLayer.strokeStart = 0; sweepLayer.strokeEnd = 1
        loopHL.path = ring(from: s0); loopHL.strokeStart = 0.5; loopHL.strokeEnd = 0.5
        layers[i].opacity = 0; sweepLoop = layers[i]
        CATransaction.commit()
        let d = max(0.05, pressSecs - pressVisSecs)
        func grow(_ l: CAShapeLayer, _ key: String, _ from: CGFloat, _ to: CGFloat) {
            let an = CABasicAnimation(keyPath: key); an.fromValue = from; an.toValue = to
            an.duration = d; an.timingFunction = CAMediaTimingFunction(name: .linear); l.add(an, forKey: key)
        }
        grow(sweepLayer, "strokeStart", 0.5, 0); grow(sweepLayer, "strokeEnd", 0.5, 1)
        grow(loopHL, "strokeStart", 0, 0.5); grow(loopHL, "strokeEnd", 1, 0.5)
    }
    private func sweepStop() {
        pressVisWork?.cancel(); pressVisWork = nil
        if sweepLayer.path == nil && sweepLoop == nil { return }
        sweepLayer.removeAllAnimations(); loopHL.removeAllAnimations()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        sweepLayer.path = nil; loopHL.path = nil; sweepLoop?.opacity = 1; sweepLoop = nil
        CATransaction.commit()
    }
    private func pressFired() {
        pressWork = nil
        guard mode == .draw, let a = pressAnchor, let L = loopAt(a, rScreen: 12) else { sweepStop(); return }
        pressAnchor = nil; holdWork?.cancel(); holdWork = nil
        live = []; liveRaw = []; liveShape = nil; drawLive([])
        mode = .pressed; pressedAt = a
        loopToSel(L)
        sweepStop()   // 囲みの線はもう消えている（消えた層の不透明度を戻すだけで見えない）。押した所の点も上の drawLive([]) で消えた
    }
    private func loopToSel(_ L: (loopId: Int, inside: Set<Int>)) {
        pushUndo()
        var outline: [CGPoint] = []
        if let i = strokes.firstIndex(where: { $0.id == L.loopId }) {
            outline = Self.curvePts(strokes[i].pts)
            strokes.remove(at: i)
            if i < layers.count { layers.remove(at: i).removeFromSuperlayer() }
        }
        setSel(L.inside, outline: outline)
        sendCount()
    }

    // ---- 投げ縄・選んだもの ----
    private static func inPoly(_ p: CGPoint, _ poly: [CGPoint]) -> Bool {
        var c = false; var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.y > p.y) != (b.y > p.y) && p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { c.toggle() }
            j = i
        }
        return c
    }
    private static func segCross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func cr(_ o: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGFloat { (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x) }
        return ((cr(c, d, a) > 0) != (cr(c, d, b) > 0)) && ((cr(a, b, c) > 0) != (cr(a, b, d) > 0))
    }
    // 線の一部でも囲みに入っていれば（点が中にある・線のインクが囲みの縁にかかる）、その線全体を選ぶ。
    // 前は点の半分以上が中のときだけで、全体を囲まないと選べなかった（本人 12/14）
    // 縁との当たりは線の中心でなくインクの幅（中心から線幅の半分）で測る。GoodNotes と同じ
    private func lassoPick(_ poly: [CGPoint], excluding: Int? = nil) -> Set<Int> {
        guard poly.count >= 3 else { return [] }
        var x0 = CGFloat.infinity, y0 = CGFloat.infinity, x1 = -CGFloat.infinity, y1 = -CGFloat.infinity
        for p in poly { x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y) }
        var out = Set<Int>()
        for s in strokes where s.id != excluding {
            let h = s.width / 2
            if s.box.maxX < x0 - h - 1 || s.box.minX > x1 + h + 1 || s.box.maxY < y0 - h - 1 || s.box.minY > y1 + h + 1 { continue }
            let pts = Self.curvePts(s.pts)
            if pts.contains(where: { Self.inPoly($0, poly) }) { out.insert(s.id); continue }
            guard !pts.isEmpty else { continue }
            let seg = pts.count >= 2 ? pts : [pts[0], pts[0]]
            var hit = false
            outer: for i in 1..<seg.count {
                let a = seg[i - 1], b = seg[i]
                if max(a.x, b.x) < x0 - h || min(a.x, b.x) > x1 + h || max(a.y, b.y) < y0 - h || min(a.y, b.y) > y1 + h { continue }
                for j in 0..<poly.count {
                    let c = poly[j], d = poly[(j + 1) % poly.count]
                    if (h > 0 ? Self.segDist(a, b, c, d) <= h : Self.segCross(a, b, c, d)) { hit = true; break outer }
                }
            }
            if hit { out.insert(s.id) }
        }
        return out
    }
    // outline: 囲んだ形。省くと今の形のまま（消しゴムで選んだ線の一部が消えたとき）
    private func setSel(_ ids: Set<Int>, outline: [CGPoint]? = nil) {
        selIds = ids
        if let o = outline { selOutline = o.count > 2 ? o : [] }
        var b = CGRect.null
        for s in strokes where ids.contains(s.id) { b = b.union(s.box) }
        if b.isNull || ids.isEmpty { selBox = nil; selIds = []; selOutline = [] }
        else { selBox = selOutline.isEmpty ? b : b.union(bounds(selOutline)) }
        paintSel(); sendSel()
    }
    // 選んだものをつかめる所: 囲んだ形の内側・輪郭から画面で 10pt 以内・選んだ線から 10pt 以内（凹んだ囲みの外の空白はつかまない）。形が無ければ長方形＋10pt
    private func selGrab(_ p: CGPoint, _ s: CGFloat) -> Bool {
        guard let b = selBox else { return false }
        let r = 10 / max(s, 0.01)
        guard b.insetBy(dx: -r, dy: -r).contains(p) else { return false }
        let o = selOutline
        if o.isEmpty { return true }
        if Self.inPoly(p, o) { return true }
        for i in 0..<o.count where InkShapes.ptSegD(p, o[i], o[(i + 1) % o.count]) <= r { return true }
        return strokes.contains { selIds.contains($0.id) && hits($0, p, p, r + $0.width / 2) }
    }
    private func clearSel() { if selBox != nil || !selIds.isEmpty { setSel([]) } }
    private func sendSel() {
        if let b = selBox { let k = cardK; send(["sel": [b.minX * k - cardScroll.x, b.minY * k - cardScroll.y, b.width * k, b.height * k]]) } else { send(["sel": NSNull()]) }   // ページには枠の座標で
    }
    private var dragPushed = false
    private func startDrag(_ p: CGPoint) {
        dragPushed = false; dragLast = p; dragFrom = p; mode = .drag
        holdWork?.cancel(); cancelPress()
    }
    private func moveDrag(_ p: CGPoint) {
        let dx = p.x - dragLast.x, dy = p.y - dragLast.y
        if dx == 0 && dy == 0 { return }
        if !dragPushed {   // 画面で 2pt 動くまでは、まだ動かしていない（触っただけ）
            if hypot(dx, dy) * scale < 2 { return }
            pushUndo(); dragPushed = true
            send(["selmove": 1])   // ページは「削除」を隠す（離したら新しい位置の sel を送る）
        }
        dragLast = p
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for i in strokes.indices where selIds.contains(strokes[i].id) {
            strokes[i].pts = strokes[i].pts.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
            strokes[i].box = strokes[i].box.offsetBy(dx: dx, dy: dy)
            if i < layers.count { paint(layers[i], strokes[i], scale) }
        }
        selBox = selBox?.offsetBy(dx: dx, dy: dy)
        selOutline = selOutline.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        CATransaction.commit()
        paintSel()
    }
    private func endDrag() { sendSel(); if dragPushed { sendCount() }; dragPushed = false }
    // 動かしている途中で切れた（触れが取り消された・書きかけを捨てた）→ 動かす前に戻す
    private func cancelDrag() {
        defer { dragPushed = false }
        guard dragPushed else { sendSel(); return }
        if let s = undoStack.popLast() { strokes = s }
        let dx = dragFrom.x - dragLast.x, dy = dragFrom.y - dragLast.y
        selOutline = selOutline.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        dragLast = dragFrom
        syncLayers(); setSel(selIds); sendCount()
    }
    private func deleteSel() {
        guard !selIds.isEmpty else { return }
        pushUndo()
        strokes.removeAll { selIds.contains($0.id) }
        selIds = []; selBox = nil; selOutline = []
        syncLayers(); sendSel(); sendCount()
    }

    // ---- 消しゴム（線ごと） ----
    private func eraseAlong(_ pts: [CGPoint], _ s: CGFloat) {
        let R = eraserR / max(s, 0.01)
        var removed = false
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for p in pts {
            if !inZone(p) { lastEraser = nil; continue }   // ページの部品（質問の窓など）の下は消さない
            let a = lastEraser ?? p
            lastEraser = p
            let seg = CGRect(x: min(a.x, p.x), y: min(a.y, p.y), width: abs(a.x - p.x), height: abs(a.y - p.y))
            var i = strokes.count - 1
            while i >= 0 {
                let st = strokes[i], reach = R + st.width / 2
                if st.box.insetBy(dx: -reach, dy: -reach).intersects(seg.insetBy(dx: -0.5, dy: -0.5)) && hits(st, a, p, reach) {
                    if !erasedThisTouch && !removed { pushUndo() }
                    strokes.remove(at: i)
                    if i < layers.count { layers.remove(at: i).removeFromSuperlayer() }
                    removed = true
                }
                i -= 1
            }
        }
        CATransaction.commit()
        if removed {
            erasedThisTouch = true
            if !selIds.isEmpty { setSel(selIds.filter { id in strokes.contains { $0.id == id } }) }
        }
    }
    // 画面に見えている線（path の中点をつなぐ2次曲線）を折れ線にした点。消しゴム・投げ縄・囲みの当たりはこれで測る（元の点どうしを直線で結ぶと、点がまばらな所で見えている線とずれる）
    static func curvePts(_ pts: [CGPoint], tol: CGFloat = 0.1) -> [CGPoint] {
        guard pts.count >= 3 else { return pts }
        var out = [pts[0]], p0 = pts[0]
        for i in 1..<(pts.count - 1) {
            let a = pts[i], b = CGPoint(x: (a.x + pts[i + 1].x) / 2, y: (a.y + pts[i + 1].y) / 2)
            let m = min(16, max(1, Int(ceil(sqrt(hypot(p0.x - 2 * a.x + b.x, p0.y - 2 * a.y + b.y) / (4 * tol))))))
            for j in 1...m {
                let t = CGFloat(j) / CGFloat(m), u = 1 - t
                out.append(CGPoint(x: u * u * p0.x + 2 * u * t * a.x + t * t * b.x, y: u * u * p0.y + 2 * u * t * a.y + t * t * b.y))
            }
            p0 = b
        }
        out.append(pts[pts.count - 1])
        return out
    }
    private func hits(_ st: InkStroke, _ a: CGPoint, _ b: CGPoint, _ r: CGFloat) -> Bool {
        let pts = Self.curvePts(st.pts)
        if pts.count == 1 { return Self.segDist(a, b, pts[0], pts[0]) <= r }
        for i in 1..<pts.count where Self.segDist(a, b, pts[i - 1], pts[i]) <= r { return true }
        return false
    }
    static func segDist(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> CGFloat {
        func cross(_ o: CGPoint, _ p: CGPoint, _ q: CGPoint) -> CGFloat { (p.x - o.x) * (q.y - o.y) - (p.y - o.y) * (q.x - o.x) }
        let d1 = cross(c, d, a), d2 = cross(c, d, b), d3 = cross(a, b, c), d4 = cross(a, b, d)
        if ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0)) { return 0 }
        return min(InkShapes.ptSegD(a, c, d), InkShapes.ptSegD(b, c, d), InkShapes.ptSegD(c, a, b), InkShapes.ptSegD(d, a, b))
    }

    // ---- スクイーズ（Pencil Pro）: 消しゴム ⇔ 前の道具。殻の中で切り替えて、ページには道具の印を変えてもらうだけ ----
    func toggleEraser(at hoverPoint: CGPoint?) {
        let to = tool == "eraser" ? prevTool : "eraser"
        if to == "eraser" {
            if mode == .draw, !live.isEmpty {   // 書き始めてから合図が届いた → その線は残さず、なぞった所を消す
                let pts = liveRaw.isEmpty ? live : liveRaw
                live = []; liveRaw = []; liveShape = nil; drawLive([])
                holdWork?.cancel(); cancelPress()
                mode = .erase; erasedThisTouch = false; lastEraser = nil
                eraseAlong(pts, scale)
            } else if mode == .lasso { suppress = true; lassoPts = []; drawLasso() }
        } else if mode == .erase {
            suppress = true; lastEraser = nil   // 消している途中でペンに戻した → 離すまで消さない
            if erasedThisTouch { sendCount() }
        }
        setTool(to)
        send(["tool": to])
        if to == "eraser", near, let hp = hoverPoint, let wv = webView { showRing(at: wv.convert(hp, to: overlay), mapping()) }   // Pencil を実際に浮かせているときだけ
    }
    private func setTool(_ t: String) {
        guard t != tool else { return }
        if tool != "eraser" { prevTool = tool }
        tool = t
        if t != "eraser" { showRing(at: nil, nil) }
        if t != "lasso" { clearSel() }
    }

    @objc private func hover(_ g: UIHoverGestureRecognizer) {
        switch g.state {
        case .began, .changed:
            let now = CACurrentMediaTime()
            if !near || now - nearSent > 0.3 { near = true; nearSent = now; send(["near": 1]) }
            if mode != .erase { showRing(at: g.location(in: overlay), mapping()) }
        default:
            if near { near = false; send(["near": 0]) }
            if mode != .erase { showRing(at: nil, nil) }
        }
    }

    // ---- 受け取り口の決まり ----
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g is InkGesture { return (touch.type == .pencil || touch.type == .direct) && accepts(touch) }
        return true
    }
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool {
        !(g is InkGesture)   // 浮かせた Pencil の丸はページの動きと同時でよい。描いている間はページを動かさない
    }

    // ---- ページとのやり取り ----
    // 触れている途中で線の並びが外から変わった（全部消した・戻した・進んだ・読み直した）→ そのタッチは離すまで何もしない
    private func interrupt() {
        if mode == .drag && !suppress { cancelDrag() }
        if mode != .none { suppress = true }
        holdWork?.cancel(); holdWork = nil; cancelPress()
        live = []; liveRaw = []; liveShape = nil; shapeHold = nil; drawLive([]); lassoPts = []; drawLasso()
        lastEraser = nil; showRing(at: nil, nil)
    }
    func handle(_ d: [String: Any]) {
        switch d["ink"] as? String {
        case "hello":
            ready = true
            relayout()
            send(["ready": 1, "ver": 3])   // 3: scroll に k（カードの中の拡大率）を受ける
            sendCount()
        case "scroll":   // カードの中をスクロールした・紙を拡大縮小した → 線もカードと一緒に動かす
            let x = (d["x"] as? NSNumber)?.doubleValue ?? 0, y = (d["y"] as? NSNumber)?.doubleValue ?? 0
            let k = CGFloat(min(max((d["k"] as? NSNumber)?.doubleValue ?? 1, 0.05), 20))
            let p = CGPoint(x: x, y: y)
            if touching && d["p"] != nil { heldScroll = (p: p, k: k); return }   // 紙のカード: 書いている間に届いた位置（止める前に送られた滑りの続き）は、離してから合わせる
            setScroll(p, k)
        case "zone":
            on = d["on"] as? Bool ?? false
            zone = Self.parseRect(d["rect"]) ?? .zero
            holes = (d["holes"] as? [Any] ?? []).compactMap { Self.parseRect($0) }
            relayout()
            if !on { interrupt() }
        case "tool":
            if let t = d["tool"] as? String, ["pen", "eraser", "lasso"].contains(t), t != tool {
                if mode != .none { interrupt() }
                setTool(t)
            }
        case "style":
            if let c = Self.parseColor(d["color"]) { color = c; colorHex = d["color"] as? String ?? colorHex }
            if let w = (d["width"] as? NSNumber)?.doubleValue, w > 0 { width = CGFloat(w) }
        case "clear":
            interrupt()
            if d["undoable"] as? Bool == true { if !strokes.isEmpty { pushUndo() } } else { undoStack = []; redoStack = [] }
            strokes = []; selIds = []; selBox = nil; selOutline = []
            syncLayers(); sendSel(); sendCount()
        case "undo":
            if mode == .draw || mode == .erase || mode == .lasso || mode == .drag { interrupt(); return }   // 書きかけを捨てるだけ
            interrupt()
            if let s = undoStack.popLast() { redoStack.append(strokes); strokes = s; selIds = []; selBox = nil; selOutline = []; syncLayers(); sendSel(); sendCount() }
        case "redo":
            if mode != .none { interrupt(); return }
            interrupt()
            if let s = redoStack.popLast() { undoStack.append(strokes); strokes = s; selIds = []; selBox = nil; selOutline = []; syncLayers(); sendSel(); sendCount() }
        case "delsel":
            deleteSel()
        case "strokes":   // 今の書き込みを点の列のまま返す（数学のカードの解き筋を残す用。点は 0.1px に丸める）
            let id = (d["id"] as? NSNumber)?.intValue ?? 0
            let q = { (v: CGFloat) -> Double in (Double(v) * 10).rounded() / 10 }
            var all = strokes
            if mode == .draw, live.count >= 2, !suppress {   // 書いている最中の線（実際の点だけ・先読みは入れない）
                all.append(InkStroke(id: 0, pts: live, color: liveColor, width: liveWidth, box: .zero, shape: liveShape, hex: liveHex, t0: liveT0,
                                     dur: Date().timeIntervalSince1970 * 1000 - liveT0))
            }
            let arr: [[String: Any]] = all.map { s in
                ["c": s.hex, "w": Double(s.width), "s": s.shape.map { $0 as Any } ?? NSNull(), "t": [s.t0, s.dur], "p": s.pts.flatMap { [q($0.x), q($0.y)] }]
            }
            send(["strokes": arr, "id": id, "zone": [q(zone.width), q(zone.height)], "coord": "doc", "scroll": [q(cardScroll.x), q(cardScroll.y)], "k": Double(cardK)])   // 点はカードの文書の座標（紙のカードは紙の座標。枠には × k − scroll で見える）
        case "clearsel":
            clearSel()
        case "loopsel":   // ページで指の長押しを見た（指は殻に来ない）→ そこに囲みの線があれば選択に
            if let x = (d["x"] as? NSNumber)?.doubleValue, let y = (d["y"] as? NSNumber)?.doubleValue, mode == .none,
               let L = loopAt(CGPoint(x: (x + cardScroll.x) / cardK, y: (y + cardScroll.y) / cardK), rScreen: 18) { loopToSel(L) }
        case "snap":   // カードの表示（ページ）を iPad 上で撮る。書き込みの層は入らない（PC で書き込みのベクターを同じ座標に重ねる＝ずれない）
            let id = (d["id"] as? NSNumber)?.intValue ?? 0
            snapCard(id)
        case "image":
            let id = (d["id"] as? NSNumber)?.intValue ?? 0
            let img: Any = image(bg: Self.parseColor(d["bg"]) ?? .white).map { $0 as Any } ?? NSNull()
            send(["image": img, "id": id])
        default: break
        }
    }
    // カードの枠（zone）を、拡大していないときだけ撮る（拡大中は書き込みの座標と合わないので撮らない）。1.25 倍・JPEG
    private func snapCard(_ id: Int) {
        guard let wv = webView, let m = mapping(), abs(m.ws - 1) < 0.01, zone.width > 1, zone.height > 1 else { send(["snap": NSNull(), "id": id]); return }
        let r = CGRect(x: m.wo.x + zone.minX, y: m.wo.y + zone.minY, width: zone.width, height: zone.height)
        let cfg = WKSnapshotConfiguration()
        cfg.rect = overlay.convert(r, to: wv)
        cfg.afterScreenUpdates = true
        cfg.snapshotWidth = NSNumber(value: Double(zone.width * 1.25))
        let w = Double(zone.width), h = Double(zone.height)
        wv.takeSnapshot(with: cfg) { [weak self] img, _ in
            guard let self else { return }
            guard let img, let data = img.jpegData(compressionQuality: 0.72) else { self.send(["snap": NSNull(), "id": id]); return }
            self.send(["snap": "data:image/jpeg;base64," + data.base64EncodedString(), "id": id, "w": w, "h": h])
        }
    }
    // 新しいページになった（開き直し・更新）→ 中身がまた hello と言うまで描かない
    func reset() {
        interrupt()
        ready = false; on = false; tool = "pen"; prevTool = "pen"; cardScroll = .zero; cardK = 1; near = false; heldScroll = nil
        strokes = []; undoStack = []; redoStack = []; selIds = []; selBox = nil; selOutline = []; maskKey = ""
        syncLayers(); relayout()
    }
    private func setScroll(_ p: CGPoint, _ k: CGFloat) {
        guard p != cardScroll || k != cardK else { return }
        if k != cardK { zoomUntil = CACurrentMediaTime() + 0.12 }
        cardScroll = p; cardK = k
        relayout()
        if selBox != nil { sendSel() }
    }
    private func applyHeldScroll() { if let h = heldScroll { heldScroll = nil; setScroll(h.p, h.k) } }
    private func sendCount() { send(["count": strokes.count, "canUndo": !undoStack.isEmpty, "canRedo": !redoStack.isEmpty]) }
    private func send(_ o: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: o), let s = String(data: data, encoding: .utf8) else { return }
        sendJS?("window.onNative && window.onNative('ink', \(s))")
    }
    // 書き込みを画像に（質問に添える用。幅は 1400px まで）
    private func image(bg: UIColor) -> String? {
        guard zone.width > 1, zone.height > 1 else { return nil }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = min(2, 1400 / zone.width)
        fmt.opaque = true
        let size = zone.size, list = strokes, sc = cardScroll, k = cardK
        let img = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            bg.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            let c = ctx.cgContext
            c.setLineCap(.round); c.setLineJoin(.round)
            c.translateBy(x: -sc.x, y: -sc.y); c.scaleBy(x: k, y: k)   // 今見えている所を（線はカードの文書の座標。紙のカードは拡大率も）
            for st in list { c.addPath(Self.path(st.pts, 1)); c.setStrokeColor(st.color.cgColor); c.setLineWidth(st.width); c.strokePath() }
        }
        guard let data = img.jpegData(compressionQuality: 0.85) else { return nil }
        return "data:image/jpeg;base64," + data.base64EncodedString()
    }
    static func parseRect(_ v: Any?) -> CGRect? {
        guard let a = v as? [Any], a.count == 4 else { return nil }
        let n = a.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard n.count == 4, n[2] >= 0, n[3] >= 0 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
    // "#rgb" "#rrggbb" "#rrggbbaa" だけ（ページは色を hex で送る）
    static func parseColor(_ v: Any?) -> UIColor? {
        guard var s = v as? String, s.hasPrefix("#") else { return nil }
        s.removeFirst()
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6 || s.count == 8, let n = UInt64(s, radix: 16) else { return nil }
        let a = s.count == 8 ? CGFloat(n & 0xff) / 255 : 1
        let rgb = s.count == 8 ? n >> 8 : n
        return UIColor(red: CGFloat((rgb >> 16) & 0xff) / 255, green: CGFloat((rgb >> 8) & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: a)
    }
}
