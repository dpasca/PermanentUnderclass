import Foundation

/// A read-only preview for Interview Preparation. Never updates the saved
/// resume digest, the folder index, or the evidence used by a session.
struct InterviewSourceCheck: Equatable, Sendable {
    enum Resume: Equatable {
        case unchanged, changed, unavailable
    }

    var resume: Resume = .unchanged
    var folderUnavailable = false
    var shortenedCount = 0
    var omittedCount = 0
    var webAtLimit = false

    var limitSummary: String? {
        var limits: [String] = []
        if shortenedCount > 0 { limits.append("\(shortenedCount) shortened") }
        if omittedCount > 0 { limits.append("\(omittedCount) omitted") }
        if webAtLimit { limits.append("web page at character limit") }
        guard !limits.isEmpty else { return nil }
        return "Source limits · " + limits.joined(separator: " · ")
    }

    struct Inputs: Equatable, Sendable {
        let resume: ReferenceResumeSource?
        let library: ReferenceLibraryState
        let webSources: [ReferenceWebSource]

        // Document extraction and comparison run away from the main actor.
        func inspect() async -> InterviewSourceCheck {
            var check = InterviewSourceCheck()
            var document: ReferenceDocument?
            if let resume {
                if let loaded = try? loadLocalResume(resume) {
                    document = loaded
                    if ReferencePreparationDigest.hash([loaded.content]) != resume.contentDigest {
                        check.resume = .changed
                    }
                } else {
                    check.resume = .unavailable
                }
            }

            if let folder = library.folderURL {
                // URL resource values may still describe a removed folder.
                let manager = FileManager.default
                var directory: ObjCBool = false
                check.folderUnavailable = !manager.fileExists(atPath: folder.path, isDirectory: &directory)
                    || !directory.boolValue || !manager.isReadableFile(atPath: folder.path)
            }
            if case .failed = library.phase {
                // A failed rescan can leave the previous snapshot in memory.
                check.folderUnavailable = true
            }

            guard !check.folderUnavailable, library.phase != .scanning,
                  check.resume != .unavailable, !Task.isCancelled,
                  let selection = try? ReferencePreparationClient.sourceSelection(
                      localReferences: library.snapshot,
                      explicitResume: document,
                      webSources: webSources
                  )
            else { return check }
            check.shortenedCount = selection.documents.filter(\.isTruncated).count
            check.omittedCount = selection.omittedCount
            check.webAtLimit = webSources.contains {
                $0.status == .ready && $0.content.count >= ReferenceWebContentClient.maximumCharacters
            }
            return check
        }

        private func loadLocalResume(_ source: ReferenceResumeSource) throws -> ReferenceDocument? {
            let url = source.fileURL
            let values = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isRegularFileKey])
            // Avoid hydrating cloud placeholders just to display a status.
            var info = stat()
            guard values.volumeIsLocal == true, values.isRegularFile == true,
                  lstat(url.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0
            else { return nil }
            return try ReferenceLibraryScanner().loadDocument(
                fileURL: url, relativePath: source.citationPath
            )
        }
    }
}
