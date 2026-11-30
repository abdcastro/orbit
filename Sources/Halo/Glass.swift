import SwiftUI

/// Halo's glass: a blend between Apple's clear and regular Liquid Glass, set by the
/// transparency slider in the menu bar (Settings.glassStrength).
struct GlassMix: Equatable {
    let strength: Double
    static var current: GlassMix { GlassMix(strength: Settings.glassStrength) }

    /// The clear layer carries the low end and fades out as the frosted layer takes over,
    /// so full strength is exactly the regular glass.
    var clearOpacity: Double { strength >= 0.999 ? 0 : min(1, 2 * (1 - strength)) }
    var regularOpacity: Double { strength <= 0.001 ? 0 : strength }
}

extension View {
    /// Puts Halo's glass behind the view, in `shape`.
    /// `tint` (0…1) washes the glass with white.
    func haloGlass<S: Shape>(in shape: S, mix: GlassMix = .current, tint: Double = 0) -> some View {
        background {
            ZStack {
                if mix.clearOpacity > 0 {
                    Color.clear.glassEffect(Glass.clear.tint(tint > 0 ? .white.opacity(tint) : nil), in: shape)
                        .opacity(mix.clearOpacity)
                }
                if mix.regularOpacity > 0 {
                    Color.clear.glassEffect(Glass.regular.tint(tint > 0 ? .white.opacity(tint) : nil), in: shape)
                        .opacity(mix.regularOpacity)
                }
            }
        }
    }

    /// Text and icon colour on glass: white in dark mode, near-black in light mode.
    func haloInk() -> some View { modifier(HaloInk()) }
}

struct HaloInk: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .foregroundStyle(scheme == .dark ? Color.white : Color.black.opacity(0.82))
            .shadow(color: scheme == .dark ? .black.opacity(0.35) : .white.opacity(0.45), radius: 1.5, y: 0.5)
    }
}
