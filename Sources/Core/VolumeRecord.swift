import Foundation

enum AppCapabilities {
    // 整盘由已核验并持续持有的原始设备句柄绑定；只执行正常卸载和弹出。
    static let directEjectEnabled = true
    // 扩展端介质身份正反验证已通过；挂载仍逐次核对系统实际状态。
    static let directMountEnabled = true
}

enum StorageBackend: String, Sendable {
    case fsKit, macFUSE

    static func select(major: Int, minor: Int) -> Self? {
        guard major >= 13 else { return nil }
        return major > 15 || (major == 15 && minor >= 4) ? .fsKit : .macFUSE
    }
    static var current: Self {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return select(major: version.majorVersion, minor: version.minorVersion) ?? .macFUSE
    }
    static var requiresManagedMount: Bool {
        requiresManagedMount(on: ProcessInfo.processInfo.operatingSystemVersion)
    }
    static func requiresManagedMount(on version: OperatingSystemVersion) -> Bool {
        version.majorVersion < 26 || (version.majorVersion == 26 && version.minorVersion < 4)
    }
    static func requiresWriteReadiness(on version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        select(major: version.majorVersion, minor: version.minorVersion) == .fsKit
    }
    var title: String { self == .fsKit ? "FSKit" : "macFUSE 兼容后端" }
}

struct MountedFileSystem: Equatable, Sendable {
    let type: String
    let source: String
    let mountPoint: String
    let identity: String
    let ownerID: UInt32
    let isReadOnly: Bool
    var isWriteFlow: Bool {
        if type == "blntfs" { return true }
        guard ["macfuse", "ntfs"].contains(type), ownerID == 0,
              type != "ntfs" || isReadOnly else { return false }
        return managedToken != nil
    }
    var managedToken: String? {
        let prefix = "/private/var/db/com.blteam.ntfsworkbench.mounts/"
        guard mountPoint.hasPrefix(prefix) else { return nil }
        let parts = mountPoint.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, let user = UInt32(parts[0]), user >= 501, user != UInt32.max,
              String(user) == parts[0], parts[2] == "volume",
              UUID(uuidString: String(parts[1]))?.uuidString == String(parts[1]) else { return nil }
        return String(parts[1])
    }
}

enum VolumeAccess: String, Sendable {
    case unmounted = "未挂载"
    case readOnly = "只读"
    case readWrite = "可读写"
    case unknown = "访问状态未知"
    case writeNotReady = "写入未就绪"
}

enum NTFSMountOrigin: String, Sendable {
    case unmounted = "未挂载"
    case writeFlow = "NTFS 畅写"
    case systemReadOnly = "macOS 原生只读"
    case thirdParty = "第三方驱动"
    case unknown = "待核实"
}

