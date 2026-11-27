import Foundation

/// Provides Chinese and English UI strings aligned in structure and feature-scoped semantics.
struct L10n {
    private let isChinese: Bool

    init(language: AppLanguage) {
        switch language {
        case .zh:
            isChinese = true
        case .en:
            isChinese = false
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? "en"
            isChinese = preferred.hasPrefix("zh")
        }
    }

    var enableAction: String {
        isChinese ? "启用功能" : "Enable"
    }

    var disableAction: String {
        isChinese ? "停用功能" : "Disable"
    }

    var statusNoDevicesSelected: String {
        isChinese ? "尚未选择设备" : "No Devices Selected"
    }

    var statusDisabled: String {
        isChinese ? "功能已停用" : "Disabled"
    }

    var statusPermissionRequired: String {
        isChinese ? "需要麦克风权限" : "Microphone Access Required"
    }

    var statusRestartRequired: String {
        isChinese ? "异常过多 · 请重启 MicStay" : "Restart Required · Audio Reset Needed"
    }

    var statusStarting: String {
        isChinese ? "正在启动…" : "Starting…"
    }

    func statusActive(activeCount: Int, totalSelected: Int) -> String {
        if activeCount < totalSelected {
            return isChinese
                ? "已生效 · \(activeCount)/\(totalSelected) 台设备"
                : "Active · \(activeCount)/\(totalSelected) Devices"
        }
        if isChinese {
            return "已生效 · \(activeCount) 台设备"
        }
        let unit = activeCount == 1 ? "Device" : "Devices"
        return "Active · \(activeCount) \(unit)"
    }

    var statusRecovering: String {
        isChinese ? "正在恢复…" : "Recovering…"
    }

    var statusFailedToStart: String {
        isChinese ? "启动失败" : "Failed to Start"
    }

    var statusRuntimeError: String {
        isChinese ? "运行异常" : "Runtime Error"
    }

    func statusWaitingForDevices(count: Int) -> String {
        if isChinese {
            return "等待设备连接"
        }
        return count == 1 ? "Waiting for Device" : "Waiting for Devices"
    }

    var tagSaved: String {
        isChinese ? "已保存" : "Saved"
    }

    var tagActive: String {
        isChinese ? "已生效" : "Active"
    }

    var tagStarting: String {
        isChinese ? "正在启动" : "Starting"
    }

    var tagFailed: String {
        isChinese ? "失败" : "Failed"
    }

    var tagOffline: String {
        isChinese ? "未连接" : "Offline"
    }

    var inputDevicesHeader: String {
        isChinese ? "输入设备" : "Input Devices"
    }

    var noInputDevices: String {
        isChinese ? "未检测到输入设备" : "No Input Devices Found"
    }

    var manageSavedDevices: String {
        isChinese ? "管理已保存设备" : "Manage Saved Devices"
    }

    var noDevicesToManage: String {
        isChinese ? "暂无可管理设备" : "No Devices Available"
    }

    var openMicrophoneSettings: String {
        isChinese ? "打开麦克风设置…" : "Open Microphone Settings…"
    }

    var launchAtLogin: String {
        isChinese ? "登录时启动" : "Launch at Login"
    }

    var launchAtLoginNeedsApproval: String {
        isChinese ? "登录时启动 · 需在设置批准" : "Launch at Login · Needs Approval"
    }

    var languageMenuTitle: String {
        isChinese ? "语言 / Language" : "Language / 语言"
    }

    func languageOptionTitle(for option: AppLanguage) -> String {
        switch option {
        case .system:
            return isChinese ? "跟随系统" : "System Default"
        case .zh:
            return "简体中文"
        case .en:
            return "English"
        }
    }

    var aboutMenuTitle: String {
        isChinese ? "关于 MicStay" : "About MicStay"
    }

    func versionLabel(_ version: String) -> String {
        isChinese ? "版本 \(version)" : "Version \(version)"
    }

    var projectWebsite: String {
        isChinese ? "项目主页" : "Project Page"
    }

    var viewReleases: String {
        isChinese ? "发布页面" : "Releases"
    }

    var quitApp: String {
        isChinese ? "退出 MicStay" : "Quit MicStay"
    }
}
