import Foundation
#if os(Windows)
import WinSDK
#endif

// =========================================================================
// MARK: - CADFontManager
//
// Central font lookup and caching for the CAD text rendering pipeline.
// Manages loading of TTF and SHX (AutoCAD shape) fonts used for rendering
// DXF text entities. Provides debugFontLookup to aid in diagnosing
// missing-font issues.

public enum CADFontManager {

    public static func resolveTextStyleFont(
        styleName: String?,
        textStyleFonts: [String: String],
        fallback: String = "simplex.shx"
    ) -> String {
        guard let styleName else { return fallback }
        let trimmed = styleName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }

        if let exact = textStyleFonts[trimmed], !exact.isEmpty {
            return exact
        }

        let normalized = trimmed.lowercased()
        for (name, font) in textStyleFonts {
            if name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalized,
               !font.isEmpty {
                return font
            }
        }

        return fallback
    }

    public static func resolveFontReference(
        _ reference: String?,
        textStyleFonts: [String: String],
        fallback: String = "simplex.shx"
    ) -> String {
        guard let reference else { return fallback }
        let trimmed = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallback }

        let lower = trimmed.lowercased()
        let extensions = [".shx", ".ttf", ".otf", ".ttc"]
        if extensions.contains(where: lower.hasSuffix)
            || trimmed.contains("/")
            || trimmed.contains("\\") {
            return trimmed
        }

        let styleFont = resolveTextStyleFont(
            styleName: trimmed,
            textStyleFonts: textStyleFonts,
            fallback: "")

        return styleFont.isEmpty ? trimmed : styleFont
    }

    public static func resolveFormattedSHXFont(
        _ formatted: FormattedText?,
        styleName: String?,
        textStyleFonts: [String: String]
    ) -> SHXShapeFont? {
        var references: [String] = []

        if let formatted {
            for paragraph in formatted.paragraphs {
                for run in paragraph.runs {
                    if let name = run.fontName, !name.isEmpty {
                        references.append(name)
                    }
                }
            }
        }

        if let styleName, !styleName.isEmpty {
            references.append(styleName)
        }

        if let formatted, !formatted.defaultFont.isEmpty {
            references.append(formatted.defaultFont)
        }

        var seen = Set<String>()
        for reference in references {
            let filename = resolveFontReference(
                reference,
                textStyleFonts: textStyleFonts,
                fallback: "")
            let key = filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            if let font = getOrLoadSHXFont(filename: filename, allowFallback: false) {
                return font
            }
        }

        return nil
    }

    public static func resolveFormattedTTFPath(
        _ formatted: FormattedText?,
        styleName: String?,
        textStyleFonts: [String: String]
    ) -> String? {
        guard let formatted else { return nil }

        var ttfPaths: [String] = []
        var hasSHXContent = false

        for paragraph in formatted.paragraphs {
            for run in paragraph.runs {
                guard !run.text.isEmpty || run.stack != nil else { continue }
                let reference: String?
                if let fontName = run.fontName, !fontName.isEmpty {
                    reference = fontName
                } else if !formatted.defaultFont.isEmpty {
                    reference = formatted.defaultFont
                } else {
                    reference = styleName
                }
                let resolved = resolveFontReference(
                    reference,
                    textStyleFonts: textStyleFonts,
                    fallback: "")
                guard !resolved.isEmpty else { continue }

                if resolved.lowercased().hasSuffix(".shx")
                    || getOrLoadSHXFont(filename: resolved, allowFallback: false) != nil {
                    hasSHXContent = true
                    continue
                }

                if let path = getTTFEquivalent(filename: resolved),
                   !ttfPaths.contains(where: { $0.caseInsensitiveCompare(path) == .orderedSame }) {
                    ttfPaths.append(path)
                }
            }
        }

        guard !hasSHXContent, ttfPaths.count == 1 else { return nil }
        return ttfPaths[0]
    }

    internal nonisolated static let cacheLock = NSRecursiveLock()
    internal static nonisolated(unsafe) var shxFontCache: [String: SHXShapeFont] = [:]
    /// Normalized SHX names with no loadable file. Without this, every text
    /// entity in a missing-font style re-walks every search directory on
    /// every regen, all under `cacheLock`. Cleared when a search directory
    /// is registered, mirroring the TTF miss cache policy.
    internal static nonisolated(unsafe) var shxMiss: Set<String> = []
    internal static nonisolated(unsafe) var ttfFontCache: [String: CADTrueTypeFont] = [:]
    /// Resolved DXF-font-name → file-path cache for `getTTFEquivalent`.
    /// Path resolution walks several directories with `fileExists` per
    /// candidate; without this, every text entity re-scans on every regen
    /// (thousands of entities × dozens of checks) and re-prints the hit.
    internal static nonisolated(unsafe) var ttfPathCache: [String: String] = [:]
    /// Filenames with no resolvable TTF (avoids rescanning misses too).
    internal static nonisolated(unsafe) var ttfPathMiss: Set<String> = []
    /// Cached file-presence results for SHX fonts (including BigFonts) so
    /// missing-BigFont checks avoid parsing ~900 KB CJK SHX files.
    internal static nonisolated(unsafe) var shxFileExistsCache: [String: Bool] = [:]
    /// Resolution announcements already printed (log once per mapping).
    internal static nonisolated(unsafe) var announcedTTFResolutions: Set<String> = []

    /// Stores a TTF path resolution and logs it the first time each
    /// distinct mapping is seen, so regen-heavy files don't print (or
    /// re-scan for) every text entity on every regeneration.
    private static func rememberTTFResolution(filename: String, label: String, displayName: String, path: String) -> String {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        ttfPathCache[filename.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = path
        if announcedTTFResolutions.insert("\(filename)→\(path)").inserted {
            print("[CADFontManager] Using TTF font '\(displayName)' (\(label)) for DXF font '\(filename)': \(path)")
        }
        return path
    }
    /// Explicitly registered SHX search directories, highest priority first.
    ///
    /// Lets an embedder pin font discovery to a known tree (for example the
    /// source-tree `Fonts` next to a golden directory) instead of depending
    /// on the process working directory or on assets staged next to the
    /// executable. DXF export header extents use SHX text bounds when a font
    /// is found and an estimated rectangle otherwise, so ambient-only lookup
    /// makes export bytes - and anything digesting them - CWD-dependent.
    internal static nonisolated(unsafe) var registeredFontDirectories: [URL] = []

    /// Registers an additional directory searched first by `getOrLoadSHXFont`.
    /// Duplicate registrations are ignored. The app itself never calls this,
    /// so runtime lookup order is unchanged unless an embedder opts in.
    public static func registerFontDirectory(_ url: URL) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        let key = url.standardizedFileURL.path.lowercased()
        guard !registeredFontDirectories.contains(where: {
            $0.standardizedFileURL.path.lowercased() == key
        }) else { return }
        registeredFontDirectories.insert(url, at: 0)
        shxMiss.removeAll()
        shxFileExistsCache.removeAll()
    }

    /// Load (and cache) a TrueType font from a resolved file path.
    /// Returns nil when the file is missing or unparsable.
    public static func getOrLoadTTFFont(path: String) -> CADTrueTypeFont? {
        let key = path.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let cached = ttfFontCache[key] { return cached }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        guard let font = try? CADTrueTypeFont(url: URL(fileURLWithPath: path)) else {
            return nil
        }
        ttfFontCache[key] = font
        return font
    }

    /// Styled-face sibling of a base TTF path, mirroring the candidate
    /// search in `EngineTextManager.styledFontPath` (Arial Narrow names
    /// first, then generic Bold/Italic suffixes). Returns the base path
    /// when no sibling file exists.
    public static func resolveStyledTTFPath(basePath: String, bold: Bool, italic: Bool) -> String {
        guard bold || italic else { return basePath }
        let baseURL = URL(fileURLWithPath: basePath)
        let directory = baseURL.deletingLastPathComponent()
        let ext = baseURL.pathExtension
        let stem = baseURL.deletingPathExtension().lastPathComponent
        let lowerStem = stem.lowercased()
        var candidates: [String] = []
        func add(_ name: String) {
            guard !name.isEmpty, !candidates.contains(name) else { return }
            candidates.append(name)
        }
        if lowerStem == "arialn" || lowerStem.contains("arial narrow") {
            if bold && italic {
                add("ARIALNBI.TTF"); add("arialnbi.ttf")
                add("Arial Narrow Bold Italic.ttf"); add("Arial Narrow BoldItalic.ttf")
            } else if bold {
                add("ARIALNB.TTF"); add("arialnb.ttf")
                add("Arial Narrow Bold.ttf")
            } else {
                add("ARIALNI.TTF"); add("arialni.ttf")
                add("Arial Narrow Italic.ttf")
            }
        }
        let suffixes: [String]
        if bold && italic {
            suffixes = [" Bold Italic", " BoldItalic", "-BoldItalic", "BI"]
        } else if bold {
            suffixes = [" Bold", "-Bold", "Bold", "B"]
        } else {
            suffixes = [" Italic", "-Italic", "Italic", "I"]
        }
        let extensionSuffix = ext.isEmpty ? "" : ".\(ext)"
        for suffix in suffixes {
            add(stem + suffix + extensionSuffix)
        }
        for candidate in candidates {
            let url = directory.appendingPathComponent(candidate)
            if FileManager.default.fileExists(atPath: url.path) { return url.path }
        }
        return basePath
    }

    private static let platformSHXFontDirectories: [URL] = {
#if os(Windows)
        let environment = ProcessInfo.processInfo.environment
        var programRoots: [String] = []
        for key in ["ProgramW6432", "ProgramFiles", "ProgramFiles(x86)"] {
            guard let value = environment[key], !value.isEmpty else { continue }
            if !programRoots.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) {
                programRoots.append(value)
            }
        }

        var directories: [URL] = []
        var seen = Set<String>()
        for root in programRoots {
            let autodeskRoot = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent("Autodesk", isDirectory: true)
            guard let products = try? FileManager.default.contentsOfDirectory(
                at: autodeskRoot,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]) else { continue }

            for product in products {
                guard product.lastPathComponent.range(
                    of: "AutoCAD",
                    options: [.caseInsensitive, .diacriticInsensitive]) != nil else { continue }
                let values = try? product.resourceValues(forKeys: [.isDirectoryKey])
                guard values?.isDirectory == true else { continue }

                let fonts = product.appendingPathComponent("Fonts", isDirectory: true)
                guard FileManager.default.fileExists(atPath: fonts.path) else { continue }
                let key = fonts.standardizedFileURL.path.lowercased()
                if seen.insert(key).inserted {
                    directories.append(fonts)
                }
            }
        }
        return directories
