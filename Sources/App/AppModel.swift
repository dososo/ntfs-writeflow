import AppKit
import Combine
import ServiceManagement

@MainActor final class AppModel: ObservableObject {
    enum ManualDiskAction: String {
        case mountReadOnly = "只读挂载"
        case mountReadWrite = "读写挂载"
        case switchToReadWrite = "切换为畅写读写"
        case unmount = "卸载此卷"
        case eject = "安全弹出整盘"
    }

    enum ManualDiskResult: String {
        case blocked = "前置条件不满足"
        case unconfirmed = "结果待核实"
        case succeeded = "已确认完成"
        case failed = "失败"
    }

    private var lastManualDiskResult: (volume: VolumeRecord, summary: String)?

    @Published var records: [VolumeRecord] = []
    @Published var selectedID: String? {
        didSet {
            if oldValue != selectedID {
                operationMessage = nil
                mountHelperActionMessage = nil
            }
        }
    }
    @Published var isRefreshing = false
    @Published var isOperating = false {
        didSet {
            if oldValue && !isOperating && !autoPending.isEmpty {
                Task { await drainAutomaticWork() }
            }
        }
    }
    @Published var inventoryIsCurrent = false
    @Published var lastRefresh: Date?
    @Published var unreadableCount = 0
    @Published var errorMessage: String?
    @Published var operationMessage: String?
    @Published var extensionDiagnostic = ExtensionDiagnostic.pending
    @Published var mountHelperState = MountHelperState.notQueried
    @Published private(set) var mountHelperConfigurationError: String?
    @Published private(set) var mountHelperActionMessage: String?
    private var lastMountHelperRegistration: String?
    var mountHelperEnabled: Bool { mountHelperState == .enabled }
    private let mountHelperRegistration: MountHelperRegistration
    @Published var showOtherVolumes = UserDefaults.standard.bool(forKey: "showOtherVolumes") {
        didSet { UserDefaults.standard.set(showOtherVolumes, forKey: "showOtherVolumes"); normalizeSelection() }
    }
    @Published var automaticRefresh = UserDefaults.standard.object(forKey: "automaticRefresh") as? Bool ?? true {
        didSet { UserDefaults.standard.set(automaticRefresh, forKey: "automaticRefresh") }
    }
    let disks = DiskService()
    let autoDefaults: UserDefaults
    let autoPolicyStore: AutoMountPolicyStore
    let autoCoordinator: AutoMountCoordinator
    var autoRuntime: AutoMountRuntime?
    var diskMonitor: DiskEventMonitor?
    var autoGenerations: [UInt64: UInt64] = [:]
    var autoNative: [UInt64: DiskEventSnapshot] = [:]
    var autoCanonical: [UInt64: AutoMountFingerprint] = [:]
    var autoPending: [UInt64: AutoMountCandidate] = [:]
    var generationCounter: UInt64 = 0
    var autoMonitorEpoch: UInt64 = 0
    var autoPolicyEpoch: UInt64 = 0
    var autoSuppressedMedia: Set<UInt64> = []
    var autoSuppressedWholeMedia: Set<UInt64> = []
    private var disappearedMediaIDs: Set<UInt64> = []
    var autoEnvironmentQueryID: UInt64 = 0
    var autoSessionMonitor: AutoMountSessionMonitor?
    var autoSessionMonitorEpoch: UInt64 = 0
    var autoSessionRevocationEpoch: UInt64 = 0
    var autoForegroundRequest: (epoch: UInt64, deadline: TimeInterval)?
    let verificationProcessID = UUID().uuidString
    var verificationRequestID: String?
    var verificationSequence = 0
    var verificationBinarySHA: String?
    @Published var autoIsOperating = false
    @Published var autoStatus = "自动挂载已关闭。"
    @Published var loginState = LoginLaunchState.pending
    var loginEnabled: Bool { loginState.isEnabled }
    var loginStatus: String { loginState.title }
    var loginRegistrationRequired = false
    @Published var autoEnvironment = AutoMountEnvironment(isClear: false, reason: "尚未核对驱动竞争状态。")
    @Published var autoSession = AutoMountSessionState()
    @Published var autoEnabled = false {
        didSet {
            autoEnvironmentQueryID &+= 1
            if oldValue != autoEnabled {
                autoPolicyEpoch &+= 1
                autoCoordinator.cancelPending()
                autoPending.removeAll()
                diskMonitor?.suppressCurrentlyObserved()
            }
            autoDefaults.set(autoEnabled, forKey: "writeflow.autoMount.enabled")
            if !autoEnabled { cancelAutomaticWork(); autoStatus = "自动挂载已关闭。" }
            Task { await refreshAutoEnvironment() }
        }
    }

