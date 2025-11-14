import Cocoa

/// 窗口切换管理器
/// 负责处理三种不同类型的窗口切换：
/// 1. Alt-Tab自身窗口 - 使用标准 NSApp.activate() + makeKeyAndOrderFront()
/// 2. 无窗口应用 - 使用 NSRunningApplication.activate()
/// 3. 普通窗口 - 使用私有API组合：_SLPSSetFrontProcessWithOptions + makeKeyWindow + AXUIElement.focusWindow
class WindowSwitcher {

    // MARK: - Public Methods

    /// 切换到指定窗口
    /// - Parameter window: 要切换到的窗口
    static func focus(_ window: Window) {
        // 检查是否是 Alt-Tab 自身窗口
        if let altTabWindow = window.altTabWindow() {
            focusAltTabWindow(altTabWindow)
        }
        // 检查是否是无窗口应用
        else if window.isWindowlessApp || window.cgWindowId == nil || Preferences.onlyShowApplications() {
            focusWindowlessApplication(window)
        }
        // 普通窗口
        else {
            focusNormalWindow(window)
        }
    }

    // MARK: - Private Methods - Alt-Tab自身窗口

    /// 切换到 Alt-Tab 自身窗口（偏好设置、关于窗口等）
    /// 使用标准 macOS API 即可，不需要私有 API
    /// - Parameter altTabWindow: Alt-Tab 的 NSWindow 对象
    private static func focusAltTabWindow(_ altTabWindow: NSWindow) {
        // 激活 Alt-Tab 应用
        App.shared.activate(ignoringOtherApps: true)
        // 将窗口设为关键窗口并显示在前台
        altTabWindow.makeKeyAndOrderFront(nil)
        // 如果需要，预览聚焦的窗口
        Windows.previewFocusedWindowIfNeeded()
    }

    // MARK: - Private Methods - 无窗口应用

    /// 切换到无窗口应用
    /// 无窗口应用（如 Finder 侧边栏、某些菜单栏应用）没有具体的窗口ID
    /// 只能激活整个应用程序，而不是特定窗口
    /// - Parameter window: 窗口对象
    private static func focusWindowlessApplication(_ window: Window) {
        let application = window.application

        // 如果是无窗口应用且有 bundleURL，尝试启动应用
        if let bundleUrl = application.bundleURL, window.isWindowlessApp {
            // 尝试启动应用，如果失败则使用激活方式
            if (try? NSWorkspace.shared.launchApplication(at: bundleUrl, configuration: [:])) == nil {
                application.runningApplication.activate(options: .activateAllWindows)
            }
        } else {
            // 直接激活应用的所有窗口
            application.runningApplication.activate(options: .activateAllWindows)
        }

        // 如果需要，预览聚焦的窗口
        Windows.previewFocusedWindowIfNeeded()
    }

    // MARK: - Private Methods - 普通窗口

    /// 切换到普通窗口
    /// 使用三层私有 API 组合来确保窗口正确切换
    /// 这种方式可以处理跨 Space、全屏、最小化等复杂场景
    ///
    /// macOS bug: 切换到其他 Space 中的系统偏好设置窗口时，
    /// 会切换到该 Space，但会快速切换回该 Space 中的另一个窗口
    /// 这是 macOS 的 bug，通过点击 Dock 图标也能重现
    ///
    /// - Parameter window: 窗口对象
    private static func focusNormalWindow(_ window: Window) {
        BackgroundWork.accessibilityCommandsQueue.addOperation { [weak window] in
            guard let window else { return }

            // 步骤1: 获取进程序列号
            var psn = ProcessSerialNumber()
            GetProcessForPID(window.application.pid, &psn)

            // 步骤2: 使用私有 API 将进程设为前台进程
            // _SLPSSetFrontProcessWithOptions 来自 SkyLight.framework
            // 这是最底层的 API，可以跨 Space 激活窗口
            _SLPSSetFrontProcessWithOptions(&psn, window.cgWindowId!, SLPSMode.userGenerated.rawValue)

            // 步骤3: 通过 Spaces API 设为关键窗口
            // 发送特殊的字节序列到窗口服务器
            makeKeyWindow(window, &psn)

            // 步骤4: 通过辅助功能 API 聚焦窗口
            // 执行 kAXRaiseAction 动作确保窗口被聚焦
            try? window.axUiElement!.focusWindow()

            // 延迟预览窗口，确保窗口切换完成
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
                Windows.previewFocusedWindowIfNeeded()
            }
        }
    }

    // MARK: - Private Methods - Spaces API

    /// 通过 Spaces API 将窗口设为关键窗口
    ///
    /// 这个方法来自 Hammerspoon 项目
    /// https://github.com/Hammerspoon/hammerspoon/issues/370#issuecomment-545545468
    ///
    /// 原理：构造一个特殊的 248 字节数据结构，通过 SLPSPostEventRecordTo 发送到窗口服务器
    /// 这是黑魔法级别的底层操作，直接与 WindowServer 通信
    ///
    /// - Parameters:
    ///   - window: 窗口对象
    ///   - psn: 进程序列号指针
    private static func makeKeyWindow(_ window: Window, _ psn: inout ProcessSerialNumber) {
        // 创建 248 字节 (0xf8) 的数据结构
        var bytes = [UInt8](repeating: 0, count: 0xf8)

        // 设置数据结构的固定字段
        bytes[0x04] = 0xf8  // 数据大小
        bytes[0x3a] = 0x10  // 标志位

        // 在偏移 0x3c 处嵌入窗口 ID
        memcpy(&bytes[0x3c], &window.cgWindowId, MemoryLayout<UInt32>.size)

        // 填充 0xff
        memset(&bytes[0x20], 0xff, 0x10)

        // 第一次发送：事件类型 0x01
        bytes[0x08] = 0x01
        SLPSPostEventRecordTo(&psn, &bytes)

        // 第二次发送：事件类型 0x02
        bytes[0x08] = 0x02
        SLPSPostEventRecordTo(&psn, &bytes)
    }
}
