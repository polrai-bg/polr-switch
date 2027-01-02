import Foundation

struct RGBHex: Equatable, Hashable, Sendable {
    let hex: UInt32
    let opacity: Double

    init(_ hex: UInt32, opacity: Double = 1.0) {
        self.hex = hex
        self.opacity = opacity
    }

    var red: Double { Double((hex >> 16) & 0xFF) / 255.0 }
    var green: Double { Double((hex >> 8) & 0xFF) / 255.0 }
    var blue: Double { Double(hex & 0xFF) / 255.0 }

    /// WCAG 2.1 relative luminance for sRGB colors.
    var relativeLuminance: Double {
        func linearize(_ channel: Double) -> Double {
            channel <= 0.03928 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// WCAG 2.1 contrast ratio against another opaque sRGB color.
    func contrastRatio(against other: RGBHex) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

enum NebulaMetrics {
    static let radiusSmall: CGFloat = 6
    static let radiusMedium: CGFloat = 10
    static let radiusLarge: CGFloat = 12
    static let radiusCard: CGFloat = 14
    static let radiusPanel: CGFloat = 16

    static let paddingCompact: CGFloat = 8
    static let paddingStandard: CGFloat = 12
    static let paddingSection: CGFloat = 16
    static let paddingSheet: CGFloat = 24

    static let strokeHairline: CGFloat = 1
    static let strokeFocused: CGFloat = 2
}

struct NebulaPalette: Equatable, Sendable {
    let isDark: Bool
    let isHighContrast: Bool
    let reduceTransparency: Bool

    var void: RGBHex { isDark ? RGBHex(0x0E091A) : RGBHex(0xF5F3FA) }
    var deck: RGBHex { isDark ? RGBHex(0x18112B) : RGBHex(0xFFFFFF) }
    var card: RGBHex { isDark ? RGBHex(0x241A3E) : RGBHex(0xEFEAF8) }

    var line: RGBHex {
        if isDark {
            return isHighContrast ? RGBHex(0xA696D6) : RGBHex(0x7E6BB3)
        } else {
            return isHighContrast ? RGBHex(0x4A3D6E) : RGBHex(0x6E5F94)
        }
    }

    var star: RGBHex { isDark ? RGBHex(0xF8FAFC) : RGBHex(0x140E24) }
    var muted: RGBHex { isDark ? RGBHex(0xCBD5E1) : RGBHex(0x473D63) }
    var secondary: RGBHex { isDark ? RGBHex(0xD8E0EB) : RGBHex(0x473D63) }
    var closedInk: RGBHex { muted }

    /// Prominent accent button fill (paired with white `onRose` at >= 4.5:1).
    var accentFill: RGBHex {
        if isDark {
            return isHighContrast ? RGBHex(0xBE123C) : RGBHex(0xE11D48)
        } else {
            return RGBHex(0xBE123C)
        }
    }

    /// Accent hover fill (opaque when Reduce Transparency is enabled).
    var accentFillHover: RGBHex {
        if reduceTransparency {
            return isDark ? RGBHex(0x9F1239) : RGBHex(0x9F1239)
        }
        return RGBHex(accentFill.hex, opacity: 0.9)
    }

    /// Accent text & icon foreground (passes >= 4.5:1 on void/deck/card).
    var accentText: RGBHex {
        isDark ? RGBHex(0xFB7185) : RGBHex(0xBE123C)
    }

    /// Keyboard focus ring and active border accent (>= 3.0:1 against all surfaces).
    var focusRing: RGBHex {
        isDark ? RGBHex(0xFB7185) : RGBHex(0xBE123C)
    }

    /// Subtle icon badge background tint (opaque solid surface when Reduce Transparency is enabled).
    var accentSubtleSurface: RGBHex {
        if reduceTransparency {
            return isDark ? RGBHex(0x3B1326) : RGBHex(0xFCE7F3)
        }
        return RGBHex(accentText.hex, opacity: 0.14)
    }

    var onRose: RGBHex { RGBHex(0xFFFFFF) }
    var mint: RGBHex { isDark ? RGBHex(0x134E4A) : RGBHex(0xCCFBF1) }
    var mintInk: RGBHex { isDark ? RGBHex(0x99F6E4) : RGBHex(0x115E59) }
    var mintBorder: RGBHex {
        if isDark {
            return RGBHex(0x2DD4BF)
        } else {
            return isHighContrast ? RGBHex(0x115E59) : RGBHex(0x0D9488)
        }
    }

    var warning: RGBHex { isDark ? RGBHex(0xFCD34D) : RGBHex(0x78350F) }
    var warningSurface: RGBHex { isDark ? RGBHex(0x3A250B) : RGBHex(0xFEF3C7) }
    var warningBorder: RGBHex { isDark ? RGBHex(0xD97706) : RGBHex(0xB45309) }

    var danger: RGBHex { isDark ? RGBHex(0xFDA4AF) : RGBHex(0x9F1239) }
    var dangerSurface: RGBHex { isDark ? RGBHex(0x3F131E) : RGBHex(0xFFE4E6) }
    var dangerSurfaceHover: RGBHex {
        if reduceTransparency {
            return isDark ? RGBHex(0x521928) : RGBHex(0xFECDD3)
        }
        return RGBHex(dangerSurface.hex, opacity: 0.9)
    }
    var dangerBorder: RGBHex { isDark ? RGBHex(0xF43F5E) : RGBHex(0xBE123C) }

    var info: RGBHex { isDark ? RGBHex(0x93C5FD) : RGBHex(0x1E3A8A) }
    var infoSurface: RGBHex { isDark ? RGBHex(0x172554) : RGBHex(0xDBEAFE) }
    var infoBorder: RGBHex { isDark ? RGBHex(0x3B82F6) : RGBHex(0x2563EB) }

    var controlSurface: RGBHex { isDark ? RGBHex(0x2D224C) : RGBHex(0xE8E2F4) }
    var controlBorder: RGBHex { line }
    var controlMuted: RGBHex { muted }
    var disabledFill: RGBHex { isDark ? RGBHex(0x1E1733) : RGBHex(0xE6E1F0) }
    var disabledForeground: RGBHex { isDark ? RGBHex(0x9CA3AF) : RGBHex(0x4B445C) }
    var disabledBorder: RGBHex {
        if reduceTransparency {
            return isDark ? RGBHex(0x4B3F6B) : RGBHex(0xA498BD)
        }
        return RGBHex(controlBorder.hex, opacity: 0.5)
    }
    var hoverSurface: RGBHex { isDark ? RGBHex(0x332656) : RGBHex(0xE2DAEF) }
    var selectedSegment: RGBHex { isDark ? RGBHex(0x3B2D63) : RGBHex(0xFFFFFF) }
    var selectedRow: RGBHex {
        if reduceTransparency {
            return isDark ? RGBHex(0x2A1E47) : RGBHex(0xEFEAF8)
        }
        return isDark ? RGBHex(0xFB7185, opacity: 0.14) : RGBHex(0xEFEAF8)
    }
    var selectedRowOutline: RGBHex { focusRing }
    var keyCap: RGBHex { isDark ? RGBHex(0x2D224C) : RGBHex(0xE8E2F4) }
    var clear: RGBHex { RGBHex(0x000000, opacity: 0) }

    /// High-contrast badge ink for ProfileArtwork solid badges.
    static let darkBadgeInk = RGBHex(0x140E24)
    static let lightBadgeInk = RGBHex(0xFFFFFF)

    /// Returns whether a ProfileColor solid badge uses dark ink for WCAG 2.1 AA contrast.
    static func usesDarkInk(for color: ProfileColor) -> Bool {
        switch color {
        case .orange, .green: return true
        case .blue, .purple: return false
        }
    }

    /// Verified WCAG 2.1 AA (>= 4.5:1) sRGB fill colors for ProfileArtwork badges.
    static func badgeFillHex(for color: ProfileColor) -> RGBHex {
        switch color {
        case .blue: return RGBHex(0x005FCC)
        case .orange: return RGBHex(0xFF9F0A)
        case .green: return RGBHex(0x32D74B)
        case .purple: return RGBHex(0x7C3AED)
        }
    }

    static func badgeInkHex(for color: ProfileColor) -> RGBHex {
        usesDarkInk(for: color) ? darkBadgeInk : lightBadgeInk
    }

    /// Reference sRGB colors for ProfileArtwork badge contrast verification.
    static func badgeReferenceColors(for color: ProfileColor) -> (fill: RGBHex, ink: RGBHex) {
        (badgeFillHex(for: color), badgeInkHex(for: color))
    }
}
