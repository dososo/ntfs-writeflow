import SwiftUI

struct DiagnosticsView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        ScrollView {
            Form {
                Section("文件系统运行状态") {
                    LabeledContent("系统报告", value: model.extensionDiagnostic.title)
                    Text(model.extensionDiagnostic.detail).foregroundStyle(.secondary)
                }
                Section("当前验证范围") {
                    Label("磁盘列表来自本机系统", systemImage: "externaldrive")
                    Label("预览版：验证结果仅适用于报告中的版本与设备", systemImage: "info.circle")
                    Text("通用包包含 Intel 与 Apple Silicon，最低 macOS 13。15.4～26.3 的只读使用系统原生 NTFS，读写使用 FSKit；26.4 起两种模式均使用 FSKit。13～15.3 需要自行安装并批准 macFUSE。当前读写后端：\(StorageBackend.current.title)。旧系统与 Intel 硬件完整链、Windows 复读和异常断电仍待验收；重要数据请先备份。格式化和完整修复尚未提供。")
                        .foregroundStyle(.secondary)
                }
                Section("本地诊断") {
                    Text("报告保存在你选择的位置，包含应用和系统版本、扩展与管理员服务状态、磁盘统计，以及所选 NTFS 卷的挂载状态和最近手动操作摘要。报告省略卷名、路径、介质标识、账户、文件内容和系统原始错误。")
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("重新查询") { Task { await model.refresh() } }.disabled(model.isBusy)
                        Button("导出诊断…") { model.exportDiagnostics() }
                    }
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
    }
}

struct WorkbenchSettingsView: View {
    @ObservedObject var model: AppModel
    @AppStorage("showMenuBar") private var showMenuBar = true

    var body: some View {
        ScrollView {
            Form {
                Section("管理员挂载服务") {
                    LabeledContent("系统状态", value: model.mountHelperState.title)
                    Text("完全磁盘访问用于文件隐私授权。这里单独管理应用内读写挂载和安全弹出所需的管理员服务。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !model.mountHelperEnabled {
                        Text(model.mountHelperState.guidance).font(.caption).foregroundStyle(.secondary)
                    }
                    MountHelperSetupActions(model: model, showRemoval: true)
                    if let error = model.mountHelperConfigurationError ?? model.errorMessage {
                        Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                Section("显示") {
                    Toggle("在菜单栏显示", isOn: $showMenuBar)
                    Toggle("显示其他文件系统", isOn: $model.showOtherVolumes)
                }
                Section("插盘自动挂载") {
                    Toggle("自动管理已选定的 NTFS 盘", isOn: $model.autoEnabled)
                    Text("首次在磁盘详情选择自动只读或读写；之后新插入时自动处理。登录或解锁后先打开一次应用确认会话；之后关闭窗口继续工作，退出应用后停止。遇到其他驱动或身份不明会暂停。")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(model.autoStatus).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(model.automaticSessionStatus).font(.caption).foregroundStyle(.secondary)
                    Button("确认当前会话") { model.requestAutomaticForegroundConfirmation() }
                    Toggle("登录时启动", isOn: Binding(get: { model.loginEnabled }, set: { model.setLoginEnabled($0) }))
                    LabeledContent("登录项状态", value: model.loginStatus)
                }
                Section("刷新") {
                    Toggle("自动刷新磁盘状态", isOn: $model.automaticRefresh)
                    Text("磁盘插入、移除或状态变化后更新列表；不在无盘闲置时定时枚举。关闭后仍可手动刷新。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 560, height: 660)
        .onAppear { model.refreshMountHelperStatus(); model.refreshLoginStatus() }
    }
}

struct MountHelperSetupActions: View {
    @ObservedObject var model: AppModel
    var showRemoval = false

    var body: some View {
        HStack {
            switch model.mountHelperState {
            case .notRegistered:
                Button("配置管理员挂载服务") { model.registerMountHelper() }
            case .notFound:
                Button("重新配置管理员挂载服务") { model.registerMountHelper() }
            case .requiresApproval:
                Button("打开系统授权设置") { model.openMountHelperApproval() }
            case .enabled where showRemoval:
                Button("移除挂载服务") { Task { await model.unregisterMountHelper() } }
            default:
                EmptyView()
            }
            Button("刷新授权与磁盘") { Task { await model.refresh() } }
        }
        .disabled(model.isBusy)
    }
}

struct WorkbenchMenu: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Text("\(model.ntfsVolumes.count) 个 NTFS 卷")
        ForEach(Array(model.ntfsVolumes.prefix(8))) { volume in
            Menu("\(String(volume.name.prefix(18))) · \(volume.access.rawValue)") {
                Button("在 Finder 中打开") { Task { await model.openInFinder(volume) } }
                    .disabled(volume.mountPoint == nil)
                if volume.canOfferMount {
                    Button("只读挂载") { run(.mountReadOnly, volume: volume) { await model.mount(volume, readOnly: true) } }
                        .disabled(!AppCapabilities.directMountEnabled)
                    Button("读写挂载") { run(.mountReadWrite, volume: volume) { await model.mount(volume, readOnly: false) } }
                        .disabled(!AppCapabilities.directMountEnabled || volume.writableMedia != true)
                }
                if volume.canOfferUnmount {
                    Button("卸载此卷") { run(.unmount, volume: volume) { await model.unmount(volume) } }
                }
            }.disabled(model.isBusy || !model.inventoryIsCurrent)
        }
        Divider()
        Button("打开主窗口") {
            WorkbenchUICompatibility.open("main", model: model, using: openWindow)
            model.requestAutomaticForegroundConfirmation()
        }
        Button("刷新磁盘") { Task { await model.refresh() } }.disabled(model.isBusy)
        Button("诊断") {
            WorkbenchUICompatibility.open("diagnostics", model: model, using: openWindow)
        }
        if #available(macOS 15.0, *) {
            SettingsLink { Text(settingsTitle) }
        } else {
            Button(settingsTitle) { WorkbenchUICompatibility.showLegacySettings(model: model) }
        }
        Divider()
        Button("退出 NTFS 畅写") { NSApp.terminate(nil) }
    }

    private func run(_ action: AppModel.ManualDiskAction, volume: VolumeRecord, operation: @escaping () async -> Void) {
        if model.checkMountHelper(for: action, volume: volume) {
            Task { await operation() }
        } else {
            WorkbenchUICompatibility.open("main", model: model, using: openWindow)
        }
    }

    private var settingsTitle: String {
        model.ntfsVolumes.contains(where: model.shouldOfferMountHelperSetup)
            ? "设置管理员挂载服务…" : "设置…"
    }
}
