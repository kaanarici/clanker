import ComputahLiveCore
import SwiftUI

// Design prototypes for the glass tool family, rendered as filmstrips by the design shots. Nothing here
// is wired into the app yet: these are for choosing a direction.
//
// - Frost: to point something out, the rest of the screen frosts over and the target stays clear.
// - Glass label: the cursor stretches into a glass capsule; the words come into focus, tethered to the target.
// - Pressed well: a confirm presses a recessed well round the button; a ring counts down; Tab presses it in.
// - Shards: a helper agent is a coloured shard flicked off the orb, with a name tag that grows and tucks away.

/// A plain app window to point at: a list with one row that matters and a button.
struct ProtoAppWindow: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                ForEach([Color(red: 1, green: 0.37, blue: 0.34), Color(red: 1, green: 0.74, blue: 0.18), Color(red: 0.16, green: 0.78, blue: 0.25)], id: \.self) {
                    Circle().fill($0).frame(width: 11, height: 11)
                }
                Spacer()
                Text("Trips").font(.system(size: 13, weight: .semibold)).foregroundStyle(.black.opacity(0.75))
                Spacer()
                Color.clear.frame(width: 50, height: 1)
            }
            .padding(.horizontal, 14).frame(height: 38)
            Divider()
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(["Upcoming", "Past", "Saved"], id: \.self) {
                        Text($0).font(.system(size: 12.5)).foregroundStyle(.black.opacity(0.6))
                    }
                }
                .padding(14).frame(width: 120, alignment: .leading).frame(maxHeight: .infinity, alignment: .top)
                .background(Color.black.opacity(0.035))
                VStack(alignment: .leading, spacing: 0) {
                    row("Lisbon", "Fri 14 Mar · TP 238", highlight: false)
                    row("Boarding pass", "Seat 14A · Gate 12", highlight: true)
                    row("Hotel Alfama", "3 nights", highlight: false)
                    Spacer()
                    HStack {
                        Spacer()
                        Text("Check in")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 112, height: 32)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color(red: 0.16, green: 0.45, blue: 0.98)))
                    }
                    .padding(16)
                }
            }
        }
        .frame(width: 470, height: 290)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.white))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.16), radius: 18, y: 10)
        .environment(\.colorScheme, .light)
    }

    private func row(_ title: String, _ detail: String, highlight: Bool) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 6).fill(Color(red: 0.86, green: 0.9, blue: 1)).frame(width: 30, height: 30)
                .overlay(Image(systemName: highlight ? "airplane" : "calendar").font(.system(size: 12)).foregroundStyle(Color(red: 0.16, green: 0.45, blue: 0.98)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.black.opacity(0.85))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.black.opacity(0.5))
            }
            Spacer()
        }
        .padding(.horizontal, 14).frame(height: 52)
    }

    /// Where things are, in the window's own coordinates (for pointing).
    static let size = CGSize(width: 470, height: 290)
    static let passRow = CGRect(x: 124, y: 92, width: 336, height: 48)
    static let checkIn = CGRect(x: 342, y: 242, width: 112, height: 32)
}

/// A scene: wallpaper, the window centred, and something drawn over it.
struct ProtoScene<Overlay: View>: View {
    static var size: CGSize { CGSize(width: 640, height: 400) }
    static var windowOrigin: CGPoint { CGPoint(x: 85, y: 55) }
    let overlay: Overlay

    init(@ViewBuilder overlay: () -> Overlay) { self.overlay = overlay() }

    var body: some View {
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.86, green: 0.91, blue: 0.98), Color(red: 0.97, green: 0.93, blue: 0.88)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            ProtoAppWindow().offset(x: Self.windowOrigin.x, y: Self.windowOrigin.y)
            overlay
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipped()
    }

    /// A window-space rect in scene coordinates.
    static func inScene(_ r: CGRect) -> CGRect { r.offsetBy(dx: windowOrigin.x, dy: windowOrigin.y) }
}

enum ProtoEase {
    static func out(_ t: Double) -> Double { let c = min(1, max(0, t)); return 1 - pow(1 - c, 3) }
    static func inOut(_ t: Double) -> Double { let c = min(1, max(0, t)); return c * c * (3 - 2 * c) }
}

// MARK: Frost

/// The rest of the screen frosts over (blur + a pearl veil) and the target stays crystal clear inside
/// a hole that irises in from the whole screen, with a thin glass rim lifting it.
struct ProtoFrost: View {
    let t: Double       // 0…1
    let target: CGRect  // scene coordinates