    init(defaults: UserDefaults = .standard, autoMountRuntime: AutoMountRuntime? = nil,
         mountHelperRegistration: MountHelperRegistration? = nil) {
        self.mountHelperRegistration = mountHelperRegistration ?? .system
        autoDefaults = defaults
        autoRuntime = autoMountRuntime
        let store = AutoMountPolicyStore(defaults: defaults)
        autoPolicyStore = store
        autoCoordinator = AutoMountCoordinator(store: store)
        autoEnabled = defaults.bool(forKey: "writeflow.autoMount.enabled")
    }
    @Published private var isQueryingExtension = false
    @Published private var ejectedMedia = EjectedMediaSession()

    var volumes: [VolumeRecord] { VolumeRecord.visible(records.filter { !ejectedMedia.contains($0) }, includeOtherVolumes: showOtherVolumes) }
    var ntfsVolumes: [VolumeRecord] { VolumeRecord.visible(records.filter { !ejectedMedia.contains($0) }, includeOtherVolumes: false) }
    var selectedVolume: VolumeRecord? { volumes.first { $0.id == selectedID } }
    var isBusy: Bool { isRefreshing || isOperating || autoIsOperating }

    func refresh() async {
        guard !isBusy else { return }
        isRefreshing = true
        defer { isRefreshing = false; if !autoPending.isEmpty { Task { await drainAutomaticWork() } } }
        do {
            let snapshot = try await disks.snapshot()
            apply(snapshot)
            errorMessage = nil
        } catch {
            inventoryIsCurrent = false
            operationMessage = nil
            errorMessage = "刷新失败，正在显示上次读取的结果。\n\(error.localizedDescription)"
        }
        refreshMountHelperStatus()
        // 系统扩展诊断可能延迟；它不应锁住已经完成清单核对的弹出或服务操作。
        // 同时只保留一项诊断查询，避免自动刷新堆积系统请求。
        if !isQueryingExtension {
            isQueryingExtension = true
            let queryEpoch = autoMonitorEpoch
            Task { [weak self] in
                let diagnostic = await ExtensionDiagnostic.load()
                guard let self else { return }
                self.isQueryingExtension = false
                guard self.autoMonitorEpoch == queryEpoch else { return }
                self.extensionDiagnostic = diagnostic
                if !diagnostic.isEnabled { self.cancelAutomaticWork() }
                self.updateAutomaticApproval()
            }
        }
    }

    func refreshMountHelperStatus() {
        let previous = mountHelperState
        mountHelperState = mountHelperRegistration.status()
        if previous != mountHelperState {
            mountHelperConfigurationError = nil
            mountHelperActionMessage = nil
        }
        if previous == .enabled && !mountHelperEnabled { cancelAutomaticWork() }
        updateAutomaticApproval()
    }

    func registerMountHelper() {
        guard !isBusy else { return }
        refreshMountHelperStatus()
        guard mountHelperState.canRequestRegistration else { return }
        let before = mountHelperState
        mountHelperConfigurationError = nil
        var failure: Error?
        do { try mountHelperRegistration.register() }
        catch { failure = error }
        refreshMountHelperStatus()
        // 登记可以先发生，而系统批准尚未完成。直接跟随系统的最新状态。
        let transition = "\(before.title) → \(mountHelperState.title)"
        if mountHelperState == .requiresApproval || mountHelperEnabled {
            lastMountHelperRegistration = "系统已确认登记（\(transition)）"
        } else if failure is MountHelperRegistration.Failure {
            mountHelperConfigurationError = "当前应用的挂载助手缺失、配置不完整或签名无效。请重新下载官方版本，替换「应用程序」中的副本后重试。"
            lastMountHelperRegistration = "包内服务校验未通过，未提交系统登记（\(transition)）"
        } else {
            mountHelperConfigurationError = "系统尚未确认登记。请刷新授权与磁盘。若状态持续不变，请导出诊断。"
            var detail = ""
            if let failure = failure as NSError? {
                let systemDomain = failure.domain == NSPOSIXErrorDomain || failure.domain == NSOSStatusErrorDomain
                    || failure.domain == "SMAppServiceErrorDomain" || failure.domain == "BTMErrorDomain"
                detail = systemDomain ? " · \(failure.domain) \(failure.code)" : " · 系统调用返回错误"
                mountHelperConfigurationError = "系统尚未确认登记，并返回错误。请刷新授权与磁盘。若状态持续不变，请导出诊断。"
            }
            lastMountHelperRegistration = "登记未确认（\(transition)）\(detail)"
        }
    }

