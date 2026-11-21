import SwiftUI

/// The single semantic surface primitive (DEPTH-03) — the one place a Hub surface's material,
/// fill, quiet edge, and elevation are composed. Every bounded surface in the
/// app resolves through here: `HubCard`, the deprecated `hubLiquid*`/`hubGlass*` adapters (they
/// delegate to `hubCard` → here), chips, fields, and the translucent chrome columns. Change the
/// look here and the whole app inherits it — no per-view depth formulas (that was the old,
/// scattered approach this refactor removes).
///
/// Content levels are opaque semantic fills. Liquid Glass is chrome-only on macOS 26
/// (`hubChromeMaterial` / `HubGlassBackdrop`); macOS 14/15 chrome uses AppKit vibrancy
/// via `HubShellBackground`. DS-07: no raw RGB — semantic `Palette` + neutral
/// `Highlight` opacities only.
public enum HubSurfaceLevel: Sendable {
    /// Translucent frosted chrome (icon rail / inspector columns). Flush; Liquid Glass on 26.
    case chrome
    /// Grouped opaque panel.
    case panel
    /// Bounded, resting card / list row — the default raised object.
    case card
    /// Strongly raised object (focused player, featured card, popover body).
    case raised
    /// Text field / input control.
    case field
    /// Compact chip.
    case chip

    public var cornerRadius: CGFloat {
        switch self {
        case .chrome: return 0
        case .panel: return HubDesignSystem.Radius.panel
        case .card: return HubDesignSystem.Radius.card
        case .raised: return HubDesignSystem.Radius.card
        case .field: return HubDesignSystem.Radius.row
        case .chip: return HubDesignSystem.Radius.chip
        }
    }

    var baseElevation: HubDesignSystem.Shadow {
        switch self {
        case .chrome, .panel, .field, .chip: return HubDesignSystem.Elevation.flat
        case .card: return HubDesignSystem.Elevation.low
        case .raised: return HubDesignSystem.Elevation.medium
        }
    }
}

/// Applies a `HubSurfaceLevel` + interactive `ControlState` as a coherent surface.
public struct HubSurface: ViewModifier {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private let level: HubSurfaceLevel
    private let state: HubDesignSystem.ControlState
    private let radiusOverride: CGFloat?

    public init(
        _ level: HubSurfaceLevel,
        state: HubDesignSystem.ControlState = .normal,
        cornerRadius: CGFloat? = nil
    ) {
        self.level = level
        self.state = state
        self.radiusOverride = cornerRadius
    }

    public func body(content: Content) -> some View {
        if level == .chrome {
            content.hubChromeMaterial()
        } else {
            let shape = RoundedRectangle(cornerRadius: radiusOverride ?? level.cornerRadius, style: .continuous)
            fallbackSurface(content: content, shape: shape)
        }
    }

    private func fallbackSurface(content: Content, shape: RoundedRectangle) -> some View {
        content
            .opacity(state == .disabled ? 0.62 : 1)
            .background { shape.fill(fillColor) }
            .background { subtleSheen(shape: shape) }
            .overlay { surfaceStroke(shape: shape) }
            .shadow(color: elevation.color, radius: elevation.radius, y: elevation.y)
    }