    var body: some View {
        let e = ProtoEase.out(t)
        let size = ProtoScene<EmptyView>.size
        let full = CGRect(origin: .zero, size: size).insetBy(dx: -40, dy: -40)
        let hole = CGRect(x: full.minX + (target.minX - 10 - full.minX) * e, y: full.minY + (target.minY - 10 - full.minY) * e,
                          width: full.width + (target.width + 20 - full.width) * e, height: full.height + (target.height + 20 - full.height) * e)
        let radius = 16 * e + 2
        ZStack(alignment: .topLeading) {
            ProtoScene { EmptyView() }   // the sharp screen, seen through the clear hole
            ProtoScene { EmptyView() }
                .blur(radius: 14 * e)
                .overlay(Color(red: 0.97, green: 0.98, blue: 1).opacity(0.42 * e))
                .mask {
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                            .frame(width: hole.width, height: hole.height)
                            .offset(x: hole.minX, y: hole.minY)
                            .blur(radius: 3)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
            // The clear window onto the target: a thin glass rim catching light.
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.35)], startPoint: .top, endPoint: .bottom), lineWidth: 1.5)
                .frame(width: hole.width, height: hole.height)
                .shadow(color: .black.opacity(0.18 * e), radius: 14, y: 6)
                .offset(x: hole.minX, y: hole.minY)
                .opacity(e)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

// MARK: Glass label

/// The cursor's body stretches into a glass capsule beside the target; the words come into focus one
/// by one; a soft tether runs from the capsule back to the target.
struct ProtoGlassLabel: View {
    let t: Double          // 0…1
    let target: CGPoint    // scene coordinates
    let text: String

