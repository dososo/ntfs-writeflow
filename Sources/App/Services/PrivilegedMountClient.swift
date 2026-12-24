import Foundation
import ServiceManagement

enum MountHelperState: Equatable, Sendable {
    case notQueried, notRegistered, requiresApproval, enabled, notFound, unknown

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .requiresApproval: self = .requiresApproval
        case .enabled: self = .enabled
        case .notFound: self = .notFound
        @unknown default: self = .unknown
        }
    }

    var title: String {
        switch self {
        case .notQueried: "尚未查询"
        case .notRegistered: "尚未配置"
        case .requiresApproval: "等待管理员在系统设置中批准"
        case .enabled: "已获系统授权"
        case .notFound: "系统未找到挂载服务"
        case .unknown: "系统返回未知状态"
        }
    }

    var canRequestRegistration: Bool { self == .notRegistered || self == .notFound }

    var guidance: String {
        switch self {
        case .notQueried: "请刷新授权与磁盘状态。"
        case .notRegistered: "请先点击「配置管理员挂载服务」，再按 macOS 提示继续。"
        case .requiresApproval: "请打开系统授权设置，在「允许在后台运行」或「App 后台活动」中开启「NTFS 畅写」（也可能显示为 NTFSWriteFlow），并按提示由管理员批准。"
        case .enabled: "管理员挂载服务已获系统授权。"
        case .notFound: "请退出其他副本，从「应用程序」打开 NTFSWriteFlow.app，再点击「重新配置管理员挂载服务」。"
        case .unknown: "请刷新授权与磁盘状态。若仍无法确认，可导出诊断。"
        }
    }
}

@MainActor
struct MountHelperRegistration {
    enum Failure: Error { case incompleteBundle }

    let status: () -> MountHelperState
    let register: () throws -> Void

    static var system: Self {
        Self(status: { PrivilegedMountClient.authorizationState }, register: {
            let bundle = Bundle.main.bundleURL
            let helper = "Contents/Library/HelperTools/\(LegacyRuntime.mountHelperName)"
            let plist = bundle.appendingPathComponent("Contents/Library/LaunchDaemons")
                .appendingPathComponent(PrivilegedMountConfiguration.daemonPlistName)
            let executable = bundle.appendingPathComponent(helper).path
            guard let data = try? Data(contentsOf: plist),
                  let configuration = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  configuration["Label"] as? String == PrivilegedMountConfiguration.machServiceName,
                  configuration["BundleProgram"] as? String == helper,
                  FileManager.default.isExecutableFile(atPath: executable),
                  (try? LegacyRuntime.verifyMountHelperSignature(at: executable)) != nil else {
                throw Failure.incompleteBundle
            }
            try SMAppService.daemon(plistName: PrivilegedMountConfiguration.daemonPlistName).register()
        })
    }
}

enum PrivilegedMountClient {
    static var authorizationState: MountHelperState {
        MountHelperState(SMAppService.daemon(plistName: PrivilegedMountConfiguration.daemonPlistName).status)
    }

    static func requireEnabled(_ state: MountHelperState = authorizationState) throws {
        guard state == .enabled else {
            throw DiskOperationError(message: "管理员挂载服务：\(state.title)。\(state.guidance)",
                diagnostic: .helperUnavailable(state))
        }
    }

    static func prepareEject(_ request: PrivilegedEjectRequest, handles: [FileHandle]) async throws {
        let data = try JSONEncoder().encode(request)
        _ = try await call { service, finish in
            service.prepareEject(data, handles: handles) { error in finish(Data(), error) }
        }
    }

    static func mount(_ request: PrivilegedMountRequest) async throws -> PrivilegedMountResult {
        let data = try JSONEncoder().encode(request)
        let reply = try await call { service, finish in service.mount(data, withReply: finish) }
        return try decode(PrivilegedMountResult.self, from: reply)
    }