#else
        return []
#endif
    }()

    private static func shxSearchDirectories() -> [URL] {
        let exeDir = URL(fileURLWithPath: Bundle.main.executablePath ?? ".")
            .deletingLastPathComponent()
        var fontDirectories = registeredFontDirectories
        fontDirectories.append(contentsOf: [
            exeDir.appendingPathComponent("Fonts"),
            URL(fileURLWithPath: "Fonts"),
            exeDir,
            URL(fileURLWithPath: ".")
        ])
        fontDirectories.append(contentsOf: platformSHXFontDirectories)
        return fontDirectories
    }

    private static func shxCandidateFileNames(rawName: String, normName: String) -> [String] {
        var fileNamesToTry: [String] = []
        func add(_ name: String) {
            guard !name.isEmpty else { return }
            if !fileNamesToTry.contains(name) {
                fileNamesToTry.append(name)
            }
        }
        add(rawName)
        add(normName)
        if !normName.hasSuffix(".shx") {
            add(rawName + ".shx")
            add(rawName + ".SHX")
            add(normName + ".shx")
        }
        return fileNamesToTry
    }

    /// Returns whether an SHX font file (including a BigFont) exists on disk in
    /// the SHX search paths, without parsing the file.
    public static func hasSHXFontFile(filename: String) -> Bool {
        let rawName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let normName = rawName.lowercased()
        guard !normName.isEmpty,
              !normName.hasSuffix(".ttf"),
              !normName.hasSuffix(".otf") else {
            return false
        }

        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = shxFileExistsCache[normName] {
            return cached
        }
        if shxFontCache[normName] != nil {
            shxFileExistsCache[normName] = true
            return true
        }
        if shxMiss.contains(normName) {
            shxFileExistsCache[normName] = false
            return false
        }

        let fontDirectories = shxSearchDirectories()
        let fileNamesToTry = shxCandidateFileNames(rawName: rawName, normName: normName)
        for dir in fontDirectories {
            for name in fileNamesToTry {
                let fileURL = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    shxFileExistsCache[normName] = true
                    return true
                }
            }
        }

        shxFileExistsCache[normName] = false
        return false
    }

    /// Returns true when `textStyle` names a BigFont file that cannot be found
    /// on disk. AutoCAD suppresses TEXT/MTEXT/ATTDEF rendering, bounds, and
    /// selection on such styles unless overridden inline by formatted runs.
    public static func hasMissingBigFont(for textStyle: CADTextStyle) -> Bool {
        let bf = textStyle.bigFontFile.trimmingCharacters(in: .whitespacesAndNewlines)
        return !bf.isEmpty && !hasSHXFontFile(filename: bf)
    }

    /// Returns true when `textStyle` has a missing BigFont and `formatted` does
    /// not override the font on any drawable run (`\f...;` inline override).
    public static func hasMissingBigFont(for textStyle: CADTextStyle, formatted: FormattedText?) -> Bool {
        guard hasMissingBigFont(for: textStyle) else { return false }
        if let formatted {
            let defaultFont = formatted.defaultFont.trimmingCharacters(in: .whitespacesAndNewlines)
            let styleName = textStyle.name.trimmingCharacters(in: .whitespacesAndNewlines)
            for paragraph in formatted.paragraphs {
                for run in paragraph.runs {
                    guard !run.text.isEmpty || run.stack != nil else { continue }
                    guard let rawName = run.fontName else { continue }
                    let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { continue }
                    if (!defaultFont.isEmpty && name.caseInsensitiveCompare(defaultFont) == .orderedSame)
                        || (!styleName.isEmpty && name.caseInsensitiveCompare(styleName) == .orderedSame) {
                        continue
                    }
                    return false
                }
            }
        }
        return true
    }

    /// Evaluates whether a text entity/primitive using `style` and `xdata` is
    /// suppressed because its resolved `CADTextStyle` references a missing
    /// BigFont with no inline formatted font override.
    public static func isTextSuppressedByMissingBigFont(
        style: String?,
        textStyles: [String: CADTextStyle],
        xdata: [String: XDataValue]
    ) -> Bool {
        guard !textStyles.isEmpty else { return false }
        let textStyle = CADTextStyle.resolve(style, in: textStyles)
        guard hasMissingBigFont(for: textStyle) else { return false }
        let formatted: FormattedText?
        if let value = xdata["dxf.formattedText"],
           case .string(let json) = value {
            formatted = try? JSONDecoder().decode(FormattedText.self, from: Data(json.utf8))
        } else {
            formatted = nil
        }
        return hasMissingBigFont(for: textStyle, formatted: formatted)
    }

    public static func getOrLoadSHXFont(
        filename: String,
        allowFallback: Bool = true
    ) -> SHXShapeFont? {
        let rawName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let normName = rawName.lowercased()

        if normName.hasSuffix(".ttf") || normName.hasSuffix(".otf") {
            return nil
        }

        cacheLock.lock()
        defer { cacheLock.unlock() }

        if let cached = shxFontCache[normName] {
            return cached
        }

        if shxMiss.contains(normName) {
            if allowFallback && normName != "simplex.shx" {
                return getOrLoadSHXFont(filename: "simplex.shx")
            }
            return nil
        }

        let fontDirectories = shxSearchDirectories()
        let fileNamesToTry = shxCandidateFileNames(rawName: rawName, normName: normName)

        for dir in fontDirectories {
            for name in fileNamesToTry {
                let fileURL = dir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    do {
                        let resolvedPath = fileURL.path.lowercased()
                        let resolvedName = fileURL.lastPathComponent.lowercased()
                        if let cached = shxFontCache[resolvedPath] ?? shxFontCache[resolvedName] {
                            shxFontCache[normName] = cached
                            return cached
                        }

                        let font = try SHXShapeFont(url: fileURL)
                        guard font.isUsable else {
                            print("[CADFontManager] SHX font has no drawable glyphs, using fallback: \(fileURL.path)")
                            continue
                        }
                        print("[CADFontManager] Loaded SHX font: \(fileURL.path)")
                        shxFontCache[normName] = font
                        shxFontCache[resolvedName] = font
                        shxFontCache[resolvedPath] = font
                        return font
                    } catch {
                        print("[CADFontManager] SHX load error for \(fileURL.path): \(error)")
                    }
                }
            }
        }

        // Do not cache the fallback under this name: `allowFallback: false`
        // callers must still learn the exact face is missing. The miss set
        // above keeps repeat fallback lookups to one dictionary hit.
        shxMiss.insert(normName)
        if allowFallback && normName != "simplex.shx" {
            return getOrLoadSHXFont(filename: "simplex.shx")
        }

        return nil
    }


