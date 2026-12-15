import ComputahLiveCore
import SwiftUI

/// The agent cursor's home is inside the orb. While the agent works the cursor is out on screen and
/// the orb is plain; when the task ends it flies back into the orb and becomes its mark again.
@MainActor
final class CursorHome: ObservableObject {
    static let shared = CursorHome()

    /// The cursor is resting inside the orb (the orb shows it as its mark).
    /// Bumped whenever the cursor's plans change, to cancel a pending trip home.
    var homeGeneration = 0
    @Published var isHome = true
    /// The composer is showing the orb (docked or listening), so there is somewhere to fly home to.
    @Published var orbVisible = false
    /// Where the orb's centre is, in global CG points, while it is on screen.
    var orbCenterCG: CGPoint?
    /// When the on-screen cursor starts fading (engine time). -inf means already gone.
    @Published var fadeStart: Double? = -.infinity
    var fadeDuration: Double = CursorRetirement.fadeSec
}

/// The cursor resting on the orb: the same pointer at the same size, lying on the glass with its body
/// centred and a soft shadow on the surface. The on-screen cursor lands exactly here, so swapping
/// between them is instant and seamless: no crossfade, never two cursors at once.
struct ResidentCursorMark: View {
    @ObservedObject var home = CursorHome.shared
    let orbSize: CGFloat
    var animated = true

    var body: some View {
        Group {
            if home.isHome {
                TimelineView(.animation(minimumInterval: 1 / 30, paused: !animated)) { tl in
                    Canvas { ctx, size in
                        let k = orbSize / 58
                        let off = AgentCursorRenderer.bodyCentreOffset
                        ctx.translateBy(x: size.width / 2 - off.width * k, y: size.height / 2 - off.height * k)
                        ctx.scaleBy(x: k, y: k)
                        AgentCursorRenderer.draw(in: &ctx, at: .zero, state: CursorState(positionCG: .zero, visible: true),
                                                 time: tl.date.timeIntervalSinceReferenceDate)
                    }
                }
            }
        }
        .frame(width: orbSize, height: orbSize)
        .allowsHitTesting(false)
    }
}
