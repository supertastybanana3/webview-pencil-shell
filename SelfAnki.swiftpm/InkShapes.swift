import CoreGraphics
import Foundation

// 描いて止めると図形になる。中身（Web）の app/shapes.mjs を Swift に写したもの（数字・手順は同じ。変えるときは両方を変える）
// 直線・円・楕円・放物線・円弧・多角形（三角形・長方形・正方形・平行四辺形・台形・正五角形・正六角形。ほかのいびつな形には直さない）。当てはまらなければ nil
// 円に近い楕円は円にする（意図せず楕円になるのを避ける）
enum InkShapes {
    struct Tuning {
        // 入力は画面の上の大きさ（pt）。noise＝大きさに関係なく許す手のぶれ（小さく書いた図形が割合の基準だけでは外れていた。本人 12/15）
        static let noise: CGFloat = 0.6, minTurn: CGFloat = 1.6 * .pi
        static let minSize: CGFloat = 10, lineDev: CGFloat = 0.045, closeGap: CGFloat = 0.22
        static let circleRms: CGFloat = 0.075, circleRatio: CGFloat = 0.80, ellipseRms: CGFloat = 0.06, ellipseGain: CGFloat = 0.55
        static let openRms: CGFloat = 0.03, minSag: CGFloat = 0.07, arcWin: CGFloat = 0.9, axisSnapDeg: CGFloat = 6
        static let polyEps: CGFloat = 0.05, polyTurn: CGFloat = 20, polyEdge: CGFloat = 0.06, rectAngle: CGFloat = 15
        static let polyRms: CGFloat = 0.022, polyWin: CGFloat = 0.6, polyFew: CGFloat = 1.5, paraAngle: CGFloat = 10, paraLen: CGFloat = 0.75
        static let squareLen: CGFloat = 0.87, trapAngle: CGFloat = 8, trapRight: CGFloat = 7, trapEven: CGFloat = 9, regular: CGFloat = 0.14
    }
    typealias P = CGPoint
    static func dist(_ a: P, _ b: P) -> CGFloat { hypot(a.x - b.x, a.y - b.y) }
    // 直線: 縦・横から axisSnapDeg 以内なら、始点はそのままで終点をそろえる（図形になったあと終点を動かしているときも使う）
    static func snapLine(_ a: P, _ b: P) -> P {
        let deg = abs(atan2(b.y - a.y, b.x - a.x) * 180 / .pi).truncatingRemainder(dividingBy: 180)
        if min(deg, 180 - deg) <= Tuning.axisSnapDeg { return P(x: b.x, y: a.y) }
        if abs(deg - 90) <= Tuning.axisSnapDeg { return P(x: a.x, y: b.y) }
        return b
    }
    static func pathLen(_ p: [P]) -> CGFloat { var s: CGFloat = 0; for i in p.indices.dropFirst() { s += dist(p[i - 1], p[i]) }; return s }

