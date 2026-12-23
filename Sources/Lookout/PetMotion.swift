import Foundation
import simd

enum PetMood: String, CaseIterable, Sendable { case idle, ready, listening, speaking, thinking, working, question, success, failure, greeting }

/// Only numeric gesture targets cross to the renderer. No conversation text,
/// user defaults, speech recognizer, or network work on the rendering queue.
struct PetExpression: Sendable {
    var smile = 0.0
    var energy = 0.0
    var tilt = 0.0
    var intensity = 1.0
    var report: PetMood?
    var yawnTime: Double?
}

struct PetPose {
    let time: Double
    let mood: PetMood
    let elapsed: Double
    let lip: LipPose
    var touch: PetTouch = .init()
    var dock: Double = 0
    var expression = PetExpression()
}

/// Immutable at the hand-off to the render queue. Coordinates refer to the
/// whole square viewport, in AppKit orientation (up is positive).
struct PetTouch: Sendable {
    var active = false
    var affection = 0.0
    fileprivate var hovering = false
    fileprivate var gaze = SIMD2<Double>.zero
    fileprivate var perk = 0.0
    fileprivate var glove = 0.0
    fileprivate var tail = 0.0
}

/// A stroke needs a change in direction. Just crossing the window once,
/// jittering over a pixel or returning after a drag should not count.
struct PetTouchTracker {
    private var entered: Double?
    private var lastInside: Double?
    private var gloveEntered: Double?
    private var anchor = SIMD2<Double>.zero
    private var direction = SIMD2<Double>.zero
    private var movedAt = 0.0
    private var rubbedAt: Double?
    private var lastSample: Double?
    private var warmth = 0.0

    mutating func sample(x: Double, y: Double, inside: Bool, time: Double) -> PetTouch {
        var touch = PetTouch()
        let elapsed = max(0, time - (lastSample ?? time))
        lastSample = time
        if elapsed > 0.4 { warmth = 0; rubbedAt = nil }
        if inside && x.isFinite && y.isFinite {
            let point = SIMD2(x, y)
            if entered == nil || time - (lastInside ?? time) > 0.4 {
                entered = time
                gloveEntered = nil
                direction = .zero
                anchor = point
            }
            lastInside = time
            touch.hovering = true
            // The two eyes are centred well to the right of the viewport.
            touch.gaze = SIMD2(tanh((x - 0.62) * 7), tanh((y - 0.76) * 4.8))
            touch.perk = exp(-pow((time - (entered ?? time) - 0.11) / 0.12, 2))
            // Pause over the raised glove for a single answering fist bump.
            if x > 0.72 && y > 0.46 {
                gloveEntered = gloveEntered ?? time
                let progress = min(1, max(0, (time - (gloveEntered ?? time) - 0.16) / 0.48))
                touch.glove = pow(sin(.pi * progress), 2)
            } else {
                gloveEntered = nil
            }
            if x < 0.34 { touch.tail = 1 }

            let delta = point - anchor
            if simd_length_squared(delta) >= 0.034 * 0.034 {
                let stroke = simd_normalize(delta)
                if time - movedAt < 0.46 && simd_dot(direction, stroke) < -0.45 {
                    rubbedAt = time
                }
                movedAt = time
                direction = stroke
                anchor = point
            }
        } else {
            entered = nil
        }

        if let last = rubbedAt {
            let age = time - last
            warmth = age < 0.42 ? min(1, warmth + elapsed / 0.15) : max(0, warmth - elapsed / 0.57)
            touch.affection = warmth * warmth * (3 - 2 * warmth)
            if age >= 1.3 { rubbedAt = nil }
        }
        // Maintain the fast drawing cadence while the joints settle.
        touch.active = touch.hovering || time - (lastInside ?? -.infinity) < 0.48 || rubbedAt != nil
        return touch
    }
}

struct RooPart: Codable {
    let name, parent: String
    let pivot: [Float]
    let count, indices: Int
}
struct RooMesh {
    let parts: [RooPart]
    let ranges: [(vertices: Range<Int>, triangles: Range<Int>)]
    enum Problem: Error { case invalidGeometry, missingResources, noGPU }
    init(data: Data) throws {
        guard data.count > 8, data.prefix(4) == Data("ROO3".utf8) else { throw Problem.invalidGeometry }
        let n = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset:4,as:UInt32.self) })
        guard n > 0, n < data.count-8 else { throw Problem.invalidGeometry }
        parts = try JSONDecoder().decode([RooPart].self,from:data.subdata(in:8..<(8+n)))
        var offset = 8+n, slices = [(Range<Int>,Range<Int>)]()
        let names = Set(parts.map(\.name))
        guard parts.count == names.count, names.contains("Head") else { throw Problem.invalidGeometry }
        for part in parts {
            guard part.count > 0, part.count < 500000, part.indices > 0, part.indices < 3000000,
                  part.indices%3 == 0, part.pivot.count == 3, part.parent.isEmpty || names.contains(part.parent) else {
                throw Problem.invalidGeometry
            }
            let middle = offset + part.count*112, end = middle + part.indices*4
            guard end <= data.count else { throw Problem.invalidGeometry }
            slices.append((offset..<middle, middle..<end))
            offset = end
        }
        guard offset == data.count else { throw Problem.invalidGeometry }
        ranges = slices
    }
}

