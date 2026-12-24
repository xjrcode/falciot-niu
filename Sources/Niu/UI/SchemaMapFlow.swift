import AppKit
import QuartzCore

/// A relation's curve on the map, in the map's own coordinates: from the column that holds the key to the one it
/// references.
struct SchemaCurve: Equatable {
    var start: CGPoint, control1: CGPoint, control2: CGPoint, end: CGPoint

    var reversed: SchemaCurve { SchemaCurve(start: end, control1: control2, control2: control1, end: start) }

    var path: CGPath {
        let p = CGMutablePath()
        p.move(to: start)
        p.addCurve(to: end, control1: control1, control2: control2)
        return p
    }

    /// The curve with a straight piece of `d` before its start and after its end: under the tables it joins, since a
    /// relation leaves a table and arrives at one at right angles to its side.
    func path(under d: CGFloat) -> CGPath {
        let p = CGMutablePath()
        p.move(to: Self.back(from: start, away: control1, d))
        p.addLine(to: start)
        p.addCurve(to: end, control1: control1, control2: control2)
        p.addLine(to: Self.back(from: end, away: control2, d))
        return p
    }

    private static func back(from p: CGPoint, away c: CGPoint, _ d: CGFloat) -> CGPoint {
        let l = hypot(p.x - c.x, p.y - c.y)
        return l > 0 ? CGPoint(x: p.x + (p.x - c.x) / l * d, y: p.y + (p.y - c.y) / l * d) : p
    }

    /// Near enough for a speed: the length of sixteen chords.
    var length: CGFloat {
        var sum: CGFloat = 0, last = start
        for i in 1...16 {
            let t = CGFloat(i) / 16, u = 1 - t
            let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
            let p = CGPoint(x: a * start.x + b * control1.x + c * control2.x + d * end.x,
                            y: a * start.y + b * control1.y + c * control2.y + d * end.y)
            sum += hypot(p.x - last.x, p.y - last.y)
            last = p
        }
        return sum
    }
}

/// The movement on the Schema Map's marked relations: each line draws itself when it is marked and, once it joins its
/// two tables, dots leave the first one and run along it the same way. On a path that is from its first table to its
/// last, one relation after another; on the selected table's relations, from the column that holds the key to the one
/// it references, so a relation that leaves the table is told from one that arrives. A dot comes out from under a
/// table and goes in under the other: none appears or fades half way.
///
/// It is all Core Animation on layers over the canvas: the map itself is not drawn again at every frame. The canvas
/// draws the marked lines (exports and pictures have them too); while they draw themselves it leaves them plain.
@MainActor
final class SchemaMapFlow {
    struct Line: Equatable {
        /// The way the line draws itself and the dots go.
        var curve: SchemaCurve
        /// When it starts: after this many others.
        var step: Int
    }

    /// What the layers show. Laid out again only when it changes; panning and zooming only move `root`.
    struct Scene: Equatable {
        var lines: [Line]
        /// The tables, which cover the lines and the dots that pass under them.
        var tables: [CGRect]
        var lineWidth: CGFloat
        var dot: CGFloat
        /// A table is being dragged: no dots until it is let go.
        var moving: Bool
        var dark: Bool
    }

    /// Points of the map a dot covers in a second, and the space between two dots of one line.
    nonisolated static let speed: CGFloat = 70
    nonisolated static let spacing: CGFloat = 130
    /// A table that everything references has hundreds of relations: past this many dots, one a line, and none for
    /// the lines past it.
    nonisolated static let dotCap = 120

    private let root = CALayer()
    private var scene: Scene?
    /// The line's and the background's, as last drawn: another appearance changes them with the same scene.
    private var colours: [CGColor] = []
    /// What is marked. The lines draw themselves when it changes, not when the map moves under them.
    private var mark: String?
    private var began: CFTimeInterval = 0
    private var introEnds: CFTimeInterval = 0
    private var introTask: Task<Void, Never>?
    /// When the first dots leave their table: when the lines are drawn, and again when a line changes its shape (a
    /// table let go, other columns), so that no dot is ever put half way.
    private var flowBegan: CFTimeInterval = 0

    /// The marked lines are drawing themselves: the canvas leaves them plain until they are done.
    var drawing: Bool { CACurrentMediaTime() < introEnds }

    init() {
        root.anchorPoint = .zero
        root.zPosition = 1
    }

    /// How long one line takes to draw itself: a long path does not take longer than a second and a half.
    static func stepTime(_ steps: Int) -> CFTimeInterval { min(0.35, 1.5 / Double(max(steps, 1))) }

    /// How many dots each line has, by its length and within `cap` for all of them.
    nonisolated static func dots(_ lengths: [CGFloat], cap: Int = dotCap) -> [Int] {
        let wanted = lengths.map { max(1, Int(($0 / spacing).rounded())) }
        if wanted.reduce(0, +) <= cap { return wanted }
        return lengths.indices.map { $0 < cap ? 1 : 0 }
    }

