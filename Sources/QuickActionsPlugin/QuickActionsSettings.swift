import Foundation
import StatusBarKit

@MainActor
@Observable
final class QuickActionsSettings: WidgetConfigProvider {
    static let shared = QuickActionsSettings()

    let configID = "quick-actions"

    /// Outside the plugin bundle: installing an update replaces the whole bundle directory.
    static let defaultConfigPath = "~/.config/statusbar/quickactions.json"
    /// Where earlier versions kept the actions. Saved StatusBar configs still carry this path.
    static let legacyConfigPath = "~/.config/statusbar/plugins/quickactions.statusplugin/config.json"
    private var suppressNotify = false

    var configPath: String {
        didSet { if !suppressNotify { WidgetConfigRegistry.shared.notifySettingsChanged() } }
    }

    private(set) var actions: [QuickAction] = []

    private init() {
        let cfg = WidgetConfigRegistry.shared.values(for: "quick-actions")
        configPath = Self.effectivePath(cfg?["configPath"]?.stringValue)
        WidgetConfigRegistry.shared.register(self)
        loadActions()
    }

    // MARK: - WidgetConfigProvider

    func exportConfig() -> [String: ConfigValue] {
        ["configPath": .string(configPath)]
    }

    func applyConfig(_ values: [String: ConfigValue]) {
        suppressNotify = true
        defer { suppressNotify = false }
        if let v = values["configPath"]?.stringValue { configPath = Self.effectivePath(v) }
        loadActions()
    }

    // MARK: - Path Resolution

    var resolvedConfigPath: String {
        (configPath as NSString).expandingTildeInPath
    }

    /// The configured path, with the old in-bundle default replaced by the new default.
    static func effectivePath(_ stored: String?) -> String {
        guard let stored, expand(stored) != expand(legacyConfigPath) else { return defaultConfigPath }
        return stored
    }

    private static func expand(_ path: String) -> String {
        (path as NSString).expandingTildeInPath
    }

    /// Moves the old in-bundle file to the new location the first time the new file is needed.
    /// The move is exclusive: a file already at the destination (e.g. created by a dotfiles sync
    /// in the meantime) is kept, and the old file is then left alone.
    static func migrateLegacyFile(from legacy: URL, to destination: URL) {
        guard renamex_np(legacy.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { return }
        // The commands in the file are private, as with files this plugin writes itself.
        // NOFOLLOW: if the old file was a symlink, leave the file it points to alone.
        fchmodat(AT_FDCWD, destination.path, 0o600, AT_SYMLINK_NOFOLLOW)
    }

    /// Writes a 0600 temp file next to the target and renames it into place, so a reader never
    /// sees half a file and the commands in it are private from the moment the file exists.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        // Write through a symlink (e.g. a dotfiles checkout) instead of replacing it.
        let target = url.resolvingSymlinksInPath()
        if isSymlink(target) {
            try createThroughDanglingLink(data, link: target)
            return
        }
        let dir = target.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
            guard rename(tmp.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            unlink(tmp.path)
            throw error
        }
    }

    /// `resolvingSymlinksInPath()` leaves a link to a missing file unresolved, and renaming onto
    /// it would replace the link. Such a link is followed by hand and its target created, but
    /// only inside a directory that already exists.
    private static func createThroughDanglingLink(_ data: Data, link: URL) throws {
        var target = link
        for _ in 0 ..< 32 where isSymlink(target) {
            let destination = try FileManager.default.destinationOfSymbolicLink(atPath: target.path)
            target = URL(fileURLWithPath: destination, relativeTo: target.deletingLastPathComponent()).absoluteURL
        }
        guard !isSymlink(target) else { throw POSIXError(.ELOOP) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { throw QuickActionsSettingsError.linkTargetDirectoryMissing(link: link.path, target: target.path) }
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            unlink(target.path)
            throw error
        }
    }

    private static func isSymlink(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFLNK
    }

    // MARK: - JSON I/O

    func loadActions() {
        let url = URL(fileURLWithPath: resolvedConfigPath)
        if resolvedConfigPath == Self.expand(Self.defaultConfigPath) {
            Self.migrateLegacyFile(from: URL(fileURLWithPath: Self.expand(Self.legacyConfigPath)), to: url)
        }
        guard let data = try? Data(contentsOf: url) else {
            actions = []
            return
        }
        let config = try? JSONDecoder().decode(QuickActionsConfig.self, from: data)
        actions = config?.actions ?? []
    }

    /// Saves `newActions` and only then makes them the current list, so the list on screen
    /// never shows an edit that is not on disk.
    private func save(_ newActions: [QuickAction]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(QuickActionsConfig(actions: newActions))
        try Self.writeAtomically(data, to: URL(fileURLWithPath: resolvedConfigPath))
        actions = newActions
    }

    // MARK: - CRUD

    func addAction(_ action: QuickAction) throws {
        try save(actions + [action])
    }

    func updateAction(_ action: QuickAction) throws {
        guard let idx = actions.firstIndex(where: { $0.id == action.id }) else { return }
        var updated = actions
        updated[idx] = action
        try save(updated)
    }

    func deleteAction(id: UUID) throws {
        try save(actions.filter { $0.id != id })
    }
}

enum QuickActionsSettingsError: LocalizedError {
    case linkTargetDirectoryMissing(link: String, target: String)

    var errorDescription: String? {
        switch self {
        case .linkTargetDirectoryMissing(let link, let target):
            "\(link) is a link to \(target), whose folder does not exist."
        }
    }
}
