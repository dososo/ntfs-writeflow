import Foundation
import ServiceManagement

enum PrivilegedMountClient {
    static func requireEnabled() throws {
        guard SMAppService.daemon(plistName: PrivilegedMountConfiguration.daemonPlistName).status == .enabled else {
            throw DiskOperationError(message: "物理磁盘挂载和安全弹出需要管理员服务。请在设置中配置并按系统提示授权。",
                diagnostic: .helperUnauthorized)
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
                reply.finish(nil, "挂载服务连接已关闭，请确认系统授权后重试。", diagnostic: .helperConnection)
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
