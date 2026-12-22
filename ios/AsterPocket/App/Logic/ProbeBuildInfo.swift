// ProbeBuildInfo: which exact app build wrote a probe log (tools/session_scorecard.py).
//
// Every build so far says "0.1.0 (1)", so the version alone cannot tell two installs apart. The main
// executable's Mach-O LC_UUID changes on every link and is the same value a crash report calls
// `slice_uuid`, so a boot log and a crash report can be tied to one build. Pure: Foundation + MachO only
// (hostless tests, owner P6). Nothing here is secret.

import Foundation
import MachO

enum ProbeBuildInfo {
    /// Header fields every boot/run header carries (`buildUUID`, `buildDate`), from the running process.
    static func headerFields() -> [String: String] {
        var fields: [String: String] = [:]
        fields["buildUUID"] = mainExecutableUUID() ?? "?"
        if let date = executableDate() {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            fields["buildDate"] = formatter.string(from: date)
        }
        return fields
    }

    /// LC_UUID of the main executable (dyld image 0), lowercased with dashes, or nil.
    static func mainExecutableUUID() -> String? {
        guard _dyld_image_count() > 0, let header = _dyld_get_image_header(0) else { return nil }
        return uuid(machHeader: UnsafeRawPointer(header))
    }

    /// LC_UUID of a 64-bit Mach-O image whose `mach_header_64` starts at `header`, or nil when the
    /// magic is wrong, a load command is malformed, or there is no LC_UUID. Reads unaligned.
    static func uuid(machHeader header: UnsafeRawPointer, maxCommandBytes: Int = 1 << 20) -> String? {
        let mh = header.loadUnaligned(as: mach_header_64.self)
        guard mh.magic == MH_MAGIC_64, Int(mh.sizeofcmds) <= maxCommandBytes else { return nil }
        let start = MemoryLayout<mach_header_64>.size
        let end = start + Int(mh.sizeofcmds)
        var offset = start
        for _ in 0..<mh.ncmds {
            guard offset + MemoryLayout<load_command>.size <= end else { return nil }
            let lc = header.loadUnaligned(fromByteOffset: offset, as: load_command.self)
            if lc.cmd == UInt32(LC_UUID) {
                guard offset + MemoryLayout<uuid_command>.size <= end else { return nil }
                let cmd = header.loadUnaligned(fromByteOffset: offset, as: uuid_command.self)
                return UUID(uuid: cmd.uuid).uuidString.lowercased()
            }
            guard lc.cmdsize >= UInt32(MemoryLayout<load_command>.size) else { return nil }
            offset += Int(lc.cmdsize)
        }
        return nil
    }

    /// Modification date of the main executable (the link time for a fresh install), or nil.
    static func executableDate() -> Date? {
        guard let url = Bundle.main.executableURL else { return nil }
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
