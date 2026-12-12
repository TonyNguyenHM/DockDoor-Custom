import AppKit
import SwiftUI

struct ChromeProfile: Equatable {
    let name: String
    var profileName: String { name }
    let profileDir: String
    let avatarImage: NSImage?
    let isIncognito: Bool

    init(name: String, profileDir: String, avatarImage: NSImage?, isIncognito: Bool = false) {
        self.name = name
        self.profileDir = profileDir
        self.avatarImage = avatarImage
        self.isIncognito = isIncognito
    }

    static func == (lhs: ChromeProfile, rhs: ChromeProfile) -> Bool {
        lhs.name == rhs.name && lhs.profileDir == rhs.profileDir && lhs.avatarImage === rhs.avatarImage && lhs.isIncognito == rhs.isIncognito
    }
}

enum ChromeProfileResolver {
    static let chromeBundleIdentifier = "com.google.Chrome"

    private static let fallbackPictureFileName = "Google Profile Picture.png"
    private static let titleMarker = " - Google Chrome - "
    private static let incognitoSuffix = "(incognito)"

    private struct Entry {
        let profileDir: String
        let name: String?
        let gaiaName: String?
        let pictureFileName: String?
        let fillColor: NSColor?
        let colorSeed: Int?
    }

    private static let lock = NSLock()
    private static var cachedEntries: [Entry] = []
    private static var avatarCache: [String: NSImage?] = [:]
    private static var cachedIncognitoImage: NSImage?
    private static var didInitialLoad = false
    private static var localStateReadFailed = false
    private static var hasPromptedForAccessThisSession = false
    private static var scopedChromeRoot: URL?
    private static let bookmarkKey = "chromeProfileFolderBookmark"
    private static let accessPromptDeclinedKey = "chromeProfileAccessPromptDeclinedAt"

    private static let watchQueue = DispatchQueue(label: "com.dockdoor.chrome-profile-watcher")
    private static var fileSource: DispatchSourceFileSystemObject?

    private struct PictureWatcherBox {
        let dirSource: DispatchSourceFileSystemObject?
        let fileSource: DispatchSourceFileSystemObject?
        let picPath: String?
        let picModificationDate: Date?
    }

    private static var pictureWatchers: [String: PictureWatcherBox] = [:]

    private static var chromeRoot: URL {
        resolvedScopedChromeRoot() ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
    }

    private static var localStateURL: URL {
        chromeRoot.appendingPathComponent("Local State")
    }

