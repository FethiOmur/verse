import AppKit
import VerseAudio

/// The process of `Verse --render-home DIR`. It runs beside the app he is using, so it starts nothing of the app: no menu-bar item, no
/// global keys, no calendar, no brain. It is never the front app and takes no keystroke. Its home folder is an empty temporary one, and
/// the system keeps it out of his sessions, settings, logs and keys (`sandboxProfile`).
public enum HomeRenderProcess {
    /// Names the scratch home folder; set only in a render.
    static let homeVariable = "VERSE_RENDER_HOME"
    /// Variables that point at the owner's files past the home folder.
    static let droppedVariables = ["VERSE_OWNER_FILE", "VERSE_LOG_PATH", "VERSE_BRAIN_DIR"]

    static func isRender(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool { environment[homeVariable] != nil }

    /// The app itself, not a test process and not a render: only it reads his memory and calendar and starts the brain. The bundle id alone
    /// does not tell, because every build of the app carries it.
    static func isLiveApp(bundleID: String? = Bundle.main.bundleIdentifier,
                          environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        bundleID == AppIdentity.bundleID && !isRender(environment: environment)
    }

    // MARK: the request

    struct Request: Equatable {
        var directory: URL
        /// State names, or their beginnings; empty for all.
        var names: [String]
        var languages: [InterfaceLanguage]
    }

    struct UsageError: Error, Equatable { var message: String }

    /// nil when the arguments ask for no render. A request that cannot be read is an error, never a normal start of the app.
    @MainActor
    static func request(arguments: [String], environment: [String: String]) -> Result<Request, UsageError>? {
        guard let i = arguments.firstIndex(of: "--render-home") else { return nil }
        guard i + 1 < arguments.count, !arguments[i + 1].hasPrefix("--") else {
            return .failure(UsageError(message: "--render-home needs a folder"))
        }
        let names = Array(arguments.dropFirst(i + 2).prefix { !$0.hasPrefix("--") })
        for name in names where HomeRender.states(named: [name]).isEmpty {
            return .failure(UsageError(message: "no page or state is called \(name). There are: "
                + HomeRender.states().map(\.name).joined(separator: ", ")))
        }
        var languages = HomeRender.languages
        if let list = environment["VERSE_RENDER_LANG"], !list.isEmpty {
            languages = HomeRender.languages.filter { list.split(separator: ",").map(String.init).contains($0.rawValue) }
            if languages.isEmpty { return .failure(UsageError(message: "VERSE_RENDER_LANG is \(list); it takes en, it and tr")) }
        }
        let path = (arguments[i + 1] as NSString).expandingTildeInPath
        return .success(Request(directory: URL(fileURLWithPath: path, isDirectory: true), names: names, languages: languages))
    }

    // MARK: the process

    /// Call it before anything else. Returns at once when no render is asked for; otherwise it renders and ends the process.
    @MainActor
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        let environment = ProcessInfo.processInfo.environment
        switch request(arguments: arguments, environment: environment) {
        case nil: return
        case .failure(let e)?: fail(e.message, code: 2)
        case .success(let request)?:
            guard let home = environment[homeVariable] else { relaunch(request, arguments: arguments) }
            let scratch = URL(fileURLWithPath: home, isDirectory: true)
            guard isolated(in: home) else {
                removeScratchHome(scratch)
                fail("this process could still reach the owner's files; nothing was rendered", code: 1)
            }
            run(request, home: scratch)
        }
    }