#if os(Windows)
    /// Lazily builds and caches a mapping from font names to filenames
    /// by reading the Windows font registry.
    /// Keys are lowercased: both display names (stripped of "(TrueType)" etc.)
    /// and bare filenames are indexed.
    private static func windowsFontRegistryMap() -> [String: String]? {
        struct RegCache { nonisolated(unsafe) static var map: [String: String]? = nil }
        if let cached = RegCache.map { return cached }

        var map: [String: String] = [:]
        let subKey = "SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Fonts"
        var hKey: HKEY?
        let status = subKey.withCString(encodedAs: UTF16.self) { lpSubKey in
            RegOpenKeyExW(HKEY_LOCAL_MACHINE, lpSubKey, 0, 0x20019, &hKey)
        }
        guard status == ERROR_SUCCESS, let hKey = hKey else {
            print("[CADFontManager] Failed to open Windows font registry key (status=\(status))")
            RegCache.map = [:]
            return nil
        }
        defer { RegCloseKey(hKey) }

        var index: DWORD = 0
        while true {
            let maxLen = 256
            var nameBuf = [WCHAR](repeating: 0, count: maxLen)
            var dataBuf = [WCHAR](repeating: 0, count: maxLen)
            var nameLen: DWORD = DWORD(maxLen)
            var dataLen: DWORD = DWORD(maxLen)
            var valueType: DWORD = 0
            let enumStatus = RegEnumValueW(hKey, index, &nameBuf, &nameLen, nil, &valueType, &dataBuf, &dataLen)
            if enumStatus == ERROR_NO_MORE_ITEMS { break }
            if enumStatus != ERROR_SUCCESS || valueType != REG_SZ || nameLen == 0 || dataLen == 0 {
                index += 1; continue
            }
            let displayName = nameBuf.withUnsafeBufferPointer { buf -> String in
                let end = buf.firstIndex(of: 0) ?? buf.count
                return String(decoding: buf[0..<end], as: UTF16.self)
            }
            let fileName = dataBuf.withUnsafeBufferPointer { buf -> String in
                let end = buf.firstIndex(of: 0) ?? buf.count
                return String(decoding: buf[0..<end], as: UTF16.self)
            }
            let normalized = displayName
                .replacingOccurrences(of: " (TrueType)", with: "")
                .replacingOccurrences(of: " (OpenType)", with: "")
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            let fileLower = fileName.lowercased()
            if !normalized.isEmpty { map[normalized] = fileName }
            map[fileLower] = fileName
            // Also index without extension
            let nameNoExt = (normalized as NSString).deletingPathExtension
            if !nameNoExt.isEmpty, nameNoExt != normalized { map[nameNoExt] = fileName }
            let fileNoExt = (fileLower as NSString).deletingPathExtension
            if !fileNoExt.isEmpty, fileNoExt != fileLower { map[fileNoExt] = fileName }
            index += 1
        }
        RegCache.map = map
        print("[CADFontManager] Indexed \(map.count) entries from Windows font registry")
        return map
    }
