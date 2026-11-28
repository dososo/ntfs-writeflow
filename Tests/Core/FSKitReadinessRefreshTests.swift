import Foundation
import Darwin

private enum SimulatedFailure: Error { case read, rpc }
private actor SuspendedReadiness {
    var current: VolumeRecord?
    var readFails = false
    var queries = 0
    var reloads = 0
    var waiting: CheckedContinuation<[PrivilegedMountResult], Error>?
    var started: CheckedContinuation<Void, Never>?
    init(_ current: VolumeRecord) { self.current = current }
    func query() async throws -> [PrivilegedMountResult] {
        queries += 1
        return try await withCheckedThrowingContinuation {
            waiting = $0
            started?.resume(); started = nil
        }
    }
    func waitUntilQueryStarts() async {
        if waiting != nil { return }
        await withCheckedContinuation { started = $0 }
    }
    func counts() -> (Int, Int) { (queries, reloads) }
    func replace(_ value: VolumeRecord?, failRead: Bool) { current = value; readFails = failRead }
    func reload(_ identifier: String) throws -> VolumeRecord? {
        reloads += 1
        if readFails { throw SimulatedFailure.read }
        return current?.id == identifier ? current : nil
    }
    func finish(_ values: [PrivilegedMountResult], failing: Bool) {
        guard let pending = waiting else { fatalError("查询未挂起") }
        waiting = nil
        if failing { pending.resume(throwing: SimulatedFailure.rpc) }
        else { pending.resume(returning: values) }
    }
}

@main enum FSKitReadinessRefreshTests {
    @MainActor static func main() async {
        let a = "ABCDEFAB-2222-4333-8444-555555555555", b = "ABCDEFAB-2222-4333-8444-666666666666"
        func volume(_ token: String, fsid: String) -> VolumeRecord {
            let path = PrivilegedMountConfiguration.namespace + "/501/\(token)/volume"
            let fs = MountedFileSystem(type:"blntfs",source:"/dev/disk99s1",mountPoint:path,identity:fsid,ownerID:0,isReadOnly:false)
            return VolumeRecord(info:["DeviceIdentifier":"disk99s1","ParentWholeDisk":"disk99","FilesystemType":"ntfs","MountPoint":path,"Internal":false,"TotalSize":4096,"WritableMedia":true],mediaRegistryID:9,wholeMediaRegistryID:8,mountedFileSystem:fs,writeReadinessRequired:true)!
        }
        let old = volume(a,fsid:"1:2"), new = volume(b,fsid:"3:4")
        let proof = PrivilegedMountResult(token:a,mountPoint:old.mountPoint!,deviceID:old.id,mediaRegistryID:9,wholeMediaRegistryID:8,fileSystemIdentity:"1:2",readOnly:false,backend:.fsKit,writeReady:true)
        var checks = 0
        func check(_ value: Bool, _ text: String) {
            guard value else { fputs("失败：\(text)\n",stderr); exit(1) }
            checks += 1
        }
        for mode in ["替换", "消失", "读取失败", "RPC失败", "未变化"] {
            let fixture = SuspendedReadiness(old)
            let refresh = Task {
                await DiskService.recheckingWriteReadiness([old],userID:501,
                    query:{ try await fixture.query() },reload:{ try await fixture.reload($0) })
            }
            await fixture.waitUntilQueryStarts()
            await fixture.replace(mode == "消失" ? nil : (mode == "未变化" ? old : new),failRead: mode == "读取失败")
            await fixture.finish([proof], failing: mode == "RPC失败")
            let result = await refresh.value
            let counts = await fixture.counts()
            check(counts.0 == 1 && counts.1 == 1,"\(mode)：一次RPC后重新读取一次实例")
            switch mode {
            case "消失", "读取失败":
                check(result.records.isEmpty && result.unreadableCount == 1,"\(mode)：撤掉旧记录并报告清单不完整")
            case "未变化":
                check(result.records.first?.access == .readWrite && result.unreadableCount == 0,"未变化且真证明才可以绿")
            default:
                check(result.records.first?.mountedFileSystem?.identity == "3:4","\(mode)：返回B实例，不能返回旧A")
                check(result.records.first?.access == .writeNotReady,"\(mode)：迟到A证明不能贴到B，且不能缓存true")
            }
        }
        checkDiagnostics(check)
        print("通过：\(checks)项异步实例重核与诊断导出回归；无系统枚举、XPC或挂载。")
    }