struct RooFrame {
    var matrices: [String:simd_float4x4] = [:]
    var weights = SIMD4<Float>.zero // jaw, round, wide, blink
    var smile: Float = 0
    var shadow: Float = 1
}

private struct Gesture {
    var nod = 0.0, turn = 0.0, tilt = 0.0, high = 0.0, low = 0.0
    var ear = 0.0, perk = 0.0, wrist = 0.0, grin = 0.0, lean = 0.0, squint = 0.0
    var tail = 0.0
    mutating func ease(to b: Gesture, by u: Double) {
        for k in [\Gesture.nod, \.turn, \.tilt, \.high, \.low, \.ear, \.perk, \.wrist, \.grin, \.lean, \.squint, \.tail] {
            self[keyPath:k] += (b[keyPath:k] - self[keyPath:k]) * u
        }
    }

    mutating func react(to touch: PetTouch, mood: PetMood, time: Double) {
        // The task gesture and speaking pose keep priority. The jaw, muzzle
        // and lip clock are never driven by the mouse.
        let amount = (mood == .idle || mood == .ready) ? 1.0 : (mood == .speaking ? 0.62 : 0.42)
        let joy = touch.affection
        if touch.hovering {
            let look = amount * (1 - 0.78 * joy)
            turn += look * 0.205 * touch.gaze.x
            nod += look * (0.14 * touch.gaze.y + 0.07 * touch.perk)
            tilt += look * (0.095 * touch.gaze.x - 0.044)
            lean += look * 0.034 * touch.gaze.x
            ear += look * (0.16 + 0.25 * touch.perk)
            perk += look * (0.09 + 0.11 * touch.perk)
            grin += look * 0.26
            high -= look * (0.09 + 0.26 * touch.glove)
            wrist += look * 0.12 * touch.glove
            tail += touch.tail * (0.1 + 0.064 * sin(10 * time))
        }
        if joy > 0 {
            let strength = joy * amount
            let sway = sin(8.3 * time)
            let bounce = sin(16.6 * time)
            tilt += strength * (0.125 * sway + 0.047)
            nod += strength * (0.08 + 0.06 * bounce)
            lean += strength * 0.042 * sin(8.3 * time - 0.55)
            squint = max(squint, joy * (0.95 + 0.05 * bounce))
            grin += ((mood == .speaking ? 0.40 : 1.0) - grin) * joy
            ear += strength * (0.13 + 0.24 * sin(16.6 * time - 0.7))
            perk += strength * (0.08 + 0.21 * sin(16.6 * time - 1.2))
            high += strength * (0.18 * sway - 0.12)
            low += strength * (-0.2 * sway - 0.23)
            wrist += strength * 0.22 * bounce
            tail += strength * (0.065 + 0.06 * sway)
        }
    }
}

/// One set of poses for the Mac view, offline movie and editable Blender keys.
/// Use the voice sample directly. Only the slower body gestures have inertia.
struct RooAnimator {
    private var prior: Double?
    private var state = Gesture()