    func openMountHelperApproval() {
        refreshMountHelperStatus()
        guard mountHelperState == .requiresApproval else { return }
        SMAppService.openSystemSettingsLoginItems()
    }

    func shouldOfferMountHelperSetup(for volume: VolumeRecord) -> Bool {
        guard !mountHelperEnabled else { return false }
        return volume.canOfferEject
            || (volume.canOfferMount && (volume.writableMedia == true || DiskService.mountNeedsHelper(readOnly: true)))
            || Self.usesManagedUnmount(volume)
            || canPrepareReadWriteSwitch(volume)
    }

    private static func usesManagedUnmount(_ volume: VolumeRecord) -> Bool {
        guard volume.canOfferUnmount, let mount = volume.verifiedMount, mount.ownerID == 0 else { return false }
        return PrivilegedMountConfiguration.token(mountPoint: mount.mountPoint, userID: geteuid()) != nil
    }

    func checkMountHelper(for action: ManualDiskAction, volume: VolumeRecord) -> Bool {
        mountHelperActionMessage = nil
        switch action {
        case .mountReadOnly where !DiskService.mountNeedsHelper(readOnly: true): return true
        case .unmount where !Self.usesManagedUnmount(volume): return true
        default: break
        }
        refreshMountHelperStatus()
        guard mountHelperEnabled else {
            selectedID = volume.id
            operationMessage = nil
            errorMessage = nil
            mountHelperActionMessage = "\(action.rawValue)未执行。\(mountHelperState.title)，请按管理员挂载服务提示继续。"
            // 此处尚未交接磁盘操作，保留当前清单。批准后可重新选择操作。
            recordManualDiskResult(action, volume: volume, result: .blocked, diagnostic: .helperUnavailable(mountHelperState))
            return false
        }
        return true
    }

    func unregisterMountHelper() async {
        guard !isBusy else { return }
        cancelAutomaticWork()
        isOperating = true
        defer { isOperating = false; refreshMountHelperStatus() }
        do {
            let snapshot = try await disks.snapshot()
            guard snapshot.unreadableCount == 0,
                  !snapshot.records.contains(where: { $0.mountPoint?.hasPrefix(PrivilegedMountConfiguration.namespace + "/") == true }) else {
                throw DiskOperationError(message: "请先正常卸载所有受管理员服务管理的卷，再移除服务。")
            }
            try await SMAppService.daemon(plistName: PrivilegedMountConfiguration.daemonPlistName).unregister()
            errorMessage = nil
        } catch { errorMessage = "挂载服务尚未移除：\(error.localizedDescription)" }
    }

    func openInFinder(_ volume: VolumeRecord) async {
        guard !isBusy, inventoryIsCurrent else { return }
        isOperating = true
        defer { isOperating = false }
        do {
            guard let current = try await disks.record(volume.id),
                  volume.matchesMediaIdentity(of: current), volume.verifiedMount != nil,
                  volume.verifiedMount == current.verifiedMount,
                  let path = current.mountPoint else {
                throw DiskOperationError(message: "磁盘状态已变化，请刷新后重试。")
            }
            guard NSWorkspace.shared.open(URL(fileURLWithPath: path)) else {
                throw DiskOperationError(message: "无法在 Finder 中打开此卷。")
            }
        } catch { errorMessage = error.localizedDescription }
    }

    func eject(_ volume: VolumeRecord) async {
        recordSessionVerification("请求弹出")
        guard !isBusy, inventoryIsCurrent, volume.canOfferEject, checkMountHelper(for: .eject, volume: volume) else { return }
        guard autoCoordinator.beginManualOperation() else { return }
        suppressAutomatic(for: volume)
        defer { autoCoordinator.endManualOperation(); Task { await drainAutomaticWork() } }
        isOperating = true
        operationMessage = nil
        defer { isOperating = false }
        var verifyingResult = false
        do {
            let receipt = try await disks.eject(volume)
            verifyingResult = true
            let snapshot = try await disks.snapshot()
            apply(snapshot)
            if let reason = EjectVerification.unconfirmedReason(expected: volume, records: snapshot.records,
                                                               unreadableCount: snapshot.unreadableCount, receipt: receipt) {
                throw DiskOperationError(message: reason)
            }
            ejectedMedia.remember(receipt)
            normalizeSelection()
            operationMessage = receipt.message
            errorMessage = nil
            recordManualDiskResult(.eject, volume: volume, result: .succeeded)
        } catch {
            inventoryIsCurrent = false
            errorMessage = error is CancellationError ? "操作已取消，请刷新确认当前磁盘状态。" : error.localizedDescription
            recordManualDiskFailure(.eject, volume: volume, error: error, verifyingResult: verifyingResult)
        }
    }

