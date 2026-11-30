import CoreText
import Foundation

/// Registers the typefaces shipped in Resources/Fonts (currently Bergoom, the
/// OFL-licensed face the Terminal theme uses) for this process, so they work
/// without being installed on the system. Safe to call once at launch;
/// re-registration errors for already-registered files are ignored.
enum AppFontRegistrar {
    static func registerBundledFonts() {
        let fontsDir = Bundle.module.bundleURL.appendingPathComponent("Fonts")
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: fontsDir,
            includingPropertiesForKeys: nil
        ) else { return }

        for file in files where ["otf", "ttf"].contains(file.pathExtension.lowercased()) {
            CTFontManagerRegisterFontsForURL(file as CFURL, .process, nil)
        }
    }
}