    static func resample(_ p: [P], _ n: Int) -> [P] {
        let L = pathLen(p); if L == 0 || p.count < 2 { return p }
        let step = L / CGFloat(n - 1); var out = [p[0]]; var acc: CGFloat = 0
        for i in 1..<p.count {
            var a = p[i - 1]; let b = p[i]; var d = dist(a, b)
            while acc + d >= step && out.count < n {
                let t = (step - acc) / d, q = P(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
                out.append(q); a = q; d = dist(a, b); acc = 0
            }
            acc += d
        }
        while out.count < n { out.append(p[p.count - 1]) }
        return out
    }
    static func solve(_ A0: [[Double]], _ b: [Double]) -> [Double]? {
        let n = b.count; var M = A0.enumerated().map { $0.element + [b[$0.offset]] }
        for c in 0..<n {
            var piv = c; for r in (c + 1)..<max(c + 1, n) where abs(M[r][c]) > abs(M[piv][c]) { piv = r }
            if abs(M[piv][c]) < 1e-12 { return nil }
            M.swapAt(c, piv)
            for r in 0..<n where r != c { let f = M[r][c] / M[c][c]; for k in c...n { M[r][k] -= f * M[c][k] } }
        }
        return (0..<n).map { M[$0][n] / M[$0][$0] }
    }
    static func lstsq(_ rows: [[Double]], _ ys: [Double]) -> [Double]? {
        guard let m = rows.first?.count else { return nil }
        var A = Array(repeating: Array(repeating: 0.0, count: m), count: m), b = Array(repeating: 0.0, count: m)
        for (i, r) in rows.enumerated() { for j in 0..<m { b[j] += r[j] * ys[i]; for k in 0..<m { A[j][k] += r[j] * r[k] } } }
        return solve(A, b)
    }
    static func centroid(_ p: [P]) -> P { var x: CGFloat = 0, y: CGFloat = 0; for q in p { x += q.x; y += q.y }; return P(x: x / CGFloat(p.count), y: y / CGFloat(p.count)) }
    static func principalAngle(_ p: [P]) -> CGFloat {
        let c = centroid(p); var sxx: CGFloat = 0, syy: CGFloat = 0, sxy: CGFloat = 0
        for q in p { let dx = q.x - c.x, dy = q.y - c.y; sxx += dx * dx; syy += dy * dy; sxy += dx * dy }
        return 0.5 * atan2(2 * sxy, sxx - syy)
    }
    static func rot(_ p: [P], _ th: CGFloat) -> [P] { let c = cos(th), s = sin(th); return p.map { P(x: $0.x * c + $0.y * s, y: -$0.x * s + $0.y * c) } }
    static func unrot(_ q: P, _ th: CGFloat) -> P { let c = cos(th), s = sin(th); return P(x: q.x * c - q.y * s, y: q.x * s + q.y * c) }
    struct Norm { let q: [P]; let cx: CGFloat; let cy: CGFloat; let s: CGFloat }
    static func normalize(_ p: [P]) -> Norm {
        let c = centroid(p); var s: CGFloat = 0; for q in p { s = max(s, abs(q.x - c.x), abs(q.y - c.y)) }
        if s == 0 { s = 1 }
        return Norm(q: p.map { P(x: ($0.x - c.x) / s, y: ($0.y - c.y) / s) }, cx: c.x, cy: c.y, s: s)
    }
    struct Circle { let c: P; let r: CGFloat; let rms: CGFloat }
    static func fitCircle(_ p0: [P]) -> Circle? {
        let N = normalize(p0), p = N.q
        guard let s = lstsq(p.map { [Double($0.x), Double($0.y), 1] }, p.map { -Double($0.x * $0.x + $0.y * $0.y) }) else { return nil }
        let ux = -s[0] / 2, uy = -s[1] / 2, r2 = ux * ux + uy * uy - s[2]; guard r2 > 0 else { return nil }
        let c = P(x: N.cx + CGFloat(ux) * N.s, y: N.cy + CGFloat(uy) * N.s), r = CGFloat(r2.squareRoot()) * N.s
        var e: CGFloat = 0; for q in p0 { e += pow(dist(q, c) - r, 2) }
        return Circle(c: c, r: r, rms: (e / CGFloat(p0.count)).squareRoot())
    }
    struct Ellipse { let c: P; let a: CGFloat; let b: CGFloat; let ang: CGFloat; let rms: CGFloat }
    static func fitEllipse(_ p0: [P]) -> Ellipse? {
        let N = normalize(p0), th = principalAngle(N.q), Pp = rot(N.q, th)
        guard let s = lstsq(Pp.map { [Double($0.x * $0.x), Double($0.y * $0.y), Double($0.x), Double($0.y)] }, Pp.map { _ in 1 }), s[0] > 0, s[1] > 0 else { return nil }
        let A = CGFloat(s[0]), B = CGFloat(s[1]), C = CGFloat(s[2]), D = CGFloat(s[3])
        let u0 = -C / (2 * A), v0 = -D / (2 * B), k = 1 + A * u0 * u0 + B * v0 * v0; guard k > 0 else { return nil }
        var a = (k / A).squareRoot(), b = (k / B).squareRoot(), ang = th
        var e: CGFloat = 0
        for q in Pp { let t = atan2((q.y - v0) / b, (q.x - u0) / a); e += pow(dist(q, P(x: u0 + a * cos(t), y: v0 + b * sin(t))), 2) }
        let u = unrot(P(x: u0, y: v0), th)
        if b > a { swap(&a, &b); ang += .pi / 2 }
        return Ellipse(c: P(x: N.cx + u.x * N.s, y: N.cy + u.y * N.s), a: a * N.s, b: b * N.s, ang: ang, rms: (e / CGFloat(Pp.count)).squareRoot() * N.s)
    }
    struct Parabola { let th: CGFloat; let A: CGFloat; let B: CGFloat; let C: CGFloat; let u0: CGFloat; let u1: CGFloat; var rms: CGFloat; let N: Norm }
    static func fitParabolaAt(_ p0: [P], _ th: CGFloat) -> Parabola? {
        let N = normalize(p0), Pp = rot(N.q, th)
        guard let f = Pp.first, let l = Pp.last else { return nil }
        let span = abs(l.x - f.x), sgn: CGFloat = (l.x - f.x) >= 0 ? 1 : -1
        var far = -CGFloat.infinity, back: CGFloat = 0
        for q in Pp { far = max(far, q.x * sgn); back = max(back, far - q.x * sgn) }
        if span == 0 || back > 0.05 * span { return nil }
        guard let s = lstsq(Pp.map { [Double($0.x * $0.x), Double($0.x), 1] }, Pp.map { Double($0.y) }) else { return nil }
        let A = CGFloat(s[0]), B = CGFloat(s[1]), C = CGFloat(s[2])
        var e: CGFloat = 0; for q in Pp { let k = 2 * A * q.x + B; e += pow(A * q.x * q.x + B * q.x + C - q.y, 2) / (1 + k * k) }
        return Parabola(th: th, A: A, B: B, C: C, u0: f.x, u1: l.x, rms: (e / CGFloat(Pp.count)).squareRoot() * N.s, N: N)
    }
    static func parabolaPts(_ pb: Parabola, _ n: Int = 64) -> [P] {
        (0...n).map { i in
            let u = pb.u0 + (pb.u1 - pb.u0) * CGFloat(i) / CGFloat(n), q = unrot(P(x: u, y: pb.A * u * u + pb.B * u + pb.C), pb.th)
            return P(x: pb.N.cx + q.x * pb.N.s, y: pb.N.cy + q.y * pb.N.s)
        }
    }
    static func ptSegD(_ p: P, _ a: P, _ b: P) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
        let t = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
        return hypot(a.x + t * dx - p.x, a.y + t * dy - p.y)
    }
    static func curveRms(_ p: [P], _ curve: [P]) -> CGFloat {
        var e: CGFloat = 0
        for q in p { var m = CGFloat.infinity; for i in curve.indices.dropFirst() { m = min(m, ptSegD(q, curve[i - 1], curve[i])) }; e += m * m }
        return (e / CGFloat(p.count)).squareRoot()
    }
    static func fitParabola(_ p: [P]) -> Parabola? {
        var best: Parabola?
        for d in stride(from: 0, to: 180, by: 2) { if let f = fitParabolaAt(p, CGFloat(d) * .pi / 180), best == nil || f.rms < best!.rms { best = f } }
        guard var b = best else { return nil }
        b.rms = curveRms(p, parabolaPts(b, 128))
        let deg = (b.th * 180 / .pi).truncatingRemainder(dividingBy: 90), dd = (deg + 90).truncatingRemainder(dividingBy: 90)
        if min(dd, 90 - dd) <= Tuning.axisSnapDeg {
            let t0 = (b.th / (.pi / 2)).rounded() * (.pi / 2)
            if var f = fitParabolaAt(p, t0) { f.rms = curveRms(p, parabolaPts(f, 128)); if f.rms <= b.rms * 1.15 + 0.3 { b = f } }
        }
        return b
    }
    static func sagitta(_ p: [P]) -> CGFloat {
        guard let a = p.first, let b = p.last else { return 0 }; let L = dist(a, b); if L == 0 { return 0 }
        var m: CGFloat = 0; for q in p { m = max(m, abs((b.x - a.x) * (a.y - q.y) - (a.x - q.x) * (b.y - a.y)) / L) }; return m
    }
    static func twoLines(_ p: [P], _ tol: CGFloat = 0.045) -> Bool {
        let n = p.count; guard n > 12 else { return false }
        for k in 6..<(n - 6) {
            let A = Array(p[0...k]), B = Array(p[k...]), la = dist(A[0], A[A.count - 1]), lb = dist(B[0], B[B.count - 1])
            if la > 0 && lb > 0 && sagitta(A) / la < tol && sagitta(B) / lb < tol { return true }
        }
        return false
    }
    static func dpIdx(_ p: [P], _ i0: Int, _ i1: Int, _ eps: CGFloat, _ out: inout [Int]) {
        var m: CGFloat = 0, k = -1
        if i1 - i0 > 1 { for i in (i0 + 1)..<i1 { let d = ptSegD(p[i], p[i0], p[i1]); if d > m { m = d; k = i } } }
        if m > eps && k > 0 { dpIdx(p, i0, k, eps, &out); out.append(k); dpIdx(p, k, i1, eps, &out) }
    }
    static func turnDeg(_ a: P, _ b: P, _ c: P) -> CGFloat {
        var d = atan2(c.y - b.y, c.x - b.x) - atan2(b.y - a.y, b.x - a.x)
        while d > .pi { d -= 2 * .pi }; while d < -.pi { d += 2 * .pi }
        return abs(d) * 180 / .pi
    }
    static func densify(_ v: [P], _ step: CGFloat = 2) -> [P] {
        var out: [P] = []
        for i in 0..<(v.count - 1) {
            let a = v[i], b = v[i + 1], k = max(1, Int((dist(a, b) / step).rounded(.up)))
            for j in 0..<k { out.append(P(x: a.x + (b.x - a.x) * CGFloat(j) / CGFloat(k), y: a.y + (b.y - a.y) * CGFloat(j) / CGFloat(k))) }
        }
        out.append(v[v.count - 1]); return out
    }
    // 点の列にいちばん合う直線（通る点と向き）
    struct Line { let c: P; let d: P }
    static func lineFit(_ q: [P]) -> Line { let t = principalAngle(q); return Line(c: centroid(q), d: P(x: cos(t), y: sin(t))) }
    static func cross2(_ l: Line, _ m: Line) -> P? {   // 2直線の交点（平行に近ければ nil）
        let k = l.d.x * m.d.y - l.d.y * m.d.x
        if abs(k) < 0.2 { return nil }
        let t = ((m.c.x - l.c.x) * m.d.y - (m.c.y - l.c.y) * m.d.x) / k
        return P(x: l.c.x + t * l.d.x, y: l.c.y + t * l.d.y)
    }
    // 角の番号の列 v → 各辺を、その辺の点（両端の角ばった所は除く）に合わせた直線にし、交点を角にした多角形（角が丸くても、辺に合う）と、そのずれ
    struct PolyFit { let V: [P]; let worst: CGFloat; let rms: CGFloat }
    static func polyFit(_ p: [P], _ v: [Int], _ size: CGFloat) -> PolyFit {
        let n = p.count, m = v.count
        var sides: [Line?] = []
        for i in 0..<m {
            let k = v[i], e = v[(i + 1) % m]
            var L = (e - k + n) % n; if L == 0 { L = n }
            let c = max(1, Int((CGFloat(L) * 0.12).rounded()))
            var g: [P] = []
            if c <= L - c { for j in c...(L - c) { g.append(p[(k + j) % n]) } }
            sides.append(g.count >= 3 ? lineFit(g) : nil)
        }
        var V: [P] = []
        for i in 0..<m {
            let q = p[v[i]]
            if let a = sides[(i - 1 + m) % m], let b = sides[i], let x = cross2(a, b), dist(x, q) < 0.15 * size + 2 * Tuning.noise { V.append(x) } else { V.append(q) }
        }
        var e2: CGFloat = 0, worst: CGFloat = 0
        for q in p {
            var d = CGFloat.infinity
            for i in 0..<m { d = min(d, ptSegD(q, V[i], V[(i + 1) % m])) }
            e2 += d * d; worst = max(worst, d)
        }
        return PolyFit(V: V, worst: worst, rms: (e2 / CGFloat(n)).squareRoot())
    }
    // 縦・横に近い辺はぴったり縦・横に
    static func snapVec(_ v: P) -> P {
        let deg = abs(atan2(v.y, v.x) * 180 / .pi).truncatingRemainder(dividingBy: 180)
        if min(deg, 180 - deg) <= Tuning.axisSnapDeg { return P(x: v.x, y: 0) }
        return abs(deg - 90) <= Tuning.axisSnapDeg ? P(x: 0, y: v.y) : v
    }
    // いちばん曲がりの小さい角（番号と曲がり）
    static func flattest(_ p: [P], _ v: [Int]) -> (i: Int, turn: CGFloat) {
        let m = v.count; var bi = 0, bt = CGFloat.infinity
        for i in 0..<m { let t = turnDeg(p[v[(i - 1 + m) % m]], p[v[i]], p[v[(i + 1) % m]]); if t < bt { bt = t; bi = i } }
        return (bi, bt)
    }
    // alt: 円・楕円としてのずれ（二乗平均）の小さい方。多角形の方がはっきり合うときだけ多角形にする
    // （前は「45°以上曲がる所だけが角」で、鋭い平行四辺形の鈍い角（135°より開いた角）が落ちて図形にならなかった。本人 12/16）
    // 返り値: nil＝多角形ではない（円・楕円を見る）、kind が空＝角ばった形だが直す相手が無い（手描きのまま。本人 12/16「謎の四角形に補正しなくていい」）
    static func polygon(_ p: [P], _ size: CGFloat, _ alt: CGFloat) -> (String, [P])? {
        let n = p.count; var far = 0, fd: CGFloat = 0
        for i in 1..<n { let d = dist(p[0], p[i]); if d > fd { fd = d; far = i } }
        let q = p + [p[0]], eps = Tuning.polyEps * size + Tuning.noise; var idx = [0]
        dpIdx(q, 0, far, eps, &idx); idx.append(far); dpIdx(q, far, n, eps, &idx)
        var v = idx.map { $0 % n }
        while v.count > 3 { let f = flattest(p, v); if f.turn >= Tuning.polyTurn { break }; v.remove(at: f.i) }
        if v.count < 3 || v.count > 6 { return nil }
        // 角を減らした形も作り、角の少ない形で十分合うならそちらにする（手のぶれで余計な角が付くのを防ぐ）
        var best: PolyFit? = nil, least = CGFloat.infinity
        while true {
            let f = polyFit(p, v, size)
            if f.worst <= Tuning.polyEdge * size + Tuning.noise, f.rms <= Tuning.polyRms * size + Tuning.noise / 2, f.rms <= Tuning.polyWin * alt,
               best == nil || f.rms <= Tuning.polyFew * least + Tuning.noise / 4 {
                best = f; least = min(least, f.rms)
            }
            if v.count <= 3 { break }
            v.remove(at: flattest(p, v).i)
        }
        guard let V = best?.V else { return nil }
        let m = V.count, closed = V + [V[0]]
        for i in 1..<closed.count where dist(closed[i - 1], closed[i]) < 0.12 * size { return nil }   // 辺の短すぎるもの（角の重複）は不可
        if m == 4 {
            let angOk = (0..<4).allSatisfy { i in abs(180 - turnDeg(V[(i + 3) % 4], V[i], V[(i + 1) % 4]) - 90) <= Tuning.rectAngle }
            if angOk {
                var sx: CGFloat = 0, sy: CGFloat = 0
                for i in 0..<4 { let a = atan2(closed[i + 1].y - closed[i].y, closed[i + 1].x - closed[i].x) * 4; sx += cos(a); sy += sin(a) }
                var th = atan2(sy, sx) / 4; if abs(th) * 180 / .pi <= Tuning.axisSnapDeg { th = 0 }
                let R = rot(V, th), xs = R.map { $0.x }.sorted(), ys = R.map { $0.y }.sorted()
                let x0 = (xs[0] + xs[1]) / 2, x1 = (xs[2] + xs[3]) / 2, y0 = (ys[0] + ys[1]) / 2, y1 = (ys[2] + ys[3]) / 2
                // 縦と横がほぼ同じなら正方形（4辺をぴったり同じ長さに）
                let w = x1 - x0, h = y1 - y0, sq = min(w, h) / max(w, h) >= Tuning.squareLen
                let a: CGFloat = sq ? (w + h) / 4 : w / 2, b: CGFloat = sq ? a : h / 2, ox = (x0 + x1) / 2, oy = (y0 + y1) / 2
                let c = [P(x: ox - a, y: oy - b), P(x: ox + a, y: oy - b), P(x: ox + a, y: oy + b), P(x: ox - a, y: oy + b), P(x: ox - a, y: oy - b)].map { unrot($0, th) }
                return (sq ? "square" : "rectangle", densify(c))
            }
            // 平行四辺形: 向かい合う辺がどちらもほぼ平行 → ぴったり平行・同じ長さに。縦横に近い辺は縦横に
            let E: [P] = (0..<4).map { i in P(x: closed[i + 1].x - closed[i].x, y: closed[i + 1].y - closed[i].y) }
            func gap(_ a: P, _ b: P) -> CGFloat {   // 向かい合う辺の向きの差（度）
                let cosv: CGFloat = -(a.x * b.x + a.y * b.y) / hypot(a.x, a.y) / hypot(b.x, b.y)
                return acos(max(-1, min(1, cosv))) * 180 / .pi
            }
            func par(_ a: P, _ b: P) -> Bool {
                let la = hypot(a.x, a.y), lb = hypot(b.x, b.y)
                return gap(a, b) <= Tuning.paraAngle && min(la, lb) / max(la, lb) >= Tuning.paraLen
            }
            if par(E[0], E[2]) && par(E[1], E[3]) {
                let a = snapVec(P(x: (E[0].x - E[2].x) / 2, y: (E[0].y - E[2].y) / 2))
                let b = snapVec(P(x: (E[1].x - E[3].x) / 2, y: (E[1].y - E[3].y) / 2))
                let o = centroid(V)
                func corner(_ i: CGFloat, _ j: CGFloat) -> P { P(x: o.x + (i * a.x + j * b.x) / 2, y: o.y + (i * a.y + j * b.y) / 2) }
                return ("parallelogram", densify([corner(-1, -1), corner(1, -1), corner(1, 1), corner(-1, 1), corner(-1, -1)]))
            }
            let g0 = gap(E[0], E[2]), g1 = gap(E[1], E[3])
            if min(g0, g1) <= Tuning.trapAngle { return ("trapezoid", densify(trapezoid(g0 <= g1 ? V : [V[1], V[2], V[3], V[0]]))) }
            return ("", [])
        }
        if m == 3 { return ("triangle", densify(closed)) }
        // 五角形・六角形は、正五角形・正六角形に近いときだけ（いびつなものには直さない）
        let o = centroid(V), step = 2 * CGFloat.pi / CGFloat(m)
        var R: CGFloat = 0; for q in V { R += dist(q, o) / CGFloat(m) }
        let turn = (V[0].x - o.x) * (V[1].y - o.y) - (V[0].y - o.y) * (V[1].x - o.x), dir: CGFloat = turn < 0 ? -1 : 1
        var sx: CGFloat = 0, sy: CGFloat = 0
        for i in 0..<m { let t = atan2(V[i].y - o.y, V[i].x - o.x) - dir * CGFloat(i) * step; sx += cos(t); sy += sin(t) }
        let t0 = atan2(sy, sx)
        var G: [P] = []
        for i in 0..<m { let t = t0 + dir * CGFloat(i) * step; G.append(P(x: o.x + R * cos(t), y: o.y + R * sin(t))) }
        for i in 0..<m where dist(V[i], G[i]) > Tuning.regular * R { return ("", []) }
        return (m == 5 ? "pentagon" : "hexagon", densify(G + [G[0]]))
    }
    // 台形: V[0]V[1] と V[2]V[3] がほぼ平行 → ぴったり平行に（縦横に近ければ縦横に）。左右がほぼ同じなら等脚台形、脚がほぼ垂直なら垂直に
    static func trapezoid(_ V: [P]) -> [P] {
        var u = snapVec(P(x: V[1].x - V[0].x + V[2].x - V[3].x, y: V[1].y - V[0].y + V[2].y - V[3].y))   // 2本の平行な辺の向きの平均（長い方が効く）
        let L = hypot(u.x, u.y); u = P(x: u.x / L, y: u.y / L); let n = P(x: -u.y, y: u.x)
        var x: [CGFloat] = V.map { $0.x * u.x + $0.y * u.y }
        let y: [CGFloat] = V.map { $0.x * n.x + $0.y * n.y }
        let ya = (y[0] + y[1]) / 2, yb = (y[2] + y[3]) / 2, h = abs(yb - ya), tol = h * tan(Tuning.trapRight * .pi / 180)
        let dl = x[3] - x[0], dr = x[1] - x[2]   // 左右の脚の、内側への入り（同じ符号なら左右対称の向き）
        if abs(dl) <= tol { let k = (x[0] + x[3]) / 2; x[0] = k; x[3] = k }
        else if abs(dr) <= tol { let k = (x[1] + x[2]) / 2; x[1] = k; x[2] = k }
        else if dl * dr > 0, abs(atan2(h, dl) - atan2(h, dr)) * 180 / .pi <= Tuning.trapEven {
            let c = (x[0] + x[1] + x[2] + x[3]) / 4, a = (x[1] - x[0]) / 2, b = (x[2] - x[3]) / 2
            x[0] = c - a; x[1] = c + a; x[2] = c + b; x[3] = c - b
        }
        func at(_ i: Int, _ t: CGFloat) -> P { P(x: x[i] * u.x + t * n.x, y: x[i] * u.y + t * n.y) }
        return [at(0, ya), at(1, ya), at(2, yb), at(3, yb), at(0, ya)]
    }
    static func ring(_ c: P, _ a: CGFloat, _ b: CGFloat, _ ang: CGFloat, _ n: Int = 96) -> [P] {
        let ca = cos(ang), sa = sin(ang)
        return (0...n).map { i in let t = CGFloat(i) / CGFloat(n) * 2 * .pi, x = a * cos(t), y = b * sin(t); return P(x: c.x + x * ca - y * sa, y: c.y + x * sa + y * ca) }
    }