    func mount(_ volume: VolumeRecord, readOnly: Bool) async {
        recordSessionVerification("请求挂载")
        guard !isBusy, inventoryIsCurrent, !ejectedMedia.contains(volume) else { return }
        let action: ManualDiskAction = readOnly ? .mountReadOnly : .mountReadWrite
        guard extensionDiagnostic.canAttemptManualMount else {
            errorMessage = StorageBackend.current == .macFUSE ? extensionDiagnostic.detail : "请先在系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展中启用 NTFSFileSystem。"
            recordManualDiskResult(action, volume: volume, result: .blocked)
            return
        }
        guard checkMountHelper(for: action, volume: volume) else { return }
        guard autoCoordinator.beginManualOperation() else { return }
        suppressAutomatic(for: volume)
        defer { autoCoordinator.endManualOperation(); Task { await drainAutomaticWork() } }
        isOperating = true
        operationMessage = nil
        defer { isOperating = false }
        var verifyingResult = false
        do {
            let instance = try await disks.mount(volume, readOnly: readOnly)
            verifyingResult = true
            apply(try await disks.snapshot())
            let expectedAccess: VolumeAccess = readOnly ? .readOnly : .readWrite
            guard records.contains(where: { volume.matchesMediaIdentity(of: $0) && $0.verifiedMount == instance
                && $0.access == expectedAccess }) else {
                throw DiskOperationError(message: "未确认此卷仍以请求的模式挂载。请刷新核对当前状态。",
                    diagnostic: .mountVerification)
            }
            operationMessage = readOnly ? "已由 NTFS 畅写以只读方式挂载。" : "已由 NTFS 畅写以读写方式挂载。"
            errorMessage = nil
            recordManualDiskResult(action, volume: volume, result: .succeeded)
        } catch {
            inventoryIsCurrent = false
            errorMessage = error.localizedDescription
            recordManualDiskFailure(action, volume: volume, error: error, verifyingResult: verifyingResult)
        }
    }

    func unmount(_ volume: VolumeRecord) async {
        recordSessionVerification("请求卸载")
        guard !isBusy, inventoryIsCurrent, volume.canOfferUnmount,
              checkMountHelper(for: .unmount, volume: volume) else { return }
        guard autoCoordinator.beginManualOperation() else { return }
        suppressAutomatic(for: volume)
        defer { autoCoordinator.endManualOperation(); Task { await drainAutomaticWork() } }
        isOperating = true
        operationMessage = nil
        defer { isOperating = false }
        var verifyingResult = false
        do {
            try await disks.unmount(volume)
            verifyingResult = true
            apply(try await disks.snapshot())
            operationMessage = "卷已卸载，整盘仍连接。需要断开设备时，请点击“安全弹出整盘”。"
            errorMessage = nil
            recordManualDiskResult(.unmount, volume: volume, result: .succeeded)
        } catch {
            inventoryIsCurrent = false
            errorMessage = error.localizedDescription
            recordManualDiskFailure(.unmount, volume: volume, error: error, verifyingResult: verifyingResult)
        }
    }

    func recordManualDiskFailure(_ action: ManualDiskAction, volume: VolumeRecord, error: Error,
                                 verifyingResult: Bool = false) {
        let diagnostic = (error as? DiskOperationError)?.diagnostic
        switch diagnostic {
        case .helperUnavailable, .helperConnection, .helperInterrupted, .helperCall, .helperTimeout, .helperInvalidReply:
            refreshMountHelperStatus()
        default: break
        }
        let unconfirmed = verifyingResult || error is CancellationError || diagnostic?.needsStateVerification == true
        recordManualDiskResult(action, volume: volume, result: unconfirmed ? .unconfirmed : .failed, diagnostic: diagnostic)
    }

    func recordManualDiskResult(_ action: ManualDiskAction, volume: VolumeRecord, result: ManualDiskResult,
                                diagnostic: DiskOperationError.Diagnostic? = nil) {
        guard volume.isNTFS, volume.mediaRegistryID != nil, volume.wholeMediaRegistryID != nil else { return }
        let summary = "\(action.rawValue) · \(result.rawValue)"
        lastManualDiskResult = (volume, diagnostic.map { "\(summary) · \($0.summary)" } ?? summary)
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.title = "导出本地诊断"
        panel.nameFieldStringValue = "NTFS畅写-诊断.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try diagnosticReport.write(to: url, atomically: true, encoding: .utf8) }
        catch { errorMessage = "诊断保存失败：\(error.localizedDescription)" }
    }

