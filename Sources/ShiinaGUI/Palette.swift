// Catppuccin Mocha/Latte roles copied from the TUI theme. Every view color
// comes from this palette; no view hardcodes a semantic color.

import AppKit
import SwiftUI
import TsumugiCore

public struct Palette: Sendable {
    public let isDark: Bool
    public let background: Color
    public let foreground: Color
    public let backgroundAlt: Color
    public let surface: Color
    public let surfaceAlt: Color
    public let dim: Color
    public let faint: Color
    public let border: Color
    public let borderActive: Color
    public let transcriptBorder: Color
    public let accent: Color
    public let selectionBg: Color
    public let selectionFg: Color
    public let success: Color
    public let warn: Color
    public let error: Color
    public let meterSys: Color
    public let meterMic: Color
    public let meterLow: Color
    public let meterMid: Color
    public let meterHigh: Color
    public let clipping: Color
    public let peakHold: Color
    public let stale: Color
    public let badgeSysFg: Color
    public let badgeSysBg: Color
    public let badgeMicFg: Color
    public let badgeMicBg: Color
    public let badgeFileFg: Color
    public let badgeFileBg: Color
    public let speakerSelf: Color
    public let speakerUnknown: Color
    public let speakerOverlap: Color
    public let speakerPalette: [Color]

    public static func resolve(theme: ThemeChoice, colorScheme: ColorScheme) -> Palette {
        switch theme {
        case .mocha:
            return .mocha
        case .latte:
            return .latte
        case .auto:
            return colorScheme == .dark ? .mocha : .latte
        }
    }

    public static let mocha = Palette(
        isDark: true,
        background: Color(hex: 0x1e1e2e),
        foreground: Color(hex: 0xcdd6f4),
        backgroundAlt: Color(hex: 0x181825),
        surface: Color(hex: 0x313244),
        surfaceAlt: Color(hex: 0x45475a),
        dim: Color(hex: 0xa6adc8),
        faint: Color(hex: 0x6c7086),
        border: Color(hex: 0x45475a),
        borderActive: Color(hex: 0xb4befe),
        transcriptBorder: Color(hex: 0xcba6f7),
        accent: Color(hex: 0xb4befe),
        selectionBg: Color(hex: 0x585b70),
        selectionFg: Color(hex: 0xcdd6f4),
        success: Color(hex: 0xa6e3a1),
        warn: Color(hex: 0xf9e2af),
        error: Color(hex: 0xf38ba8),
        meterSys: Color(hex: 0x89b4fa),
        meterMic: Color(hex: 0xfab387),
        meterLow: Color(hex: 0x94e2d5),
        meterMid: Color(hex: 0xf9e2af),
        meterHigh: Color(hex: 0xfab387),
        clipping: Color(hex: 0xf38ba8),
        peakHold: Color(hex: 0xf5e0dc),
        stale: Color(hex: 0x6c7086),
        badgeSysFg: Color(hex: 0x11111b),
        badgeSysBg: Color(hex: 0x89b4fa),
        badgeMicFg: Color(hex: 0x11111b),
        badgeMicBg: Color(hex: 0xfab387),
        badgeFileFg: Color(hex: 0xcdd6f4),
        badgeFileBg: Color(hex: 0x585b70),
        speakerSelf: Color(hex: 0x89dceb),
        speakerUnknown: Color(hex: 0x7f849c),
        speakerOverlap: Color(hex: 0xeba0ac),
        speakerPalette: [
            Color(hex: 0x89b4fa), Color(hex: 0xfab387), Color(hex: 0xa6e3a1),
            Color(hex: 0xcba6f7)
        ]
    )

    public static let latte = Palette(
        isDark: false,
        background: Color(hex: 0xeff1f5),
        foreground: Color(hex: 0x4c4f69),
        backgroundAlt: Color(hex: 0xe6e9ef),
        surface: Color(hex: 0xccd0da),
        surfaceAlt: Color(hex: 0xbcc0cc),
        dim: Color(hex: 0x6c6f85),
        faint: Color(hex: 0x9ca0b0),
        border: Color(hex: 0xbcc0cc),
        borderActive: Color(hex: 0x7287fd),
        transcriptBorder: Color(hex: 0x8839ef),
        accent: Color(hex: 0x7287fd),
        selectionBg: Color(hex: 0xacb0be),
        selectionFg: Color(hex: 0x4c4f69),
        success: Color(hex: 0x40a02b),
        warn: Color(hex: 0xdf8e1d),
        error: Color(hex: 0xd20f39),
        meterSys: Color(hex: 0x1e66f5),
        meterMic: Color(hex: 0xfe640b),
        meterLow: Color(hex: 0x179299),
        meterMid: Color(hex: 0xdf8e1d),
        meterHigh: Color(hex: 0xfe640b),
        clipping: Color(hex: 0xd20f39),
        peakHold: Color(hex: 0xdc8a78),
        stale: Color(hex: 0x9ca0b0),
        badgeSysFg: Color(hex: 0xffffff),
        badgeSysBg: Color(hex: 0x1e66f5),
        badgeMicFg: Color(hex: 0x11111b),
        badgeMicBg: Color(hex: 0xfe640b),
        badgeFileFg: Color(hex: 0x4c4f69),
        badgeFileBg: Color(hex: 0xacb0be),
        speakerSelf: Color(hex: 0x04a5e5),
        speakerUnknown: Color(hex: 0x8c8fa1),
        speakerOverlap: Color(hex: 0xe64553),
        speakerPalette: [
            Color(hex: 0x1e66f5), Color(hex: 0xfe640b), Color(hex: 0x40a02b),
            Color(hex: 0x8839ef)
        ]
    )

    public func sourceColor(_ source: AudioSourceKind) -> Color {
        switch source {
        case .remote: return meterSys
        case .microphone: return meterMic
        case .file: return accent
        }
    }

    public func badgeColor(_ source: AudioSourceKind) -> (fg: Color, bg: Color) {
        switch source {
        case .remote: return (badgeSysFg, badgeSysBg)
        case .microphone: return (badgeMicFg, badgeMicBg)
        case .file: return (badgeFileFg, badgeFileBg)
        }
    }

    public func chipTextColor(_ source: AudioSourceKind) -> Color {
        source == .file ? background : badgeColor(source).fg
    }

    public func speakerColor(id: String) -> Color {
        if id == "S1" { return speakerPalette[0] }
        if id == "S2" { return speakerPalette[1] }
        let hash = id.utf8.reduce(UInt64(0)) { $0 &+ UInt64($1) }
        return speakerPalette[Int(hash % UInt64(speakerPalette.count))]
    }

    public func speakerColor(for segment: TranscriptSegment) -> Color {
        switch segment.speaker.kind {
        case .selfUser: return speakerSelf
        case .overlap: return speakerOverlap
        case .unknown where segment.speaker.speakerIDs.isEmpty: return speakerUnknown
        default:
            let id = segment.speaker.speakerIDs.sorted().first ?? "?"
            return speakerColor(id: id)
        }
    }
}

extension ThemeChoice {
    public var appearance: NSAppearance? {
        switch self {
        case .mocha: return NSAppearance(named: .darkAqua)
        case .latte: return NSAppearance(named: .aqua)
        case .auto: return nil
        }
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xff) / 255.0,
            green: Double((hex >> 8) & 0xff) / 255.0,
            blue: Double(hex & 0xff) / 255.0,
            opacity: 1.0
        )
    }
}

extension AudioSourceKind {
    public var shiinaBadge: String {
        switch self {
        case .remote: return "SYS"
        case .microphone: return "MIC"
        case .file: return "FILE"
        }
    }
}
