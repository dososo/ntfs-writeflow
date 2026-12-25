import Foundation
import Darwin

@main enum UnmountSequenceTests {
    static func main() async throws {
        var operations: [String] = []
        do {
            try DiskService.synchronizeAndUnmount(descriptor: 42, synchronize: { descriptor in
                precondition(descriptor == 42)
                operations.append("同步")
                errno = EIO
                return -1
            }, dismount: { _, _ in
                fatalError("同步失败后不得请求卸载")
            })
            fatalError("同步失败不得报告成功")
        } catch let error as DiskOperationError {
            precondition(error.message.contains("同步未完成（\(EIO)）"))
            precondition(error.message.contains("已保留挂载"))
        }
        precondition(operations == ["同步"])

        operations = []
        try DiskService.synchronizeAndUnmount(descriptor: 42, synchronize: { descriptor in
            precondition(descriptor == 42)
            operations.append("同步")
            return 0
        }, dismount: { descriptor, flags in
            precondition(descriptor == 42 && flags == 0)
            operations.append("正常卸载")
            return 0
        })
        precondition(operations == ["同步", "正常卸载"])

        do {
            try DiskService.synchronizeAndUnmount(descriptor: 42, synchronize: { _ in 0 }, dismount: { _, flags in
                precondition(flags == 0)
                errno = EBUSY
                return -1
            })
            fatalError("占用失败不得报告成功")
        } catch let error as DiskOperationError {
            precondition(error.message.contains("卷未卸载（\(EBUSY)）"))
        }
        print("卸载序列 3 项通过：同步失败不卸载、先同步后正常卸载、占用失败不报成功；未接触设备。")
        if #available(macOS 26.0, *) { try await checkSwitchReceipt() }
    }