    var diagnosticReport: String {
        """
        NTFS 畅写 · NTFS WriteFlow
        版本：\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知")（\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知")）预览版
        读写引擎：NTFS-3G（\(StorageBackend.current.title)）
        只读路由：15.4～26.3 使用系统原生 NTFS，其余系统按本版发布说明选择后端
        生成时间：\(Date().formatted())
        系统：\(ProcessInfo.processInfo.operatingSystemVersionString)
        扩展状态：\(extensionDiagnostic.title)
        可手动尝试挂载：\(extensionDiagnostic.canAttemptManualMount ? "是" : "否")
        管理员服务：\(mountHelperState.title)
        最近管理员服务配置：\(lastMountHelperRegistration ?? "本次运行尚未配置")
        可见文件系统卷数：\(records.filter(\.isVolume).count)
        NTFS 卷数：\(ntfsVolumes.count)
        无法读取的设备数：\(unreadableCount)
        状态是否为本次有效读取：\(inventoryIsCurrent ? "是" : "否（清单已过期或尚未取得）")
        \(selectedNTFSDiagnostic)
        验证范围：以本版本发布说明为准；历史测试不代表本次运行已验收
        说明：报告仅提供状态摘要，省略卷名、路径、介质标识和系统原始错误文本。
        """
    }

    private var selectedNTFSDiagnostic: String {
        guard let volume = selectedVolume else { return "所选 NTFS 卷：未选择" }
        let mediaStatus = volume.writableMedia.map { $0 ? "是" : "否" } ?? "未核实"
        guard volume.isNTFS else {
            guard volume.verifiedMount?.type.lowercased() == "exfat" else { return "所选 NTFS 卷：未选择" }
            return "实际挂载类型：exfat\n介质可写：\(mediaStatus)\n访问状态：\(volume.access.rawValue)"
        }
        let mount = volume.verifiedMount
        let type: String
        if let actual = mount?.type.lowercased() {
            let knownTypes = ["ntfs", "blntfs", "ufsd_ntfs", "tuxera_ntfs", "macfuse", "osxfuse", "fusefs"]
            type = knownTypes.contains(actual) ? actual : "未识别"
        } else {
            type = volume.mountOrigin == .unmounted ? "未挂载" : "未核实"
        }
        let kernelReadOnly = mount.map { $0.isReadOnly ? "是" : "否" } ??
            (volume.mountOrigin == .unmounted ? "不适用" : "未核实")
        let operation: String
        if let lastManualDiskResult, lastManualDiskResult.volume.matchesMediaIdentity(of: volume) {
            operation = lastManualDiskResult.summary
        } else {
            operation = "暂无此卷的记录"
        }
        return """
        所选 NTFS 卷的挂载来源：\(volume.mountOrigin.rawValue)
        实际挂载类型：\(type)
        内核只读：\(kernelReadOnly)
        介质可写：\(mediaStatus)
        访问状态：\(volume.access.rawValue)
        最近手动磁盘操作：\(operation)
        """
    }

    func recordDisappearance(mediaID: UInt64) {
        // IORegistry身份在本次系统启动期间唯一；旧快照不能使已消失身份复活。
        disappearedMediaIDs.insert(mediaID)
        guard automaticRefresh else { return }
        records = records.filter { !isDisappeared($0) }
        normalizeSelection()
    }

    private func isDisappeared(_ record: VolumeRecord) -> Bool {
        (record.mediaRegistryID.map { disappearedMediaIDs.contains($0) } ?? false)
            || (record.wholeMediaRegistryID.map { disappearedMediaIDs.contains($0) } ?? false)
    }

    func apply(_ snapshot: DiskSnapshot) {
        let current = snapshot.records.filter { !isDisappeared($0) }
        let revoked = ejectedMedia.reconcile(records: current, unreadableCount: snapshot.unreadableCount)
        let lostWriteReadiness = selectedVolume?.access == .readWrite
            && current.contains { $0.id == selectedID && $0.access == .writeNotReady }
        if revoked || lostWriteReadiness || snapshot.unreadableCount > 0 { operationMessage = nil }
        records = current
        unreadableCount = snapshot.unreadableCount
        inventoryIsCurrent = true
        lastRefresh = Date()
        normalizeSelection()
    }

    private func normalizeSelection() {
        if !volumes.contains(where: { $0.id == selectedID }) { selectedID = volumes.first?.id }
    }
}
