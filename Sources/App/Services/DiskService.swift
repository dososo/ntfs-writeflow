import Foundation
import DiskArbitration
import Darwin

struct DiskSnapshot: Sendable {
    let records: [VolumeRecord]
    let unreadableCount: Int
}

struct DiskOperationError: LocalizedError {
    enum Diagnostic: Sendable {
        case mountConditions, mediaWriteUnconfirmed, writeNotReady, mountVerification
        case writeRootOpen(Int32, Int32)
        case nativeUnmount(Int32)
        case systemExit(Int32), systemSignal(Int32)
        case helperUnavailable(MountHelperState)
        case helperConnection, helperInterrupted, helperCall, helperTimeout, helperRejected, helperInvalidReply

        var summary: String {
            switch self {
            case .mountConditions: "卷身份或挂载状态不满足条件"
            case .mediaWriteUnconfirmed: "介质尚未确认可写"
            case .writeNotReady: "扩展写入未就绪"
            case .writeRootOpen(let service, let app): "卷根目录打开失败（服务 \(service)，应用 \(app)）"
            case .mountVerification: "挂载结果核验未通过"
            case .nativeUnmount(let code): "原生只读卷卸载失败（服务 1，应用 \(code)）"
            case .systemExit(let code): "系统命令退出码 \(code)"
            case .systemSignal(let signal): "系统命令由信号 \(signal) 终止"
            case .helperUnavailable(let state): "管理员挂载服务 · \(state.title)"
            case .helperConnection: "管理员服务连接不可用"
            case .helperInterrupted: "管理员服务连接中断"
            case .helperCall: "管理员服务调用失败"
            case .helperTimeout: "管理员服务回包超时"
            case .helperRejected: "管理员服务返回操作失败"
            case .helperInvalidReply: "管理员服务回包无效"
            }
        }

        var needsStateVerification: Bool {
            switch self {
            case .writeNotReady, .writeRootOpen, .mountVerification, .helperUnavailable, .helperConnection, .helperInterrupted,
                 .helperCall, .helperTimeout, .helperInvalidReply: true
            default: false
            }
        }
    }

    let message: String
    let diagnostic: Diagnostic?
    var errorDescription: String? { message }

    init(message: String, diagnostic: Diagnostic? = nil) {
        self.message = message
        self.diagnostic = diagnostic
    }
}

