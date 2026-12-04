import XCTest
@testable import PinShellCore

final class SystemStatsSamplerTests: XCTestCase {
    func testSnapshotProducesPlausibleValues() {
        let sampler = SystemStatsSampler()
        sampler.reset()
        let snapshot = sampler.snapshot()

        XCTAssertGreaterThan(snapshot.cores, 0)
        XCTAssertTrue((0...100).contains(snapshot.cpu))
        XCTAssertGreaterThan(snapshot.memTotal, 0)
        XCTAssertTrue((0...100).contains(snapshot.memory))
        XCTAssertGreaterThanOrEqual(snapshot.diskTotal, 0)
        XCTAssertGreaterThanOrEqual(snapshot.diskUsed, 0)
        XCTAssertLessThanOrEqual(snapshot.diskUsed, snapshot.diskTotal)
        XCTAssertGreaterThanOrEqual(snapshot.netDown, 0)
        XCTAssertGreaterThanOrEqual(snapshot.netUp, 0)

        let dictionary = snapshot.dictionary()
        XCTAssertNotNil(dictionary["cpu"])
        XCTAssertNotNil(dictionary["cores"])
        XCTAssertNotNil(dictionary["memory"])
        XCTAssertNotNil(dictionary["memUsed"])
        XCTAssertNotNil(dictionary["memTotal"])
        XCTAssertNotNil(dictionary["disk"])
        XCTAssertNotNil(dictionary["topCPU"])
        XCTAssertNotNil(dictionary["topMem"])
    }
}
