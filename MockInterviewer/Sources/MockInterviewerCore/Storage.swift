import Foundation
import Security

/// Mock Interviewer's own namespace. Nothing here is shared with
/// PermanentUnderclass or any other app.
public enum AppNamespace {
    public static let bundleIdentifier = "com.newtypekk.mockinterviewer"
    public static let keychainService = "com.newtypekk.mockinterviewer"
    public static let defaultsSuite = "com.newtypekk.mockinterviewer"
    public static let supportFolderName = "MockInterviewer"
}

/// Non-secret preferences. Resume/job selections are deliberately not stored:
/// each practice needs an explicit selection.
public struct InterviewSettings: Equatable, Sendable {
    public var selectedProfileFileName: String
    public var usePermanentUnderclassKey = false
    public var durationMinutes: Int
    public var turnMode: TurnMode
    public var voice: String
    public var model: String
    public var transcribeCandidate: Bool
    public var noiseReduction: ProviderSessionConfiguration.NoiseReduction
    public var echoTailMilliseconds: Int

    public static let defaults = InterviewSettings(
        selectedProfileFileName: InterviewerProfile.genericTechnicalScreenerFileName,
        durationMinutes: 20,
        turnMode: .manual,
        voice: OpenAIRealtimeCodec.defaultVoice,
        model: OpenAIRealtimeCodec.defaultModel,
        transcribeCandidate: false,
        noiseReduction: .farField,
        echoTailMilliseconds: 600
    )
}

/// The subset of UserDefaults used for settings, so tests can use memory
/// instead of writing preference files.
public protocol SettingsBackingStore: AnyObject {
    func object(forKey key: String) -> Any?
    func set(_ value: Any?, forKey key: String)
}

extension UserDefaults: SettingsBackingStore {}

public final class InMemorySettingsBackingStore: SettingsBackingStore {
    private var values: [String: Any] = [:]
    public init() {}
    public func object(forKey key: String) -> Any? { values[key] }
    public func set(_ value: Any?, forKey key: String) { values[key] = value }
}

public final class SettingsStore {
    private let defaults: SettingsBackingStore
    private enum Key {
        static let profile = "selectedProfileFileName"
        static let sharedKey = "usePermanentUnderclassKey"
        static let duration = "durationMinutes"
        static let turnMode = "turnMode"
        static let voice = "voice"
        static let model = "model"
        static let transcribe = "transcribeCandidate"
        static let noise = "noiseReduction"
        static let echoTail = "echoTailMilliseconds"
    }

    /// Uses Mock Interviewer's own defaults domain. Inside the app bundle that
    /// is the standard domain (same identifier); as a bare executable it is the
    /// explicit suite, so `swift run` never writes to another app's domain.
    public init(defaults: SettingsBackingStore? = nil) {
        if let defaults {
            self.defaults = defaults
        } else if Bundle.main.bundleIdentifier == AppNamespace.defaultsSuite {
            self.defaults = UserDefaults.standard as SettingsBackingStore
        } else {
            self.defaults = UserDefaults(suiteName: AppNamespace.defaultsSuite) ?? InMemorySettingsBackingStore()
        }
    }

    public func load() -> InterviewSettings {
        var settings = InterviewSettings.defaults
        func string(_ key: String) -> String? { defaults.object(forKey: key) as? String }
        func integer(_ key: String) -> Int? { (defaults.object(forKey: key) as? NSNumber)?.intValue }

        if let value = string(Key.profile), !value.isEmpty {
            settings.selectedProfileFileName = value
        }
        settings.usePermanentUnderclassKey = defaults.object(forKey: Key.sharedKey) as? Bool ?? false
        if let minutes = integer(Key.duration) {
            settings.durationMinutes = min(
                InterviewerBriefing.maximumMinutes,
                max(InterviewerBriefing.minimumMinutes, minutes)
            )
        }
        if let raw = string(Key.turnMode), let mode = TurnMode(rawValue: raw) {
            settings.turnMode = mode
        }
        if let voice = string(Key.voice), OpenAIRealtimeCodec.supportedVoices.contains(voice) {
            settings.voice = voice
        }
        if let model = string(Key.model), !model.isEmpty {
            settings.model = model
        }
        if let transcribe = defaults.object(forKey: Key.transcribe) as? NSNumber {
            settings.transcribeCandidate = transcribe.boolValue
        }
        if let raw = string(Key.noise),
           let value = ProviderSessionConfiguration.NoiseReduction(rawValue: raw) {
            settings.noiseReduction = value
        }
        if let tail = integer(Key.echoTail) {
            settings.echoTailMilliseconds = min(3_000, max(0, tail))
        }
        return settings
    }