actor DiskService {
    private let session: DASession?
    private var bindings: [UInt64: RetainedDiskBinding] = [:]

    init() {
        session = DASessionCreate(nil)
        if let session {
            DASessionSetDispatchQueue(session, DispatchQueue(label: "com.blteam.ntfsworkbench.disk-events"))
        }
    }

    func snapshot() async throws -> DiskSnapshot {
        let data = try run(["list", "-plist"])
        let list = try dictionary(data)
        guard let identifiers = list["AllDisks"] as? [String] else {
            throw DiskOperationError(message: "系统未返回有效磁盘列表。")
        }
        var records: [VolumeRecord] = []
        var unreadable = 0
        for identifier in identifiers where VolumeRecord.validDeviceID(identifier) {
            do {
                if let volume = try await recordWithProbedFormat(identifier) { records.append(volume) }
                else { unreadable += 1 }
            } catch { unreadable += 1 }
        }
        let writeMountCount = records.filter(\.needsWriteReadiness).count
        let refreshed = await Self.recheckingWriteReadiness(records, userID: geteuid(),
            query: { try await PrivilegedMountClient.mountedVolumes(expectedCount: writeMountCount) },
            reload: { try await self.rawRecord($0) })
        records = refreshed.records
        unreadable += refreshed.unreadableCount
        let currentIDs = Set(records.compactMap(\.mediaRegistryID))
        bindings = bindings.filter { currentIDs.contains($0.key) }
        return DiskSnapshot(records: records, unreadableCount: unreadable)
    }

    func record(_ identifier: String) async throws -> VolumeRecord? {
        guard let volume = try await recordWithProbedFormat(identifier) else { return nil }
        guard volume.needsWriteReadiness else { return volume }
        let refreshed = await Self.recheckingWriteReadiness([volume], userID: geteuid(),
            query: { try await PrivilegedMountClient.mountedVolumes(expectedCount: 1) },
            reload: { try await self.rawRecord($0) })
        if let previous = volume.mediaRegistryID, previous != refreshed.records.first?.mediaRegistryID {
            bindings.removeValue(forKey: previous)
        }
        return refreshed.records.first
    }

    typealias WriteCheck = @Sendable (PrivilegedMountResult, MountedFileSystem, Bool) async throws -> PrivilegedMountResult

    // snapshot与record共用；异步等待后的实例必须重新读取。
    nonisolated static func recheckingWriteReadiness(_ records: [VolumeRecord], userID: UInt32,
        query: @Sendable () async throws -> [PrivilegedMountResult],
        reload: @Sendable (String) async throws -> VolumeRecord?,
        check: WriteCheck = PrivilegedMountClient.checkWriteReadiness) async -> DiskSnapshot {
        guard records.contains(where: \.needsWriteReadiness) else { return DiskSnapshot(records: records, unreadableCount: 0) }
        let readiness = (try? await query()) ?? []
        var current: [VolumeRecord] = []
        var unreadable = 0
        for previous in records {
            guard previous.needsWriteReadiness else { current.append(previous); continue }
            var results = readiness
            if let pending = matchingWriteResult(readiness, volume: previous, userID: userID), pending.rootOpenError != nil {
                // 仅查询原实例。单卷失败不影响其他卷，等待后仍须重新读取。
                let status = try? await checkWithClientHandle(pending, volume: previous, userID: userID,
                    preparing: false, check: check)
                results = status.map { [$0] } ?? []
            }
            do {
                guard let fresh = try await reload(previous.id), fresh.id == previous.id else {
                    unreadable += 1
                    continue
                }
                let proof = previous.matchesMediaIdentity(of: fresh) ? results : []
                current.append(Self.applyingWriteReadiness(proof, to: fresh, userID: userID))
            } catch { unreadable += 1 }
        }
        return DiskSnapshot(records: current, unreadableCount: unreadable)
    }

    // 每次只使用本次被动查询的证明；不缓存上一挂载、刷新或进程的true。
    nonisolated static func applyingWriteReadiness(_ results: [PrivilegedMountResult], to volume: VolumeRecord,
                                                  userID: UInt32) -> VolumeRecord {
        var observed = volume
        let result = matchingWriteResult(results, volume: volume, userID: userID)
        observed.writeReady = result?.rootOpenError == nil ? result?.writeReady : false
        return observed
    }

    private nonisolated static func matchingWriteResult(_ results: [PrivilegedMountResult], volume: VolumeRecord,
                                                        userID: UInt32) -> PrivilegedMountResult? {
        guard volume.needsWriteReadiness, volume.isMountedByWriteFlow, let mounted = volume.mountedFileSystem,
              mounted.ownerID == 0,
              let mediaID = volume.mediaRegistryID, mediaID > 0,
              let wholeID = volume.wholeMediaRegistryID, wholeID > 0,
              let token = PrivilegedMountConfiguration.token(mountPoint: mounted.mountPoint, userID: userID),
              !mounted.identity.isEmpty, mounted.source == "/dev/\(volume.id)" else { return nil }
        let related = results.filter { $0.deviceID == volume.id || $0.fileSystemIdentity == mounted.identity || $0.mountPoint == mounted.mountPoint }
        guard related.count == 1 else { return nil }
        let matching = related.filter {
            $0.backend == .fsKit && !$0.readOnly && $0.token == token && $0.deviceID == volume.id
                && $0.mediaRegistryID == mediaID && $0.wholeMediaRegistryID == wholeID
                && $0.mountPoint == mounted.mountPoint && $0.fileSystemIdentity == mounted.identity
        }
        guard matching.count == 1 else { return nil }
        return matching[0]
    }

    nonisolated static func checkWithClientHandle(_ pending: PrivilegedMountResult, volume: VolumeRecord, userID: UInt32,
        preparing: Bool, check: WriteCheck = PrivilegedMountClient.checkWriteReadiness) async throws -> PrivilegedMountResult {
        let failure = DiskOperationError(message: "未确认原卷及写入准备结果，请刷新检查或正常卸载。", diagnostic: .writeNotReady)
        guard let code = pending.rootOpenError, code > 0, pending.writeReady == false,
              volume.isInternal == false, volume.writableMedia == true, let mount = volume.verifiedMount,
              matchingWriteResult([pending], volume: volume, userID: userID) != nil else { throw failure }
        try Task.checkCancellation()
        let result = try await check(pending, mount, preparing)
        guard result.rootOpenError == nil, result.writeReady == true,
              matchingWriteResult([result], volume: volume, userID: userID) != nil else { throw failure }
        return result
    }

    private func recordWithProbedFormat(_ identifier: String) async throws -> VolumeRecord? {
        guard let volume = try rawRecord(identifier) else { return nil }
        guard volume.needsNTFSFormatProbe, let mediaID = volume.mediaRegistryID,
              let wholeMediaID = volume.wholeMediaRegistryID, let binding = bindings[mediaID] else { return volume }
        if let recognized = try binding.probeNTFSFormat(volume) {
            return recognized ? try rawRecord(identifier, formatProofFor: volume) : volume
        }
        guard PrivilegedMountClient.authorizationState == .enabled else { return volume }
        let request = PrivilegedMountRequest(deviceID: identifier, mediaRegistryID: mediaID,
            wholeMediaRegistryID: wholeMediaID, mediaByteCount: volume.mediaByteCount, readOnly: true)
        let confirmed = (try? await PrivilegedMountClient.confirmNTFSFormat(request)) != nil
        return try rawRecord(identifier, formatProofFor: confirmed ? volume : nil)
    }

    private func rawRecord(_ identifier: String, formatProofFor previous: VolumeRecord? = nil) throws -> VolumeRecord? {
        guard VolumeRecord.validDeviceID(identifier) else {
            throw DiskOperationError(message: "设备标识无效。")
        }
        var info = try dictionary(run(["info", "-plist", identifier]))
        var mounted = (info["MountPoint"] as? String).flatMap { MountedFileSystemReader.read(path: $0) }
        if mounted?.source != "/dev/\(identifier)" {
            let kernel = try MountedFileSystemReader.deviceMounts(identifier)
            guard kernel.count <= 1 else { throw DiskOperationError(message: "同一设备存在多个系统挂载，已停止操作。") }
            if let actual = kernel.first {
                mounted = actual
                info["MountPoint"] = actual.mountPoint
                info["WritableVolume"] = !actual.isReadOnly
            }
        }
        guard let record = VolumeRecord(info: info, mountedFileSystem: mounted), let session,
              let binding = RetainedDiskBinding(session: session, expected: record) else {
            return VolumeRecord(info: info, mountedFileSystem: mounted)
        }
        bindings[binding.mediaRegistryID] = binding
        guard let current = VolumeRecord(info: info, mediaRegistryID: binding.mediaRegistryID,
            wholeMediaRegistryID: binding.wholeMediaRegistryID, mountedFileSystem: mounted) else { return nil }
        guard let previous, current.needsNTFSFormatProbe, previous.volumeUUID == current.volumeUUID,
              previous.matchesMediaIdentity(of: current),
              try MountedFileSystemReader.deviceMounts(identifier).isEmpty else { return current }
        return VolumeRecord(info: info, mediaRegistryID: binding.mediaRegistryID,
            wholeMediaRegistryID: binding.wholeMediaRegistryID, ntfsFormatConfirmed: true)
    }

    @discardableResult
    func mount(_ expected: VolumeRecord, readOnly: Bool) async throws -> MountedFileSystem {
        try await mountAndVerify(expected, readOnly: readOnly)
    }

    nonisolated static func mountNeedsHelper(readOnly: Bool,
        on version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        let backend = PrivilegedMountBackend.select(readOnly: readOnly, on: version)
        return StorageBackend.requiresManagedMount(on: version)
            || FSKitWriteReadiness.requires(backend: backend, readOnly: readOnly, on: version)
    }

    private func mountAndVerify(_ expected: VolumeRecord, readOnly: Bool) async throws -> MountedFileSystem {
        guard AppCapabilities.directMountEnabled else {
            throw DiskOperationError(message: "挂载入口正在完成介质身份验证，尚未开放。")
        }
        guard let mediaID = expected.mediaRegistryID, let wholeMediaID = expected.wholeMediaRegistryID,
              let binding = bindings[mediaID],
              let current = try await record(expected.id), expected.matchesMediaIdentity(of: current),
              expected.volumeUUID == current.volumeUUID, current.canOfferMount else {
            throw DiskOperationError(message: "卷身份已变化、已被挂载或不符合外部 NTFS 卷条件，请刷新后重试。",
                diagnostic: .mountConditions)
        }
        guard readOnly || current.writableMedia == true else {
            throw DiskOperationError(message: "系统未确认介质可写，只能请求只读挂载。", diagnostic: .mediaWriteUnconfirmed)
        }
        try binding.validateMediaIdentity(expected)
        let backend = PrivilegedMountBackend.select(readOnly: readOnly)
        let needsWriteProof = FSKitWriteReadiness.requires(backend: backend, readOnly: readOnly)
        if Self.mountNeedsHelper(readOnly: readOnly) {
            let request = PrivilegedMountRequest(deviceID: expected.id, mediaRegistryID: mediaID,
                wholeMediaRegistryID: wholeMediaID, mediaByteCount: expected.mediaByteCount, readOnly: readOnly)
            var result: PrivilegedMountResult
            if StorageBackend.current == .macFUSE {
                try PrivilegedMountClient.requireEnabled()
                let handle = try await AuthorizedDeviceHandle.openVolume(deviceID: expected.id, readOnly: readOnly)
                defer { try? handle.close() }
                try binding.validateMediaIdentity(expected)
                result = try await PrivilegedMountClient.mountLegacy(request, handle: handle)
            } else {
                result = try await PrivilegedMountClient.mount(request)
                if needsWriteProof, result.rootOpenError != nil {
                    guard let observed = try rawRecord(expected.id), expected.matchesMediaIdentity(of: observed) else {
                        throw DiskOperationError(message: "挂载后介质已变化，已停止写入准备。", diagnostic: .mountVerification)
                    }
                    try binding.validateMediaIdentity(expected)
                    result = try await Self.checkWithClientHandle(result, volume: observed, userID: geteuid(), preparing: true)
                }
            }
            guard !needsWriteProof || result.writeReady == true else {
                throw DiskOperationError(message: "系统已挂载，但扩展内部写入未就绪；请刷新核验或正常卸载。", diagnostic: .writeNotReady)
            }
            guard let mounted = try rawRecord(expected.id).map({
                Self.applyingWriteReadiness([result], to: $0, userID: geteuid())
            }), let instance = mounted.verifiedMount,
                Self.confirmsManagedMount(expected, observed: mounted, receipt: result, readOnly: readOnly, userID: geteuid()) else {
                throw DiskOperationError(message: "管理员服务返回后未确认目标介质与挂载实例，请刷新检查。", diagnostic: .mountVerification)
            }
            return instance
        }
        let path = try makeMountPoint()
        do {
            // 现代只读由前台交给磁盘仲裁。块设备权限和驱动选择由系统裁决。
            _ = try run(PrivilegedMountConfiguration.readOnlyDiskArbitrationArguments(
                deviceID: expected.id, mountPoint: path, mediaID: mediaID))
            let mountError = DiskOperationError(message: "只读挂载结果未确认。请刷新检查。若已由其他驱动挂载，请用磁盘工具或原驱动正常卸载。",
                diagnostic: .mountVerification)
            guard let mounted = try rawRecord(expected.id), expected.matchesMediaIdentity(of: mounted),
                  mounted.mountPoint == path, mounted.isMountedByWriteFlow,
                  let instance = mounted.verifiedMount, instance.ownerID == geteuid(),
                  mounted.access == .readOnly else { throw mountError }
            let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw mountError }
            defer { close(descriptor) }
            try binding.validateMediaIdentity(expected)
            guard MountedFileSystemReader.matchesReadOnlyMount(descriptor: descriptor, expected: instance),
                  try MountedFileSystemReader.deviceMounts(expected.id) == [instance] else { throw mountError }
            return instance
        } catch {
            // 只删除本次创建且未成为挂载点的空目录；不递归清理。
            if MountedFileSystemReader.read(path: path) == nil { _ = rmdir(path) }
            throw error
        }
    }

    func switchToReadWrite(_ expected: VolumeRecord) async throws -> MountedFileSystem {
        try await Self.completeReadWriteSwitch(expected,
            unmount: { try await self.unmountSystemReadOnly(expected) },
            reload: { try await self.unmountedVolumeForSwitch(expected.id) },
            mount: { try await self.mountAndVerify($0, readOnly: false) })
    }

    nonisolated static func completeReadWriteSwitch(_ expected: VolumeRecord,
        unmount: @Sendable () async throws -> Void,
        reload: @Sendable () async throws -> VolumeRecord?,
        mount: @Sendable (VolumeRecord) async throws -> MountedFileSystem) async throws -> MountedFileSystem {
        // 只有收到卸载完成回执，前台才会提交现有读写挂载操作。
        try Task.checkCancellation()
        try await unmount()
        do {
            try Task.checkCancellation()
            guard let current = try await reload(), expected.matchesMediaIdentity(of: current),
                  current.canOfferMount, current.writableMedia == true else {
                throw DiskOperationError(message: "介质已变化、已有新挂载，或当前可写状态待核实。", diagnostic: .mountConditions)
            }
            try Task.checkCancellation()
            return try await mount(current)
        } catch {
            throw DiskOperationError(message: "已确认原挂载卸载，后续读写挂载未确认。\n\(error.localizedDescription)",
                diagnostic: (error as? DiskOperationError)?.diagnostic)
        }
    }

    private func unmountedVolumeForSwitch(_ deviceID: String) async throws -> VolumeRecord? {
        guard try MountedFileSystemReader.deviceMounts(deviceID).isEmpty else { return nil }
        return try await recordWithProbedFormat(deviceID)
    }

    private func unmountSystemReadOnly(_ expected: VolumeRecord) async throws {
        guard #available(macOS 26.0, *), AppCapabilities.directMountEnabled,
              expected.canSwitchSystemReadOnlyToReadWrite(userID: geteuid()),
              let before = expected.verifiedMount,
              let mediaID = expected.mediaRegistryID, let wholeMediaID = expected.wholeMediaRegistryID,
              let binding = bindings[mediaID],
              let current = try rawRecord(expected.id),
              expected.matchesMediaIdentity(of: current), current.volumeUUID == expected.volumeUUID,
              current.canSwitchSystemReadOnlyToReadWrite(userID: geteuid()), current.verifiedMount == before else {
            throw DiskOperationError(message: "未确认当前卷仍是同一外置系统只读挂载。请刷新状态后检查。")
        }
        try PrivilegedMountClient.requireEnabled()
        try binding.validateMediaIdentity(expected)
        let descriptor = open(before.mountPoint, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw DiskOperationError(message: "无法打开当前挂载的根目录，已停止切换。")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard MountedFileSystemReader.read(descriptor: descriptor) == before else {
            throw DiskOperationError(message: "原挂载已变化，已停止切换。")
        }
        let request = PrivilegedMountRequest(deviceID: expected.id, mediaRegistryID: mediaID,
            wholeMediaRegistryID: wholeMediaID, mediaByteCount: expected.mediaByteCount, readOnly: false)
        let unmountRequest = PrivilegedSystemReadOnlyUnmountRequest(mount: request, fileSystemIdentity: before.identity)
        do {
            try await PrivilegedMountClient.unmountSystemReadOnly(unmountRequest, handle: handle)
        } catch let error as DiskOperationError {
            try Self.retryNativeUnmount(after: error, expected: expected, userID: geteuid(), descriptor: descriptor,
                reload: { try self.rawRecord(expected.id) },
                validateMedia: { try binding.validateMediaIdentity(expected) },
                mounts: { try MountedFileSystemReader.deviceMounts(expected.id) })
        }
    }

    // 仅同步成功、服务明确报告 funmount 被拒时，由当前用户对仍持有的原句柄尝试一次。
    nonisolated static func retryNativeUnmount(after error: DiskOperationError, expected: VolumeRecord,
        userID: UInt32, descriptor: Int32, reload: () throws -> VolumeRecord?, validateMedia: () throws -> Void,
        mounts: () throws -> [MountedFileSystem],
        readDescriptor: (Int32) -> MountedFileSystem? = MountedFileSystemReader.read(descriptor:),
        dismount: (Int32, Int32) -> Int32 = DiskService.unmountDescriptor) throws {
        guard case .helperRejected = error.diagnostic,
              error.message == PrivilegedSystemReadOnlyUnmountRequest.permissionDenied else { throw error }
        try Task.checkCancellation()
        guard expected.canSwitchSystemReadOnlyToReadWrite(userID: userID), let before = expected.verifiedMount,
              let current = try reload(), expected.matchesMediaIdentity(of: current),
              current.volumeUUID == expected.volumeUUID, current.verifiedMount == before,
              current.canSwitchSystemReadOnlyToReadWrite(userID: userID) else {
            throw DiskOperationError(message: "原生只读卷已变化，已停止切换。", diagnostic: .mountConditions)
        }
        try validateMedia()
        guard try mounts() == [before], readDescriptor(descriptor) == before else {
            throw DiskOperationError(message: "未确认原生只读挂载实例，已停止切换。", diagnostic: .mountVerification)
        }
        try Task.checkCancellation()
        guard dismount(descriptor, 0) == 0 else {
            let code = errno
            let hint = code == EBUSY ? "请保存文件并关闭占用此卷的程序后重试。" :
                "请保存文件并关闭占用程序，在「磁盘工具」中选中此宗卷并点「卸载」。保持连接，回畅写刷新，显示「未挂载」后选「读写挂载」。"
            throw DiskOperationError(message: "原生只读卷未卸载（服务 1，应用 \(code)）。\(hint)",
                diagnostic: .nativeUnmount(code))
        }
    }

    nonisolated static func confirmsManagedMount(_ expected: VolumeRecord, observed: VolumeRecord,
        receipt: PrivilegedMountResult, readOnly: Bool, userID: UInt32) -> Bool {
        let backend = PrivilegedMountBackend.select(readOnly: readOnly)
        return expected.matchesMediaIdentity(of: observed)
            && observed.isMountedByWriteFlow && observed.mountPoint == receipt.mountPoint
            && observed.mountedFileSystem?.type == backend.fileSystemType
            && (receipt.backend == backend || (receipt.backend == nil && backend != .nativeReadOnly))
            && observed.mountedFileSystem?.ownerID == 0
            && observed.mountedFileSystem?.identity == receipt.fileSystemIdentity
            && PrivilegedMountConfiguration.token(mountPoint: receipt.mountPoint, userID: userID) == receipt.token
            && receipt.mediaRegistryID == expected.mediaRegistryID
            && receipt.wholeMediaRegistryID == expected.wholeMediaRegistryID
            && receipt.deviceID == expected.id && receipt.readOnly == readOnly
            && observed.access == (readOnly ? .readOnly : .readWrite)
    }

    func unmount(_ expected: VolumeRecord) async throws {
        guard expected.canOfferUnmount, let before = expected.mountedFileSystem,
              let path = expected.mountPoint,
              let current = try rawRecord(expected.id), expected.matchesMediaIdentity(of: current),
              current.mountedFileSystem == before else {
            throw DiskOperationError(message: "只允许卸载当前用户以 NTFS 畅写挂载且身份未变化的卷。")
        }
        if before.ownerID == 0, let token = PrivilegedMountConfiguration.token(mountPoint: path, userID: geteuid()) {
            // 用户上下文拥有卷访问授权，助手接收描述符后不再自行打开受保护路径。
            let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw DiskOperationError(message: "无法打开挂载根目录，已停止卸载。") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            guard MountedFileSystemReader.read(descriptor: descriptor) == before else {
                throw DiskOperationError(message: "挂载对象已变化，已停止卸载。")
            }
            try await PrivilegedMountClient.unmount(token: token, handle: handle)
            guard MountedFileSystemReader.read(path: path)?.identity != before.identity else {
                throw DiskOperationError(message: "系统仍报告原挂载对象，尚不能确认卸载完成。")
            }
            return
        }
        guard #available(macOS 26.0, *) else {
            throw DiskOperationError(message: "旧系统只允许卸载本应用管理员服务建立的专用挂载；其他卷请用原工具正常卸载。")
        }
        guard before.ownerID == geteuid() else {
            throw DiskOperationError(message: "该挂载不属于当前用户的受管挂载，已停止卸载。")
        }
        // 事件描述符可绑定挂载实例，而不会让自身成为阻止正常卸载的读引用。
        let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw DiskOperationError(message: "无法打开挂载根目录，已停止卸载。") }
        defer { close(descriptor) }
        guard MountedFileSystemReader.read(descriptor: descriptor) == before else {
            throw DiskOperationError(message: "挂载对象已变化，已停止卸载。")
        }
        try Self.synchronizeAndUnmount(descriptor: descriptor)
        guard MountedFileSystemReader.read(path: path)?.identity != before.identity else {
            throw DiskOperationError(message: "系统仍报告原挂载对象，尚不能确认卸载完成。")
        }
        // 已卸载不等于整盘弹出，不能在这里报告可以拔盘。
    }

    static func synchronizeAndUnmount(
        descriptor: Int32,
        synchronize: (Int32) -> Int32 = { fsync($0) },
        dismount: (Int32, Int32) -> Int32 = DiskService.unmountDescriptor
    ) throws {
        guard synchronize(descriptor) == 0 else {
            let code = errno
            throw DiskOperationError(message: "同步未完成（\(code)）：\(String(cString: strerror(code)))。已保留挂载，请勿断开磁盘。")
        }
        // 使用已核对的挂载点描述符，不按可能复用的 BSD 名或路径提交卸载。
        guard dismount(descriptor, 0) == 0 else {
            let code = errno
            throw DiskOperationError(message: "卷未卸载（\(code)）：\(String(cString: strerror(code)))。请保存文件并关闭占用程序后重试；不会强制卸载。")
        }
    }

    nonisolated static func unmountDescriptor(_ descriptor: Int32, _ flags: Int32) -> Int32 {
        if #available(macOS 26.0, *) { return funmount(descriptor, flags) }
        errno = ENOTSUP
        return -1
    }

    private func makeMountPoint() throws -> String {
        let root = "/private/tmp/ntfs-writeflow-\(geteuid())"
        if mkdir(root, 0o700) != 0 && errno != EEXIST {
            throw DiskOperationError(message: "无法建立专用挂载目录。")
        }
        var info = stat()
        guard lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700 else {
            throw DiskOperationError(message: "专用挂载目录的身份或权限不符，已停止操作。")
        }
        let path = root + "/" + UUID().uuidString
        guard mkdir(path, 0o700) == 0 else { throw DiskOperationError(message: "无法建立本次挂载目录。") }
        return path
    }

    func eject(_ expected: VolumeRecord) async throws -> EjectReceipt {
        guard AppCapabilities.directEjectEnabled, expected.canOfferEject else {
            throw DiskOperationError(message: "此卷不满足外部介质的安全弹出条件。")
        }
        let fresh = try await snapshot()
        guard fresh.unreadableCount == 0 else {
            throw DiskOperationError(message: "部分磁盘状态无法读取，暂不执行弹出。请刷新后再试。")
        }
        let current = fresh.records.first { $0.id == expected.id }
        let whole = fresh.records.first { $0.id == expected.wholeDiskID }
        if let reason = EjectProtection.refusal(expected: expected, current: current,
                                                wholeDisk: whole, relatedVolumes: fresh.records) {
            throw DiskOperationError(message: reason)
        }
        // 先确认服务可用，避免因服务缺失而只完成一半卸载。
        try PrivilegedMountClient.requireEnabled()
        var unmounted = false
        var handles: [FileHandle] = []
        defer { for handle in handles { try? handle.close() } }
        do {
            // 自有卷沿用前台事件句柄与已验证的同步/卸载路径，避免后台绕过卷访问授权。
            for volume in fresh.records where volume.wholeDiskID == expected.wholeDiskID && volume.isMountedByWriteFlow {
                try Task.checkCancellation()
                try await unmount(volume)
                unmounted = true
            }
            try Task.checkCancellation()
            let ready = try await snapshot()
            guard ready.unreadableCount == 0 else {
                throw DiskOperationError(message: "无法完整核对同盘分卷，已停止弹出。")
            }
            for volume in ready.records where volume.wholeDiskID == expected.wholeDiskID && volume.mountPoint != nil {
                guard !volume.isProtectedForEject, !volume.isMountedByWriteFlow,
                      volume.wholeMediaRegistryID == expected.wholeMediaRegistryID,
                      let before = volume.mountedFileSystem, let path = volume.mountPoint else {
                    throw DiskOperationError(message: "同盘挂载身份或访问条件变化，已停止弹出。")
                }
                let descriptor = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else {
                    throw DiskOperationError(message: "无法取得同盘卷的访问句柄，请关闭占用或检查卷访问权限后重试。")
                }
                let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
                handles.append(handle)
                guard MountedFileSystemReader.read(descriptor: descriptor) == before else {
                    throw DiskOperationError(message: "打开时挂载实例变化，已停止弹出。")
                }
            }
            let request = PrivilegedEjectRequest(
                deviceID: expected.id, wholeDiskID: expected.wholeDiskID,
                mediaRegistryID: expected.mediaRegistryID!, wholeMediaRegistryID: expected.wholeMediaRegistryID!,
                mediaByteCount: expected.mediaByteCount, wholeMediaByteCount: whole!.mediaByteCount)
            try await PrivilegedMountClient.prepareEject(request, handles: handles)
            unmounted = true
            for handle in handles { try? handle.close() }
            handles.removeAll()
            try Task.checkCancellation()
            guard let prepared = try await record(expected.id), expected.matchesMediaIdentity(of: prepared) else {
                throw DiskOperationError(message: "原介质已变化，已停止弹出。")
            }
            // 在前台用户会话请求精确设备的只读授权，避免后台守护进程申请整个磁盘访问权。
            let deviceHandle = try await AuthorizedDeviceHandle.open(wholeDiskID: expected.wholeDiskID)
            defer { try? deviceHandle.close() }
            try Task.checkCancellation()
            return try await HelperEject.eject(request: request, handle: deviceHandle, userID: geteuid())
        } catch {
            let prefix = unmounted ? "部分分卷已卸载，但整盘弹出未确认。请勿断开磁盘。\n" : ""
            throw DiskOperationError(message: prefix + error.localizedDescription, diagnostic: (error as? DiskOperationError)?.diagnostic)
        }
    }

    private func dictionary(_ data: Data) throws -> [String: Any] {
        guard let result = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw DiskOperationError(message: "无法解析系统返回的磁盘状态。")
        }
        return result
    }

    private func run(_ arguments: [String]) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 30, execute: timeout)
        defer { timeout.cancel() }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let code = process.terminationStatus
            let diagnostic: DiskOperationError.Diagnostic = process.terminationReason == .exit ? .systemExit(code) : .systemSignal(code)
            throw DiskOperationError(message: "系统磁盘操作未完成（\(code)）。\n\(detail.prefix(600))", diagnostic: diagnostic)
        }
        return data
    }
}
