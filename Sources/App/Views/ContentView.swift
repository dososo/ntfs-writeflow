import AppKit
import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var ejectTarget: VolumeRecord?
    @State private var readWriteSwitchTarget: VolumeRecord?

    var body: some View {
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("磁盘").font(.largeTitle.bold())
                    Text("\(model.ntfsVolumes.count) 个 NTFS 卷").foregroundStyle(.secondary)
                }.padding(20)
                List(selection: $model.selectedID) {
                    ForEach(model.volumes) { volume in
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(volume.name).lineLimit(1)
                                Text(volume.access.rawValue).font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: volume.isInternal == true ? "internaldrive" : "externaldrive")
                        }
                        .tag(volume.id)
                        .padding(.vertical, 4)
                    }
                }
                .listStyle(.sidebar)
                Divider()
                Toggle("显示其他文件系统", isOn: $model.showOtherVolumes)
                    .toggleStyle(.checkbox).padding(16)
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 255, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let error = model.errorMessage ?? model.mountHelperActionMessage {
                    message(error, symbol: "exclamationmark.triangle", color: .orange)
                } else if let text = model.operationMessage {
                    if model.selectedVolume?.access == .writeNotReady {
                        message("上次操作：\(text) 当前选中卷的写入尚未就绪。", symbol: "exclamationmark.circle", color: .orange)
                    } else {
                        message(text, symbol: "checkmark.circle", color: .green)
                    }
                }
                if model.unreadableCount > 0 {
                    message("\(model.unreadableCount) 个设备状态暂时无法读取。", symbol: "info.circle", color: .secondary)
                }
                if let volume = model.selectedVolume {
                    if model.shouldOfferMountHelperSetup(for: volume) {
                        mountHelperNotice
                    }
                    VolumeDetailView(volume: volume, busy: model.isBusy, current: model.inventoryIsCurrent,
                        open: { Task { await model.openInFinder(volume) } },
                        eject: { if model.checkMountHelper(for: .eject, volume: volume) { ejectTarget = volume } },
                        mount: { readOnly in Task { await model.mount(volume, readOnly: readOnly) } },
                        unmount: { Task { await model.unmount(volume) } },
                        refresh: { Task { await model.refresh() } },
                        openDiskUtility: openDiskUtility,
                        switchToReadWrite: model.canSwitchToReadWrite(volume) ? { readWriteSwitchTarget = volume } : nil,
                        switchNeedsHelper: model.canPrepareReadWriteSwitch(volume) && !model.mountHelperEnabled,
                        autoMode: model.autoMode(for: volume),
                        canRememberAutoWrite: model.canRememberAutoWrite(volume),
                        autoStatus: model.autoStatus,
                        setAutoMode: { model.setAutoMode($0, volume: volume) })
                } else {
                    emptyState.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "wrench.and.screwdriver").foregroundStyle(.secondary)
                    Text("兼容预览版 · 验证范围见本版本说明")
                    Spacer()
                    Button("查看诊断") { WorkbenchUICompatibility.open("diagnostics", model: model, using: openWindow) }.buttonStyle(.link)
                }
                .font(.caption).foregroundStyle(.secondary).padding(14)
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                HStack(spacing: 10) {
                    if model.isBusy { ProgressView().controlSize(.small) }
                    if let date = model.lastRefresh {
                        Text("更新于 \(date.formatted(date: .omitted, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button { Task { await model.refresh() } } label: { Label("刷新", systemImage: "arrow.clockwise") }
                        .disabled(model.isBusy)
                }
            }
        }
        .confirmationDialog("弹出整块磁盘？", isPresented: Binding(
            get: { ejectTarget != nil }, set: { if !$0 { ejectTarget = nil } }), presenting: ejectTarget) { target in
                Button("弹出整盘") { Task { await model.eject(target) } }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("将弹出“\(target.name)”所在的整块磁盘及其所有分卷。请先保存正在编辑的文件。")
            }
        .alert("切换为畅写读写？", isPresented: Binding(
            get: { readWriteSwitchTarget != nil },
            set: { if !$0 { readWriteSwitchTarget = nil } }), presenting: readWriteSwitchTarget) { target in
                Button("切换") { Task { await model.switchToReadWrite(target) } }
                Button("取消", role: .cancel) {}
            } message: { target in
                Text("将先正常卸载“\(target.name)”，再尝试由 NTFS 畅写读写挂载。请先保存文件并关闭正在使用此卷的程序，保持硬盘连接。")
            }
    }

    private func openDiskUtility() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app", isDirectory: true)
        if !NSWorkspace.shared.open(url) {
            model.errorMessage = "未能打开磁盘工具。请通过聚焦搜索打开「磁盘工具」。"
        }
    }

    @ViewBuilder private var emptyState: some View {
        let title = model.showOtherVolumes ? "尚未发现可显示的卷" : "尚未发现 NTFS 磁盘"
        let detail = model.showOtherVolumes ? "连接磁盘后刷新，查看系统报告的卷状态。" : "连接 NTFS 格式的磁盘，或打开左下角选项查看其他文件系统。"
        if #available(macOS 14.0, *) {
            ContentUnavailableView {
                Label(title, systemImage: "externaldrive.badge.questionmark")
            } description: { Text(detail) } actions: {
                Button("刷新磁盘") { Task { await model.refresh() } }.disabled(model.isBusy)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 42)).foregroundStyle(.secondary)
                Text(title).font(.title2.bold())
                Text(detail).foregroundStyle(.secondary)
                Button("刷新磁盘") { Task { await model.refresh() } }.disabled(model.isBusy)
            }.multilineTextAlignment(.center).padding(28)
        }
    }

    private var mountHelperNotice: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text("管理员挂载服务 · \(model.mountHelperState.title)").fontWeight(.semibold)
                Text("这个步骤只需批准管理员挂载服务，完全磁盘访问属于文件隐私设置。")
                Text(model.mountHelperState.guidance)
                MountHelperSetupActions(model: model)
                if let error = model.mountHelperConfigurationError {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.callout).padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
    }

    private func message(_ text: String, symbol: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .font(.callout).padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.08))
    }
}
