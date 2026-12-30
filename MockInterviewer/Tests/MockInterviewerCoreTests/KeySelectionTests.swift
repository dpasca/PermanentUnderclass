import XCTest
@testable import MockInterviewerCore

final class KeySelectionTests: XCTestCase {
    private final class Local: CredentialStore {
        var reads = 0
        func loadOpenAIKey() -> String? { reads += 1; return "local" }
        func saveOpenAIKey(_ key: String) throws { XCTFail("unexpected write") }
        func deleteOpenAIKey() throws { XCTFail("unexpected deletion") }
    }

    func testSeparateByDefaultAndAfterSwitchingBack() throws {
        let local = Local()
        let store = SettingsStore(defaults: InMemorySettingsBackingStore())
        var settings = store.load()
        let unexpected: (String) -> String? = { _ in XCTFail("unexpected shared access"); return nil }
        XCTAssertEqual(try settings.openAIKey(local: local, readShared: unexpected), "local")
        settings.usePermanentUnderclassKey = true
        store.save(settings)
        XCTAssertTrue(store.load().usePermanentUnderclassKey)
        settings.usePermanentUnderclassKey = false
        store.save(settings)
        XCTAssertEqual(try store.load().openAIKey(local: local, readShared: unexpected), "local")
    }

    func testSharedKeyRotationAndErrorsNeverFallBack() throws {
        let local = Local()
        var settings = InterviewSettings.defaults
        settings.usePermanentUnderclassKey = true
        for value in ["first", "replacement", nil] {
            let result = try settings.openAIKey(local: local) { service in
                XCTAssertEqual(service, "com.newtypekk.punderclass")
                return value
            }
            XCTAssertEqual(result, value)
        }
        XCTAssertThrowsError(try settings.openAIKey(local: local) { _ in
            throw KeychainCredentialStore.KeychainError.status(-128)
        })
        XCTAssertEqual(local.reads, 0)
    }
}