    @MainActor private static func checkDiagnostics(_ check: (Bool, String) -> Void) {
        func volume(deviceID: String, mediaID: UInt64, type: String, source: String? = nil) -> VolumeRecord {
            let path = "/Volumes/诊断隐私卷-\(mediaID)"
            let mount = MountedFileSystem(type: type, source: source ?? "/dev/\(deviceID)", mountPoint: path,
                identity: "隐私实例-\(mediaID)", ownerID: 0, isReadOnly: true)
            return VolumeRecord(info: [
                "DeviceIdentifier": deviceID, "ParentWholeDisk": "disk71", "FilesystemType": "ntfs",
                "MountPoint": path, "Internal": false, "TotalSize": 4096, "VolumeName": "隐私名称-\(mediaID)",
                "VolumeUUID": "隐私卷标识-\(mediaID)", "DeviceTreePath": "隐私设备路径-\(mediaID)"
            ], mediaRegistryID: mediaID, wholeMediaRegistryID: 2138611, mountedFileSystem: mount)!
        }
        let selected = volume(deviceID: "disk71s1", mediaID: 2138609, type: "ntfs")
        let other = volume(deviceID: "disk71s2", mediaID: 2138610, type: "私有驱动名称\n/Users/private")
        let snapshot = DiskSnapshot(records: [selected, other], unreadableCount: 0)
        let model = AppModel()
        model.apply(snapshot)
        model.selectedID = selected.id
        model.mountHelperStatus = "等待管理员在系统设置中批准"
        model.extensionDiagnostic = ExtensionDiagnostic(title: "扩展已启用", detail: "扩展私有详情", isEnabled: true)
        model.errorMessage = "自由错误文本 /Users/private"
        model.recordManualDiskFailure(.mountReadWrite, volume: selected,
            error: DiskOperationError(message: "卷错误原文 /Users/private", diagnostic: .systemExit(69)))
        let report = model.diagnosticReport
        check(report.contains("管理员服务：等待管理员在系统设置中批准"), "导出已知管理员服务状态")
        check(report.contains("实际挂载类型：ntfs") && report.contains("内核只读：是") &&
              report.contains(selected.mountOrigin.rawValue), "选中卷导出已核实的类型、只读和归属")
        check(report.contains("最近手动磁盘操作：读写挂载 · 失败 · 系统命令退出码 69"), "导出选中卷安全的子进程退出码")
        let privateValues = ["/Volumes/", "/Users/private", "自由错误文本", "扩展私有详情", "私有驱动名称",
            "卷错误原文", "隐私实例", "隐私名称", "隐私卷标识", "隐私设备路径", "disk71", "2138609", "2138610", "2138611"]
        check(privateValues.allSatisfy { !report.contains($0) }, "报告不含卷标识、路径、原始错误或内核实例")

        model.errorMessage = nil
        model.inventoryIsCurrent = false
        check(model.diagnosticReport.contains("已过期") && model.diagnosticReport.contains("读写挂载 · 失败"),
            "过期清单有明确标记，刷新界面错误后仍保留操作摘要")
        model.apply(snapshot)
        check(model.diagnosticReport.contains("读写挂载 · 失败"), "新快照保留同一介质失败摘要")
        model.selectedID = other.id
        check(model.diagnosticReport.contains("实际挂载类型：未识别") &&
              !model.diagnosticReport.contains("私有驱动名称") &&
              !model.diagnosticReport.contains("读写挂载 · 失败"), "未知类型脱敏且其他卷不继承失败")
        let replacement = volume(deviceID: selected.id, mediaID: 2138612, type: "ntfs", source: "/dev/disk72s1")
        model.apply(DiskSnapshot(records: [replacement], unreadableCount: 0))
        check(model.diagnosticReport.contains("内核只读：未核实") &&
              !model.diagnosticReport.contains("读写挂载 · 失败"), "来源不符不采信内核标志，相同 BSD 名的新介质不继承失败")
        model.recordManualDiskFailure(.mountReadWrite, volume: replacement,
            error: DiskOperationError(message: "私有超时原文", diagnostic: .helperTimeout))
        check(model.diagnosticReport.contains("读写挂载 · 结果待核实 · 管理员服务回包超时") &&
            !model.diagnosticReport.contains("私有超时原文"), "超时标记待核实，导出固定类别")
        model.recordManualDiskFailure(.mountReadWrite, volume: replacement,
            error: NSError(domain: "未知诊断域", code: 970021, userInfo: [NSLocalizedDescriptionKey: "私有错误原文"]))
        check(model.diagnosticReport.contains("读写挂载 · 失败\n") &&
            ["未知诊断域", "970021", "私有错误原文"].allSatisfy { !model.diagnosticReport.contains($0) },
            "未知 NSError 仅导出通用结果")
        model.recordManualDiskFailure(.unmount, volume: replacement,
            error: DiskOperationError(message: "刷新私有错误", diagnostic: .systemExit(31)), verifyingResult: true)
        check(model.diagnosticReport.contains("卸载此卷 · 结果待核实 · 系统命令退出码 31") &&
            !model.diagnosticReport.contains("刷新私有错误"), "已提交动作后读取失败只报告待核实")
    }
}
