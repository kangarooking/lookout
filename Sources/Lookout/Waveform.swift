import SwiftUI

struct Waveform: View {
    @ObservedObject var meter: Meter
    let voice: MossVoice
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced

    // Static envelope for the idle screen. During a session the voice level
    // and playback clock animate each group of pixels, off the audio thread.
    private static let envelope: [Int] = [
        0,0,0,0,0,0,0,0,0,1,0,1,2,3,2,2,1,0,1,2,
        3,2,3,5,7,5,4,3,3,4,4,3,2,1,2,1,1,0,1,2,
        3,4,3,2,3,5,3,3,4,5,6,8,8,10,9,9,7,5,4,3,
        2,3,4,5,3,3,2,1,1,2,3,2,2,1,2,1,0,1,2,3,
        4,5,5,4,4,4,3,2,1,0,1,1,0,0,0,0,0,0,0,0,
        0,0,0
    ]
    var body: some View {
        TimelineView(.animation(minimumInterval:1/24,paused:!live || reduced)) { frame in
            let power = live && !reduced ? min(1.0,max(0,meter.value,voice.petLipPose.open)) : 0
            let time = frame.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                let pet = min(w*0.268, h*1.02)
                ZStack {
                    Image(nsImage:Artwork.bitmap("Companion")).resizable().scaledToFit()
                        .frame(width:pet, height:pet)
                        .frame(width:pet, height:pet*0.492, alignment:.top)
                        .clipShape(Peek())
                        .position(x:w*0.792 - pet*0.142,
                                  y:h*0.5-pet*0.338 - power*2)
                    Canvas { context, size in
                        let columns = Self.envelope
                        let dx = (size.width-6)/CGFloat(columns.count-1)
                        let dy = min(dx, size.height/26.5)
                        let d = min(dx,dy)*0.71
                        var pixels = Path()
                        for (x,base) in columns.enumerated() {
                            let change = power * (sin(time*7.5+Double(x)*0.32)*0.27 + 0.06)
                            let top = (78...87).contains(x) ? min(base,4) :
                                min(10, Int(round(Double(base)*(1+change))))
                            let side = top == 0 ? d*0.62 : d
                            let left = 3+CGFloat(x)*dx-side/2
                            for row in -top...top {
                                let y = size.height/2+CGFloat(row)*dy-side/2
                                pixels.addRect(CGRect(x:left.rounded(),y:y.rounded(),
                                                      width:side.rounded(),height:side.rounded()))
                            }
                        }
                        context.fill(pixels,with:.color(.sea))
                    }
                }
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

// Round off the shoulders where the mascot peeks out from the wave.
private struct Peek: Shape {
    func path(in bounds:CGRect) -> Path {
        let w = bounds.width, h = bounds.height
        var p = Path()
        p.move(to:.zero)
        p.addLine(to:CGPoint(x:w, y:0))
        p.addLine(to:CGPoint(x:w, y:h*0.82))
        p.addQuadCurve(to:CGPoint(x:w*0.635, y:h*0.92),
                       control:CGPoint(x:w*0.80,y:h*1.00))
        p.addCurve(to:CGPoint(x:w*0.52,y:h*0.99),
                   control1:CGPoint(x:w*0.58,y:h*0.94), control2:CGPoint(x:w*0.55,y:h*1.02))
        p.addQuadCurve(to:CGPoint(x:w*0.52,y:h*0.82),control:CGPoint(x:w*0.48,y:h*0.97))
        p.addLine(to:CGPoint(x:0,y:h*0.82))
        p.closeSubpath()
        return p
    }
}
