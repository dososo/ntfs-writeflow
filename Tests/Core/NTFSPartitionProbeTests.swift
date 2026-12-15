import Dispatch

@main enum NTFSPartitionProbeTests {
    static func main() {
        let ntfs512 = bootSector(sectorSize: 512)
        let ntfs4096 = bootSector(sectorSize: 4096)
        let valid: [(String, [UInt8])] = [
            ("512 字节扇区", ntfs512),
            ("4096 字节扇区", ntfs4096),
            ("512 字节引导区由 4096 字节对齐读取", ntfs512 + [UInt8](repeating: 0, count: 3584)),
            ("另一种引导跳转指令", changing(ntfs512, bytes: [0: 0xe9, 2: 0])),
            ("NTFS 的 2 MiB 簇编码", largeCluster(ntfs4096))
        ]
        for (label, sample) in valid {
            precondition(NTFSPartitionProbe.isNTFSBootSector(sample), "应识别 NTFS：\(label)")
        }

        var exFAT = [UInt8](repeating: 0, count: 512)
        exFAT.replaceSubrange(0..<11, with: [0xeb, 0x76, 0x90] + Array("EXFAT   ".utf8))
        write(65_536, at: 72, to: &exFAT)
        exFAT[108] = 9
        exFAT[109] = 3
        exFAT[110] = 1
        exFAT[510] = 0x55
        exFAT[511] = 0xaa
        var exFATWithNTFSName = exFAT
        exFATWithNTFSName.replaceSubrange(3..<11, with: "NTFS    ".utf8)
        var mftOutsidePartition = ntfs512
        write(8192, at: 48, to: &mftOutsidePartition)
        var sectorsOverflow = ntfs512
        write(UInt64.max, at: 40, to: &sectorsOverflow)

        let invalid: [(String, [UInt8])] = [
            ("ExFAT 引导区", exFAT),
            ("仅替换文件系统名称的 ExFAT 引导区", exFATWithNTFSName),
            ("没有读取结果", []),
            ("512 字节扇区短读", Array(ntfs512.prefix(511))),
            ("4096 字节扇区短读", Array(ntfs4096.prefix(4095))),
            ("签名损坏", changing(ntfs512, bytes: [511: 0])),
            ("无引导跳转", changing(ntfs512, bytes: [0: 0])),
            ("引导区保留字段非零", changing(ntfs512, bytes: [14: 1])),
            ("FAT 表数量非零", changing(ntfs512, bytes: [16: 1])),
            ("不支持的扇区大小", changing(ntfs512, bytes: [11: 1])),
            ("簇扇区数不是 2 的幂", changing(ntfs512, bytes: [13: 3])),
            ("簇大小超过上限", changing(ntfs4096, bytes: [13: 0xf6])),
            ("非法的 MFT 记录编码", changing(ntfs512, bytes: [64: 0])),
            ("非法的索引记录编码", changing(ntfs512, bytes: [68: 3])),
            ("MFT 位于第零簇", changing(ntfs512, bytes: [48: 0])),
            ("MFT 与镜像位置重叠", changing(ntfs512, bytes: [56: 4])),
            ("MFT 超出卷边界", mftOutsidePartition),
            ("卷扇区数溢出", sectorsOverflow)
        ]
        for (label, sample) in invalid {
            precondition(!NTFSPartitionProbe.isNTFSBootSector(sample), "应拒绝样本：\(label)")
        }

        precondition(NTFSPartitionProbe.isNTFSBootSector(ntfs512, mediaByteCount: 512 * 65_536))
        precondition(!NTFSPartitionProbe.isNTFSBootSector(ntfs512, mediaByteCount: 512 * 65_535))
        precondition(NTFSPartitionProbe.recognizes(deviceID: "../../etc/passwd", media: 0) == nil)
        precondition(NTFSPartitionProbe.recognizes(deviceID: "disk987s1", media: 0) == nil)
        print("通过 \(valid.count + invalid.count + 4) 项只读引导区验证与拒绝检查。")
        checkWorker()
        print("通过快速完成、取证超时和忙时拒绝三项工作队列检查。")
    }

    private static func checkWorker() {
        precondition(NTFSPartitionProbe.runProbe(retain: { true }, read: { true }) == true)
        let started = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let result = NTFSPartitionProbe.runProbe(retain: { true }, read: {
            started.signal()
            defer { stopped.signal() }
            return unblock.wait(timeout: .now() + .seconds(10)) == .success
        })
        precondition(result == nil, "未完成的探测必须按时返回未取证")
        precondition(started.wait(timeout: .now()) == .success, "探测应在独立队列执行")
        precondition(NTFSPartitionProbe.runProbe(retain: {
            preconditionFailure("已有探测时不得保留新介质")
        }, read: {
            preconditionFailure("已有探测时不得把新任务加入队列")
        }) == nil)
        unblock.signal()
        precondition(stopped.wait(timeout: .now() + .seconds(2)) == .success)
    }

    private static func bootSector(sectorSize: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: sectorSize)
        bytes.replaceSubrange(0..<11, with: [0xeb, 0x52, 0x90] + Array("NTFS    ".utf8))
        bytes[11] = UInt8(truncatingIfNeeded: sectorSize)
        bytes[12] = UInt8(sectorSize >> 8)
        bytes[13] = 8
        bytes[21] = 0xf8
        write(65_536, at: 40, to: &bytes)
        write(4, at: 48, to: &bytes)
        write(8, at: 56, to: &bytes)
        bytes[64] = sectorSize == 4096 ? 0xf4 : 0xf6
        bytes[68] = 1
        bytes[510] = 0x55
        bytes[511] = 0xaa
        return bytes
    }

    private static func largeCluster(_ boot: [UInt8]) -> [UInt8] {
        // 2 MiB / 4096 = 512 扇区，记为 256 - log2(512) = 0xf7。
        changing(boot, bytes: [13: 0xf7])
    }

    private static func changing(_ boot: [UInt8], bytes: [Int: UInt8]) -> [UInt8] {
        var updated = boot
        for (index, byte) in bytes { updated[index] = byte }
        return updated
    }

    private static func write(_ value: UInt64, at offset: Int, to bytes: inout [UInt8]) {
        for index in 0..<8 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
    }
}
