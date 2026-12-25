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

    func point(_ t: CGFloat) -> CGPoint {
        let u = 1 - t
        let a = u * u * u, b = 3 * u * u * t, c = 3 * u * t * t, d = t * t * t
        return CGPoint(x: a * start.x + b * control1.x + c * control2.x + d * end.x,
                       y: a * start.y + b * control1.y + c * control2.y + d * end.y)
    }

    /// The curve from its start to the point at `t`.
    func upTo(_ t: CGFloat) -> SchemaCurve {
        func mid(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }
        let a = mid(start, control1), b = mid(control1, control2), c = mid(control2, end)
        return SchemaCurve(start: start, control1: a, control2: mid(a, b), end: mid(mid(a, b), mid(b, c)))
    }

    fileprivate static func back(from p: CGPoint, away c: CGPoint, _ d: CGFloat) -> CGPoint {
        let l = hypot(p.x - c.x, p.y - c.y)
        return l > 0 ? CGPoint(x: p.x + (p.x - c.x) / l * d, y: p.y + (p.y - c.y) / l * d) : p
    }

    /// Near enough for a speed: the length of sixteen chords.
    var length: CGFloat {
        var sum: CGFloat = 0, last = start
        for i in 1...16 {
            let p = point(CGFloat(i) / 16)
            sum += hypot(p.x - last.x, p.y - last.y)
            last = p
        }
        return sum
    }
}

/// A curve with its ends under the tables (`SchemaCurve.path(under:)`), measured: where the point at a distance from
/// its start is.
struct SchemaTrack {
    private static let pieces = 64
    private var points: [CGPoint], at: [CGFloat] = [0]
    var length: CGFloat { at.last ?? 0 }

    init(_ curve: SchemaCurve, under d: CGFloat) {
        points = [SchemaCurve.back(from: curve.start, away: curve.control1, d)]
        points += (0...Self.pieces).map { curve.point(CGFloat($0) / CGFloat(Self.pieces)) }
        points.append(SchemaCurve.back(from: curve.end, away: curve.control2, d))
        for i in 1..<points.count { at.append(at[i - 1] + hypot(points[i].x - points[i - 1].x, points[i].y - points[i - 1].y)) }
    }

    func point(at distance: CGFloat) -> CGPoint {
        let (i, k) = place(distance), a = points[i], b = points[i + 1]
        return CGPoint(x: a.x + (b.x - a.x) * k, y: a.y + (b.y - a.y) * k)
    }

    /// The same place as the curve's own `t`: 0 and 1 while it is under a table.
    func t(at distance: CGFloat) -> CGFloat {
        let (i, k) = place(distance)
        return min(max((CGFloat(i - 1) + k) / CGFloat(Self.pieces), 0), 1)
    }

    /// The piece a distance falls in and how far along it.
    private func place(_ distance: CGFloat) -> (Int, CGFloat) {
        guard distance > 0 else { return (0, 0) }
        guard let i = at.firstIndex(where: { $0 >= distance }), i > 0 else { return (points.count - 2, 1) }
        let l = at[i] - at[i - 1]
        return (i - 1, l > 0 ? (distance - at[i - 1]) / l : 0)
    }
}

/// The movement on the Schema Map's marked relations: each line draws itself when it is marked with a dot at its tip,
/// which pulls the line's other dots out of the first table behind it. When the line joins its two tables the dots are
/// already spread along it, and go on the same way at their own pace: the two are one movement. On a path that is from its first table to its
/// last, one relation after another; on the selected table's relations, from the column that holds the key to the one
/// it references, so a relation that leaves the table is told from one that arrives. A dot comes out from under a
/// table and goes in under the other: none appears or fades half way.
///
/// It is all Core Animation on layers over the canvas: the map itself is not drawn again at every frame. The canvas
/// draws the marked lines (exports and pictures have them too); while they draw themselves it leaves them plain.
@MainActor
final class SchemaMapFlow {
    struct Line: Equatable {
        /// The relation's: the dots of a line go on where they are when it changes its shape.
        var id: Int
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
    /// How a line's dots go. Kept while the line is marked: a table dragged changes the line's shape at every move of
    /// the pointer, and its dots stay as far along it as they were, whatever its length is now.
    struct Motion: Equatable {
        /// As many as it had when it was marked: one more or one less would come up or vanish half way.
        var dots: Int
        /// How long a dot takes from one table to the other.
        var time: Double
        /// When the first dot left its table; the others leave after it, evenly.
        var left: Double
        /// When the line starts to draw itself and when it is drawn. Nil for a line that came to the map later.
        var draws: ClosedRange<Double>?