struct VolumeRecord: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let fileSystem: String
    let fileSystemName: String
    let volumeUUID: String?
    let wholeDiskID: String
    let deviceTreePath: String?
    let mountPoint: String?
    let isInternal: Bool?
    let isEjectable: Bool
    let isWholeDisk: Bool
    let isNTFS: Bool
    let needsNTFSFormatProbe: Bool
    private let ntfsConfirmed: Bool
    let writableVolume: Bool?
    let writableMedia: Bool?
    let totalBytes: Int64
    let mediaByteCount: Int64
    let freeBytes: Int64?
    let mediaRegistryID: UInt64?
    let wholeMediaRegistryID: UInt64?
    let mountedFileSystem: MountedFileSystem?
    let writeReadinessRequired: Bool
    var writeReady: Bool?

    init?(info: [String: Any], mediaRegistryID: UInt64? = nil, wholeMediaRegistryID: UInt64? = nil,
          mountedFileSystem: MountedFileSystem? = nil, writeReady: Bool? = nil,
          writeReadinessRequired: Bool = StorageBackend.requiresWriteReadiness(), ntfsFormatConfirmed: Bool = false) {
        guard let identifier = info["DeviceIdentifier"] as? String,
              Self.validDeviceID(identifier) else { return nil }
        id = identifier
        name = Self.nonempty(info["VolumeName"] as? String) ?? identifier
        fileSystem = Self.nonempty(info["FilesystemType"] as? String) ?? ""
        fileSystemName = Self.nonempty(info["FilesystemName"] as? String) ?? fileSystem
        volumeUUID = Self.nonempty(info["VolumeUUID"] as? String)
        wholeDiskID = info["ParentWholeDisk"] as? String ?? identifier
        deviceTreePath = Self.nonempty(info["DeviceTreePath"] as? String)
        mountPoint = Self.nonempty(info["MountPoint"] as? String)
        isInternal = info["Internal"] as? Bool
        isEjectable = info["Ejectable"] as? Bool ?? false
        isWholeDisk = info["WholeDisk"] as? Bool ?? false
        let declaredType = fileSystem.lowercased()
        let mount = Self.matchingMount(mountedFileSystem, deviceID: identifier, mountPoint: mountPoint)
        let liveType = mount?.type.lowercased()
        let ntfsTypes = ["ntfs", "ufsd_ntfs", "tuxera_ntfs", "blntfs"]
        let hasNTFSMount = mount?.isWriteFlow == true || liveType.map(ntfsTypes.contains) == true
        let declaredName = fileSystemName.lowercased()
        // Windows_NTFS 表示分区类型。ExFAT 也可使用同一种 MBR 分区类型。
        let isExFAT = liveType == "exfat" || declaredType == "exfat" || (declaredType.isEmpty && declaredName == "exfat")
        let hasNTFSPartitionHint = (info["Content"] as? String) == "Windows_NTFS"
        needsNTFSFormatProbe = isExFAT && hasNTFSPartitionHint && isInternal == false
            && (info["WholeDisk"] as? Bool) == false && identifier != wholeDiskID
            && mountPoint == nil && mountedFileSystem == nil
        ntfsConfirmed = hasNTFSMount || (needsNTFSFormatProbe && ntfsFormatConfirmed)
        isNTFS = ntfsConfirmed || (!isExFAT
            && (ntfsTypes.contains(declaredType) || declaredName.contains("ntfs")
                || hasNTFSPartitionHint))
        writableVolume = info["WritableVolume"] as? Bool ?? info["Writable"] as? Bool
        writableMedia = info["WritableMedia"] as? Bool
        totalBytes = (info["TotalSize"] as? NSNumber)?.int64Value
            ?? (info["Size"] as? NSNumber)?.int64Value ?? 0
        mediaByteCount = (info["IOKitSize"] as? NSNumber)?.int64Value ?? totalBytes
        freeBytes = (info["APFSContainerFree"] as? NSNumber)?.int64Value
            ?? (info["VolumeFreeSpace"] as? NSNumber)?.int64Value
            ?? (info["FreeSpace"] as? NSNumber)?.int64Value
        self.mediaRegistryID = mediaRegistryID
        self.wholeMediaRegistryID = wholeMediaRegistryID
        self.mountedFileSystem = mountedFileSystem
        self.writeReady = writeReady
        self.writeReadinessRequired = writeReadinessRequired
    }

    var isVolume: Bool { !fileSystem.isEmpty || isNTFS || mountPoint != nil }

    var access: VolumeAccess {
        guard mountPoint != nil else { return .unmounted }
        if mountedFileSystem != nil {
            guard let mount = verifiedMount else { return .unknown }
            if needsWriteReadiness && writeReady != true { return .writeNotReady }
            return mount.isReadOnly ? .readOnly : .readWrite
        }
        if isNTFS && writeReadinessRequired { return .unknown }
        if writableVolume == false || writableMedia == false { return .readOnly }
        if writableVolume == true { return .readWrite }
        return .unknown
    }

    var needsWriteReadiness: Bool {
        writeReadinessRequired && mountedFileSystem?.type == "blntfs"
            && mountedFileSystem?.isReadOnly == false
    }

    var isProtected: Bool {
        guard isInternal == false else { return true }
        if let path = mountPoint, !path.hasPrefix("/Volumes/") { return true }
        return false
    }

    var canOfferMount: Bool {
        isInternal == false && isNTFS && mountPoint == nil && mediaByteCount > 0
            && mediaRegistryID != nil && wholeMediaRegistryID != nil
    }

    var verifiedMount: MountedFileSystem? {
        Self.matchingMount(mountedFileSystem, deviceID: id, mountPoint: mountPoint)
    }

    func fileSystemDisplayName(current: Bool) -> String {
        if ntfsConfirmed { return current ? "NTFS" : "待刷新" }
        if verifiedMount?.type.lowercased() == "exfat" { return current ? "ExFAT" : "待刷新" }
        return fileSystemName.isEmpty ? "未识别" : fileSystemName
    }

    var isMountedByWriteFlow: Bool { verifiedMount?.isWriteFlow == true }

    var mountOrigin: NTFSMountOrigin {
        guard mountPoint != nil else { return .unmounted }
        guard isNTFS, let mount = verifiedMount else { return .unknown }
        if mount.isWriteFlow { return .writeFlow }
        switch mount.type.lowercased() {
        case "ntfs" where mount.isReadOnly && !isProtected:
            return .systemReadOnly
        case "ufsd_ntfs", "tuxera_ntfs":
            return .thirdParty
        case "macfuse" where !isProtected:
            return .thirdParty
        default:
            return .unknown
        }
    }

    var canOfferUnmount: Bool {
        isInternal == false && isMountedByWriteFlow && mediaRegistryID != nil
            && wholeMediaRegistryID != nil
    }

    func canSwitchSystemReadOnlyToReadWrite(userID: UInt32) -> Bool {
        guard userID >= 501, userID != UInt32.max, mountOrigin == .systemReadOnly, writableMedia == true, mediaByteCount > 0,
              (mediaRegistryID ?? 0) > 0, (wholeMediaRegistryID ?? 0) > 0,
              let mount = verifiedMount, mount.type == "ntfs", mount.ownerID == 0 || mount.ownerID == userID,
              !mount.identity.isEmpty else { return false }
        let name = mount.mountPoint.dropFirst("/Volumes/".count)
        return !name.isEmpty && !name.contains("/") && name != "." && name != ".."
    }

    func matchesMediaIdentity(of other: VolumeRecord) -> Bool {
        guard mediaRegistryID != nil, wholeMediaRegistryID != nil else { return false }
        return id == other.id && wholeDiskID == other.wholeDiskID && mediaByteCount == other.mediaByteCount
            && deviceTreePath == other.deviceTreePath && mediaRegistryID == other.mediaRegistryID
            && wholeMediaRegistryID == other.wholeMediaRegistryID
    }

    var isProtectedForEject: Bool {
        guard isProtected else { return false }
        guard canOfferUnmount, let path = mountPoint else { return true }
        // 只为本应用已核验的专用挂载位置放行，不能把任意 blntfs 系统路径视作外接卷。
        return path.range(of: #"^/private/(tmp/ntfs-writeflow-[0-9]+/[A-F0-9-]{36}|var/db/com\.blteam\.ntfsworkbench\.mounts/[0-9]+/[A-F0-9-]{36}/volume)$"#,
                          options: .regularExpression) == nil
    }

    var canOfferEject: Bool {
        isNTFS && isInternal == false && !isProtectedForEject && isEjectable && mediaByteCount > 0
            && (mediaRegistryID ?? 0) > 0 && (wholeMediaRegistryID ?? 0) > 0
            && wholeDiskID.range(of: #"^disk[0-9]+$"#, options: .regularExpression) != nil
    }

    func matchesIdentity(of other: VolumeRecord) -> Bool {
        guard let uuid = volumeUUID, let otherUUID = other.volumeUUID else { return false }
        return id == other.id && uuid == otherUUID && wholeDiskID == other.wholeDiskID
            && mediaByteCount == other.mediaByteCount && deviceTreePath == other.deviceTreePath
            && mediaRegistryID == other.mediaRegistryID && wholeMediaRegistryID == other.wholeMediaRegistryID
    }

    static func visible(_ records: [VolumeRecord], includeOtherVolumes: Bool) -> [VolumeRecord] {
        records.filter { $0.isVolume && (includeOtherVolumes || $0.isNTFS) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static func validDeviceID(_ value: String) -> Bool {
        guard let match = value.range(of: #"^disk[0-9]+(s[0-9]+)*$"#, options: .regularExpression) else { return false }
        return match.lowerBound == value.startIndex && match.upperBound == value.endIndex
    }

    private static func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    private static func matchingMount(_ mount: MountedFileSystem?, deviceID: String,
                                      mountPoint: String?) -> MountedFileSystem? {
        guard let mount, let mountPoint, mount.source == "/dev/\(deviceID)",
              mount.mountPoint == mountPoint else { return nil }
        return mount
    }
}

enum EjectProtection {
    static func boundIdentityMatches(expected: VolumeRecord, mediaRegistryID: UInt64,
                                     wholeMediaRegistryID: UInt64, volumeUUID: String?,
                                     deviceID: String, wholeDiskID: String, totalBytes: Int64) -> Bool {
        expected.mediaRegistryID == mediaRegistryID && expected.wholeMediaRegistryID == wholeMediaRegistryID
            && expected.volumeUUID?.lowercased() == volumeUUID?.lowercased()
            && expected.id == deviceID && expected.wholeDiskID == wholeDiskID && expected.mediaByteCount == totalBytes
    }

    static func refusal(expected: VolumeRecord, current: VolumeRecord?,
                        wholeDisk: VolumeRecord?, relatedVolumes: [VolumeRecord]) -> String? {
        guard let current, expected.matchesMediaIdentity(of: current) else {
            return "磁盘身份已变化或设备已移除，请刷新后重新选择。"
        }
        guard current.canOfferEject else { return "此卷不允许从本应用弹出。" }
        guard let wholeDisk, wholeDisk.id == current.wholeDiskID,
              wholeDisk.isWholeDisk, !wholeDisk.isProtectedForEject, wholeDisk.isEjectable,
              wholeDisk.mediaRegistryID == expected.wholeMediaRegistryID,
              wholeDisk.wholeMediaRegistryID == expected.wholeMediaRegistryID,
              wholeDisk.mediaByteCount > 0 else {
            return "无法确认整盘可安全弹出，已停止操作。"
        }
        guard !relatedVolumes.contains(where: { $0.wholeDiskID == current.wholeDiskID && $0.isProtectedForEject }) else {
            return "同一磁盘存在受保护分卷，已停止整盘弹出。"
        }
        return nil
    }
}

enum EjectReceipt: Sendable {
    case mediaRemoved(wholeMediaRegistryID: UInt64)
    case fixedMediaConnected(mediaRegistryID: UInt64, wholeMediaRegistryID: UInt64,
                             mediaByteCount: Int64, wholeMediaByteCount: Int64)

    var wholeMediaRegistryID: UInt64 {
        switch self {
        case .mediaRemoved(let id): return id
        case .fixedMediaConnected(_, let id, _, _): return id
        }
    }

    var message: String {
        switch self {
        case .mediaRemoved: return "磁盘已弹出，可以安全断开连接。"
        case .fixedMediaConnected: return "已安全推出，设备仍连接，可以断开。"
        }
    }
}

enum EjectVerification {
    static func unconfirmedReason(expected: VolumeRecord, records: [VolumeRecord], unreadableCount: Int,
                                  receipt: EjectReceipt? = nil) -> String? {
        guard unreadableCount == 0 else { return "部分设备状态读取失败，尚不能确认弹出完成。请勿据此断开磁盘。" }
        guard let receipt, receipt.wholeMediaRegistryID == expected.wholeMediaRegistryID else {
            return "没有原整盘成功弹出的回执，尚不能确认弹出完成。"
        }
        let related = records.filter {
            $0.wholeDiskID == expected.wholeDiskID || $0.id == expected.wholeDiskID
                || $0.mediaRegistryID == expected.mediaRegistryID
                || $0.wholeMediaRegistryID == expected.wholeMediaRegistryID
        }
        switch receipt {
        case .mediaRemoved:
            return related.isEmpty ? nil : "系统仍报告该磁盘或相同设备位置存在，尚不能确认弹出完成。"
        case .fixedMediaConnected(let mediaID, let wholeID, let bytes, let wholeBytes):
            guard mediaID == expected.mediaRegistryID, bytes == expected.mediaByteCount,
                  let current = related.first(where: { $0.id == expected.id }),
                  expected.matchesMediaIdentity(of: current),
                  let whole = related.first(where: { $0.id == expected.wholeDiskID }),
                  whole.isWholeDisk, whole.mediaRegistryID == wholeID,
                  whole.wholeMediaRegistryID == wholeID, whole.mediaByteCount == wholeBytes,
                  related.allSatisfy({ $0.isInternal == false && $0.wholeMediaRegistryID == wholeID
                      && $0.mountPoint == nil && $0.mountedFileSystem == nil }) else {
                return "成功回执后的介质身份或挂载状态已变化，暂勿断开磁盘。"
            }
            return nil
        }
    }
}

// 只记住本会话收到成功回执的插入实例；其他程序重新挂载会撤销该状态。
struct EjectedMediaSession {
    private(set) var wholeMediaIDs: Set<UInt64> = []

    mutating func remember(_ receipt: EjectReceipt) { wholeMediaIDs.insert(receipt.wholeMediaRegistryID) }
    func contains(_ volume: VolumeRecord) -> Bool {
        volume.wholeMediaRegistryID.map { wholeMediaIDs.contains($0) } ?? false
    }
    @discardableResult mutating func reconcile(records: [VolumeRecord], unreadableCount: Int) -> Bool {
        let before = wholeMediaIDs
        let mounted = Set(records.filter { $0.mountPoint != nil || $0.mountedFileSystem != nil }.compactMap(\.wholeMediaRegistryID))
        wholeMediaIDs.subtract(mounted)
        if unreadableCount == 0 { wholeMediaIDs.formIntersection(Set(records.compactMap(\.wholeMediaRegistryID))) }
        return before != wholeMediaIDs
    }
}