    /// How long the dots of each line wait: on a path those of a relation leave when the first one of the relation
    /// before arrives, sooner on a long path so that all of it moves within `longestWait`.
    nonisolated static let longestWait: Double = 3
    nonisolated static func waits(_ times: [Double], steps: [Int]) -> [Double] {
        var longest: [Int: Double] = [:]
        for (t, s) in zip(times, steps) { longest[s] = max(longest[s] ?? 0, t) }
        var at: [Int: Double] = [:], sum = 0.0
        for s in longest.keys.sorted() { at[s] = sum; sum += longest[s] ?? 0 }
        let last = at.values.max() ?? 0
        let k = last > longestWait ? longestWait / last : 1
        return steps.map { (at[$0] ?? 0) * k }
    }

    func update(on host: CALayer, mark: String?, scene next: @autoclosure () -> Scene, offset: CGPoint, scale: CGFloat, backing: CGFloat, colour: CGColor, ground: CGColor, redraw: @escaping @MainActor () -> Void) {
        guard let mark else { clear(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if root.superlayer !== host { host.addSublayer(root); scene = nil }
        root.setAffineTransform(CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: offset.x, ty: offset.y))

        let new = next()
        if mark != self.mark {
            self.mark = mark
            began = CACurrentMediaTime()
            let steps = (new.lines.map(\.step).max() ?? 0) + 1
            introEnds = new.lines.isEmpty ? 0 : began + Self.stepTime(steps) * Double(steps)
            introTask?.cancel()
            let wait = introEnds - began
            introTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(max(wait, 0) + 0.02))
                guard !Task.isCancelled else { return }
                redraw()
            }
            flowBegan = max(introEnds, began)
            scene = nil
        }
        let intro = drawing
        if !intro, let old = scene, old.moving != new.moving || old.lines != new.lines { flowBegan = CACurrentMediaTime() }
        // The end of the drawing changes what is on the layers with the scene as it was.
        if new == scene, intro == (root.name == "intro"), colours == [colour, ground] { return }
        scene = new
        colours = [colour, ground]
        root.name = intro ? "intro" : nil
        root.sublayers = nil
        root.mask = nil
        guard intro || !new.moving, !new.lines.isEmpty else { return }

        var box = CGRect.null
        for t in new.tables { box = box.union(t) }
        let hole = CGMutablePath()
        hole.addRect(box.insetBy(dx: -400, dy: -400))
        // Drawn one by one and not as a union: tables do not overlap unless one was dragged over another.
        for t in new.tables { hole.addRect(t) }
        let mask = CAShapeLayer()
        mask.path = hole
        mask.fillRule = .evenOdd
        root.mask = mask
        let sharp = backing * max(1, scale)
        intro ? addLines(new, colour: colour, sharp: sharp) : addDots(new, colour: colour, ground: ground, sharp: sharp)
    }

    func clear() {
        guard mark != nil || root.superlayer != nil else { return }
        introTask?.cancel()
        introTask = nil
        introEnds = 0
        mark = nil
        scene = nil
        root.sublayers = nil
        root.removeFromSuperlayer()
    }

    private func addLines(_ s: Scene, colour: CGColor, sharp: CGFloat) {
        let time = Self.stepTime((s.lines.map(\.step).max() ?? 0) + 1)
        for l in s.lines {
            let shape = CAShapeLayer()
            shape.contentsScale = sharp
            shape.path = l.curve.path
            shape.fillColor = nil
            shape.strokeColor = colour
            shape.lineWidth = s.lineWidth
            shape.lineCap = .round
            let a = CABasicAnimation(keyPath: "strokeEnd")
            a.fromValue = 0
            a.toValue = 1
            a.duration = time
            a.beginTime = began + Double(l.step) * time
            a.fillMode = .backwards
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            shape.add(a, forKey: "draw")
            root.addSublayer(shape)
        }
    }

    /// Each dot is a ring: the line's colour round a hole of the map's background (`ground`). They leave one after
    /// another, evenly, until the line has all of its own.
    private func addDots(_ s: Scene, colour: CGColor, ground: CGColor, sharp: CGFloat) {
        let lengths = s.lines.map(\.curve.length)
        let times = lengths.map { Double(max($0, 40) / Self.speed) }
        let counts = Self.dots(lengths), waits = Self.waits(times, steps: s.lines.map(\.step))
        for (n, l) in s.lines.enumerated() where counts[n] > 0 {
            let time = times[n], count = counts[n]
            let path = l.curve.path(under: s.dot)
            for i in 0..<count {
                let dot = CALayer()
                dot.contentsScale = sharp
                dot.bounds = CGRect(x: 0, y: 0, width: s.dot, height: s.dot)
                dot.cornerRadius = s.dot / 2
                dot.backgroundColor = ground
                dot.borderColor = colour
                dot.borderWidth = s.dot * 0.26
                dot.position = l.curve.start
                dot.opacity = 0
                let move = CAKeyframeAnimation(keyPath: "position")
                move.path = path
                move.calculationMode = .paced
                // Unseen until it leaves.
                let show = CABasicAnimation(keyPath: "opacity")
                show.fromValue = 1
                show.toValue = 1
                let both = CAAnimationGroup()
                both.animations = [move, show]
                both.duration = time
                both.repeatCount = .infinity
                both.beginTime = flowBegan + waits[n] + time * Double(i) / Double(count)
                both.isRemovedOnCompletion = false
                both.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 60, preferred: 30)
                dot.add(both, forKey: "flow")
                root.addSublayer(dot)
            }
        }
    }
}
