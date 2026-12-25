import Foundation
import Darwin

final class PrivilegedMountEngine: @unchecked Sendable {
    // 所有连接共用串行队列，避免同一凭据上的挂载、回读与卸载并行。
    let queue = DispatchQueue(label: "com.blteam.ntfsworkbench.mount-helper.operations")

    private var legacyProcesses: [String: LegacyMountProcess] = [:]
    private var pendingPreparations: [String: HelperTicket] = [:]

    func mount(_ data: Data, userID: UInt32) throws -> Data {
        guard StorageBackend.current == .fsKit else {
            throw HelperFailure(message: "当前系统需要前台授权设备句柄的兼容挂载流程。")
        }
        guard data.count <= 4096 else { throw HelperFailure(message: "挂载请求过大。") }
        let request = try JSONDecoder().decode(PrivilegedMountRequest.self, from: data)
        let media = try HelperMedia(request)
        guard media.volume.mountPoint == nil, try MountedFileSystemReader.deviceMounts(request.deviceID).isEmpty,
              request.readOnly || media.volume.writableMedia == true else {
            throw HelperFailure(message: "介质已由其他工具挂载或未确认可写，不会自动接管。")
        }
        let namespace = try HelperNamespace(userID: userID)
        let usesBridge = FSKitMountBridge.isRequired()
        let usesBoundedCommand = NativeReadOnlyMount.requiresBoundedCommand(readOnly: request.readOnly)
        if StorageBackend.requiresManagedMount { try namespace.requireNoPendingBridgeMount(for: request) }
        var ticket = try namespace.create(request)
        let path = try namespace.mountPoint(ticket.token)
        let needsWriteProof = FSKitWriteReadiness.requires(backend: ticket.backend ?? .fsKit, readOnly: request.readOnly)
        var bridgeCommandSucceeded = false
        do {
            try media.validate(request)
            if needsWriteProof || (usesBridge && ticket.backend != .nativeReadOnly) {
                let runtime = try namespace.runtimeDirectory(for: ticket)
                defer { close(runtime) }
                _ = try LegacyRuntime.prepareMountHelper(in: runtime, userID: userID, token: ticket.token)
                try media.validate(request)
            }
            if ticket.backend == .nativeReadOnly {
                let invocation = try NativeReadOnlyMount.invocation(request, userID: userID, token: ticket.token)
                _ = try HelperCommand.runBridge(invocation.0, invocation.1)
                bridgeCommandSucceeded = true
            } else if usesBridge {
                let invocation = try FSKitMountBridge.invocation(for: ticket)
                _ = try HelperCommand.runBridge(invocation.0, invocation.1)
                bridgeCommandSucceeded = true
            } else {
                // 26及以上由系统mount处理SUDO_UID；不改变多线程助手的凭据。
                let invocation = try HelperCommand.mountInvocation(request, userID: userID, token: ticket.token)
                _ = try HelperCommand.run(invocation.0, invocation.1, mountUserID: userID)
            }
            let mounted = try verifiedMount(ticket, namespace: namespace)
            if ticket.backend == .nativeReadOnly {
                try verifyNativeReadOnly(ticket, namespace: namespace, mounted: mounted)
            }
            ticket.fileSystemIdentity = mounted.identity
            try namespace.save(ticket)
            guard mounted.isReadOnly == request.readOnly else {
                throw HelperFailure(message: "实际访问模式与请求不符，未报告挂载成功；可刷新后正常卸载此卷。")
            }
            if needsWriteProof {
                return try JSONEncoder().encode(localWriteReadiness(ticket, mounted: mounted, preparing: true))
            }
            return try JSONEncoder().encode(result(ticket, path: path, mounted: mounted))
        } catch {
            // 系统命令失败也可能已产生挂载；此时保留凭据供同一用户查询和正常卸载。
            let preserve = usesBoundedCommand && FSKitMountBridge.mustPreserveTicket(commandSucceeded: bridgeCommandSucceeded, error: error)
            if !preserve, MountedFileSystemReader.read(path: path) == nil {
                try? namespace.discardUnmounted(ticket.token)
            }
            throw error
        }
    }