    var body: some View {
        let size = ProtoScene<EmptyView>.size
        let grow = ProtoEase.out((t - 0.12) / 0.35)
        let words = text.split(separator: " ").map(String.init)
        let capsule = CGSize(width: 28 + (160 - 28) * grow, height: 36)
        let origin = CGPoint(x: target.x + 34, y: target.y + 26)
        ZStack(alignment: .topLeading) {
            // The tether: target dot, a soft curve to the capsule.
            Canvas { ctx, _ in
                let a = ProtoEase.out((t - 0.3) / 0.3)
                guard a > 0 else { return }
                var p = Path()
                p.move(to: target)
                p.addQuadCurve(to: CGPoint(x: origin.x + 4, y: origin.y + capsule.height / 2), control: CGPoint(x: target.x + 4, y: origin.y + capsule.height / 2))
                ctx.stroke(p.trimmedPath(from: 0, to: a), with: .color(Color(red: 0.2, green: 0.45, blue: 0.95).opacity(0.7)), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                ctx.fill(Path(ellipseIn: CGRect(x: target.x - 3.5, y: target.y - 3.5, width: 7, height: 7)), with: .color(Color(red: 0.2, green: 0.45, blue: 0.95)))
            }
            .frame(width: size.width, height: size.height)
            // The capsule: frosted glass with a bright rim.
            HStack(spacing: 4) {
                ForEach(Array(words.enumerated()), id: \.offset) { i, w in
                    let f = ProtoEase.out((t - 0.42 - Double(i) * 0.09) / 0.22)
                    Text(w).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(white: 0.1))
                        .blur(radius: 6 * (1 - f)).opacity(f)
                }
            }
            .padding(.horizontal, 14)
            .frame(width: capsule.width, height: capsule.height, alignment: .leading)
            .clipped()
            .background {
                Capsule().fill(.white.opacity(0.78))
                    .overlay(Capsule().strokeBorder(LinearGradient(colors: [.white, .white.opacity(0.3)], startPoint: .top, endPoint: .bottom), lineWidth: 1))
                    .shadow(color: Color(red: 0.1, green: 0.25, blue: 0.6).opacity(0.22), radius: 12, y: 6)
            }
            .scaleEffect(x: 0.6 + 0.4 * grow, y: 0.6 + 0.4 * grow, anchor: .topLeading)
            .opacity(grow)
            .offset(x: origin.x, y: origin.y)
            // The cursor, stretching toward where the capsule grows, then settling.
            Canvas { ctx, _ in
                let stretch = sin(.pi * min(1, max(0, (t - 0.08) / 0.3)))
                var s = CursorState(positionCG: target, visible: true)
                s.velocityCG = CGPoint(x: 2600 * stretch, y: 1700 * stretch)
                AgentCursorRenderer.draw(in: &ctx, at: CGPoint(x: target.x + 6, y: target.y + 4), state: s, time: 0.4)
            }
            .frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

// MARK: Pressed well

/// A recessed well round the button to approve, like the Dock icon's: a ring round its rim counts down;
/// pressing Tab presses the button down into the well; a check and a soft glow say it went through.
struct ProtoPressedWell: View {
    let t: Double          // 0…1 (0.0–0.6 waiting, 0.62 press, then confirmed)
    let button: CGRect     // scene coordinates

    var body: some View {
        let size = ProtoScene<EmptyView>.size
        let appear = ProtoEase.out(t / 0.18)
        let countdown = min(1, t / 0.6)
        let press = t > 0.6 ? sin(.pi * min(1, (t - 0.6) / 0.16)) : 0
        let done = ProtoEase.out((t - 0.66) / 0.2)
        let well = button.insetBy(dx: -9, dy: -9)
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        ZStack(alignment: .topLeading) {
            // The well: pressed into the window, dark under its top rim, lit along its lower lip.
            shape.fill(Color(red: 0.88, green: 0.91, blue: 0.97))
                .overlay(shape.strokeBorder(LinearGradient(colors: [.black.opacity(0.28), .clear, .white], startPoint: .top, endPoint: .bottom), lineWidth: 2.5).blur(radius: 1))
                .frame(width: well.width, height: well.height)
                .offset(x: well.minX, y: well.minY)
                .opacity(appear)
            // Countdown ring along the rim.
            shape.trim(from: 0, to: countdown)
                .stroke(Color(red: 0.16, green: 0.45, blue: 0.98).opacity(0.85 * (1 - done)), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: well.width - 2, height: well.height - 2)
                .offset(x: well.minX + 1, y: well.minY + 1)
                .opacity(appear)
            // The button, sitting in the well; Tab presses it down.
            Group {
                if done > 0.5 {
                    Label("Checked in", systemImage: "checkmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                } else {
                    Text("Check in").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                }
            }
            .frame(width: button.width, height: button.height)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(done > 0.5 ? Color(red: 0.2, green: 0.72, blue: 0.42) : Color(red: 0.16, green: 0.45, blue: 0.98)))
            .shadow(color: .black.opacity(0.25 * (1 - press)), radius: 3 * (1 - press), y: 2 * (1 - press))
            .scaleEffect(1 - 0.05 * press)
            .offset(x: button.minX, y: button.minY + 2 * press)
            .shadow(color: Color(red: 0.2, green: 0.72, blue: 0.42).opacity(0.5 * done * (1 - done)), radius: 16)
            // The key hint, quietly under the well.
            HStack(spacing: 5) {
                Text("tab").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Color(white: 0.25))
                    .padding(.horizontal, 6).frame(height: 18)
                    .background(RoundedRectangle(cornerRadius: 5).fill(.white).shadow(color: .black.opacity(0.2), radius: 0, y: 1 - press))
                    .offset(y: press)
                Text("to check in").font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color(white: 0.3))
            }
            .offset(x: well.minX + 6, y: well.maxY + 8)
            .opacity(appear * (1 - done))
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}

// MARK: Shards

/// A helper agent: a shard flicked off the orb, tinted its own colour, with a glass name tag that grows
/// out under it, holds, and tucks back in as it flies to work.
struct ProtoShard: View {
    let t: Double                   // 0…1
    let orb: CGPoint                // scene coordinates of the orb's centre
    let destination: CGPoint
    let name: String
    let hue: Angle                  // turns the blue marble into the helper's colour
    let tag: Color

    var body: some View {
        let size = ProtoScene<EmptyView>.size
        let fly = ProtoEase.inOut((t - 0.12) / 0.5)
        let p = CGPoint(x: orb.x + (destination.x - orb.x) * fly, y: orb.y + (destination.y - orb.y) * fly - 60 * sin(.pi * fly))
        let pop = ProtoEase.out(t / 0.12)
        let tagGrow = ProtoEase.out((t - 0.18) / 0.18) * (1 - ProtoEase.inOut((t - 0.72) / 0.18))
        ZStack(alignment: .topLeading) {
            LuminousVoiceOrbView(voiceLevel: 0.2, isListening: false, phase: 0.8, size: 54, animated: false, bare: true)
                .environment(\.liveStaticRender, true)
                .opacity(1 - 0.25 * fly * (1 - ProtoEase.out((t - 0.85) / 0.15)))
                .position(orb)
            Canvas { ctx, _ in
                var s = CursorState(positionCG: p, visible: true)
                let v = (t > 0.12 && t < 0.62) ? 1400 * sin(.pi * (t - 0.12) / 0.5) : 0
                s.velocityCG = CGPoint(x: (destination.x - orb.x) / 300 * v, y: (destination.y - orb.y) / 300 * v)
                ctx.drawLayer { l in
                    l.addFilter(.hueRotation(hue))
                    l.translateBy(x: p.x, y: p.y)
                    l.scaleBy(x: 0.4 + 0.6 * pop, y: 0.4 + 0.6 * pop)
                    AgentCursorRenderer.draw(in: &l, at: .zero, state: s, time: 0.3)
                }
            }
            .frame(width: size.width, height: size.height)
            // Name tag in the helper's colour, under the cursor.
            HStack(spacing: 5) {
                Circle().fill(.white).frame(width: 5, height: 5)
                Text(name).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 9).frame(height: 22)
            .background(Capsule().fill(tag).shadow(color: tag.opacity(0.45), radius: 8, y: 3))
            .scaleEffect(0.5 + 0.5 * tagGrow, anchor: .topLeading)
            .opacity(tagGrow)
            .offset(x: p.x + 10, y: p.y + 22)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
    }
}
