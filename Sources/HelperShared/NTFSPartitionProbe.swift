import Darwin
import Foundation
import IOKit

enum NTFSPartitionProbe {
    private static let worker = DispatchQueue(label: "com.blteam.ntfsworkbench.ntfs-probe", qos: .utility)
    private static let freeSlot = DispatchSemaphore(value: 1)

    // nil 表示无法取证。探测只读取引导区，挂载仍须重新核验介质和文件系统。
    static func recognizes(deviceID: String, media: io_service_t) -> Bool? {
        guard VolumeRecord.validDeviceID(deviceID), media != 0 else { return nil }
        return runProbe(retain: { IOObjectRetain(media) == KERN_SUCCESS }, read: {
            defer { IOObjectRelease(media) }
            return readBootSector(deviceID: deviceID, media: media)
        })
    }

    // 原始设备调用可能卡在内核。超时后保留这一项，忙时拒绝新任务。
    static func runProbe(retain: () -> Bool, read: @escaping @Sendable () -> Bool?) -> Bool? {
        let deadline = DispatchTime.now() + .seconds(1)
        guard freeSlot.wait(timeout: .now()) == .success else { return nil }
        guard retain() else {
            freeSlot.signal()
            return nil
        }
        let pending = PendingProbe()
        worker.async {
            let result = read()
            freeSlot.signal()
            pending.complete(result)
        }
        return pending.wait(until: deadline)
    }

    private final class PendingProbe: @unchecked Sendable {
        private let completed = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: Bool?

        func complete(_ value: Bool?) {
            lock.withLock { result = value }
            completed.signal()
        }

        func wait(until deadline: DispatchTime) -> Bool? {
            guard completed.wait(timeout: deadline) == .success else { return nil }
            return lock.withLock { result }
        }
    }

    private static func readBootSector(deviceID: String, media: io_service_t) -> Bool? {
        guard property(media, kIOBSDNameKey) as? String == deviceID,
              let major = (property(media, kIOBSDMajorKey) as? NSNumber).flatMap({ UInt32(exactly: $0.int64Value) }),
              let minor = (property(media, kIOBSDMinorKey) as? NSNumber).flatMap({ UInt32(exactly: $0.int64Value) }),
              let blockSize = (property(media, "Preferred Block Size") as? NSNumber)?.intValue,
              (512...65_536).contains(blockSize), blockSize.nonzeroBitCount == 1,
              let size = (property(media, "Size") as? NSNumber)?.int64Value,
              size >= Int64(max(4096, blockSize)), size % Int64(blockSize) == 0,
              let expectedID = registryID(media), currentRegistryID(deviceID) == expectedID else { return nil }

        let descriptor = open("/dev/r\(deviceID)", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        func stillMatches() -> Bool {
            var status = stat()
            let flags = fcntl(descriptor, F_GETFL)
            return fstat(descriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFCHR
                && flags >= 0 && flags & O_ACCMODE == O_RDONLY && flags & O_EVTONLY == 0
                && writeflow_device_matches(status.st_rdev, major, minor) != 0
                && (property(media, "Size") as? NSNumber)?.int64Value == size
                && registryID(media) == expectedID && currentRegistryID(deviceID) == expectedID
        }

        let count = max(4096, blockSize)
        var buffer: UnsafeMutableRawPointer?
        guard stillMatches(), posix_memalign(&buffer, count, count) == 0, let buffer else { return nil }
        defer { free(buffer) }
        var received: Int
        repeat { received = pread(descriptor, buffer, count, 0) } while received < 0 && errno == EINTR
        guard received == count, stillMatches() else { return nil }

        let bootSector = Array(UnsafeRawBufferPointer(start: buffer, count: 4096))
        return isNTFSBootSector(bootSector, mediaByteCount: UInt64(size))
    }

    static func isNTFSBootSector(_ bytes: [UInt8]) -> Bool {
        isNTFSBootSector(bytes, mediaByteCount: UInt64(Int64.max))
    }

    static func isNTFSBootSector(_ bytes: [UInt8], mediaByteCount: UInt64) -> Bool {
        guard bytes.count >= 512,
              bytes[3..<11].elementsEqual("NTFS    ".utf8), bytes[510] == 0x55, bytes[511] == 0xaa,
              bytes[0] == 0xe9 || (bytes[0] == 0xeb && bytes[2] == 0x90),
              bytes[14..<21].allSatisfy({ $0 == 0 }), bytes[22..<24].allSatisfy({ $0 == 0 }),
              bytes[32..<36].allSatisfy({ $0 == 0 }) else { return false }

        let sectorSize = Int(bytes[11]) | (Int(bytes[12]) << 8)
        guard (512...4096).contains(sectorSize), sectorSize.nonzeroBitCount == 1,
              bytes.count >= sectorSize else { return false }

        // libntfs-3g 也接受 0xf0...0xfd 编码的大簇，最多 2 MiB。
        let clusterCode = Int(bytes[13])
        let sectorsPerCluster = (0xf0...0xfd).contains(clusterCode) ? 1 << (256 - clusterCode) : clusterCode
        guard (clusterCode <= 128 || (0xf0...0xfd).contains(clusterCode)),
              sectorsPerCluster.nonzeroBitCount == 1, sectorSize * sectorsPerCluster <= 2_097_152,
              validRecordSize(bytes[64]), validRecordSize(bytes[68]) else { return false }

        let sectors = littleEndian64(bytes, offset: 40)
        guard sectors > 0, sectors <= mediaByteCount / UInt64(sectorSize) else { return false }
        let clusterCount = sectors / UInt64(sectorsPerCluster)
        let mft = littleEndian64(bytes, offset: 48)
        let mirror = littleEndian64(bytes, offset: 56)
        return mft > 0 && mft < clusterCount && mirror > 0 && mirror < clusterCount && mft != mirror
    }

    private static func validRecordSize(_ code: UInt8) -> Bool {
        (0xe1...0xf7).contains(code) || (code <= 64 && code.nonzeroBitCount == 1)
    }

    private static func littleEndian64(_ bytes: [UInt8], offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 { value |= UInt64(bytes[offset + index]) << (index * 8) }
        return value
    }

    private static func property(_ media: io_service_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(media, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private static func registryID(_ media: io_service_t) -> UInt64? {
        var identifier: UInt64 = 0
        guard IORegistryEntryInPlane(media, kIOServicePlane) != 0,
              IORegistryEntryGetRegistryEntryID(media, &identifier) == KERN_SUCCESS,
              identifier != 0 else { return nil }
        return identifier
    }

    private static func currentRegistryID(_ deviceID: String) -> UInt64? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, deviceID) else { return nil }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        return registryID(media)
    }
}
