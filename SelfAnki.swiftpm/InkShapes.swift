import CoreGraphics
import Foundation

// 描いて止めると図形になる。中身（Web）の app/shapes.mjs を Swift に写したもの（数字・手順は同じ。変えるときは両方を変える）
// 直線・円・楕円・放物線・円弧・多角形（三角形・四角形・五角形。直角の四角形は長方形にそろえる）。当てはまらなければ nil
// 円に近い楕円は円にする（意図せず楕円になるのを避ける）
enum InkShapes {
    struct Tuning {
        // 入力は画面の上の大きさ（pt）。noise＝大きさに関係なく許す手のぶれ（小さく書いた図形が割合の基準だけでは外れていた。本人 12/15）
        static let noise: CGFloat = 0.6, minTurn: CGFloat = 1.6 * .pi
        static let minSize: CGFloat = 10, lineDev: CGFloat = 0.045, closeGap: CGFloat = 0.22
        static let circleRms: CGFloat = 0.075, circleRatio: CGFloat = 0.80, ellipseRms: CGFloat = 0.06, ellipseGain: CGFloat = 0.55
        static let openRms: CGFloat = 0.03, minSag: CGFloat = 0.07, arcWin: CGFloat = 0.9, axisSnapDeg: CGFloat = 6
        static let polyEps: CGFloat = 0.05, polyTurn: CGFloat = 45, polyEdge: CGFloat = 0.06, rectAngle: CGFloat = 15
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
    static func polygon(_ p: [P], _ size: CGFloat) -> (String, [P])? {
        let n = p.count; var far = 0, fd: CGFloat = 0
        for i in 1..<n { let d = dist(p[0], p[i]); if d > fd { fd = d; far = i } }
        let q = p + [p[0]], eps = Tuning.polyEps * size + Tuning.noise; var idx = [0]
        dpIdx(q, 0, far, eps, &idx); idx.append(far); dpIdx(q, far, n, eps, &idx)
        var v = idx.map { q[$0] }
        var changed = true
        while changed && v.count > 3 {
            changed = false
            for i in 0..<v.count {
                let a = v[(i - 1 + v.count) % v.count], b = v[i], c = v[(i + 1) % v.count]
                if turnDeg(a, b, c) < Tuning.polyTurn { v.remove(at: i); changed = true; break }
            }
        }
        if v.count < 3 || v.count > 5 { return nil }
        let closed = v + [v[0]]
        for pt in p { var m = CGFloat.infinity; for i in 1..<closed.count { m = min(m, ptSegD(pt, closed[i - 1], closed[i])) }; if m > Tuning.polyEdge * size + Tuning.noise { return nil } }
        for i in 1..<closed.count where dist(closed[i - 1], closed[i]) < 0.12 * size { return nil }
        if v.count == 4 {
            let angOk = (0..<4).allSatisfy { i in abs(180 - turnDeg(v[(i + 3) % 4], v[i], v[(i + 1) % 4]) - 90) <= Tuning.rectAngle }
            if angOk {
                var sx: CGFloat = 0, sy: CGFloat = 0
                for i in 0..<4 { let a = atan2(closed[i + 1].y - closed[i].y, closed[i + 1].x - closed[i].x) * 4; sx += cos(a); sy += sin(a) }
                var th = atan2(sy, sx) / 4; if abs(th) * 180 / .pi <= Tuning.axisSnapDeg { th = 0 }
                let R = rot(v, th), xs = R.map { $0.x }.sorted(), ys = R.map { $0.y }.sorted()
                let x0 = (xs[0] + xs[1]) / 2, x1 = (xs[2] + xs[3]) / 2, y0 = (ys[0] + ys[1]) / 2, y1 = (ys[2] + ys[3]) / 2
                let c = [P(x: x0, y: y0), P(x: x1, y: y0), P(x: x1, y: y1), P(x: x0, y: y1), P(x: x0, y: y0)].map { unrot($0, th) }
                return ("rectangle", densify(c))
            }
        }
        return (["", "", "", "triangle", "quadrilateral", "pentagon"][v.count], densify(closed))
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
            if let poly = polygon(p, size) { return (poly.0, poly.1) }
            let c = fitCircle(p), e = fitEllipse(p)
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