    public func save(_ settings: InterviewSettings) {
        defaults.set(settings.selectedProfileFileName, forKey: Key.profile)
        defaults.set(settings.usePermanentUnderclassKey, forKey: Key.sharedKey)
        defaults.set(settings.durationMinutes, forKey: Key.duration)
        defaults.set(settings.turnMode.rawValue, forKey: Key.turnMode)
        defaults.set(settings.voice, forKey: Key.voice)
        defaults.set(settings.model, forKey: Key.model)
        defaults.set(settings.transcribeCandidate, forKey: Key.transcribe)
        defaults.set(settings.noiseReduction.rawValue, forKey: Key.noise)
        defaults.set(settings.echoTailMilliseconds, forKey: Key.echoTail)
    }
}

public enum ProfileStoreError: Error, Equatable, LocalizedError {
    case invalidName(String)
    case redirectedDirectory(String)
    case notRegularFile(String)
    case missing(String)
    case tooLarge(String)
    case unreadable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidName(let name): "“\(name)” is not a valid profile file name."
        case .redirectedDirectory(let path):
            "The profiles folder \(path) is a symbolic link. Mock Interviewer only reads profiles stored directly in its own folder."
        case .notRegularFile(let name):
            "Profile “\(name)” is a link or not a regular file and was not read."
        case .missing(let name): "Profile “\(name)” no longer exists. Choose another profile."
        case .tooLarge(let name): "Profile “\(name)” is too large."
        case .unreadable(let name): "Profile “\(name)” could not be read as UTF-8 text."
        }
    }
}

/// Editable Markdown profiles in Mock Interviewer's own support folder.
///
/// Only regular `.md` files stored directly in the folder are read. Symbolic
/// links (to files or to the folder itself) are refused, so a profile can never
/// pull in text from elsewhere on disk.
public final class ProfileStore {
    /// Generous cap well above `InterviewerProfile.maximumCharacters`.
    public static let maximumFileBytes = 256 * 1_024

    public let directory: URL
    private let fileManager: FileManager

    public init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    public static func defaultDirectory(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base
            .appendingPathComponent(AppNamespace.supportFolderName, isDirectory: true)
            .appendingPathComponent("Profiles", isDirectory: true)
    }

    /// Creates the folder and seeds the generic profile when no profiles exist.
    public func ensureSeeded() throws {
        try checkDirectoryNotRedirected()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkDirectoryNotRedirected()
        if try listFileNames().isEmpty {
            try save(InterviewerProfile.genericTechnicalScreener)
        }
    }

    /// Regular `.md` files directly in the folder. Links, folders, devices
    /// and hidden files are skipped.
    public func listFileNames() throws -> [String] {
        try checkDirectoryNotRedirected()
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        return try fileManager.contentsOfDirectory(atPath: directory.path)
            .filter { isValidName($0) && isRegularFile(directory.appendingPathComponent($0).path) }
            .sorted()
    }

    public func loadAll() throws -> [InterviewerProfile] {
        try listFileNames().compactMap { try? load(fileName: $0) }
    }

