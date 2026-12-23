import SwiftUI
@testable import VerseUI
import XCTest

/// Small text in the window is readable: at least 4.5:1 (WCAG AA) on the opaque window colour, in both appearances.
@MainActor
final class DesignTokensTests: XCTestCase {
    private func resolved(_ c: Color, dark: Bool) -> Color.Resolved {
        var env = EnvironmentValues()
        env.colorScheme = dark ? .dark : .light
        return c.resolve(in: env)
    }

    /// The contrast of `text` laid over the opaque `background` (blended in sRGB, as the screen does).
    private func contrast(_ text: Color, on background: Color, dark: Bool) -> Double {
        let t = resolved(text, dark: dark), b = resolved(background, dark: dark)
        func luminance(_ r: Double, _ g: Double, _ b: Double) -> Double {
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
        func over(_ x: Float, _ y: Float) -> Double { Double(x * t.opacity + y * (1 - t.opacity)) }
        let front = luminance(over(t.red, b.red), over(t.green, b.green), over(t.blue, b.blue))
        let back = luminance(Double(b.red), Double(b.green), Double(b.blue))
        return (max(front, back) + 0.05) / (min(front, back) + 0.05)
    }

    func testTheWindowsTextIsReadableInBothAppearances() {
        for dark in [false, true] {
            let ink = VT.Window(dark: dark)
            let mode = dark ? "dark" : "light"
            for (name, color) in [("primary", ink.primary), ("secondary", ink.secondary), ("tertiary", ink.tertiary), ("error", VT.coral)] {
                let ratio = contrast(color, on: ink.background, dark: dark)
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name), \(mode): \(ratio)")
            }
            // The steps stay apart: a footnote is quieter than the row it explains.
            XCTAssertGreaterThan(contrast(ink.primary, on: ink.background, dark: dark), contrast(ink.secondary, on: ink.background, dark: dark))
            XCTAssertGreaterThan(contrast(ink.secondary, on: ink.background, dark: dark), contrast(ink.tertiary, on: ink.background, dark: dark))
        }
    }

    /// The island is always dark, whatever the Mac's appearance: its error colour stays the bright one.
    func testTheErrorColourIsBrightOnDarkSurfaces() {
        XCTAssertGreaterThanOrEqual(contrast(VT.coral, on: VT.islandSolid, dark: true), 4.5)
    }
}
