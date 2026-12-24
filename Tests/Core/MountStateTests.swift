import Foundation

@main enum MountStateTests {
    static func main() {
        let base: [String: Any] = [
            "DeviceIdentifier": "disk7s1", "ParentWholeDisk": "disk7", "VolumeUUID": "原卷标识",
            "FilesystemType": "ufsd_NTFS", "MountPoint": "/private/tmp/ntfs-writeflow-501/测试卷",
            "Internal": false, "WholeDisk": false, "TotalSize": 1_000_000, "WritableMedia": true, "WritableVolume": true
        ]
        let live = MountedFileSystem(type: "blntfs", source: "/dev/disk7s1",
            mountPoint: "/private/tmp/ntfs-writeflow-501/测试卷", identity: "11:22", ownerID: 501, isReadOnly: true)
        func record(_ changes: [String: Any] = [:], state: MountedFileSystem? = live,
                    mediaID: UInt64? = 101, confirmed: Bool = false) -> VolumeRecord {
            VolumeRecord(info: base.merging(changes, uniquingKeysWith: { _, new in new }),
                mediaRegistryID: mediaID, wholeMediaRegistryID: 100, mountedFileSystem: state,
                writeReadinessRequired: true, ntfsFormatConfirmed: confirmed)!
        }
        let own = record()
        let exfatMetadata: [String: Any] = ["FilesystemType": "exfat", "FilesystemName": "ExFAT", "Content": "Windows_NTFS"]
        let exfat = record(exfatMetadata.merging(["MountPoint": "", "Ejectable": true], uniquingKeysWith: { _, new in new }), state: nil)
        check(!exfat.isNTFS && !exfat.canOfferMount && !exfat.canOfferEject,
              "真实 ExFAT 的 MBR 类型不能当作可操作的 NTFS 卷")
        let unmountedConflict = exfatMetadata.merging(["MountPoint": ""], uniquingKeysWith: { _, new in new })
        check(exfat.needsNTFSFormatProbe, "未挂载且系统类型冲突时允许只读核实")
        let recovered = record(unmountedConflict, state: nil, confirmed: true)
        check(recovered.canOfferMount && recovered.fileSystemDisplayName(current: true) == "NTFS",
              "只读卸载后实测为 NTFS 的同一分区可按 NTFS 重挂")
        check(recovered.fileSystemDisplayName(current: false) == "待刷新", "陈旧的确认结果不按当前类型显示")
        for invalid: [String: Any] in [["Internal": true], ["WholeDisk": true], ["WholeDisk": NSNull()],
                                     ["ParentWholeDisk": "disk7s1"], ["Content": "Apple_HFS"],
                                     ["MountPoint": "/Volumes/已挂载"]] {
            let volume = record(unmountedConflict.merging(invalid, uniquingKeysWith: { _, new in new }), state: nil, confirmed: true)
            check(!volume.needsNTFSFormatProbe && !volume.canOfferMount, "脱离外置未挂载的冲突分区不采用确认结果")
        }
        check(!record(["MountPoint": "", "FilesystemType": "", "FilesystemName": "ExFAT",
                       "Content": "Windows_NTFS"], state: nil).canOfferMount,
              "系统只明确给出 ExFAT 名称时仍不能把分区标签当成 NTFS")
        let misreportedNTFS = record(exfatMetadata)
        check(misreportedNTFS.isNTFS && misreportedNTFS.canOfferUnmount
            && misreportedNTFS.fileSystemDisplayName(current: true) == "NTFS",
              "同设备同挂载点的 blntfs 覆盖错误的 ExFAT 元数据")
        check(misreportedNTFS.fileSystemDisplayName(current: false) == "待刷新",
              "旧清单中的挂载类型不能作为当前文件系统显示")
        let ordinaryPath = "/Volumes/测试卷"
        for type in ["ntfs", "ufsd_NTFS", "tuxera_ntfs"] {
            let mount = MountedFileSystem(type: type, source: live.source, mountPoint: ordinaryPath,
                identity: live.identity, ownerID: 501, isReadOnly: true)
            let volume = record(exfatMetadata.merging(["MountPoint": ordinaryPath], uniquingKeysWith: { _, new in new }), state: mount)
            check(volume.fileSystemDisplayName(current: true) == "NTFS" && volume.access == .readOnly,
                  "实挂 \(type) 优先于陈旧的 ExFAT 名称，仍按内核报告只读")
            check(volume.fileSystemDisplayName(current: false) == "待刷新", "过期的 \(type) 不作当前格式")
            check(volume.canSwitchSystemReadOnlyToReadWrite(userID: 501) == (type == "ntfs"),
                  "只有系统原生只读实例可直接切换")
        }
        for (mountSource, path) in [("/dev/disk8s1", live.mountPoint), (live.source, "/Volumes/别的卷")] {
            let mismatch = MountedFileSystem(type: "blntfs", source: mountSource, mountPoint: path,
                identity: live.identity, ownerID: 501, isReadOnly: true)
            let volume = record(exfatMetadata, state: mismatch)
            check(!volume.isNTFS && !volume.canOfferUnmount
                && volume.fileSystemDisplayName(current: true) == "ExFAT", "错来源或错挂载点不能覆盖系统元数据")
            check(volume.access == .unknown, "错来源或错挂载点不能报告只读")
        }
        let actualExFAT = MountedFileSystem(type: "exfat", source: live.source, mountPoint: live.mountPoint,
            identity: live.identity, ownerID: 501, isReadOnly: true)
        check(!record(["FilesystemType": "ntfs", "Content": "Windows_NTFS"], state: actualExFAT).isNTFS,
              "已核实的 ExFAT 不按陈旧的 NTFS 元数据分类")
        let exfatMount = record(["FilesystemType": "ntfs", "FilesystemName": "NTFS"], state: actualExFAT)
        check(exfatMount.fileSystemDisplayName(current: true) == "ExFAT"
            && exfatMount.fileSystemDisplayName(current: false) == "待刷新", "实挂 ExFAT 不显示为 NTFS")
        check(record(["MountPoint": "", "FilesystemType": "", "Content": "Windows_NTFS"], state: nil).canOfferMount,
              "类型未报时保留既有的分区标签回退路径")
        check(own.isMountedByWriteFlow, "媒体类型报告为 Paragon 时仍从内核识别实际 blntfs")
        check(own.access == .readOnly, "内核只读标志覆盖 diskutil 可写报告")
        check(own.canOfferUnmount, "自有临时目录挂载可提供卸载")
        check(!own.canOfferMount, "已挂载卷禁止再次挂载")
        check(!record(state: nil).canOfferUnmount, "缺少内核挂载证据拒绝卸载")
        check(record(state: nil).access == .unknown, "只有陈旧 NTFS 挂载 plist 时不显示可读写")
        check(!record(["Internal": true]).canOfferUnmount, "内部卷拒绝卸载")
        check(!record(mediaID: nil).canOfferUnmount, "缺少介质身份拒绝卸载")
        check(record(["VolumeUUID": ""]).canOfferUnmount, "无卷UUID时仍可由介质与真实挂载实例确认卸载目标")
        let other = MountedFileSystem(type: "ufsd_NTFS", source: live.source,
            mountPoint: live.mountPoint, identity: live.identity, ownerID: 501, isReadOnly: false)
        check(!record(state: other).canOfferUnmount, "不接管其他驱动挂载")
        let thirdParty = record(exfatMetadata, state: other)
        check(thirdParty.mountOrigin == .thirdParty && !thirdParty.canOfferUnmount,
              "精确第三方 NTFS 实例覆盖错误元数据，仍交由原驱动卸载")
        let wrongSource = MountedFileSystem(type: "blntfs", source: "/dev/disk8s1",
            mountPoint: live.mountPoint, identity: live.identity, ownerID: 501, isReadOnly: false)
        check(!record(state: wrongSource).canOfferUnmount, "不同来源设备拒绝卸载")
        check(record(state: wrongSource).access == .unknown, "不同来源设备不显示本卷写入未就绪")
        let wrongWritable = MountedFileSystem(type: "exfat", source: wrongSource.source,
            mountPoint: live.mountPoint, identity: live.identity, ownerID: 501, isReadOnly: false)
        check(record(exfatMetadata, state: wrongWritable).access == .unknown, "拒绝借用另一设备的可写状态")
        let wrongPath = MountedFileSystem(type: "blntfs", source: live.source,
            mountPoint: "/", identity: live.identity, ownerID: 501, isReadOnly: false)
        check(!record(state: wrongPath).canOfferUnmount, "父目录statfs不能冒充挂载根目录")
        let unmounted = record(["MountPoint": ""], state: nil)
        check(unmounted.canOfferMount, "外部未挂载NTFS可请求挂载")
        check(!record(["MountPoint": "", "Internal": true], state: nil).canOfferMount, "内部盘不可挂载")
        check(!record(["MountPoint": "", "FilesystemType": "apfs"], state: nil).canOfferMount, "不挂载其他文件系统")
        check(!record(["MountPoint": ""], state: nil, mediaID: nil).canOfferMount, "缺少稳定介质对象拒绝挂载")
        check(own.matchesMediaIdentity(of: record(["VolumeUUID": "FSKit新卷标识"])), "驱动更换卷UUID不改变已绑定介质身份")
        check(!own.matchesMediaIdentity(of: record(mediaID: 202)), "相同设备编号与卷UUID不接受新介质")
        check(!own.matchesMediaIdentity(of: record(["TotalSize": 2_000_000])), "容量变化拒绝旧介质身份")
        let beforeMount = record(["MountPoint": "", "TotalSize": 1_000_000, "IOKitSize": 1_000_000], state: nil)
        let afterMount = record(["TotalSize": 983_040, "IOKitSize": 1_000_000, "VolumeUUID": "FSKit新卷标识"])
        check(beforeMount.matchesMediaIdentity(of: afterMount), "挂载后展示容量与UUID变化不误判稳定介质")
        check(afterMount.totalBytes == 983_040 && afterMount.mediaByteCount == 1_000_000, "展示容量和介质容量分别保存")
        check(!beforeMount.matchesMediaIdentity(of: record(["IOKitSize": 2_000_000])), "实际介质容量变化仍拒绝")
        check(record(["MountPoint": "", "VolumeUUID": ""], state: nil).canOfferMount, "无卷UUID但有稳定介质对象可进入挂载前校验")
        check(!record(["MountPoint": "", "TotalSize": 0], state: nil).canOfferMount, "无法确认介质容量时不挂载")
        func externalMount(_ type: String = "ntfs", source: String = live.source,
                           path: String = ordinaryPath, owner: UInt32 = 0, readOnly: Bool = true) -> VolumeRecord {
            let state = MountedFileSystem(type: type, source: source, mountPoint: path,
                identity: live.identity, ownerID: owner, isReadOnly: readOnly)
            return record(["MountPoint": ordinaryPath], state: state)
        }
        check(own.mountOrigin == .writeFlow, "畅写 FSKit 挂载正确归属")
        check(unmounted.mountOrigin == .unmounted, "未挂载不推断为系统挂载")
        let native = externalMount()
        check(native.mountOrigin == .systemReadOnly && !native.canOfferUnmount, "原生只读只给引导，不能使用畅写卸载")
        check(externalMount("ufsd_NTFS").mountOrigin == .thirdParty, "识别实际第三方 NTFS 类型")
        check(externalMount("macfuse", owner: 501).mountOrigin == .thirdParty, "识别匹配设备的外部 macFUSE 挂载")
        check(externalMount("apfs").mountOrigin == .unknown, "类型不支持时不推断第三方")
        check(record(state: nil).mountOrigin == .unknown, "缺少内核证据时来源待核实")
        check(externalMount(source: "/dev/disk8s1").mountOrigin == .unknown, "来源设备不一致")
        check(externalMount(path: "/").mountOrigin == .unknown, "实际根目录不一致")
        check(externalMount(owner: 501).mountOrigin == .systemReadOnly,
              "系统原生 NTFS 只读挂载可以由当前会话用户拥有")
        check(externalMount(readOnly: false).mountOrigin == .unknown, "ntfs 可写时不归为系统只读")
        check(record(["MountPoint": ordinaryPath, "Internal": true], state: native.verifiedMount).mountOrigin == .unknown,
              "内部卷不归入外置系统只读路径")
        let managedPath = "/private/var/db/com.blteam.ntfsworkbench.mounts/501/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE/volume"
        for type in ["ntfs", "macfuse"] {
            let managed = MountedFileSystem(type: type, source: live.source, mountPoint: managedPath,
                identity: live.identity, ownerID: 0, isReadOnly: type == "ntfs")
            let volume = record(["MountPoint": managedPath], state: managed)
            check(volume.mountOrigin == .writeFlow && volume.canOfferUnmount, "受管的 \(type) 正确归属和保留正常卸载")
            check(volume.fileSystemDisplayName(current: true) == "NTFS", "受管的 \(type) 显示 NTFS")
        }
        print("通过挂载状态、操作保护、挂载来源和 NTFS／ExFAT 识别检查。未执行挂载或卸载。")
    }

    private static func check(_ value: @autoclosure () -> Bool, _ name: String) {
        guard value() else { fatalError("失败：\(name)") }
    }
}
