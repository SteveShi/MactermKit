# MactermKit 中文文档

[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red.svg)](LICENSE)

[English](README.md)

`MactermKit` 是一个高内聚的 **Ghostty 终端模拟与渲染核心** 的 Swift Package 封装包。

它解耦了原生的终端仿真实现，提供了平滑的渲染更新、中文输入法（IME）原生支持、配色主题扩展，并完全兼容 Swift 6 的并发安全规范。

---

## 核心特点

1. **Ghostty v1.4.0 核心引擎**：基于上游 Ghostty 1.4.0 与 Zig 0.17 构建，原生支持现代终端控制序列与 Metal 硬件加速渲染，保持极低延迟。
2. **程序状态协议 (OSC 7501)**：完整集成 OSC 7501 状态协议，实时上报 CLI 命令行程序的状态（working, idle, done, blocked, error）、类型（permission, question, auth）及百分比进度。
3. **ConEmu 任务进度协议 (OSC 9;4)**：原生解析终端任务进度状态（set, remove, error, indeterminate, pause）与百分比指标。
4. **进程与 TTY 内省**：完整暴露 PTY 根 Shell 进程 PID (`processID` / `ptyPID`)、当前前台运行的子进程 PID (`foregroundProcessID`) 以及绑定的 TTY 设备节点名称 (`ttyName`)。
5. **安全括号粘贴 (Bracketed Paste)**：通过 `pasteText(_:)` 接入 Ghostty 核心粘贴管线，自动支持括号粘贴、Kitty 粘贴模式与包含换行的安全性拦截。
6. **动态鼠标手势与链接悬停**：将 Ghostty 语义化鼠标光标映射至 AppKit `NSCursor`，并实时分发超链接悬停与离开事件 (`hoverLink`)。
7. **合并主循环重绘调度**：通过 `OSAllocatedUnfairLock` 在 `GhosttyRuntime.scheduleTick()` 中合并后台 wakeup 请求，避免无意义空转与主线程拥塞。
8. **配色主题模型与外观切换**：提供 `GhosttyThemeDefinition`（内置 `gitHub_Dark`、`gitHub_Light` 预设），支持明暗外观设置 (`setColorScheme(isDark:)`)。
9. **Swift 6 并发安全**：全模块严格遵循 Swift 6 Concurrency 安全隔离规范，使用 `@MainActor` 隔离 UI 状态，消除数据竞争。

---

## 依赖关系

在您的 `Package.swift` 中引入：

```swift
dependencies: [
    .package(url: "https://github.com/SteveShi/MactermKit.git", from: "1.0.15")
]
```

并在相应的 Target 中依赖 `"MactermKit"`。

*注意：本库底层依赖 `MactermKitCore.xcframework` 二进制静态库。*

---

## 核心 API 与接口说明

### 1. `GhosttyRuntime`
终端全局环境运行时管理类。负责控制 Ghostty 的初始化、配置加载、生命周期及后台 wakeup 回调分发。

```swift
@MainActor
public final class GhosttyRuntime {
    /// 单例获取运行时
    public static let shared: GhosttyRuntime
    
    /// 底层 C App 句柄
    public private(set) var app: ghostty_app_t?
    
    /// 底层全局 C 配置
    public private(set) var config: ghostty_config_t?

    /// 设置全局终端外观配色（亮色或暗色）
    public func setColorScheme(isDark: Bool)
    
    /// 标记存在未渲染的帧，供 DisplayLink 刷新消费
    public func setPendingTick()
    
    /// 触发单次底层 tick 逻辑
    public func appTick()
}
```

### 2. `GhosttySurfaceView`
终端渲染的视口 View (在 macOS 下继承自 `NSView`，并遵循 `NSTextInputClient` 协议)。

