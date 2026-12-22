// ProbeBuildInfo (App/Logic): the build UUID written into every probe header (tools/session_scorecard.py).

import XCTest
import MachO

final class ProbeBuildInfoTests: XCTestCase {
    /// A minimal 64-bit Mach-O: header + one LC_SEGMENT-sized filler command + LC_UUID, at an odd offset.
    private func machO(uuid: uuid_t, withUUID: Bool = true, magic: UInt32 = MH_MAGIC_64, badSize: Bool = false) -> [UInt8] {
        var body: [UInt8] = []
        func append<T>(_ value: T) { withUnsafeBytes(of: value) { body.append(contentsOf: $0) } }
        let filler = load_command(cmd: UInt32(LC_SOURCE_VERSION), cmdsize: badSize ? 0 : 16)
        var commands: [UInt8] = []
        withUnsafeBytes(of: filler) { commands.append(contentsOf: $0) }
        commands.append(contentsOf: [UInt8](repeating: 0, count: 8))
        var ncmds: UInt32 = 1
        if withUUID {
            let cmd = uuid_command(cmd: UInt32(LC_UUID), cmdsize: UInt32(MemoryLayout<uuid_command>.size), uuid: uuid)
            withUnsafeBytes(of: cmd) { commands.append(contentsOf: $0) }
            ncmds = 2
        }
        let header = mach_header_64(magic: magic, cputype: CPU_TYPE_ARM64, cpusubtype: 0, filetype: UInt32(MH_EXECUTE),
                                    ncmds: ncmds, sizeofcmds: UInt32(commands.count), flags: 0, reserved: 0)
        append(header)
        body.append(contentsOf: commands)
        return body
    }

    private func read(_ bytes: [UInt8]) -> String? {
        // One leading byte so the header is deliberately unaligned.
        let padded = [UInt8(0)] + bytes
        return padded.withUnsafeBytes { raw in ProbeBuildInfo.uuid(machHeader: raw.baseAddress!.advanced(by: 1)) }
    }

    func testReadsLCUUIDLowercased() {
        let id = UUID(uuidString: "DE7EBDD4-A658-3CF8-A40E-BAADFC78C9EE")!
        XCTAssertEqual(read(machO(uuid: id.uuid)), "de7ebdd4-a658-3cf8-a40e-baadfc78c9ee")
    }

    func testMissingUUIDWrongMagicOrBadCommandIsNil() {
        let id = UUID().uuid
        XCTAssertNil(read(machO(uuid: id, withUUID: false)))
        XCTAssertNil(read(machO(uuid: id, magic: 0xFEEDFACE)))
        XCTAssertNil(read(machO(uuid: id, badSize: true)))
    }

    func testRunningProcessHasABuildUUID() {
        let fields = ProbeBuildInfo.headerFields()
        let value = try? XCTUnwrap(fields["buildUUID"])
        XCTAssertNotNil(value.flatMap { UUID(uuidString: $0) }, "buildUUID should be a UUID, got \(fields)")
        XCTAssertEqual(value, value?.lowercased())
        XCTAssertEqual(ProbeBuildInfo.mainExecutableUUID(), value)
    }
}