        /// A line that draws itself: at the end of it its first dot has just been from one table to the other.
        init(dots: Int, time: Double, draws: ClosedRange<Double>) {
            self.dots = dots; self.time = time; self.draws = draws
            left = draws.upperBound - time
        }

        init(dots: Int, time: Double, left: Double) {
            self.dots = dots; self.time = time; self.left = left
        }

        /// The line is longer or shorter: the same pace on it, from where the dots are.
        mutating func change(time new: Double, now: Double) {
            guard new != time else { return }
            if let d = draws, now < d.upperBound { left = d.upperBound - new } else { left = now - (now - left) / time * new }
            time = new
        }

        /// The rounds a dot has made at a moment, with the part of the one it is in; below zero, it has not left.
        func rounds(of dot: Int, at t: Double) -> Double { (t - left) / time - Double(dot) / Double(max(dots, 1)) }
    }
    private var motions: [Int: Motion] = [:]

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
            motions = [:]
            scene = nil
        }
        let intro = drawing
        // The end of the drawing changes what is on the layers with the scene as it was.
        if new == scene, intro == (root.name == "intro"), colours == [colour, ground] { return }
        scene = new
        colours = [colour, ground]
        root.name = intro ? "intro" : nil
        root.sublayers = nil
        root.mask = nil
        guard !new.lines.isEmpty else { motions = [:]; return }
        follow(new.lines, now: CACurrentMediaTime(), intro: intro)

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
        if intro { addLines(new, colour: colour, sharp: sharp) }
        addDots(new, colour: colour, ground: ground, sharp: sharp)
    }

    func clear() {
        guard mark != nil || root.superlayer != nil else { return }
        introTask?.cancel()
        introTask = nil
        introEnds = 0
        mark = nil
        motions = [:]
        scene = nil
        root.sublayers = nil
        root.removeFromSuperlayer()
    }

    /// How far the tip of a line is from its start at `u` (0...1) of its drawing: it leaves at the dots' own pace,
    /// `steady` (what they cover in the time of the drawing), hurries, and arrives at that pace again.
    nonisolated static func tip(_ u: CGFloat, length: CGFloat, steady: CGFloat) -> CGFloat {
        let u = min(max(u, 0), 1), u2 = u * u, u3 = u2 * u
        return length * (3 * u2 - 2 * u3) + steady * (2 * u3 - 3 * u2 + u)
    }

    /// The moments of a drawing that are worked out; Core Animation fills in between.
    private static let moments = (0...24).map { CGFloat($0) / 24 }

    /// How long a dot takes to run a whole line.
    private static func crossing(_ length: CGFloat) -> Double { Double(max(length, 40) / speed) }

    /// Brings `motions` to the lines there are now.
    private func follow(_ lines: [Line], now: Double, intro: Bool) {
        let draw = Self.stepTime((lines.map(\.step).max() ?? 0) + 1)
        let fresh = lines.filter { motions[$0.id] == nil }
        let kept = lines.reduce(0) { $0 + (motions[$1.id]?.dots ?? 0) }
        let counts = Self.dots(fresh.map(\.curve.length), cap: max(Self.dotCap - kept, 0))
        var next: [Int: Motion] = [:]
        for (l, n) in zip(fresh, counts) {
            let time = Self.crossing(l.curve.length), from = began + Double(l.step) * draw
            next[l.id] = intro ? Motion(dots: n, time: time, draws: from...(from + draw)) : Motion(dots: n, time: time, left: now)
        }
        for l in lines {
            guard var m = motions[l.id] else { continue }
            m.change(time: Self.crossing(l.curve.length), now: now)
            next[l.id] = m
        }
        motions = next
    }

    private func addLines(_ s: Scene, colour: CGColor, sharp: CGFloat) {
        for l in s.lines {
            guard let m = motions[l.id], let draws = m.draws else { continue }
            let time = draws.upperBound - draws.lowerBound
            let shape = CAShapeLayer()
            shape.contentsScale = sharp
            shape.path = l.curve.path
            shape.fillColor = nil
            shape.strokeColor = colour
            shape.lineWidth = s.lineWidth
            // A round cap would mark the table a line has not left yet.
            shape.lineCap = .butt
            // As far as its first dot is. The path itself and not `strokeEnd`, whose measure along a curve is not
            // quite its length: the line would show past the dot.
            let track = SchemaTrack(l.curve, under: s.dot)
            let steady = track.length * CGFloat(time / m.time)
            let a = CAKeyframeAnimation(keyPath: "path")
            a.values = Self.moments.map { l.curve.upTo(track.t(at: Self.tip($0, length: track.length, steady: steady))).path }
            a.duration = time
            a.beginTime = draws.lowerBound
            a.fillMode = .backwards
            shape.add(a, forKey: "draw")
            root.addSublayer(shape)
        }
    }

    /// Each dot is a ring: the line's colour round a hole of the map's background (`ground`). The first goes at the
    /// tip of its line while it draws itself and the others come out after it, evenly; from then on they go round.
    /// On a line that came to the map later they leave one after another. Every time is a fixed one, so that the
    /// layers made again (the drawing over, a table dragged, another appearance) go on where the ones before were.
    private func addDots(_ s: Scene, colour: CGColor, ground: CGColor, sharp: CGFloat) {
        for l in s.lines {
            guard let m = motions[l.id], m.dots > 0 else { continue }
            let path = l.curve.path(under: s.dot)
            let track = SchemaTrack(l.curve, under: s.dot)
            for i in 0..<m.dots {
                let dot = CALayer()
                dot.contentsScale = sharp
                dot.bounds = CGRect(x: 0, y: 0, width: s.dot, height: s.dot)
                dot.cornerRadius = s.dot / 2
                dot.backgroundColor = ground
                dot.borderColor = colour
                dot.borderWidth = s.dot * 0.26
                dot.position = l.curve.start
                dot.opacity = 0
                let behind = Double(i) / Double(m.dots)
                if let draws = m.draws {
                    let time = draws.upperBound - draws.lowerBound
                    let steady = track.length * CGFloat(time / m.time), gap = track.length * CGFloat(behind)
                    let pull = CAKeyframeAnimation(keyPath: "position")
                    pull.values = Self.moments.map { track.point(at: Self.tip($0, length: track.length, steady: steady) - gap) }
                    let out = Self.shown(pull, time)
                    out.beginTime = draws.lowerBound
                    dot.add(out, forKey: "out")
                }
                let run = CAKeyframeAnimation(keyPath: "position")
                run.path = path
                run.calculationMode = .paced
                let round = Self.shown(run, m.time)
                round.repeatCount = .infinity
                round.isRemovedOnCompletion = false
                round.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 60, preferred: 30)
                // From where the pull leaves it, or from its table.
                let leaves = m.left + m.time * behind
                round.beginTime = max(leaves, m.draws?.upperBound ?? leaves)
                round.timeOffset = m.rounds(of: i, at: round.beginTime) * m.time
                dot.add(round, forKey: "flow")
                root.addSublayer(dot)
            }
        }
    }

    /// A dot's movement with the dot in sight: it is unseen before it leaves.
    private static func shown(_ move: CAAnimation, _ time: Double) -> CAAnimationGroup {
        let show = CABasicAnimation(keyPath: "opacity")
        show.fromValue = 1
        show.toValue = 1
        let both = CAAnimationGroup()
        both.animations = [move, show]
        both.duration = time
        return both
    }
}