    @Sendable static func checkWriteReadiness(_ pending: PrivilegedMountResult, mount: MountedFileSystem,
                                    preparing: Bool) async throws -> PrivilegedMountResult {
        guard let serviceCode = pending.rootOpenError else {
            throw DiskOperationError(message: "缺少挂载服务的根目录检查结果。", diagnostic: .helperInvalidReply)
        }
        let descriptor = open(mount.mountPoint, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else {
            let code = errno
            let hint = code == EPERM || code == EACCES
                ? "请在系统设置的「隐私与安全」中检查畅写对该卷的访问权限。" : "请刷新检查挂载状态。"
            throw DiskOperationError(message: "写入未就绪，无法打开卷根目录（服务 \(serviceCode)，应用 \(code)）。\(hint)可正常卸载后重试。",
                diagnostic: .writeRootOpen(serviceCode, code))
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        guard MountedFileSystemReader.read(descriptor: descriptor) == mount else {
            throw DiskOperationError(message: "原挂载已变化，已停止写入检查。", diagnostic: .mountVerification)
        }
        let data = try await call(timeout: preparing ? 20 : 4) { service, finish in
            service.checkWriteReadiness(pending.token, handle: handle, preparing: preparing, withReply: finish)
        }
        return try decode(PrivilegedMountResult.self, from: data)
    }

    static func confirmNTFSFormat(_ request: PrivilegedMountRequest) async throws {
        let data = try JSONEncoder().encode(request)
        _ = try await call(timeout: 5) { service, finish in service.confirmNTFSFormat(data, withReply: finish) }
    }

    static func unmountSystemReadOnly(_ request: PrivilegedSystemReadOnlyUnmountRequest, handle: FileHandle) async throws {
        let data = try JSONEncoder().encode(request)
        _ = try await call { service, finish in
            service.unmountSystemReadOnly(data, handle: handle) { error in finish(Data(), error) }
        }
    }

    static func mountLegacy(_ request: PrivilegedMountRequest, handle: FileHandle) async throws -> PrivilegedMountResult {
        let data = try JSONEncoder().encode(request)
        let reply = try await call { service, finish in service.mountLegacy(data, handle: handle, withReply: finish) }
        return try decode(PrivilegedMountResult.self, from: reply)
    }

    static func unmount(token: String, handle: FileHandle) async throws {
        _ = try await call { service, finish in
            service.unmount(token, handle: handle) { error in finish(Data(), error) }
        }
    }

    static func mountedVolumes(expectedCount: Int) async throws -> [PrivilegedMountResult] {
        // 助手串行核验各卷。每卷的有界属性查询之外还需要签名和介质复核。
        let timeout = min(90, 2 + 2 * TimeInterval(max(expectedCount, 1)))
        let data = try await call(timeout: timeout) { service, finish in service.mountedVolumes(withReply: finish) }
        return try decode([PrivilegedMountResult].self, from: data)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw DiskOperationError(message: error.localizedDescription, diagnostic: .helperInvalidReply) }
    }

    private static func call(timeout: TimeInterval = 90, _ send: (PrivilegedMountProtocol, @escaping @Sendable (Data?, String?) -> Void) -> Void) async throws -> Data {
        try requireEnabled()
        return try await withCheckedThrowingContinuation { continuation in
            let connection = NSXPCConnection(machServiceName: PrivilegedMountConfiguration.machServiceName, options: .privileged)
            connection.setCodeSigningRequirement(PrivilegedMountConfiguration.helperRequirement)
            let interface = NSXPCInterface(with: PrivilegedMountProtocol.self)
            interface.setClasses(NSSet(objects: NSArray.self, FileHandle.self) as! Set<AnyHashable>,
                for: #selector(PrivilegedMountProtocol.prepareEject(_:handles:withReply:)), argumentIndex: 1, ofReply: false)
            connection.remoteObjectInterface = interface
            let reply = HelperReply(continuation: continuation, connection: connection)
            connection.invalidationHandler = {
                reply.finish(nil, "挂载服务连接已关闭。请刷新确认磁盘状态；若持续发生，请退出并从「应用程序」重新打开 NTFS 畅写。", diagnostic: .helperConnection)
            }
            connection.interruptionHandler = {
                reply.finish(nil, "挂载服务中断，请刷新检查实际磁盘状态。", diagnostic: .helperInterrupted)
            }
            connection.activate()
            guard let service = connection.remoteObjectProxyWithErrorHandler({ error in
                reply.finish(nil, "挂载服务调用失败：\(error.localizedDescription)", diagnostic: .helperCall)
            }) as? PrivilegedMountProtocol else {
                reply.finish(nil, "无法建立挂载服务连接。", diagnostic: .helperConnection)
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                reply.finish(nil, "挂载服务等待超时。操作可能已提交，请刷新确认状态后再试。", diagnostic: .helperTimeout)
            }
            send(service) { data, error in reply.finish(data, error) }
        }
    }
}

private final class HelperReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private let connection: NSXPCConnection

    init(continuation: CheckedContinuation<Data, Error>, connection: NSXPCConnection) {
        self.continuation = continuation
        self.connection = connection
    }

    func finish(_ data: Data?, _ error: String?, diagnostic: DiskOperationError.Diagnostic = .helperRejected) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        guard let pending else { return }
        connection.invalidate()
        if let error { pending.resume(throwing: DiskOperationError(message: error, diagnostic: diagnostic)) }
        else if let data { pending.resume(returning: data) }
        else { pending.resume(throwing: DiskOperationError(message: "挂载服务未返回有效结果。", diagnostic: .helperInvalidReply)) }
    }
}