    func mountLegacy(_ data: Data, handle: FileHandle, userID: UInt32) throws -> Data {
        guard StorageBackend.current == .macFUSE, data.count <= 4096 else {
            throw HelperFailure(message: "此系统或请求不适用旧后端挂载。")
        }
        if let reason = LegacyMountEnvironment.currentUnavailableReason() {
            throw HelperFailure(message: reason)
        }
        legacyProcesses = legacyProcesses.filter { $0.value.process.isRunning }
        let request = try JSONDecoder().decode(PrivilegedMountRequest.self, from: data)
        let media = try HelperMedia(request)
        guard media.volume.mountPoint == nil, try MountedFileSystemReader.deviceMounts(request.deviceID).isEmpty,
              request.readOnly || media.volume.writableMedia == true,
              !legacyProcesses.values.contains(where: { $0.mediaRegistryID == request.mediaRegistryID }) else {
            throw HelperFailure(message: "介质已有挂载或尚在处理，不会重复开启写后端。")
        }
        try media.validateHandle(handle, request: request)
        let namespace = try HelperNamespace(userID: userID)
        var ticket = try namespace.create(request)
        let path = try namespace.mountPoint(ticket.token)
        do {
            let child = try LegacyMountProcess(request, userID: userID, ticket: ticket, namespace: namespace, handle: handle)
            legacyProcesses[ticket.token] = child
            let mounted = try LegacyMountProcess.waitForMount(request, path: path,
                mounted: { MountedFileSystemReader.read(path: path) }, running: { child.process.isRunning },
                status: { child.process.terminationStatus }, validate: { try media.validate(request) })
            ticket.fileSystemIdentity = mounted.identity
            try namespace.save(ticket)
            return try JSONEncoder().encode(result(ticket, path: path, mounted: mounted))
        } catch {
            if legacyProcesses[ticket.token]?.process.isRunning != true, MountedFileSystemReader.read(path: path) == nil {
                legacyProcesses.removeValue(forKey: ticket.token)
                try? namespace.discardUnmounted(ticket.token)
            }
            throw error
        }
    }

