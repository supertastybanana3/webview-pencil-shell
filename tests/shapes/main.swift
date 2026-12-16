// InkShapes.swift だけを Mac で動かして確かめる: swiftc -O SelfAnki.swiftpm/InkShapes.swift tests/shapes/main.swift -o t && ./t
import CoreGraphics
import Foundation
var seed: Int64 = 4242
func rnd() -> CGFloat { seed = (seed * 16807) % 2147483647; return CGFloat(seed) / 2147483647 }
func poly(_ P: [CGPoint]) -> [CGPoint] {
    var o: [CGPoint] = []
    for i in P.indices { let a = P[i], b = P[(i + 1) % P.count], k = max(6, Int(hypot(b.x - a.x, b.y - a.y) / 4)); for j in 0..<k { let t = CGFloat(j) / CGFloat(k); o.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) } }
    o.append(P[0]); return o
}
func jit(_ p: [CGPoint], _ w: CGFloat) -> [CGPoint] {
    let ph = rnd() * 6, f = 1.5 + rnd() * 2
    return p.enumerated().map { i, q in let t = CGFloat(i) / CGFloat(p.count); return CGPoint(x: q.x + w * sin(f * 6.28 * t + ph) + (rnd() - 0.5) * 0.6, y: q.y + w * cos(f * 6.28 * t + ph * 1.3) + (rnd() - 0.5) * 0.6) }
}
func para(_ lo: CGFloat, _ hi: CGFloat) -> [CGPoint] {
    let w = 100 + rnd() * 300, h = w * (0.25 + rnd() * 0.4), th = (lo + rnd() * (hi - lo)) * .pi / 180, s = h / tan(th) * (rnd() < 0.5 ? 1 : -1)
    func e() -> CGFloat { (rnd() - 0.5) * w * 0.04 }
    return jit(poly([CGPoint(x: 300 + e(), y: 300 + e()), CGPoint(x: 300 + w + e(), y: 300 + e()), CGPoint(x: 300 + w + s + e(), y: 300 - h + e()), CGPoint(x: 300 + s + e(), y: 300 - h + e())]), w * 0.008)
}
func ring(_ a: CGFloat, _ b: CGFloat, _ r: CGFloat) -> [CGPoint] { (0..<120).map { i in let t = CGFloat(i) / 119 * 2 * .pi, x = a * cos(t), y = b * sin(t); return CGPoint(x: 300 + x * cos(r) - y * sin(r), y: 300 + x * sin(r) + y * cos(r)) } }
var fail = false
func check(_ name: String, _ want: String, _ rate: Double, _ gen: () -> [CGPoint]) {
    var c: [String: Int] = [:]; for _ in 0..<300 { c[InkShapes.recognize(gen())?.kind ?? "nil", default: 0] += 1 }
    let ok = Double(c[want] ?? 0) / 300 >= rate; if !ok { fail = true }
    print(ok ? "OK" : "NG", name, c.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
}
check("parallelogram 25-35", "parallelogram", 0.95) { para(25, 35) }
check("parallelogram 35-45", "parallelogram", 0.95) { para(35, 45) }
check("parallelogram 45-55", "parallelogram", 0.95) { para(45, 55) }
check("parallelogram 55-65", "parallelogram", 0.95) { para(55, 65) }
check("circle", "circle", 0.97) { let a = 30 + rnd() * 100; return jit(ring(a, a * (0.93 + rnd() * 0.14), rnd() * 3), 1 + rnd() * 2) }
check("ellipse", "ellipse", 0.95) { let a = 60 + rnd() * 100; return jit(ring(a, a * (0.4 + rnd() * 0.3), rnd() * 3), 1 + rnd() * 2) }
check("rectangle", "rectangle", 0.95) { let w = 120 + rnd() * 200, h = w * (0.4 + rnd() * 0.4); return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 300 + w, y: 300), CGPoint(x: 300 + w, y: 300 + h), CGPoint(x: 300, y: 300 + h)]), 1.5) }
check("square", "square", 0.97) { let a = 60 + rnd() * 200, b = a * (0.92 + rnd() * 0.16); return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 300 + a, y: 300), CGPoint(x: 300 + a, y: 300 + b), CGPoint(x: 300, y: 300 + b)]), a * 0.008) }
check("trapezoid", "trapezoid", 0.9) { let w = 150 + rnd() * 150, h = 60 + rnd() * 60, i = w * (0.15 + rnd() * 0.2); return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 300 + w, y: 303), CGPoint(x: 300 + w - i, y: 300 - h), CGPoint(x: 300 + i, y: 298 - h)]), w * 0.006) }
check("right trapezoid", "trapezoid", 0.95) { let w = 150 + rnd() * 150, h = 60 + rnd() * 100; return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 300 + w, y: 302), CGPoint(x: 300 + w * 0.6, y: 300 - h), CGPoint(x: 303, y: 298 - h)]), w * 0.006) }
check("irregular quad stays handwritten", "nil", 0.97) { let k = rnd() * 20; return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 520 + k, y: 250), CGPoint(x: 470, y: 440 + k), CGPoint(x: 330, y: 400)]), 1.2) }
check("irregular pentagon stays handwritten", "nil", 0.95) { let k = rnd() * 15; return jit(poly([CGPoint(x: 300, y: 300), CGPoint(x: 420, y: 250 - k), CGPoint(x: 520 + k, y: 300), CGPoint(x: 500, y: 350), CGPoint(x: 330, y: 420)]), 1.2) }
check("regular hexagon", "hexagon", 0.8) { let r = 50 + rnd() * 60, a = rnd() * 6; return jit(poly((0..<6).map { CGPoint(x: 300 + r * cos(a + CGFloat($0) * .pi / 3), y: 300 + r * sin(a + CGFloat($0) * .pi / 3)) }), r * 0.01) }
check("triangle", "triangle", 0.95) { jit(poly([CGPoint(x: 300, y: 200), CGPoint(x: 400 + rnd() * 100, y: 220 + rnd() * 40), CGPoint(x: 330 + rnd() * 60, y: 320 + rnd() * 80)]), 1.5) }
check("line", "line", 0.93) { let L = 80 + rnd() * 300, t = rnd() * 6.28; return jit((0..<120).map { CGPoint(x: 300 + L * CGFloat($0) / 119 * cos(t), y: 300 + L * CGFloat($0) / 119 * sin(t)) }, 1.5) }
// でたらめな線で止まらない・数でない座標を返さない
var bad = 0, worst = 0.0
for k in 0..<6000 {
    let N = 2 + Int(rnd() * 198), mode = k % 6; var x: CGFloat = 100, y: CGFloat = 100, a = rnd() * 6; var p: [CGPoint] = []
    for i in 0..<N {
        switch mode {
        case 0: x += rnd() * 10 - 5; y += rnd() * 10 - 5
        case 1: x = 100 + 80 * abs((CGFloat(i) / CGFloat(N) * 4).truncatingRemainder(dividingBy: 2) - 1); y = 100
        case 2: x = 100; y = 100
        case 3: a += (rnd() - 0.5) * 0.8; x += 3 * cos(a); y += 3 * sin(a)
        case 4: x = 100 + CGFloat(i % 2) * 50; y = 100 + CGFloat(i % 3) * 30
        default: x = (rnd() * 3).rounded() * 40; y = (rnd() * 3).rounded() * 40
        }
        p.append(CGPoint(x: x, y: y))
    }
    let t0 = Date(); let r = InkShapes.recognize(p); worst = max(worst, Date().timeIntervalSince(t0))
    if let r, r.pts.contains(where: { !$0.x.isFinite || !$0.y.isFinite }) { bad += 1 }
}
print("random strokes: 6000, non-finite \(bad), slowest \(Int(worst * 1000)) ms"); if bad > 0 { fail = true }
exit(fail ? 1 : 0)