    public func load(fileName: String) throws -> InterviewerProfile {
        let url = try fileURL(for: fileName)
        let data = try readRegularFile(url, name: fileName)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ProfileStoreError.unreadable(fileName)
        }
        return InterviewerProfile(fileName: fileName, markdown: text)
    }

    public func save(_ profile: InterviewerProfile) throws {
        let url = try fileURL(for: profile.fileName)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try checkDirectoryNotRedirected()
        if fileManager.fileExists(atPath: url.path) || isSymbolicLink(url.path) {
            guard isRegularFile(url.path) else { throw ProfileStoreError.notRegularFile(profile.fileName) }
        }
        try Data(profile.markdown.utf8).write(to: url, options: .atomic)
    }

    public func delete(fileName: String) throws {
        let url = try fileURL(for: fileName)
        guard isRegularFile(url.path) else { throw ProfileStoreError.notRegularFile(fileName) }
        try fileManager.removeItem(at: url)
    }

    /// Returns a new unused `.md` file name derived from a title.
    public func newFileName(for title: String) throws -> String {
        let slug = title.lowercased()
            .map { $0.isLetter || $0.isNumber ? $0 : "-" }
            .reduce(into: "") { result, char in
                if char == "-", result.last == "-" { return }
                result.append(char)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = slug.isEmpty ? "profile" : String(slug.prefix(48))
        let existing = Set(try fileManager.contentsOfDirectory(atPath: directory.path))
        var candidate = "\(base).md"
        var index = 2
        while existing.contains(candidate) {
            candidate = "\(base)-\(index).md"
            index += 1
        }
        return candidate
    }

    // MARK: - File safety

    private func isValidName(_ fileName: String) -> Bool {
        !fileName.isEmpty
            && !fileName.contains("/")
            && !fileName.contains(":")
            && !fileName.hasPrefix(".")
            && fileName.lowercased().hasSuffix(".md")
    }

    private func fileURL(for fileName: String) throws -> URL {
        // File names only: no paths, so profiles cannot point elsewhere.
        guard isValidName(fileName) else { throw ProfileStoreError.invalidName(fileName) }
        try checkDirectoryNotRedirected()
        return directory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Refuses a profiles folder (or its MockInterviewer parent) that is a
    /// symbolic link to somewhere else.
    private func checkDirectoryNotRedirected() throws {
        for url in [directory, directory.deletingLastPathComponent()] where isSymbolicLink(url.path) {
            throw ProfileStoreError.redirectedDirectory(url.path)
        }
    }

    private func fileType(_ path: String) -> FileAttributeType? {
        // attributesOfItem does not follow a final symbolic link (lstat).
        (try? fileManager.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    private func isSymbolicLink(_ path: String) -> Bool {
        fileType(path) == .typeSymbolicLink
    }

    private func isRegularFile(_ path: String) -> Bool {
        fileType(path) == .typeRegular
    }

    /// Opens with O_NOFOLLOW and checks the opened descriptor is a regular
    /// file, so a link swapped in after listing is still refused.
    private func readRegularFile(_ url: URL, name: String) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { throw ProfileStoreError.missing(name) }
            throw ProfileStoreError.notRegularFile(name)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw ProfileStoreError.notRegularFile(name)
        }
        guard info.st_size <= Self.maximumFileBytes else { throw ProfileStoreError.tooLarge(name) }
        return try handle.readToEnd() ?? Data()
    }
}

/// API key storage in Mock Interviewer's own Keychain service.
public protocol CredentialStore {
    func loadOpenAIKey() throws -> String?
    func saveOpenAIKey(_ key: String) throws
    func deleteOpenAIKey() throws
}

public struct KeychainCredentialStore: CredentialStore {
    public static let openAIAccount = "openai-api-key"
    public let service: String

    public init(service: String = AppNamespace.keychainService) {
        self.service = service
    }

    public func loadOpenAIKey() throws -> String? {
        try Self.readOpenAIKey(service: service)
    }

    // Only the read path can select the other app's saved OpenAI item.
    static func readOpenAIKey(service: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.openAIAccount,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = result as? Data,
              let key = String(data: data, encoding: .utf8),
              !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { throw KeychainError.emptyKey }
        return key
    }

    public func saveOpenAIKey(_ key: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw KeychainError.emptyKey }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.openAIAccount
        ]
        let data = Data(trimmed.utf8)
        let status = SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
        } else if status != errSecSuccess {
            throw KeychainError.status(status)
        }
    }

    public func deleteOpenAIKey() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.openAIAccount
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.status(status)
        }
    }

    public enum KeychainError: Error, LocalizedError, Equatable {
        case emptyKey
        case status(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .emptyKey: "The API key is empty."
            case .status(let status): "Keychain error \(status)."
            }
        }
    }
}

extension InterviewSettings {
    // Resolve again at Start so a key replaced since setup takes effect.
    public func openAIKey(
        local: CredentialStore,
        readShared: ((String) throws -> String?)? = nil
    ) throws -> String? {
        if usePermanentUnderclassKey {
            let read = readShared ?? KeychainCredentialStore.readOpenAIKey(service:)
            return try read("com.newtypekk.punderclass")
        }
        return try local.loadOpenAIKey()
    }
}