    // 点の列が中心 c のまわりを回った角度（向き付き）
    static func turned(_ p: [P], _ c: P) -> CGFloat {
        var sweep: CGFloat = 0, prev = atan2(p[0].y - c.y, p[0].x - c.x)
        for q in p { let t = atan2(q.y - c.y, q.x - c.x); var d = t - prev; while d > .pi { d -= 2 * .pi }; while d < -.pi { d += 2 * .pi }; sweep += d; prev = t }
        return sweep
    }
    static func recognize(_ raw: [P]) -> (kind: String, pts: [P])? {
        guard raw.count >= 6 else { return nil }
        var x0 = CGFloat.infinity, y0 = CGFloat.infinity, x1 = -CGFloat.infinity, y1 = -CGFloat.infinity
        for q in raw { x0 = min(x0, q.x); y0 = min(y0, q.y); x1 = max(x1, q.x); y1 = max(y1, q.y) }
        let size = max(x1 - x0, y1 - y0); if size < Tuning.minSize { return nil }
        let p = resample(raw, 96), chord = dist(p[0], p[p.count - 1])
        if chord < Tuning.closeGap * size + 2 * Tuning.noise {
            let c = fitCircle(p), e = fitEllipse(p)
            if let poly = polygon(p, size, min(c?.rms ?? .infinity, e?.rms ?? .infinity)) { return poly.0.isEmpty ? nil : (poly.0, poly.1) }
            // 中心のまわりをほぼ一周していること（短い弧を往復しただけで巨大な円になっていた。Astra A60）
            let circleOk = c.map { $0.rms < Tuning.circleRms * $0.r + Tuning.noise && abs(turned(p, $0.c)) >= Tuning.minTurn } ?? false
            let ellipseOk = e.map { $0.rms < Tuning.ellipseRms * (($0.a + $0.b) / 2) + Tuning.noise && abs(turned(p, $0.c)) >= Tuning.minTurn } ?? false
            if ellipseOk, let e, e.b / e.a <= Tuning.circleRatio, c == nil || e.rms < Tuning.ellipseGain * c!.rms { return ("ellipse", ring(e.c, e.a, e.b, e.ang)) }
            if circleOk, let c { return ("circle", ring(c.c, c.r, c.r, 0)) }
            if ellipseOk, let e, e.b / e.a > Tuning.circleRatio { let r = (e.a + e.b) / 2; return ("circle", ring(e.c, r, r, 0)) }
            return nil
        }
        let sag = sagitta(p)
        if sag < Tuning.lineDev * chord + Tuning.noise { return ("line", [raw[0], snapLine(raw[0], raw[raw.count - 1])]) }
        if sag < Tuning.minSag * chord + Tuning.noise { return nil }
        if twoLines(p) { return nil }
        let pb = fitParabola(p), c = fitCircle(p)
        let pbOk = pb.map { $0.rms / chord < Tuning.openRms } ?? false, arcOk = c.map { $0.rms / chord < Tuning.openRms } ?? false   // 放物線・円弧にはぶれの許容を足さない（小さい字が曲線に化けるため）
        if arcOk, let c, !pbOk || c.rms < Tuning.arcWin * pb!.rms {
            var sweep: CGFloat = 0, prev = atan2(p[0].y - c.c.y, p[0].x - c.c.x)
            for q in p { let t = atan2(q.y - c.c.y, q.x - c.c.x); var d = t - prev; while d > .pi { d -= 2 * .pi }; while d < -.pi { d += 2 * .pi }; sweep += d; prev = t }
            if abs(sweep) > 1.9 * .pi { return nil }
            let t0 = atan2(p[0].y - c.c.y, p[0].x - c.c.x)
            return ("arc", (0...64).map { i in let t = t0 + sweep * CGFloat(i) / 64; return P(x: c.c.x + c.r * cos(t), y: c.c.y + c.r * sin(t)) })
        }
        if pbOk, let pb { return ("parabola", parabolaPts(pb)) }
        return nil
    }
}
