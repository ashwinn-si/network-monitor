import AppKit
import Core
import SwiftUI

/// The only colours in the app: status, method and JSON values. Darker in light mode than the system
/// colours, so small text stays readable.
enum Palette {
    private static func color(_ light: UInt32, _ dark: UInt32) -> NSColor {
        func rgb(_ v: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        return NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? rgb(dark) : rgb(light) }
    }
    static let green = color(0x1A7F37, 0x57D07A)
    static let blue = color(0x0B62C4, 0x6CB2FF)
    static let orange = color(0xA84B00, 0xFFA54A)
    static let red = color(0xC4231C, 0xFF7B72)
    static let purple = color(0x7A3DB8, 0xCB9BFF)

    // JSON values. Not the status colours, so a green string never looks like a success.
    static let string = color(0x0F6B6B, 0x74D2CC)
    static let number = color(0x2B50B8, 0x8FB4FF)
    static let literal = color(0x8A3FA6, 0xD7A3F0)

    static func status(_ s: ExchangeSummary) -> NSColor {
        switch s.state {
        case .failed, .tlsFailed: return red
        case .aborted: return orange
        case .pending, .complete: break
        }
        return switch s.status ?? 0 {
        case 200..<300, 101: green
        case 300..<400: blue
        case 400..<500: orange
        case 500...: red
        default: .secondaryLabelColor
        }
    }

    static func method(_ method: String) -> NSColor {
        switch method {
        case "GET", "HEAD", "OPTIONS": blue
        case "POST": green
        case "PUT", "PATCH": orange
        case "DELETE": red
        default: purple
        }
    }
}