    private static func checkSwitchReceipt() async throws {
        let device = "disk123s1"
        let token = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        let path = PrivilegedMountConfiguration.namespace + "/501/\(token)/volume"
        let originalPath = "/Volumes/测试只读卷"
        func record(type: String, path: String, identity: String, readOnly: Bool,
                    mediaID: UInt64 = 111, writable: Bool = true, owner: UInt32 = 0) -> VolumeRecord {
            let mounted = MountedFileSystem(type: type, source: "/dev/\(device)", mountPoint: path,
                identity: identity, ownerID: owner, isReadOnly: readOnly)
            return VolumeRecord(info: [
                "DeviceIdentifier": device, "ParentWholeDisk": "disk123", "FilesystemType": "ntfs",
                "MountPoint": path, "Internal": false, "TotalSize": 1024, "WritableMedia": writable
            ], mediaRegistryID: mediaID, wholeMediaRegistryID: 222, mountedFileSystem: mounted)!
        }
        let original = record(type: "ntfs", path: originalPath, identity: "1:2", readOnly: true)
        precondition(original.canSwitchSystemReadOnlyToReadWrite(userID: 501))
        let userOwned = record(type: "ntfs", path: originalPath, identity: "1:2", readOnly: true, owner: 501)
        precondition(userOwned.canSwitchSystemReadOnlyToReadWrite(userID: 501))
        precondition(!userOwned.canSwitchSystemReadOnlyToReadWrite(userID: 502))
        precondition(!record(type: "ntfs", path: originalPath, identity: "1:2", readOnly: true, writable: false)
            .canSwitchSystemReadOnlyToReadWrite(userID: 501))
        precondition(!record(type: "ntfs", path: originalPath + "/嵌套", identity: "1:2", readOnly: true)
            .canSwitchSystemReadOnlyToReadWrite(userID: 501))
        let receipt = PrivilegedMountResult(token: token, mountPoint: path, deviceID: device,
            mediaRegistryID: 111, wholeMediaRegistryID: 222, fileSystemIdentity: "3:4",
            readOnly: false, backend: .fsKit, writeReady: true)
        func confirmed(_ volume: VolumeRecord, user: UInt32 = 501, writeReady: Bool? = true) -> Bool {
            var returned = receipt
            returned.writeReady = writeReady
            let observed = DiskService.applyingWriteReadiness([returned], to: volume, userID: user)
            return DiskService.confirmsManagedMount(original, observed: observed, receipt: returned, readOnly: false, userID: user)
        }
        let matched = record(type: "blntfs", path: path, identity: "3:4", readOnly: false)
        precondition(confirmed(matched))
        precondition(!confirmed(matched, writeReady: nil))
        precondition(!confirmed(matched, user: 502))
        precondition(!confirmed(original))
        precondition(!confirmed(record(type: "blntfs", path: path, identity: "3:5", readOnly: false)))
        precondition(!confirmed(record(type: "blntfs", path: path, identity: "3:4", readOnly: true)))
        precondition(!confirmed(record(type: "blntfs", path: path, identity: "3:4", readOnly: false, mediaID: 112)))
        print("手动读写切换前台 12 项通过：入口、用户归属、写入回执、读写模式及介质身份；未接触设备。")

        let refusal = DiskOperationError(message: PrivilegedSystemReadOnlyUnmountRequest.permissionDenied,
                                         diagnostic: .helperRejected)
        var calls = 0
        let before = original.verifiedMount!
        func recover(_ error: DiskOperationError, current: VolumeRecord? = nil, mounts: [MountedFileSystem]? = nil,
                     handle: MountedFileSystem? = nil, code: Int32 = 0,
                     validate: () throws -> Void = {}) throws {
            try DiskService.retryNativeUnmount(after: error, expected: original, userID: 501, descriptor: 42,
                reload: { current ?? original }, validateMedia: validate, mounts: { mounts ?? [before] },
                readDescriptor: { fd in precondition(fd == 42); return handle ?? before },
                dismount: { fd, flags in
                    precondition(fd == 42 && flags == 0)
                    calls += 1
                    errno = code
                    return code == 0 ? 0 : -1
                })
        }
        for error in [DiskOperationError(message: refusal.message, diagnostic: .helperTimeout),
                      DiskOperationError(message: "卷未卸载（1）：Operation not permitted。", diagnostic: .helperRejected),
                      DiskOperationError(message: refusal.message + " ", diagnostic: .helperRejected)] {
            do { try recover(error); fatalError("超时、旧版或不完整回执不得重试") }
            catch let received as DiskOperationError { precondition(received.message == error.message) }
        }
        let changed = record(type: "ntfs", path: originalPath, identity: "7:8", readOnly: true)
        for volume in [changed, record(type: "ntfs", path: originalPath, identity: "1:2", readOnly: true, mediaID: 113),
                       record(type: "ntfs", path: originalPath, identity: "1:2", readOnly: true, writable: false),
                       userOwned, matched] {
            do { try recover(refusal, current: volume); fatalError("卷已变化") } catch is DiskOperationError {}
        }
        for mounts in [[], [before, before], [changed.verifiedMount!]] {
            do { try recover(refusal, mounts: mounts); fatalError("挂载清单已变化") } catch is DiskOperationError {}
        }
        do { try recover(refusal, handle: changed.verifiedMount!); fatalError("句柄已失效") } catch is DiskOperationError {}
        do {
            try recover(refusal, validate: { throw DiskOperationError(message: "介质已离线") })
            fatalError("原设备离线后不得重试")
        } catch let failure as DiskOperationError { precondition(failure.message == "介质已离线") }
        precondition(calls == 0)
        try recover(refusal)
        precondition(calls == 1)
        for code in [EPERM, EBUSY] {
            do { try recover(refusal, code: code); fatalError("二次失败不得报告成功") }
            catch let failure as DiskOperationError {
                precondition(failure.diagnostic?.summary.contains("服务 1，应用 \(code)") == true)
                precondition(failure.message.contains(code == EPERM ? "磁盘工具" : "占用"))
            }
        }
        precondition(calls == 3)
        print("原生只读卸载受拒验证通过，覆盖旧回执、超时、身份与介质变化、原句柄及重复失败。")

        func detached(_ id: UInt64) -> VolumeRecord {
            VolumeRecord(info: [
                "DeviceIdentifier": device, "ParentWholeDisk": "disk123", "FilesystemType": "ntfs",
                "Internal": false, "TotalSize": 1024, "WritableMedia": true
            ], mediaRegistryID: id, wholeMediaRegistryID: 222)!
        }
        let unmounted = detached(111)
        do {
            _ = try await DiskService.completeReadWriteSwitch(original,
                unmount: { throw DiskOperationError(message: "模拟助手回包超时", diagnostic: .helperTimeout) },
                reload: { fatalError("回包丢失时不得进入后续步骤") },
                mount: { _ in fatalError("回包丢失时不得提交读写挂载") })
            fatalError("回包超时不得返回成功")
        } catch let error as DiskOperationError {
            precondition(error.diagnostic?.needsStateVerification == true)
        }
        for current in [original, detached(112)] {
            do {
                _ = try await DiskService.completeReadWriteSwitch(original, unmount: {},
                    reload: { current }, mount: { _ in fatalError("换盘或重新挂载后不得提交读写挂载") })
                fatalError("换盘或重新挂载不得返回成功")
            } catch let error as DiskOperationError {
                precondition(error.message.contains("后续读写挂载未确认"))
            }
        }
        do {
            _ = try await DiskService.completeReadWriteSwitch(original, unmount: {},
                reload: { unmounted },
                mount: { _ in throw DiskOperationError(message: "模拟后续读写失败", diagnostic: .systemExit(69)) })
            fatalError("读写挂载失败不得返回成功")
        } catch let error as DiskOperationError {
            precondition(error.message.contains("已确认原挂载卸载"))
            precondition(error.diagnostic?.summary == "系统命令退出码 69")
        }
        let trace = SwitchTrace()
        let result = try await DiskService.completeReadWriteSwitch(original,
            unmount: { await trace.append("卸载") },
            reload: { await trace.append("复核"); return unmounted },
            mount: { volume in
                await trace.append("读写")
                precondition(volume.mountPoint == nil)
                return matched.verifiedMount!
            })
        let steps = await trace.steps
        precondition(steps == ["卸载", "复核", "读写"] && result == matched.verifiedMount)
        print("切换流程 5 项通过：卸载回执丢失、竞争挂载、换盘、读写失败及成功顺序；未接触设备。")
    }
}

private actor SwitchTrace {
    private(set) var steps: [String] = []
    func append(_ step: String) { steps.append(step) }
}