    func unmount(_ token: String, handle: FileHandle, userID: UInt32) throws {
        let namespace = try HelperNamespace(userID: userID)
        var ticket = try namespace.load(token)
        let before = try verifiedMount(ticket, namespace: namespace)
        if #unavailable(macOS 26.0), ticket.fileSystemIdentity == nil {
            ticket.fileSystemIdentity = before.identity
            try namespace.save(ticket)
        }
        let path = try namespace.mountPoint(token)
        let descriptor = handle.fileDescriptor
        try Self.validateUnmountDescriptor(descriptor, expected: before)
        // 准备子进程超时后仍可能持原卷租约，正常卸载须等它释放。
        let lease = try namespace.unmountLease(for: ticket)
        try withExtendedLifetime(lease) {
            try ManagedUnmount.synchronizeAndUnmount(descriptor: descriptor, expected: before, legacyLease: lease,
                validateMedia: { try HelperMedia(ticket.request).validate(ticket.request) })
        }
        guard MountedFileSystemReader.read(path: path)?.identity != before.identity else {
            throw HelperFailure(message: "系统仍报告原挂载实例，未确认卸载完成。")
        }
        pendingPreparations.removeValue(forKey: token)
        var closeLease: FileHandle?
        defer { try? closeLease?.close() }
        if before.type == "macfuse" {
            let child = legacyProcesses[token]?.process
            closeLease = try LegacyMountProcess.waitForClose(ticket,
                lease: { try namespace.mediaLease(for: ticket.request) }, running: { child?.isRunning ?? false },
                exitStatus: {
                    guard let child, !child.isRunning else { return nil }
                    return child.terminationReason == .exit ? child.terminationStatus : -1
                })
        }
        try namespace.discardUnmounted(token)
        legacyProcesses.removeValue(forKey: token)
    }

    static func validateUnmountDescriptor(_ descriptor: Int32, expected: MountedFileSystem) throws {
        var status = stat()
        let flags = fcntl(descriptor, F_GETFL)
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard descriptor >= 0, fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
              flags >= 0, flags & O_EVTONLY != 0,
              fcntl(descriptor, F_GETPATH, &path) == 0,
              String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == expected.mountPoint,
              MountedFileSystemReader.read(descriptor: descriptor) == expected else {
            throw HelperFailure(message: "传入句柄不是已核验的挂载根目录，已停止卸载。")
        }
    }

    func mountedVolumes(userID: UInt32) throws -> Data {
        let namespace = try HelperNamespace(userID: userID)
        var values: [PrivilegedMountResult] = []
        for token in try namespace.tokens() {
            let path = try namespace.mountPoint(token)
            guard var ticket = try Self.loadTicketIfMounted(at: path, load: { try namespace.load(token) }) else { continue }
            let mounted = try verifiedMount(ticket, namespace: namespace)
            if ticket.fileSystemIdentity == nil {
                // 恢复命令已成功但凭据更新前进程退出的窗口；先完成全部介质与挂载核验。
                if ticket.backend == .nativeReadOnly {
                    try verifyNativeReadOnly(ticket, namespace: namespace, mounted: mounted)
                }
                ticket.fileSystemIdentity = mounted.identity
                try namespace.save(ticket)
            }
            var value = result(ticket, path: path, mounted: mounted)
            if mounted.type == "blntfs", FSKitWriteReadiness.requires(backend: ticket.backend ?? .fsKit, readOnly: ticket.request.readOnly) {
                // 恢复查询只读状态，不触发RO→RW；未知/失败不能被内核RW覆盖。
                do { value = try localWriteReadiness(ticket, mounted: mounted, preparing: false) }
                catch { value.writeReady = false }
            }
            values.append(value)
        }
        return try JSONEncoder().encode(values)
    }

    func prepareEject(_ data: Data, handles: [FileHandle], userID: UInt32) throws {
        guard data.count <= 4096, handles.count <= 64 else { throw HelperFailure(message: "弹出请求过大。") }
        let request = try JSONDecoder().decode(PrivilegedEjectRequest.self, from: data)
        var closeLease: FileHandle?
        defer { try? closeLease?.close() }
        if StorageBackend.current == .macFUSE {
            let namespace = try HelperNamespace(userID: userID)
            let media = PrivilegedMountRequest(deviceID: request.deviceID, mediaRegistryID: request.mediaRegistryID,
                wholeMediaRegistryID: request.wholeMediaRegistryID, mediaByteCount: request.mediaByteCount, readOnly: true)
            closeLease = try namespace.mediaLease(for: media)
            if let receipt = try LegacyReceipt.read(from: closeLease!.fileDescriptor) {
                try receipt.requireClean(wholeMediaRegistryID: request.wholeMediaRegistryID)
            }
        }
        try HelperEject(request: request, userID: userID).prepare(handles: handles)
    }

    func unmountSystemReadOnly(_ data: Data, handle: FileHandle, userID: UInt32) throws {
        guard #available(macOS 26.0, *) else {
            throw HelperFailure(message: "此系统请在磁盘工具正常卸载该卷，再返回 NTFS 畅写读写挂载。")
        }
        guard data.count <= 4096 else { throw HelperFailure(message: "只读卷卸载请求过大。") }
        let request = try JSONDecoder().decode(PrivilegedSystemReadOnlyUnmountRequest.self, from: data)
        let mountRequest = request.mount
        guard !mountRequest.readOnly, !request.fileSystemIdentity.isEmpty else {
            throw HelperFailure(message: "切换请求缺少原挂载实例或不是读写请求。")
        }
        let media = try HelperMedia(mountRequest)
        let descriptor = handle.fileDescriptor
        let expected = try Self.systemReadOnlyMount(request, userID: userID, volume: media.volume,
            mounts: MountedFileSystemReader.deviceMounts(mountRequest.deviceID))
        guard MountedFileSystemReader.read(path: expected.mountPoint) == expected,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw HelperFailure(message: "无法确认原挂载路径或保护接收的挂载句柄，已停止卸载。")
        }
        try Self.validateUnmountDescriptor(descriptor, expected: expected)
        let namespace = try HelperNamespace(userID: userID)
        try namespace.requireNoPendingBridgeMount(for: mountRequest)
        try media.validate(mountRequest)
        guard try MountedFileSystemReader.deviceMounts(mountRequest.deviceID) == [expected] else {
            throw HelperFailure(message: "原挂载实例或数量已经变化，已停止卸载。")
        }
        try ManagedUnmount.synchronizeAndUnmount(descriptor: descriptor, expected: expected,
            legacyLease: nil, validateMedia: { try media.validate(mountRequest) }, switching: true)
        try media.validate(mountRequest)
        guard try !MountedFileSystemReader.deviceMounts(mountRequest.deviceID).contains(where: {
            $0.identity == expected.identity
        }) else {
            throw HelperFailure(message: "系统仍报告原只读挂载实例，未确认卸载完成。")
        }
    }

    static func systemReadOnlyMount(_ request: PrivilegedSystemReadOnlyUnmountRequest, userID: UInt32,
                                    volume: VolumeRecord, mounts: [MountedFileSystem]) throws -> MountedFileSystem {
        let prefix = "/Volumes/"
        guard userID >= 501, userID != UInt32.max, !request.mount.readOnly,
              volume.id == request.mount.deviceID, volume.isNTFS,
              volume.isInternal == false, volume.writableMedia == true, mounts.count == 1, let mounted = mounts.first,
              mounted.type == "ntfs", mounted.ownerID == 0 || mounted.ownerID == userID, mounted.isReadOnly,
              mounted.source == "/dev/\(request.mount.deviceID)", !mounted.identity.isEmpty,
              mounted.identity == request.fileSystemIdentity, mounted.mountPoint == volume.mountPoint,
              mounted.mountPoint.hasPrefix(prefix) else {
            throw HelperFailure(message: "未确认原来的外置系统只读 NTFS 挂载，已停止切换。")
        }
        let name = mounted.mountPoint.dropFirst(prefix.count)
        guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
            throw HelperFailure(message: "原挂载不在标准的外置卷位置，请通过原工具正常卸载。")
        }
        return mounted
    }

    static func loadTicketIfMounted(at path: String, load: () throws -> HelperTicket) throws -> HelperTicket? {
        // 创建目录后、凭据落盘前退出留下的空目录不能阻断其他挂载的恢复查询。
        guard MountedFileSystemReader.read(path: path) != nil else { return nil }
        return try load()
    }

    private func verifiedMount(_ ticket: HelperTicket, namespace: HelperNamespace) throws -> MountedFileSystem {
        let media = try HelperMedia(ticket.request)
        try media.validate(ticket.request)
        let path = try namespace.mountPoint(ticket.token)
        guard let mounted = MountedFileSystemReader.read(path: path),
              media.volume.mountPoint == path,
              Self.matchesOwnedMount(ticket, path: path, mounted: mounted) else {
            throw HelperFailure(message: "未确认助手拥有的预期介质、挂载实例及访问模式。")
        }
        return mounted
    }

    static func matchesOwnedMount(_ ticket: HelperTicket, path: String, mounted: MountedFileSystem) -> Bool {
        // 模式不符的失败挂载仍需可查询、同步和正常卸载，模式只决定 mount 的成功回包。
        mounted.isWriteFlow && ticket.matchesBackend(mounted) && mounted.source == "/dev/\(ticket.request.deviceID)"
            && mounted.ownerID == 0 && mounted.mountPoint == path
            && (ticket.fileSystemIdentity == nil || ticket.fileSystemIdentity == mounted.identity)
    }

    private func verifyNativeReadOnly(_ ticket: HelperTicket, namespace: HelperNamespace, mounted: MountedFileSystem) throws {
        let lease = try namespace.unmountLease(for: ticket)
        let descriptor = open(mounted.mountPoint, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw HelperFailure(message: "无法持有原生只读挂载根目录句柄。") }
        defer { close(descriptor) }
        try withExtendedLifetime(lease) {
            try lease.validate()
            try HelperMedia(ticket.request).validate(ticket.request)
            try NativeReadOnlyMount.verifyDescriptor(descriptor, ticket: ticket, expected: mounted)
            try lease.validate()
        }
    }

    func localWriteReadiness(_ ticket: HelperTicket, mounted: MountedFileSystem, preparing: Bool,
                             openRoot: (String, Int32) -> Int32 = { open($0, $1) }) throws -> PrivilegedMountResult {
        let descriptor = openRoot(mounted.mountPoint, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            // 尚未执行探针。只有此处允许前台提供句柄，超时或回执失败不能重试准备。
            let failure = errno
            if preparing { pendingPreparations[ticket.token] = ticket }
            var pending = result(ticket, path: mounted.mountPoint, mounted: mounted, writeReady: false)
            pending.rootOpenError = failure
            return pending
        }
        defer { close(descriptor) }
        return try verifyWriteReadiness(ticket, mounted: mounted, descriptor: descriptor, preparing: preparing)
    }

    // 授权仅在本次服务进程有效。被动查询不能产生准备授权，探针超时也不归还。
    func consumePendingPreparation(_ ticket: HelperTicket) throws {
        guard let pending = pendingPreparations[ticket.token] else {
            throw HelperFailure(message: "本次挂载没有待完成的写入准备，请正常卸载后重试。")
        }
        try HelperNamespace.UnmountLease.verifyTicket(ticket, expected: pending)
        pendingPreparations.removeValue(forKey: ticket.token)
    }

    func checkWriteReadiness(_ token: String, handle: FileHandle, preparing: Bool, userID: UInt32) throws -> Data {
        let descriptor = handle.fileDescriptor
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw HelperFailure(message: "无法保护前台传入的写入检查句柄。")
        }
        let namespace = try HelperNamespace(userID: userID)
        let ticket = try namespace.load(token)
        guard ticket.backend == .fsKit, ticket.fileSystemIdentity?.isEmpty == false,
              FSKitWriteReadiness.requires(backend: .fsKit, readOnly: ticket.request.readOnly) else {
            throw HelperFailure(message: "原凭据不适用 FSKit 写入检查。")
        }
        let mounted = try verifiedMount(ticket, namespace: namespace)
        guard !mounted.isReadOnly else { throw HelperFailure(message: "实际挂载仍为只读，已停止写入检查。") }
        if preparing { try consumePendingPreparation(ticket) }
        return try JSONEncoder().encode(verifyWriteReadiness(ticket, mounted: mounted, descriptor: descriptor, preparing: preparing))
    }

    private func verifyWriteReadiness(_ ticket: HelperTicket, mounted: MountedFileSystem,
                                      descriptor: Int32, preparing: Bool) throws -> PrivilegedMountResult {
        try Self.validateUnmountDescriptor(descriptor, expected: mounted)
        let executable = try LegacyRuntime.mountHelperCachePath(userID: ticket.userID, token: ticket.token)
        let arguments = try FSKitWriteProbe.arguments(userID: ticket.userID, token: ticket.token, preparing: preparing)
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try HelperCommand.runBridge(executable, arguments, timeout: preparing ? 15 : 1, input: input)
        try FSKitWriteReadiness.validate(data, token: ticket.token, mediaID: ticket.request.mediaRegistryID)
        try Self.validateUnmountDescriptor(descriptor, expected: mounted)
        try HelperMedia(ticket.request).validate(ticket.request)
        guard MountedFileSystemReader.read(path: mounted.mountPoint) == mounted else {
            throw HelperFailure(message: "内部写入检查后挂载实例已变化。")
        }
        return result(ticket, path: mounted.mountPoint, mounted: mounted, writeReady: true)
    }

    private func result(_ ticket: HelperTicket, path: String, mounted: MountedFileSystem,
                        writeReady: Bool? = nil) -> PrivilegedMountResult {
        PrivilegedMountResult(token: ticket.token, mountPoint: path, deviceID: ticket.request.deviceID,
            mediaRegistryID: ticket.request.mediaRegistryID, wholeMediaRegistryID: ticket.request.wholeMediaRegistryID,
            fileSystemIdentity: mounted.identity, readOnly: mounted.isReadOnly, backend: ticket.backend, writeReady: writeReady)
    }
}