#endif

    public static func getTTFEquivalent(filename: String) -> String? {
        let rawName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let normName = rawName.lowercased()

        if normName.hasSuffix(".shx") {
            return nil
        }

        // A style backed by a loadable SHX face — including extension-less
        // names like "romand" or "simplex" — is an SHX style. Never answer
        // with a TrueType substitute here: live-text export would measure
        // and render with the wrong face metrics (SS-11: romand GENERAL
        // NOTES wrapped when set in Arial).
        if !normName.hasSuffix(".ttf") && !normName.hasSuffix(".otf") && !normName.hasSuffix(".ttc") {
            if getOrLoadSHXFont(filename: rawName, allowFallback: false) != nil {
                return nil
            }
        }

        // Cached resolution (hit or miss): no directory walk, no log spam.
        // SHX-backed names above bypass the cache; their loader caches itself.
        cacheLock.lock()
        let cachedHit = ttfPathCache[normName]
        let cachedMiss = ttfPathMiss.contains(normName)
        cacheLock.unlock()
        if let cachedHit { return cachedHit }
        if cachedMiss { return nil }

        let exeDir = URL(fileURLWithPath: Bundle.main.executablePath ?? ".")
            .deletingLastPathComponent()

        var fontDirectories: [URL] = [
            exeDir.appendingPathComponent("Fonts"),
            URL(fileURLWithPath: "Fonts"),
            exeDir,
            URL(fileURLWithPath: "."),
            URL(fileURLWithPath: "/System/Library/Fonts"),
            URL(fileURLWithPath: "/System/Library/Fonts/Supplemental"),
            URL(fileURLWithPath: "/Library/Fonts"),
            URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Fonts")
        ]
#if os(Windows)
        fontDirectories.append(URL(fileURLWithPath: "C:/Windows/Fonts"))
#elseif os(macOS)
        fontDirectories.append(URL(fileURLWithPath: "/System/Library/Fonts"))
        fontDirectories.append(URL(fileURLWithPath: "/Library/Fonts"))
        fontDirectories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Fonts"))
#elseif os(Linux)
        fontDirectories.append(URL(fileURLWithPath: "/usr/share/fonts"))
        fontDirectories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/fonts"))
#endif

        var specificCandidates: [String] = []
        var fallbackCandidates: [String] = []

        func addSpecific(_ name: String) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !specificCandidates.contains(trimmed) {
                specificCandidates.append(trimmed)
            }
        }

        func addFallback(_ name: String) {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !fallbackCandidates.contains(trimmed) {
                fallbackCandidates.append(trimmed)
            }
        }

        addSpecific(rawName)
        addSpecific(normName)
        addSpecific(rawName.uppercased())

        if !normName.hasSuffix(".ttf") && !normName.hasSuffix(".otf") && !normName.hasSuffix(".ttc") {
            addSpecific(rawName + ".ttf")
            addSpecific(rawName + ".TTF")
            addSpecific(normName + ".ttf")
            addSpecific(rawName + ".otf")
            addSpecific(rawName + ".OTF")
            addSpecific(normName + ".otf")
        }

        if normName.contains("arialn") {
            addSpecific("ARIALN.TTF")
            addSpecific("arialn.ttf")
            addSpecific("Arial Narrow.ttf")
            addSpecific("ArialNarrow.ttf")
        } else if normName.contains("lucon") {
            addSpecific("lucon.TTF")
            addSpecific("lucon.ttf")
            addSpecific("LUCON.TTF")
            addSpecific("Lucida Console.ttf")
            addSpecific("LucidaConsole.ttf")
        } else if normName.contains("romans") || normName.contains("simplex") || normName.contains("isocp") {
            addSpecific("RomanS.ttf")
        }

        addFallback("Arial.ttf")
        addFallback("Helvetica.ttc")
        addFallback("Menlo.ttc")
        addFallback("Monaco.ttf")

        /// Helper to search a list of candidates across all font directories.
        /// Returns the resolved path and matched candidate name; logging
        /// happens once per mapping at the call sites, not per entity.
        func search(_ candidates: [String]) -> (path: String, name: String)? {
            for dir in fontDirectories {
                for name in candidates {
                    let lowerName = name.lowercased()
                    guard lowerName.hasSuffix(".ttf") || lowerName.hasSuffix(".otf") || lowerName.hasSuffix(".ttc") else {
                        continue
                    }
                    let fileURL = dir.appendingPathComponent(name)
                    if FileManager.default.fileExists(atPath: fileURL.path) {
                        return (fileURL.path, name)
                    }
                }
            }
            return nil
        }

        // Phase 1: search for the exact requested font name in all directories.
        if let found = search(specificCandidates) {
            return rememberTTFResolution(filename: filename, label: "specific", displayName: found.name, path: found.path)
        }

