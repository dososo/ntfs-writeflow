import SwiftUI

struct VolumeDetailView: View {
    let volume: VolumeRecord
    let busy: Bool
    let current: Bool
    let open: () -> Void
    let eject: () -> Void
    let mount: (Bool) -> Void
    let unmount: () -> Void
    let refresh: () -> Void
    let openDiskUtility: () -> Void
    let switchToReadWrite: (() -> Void)?
    let switchNeedsHelper: Bool
    let autoMode: AutoMountMode
    let canRememberAutoWrite: Bool
    let autoStatus: String
    let setAutoMode: (AutoMountMode) -> Void

    private var stateColor: Color {
        switch volume.access {
        case .readWrite: .green
        case .readOnly: .orange
        case .writeNotReady: .orange
        case .unmounted, .unknown: .secondary
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                HStack(spacing: 18) {
                    Image(systemName: volume.isInternal == true ? "internaldrive" : "externaldrive")
                        .font(.system(size: 48, weight: .light)).foregroundStyle(.tint)
                        .frame(width: 76, height: 76)
                        .background(.tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 18))
                    VStack(alignment: .leading, spacing: 8) {
                        Text(volume.name).font(.system(size: 30, weight: .semibold)).textSelection(.enabled)
                        Label(volume.access.rawValue, systemImage: volume.access == .readWrite ? "checkmark.circle.fill" : "circle.fill")
                            .font(.callout.weight(.medium)).foregroundStyle(stateColor)
                    }
                    Spacer()
                }
                if volume.access == .writeNotReady {
                    Label("系统已挂载，但尚未确认扩展内部写入已就绪。可刷新核验或正常卸载；不要按可写卷使用。", systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.orange)
                }
                if volume.isNTFS {
                    Label("预览版：重要数据请先备份。Windows 休眠、快速启动或磁盘异常可能影响安全读写；请先在 Windows 中正常关闭并检查磁盘。", systemImage: "exclamationmark.shield")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Button(action: open) { Label("在 Finder 中打开", systemImage: "folder") }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !current || volume.mediaRegistryID == nil || volume.verifiedMount == nil)
                    Button(action: eject) { Label("安全弹出整盘", systemImage: "eject") }
                        .disabled(!AppCapabilities.directEjectEnabled || busy || !current || !volume.canOfferEject)
                }
                if current && volume.isNTFS && volume.isInternal == false && volume.writableMedia != true
                    && (volume.mountPoint == nil || volume.isMountedByWriteFlow) {
                    mountHint(mediaWriteHint)
                }
                if volume.mountPoint == nil && volume.isNTFS {
                    HStack(spacing: 10) {
                        Button("只读挂载") { mount(true) }
                            .disabled(!AppCapabilities.directMountEnabled || busy || !current || !volume.canOfferMount)
                        Button("读写挂载") { mount(false) }
                            .disabled(!AppCapabilities.directMountEnabled || busy || !current || !volume.canOfferMount || volume.writableMedia != true)
                    }
                    if !AppCapabilities.directMountEnabled {
                        Text("挂载入口正在完成介质身份验证，尚未开放。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else if volume.isMountedByWriteFlow {
                    if current && volume.access == .readOnly && volume.writableMedia == true && volume.canOfferUnmount {
                        mountHint("畅写当前以只读方式挂载此卷。启用管理员服务不会自动改为读写。请保存文件、关闭占用此卷的程序，选择「卸载此卷」，保持连接，待显示「未挂载」后选择「读写挂载」。")
                    }
                    Button("卸载此卷", action: unmount)
                        .disabled(busy || !current || !volume.canOfferUnmount)
                } else if volume.isNTFS && volume.mountPoint != nil {
                    externalMountGuidance
                }
                if !volume.canOfferEject && !volume.isProtectedForEject {
                    Label(volume.isNTFS ? "未确认整盘可弹出或介质身份，请刷新后重试。" : "其他文件系统仅供查看；本应用支持从 NTFS 卷安全弹出其所在整盘。", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if volume.isNTFS && volume.isInternal == false {
                    GroupBox("下次插入此盘") {
                        VStack(alignment: .leading, spacing: 10) {
                            Picker("自动挂载", selection: Binding(get: { autoMode }, set: { setAutoMode($0) })) {
                                ForEach(AutoMountMode.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }.disabled(busy || !current || !canRememberAutoWrite)
                            if !canRememberAutoWrite {
                                Text("缺少完整稳定设备标识，当前无法启用自动管理；仍可手动挂载。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Text("此选择不立即切换当前挂载。自动管理还需在设置中开启；现有挂载与第三方驱动不会被自动卸载。")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(autoStatus).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }.padding(8)
                    }
                }
                GroupBox {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            Text("容量").font(.headline)
                            Spacer()
                            Text(volume.totalBytes > 0 ? bytes(volume.totalBytes) : "未报告").font(.headline.monospacedDigit())
                        }
                        if volume.mountPoint == nil {
                            Text("挂载后显示可用空间")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if let free = volume.freeBytes, volume.totalBytes > 0, free >= 0, free <= volume.totalBytes {
                            ProgressView(value: Double(volume.totalBytes - free), total: Double(volume.totalBytes))
                                .tint(.accentColor)
                            HStack {
                                Text("已用 \(bytes(volume.totalBytes - free))")
                                Spacer()
                                Text("可用 \(bytes(free))")
                            }.font(.caption).foregroundStyle(.secondary)
                            if volume.fileSystem == "apfs" {
                                Text("APFS 卷共享容器可用空间。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Text("系统未报告可用空间。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(12)
                }
                Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 16) {
                    row("文件系统", volume.fileSystemDisplayName(current: current))
                    if volume.isNTFS {
                        row("挂载来源", current ? volume.mountOrigin.rawValue : "待刷新")
                    }
                    row("实际挂载类型", actualMountType)
                    row("挂载位置", volume.mountPoint ?? "未挂载")
                    row("设备", "/dev/\(volume.id)")
                    row("位置", volume.isInternal.map { $0 ? "内部磁盘" : "外部设备或磁盘映像" } ?? "系统未报告")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if volume.isProtected && !volume.isMountedByWriteFlow {
                    Label("此卷仅供查看。本应用不会弹出内部卷或系统路径下的卷。", systemImage: "lock.shield")
                        .font(.callout).foregroundStyle(.secondary)
                } else if volume.isMountedByWriteFlow {
                    Label("卸载此卷后，整盘仍保持连接。需要断开设备时，请安全弹出整盘。", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
            }
            .padding(32)
            .frame(maxWidth: 760, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var actualMountType: String {
        guard current else { return "待刷新" }
        guard volume.mountPoint != nil else { return "未挂载" }
        return volume.verifiedMount?.type ?? "未核实"
    }

    private var mediaWriteHint: String {
        volume.writableMedia == false
            ? "系统报告介质只读。请检查设备的写保护开关。启用管理员服务无法解除介质写保护。"
            : "系统尚未确认介质可写。请先刷新状态并查看诊断。"
    }

    private var externalMountGuidance: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !current {
                mountHint("正在显示上次读取的结果，请刷新后确认当前挂载来源。")
            } else if volume.isProtected {
                mountHint("这是受保护或位置尚未确认的卷，请先核对磁盘详情。")
            } else if volume.writableMedia != true {
                mountHint(mediaWriteHint)
            } else {
                switch volume.mountOrigin {
                case .systemReadOnly:
                    if switchToReadWrite != nil {
                        mountHint("请保存文件并关闭占用程序，再选择「切换为畅写读写」。若系统拒绝卸载，可在「磁盘工具」中卸载此宗卷，保持连接，回来刷新后选「读写挂载」。")
                    } else if switchNeedsHelper {
                        mountHint("macOS 当前以只读方式挂载此卷。批准上方的管理员挂载服务后，即可在此尝试切换。")
                    } else if #available(macOS 26.0, *) {
                        mountHint("macOS 当前以只读方式挂载此卷。请先保留当前挂载，在「查看诊断」中核对文件系统扩展和管理员服务状态，再刷新。若仍无切换按钮，请导出诊断。")
                    } else {
                        mountHint("macOS 当前以只读方式挂载此卷。请先保存文件并关闭正在使用此卷的程序，再在「磁盘工具」中选中此宗卷并点「卸载」。保持硬盘连接，回到这里刷新，显示「未挂载」后即可尝试「读写挂载」。")
                    }
                case .thirdParty:
                    mountHint("此卷由第三方驱动挂载。请先保存文件并关闭正在使用此卷的程序，再通过原工具正常卸载此卷，保持硬盘连接，回到这里刷新。显示「未挂载」后即可尝试「读写挂载」。")
                case .unknown:
                    mountHint("暂时无法确认此卷的挂载来源。请刷新状态；若仍待核实，可通过「查看诊断」导出诊断。")
                case .unmounted, .writeFlow:
                    EmptyView()
                }
            }
            HStack(spacing: 10) {
                if current && volume.mountOrigin == .systemReadOnly {
                    if let switchToReadWrite {
                        Button("切换为畅写读写", action: switchToReadWrite)
                    }
                    Button("打开磁盘工具", action: openDiskUtility)
                }
                Button("刷新状态", action: refresh)
            }
            .disabled(busy)
        }
    }

    private func mountHint(_ message: String) -> some View {
        Label(message, systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow(alignment: .top) {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, count), countStyle: .file)
    }
}
