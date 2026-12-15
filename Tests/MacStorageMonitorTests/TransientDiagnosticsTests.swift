import XCTest
import Darwin
@testable import MacStorageMonitor

final class TransientDiagnosticsTests: XCTestCase {
    private func fixture(_ value: String) -> Data { Data(value.replacingOccurrences(of: "|", with: "\0").utf8) }
    func testSharedInodeAcrossDescriptorsAndProcessesCountsOnce() {
        let data = fixture("p12|calpha|u501|\nf3|tREG|D0x1|i55|k0|s4096|\nf4|tREG|D0x01|i55|k0|s4096|\np13|cbeta|u501|\nf5|tREG|D0x1|i55|k0|s4096|\n")
        let result = TransientDiagnostics.parseDeletedFiles(data, uid: 501, exitStatus: 0)
        XCTAssertTrue(result.complete); XCTAssertEqual(result.logicalBytes, 4096)
        XCTAssertEqual(result.fileCount, 1); XCTAssertEqual(result.files.first?.references.count, 2)
    }
    func testFailuresNeverClaimZero() {
        let data = fixture("p12|calpha|u501|\nf3|tREG|D0x1|i55|k0|s4096|")
        for result in [TransientDiagnostics.parseDeletedFiles(data, uid: 501, exitStatus: 0, limited: true),
                       TransientDiagnostics.parseDeletedFiles(data, uid: 501, exitStatus: 0, stderr: Data("permission".utf8)),
                       TransientDiagnostics.parseDeletedFiles(data, uid: 501, exitStatus: 1),
                       TransientDiagnostics.parseDeletedFiles(Data(), uid: 501, exitStatus: 1),
                       TransientDiagnostics.parseDeletedFiles(Data(), uid: 501, exitStatus: 0),
                       TransientDiagnostics.parseDeletedFiles(fixture("p12|calpha|u501|\nf3|tREG|D0x1|k0|s4096|"), uid: 501, exitStatus: 0),
                       TransientDiagnostics.parseDeletedFiles(data, uid: 502, exitStatus: 0)] {
            XCTAssertFalse(result.complete); XCTAssertNil(result.logicalBytes)
        }
    }
    func testValidProcessRecordWithNoFiles() {
        let result = TransientDiagnostics.parseDeletedFiles(fixture("p12|calpha|u501|\n"), uid: 501, exitStatus: 0)
        XCTAssertTrue(result.complete); XCTAssertEqual(result.logicalBytes, 0)
    }
    func testLexicalAliasesAndUIDValidation() throws {
        XCTAssertEqual(TransientDiagnostics.canonicalPath("/var/folders/a/b/T/"), "/private/var/folders/a/b/T")
        XCTAssertEqual(TransientDiagnostics.canonicalPath("/private/tmp/a/../b"), "/private/tmp/b")
        XCTAssertEqual(TransientDiagnostics.canonicalPath("/tmp/b"), "/private/tmp/b")
        XCTAssertNil(TransientDiagnostics.validateUserTemp("/private/tmp", uid: getuid()))
        if let path = TransientDiagnostics.userTempPath() {
            XCTAssertEqual(TransientDiagnostics.validateUserTemp(path, uid: getuid()), path)
            XCTAssertNil(TransientDiagnostics.validateUserTemp(path, uid: getuid() &+ 1))
        }
    }
    func testLegacySnapshotDecodesWithoutTransientOrState() throws {
        let data = Data("{\"timestamp\":0,\"finishedAt\":1,\"freeBytes\":1,\"measurements\":[{\"name\":\"x\",\"path\":\"/x\",\"owner\":\"x\",\"allocatedBytes\":0,\"logicalBytes\":0,\"entries\":0,\"complete\":false}],\"discoveryNotes\":[]}".utf8)
        let result = try JSONDecoder().decode(StorageSnapshot.self, from: data)
        XCTAssertNil(result.transient); XCTAssertNil(result.measurements.first?.state)
    }
    func testTrueMissingRootRecordedAbsent() {
        let result = StorageDiagnostics.measure(roots: [.init(name: "missing", path: "/private/tmp/absent-" + UUID().uuidString, owner: "test")])
        XCTAssertEqual(result.first?.state, .absent)
    }
}
