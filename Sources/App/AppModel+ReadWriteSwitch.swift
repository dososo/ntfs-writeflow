import Darwin
import Foundation

extension AppModel {
    func canPrepareReadWriteSwitch(_ volume: VolumeRecord) -> Bool {
        guard #available(macOS 26.0, *) else { return false }
        return AppCapabilities.directMountEnabled && inventoryIsCurrent && !isBusy
            && extensionDiagnostic.isEnabled && volume.canSwitchSystemReadOnlyToReadWrite(userID: geteuid())
    }

    func canSwitchToReadWrite(_ volume: VolumeRecord) -> Bool {
        canPrepareReadWriteSwitch(volume) && mountHelperEnabled
    }

    func switchToReadWrite(_ volume: VolumeRecord) async {
        guard canPrepareReadWriteSwitch(volume), selectedVolume == volume else {
            errorMessage = "卷状态或运行条件已变化，请刷新后再尝试切换。"
            return
        }
        guard checkMountHelper(for: .switchToReadWrite, volume: volume),
              autoCoordinator.beginManualOperation() else { return }
        isOperating = true
        suppressAutomatic(for: volume)
        operationMessage = nil
        errorMessage = nil
        defer {
            autoCoordinator.endManualOperation()
            isOperating = false
            Task { await drainAutomaticWork() }
        }
        let preflight = await ExtensionDiagnostic.load()
        extensionDiagnostic = preflight
        guard preflight.isEnabled, inventoryIsCurrent, selectedVolume == volume else {
            errorMessage = "当前卷或文件系统扩展的状态已变化。请刷新，核对后再切换。"
            recordManualDiskResult(.switchToReadWrite, volume: volume, result: .blocked)
            return
        }
        do {
            try Task.checkCancellation()
            let instance = try await disks.switchToReadWrite(volume)
            let snapshot = try await disks.snapshot()
            apply(snapshot)
            guard let observed = records.first(where: { volume.matchesMediaIdentity(of: $0) }),
                  observed.verifiedMount == instance, observed.isMountedByWriteFlow,
                  observed.access == .readWrite else {
                errorMessage = "未确认切换完成。\(switchStatus(for: volume))"
                recordManualDiskResult(.switchToReadWrite, volume: volume, result: .unconfirmed)
                return
            }
            operationMessage = "已将「\(observed.name)」切换为 NTFS 畅写读写。"
            recordManualDiskResult(.switchToReadWrite, volume: volume, result: .succeeded)
        } catch {
            if let snapshot = try? await disks.snapshot() {
                apply(snapshot)
            } else {
                inventoryIsCurrent = false
            }
            if (error as? DiskOperationError)?.diagnostic?.needsStateVerification == true {
                inventoryIsCurrent = false
            }
            let reason = error is CancellationError ? "操作已取消。" : error.localizedDescription
            errorMessage = "\(reason)\n\(switchStatus(for: volume))"
            recordManualDiskFailure(.switchToReadWrite, volume: volume, error: error, verifyingResult: true)
        }
    }

    private func switchStatus(for expected: VolumeRecord) -> String {
        guard inventoryIsCurrent,
              let observed = records.first(where: { expected.matchesMediaIdentity(of: $0) }) else {
            return "当前卷状态待核实，请刷新后检查。"
        }
        return "刚读取到的状态为「\(observed.mountOrigin.rawValue) · \(observed.access.rawValue)」。请刷新确认后再操作。"
    }
}