    mutating func sample(_ pose:PetPose, parts:[RooPart], still:Bool = false) -> RooFrame {
        let t = pose.time, a = pose.elapsed
        let dt = min(0.2, max(0, t - (prior ?? t-1/30)))
        prior = t
        var g = Gesture()
        let speaking = pose.mood == .speaking
        var lip = speaking ? pose.lip : .rest
        let expression = pose.expression
        // A spoken task update uses that announcement's gesture, even when
        // another agent finishes during the same sentence.
        let action = speaking ? expression.report ?? .speaking : pose.mood
        let accent = expression.intensity
        func bump(_ x:Double,_ width:Double) -> Double { exp(-pow(x/width,2)) }
        func pulse(_ x:Double, _ begin:Double, _ end:Double) -> Double {
            let f = min(1,max(0,(x-begin)/(end-begin)))
            return f*f*(3-2*f)
        }
        switch action {
        case .idle: g.high = 0.076 + 0.03*sin(t*1.08)
        case .ready: g.ear = 0.06; g.perk = 0.035; g.grin = 0.20
        case .listening:
            g.ear = 0.49 + 0.10*bump(a-0.15,0.12); g.perk = 0.22
            g.tilt = 0.175 + 0.041*sin(a*2.3); g.high = 0.44; g.low = -0.21
            g.nod = -0.075 - 0.064*bump(a-0.26,0.21); g.lean = -0.04; g.turn = -0.042
        case .speaking:
            g.nod = -0.042*sin(4.6*a) - 0.046*lip.open
            g.ear = 0.075 + 0.041*sin(4.6*a-0.3)
            g.perk = 0.028; g.tilt = 0.042*sin(2.6*a)
            g.high = -0.142*sin(3.7*a) - 0.12*lip.open
            g.low = -0.086+0.096*sin(a*3.1+1.9)
            g.wrist = 0.089*sin(a*3.7+0.6); g.grin = 0.16
        case .thinking:
            g.turn = -0.107; g.nod = 0.083; g.tilt = -0.117; g.ear = -0.096
            g.perk = 0.197; g.high = -0.22; g.low = -0.83; g.wrist = -0.34
        case .working:
            // Bring both gloves up on receipt, jab and let the ears settle
            // a few frames after the arm. Only the scanning glance loops.
            let guardUp = pulse(a,0,0.25) * (1 - pulse(a,0.66,1.16))
            let jab = bump(a-0.5,0.14)
            g.turn = -0.085+0.064*sin(a*1.42); g.nod = -0.086-0.035*sin(a*2)
            g.high = 0.247 - 0.42*guardUp - 0.26*jab
            g.low = -0.69*guardUp; g.wrist = -0.24*jab
            g.lean = -0.044*jab; g.nod += 0.125*guardUp
            g.ear = 0.044 + 0.26*bump(a-0.62,0.19); g.perk = 0.132 + 0.11*guardUp
            g.grin = 0.43*guardUp
        case .question:
            g.ear = 0.27; g.perk = -0.051; g.tilt = -0.172 - 0.06*bump(a-0.42,0.21)
            g.high = -0.41-0.087*cos(a*3.4); g.wrist = 0.18; g.turn = 0.044
        case .success:
            let reach = pulse(a,0,0.38)*(1-pulse(a,0.87,1.38))
            let hit = bump(a-0.45,0.105)
            g.low = -1.075*reach - 0.076*hit; g.high = -0.034*reach - 0.106*hit
            g.wrist = -0.14*reach; g.ear = 0.12-0.28*hit
            g.grin = 0.98; g.squint = pulse(a,0.22,0.4)*(1-pulse(a,0.69,0.94))
            g.nod = 0.105*reach-0.13*bump(a-1.28,0.21); g.tilt = -0.05
            g.tail = 0.096*reach + 0.046*hit
        case .failure:
            g.nod = -0.17; g.ear = -0.28; g.perk = -0.34; g.grin = -0.50
            g.high = 0.52; g.low = 0.088; g.turn = 0.08*sin(a*5)*exp(-a*0.5)
        case .greeting:
            let wave = pulse(a,0,0.3)*(1-pulse(a,1.5,2.35))
            g.grin = 0.79; g.high = wave*(-0.29+0.135*sin(a*9.8))
            g.wrist = 0.24*sin(a*9.8+0.7)*wave; g.tilt = 0.104*wave
            g.nod = -0.11*bump(a-0.49,0.17); g.ear = 0.16*wave
        }
        if action == .success || action == .failure || action == .question || action == .working {
            // Keep important events recognizable even with subdued delivery.
            // Emotional colour must never turn a failed task into a victory.
            let amplitude = 0.58 + 0.42*accent
            g.high *= amplitude; g.low *= amplitude; g.ear *= amplitude; g.perk *= amplitude
            g.grin *= amplitude; g.squint *= amplitude; g.tilt *= amplitude
            if speaking {
                g.nod -= (0.032*sin(4.6*a) + 0.041*lip.open) * amplitude
                g.wrist += 0.072*lip.open
                g.perk += 0.043*sin(4.6*a-0.45)
            }
        } else if action == .speaking || action == .ready || action == .idle || action == .greeting {
            let amount = accent * (speaking ? 1 : 0.44)
            let energy = expression.energy * amount
            let beat = speaking ? lip.open : 0.0
            g.grin += amount * expression.smile
            g.tilt += amount * expression.tilt
            g.nod += energy * (0.105 - 0.078*beat)
            g.ear += energy * (0.32 + 0.12*beat)
            g.perk += energy * (0.25 + 0.16*beat)
            g.high -= energy * (0.36 + 0.13*beat)
            g.low -= max(0, energy) * (0.29 + 0.14*beat)
            g.wrist += energy * 0.20*beat
            if energy > 0 {
                g.tail += energy*(0.07 + 0.05*sin(a*7.2))
                g.squint += 0.54*energy*bump(a-0.31,0.14)
            }
        }
        // The only non-speech mouth animation is a silent yawn at rest.
        // Clearing the rest timer or starting to talk immediately releases the jaw.
        if let s = expression.yawnTime, (pose.mood == .idle || pose.mood == .ready),
           !pose.touch.active {
            let droop = pulse(s,0,0.98)*(1-pulse(s,4.4,5.2))
            let yawn = pulse(s,1.12,2.03)*(1-pulse(s,2.22,3.12))
            let stretch = pulse(s,0.96,1.75)*(1-pulse(s,2.35,3.36))
            let wake = bump(s-4.96,0.19)
            g.ear = -0.40*droop + 0.27*wake
            g.perk = -0.32*droop + 0.21*bump(s-5.07,0.23)
            g.nod = -0.19*droop + 0.38*stretch + 0.076*wake
            g.tilt = 0.135*droop - 0.076*stretch
            g.squint = min(1, 0.95*droop + 0.16*stretch)
            g.low = -0.79*stretch
            g.high = 0.42*droop - 0.18*stretch
            g.wrist = -0.24*stretch
            g.grin = 0.18*wake
            lip = LipPose(open:0.92*yawn, round:0.68*yawn, wide:0)
        }
        if pose.touch.active { g.react(to: pose.touch, mood: pose.mood, time: t) }
        state.ease(to:g,by:1-exp(-dt*(pose.mood == .listening ? 19 : 12)))
        g = still ? Gesture() : state
        // Lean the body behind the screen edge, keeping the face tilted out
        // toward the user. The gloves brace the edge above and below the head.
        let dock = max(0, min(1, pose.dock))
        if dock > 0 {
            g.tilt += 1.09 * dock
            g.turn -= 0.19 * dock
            g.lean *= 1 - dock * 0.75
            g.high = (1 - 0.76 * dock) * g.high + 0.27 * dock
            g.low = (1 - 0.86 * dock) * g.low - 2.53 * dock
            g.grin += 0.15 * dock
        }
        let k = still ? 0.0 : 1.0
        let wave = k*sin(t*1.91)
        let tick = k*bump(t.truncatingRemainder(dividingBy:7.3)-3.67,0.14)
        let phase = t.truncatingRemainder(dividingBy:8.8)
        let blink = k*max(g.squint,bump(phase-2.21,0.067),bump(phase-5.93,0.074),0.85*bump(phase-6.25,0.065))
        var frame = RooFrame()
        frame.weights = SIMD4(Float(lip.open),Float(lip.round),Float(lip.wide),Float(blink))
        frame.smile = Float(min(1,max(-0.62,g.grin)))
        func mat(_ x:Double = 0,_ y:Double = 0,_ z:Double = 0,dy:Double = 0) -> simd_float4x4 {
            let rot = simd_quatf(angle:Float(z),axis:[0,0,1]) * simd_quatf(angle:Float(y),axis:[0,1,0]) * simd_quatf(angle:Float(x),axis:[1,0,0])
            var matrix = simd_float4x4(rot)
            matrix.columns.3.y = Float(dy)
            return matrix
        }
        let local = [
            "Chest":mat(0,0,g.lean+0.004*wave,dy:-10*wave),
            "Head":mat(g.nod+0.009*wave,g.turn,g.tilt+k*0.013*sin(t*1.33)),
            "ArmHigh":mat(0,0,g.high+0.013*wave),
            "ArmLow":mat(0,0,g.low+0.008*wave),
            "GloveHigh":mat(0,0,g.wrist),
            "GloveLow":mat(0,0,g.wrist*0.65),
            "EarLeft":mat(0.02*wave,0,g.ear+0.13*tick),
            "EarRight":mat(-0.02*wave,0,-g.perk-0.061*tick),
            "Tail":mat(0,0,g.tail+k*0.006*sin(t*1.53))
        ]
        func resolve(_ name:String) -> simd_float4x4 {
            if name.isEmpty { return matrix_identity_float4x4 }
            if let found = frame.matrices[name] { return found }
            guard let part = parts.first(where:{$0.name == name}) else { return matrix_identity_float4x4 }
            let pivot = SIMD4<Float>(part.pivot[0],part.pivot[1],part.pivot[2],0)
            var m = local[name] ?? matrix_identity_float4x4
            m.columns.3 += pivot - m*pivot
            frame.matrices[name] = matrix_identity_float4x4
            let world = resolve(part.parent) * m
            frame.matrices[name] = world
            return world
        }
        for part in parts { _ = resolve(part.name) }
        if dock > 0 {
            let pivot = SIMD4<Float>(1920,1150,0,0)
            var root = mat(0, 0,-1.59*dock)
            root.columns.3 += pivot - root*pivot + SIMD4<Float>(1020, 620, 0, 0) * Float(dock)
            for part in parts {
                if let m = frame.matrices[part.name] { frame.matrices[part.name] = root * m }
            }
            frame.shadow = Float(1-dock)
        }
        return frame
    }
}