#if os(Windows)
        // Phase 2: Windows registry fallback — resolve display name → filename.
        if let regMap = windowsFontRegistryMap(),
           let resolvedName = regMap[normName] ?? regMap[rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] {
            let windowsDir = URL(fileURLWithPath: "C:/Windows/Fonts")
            for name in [resolvedName, resolvedName.lowercased()] {
                let url = windowsDir.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: url.path) {
                    return rememberTTFResolution(filename: filename, label: "from registry", displayName: resolvedName, path: url.path)
                }
            }
        }
#endif

        // Phase 3: fall back to generic fonts (Arial, Helvetica, etc.).
        if let found = search(fallbackCandidates) {
            return rememberTTFResolution(filename: filename, label: "fallback", displayName: found.name, path: found.path)
        }

        cacheLock.lock()
        let alreadyLogged = !ttfPathMiss.insert(normName).inserted
        cacheLock.unlock()
        if !alreadyLogged {
            print("[CADFontManager] No TTF font found for DXF font '\(filename)'")
        }
        return nil
    }

    /// Font type for UI categorization.
    public enum FontType: String, Sendable, CaseIterable {
        case shxShape = "SHX"
        case truetype = "TTF"
    }

    /// Result type for available fonts listing.
    public struct AvailableFont: Sendable {
        public let name: String
        public let path: String
        public let type: FontType

        public init(name: String, path: String, type: FontType) {
            self.name = name
            self.path = path
            self.type = type
        }
    }

    /// Returns all available fonts from the Fonts/ directory.
    /// Scans for both .shx shape fonts and .ttf/.otf/.ttc TrueType fonts.
    /// Results are cached for the session.
    public static func availableFonts() -> [AvailableFont] {
        struct Cache { nonisolated(unsafe) static var fonts: [AvailableFont]? = nil }
        if let cached = Cache.fonts { return cached }

        var fonts: [AvailableFont] = []
        var seen: Set<String> = []

        let exeDir = URL(fileURLWithPath: Bundle.main.executablePath ?? ".")
            .deletingLastPathComponent()

        var fontDirectories = [
            exeDir.appendingPathComponent("Fonts"),
            URL(fileURLWithPath: "Fonts"),
        ]
#if os(Windows)
        fontDirectories.append(URL(fileURLWithPath: "C:/Windows/Fonts"))
#elseif os(macOS)
        fontDirectories.append(URL(fileURLWithPath: "/System/Library/Fonts"))
        fontDirectories.append(URL(fileURLWithPath: "/Library/Fonts"))
        fontDirectories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Fonts"))
#elseif os(Linux)
        fontDirectories.append(URL(fileURLWithPath: "/usr/share/fonts"))
        fontDirectories.append(URL(fileURLWithPath: "/usr/local/share/fonts"))
        fontDirectories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/fonts"))
        fontDirectories.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".fonts"))