    private func subtleSheen(shape: RoundedRectangle) -> some View {
        Group {
            if reduceTransparency {
                EmptyView()
            } else {
                shape.fill(
                    LinearGradient(
                        colors: [sheenHighlight, sheenClear],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            }
        }
    }

    /// Appearance-dependent sheen highlight (NMH-074): white on dark, black on light.
    private var sheenHighlight: Color {
        Color(HubDynamicColor(
            light: Color.black.opacity(min(sheenOpacity * 1.5, 1)),
            dark: Color.white.opacity(sheenOpacity)
        ))
    }

    private var sheenClear: Color {
        Color(HubDynamicColor(
            light: Color.black.opacity(0),
            dark: Color.white.opacity(0)
        ))
    }

    @ViewBuilder
    private func surfaceStroke(shape: RoundedRectangle) -> some View {
        // Quiet fields are unstroked until focused; then a 2 pt Palette.focus ring
        // replaces the hidden system roundedBorder (NMH-025).
        if level == .field, state == .focused {
            shape.strokeBorder(HubDesignSystem.Palette.focus, lineWidth: 2)
        } else if level == .field && [HubDesignSystem.ControlState.normal, .hover, .pressed, .disabled].contains(state) {
            EmptyView()
        } else {
            strokedBorder(shape: shape)
        }
    }

    private func strokedBorder(shape: RoundedRectangle) -> some View {
        shape.strokeBorder(
            midStrokeColor.opacity(strokeOpacity),
            lineWidth: strokeWidth
        )
    }

    // MARK: Resolved appearance

    private var fillColor: Color {
        HubSurfaceFill.color(for: state)
    }

    private var midStrokeColor: Color {
        switch state {
        case .selected: return HubDesignSystem.Palette.selectionStroke
        case .focused: return HubDesignSystem.Palette.focus
        case .warning: return HubDesignSystem.Palette.warning.opacity(0.45)
        case .error: return HubDesignSystem.Palette.danger.opacity(0.48)
        case .disabled: return HubDesignSystem.Palette.separator.opacity(0.5)
        case .normal, .hover, .pressed: return HubDesignSystem.Palette.separator
        }
    }

    private var sheenOpacity: Double {
        switch state {
        case .selected, .hover: return 0.025
        case .disabled: return 0.006
        case .warning, .error: return 0.012
        case .normal, .pressed, .focused: return 0.01
        }
    }

    private var strokeWidth: CGFloat {
        if colorSchemeContrast == .increased, level == .card || level == .panel {
            return 2
        }
        switch state {
        case .selected: return 0.75
        case .focused: return 2
        case .warning, .error: return 0.75
        case .normal, .hover, .pressed, .disabled: return 0.5
        }
    }

    private var strokeOpacity: Double {
        switch state {
        case .selected: return 0.75
        case .focused: return 1
        case .warning, .error: return 0.60
        case .disabled: return 0.35
        case .normal, .hover, .pressed: return 0.55
        }
    }

    /// Interactive lift: hover/selected raise the surface; pressed settles it.
    private var elevation: HubDesignSystem.Shadow {
        switch state {
        case .hover: return level == .raised ? HubDesignSystem.Elevation.medium : HubDesignSystem.Elevation.low
        case .selected: return level == .raised ? HubDesignSystem.Elevation.medium : HubDesignSystem.Elevation.flat
        case .pressed, .disabled: return HubDesignSystem.Elevation.flat
        case .normal, .warning, .error, .focused: return level.baseElevation
        }
    }
}

enum HubSurfaceFill {
    /// Pressed uses `Palette.sidebar`, the darker existing surface token, so click-and-hold
    /// is distinct from hover's `surfaceRaised` lift (NMH-026).
    static func color(for state: HubDesignSystem.ControlState) -> Color {
        switch state {
        case .normal, .focused: return HubDesignSystem.Palette.surface
        case .hover: return HubDesignSystem.Palette.surfaceRaised
        case .pressed: return HubDesignSystem.Palette.sidebar
        case .selected: return HubDesignSystem.Palette.selection
        case .disabled: return HubDesignSystem.Palette.surface
        case .warning: return HubDesignSystem.Palette.warning.opacity(0.16)
        case .error: return HubDesignSystem.Palette.danger.opacity(0.16)
        }
    }
}

public extension View {
    /// Apply a semantic Hub surface (the DEPTH-03 primitive). Prefer this over the deprecated
    /// `hubLiquid*` / `hubGlass*` adapters for new code.
    func hubSurface(
        _ level: HubSurfaceLevel,
        state: HubDesignSystem.ControlState = .normal,
        cornerRadius: CGFloat? = nil
    ) -> some View {
        modifier(HubSurface(level, state: state, cornerRadius: cornerRadius))
    }
}

/// Semantic card surface — the replacement for `hubLiquidCard()`.
///
/// Used ONLY for genuinely bounded objects per IA-08 (drop target, focused audio player,
/// warning, compact job/result group). The default section is unboxed.
///
/// Opaque semantic fill through `HubSurface`. Liquid Glass is chrome-only
/// (`hubChromeMaterial` on macOS 26). The old `hubLiquidCard()` adapter and its
/// `HubLiquidGlass.swift` file are already deleted — this is the only card surface.
public struct HubCard: ViewModifier {
    private let cornerRadius: CGFloat
    private let state: HubDesignSystem.ControlState

    public init(
        cornerRadius: CGFloat = HubDesignSystem.Radius.card,
        state: HubDesignSystem.ControlState = .normal
    ) {
        self.cornerRadius = cornerRadius
        self.state = state
    }

    public func body(content: Content) -> some View {
        // Thin delegate over the unified `HubSurface` primitive (DEPTH-03): fill + sheen +
        // light-catching edge + elevation all live in one place now, so every consumer of
        // `hubCard()` (and the deprecated `hubLiquid*`/`hubGlass*` adapters that delegate here)
        // inherits the same premium depth.
        content.hubSurface(.card, state: state, cornerRadius: cornerRadius)
    }
}

public extension View {
    /// Semantic card modifier — the replacement for `hubLiquidCard()`.
    ///
    /// Used ONLY for bounded objects per IA-08 (drop target, focused audio player,
    /// warning, compact job/result group). The default section is unboxed.
    func hubCard(
        cornerRadius: CGFloat = HubDesignSystem.Radius.card,
        state: HubDesignSystem.ControlState = .normal
    ) -> some View {
        modifier(HubCard(cornerRadius: cornerRadius, state: state))
    }
}
