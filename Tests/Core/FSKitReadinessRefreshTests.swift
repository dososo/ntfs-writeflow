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
        var denied = proof
        denied.writeReady = false
        denied.rootOpenError = EPERM
        let pending = denied
        let ready = await DiskService.recheckingWriteReadiness([old], userID: 501,
            query: { [pending] }, reload: { _ in old }, check: { request, mount, preparing in
                precondition(!preparing && request.rootOpenError == EPERM && mount == old.verifiedMount)
                return proof
            })
        check(ready.records.first?.access == .readWrite, "后台打不开根目录时，刷新可用前台句柄只查状态")
        let replaced = await DiskService.recheckingWriteReadiness([old], userID: 501,
            query: { [pending] }, reload: { _ in new }, check: { _, _, _ in proof })
        check(replaced.records.first?.access == .writeNotReady, "前台查询期间重挂不沿用旧回执")
        let failed = await DiskService.recheckingWriteReadiness([old], userID: 501,
            query: { [pending] }, reload: { _ in old }, check: { _, _, _ in throw SimulatedFailure.rpc })
        check(failed.records.first?.access == .writeNotReady && failed.records.first?.canOfferUnmount == true,
            "前台查询失败仍允许正常卸载")
        var unready = proof
        unready.writeReady = false
        for values in [[unready], [pending, pending], [pending, proof]] {
            let rejected = await DiskService.recheckingWriteReadiness([old], userID: 501,
                query: { values }, reload: { _ in old }, check: { _, _, _ in fatalError("不能重复触发或接受冲突回执") })
            check(rejected.records.first?.access == .writeNotReady, "无打开错误或存在冲突不得尝试恢复")
        }
        do {
            let result = try await DiskService.checkWithClientHandle(pending, volume: old, userID: 501, preparing: true) {
                _, mount, preparing in
                precondition(preparing && mount == old.verifiedMount)
                return proof
            }
            check(result.writeReady == true, "首次挂载可由前台句柄完成写入准备")
        } catch { check(false, "前台准备失败") }
        for (volume, uid) in [(new, UInt32(501)), (old, UInt32(502))] {
            do {
                _ = try await DiskService.checkWithClientHandle(pending, volume: volume, userID: uid, preparing: true) {
                    _, _, _ in fatalError("错卷或错用户不应打开句柄")
                }
                check(false, "错卷或错用户未拒绝")
            } catch { check(true, "打开前拒绝身份变化") }
        }
        do {
            _ = try await DiskService.checkWithClientHandle(pending, volume: old, userID: 501, preparing: true) {
                _, _, _ in pending
            }
            check(false, "未就绪响应不应通过")
        } catch { check(true, "前台也打不开时不得循环") }
        checkDiagnostics(check)
        await checkMountHelperApproval(check)
        print("通过：\(checks)项异步实例重核、诊断与管理员服务回归；无系统枚举、XPC或挂载。")
    }

    @MainActor private static func checkMountHelperApproval(_ check: (Bool, String) -> Void) async {
        check(MountHelperState(.notRegistered) == .notRegistered && MountHelperState(.requiresApproval) == .requiresApproval
            && MountHelperState(.enabled) == .enabled && MountHelperState(.notFound) == .notFound, "准确映射 Apple 服务状态")
        let knownStates: [MountHelperState] = [.notRegistered, .requiresApproval, .notFound, .unknown, .notQueried]
        check((knownStates + [.enabled]).filter(\.canRequestRegistration) == [.notRegistered, .notFound],
            "只有尚未配置和未找到状态允许用户登记")
        for state in knownStates {
            do {
                try PrivilegedMountClient.requireEnabled(state)
                check(false, "未批准的状态不可提交服务请求")
            } catch let error as DiskOperationError {
                if case .helperUnavailable(let reported) = error.diagnostic {
                    check(reported == state && error.message.contains(state.guidance), "底层报告实际服务状态及可采取的动作")
                } else { check(false, "分类错误") }
            } catch { check(false, "意外错误") }
        }
        check((try? PrivilegedMountClient.requireEnabled(.enabled)) != nil, "已授权通过状态校验")
        for (major, minor, readOnly, expected) in [(13, 0, true, true), (15, 4, true, true), (15, 4, false, true),
                  (26, 3, true, true), (26, 4, true, false), (26, 4, false, true), (27, 2, true, false)] {
            let os = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
            check(DiskService.mountNeedsHelper(readOnly: readOnly, on: os) == expected,
                "当前挂载前置判断和底层路由一致")
        }

        var authorization = MountHelperState.notRegistered
        var afterRegistration = MountHelperState.requiresApproval
        var registrationError: Error? = SimulatedFailure.rpc
        var count = 0
        let service = MountHelperRegistration(status: { authorization }, register: {
            count += 1
            authorization = afterRegistration
            if let registrationError { throw registrationError }
        })
        let runtime = AutoMountRuntime(record: { _ in fatalError("前置测试不可读取磁盘") },
            mount: { _, _ in fatalError("前置测试不可挂载") },
            environment: { AutoMountEnvironment(isClear: true, reason: "模拟") },
            sessionAllowed: { true }, loginState: { .notRegistered })
        let model = AppModel(defaults: UserDefaults(suiteName: "writeflow.helper.\(UUID().uuidString)")!,
                             autoMountRuntime: runtime, mountHelperRegistration: service)
        let deviceID = "disk99s1"
        let info: [String: Any] = ["DeviceIdentifier": deviceID, "ParentWholeDisk": "disk99", "FilesystemType": "ntfs",
            "Internal": false, "Ejectable": true, "TotalSize": 4096, "WritableMedia": true]
        let volume = VolumeRecord(info: info, mediaRegistryID: 9, wholeMediaRegistryID: 8)!
        model.apply(DiskSnapshot(records: [volume], unreadableCount: 0))
        model.extensionDiagnostic = ExtensionDiagnostic(title: "扩展已启用", detail: "", isEnabled: true)
        model.refreshMountHelperStatus()
        check(model.shouldOfferMountHelperSetup(for: volume), "有效外置卷上直接提供管理员服务入口")
        check(volume.canOfferEject && volume.canOfferMount, "测试卷满足实际挂载和弹出入口")
        await model.mount(volume, readOnly: false)
        check(model.inventoryIsCurrent && model.records == [volume] && model.mountHelperActionMessage?.contains("读写挂载") == true
            && model.diagnosticReport.contains("读写挂载 · 前置条件不满足 · 管理员挂载服务 · 尚未配置"),
            "前置拒绝保留清单并导出明确的登记状态")
        await model.eject(volume)
        check(model.inventoryIsCurrent && !model.isBusy
            && model.diagnosticReport.contains("安全弹出整盘 · 前置条件不满足"), "弹出前拒绝并保留清单")
        check(count == 0, "尝试磁盘操作或刷新时从不自动登记")
        model.registerMountHelper()
        check(count == 1 && model.mountHelperState == .requiresApproval && model.mountHelperConfigurationError == nil,
            "系统已登记并待批准时忽略登记返回错误")
        model.registerMountHelper()
        check(count == 1 && model.mountHelperState == .requiresApproval, "待批准时不会重复登记")
        authorization = .enabled
        model.refreshMountHelperStatus()
        check(model.checkMountHelper(for: .mountReadWrite, volume: volume) && model.inventoryIsCurrent
            && !model.shouldOfferMountHelperSetup(for: volume) && count == 1, "批准后无需再次登记或使正常清单过期")
        model.recordManualDiskFailure(.mountReadWrite, volume: volume,
            error: DiskOperationError(message: "连接已关闭", diagnostic: .helperConnection))
        check(model.mountHelperEnabled && model.diagnosticReport.contains("结果待核实 · 管理员服务连接不可用"),
            "系统已批准时连接失败沿用独立诊断")
        authorization = .requiresApproval
        model.recordManualDiskFailure(.eject, volume: volume,
            error: DiskOperationError(message: "连接已关闭", diagnostic: .helperConnection))
        check(model.mountHelperState == .requiresApproval
            && model.diagnosticReport.contains("结果待核实 · 管理员服务连接不可用"),
            "连接错误重新查询已撤回的授权，保留实际错误类别")
        check(!model.checkMountHelper(for: .eject, volume: volume), "实际请求前重查授权撤回")
        authorization = .notRegistered
        afterRegistration = .notRegistered
        model.registerMountHelper()
        check(count == 2 && model.mountHelperConfigurationError != nil, "登记确实失败时显示反馈")
        authorization = .notFound
        afterRegistration = .notFound
        registrationError = nil
        model.refreshMountHelperStatus()
        await model.mount(volume, readOnly: false)
        check(count == 2 && model.inventoryIsCurrent && model.records == [volume] && !model.isBusy
            && model.mountHelperActionMessage?.contains("系统未找到挂载服务") == true
            && model.diagnosticReport.contains("读写挂载 · 前置条件不满足 · 管理员挂载服务 · 系统未找到挂载服务"),
            "未找到时读写明确提示且不触发登记或磁盘操作")
        model.selectedID = "disk98s1"
        check(!model.checkMountHelper(for: .mountReadWrite, volume: volume) && model.selectedID == volume.id
            && model.mountHelperActionMessage != nil, "菜单前置拦截后选中目标且保留本次提示")
        if !DiskService.mountNeedsHelper(readOnly: true) {
            check(model.checkMountHelper(for: .mountReadOnly, volume: volume) && model.mountHelperActionMessage == nil,
                "可直接继续的只读操作清理上次读写拦截提示")
        }
        _ = model.checkMountHelper(for: .mountReadWrite, volume: volume)
        model.registerMountHelper()
        check(count == 3 && model.mountHelperConfigurationError?.contains("尚未确认登记") == true
            && model.mountHelperState.guidance.contains("应用程序"), "显式重试且系统未确认时仍有反馈")
        model.refreshMountHelperStatus()
        check(model.mountHelperConfigurationError?.contains("尚未确认登记") == true, "相同状态刷新保留反馈")

        registrationError = NSError(domain: "私人错误域", code: 108,
            userInfo: [NSLocalizedDescriptionKey: "系统原始错误含 /Users/private"])
        model.registerMountHelper()
        check(count == 4 && model.mountHelperConfigurationError != nil
            && model.diagnosticReport.contains("登记未确认")
            && !model.diagnosticReport.contains("私人错误域") && !model.diagnosticReport.contains("/Users/private"),
            "登记异常不导出原始错误")
        afterRegistration = .requiresApproval
        model.registerMountHelper()
        check(count == 5 && model.mountHelperState == .requiresApproval && model.mountHelperConfigurationError == nil
            && model.mountHelperActionMessage == nil, "未找到时重试可进入系统审批，清除旧的拦截提示")
        authorization = .unknown
        model.registerMountHelper()
        check(count == 5 && model.mountHelperState.guidance.contains("诊断"), "无法确认状态时提供诊断而非登记")

        authorization = .notFound
        afterRegistration = .enabled
        registrationError = nil
        model.registerMountHelper()
        model.registerMountHelper()
        check(count == 6 && model.mountHelperEnabled && model.mountHelperConfigurationError == nil
            && model.records == [volume], "重试可直接获准，已授权不重复登记或重放挂载")

        authorization = .notFound
        afterRegistration = .notFound
        registrationError = MountHelperRegistration.Failure.incompleteBundle
        model.registerMountHelper()
        check(model.mountHelperConfigurationError?.contains("重新下载官方版本") == true
            && model.diagnosticReport.contains("未提交系统登记"),
            "包内校验失败给出重新安装建议")
        registrationError = NSError(domain: NSPOSIXErrorDomain, code: 3,
            userInfo: [NSLocalizedDescriptionKey: "系统原始错误含 /Users/private"])
        model.registerMountHelper()
        check(model.diagnosticReport.contains("NSPOSIXErrorDomain 3")
            && !model.diagnosticReport.contains("/Users/private"), "报告保留已知系统错误域和数字错误码")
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
        let runtime = AutoMountRuntime(record: { _ in nil }, mount: { _, _ in },
            environment: { AutoMountEnvironment(isClear: true, reason: "模拟") },
            sessionAllowed: { true }, loginState: { .notRegistered })
        let service = MountHelperRegistration(status: { .requiresApproval }, register: { fatalError("诊断不可登记服务") })
        let model = AppModel(autoMountRuntime: runtime, mountHelperRegistration: service)
        model.apply(snapshot)
        model.selectedID = selected.id
        model.mountHelperState = .requiresApproval
        model.extensionDiagnostic = ExtensionDiagnostic(title: "扩展已启用", detail: "扩展私有详情", isEnabled: true)
        model.errorMessage = "自由错误文本 /Users/private"
        model.recordManualDiskFailure(.mountReadWrite, volume: selected,
            error: DiskOperationError(message: "卷错误原文 /Users/private", diagnostic: .systemExit(69)))
        let report = model.diagnosticReport
        check(report.contains("管理员服务：等待管理员在系统设置中批准"), "导出已知管理员服务状态")
        check(report.contains("实际挂载类型：ntfs") && report.contains("内核只读：是") &&
              report.contains(selected.mountOrigin.rawValue), "选中卷导出已核实的类型、只读和归属")
        check(report.contains("介质可写：未核实") && report.contains("访问状态：只读"), "诊断分开报告介质和卷访问状态")
        check(report.contains("最近手动磁盘操作：读写挂载 · 失败 · 系统命令退出码 69"), "导出选中卷安全的子进程退出码")
        let privateValues = ["/Volumes/", "/Users/private", "自由错误文本", "扩展私有详情", "私有驱动名称",
            "卷错误原文", "隐私实例", "隐私名称", "隐私卷标识", "隐私设备路径", "disk71", "2138609", "2138610", "2138611"]
        check(privateValues.allSatisfy { !report.contains($0) }, "报告不含卷标识、路径、原始错误或内核实例")

        model.recordManualDiskFailure(.switchToReadWrite, volume: selected, error: DiskOperationError(
            message: "/Volumes/私有现场", diagnostic: .nativeUnmount(EPERM)), verifyingResult: true)
        check(model.diagnosticReport.contains("原生只读卷卸载失败（服务 1，应用 1）") &&
              !model.diagnosticReport.contains("/Volumes/"), "原生卸载失败保留阶段及双端错误码，省略路径")
        model.recordManualDiskFailure(.mountReadWrite, volume: selected, error: DiskOperationError(
            message: "挂载根私有路径", diagnostic: .writeRootOpen(EPERM, EACCES)))
        check(model.diagnosticReport.contains("服务 1，应用 13") && !model.diagnosticReport.contains("挂载根私有路径"),
              "根目录打开失败仅保留两侧错误码")
        model.recordManualDiskFailure(.mountReadWrite, volume: selected,
            error: DiskOperationError(message: "卷错误原文", diagnostic: .systemExit(69)))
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
