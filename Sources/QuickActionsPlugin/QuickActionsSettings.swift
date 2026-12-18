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

    /// Copies the actions out of the old in-bundle file the first time the new file is needed.
    /// The old file is left alone; the next plugin update removes it with the bundle.
    static func migrateLegacyFile(from legacy: URL, to destination: URL) {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path),
            let data = try? Data(contentsOf: legacy)
        else { return }
        try? writeAtomically(data, to: destination)
    }

    /// Writes a 0600 temp file next to the target and renames it into place, so a reader never
    /// sees half a file and the commands in it are private from the moment the file exists.
    static func writeAtomically(_ data: Data, to url: URL) throws {
        // Write through a symlink (e.g. a dotfiles checkout) instead of replacing it.
        let target = url.resolvingSymlinksInPath()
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

    private func saveActions() {
        let url = URL(fileURLWithPath: resolvedConfigPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(QuickActionsConfig(actions: actions)) else { return }
        try? Self.writeAtomically(data, to: url)
    }

    // MARK: - CRUD

    func addAction(_ action: QuickAction) {
        actions.append(action)
        saveActions()
    }

    func updateAction(_ action: QuickAction) {
        guard let idx = actions.firstIndex(where: { $0.id == action.id }) else { return }
        actions[idx] = action
        saveActions()
    }

    func deleteAction(id: UUID) {
        actions.removeAll { $0.id == id }
        saveActions()
    }
}