    private static func normalizedProfileName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (Chrome của bạn)", " (Your Chrome)"] where name.hasSuffix(suffix) {
            name = String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return name
    }

    static func profileName(fromWindowTitle title: String?) -> String? {
        guard let title, !title.isEmpty else { return nil }
        let effectiveTitle = removingIncognitoSuffix(title)
        guard let range = effectiveTitle.range(of: titleMarker, options: .backwards) else { return nil }
        let name = normalizedProfileName(String(effectiveTitle[range.upperBound...]))
        return name.isEmpty ? nil : name
    }

    static func isIncognito(windowTitle title: String?) -> Bool {
        guard let title, !title.isEmpty else { return false }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasSuffix(incognitoSuffix) { return true }
        return profileName(fromWindowTitle: title)?.lowercased() == "incognito"
    }

    private static func removingIncognitoSuffix(_ title: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasSuffix(incognitoSuffix) else { return title }
        let end = trimmed.index(trimmed.endIndex, offsetBy: -incognitoSuffix.count)
        return trimmed[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func strippedTitle(_ title: String, profileName: String) -> String {
        let effectiveTitle = removingIncognitoSuffix(title)
        guard let range = effectiveTitle.range(of: titleMarker, options: .backwards),
              normalizedProfileName(String(effectiveTitle[range.upperBound...])) == normalizedProfileName(profileName),
              range.lowerBound > effectiveTitle.startIndex
        else { return effectiveTitle }
        return String(effectiveTitle[..<range.lowerBound])
    }

    static func resolvedProfile(bundleIdentifier: String?, windowTitle: String?) -> ChromeProfile? {
        guard bundleIdentifier == chromeBundleIdentifier,
              let windowTitle, !windowTitle.isEmpty
        else { return nil }

        let incognito = isIncognito(windowTitle: windowTitle)
        guard let profileName = profileName(fromWindowTitle: windowTitle) else {
            return incognito ? syntheticIncognitoProfile() : nil
        }
        if profileName.lowercased() == "incognito" {
            return syntheticIncognitoProfile()
        }

        lock.lock()
        defer { lock.unlock() }

        let entries = currentEntriesLocked()
        let key = profileName.lowercased()
        let entry = entries.first(where: {
            $0.name?.lowercased() == key || $0.gaiaName?.lowercased() == key
        })

        if let entry {
            // Single-profile Chrome windows stay unchanged (except Incognito).
            guard entries.count > 1 || incognito else { return nil }
            return ChromeProfile(
                name: profileName,
                profileDir: entry.profileDir,
                avatarImage: incognito ? incognitoAvatarImage() : avatarImage(for: entry, displayName: profileName),
                isIncognito: incognito
            )
        }

        // Fallback when Local State is unreadable (e.g. TCC) or has no match:
        // still surface the profile extracted from the window title.
        return ChromeProfile(
            name: profileName,
            profileDir: "",
            avatarImage: incognito ? incognitoAvatarImage() : fallbackInitialsAvatarImage(for: profileName),
            isIncognito: incognito
        )
    }

    static func resolvedProfile(for windowInfo: WindowInfo) -> ChromeProfile? {
        resolvedProfile(bundleIdentifier: windowInfo.app.bundleIdentifier, windowTitle: windowInfo.windowName)
    }

    static func profileName(for windowInfo: WindowInfo) -> String? {
        resolvedProfile(for: windowInfo)?.profileName
    }

    static func displayTitle(for windowInfo: WindowInfo) -> String? {
        guard let title = windowInfo.windowName else { return nil }
        guard let profile = resolvedProfile(for: windowInfo) else { return title }
        return strippedTitle(title, profileName: profile.name)
    }

    /// Stable, slot-preserving grouping: Chrome windows keep their slots but are
    /// ordered within them by profile, so same-profile windows end up adjacent.
    static func groupedByProfile(_ windows: [WindowInfo]) -> [WindowInfo] {
        let chromeIndices = windows.indices.filter { windows[$0].app.bundleIdentifier == chromeBundleIdentifier }
        guard chromeIndices.count > 1 else { return windows }

        let sortedChrome = chromeIndices
            .map { windows[$0] }
            .sorted { (resolvedProfile(for: $0)?.profileName.lowercased() ?? "") < (resolvedProfile(for: $1)?.profileName.lowercased() ?? "") }

        var result = windows
        for (slot, window) in zip(chromeIndices, sortedChrome) {
            result[slot] = window
        }
        return result
    }

    private static func syntheticIncognitoProfile() -> ChromeProfile {
        lock.lock()
        defer { lock.unlock() }
        _ = currentEntriesLocked()
        return ChromeProfile(name: "Incognito", profileDir: "", avatarImage: incognitoAvatarImage(), isIncognito: true)
    }

    // MARK: - Security-scoped Chrome folder access

    private static func resolvedScopedChromeRoot() -> URL? {
        if let scopedChromeRoot { return scopedChromeRoot }
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }

        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) else {
            UserDefaults.standard.removeObject(forKey: bookmarkKey)
            return nil
        }
        guard url.startAccessingSecurityScopedResource() else { return nil }
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("Local State").path) else {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.removeObject(forKey: bookmarkKey)
            return nil
        }
        scopedChromeRoot = url
        if stale, let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        }
        return url
    }

    static var localStateNeedsAccessGrant: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard localStateReadFailed else { return false }
        return resolvedScopedChromeRoot() == nil
    }

    static func promptForChromeFolderAccessIfNeeded() {
        guard !hasPromptedForAccessThisSession, localStateNeedsAccessGrant else { return }
        if let declinedAt = UserDefaults.standard.object(forKey: accessPromptDeclinedKey) as? Date,
           Date().timeIntervalSince(declinedAt) < 7 * 24 * 3600
        {
            return
        }
        hasPromptedForAccessThisSession = true
        presentChromeFolderPicker()
    }

    static func requestChromeFolderAccessFromUser() {
        if let scopedChromeRoot {
            scopedChromeRoot.stopAccessingSecurityScopedResource()
            ChromeProfileResolver.scopedChromeRoot = nil
        }
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
        UserDefaults.standard.removeObject(forKey: accessPromptDeclinedKey)
        hasPromptedForAccessThisSession = false
        presentChromeFolderPicker()
    }

    private static func presentChromeFolderPicker() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Allow DockDoor to read Chrome profiles")
        panel.message = String(localized: "Select the folder named Chrome inside the Google folder (full path: ~/Library/Application Support/Google/Chrome) so DockDoor can show real profile photos on window previews.")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google", isDirectory: true)

        guard panel.runModal() == .OK, let url = panel.url else {
            UserDefaults.standard.set(Date(), forKey: accessPromptDeclinedKey)
            return
        }
        guard url.startAccessingSecurityScopedResource() else {
            UserDefaults.standard.set(Date(), forKey: accessPromptDeclinedKey)
            return
        }
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent("Local State").path) else {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(Date(), forKey: accessPromptDeclinedKey)
            return
        }

        do {
            let data = try url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: bookmarkKey)
            UserDefaults.standard.removeObject(forKey: accessPromptDeclinedKey)
        } catch {
            url.stopAccessingSecurityScopedResource()
            UserDefaults.standard.set(Date(), forKey: accessPromptDeclinedKey)
            return
        }

        lock.lock()
        scopedChromeRoot = url
        cachedEntries = []
        didInitialLoad = false
        avatarCache.removeAll()
        detachWatcherLocked()
        for box in pictureWatchers.values {
            box.dirSource?.cancel()
            box.fileSource?.cancel()
        }
        pictureWatchers.removeAll()
        lock.unlock()
    }

    // MARK: - Local State (zero-polling watcher, in-memory lookups)

    private static func currentEntriesLocked() -> [Entry] {
        if fileSource == nil {
            attachWatcherLocked()
            if !didInitialLoad, let parsed = parseEntries(at: localStateURL) {
                cachedEntries = parsed
                didInitialLoad = true
                reconcilePictureWatchersLocked()
            }
        }
        return cachedEntries
    }

    private static func attachWatcherLocked() {
        guard fileSource == nil else { return }
        let descriptor = open(localStateURL.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend],
            queue: watchQueue
        )
        source.setEventHandler { handleWatcherEvent() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        fileSource = source
    }

    private static func detachWatcherLocked() {
        fileSource?.cancel()
        fileSource = nil
    }

    private static func handleWatcherEvent() {
        lock.lock()
        defer { lock.unlock() }

        let events = fileSource?.data ?? []
        if let parsed = parseEntries(at: localStateURL) {
            cachedEntries = parsed
            didInitialLoad = true
            avatarCache.removeAll()
            cachedIncognitoImage = nil
            reconcilePictureWatchersLocked()
        }

        if events.contains(.rename) || events.contains(.delete) {
            // Atomic writes replace the inode; re-attach to the new file.
            detachWatcherLocked()
            attachWatcherLocked()
        }
    }

    // MARK: - Profile picture watcher

    private static func makePictureWatcher(atPath path: String, isDirectory: Bool) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .extend, .attrib],
            queue: watchQueue
        )
        source.setEventHandler { handleProfilePictureEvent(isDirectory: isDirectory) }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private static func handleProfilePictureEvent(isDirectory: Bool) {
        lock.lock()
        defer { lock.unlock() }

        // File sources only fire for the picture itself; directory sources fire
        // for any entry in the (busy) profile folder, so only clear the avatar
        // cache when the picture path/mtime actually changed.
        let changed = reconcilePictureWatchersLocked()
        if !isDirectory || changed {
            avatarCache.removeAll()
        }
    }

    @discardableResult
    private static func reconcilePictureWatchersLocked() -> Bool {
        var changed = false
        let desiredDirs = Set(cachedEntries.map(\.profileDir))

        for (profileDir, box) in pictureWatchers where !desiredDirs.contains(profileDir) {
            box.dirSource?.cancel()
            box.fileSource?.cancel()
            pictureWatchers.removeValue(forKey: profileDir)
            changed = true
        }

        for entry in cachedEntries {
            let profileDirURL = chromeRoot.appendingPathComponent(entry.profileDir, isDirectory: true)
            let candidates = [entry.pictureFileName, fallbackPictureFileName].compactMap { nonEmpty($0) }
            let picURL = candidates.map { profileDirURL.appendingPathComponent($0) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
            let picModDate = picURL.flatMap {
                (try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate]) as? Date
            }

            if let box = pictureWatchers[entry.profileDir],
               box.picPath == picURL?.path,
               box.picModificationDate == picModDate
            {
                continue
            }

            if let box = pictureWatchers[entry.profileDir] {
                box.dirSource?.cancel()
                box.fileSource?.cancel()
            }
            changed = true
            pictureWatchers[entry.profileDir] = PictureWatcherBox(
                dirSource: makePictureWatcher(atPath: profileDirURL.path, isDirectory: true),
                fileSource: picURL.flatMap { makePictureWatcher(atPath: $0.path, isDirectory: false) },
                picPath: picURL?.path,
                picModificationDate: picModDate
            )
        }
        return changed
    }

    private static func parseEntries(at url: URL) -> [Entry]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            localStateReadFailed = true
            return nil
        }
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let infoCache = profile["info_cache"] as? [String: [String: Any]]
        else { return nil }
        localStateReadFailed = false

        // Sort by profile directory so duplicate display names (e.g. several
        // "Gia Huy" profiles) consistently match the earliest profile first.
        return infoCache.map { profileDir, info in
            Entry(
                profileDir: profileDir,
                name: nonEmpty(info["name"] as? String),
                gaiaName: nonEmpty(info["gaia_name"] as? String),
                pictureFileName: nonEmpty(info["gaia_picture_file_name"] as? String),
                fillColor: themeColor(from: info["default_avatar_fill_color"]) ?? themeColor(from: info["profile_highlight_color"]),
                colorSeed: (info["profile_color_seed"] as? NSNumber)?.intValue
            )
        }.sorted { $0.profileDir.localizedStandardCompare($1.profileDir) == .orderedAscending }
    }

    private static func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.isEmpty else { return nil }
        return string
    }

    // MARK: - Theme color

    private static func themeColor(from value: Any?) -> NSColor? {
        switch value {
        case let number as NSNumber:
            let raw = number.uint32Value
            guard raw != 0 else { return nil }
            if raw > 0xFF_FFFF {
                let alpha = CGFloat((raw >> 24) & 0xFF) / 255
                guard alpha > 0 else { return nil }
                return NSColor(
                    deviceRed: CGFloat((raw >> 16) & 0xFF) / 255,
                    green: CGFloat((raw >> 8) & 0xFF) / 255,
                    blue: CGFloat(raw & 0xFF) / 255,
                    alpha: alpha
                )
            }
            return NSColor(
                deviceRed: CGFloat((raw >> 16) & 0xFF) / 255,
                green: CGFloat((raw >> 8) & 0xFF) / 255,
                blue: CGFloat(raw & 0xFF) / 255,
                alpha: 1
            )
        case let string as String:
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hex = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
            if let parsed = UInt32(hex, radix: 16), hex.count == 6 || hex.count == 8 {
                return themeColor(from: NSNumber(value: parsed))
            }
            if let parsed = Int(trimmed) {
                return themeColor(from: NSNumber(value: parsed))
            }
            return nil
        default:
            return nil
        }
    }

    private static func color(fromSeed seed: Int) -> NSColor {
        let hue = Double(((seed % 360) + 360) % 360) / 360
        return NSColor(deviceHue: hue, saturation: 0.6, brightness: 0.5, alpha: 1)
    }

    private static func deterministicColor(for name: String) -> NSColor {
        var hash: UInt32 = 5381
        for byte in name.lowercased().utf8 {
            hash = hash &* 33 &+ UInt32(byte)
        }
        return color(fromSeed: Int(hash % 360))
    }

    // MARK: - Avatar

    private static func avatarImage(for entry: Entry, displayName: String) -> NSImage? {
        let candidates = [entry.pictureFileName, fallbackPictureFileName].compactMap { $0 }
        let cacheKey = entry.profileDir + "|" + displayName.lowercased() + "|" + candidates.joined(separator: "|")
        if let cached = avatarCache[cacheKey] {
            return cached
        }

        var image: NSImage?
        for fileName in candidates {
            let url = chromeRoot.appendingPathComponent(entry.profileDir, isDirectory: true).appendingPathComponent(fileName)
            if let loaded = circularCroppedImage(at: url) {
                image = loaded
                break
            }
        }
        if image == nil {
            image = initialsAvatarImage(for: entry, displayName: displayName)
        }
        avatarCache[cacheKey] = image
        return image
    }

    private static func initials(for displayName: String) -> String {
        let words = displayName.split(separator: " ").compactMap { $0.first }
        let letters: [Character]
        if words.count >= 2, let first = words.first, let last = words.last {
            letters = [first, last]
        } else {
            letters = Array(words.prefix(1))
        }
        let result = String(letters).uppercased()
        return result.isEmpty ? "?" : result
    }

    private static func fallbackInitialsAvatarImage(for profileName: String) -> NSImage {
        let cacheKey = "fallback-initials|" + profileName.lowercased()
        if let cachedImage = avatarCache[cacheKey] ?? nil {
            return cachedImage
        }
        let image = initialsAvatarImage(color: deterministicColor(for: profileName), displayName: profileName)
        avatarCache[cacheKey] = image
        return image
    }

    private static func initialsAvatarImage(for entry: Entry, displayName: String) -> NSImage {
        let color = entry.fillColor ?? entry.colorSeed.map { color(fromSeed: $0) } ?? deterministicColor(for: displayName)
        return initialsAvatarImage(color: color, displayName: displayName)
    }

    private static func initialsAvatarImage(color: NSColor, displayName: String) -> NSImage {
        let size = NSSize(width: 40, height: 40)
        let image = NSImage(size: size)
        image.lockFocus()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).addClip()
        color.setFill()
        NSRect(origin: .zero, size: size).fill()

        let initials = initials(for: displayName)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (initials as NSString).size(withAttributes: attributes)
        (initials as NSString).draw(
            at: NSPoint(x: (size.width - textSize.width) / 2, y: (size.height - textSize.height) / 2),
            withAttributes: attributes
        )
        image.unlockFocus()
        return image
    }

    private static func incognitoAvatarImage() -> NSImage? {
        if let cachedIncognitoImage { return cachedIncognitoImage }

        var tintedSymbol: NSImage?
        if let symbol = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 20, weight: .semibold))
        {
            let tinted = NSImage(size: symbol.size)
            tinted.lockFocus()
            symbol.draw(at: .zero, from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.white.setFill()
            NSRect(origin: .zero, size: symbol.size).fill(using: .sourceIn)
            tinted.unlockFocus()
            tintedSymbol = tinted
        }

        let size = NSSize(width: 40, height: 40)
        let image = NSImage(size: size)
        image.lockFocus()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).addClip()
        NSColor(deviceRed: 32.0 / 255, green: 33.0 / 255, blue: 36.0 / 255, alpha: 1).setFill()
        NSRect(origin: .zero, size: size).fill()

        if let tintedSymbol {
            let symbolSize = NSSize(width: 22, height: 22)
            tintedSymbol.draw(
                in: NSRect(x: (size.width - symbolSize.width) / 2, y: (size.height - symbolSize.height) / 2, width: symbolSize.width, height: symbolSize.height),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
        image.unlockFocus()
        cachedIncognitoImage = image
        return image
    }

    private static func circularCroppedImage(at url: URL) -> NSImage? {
        guard let source = NSImage(contentsOf: url), source.size.width > 0, source.size.height > 0 else {
            return nil
        }
        let size = NSSize(width: 40, height: 40)
        let side = min(source.size.width, source.size.height)
        let sourceRect = NSRect(
            x: (source.size.width - side) / 2,
            y: (source.size.height - side) / 2,
            width: side,
            height: side
        )
        let cropped = NSImage(size: size)
        cropped.lockFocus()
        NSBezierPath(ovalIn: NSRect(origin: .zero, size: size)).addClip()
        source.draw(in: NSRect(origin: .zero, size: size), from: sourceRect, operation: .sourceOver, fraction: 1)
        cropped.unlockFocus()
        return cropped
    }
}