#endif

        for dir in fontDirectories {
            guard let enumerator = FileManager.default.enumerator(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }

            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
                if values?.isDirectory == true { continue }

                let ext = url.pathExtension.lowercased()
                let name = url.lastPathComponent
                let dedupeKey = url.deletingPathExtension().lastPathComponent.lowercased()

                guard !seen.contains(dedupeKey) else { continue }

                if ext == "shx" {
                    seen.insert(dedupeKey)
                    fonts.append(AvailableFont(name: name, path: url.path, type: .shxShape))
                } else if ext == "ttf" || ext == "otf" || ext == "ttc" {
                    seen.insert(dedupeKey)
                    fonts.append(AvailableFont(name: name, path: url.path, type: .truetype))
                }
            }
        }

        // Sort: SHX first, then TTF, both alphabetically
        fonts.sort { a, b in
            if a.type != b.type { return a.type == .shxShape }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        Cache.fonts = fonts
        return fonts
    }

    public static func debugFontLookup(_ filename: String) {
        let rawName = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        let exeDir = URL(fileURLWithPath: Bundle.main.executablePath ?? ".")
            .deletingLastPathComponent()

        var dirs = [
            exeDir.appendingPathComponent("Fonts"),
            URL(fileURLWithPath: "Fonts"),
            exeDir,
            URL(fileURLWithPath: ".")
        ]
#if os(Windows)
        dirs.append(URL(fileURLWithPath: "C:/Windows/Fonts"))
#endif

        print("[CADFontManager] lookup '\(filename)'")
        for dir in dirs {
            let url = dir.appendingPathComponent(rawName)
            print("[CADFontManager]   \(url.path) exists=\(FileManager.default.fileExists(atPath: url.path))")
        }
    }
}