```swift
@MainActor
public class GhosttySurfaceView: NSView, NSTextInputClient {
    /// 关联的运行时实例
    public let runtime: GhosttyRuntime
    
    /// 底层 C Surface 句柄
    public var rawSurface: ghostty_surface_t? { get }

    /// PTY 根 Shell 进程 PID
    public var processID: pid_t? { get }

    /// 兼容旧版本的 `processID` 别名
    public var ptyPID: pid_t? { get }

    /// 当前终端前台正在运行的子进程 PID
    public var foregroundProcessID: pid_t? { get }

    /// 终端绑定的 TTY 设备路径（如 "/dev/ttys001"）
    public var ttyName: String? { get }

    /// 当前视口是否处于被遮挡状态
    public private(set) var isOccluded: Bool

    /// 通知 Ghostty 当前视口是否被遮挡
    public func setOccluded(_ occluded: Bool)

    /// 单独设置此视口的外观配色模式（亮色或暗色）
    public func setColorScheme(isDark: Bool)
    
    /// 构造方法
    public init(runtime: GhosttyRuntime = .shared, config: GhosttySurfaceConfiguration = GhosttySurfaceConfiguration())

    /// 重置终端模拟器状态
    public func resetTerminal()

    /// 使用 Ghostty 原生管线粘贴文本（支持括号粘贴与安全防护）
    public func pasteText(_ text: String)
    
    /// 读取完整的回滚缓冲区（Scrollback）与活跃屏幕文本（纯文本格式）
    public func readFullText(maxLines: Int = 10000) -> String?
    
    /// 读取完整的回滚缓冲区与活跃屏幕文本（保留 ANSI SGR / VT 样式转义序列）
    public func readFullVTText(maxLines: Int = 10000) -> String?

    /// 当前是否处于备用屏幕缓冲区（如 vim / htop / less）
    public var isAltScreen: Bool { get }

    /// 是否处于安全输入模式（如密码输入提示）
    public private(set) var isSecureInput: Bool

    /// 当前活跃视口内 0-based 光标位置（列、行）
    public var cursorGridPosition: (column: Int, row: Int)? { get }

    /// 获取用于定位浮窗的光标视图坐标与屏幕坐标
    public func cursorRectInView() -> NSRect?
    public func cursorRectInScreen() -> NSRect?

    /// 读取光标所在活跃行文本及 0-based 列号
    public func readCursorLineText() -> (line: String, cursorColumn: Int)?

    /// 可选的键盘事件拦截与输入提交后通知钩子（配合 OSC 7502 / 补全浮窗）
    public var keyEventInterceptor: (@MainActor (GhosttySurfaceView, NSEvent) -> Bool)?
    public var onKeyInputCommitted: (@MainActor (GhosttySurfaceView, NSEvent) -> Void)?
}
```

### 3. `GhosttySurfaceConfiguration`
用于初始化 `GhosttySurfaceView` 的配置模型。

```swift
public struct GhosttySurfaceConfiguration: Sendable {
    public var fontSize: Float
    public var workingDirectory: String?
    public var command: String?
    public var environmentVariables: [String: String]
    public var initialInput: String?
    public var waitAfterCommand: Bool
    
    public init(
        fontSize: Float = 0,
        workingDirectory: String? = nil,
        command: String? = nil,
        environmentVariables: [String: String] = [:],
        initialInput: String? = nil,
        waitAfterCommand: Bool = false
    )
}
```

### 4. `GhosttyThemeDefinition`
配色主题模型，内置 `gitHub_Dark` 与 `gitHub_Light` 预设。

```swift
public struct GhosttyThemeDefinition: Sendable, Hashable, Identifiable {
    public let name: String
    public let background: String
    public let foreground: String
    public let cursorColor: String?
    public let cursorText: String?
    public let selectionBackground: String?
    public let selectionForeground: String?
    public let palette: [Int: String]
    
    /// 判断是否是暗色系主题
    public var isDark: Bool { get }
}
```

---

## 快速使用示例

### 初始化运行时与渲染 View

```swift
import SwiftUI
import MactermKit

// 1. 初始化终端配置
var config = GhosttySurfaceConfiguration()
config.fontSize = 14
config.workingDirectory = NSHomeDirectory()
config.command = "/usr/bin/ssh steve@192.168.1.1"

// 2. 创建 Surface 视图
let terminalView = GhosttySurfaceView(config: config)
```