struct ChromeProfileBadge: View {
    let profile: ChromeProfile

    var body: some View {
        Group {
            if profile.isIncognito {
                incognitoBadge
            } else {
                badge
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
    }

    private var badge: some View {
        HStack(spacing: 4) {
            if let avatarImage = profile.avatarImage {
                Image(nsImage: avatarImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .clipShape(Circle())
            }
            Text(profile.name)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .padding(.leading, profile.avatarImage == nil ? 6 : 2)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .background(.ultraThinMaterial, in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        }
    }

    private var incognitoBadge: some View {
        HStack(spacing: 4) {
            if let avatarImage = profile.avatarImage {
                Image(nsImage: avatarImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .clipShape(Circle())
            } else {
                Image(systemName: "eye.slash.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 20, height: 20)
            }
            Text(profile.name)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
        }
        .fixedSize(horizontal: true, vertical: false)
        .foregroundStyle(.white)
        .padding(.leading, profile.avatarImage == nil ? 6 : 2)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .background(Color(red: 32.0 / 255, green: 33.0 / 255, blue: 36.0 / 255), in: Capsule(style: .continuous))
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.25), lineWidth: 1)
        }
    }

    private var accessibilityLabel: String {
        if profile.isIncognito, profile.name.lowercased() != "incognito" {
            return "\(profile.name) (Incognito)"
        }
        return profile.name
    }
}