private final class PrivilegedMountEndpoint: NSObject, PrivilegedMountProtocol, @unchecked Sendable {
    let userID: UInt32
    let engine: PrivilegedMountEngine

    init(userID: UInt32, engine: PrivilegedMountEngine) {
        self.userID = userID
        self.engine = engine
    }

    func confirmNTFSFormat(_ request: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        engine.queue.async {
            do {
                guard request.count <= 4096 else { throw HelperFailure(message: "介质确认请求过大。") }
                let media = try JSONDecoder().decode(PrivilegedMountRequest.self, from: request)
                guard media.readOnly else { throw HelperFailure(message: "介质格式确认仅允许只读请求。") }
                _ = try HelperMedia(media, onlyConflictingFormat: true)
                reply(Data(), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }

    func mount(_ request: Data, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        engine.queue.async {
            do { reply(try self.engine.mount(request, userID: self.userID), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func checkWriteReadiness(_ token: String, handle: FileHandle, preparing: Bool,
                             withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        engine.queue.async {
            defer { try? handle.close() }
            do { reply(try self.engine.checkWriteReadiness(token, handle: handle, preparing: preparing, userID: self.userID), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func mountLegacy(_ request: Data, handle: FileHandle, withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        engine.queue.async {
            defer { try? handle.close() }
            do { reply(try self.engine.mountLegacy(request, handle: handle, userID: self.userID), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func unmountSystemReadOnly(_ request: Data, handle: FileHandle, withReply reply: @escaping @Sendable (String?) -> Void) {
        engine.queue.async {
            let error: String? = {
                defer { try? handle.close() }
                do { try self.engine.unmountSystemReadOnly(request, handle: handle, userID: self.userID); return nil }
                catch { return error.localizedDescription }
            }()
            reply(error)
        }
    }

    func unmount(_ token: String, handle: FileHandle, withReply reply: @escaping @Sendable (String?) -> Void) {
        engine.queue.async {
            // XPC 传输的描述符由接收端独立拥有；强持有到操作结束，再且仅关闭一次。
            defer { try? handle.close() }
            do { try self.engine.unmount(token, handle: handle, userID: self.userID); reply(nil) }
            catch { reply(error.localizedDescription) }
        }
    }

    func mountedVolumes(withReply reply: @escaping @Sendable (Data?, String?) -> Void) {
        engine.queue.async {
            do { reply(try self.engine.mountedVolumes(userID: self.userID), nil) }
            catch { reply(nil, error.localizedDescription) }
        }
    }

    func prepareEject(_ request: Data, handles: [FileHandle], withReply reply: @escaping @Sendable (String?) -> Void) {
        engine.queue.async {
            let error: String? = {
                // 先完成正常卸载并关闭接收端根句柄，再允许前台开始原始设备授权。
                defer { for handle in handles { try? handle.close() } }
                do { try self.engine.prepareEject(request, handles: handles, userID: self.userID); return nil }
                catch { return error.localizedDescription }
            }()
            reply(error)
        }
    }


}

final class PrivilegedMountListener: NSObject, NSXPCListenerDelegate {
    private let engine = PrivilegedMountEngine()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard geteuid() == 0, connection.effectiveUserIdentifier >= 501,
              connection.effectiveUserIdentifier != UInt32.max else { return false }
        // 系统在每条消息上验证签名；不根据可能复用的 PID 查询客户端身份。
        connection.setCodeSigningRequirement(PrivilegedMountConfiguration.clientRequirement)
        let interface = NSXPCInterface(with: PrivilegedMountProtocol.self)
        interface.setClasses(NSSet(objects: NSArray.self, FileHandle.self) as! Set<AnyHashable>,
            for: #selector(PrivilegedMountProtocol.prepareEject(_:handles:withReply:)), argumentIndex: 1, ofReply: false)
        connection.exportedInterface = interface
        connection.exportedObject = PrivilegedMountEndpoint(userID: connection.effectiveUserIdentifier, engine: engine)
        connection.resume()
        return true
    }
}