    /// The scratch home folder alone is not enough: the preferences service goes by the user, and every build of the app has the same
    /// settings domain. Without that service settings live in the process only. `security` is how the app reads its keys.
    static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny mach-lookup (global-name-prefix "com.apple.cfprefsd"))
    (deny file-write* (subpath (string-append (param "OWNER") "/Library")))
    (deny file-read-data
        (subpath (string-append (param "OWNER") "/Library/Application Support/Verse"))
        (subpath (string-append (param "OWNER") "/Library/Logs/Verse"))
        (subpath (string-append (param "OWNER") "/Library/Keychains"))
        (literal (string-append (param "OWNER") "/Library/Preferences/\(AppIdentity.bundleID).plist")))
    (deny process-exec (literal "/usr/bin/security"))
    (deny network-outbound (remote ip))
    """

    /// The home folder of the user, whatever this process was told.
    private static var ownerHome: String? { getpwuid(getuid()).flatMap { realPath(String(cString: $0.pointee.pw_dir)) } }

    /// The path as the sandbox compares it. `resolvingSymlinksInPath` leaves out `/private`, and a rule for that path would match nothing.
    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    /// Starts this process again, closed in and with a scratch home folder. The system reads the home folder once, before any code of the
    /// app, so it cannot be changed in place.
    private static func relaunch(_ request: Request, arguments: [String]) -> Never {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(scratchPrefix + UUID().uuidString, isDirectory: true)
        guard let executable = Bundle.main.executablePath, let owner = ownerHome else { fail("the app or the user was not found", code: 1) }
        do {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Preferences", isDirectory: true), withIntermediateDirectories: true)
        } catch { fail("no scratch home folder: \(error.localizedDescription)", code: 1) }
        droppedVariables.forEach { unsetenv($0) }
        for name in [homeVariable, "CFFIXED_USER_HOME", "HOME"] { setenv(name, home.path, 1) }
        // `~` in the folder's name meant his home, not the scratch one.
        var again = Array(arguments.dropFirst())
        if let i = again.firstIndex(of: "--render-home") { again[i + 1] = request.directory.path }
        let command = ["/usr/bin/sandbox-exec", "-D", "OWNER=\(owner)", "-p", sandboxProfile, executable] + again
        var argv: [UnsafeMutablePointer<CChar>?] = command.map { strdup($0) } + [nil]
        execv(command[0], &argv)
        let reason = String(cString: strerror(errno))
        removeScratchHome(home)
        fail("the render process did not start: \(reason)", code: 1)
    }

    private static let scratchPrefix = "verse-render-"

    /// Deletes the folder only if `relaunch` can have made it: directly in the temporary folder and with a name of that form. The variable
    /// can be set by hand or inherited, and then it names a folder of the owner.
    static func removeScratchHome(_ home: URL) {
        guard let real = realPath(home.path), let temp = realPath(FileManager.default.temporaryDirectory.path) else { return }
        let folder = URL(fileURLWithPath: real, isDirectory: true)
        let name = folder.lastPathComponent
        guard real == (temp as NSString).appendingPathComponent(name), name.hasPrefix(scratchPrefix),
              UUID(uuidString: String(name.dropFirst(scratchPrefix.count))) != nil else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Tries what must not work: the home folder has to be the scratch one, a write into his Library has to fail, and a setting must
    /// not be saved.
    private static func isolated(in home: String) -> Bool {
        guard let owner = ownerHome, samePath(NSHomeDirectory(), home), !samePath(owner, home),
              samePath(FileManager.default.homeDirectoryForCurrentUser.path, home),
              samePath(URL.applicationSupportDirectory.path, home + "/Library/Application Support") else { return false }
        let name = "\(AppIdentity.bundleID).render-check-\(ProcessInfo.processInfo.processIdentifier)"
        let file = owner + "/Library/Caches/" + name
        if FileManager.default.createFile(atPath: file, contents: nil) {
            try? FileManager.default.removeItem(atPath: file)
            return false
        }
        guard let defaults = UserDefaults(suiteName: name) else { return false }
        defaults.set(true, forKey: "check")
        let saved = defaults.synchronize()
        defaults.removePersistentDomain(forName: name)
        return !saved
    }

    @MainActor
    private static func run(_ request: Request, home: URL) -> Never {
        let app = NSApplication.shared
        // Prohibited: the system never makes this process the front app.
        app.setActivationPolicy(.prohibited)
        Task { @MainActor in
            var code: Int32 = 0
            do {
                let shots = HomeRender.shots(of: HomeRender.states(named: request.names), languages: request.languages)
                if shots.isEmpty { throw UsageError(message: "these states are rendered in English only") }
                for url in try await HomeRender.render(shots, to: request.directory) { print(url.path) }
            } catch {
                code = 1
                let why = (error as? UsageError)?.message ?? error.localizedDescription
                FileHandle.standardError.write(Data("render failed: \(why) (a sleeping display cannot be captured)\n".utf8))
            }
            removeScratchHome(home)
            exit(code)
        }
        app.run()
        exit(1)
    }

    private static func samePath(_ a: String, _ b: String) -> Bool {
        URL(fileURLWithPath: a).resolvingSymlinksInPath().path == URL(fileURLWithPath: b).resolvingSymlinksInPath().path
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data("render: \(message)\n".utf8))
        exit(code)
    }
}

/// The renders of a page on one picture, at half their pixels, so a page can be compared across languages, sizes and appearances.
@MainActor
enum ContactSheet {
    struct Cell { var file: String; var points: CGSize }
    struct Row { var label: String; var cells: [Cell?] }

    static let gap: CGFloat = 24
    static let labelWidth: CGFloat = 230
    static let headerHeight: CGFloat = 56
    /// More rows than this go on a second sheet (`…-2.png`): a taller picture cannot be read.
    static let maxRows = 6

    /// `sheet-<page>.png` (languages by sizes and appearances), `-states.png` (the other states), `-languages.png` (those that come in every language) and `-whole.png` (the long page), each only
    /// when `shots` has pictures for it.
    static func write(_ shots: [HomeRender.Shot], in dir: URL) throws -> [URL] {
        var out: [URL] = []
        for page in HomePage.allCases {
            let mine = shots.filter { $0.state.page == page }
            func sheet(_ suffix: String, _ shots: [HomeRender.Shot], row: (HomeRender.Shot) -> String, column: (HomeRender.Shot) -> String) throws {
                if shots.isEmpty { return }
                let (columns, rows) = grid(shots, row: row, column: column)
                for (n, start) in stride(from: 0, to: rows.count, by: maxRows).enumerated() {
                    let url = dir.appendingPathComponent("sheet-\(page.rawValue)\(suffix)\(n == 0 ? "" : "-\(n + 1)").png")
                    try draw(columns: columns, rows: Array(rows[start..<min(start + maxRows, rows.count)]), from: dir, to: url)
                    out.append(url)
                }
            }
            func look(_ s: HomeRender.Shot) -> String { "\(s.size.name) \(s.mode)" }
            try sheet("", mine.filter { $0.state.coverage == .full }, row: { $0.language.rawValue }, column: look)
            try sheet("-states", mine.filter { $0.state.coverage == .english }, row: { $0.state.name }, column: look)
            try sheet("-languages", mine.filter { $0.state.coverage == .languages }, row: { $0.state.name }, column: { "\($0.language.rawValue) \($0.mode)" })
            try sheet("-whole", mine.filter { if case .whole = $0.state.coverage { true } else { false } }, row: { $0.state.name }, column: { $0.language.rawValue })
        }
        return out
    }

    /// Rows and columns in the order the shots first name them.
    static func grid(_ shots: [HomeRender.Shot], row: (HomeRender.Shot) -> String, column: (HomeRender.Shot) -> String) -> (columns: [String], rows: [Row]) {
        var columns: [String] = [], rows: [Row] = []
        for s in shots where !columns.contains(column(s)) { columns.append(column(s)) }
        for s in shots {
            if !rows.contains(where: { $0.label == row(s) }) { rows.append(Row(label: row(s), cells: Array(repeating: nil, count: columns.count))) }
            guard let r = rows.firstIndex(where: { $0.label == row(s) }), let c = columns.firstIndex(of: column(s)) else { continue }
            rows[r].cells[c] = Cell(file: s.fileName, points: s.size.canvas)
        }
        return (columns, rows)
    }

    private static func draw(columns: [String], rows: [Row], from dir: URL, to url: URL) throws {
        let widths = columns.indices.map { c in rows.compactMap { $0.cells[c]?.points.width }.max() ?? 0 }
        let heights = rows.map { $0.cells.compactMap { $0?.points.height }.max() ?? 0 }
        let size = CGSize(width: labelWidth + widths.reduce(0) { $0 + $1 + gap }, height: headerHeight + heights.reduce(0) { $0 + $1 + gap })
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "no memory for a \(Int(size.width)) x \(Int(size.height)) sheet"])
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
        cg.interpolationQuality = .high
        cg.setFillColor(CGColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1))
        cg.fill(CGRect(origin: .zero, size: size))
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        let text: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 22, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: style]
        // `y` counts from the top.
        func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: size.height - y - h, width: w, height: h) }
        var x = labelWidth
        for (c, name) in columns.enumerated() {
            (name as NSString).draw(in: rect(x, 14, widths[c], 32), withAttributes: text)
            x += widths[c] + gap
        }
        var y = headerHeight
        for (r, row) in rows.enumerated() {
            // A state's name breaks at its hyphens.
            (row.label.replacingOccurrences(of: "-", with: "-\u{200B}") as NSString).draw(in: rect(16, y + 10, labelWidth - 28, 160), withAttributes: text)
            x = labelWidth
            for (c, cell) in row.cells.enumerated() {
                if let cell {
                    guard let source = CGImageSourceCreateWithURL(dir.appendingPathComponent(cell.file) as CFURL, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
                    cg.draw(image, in: rect(x, y, cell.points.width, cell.points.height))
                }
                x += widths[c] + gap
            }
            y += heights[r] + gap
        }
        guard let image = cg.makeImage(), let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }
}
