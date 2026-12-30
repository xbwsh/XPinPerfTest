import XPinCore
import AppKit
import QuartzCore
import UniformTypeIdentifiers
import SwiftUI

@main
struct XPinPerfTestApp: App {
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle

    var body: some Scene {
        Window("XPin PerfTest", id: "dashboard") {
            Dashboard(center: lifecycle.center, requestInstall: lifecycle.requestInstall)
                .background(CaptureWindowHandler())
                .frame(minWidth: 980, minHeight: 700)
        }
        .defaultSize(width: 1180, height: 828)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .help) {
                Link("XPin PerfTest 使用说明", destination: URL(string: "https://github.com/\(UpdateService.repository)#readme")!)
                if let license = Bundle.main.url(forResource: "LICENSE", withExtension: "txt") {
                    Button("开源协议 · GPL 3.0") { NSWorkspace.shared.open(license) }
                }
            }
        }
        CaptureMenu("性能测试", systemImage: "waveform.path.ecg")
    }
}

typealias ViewState<Value> = SwiftUI.State<Value>

struct Dashboard: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.colorScheme) private var scheme
    @AppStorage("appAppearance") private var appearance = AppAppearance.system
    @ObservedObject var center: DeviceCenter
    @StateObject private var analysis = AnalysisWorkspace(.performance)
    @ViewState private var showAnalysis = false
    @ViewState private var analysisReplay: (file: ThermalRecord, time: Int64)?
    @ViewState private var exportingThermal = false
    var automaticTasks = true
    var requestInstall: ((PreparedUpdate) -> Void)?
    @ViewState private var checkingUpdate = false
    @ViewState private var preparingUpdate = false
    @ViewState private var preparingStage = ""
    @ViewState private var updateProgress: Double?
    @ViewState private var availableRelease: UpdateRelease?
    @ViewState private var pendingPrepared: PreparedUpdate?
    @ViewState private var updateNotice: UpdateNotice?
    @ViewState private var updateCheckResult: UpdateCheckResult?
    @ViewState private var showUpdatePopover = false

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 9) {
                    appIcon.frame(width: 44, height: 44).accessibilityHidden(true)
                    Text("XPin PerfTest")
                        .font(.system(size: 23, weight: .bold, design: .rounded))
                        .lineLimit(1).minimumScaleFactor(0.86)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 15)
                .padding(.top, 28)
                .padding(.bottom, 14)

                DeviceSidebar(center: center, search: search, analysis: analysis, showAnalysis: $showAnalysis)
                    .disabled(exportingThermal)
                HStack(spacing: 8) {
                    SidebarSettings(checking: checkingUpdate || preparingUpdate) {
                        Task { await checkForUpdates(manual: true) }
                    }
                    ConnectionDiagnosticsButton(empty: center.hasSearched && !center.refreshing && center.connected.isEmpty && center.discoveredDevices.isEmpty,
                                                snapshot: center.diagnostics)
                    Spacer(minLength: 2)
                    if UpdateService.isDevelopment {
                        Label("开发版", systemImage: "hammer")
                            .font(.caption).foregroundStyle(XPin.muted)
                            .help("开发版通过本机源码更新")
                    } else {
                        Button {
                            Task { await handleUpdateButton() }
                        } label: {
                            if preparingUpdate {
                                HStack(spacing: 5) {
                                    if let progress = updateProgress {
                                        ProgressView(value: progress)
                                            .progressViewStyle(.linear)
                                            .frame(minWidth: 24, maxWidth: 54)
                                        Text("\(Int((progress * 100).rounded()))%")
                                            .font(.system(.caption, design: .monospaced))
                                    } else {
                                        ProgressView().controlSize(.small)
                                        Text("更新中").help(preparingStage)
                                    }
                                }
                            } else if checkingUpdate {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.small)
                                    Text("检查中")
                                }
                            } else if let prepared = pendingPrepared {
                                UpdateVersionLabel(action: "安装", version: prepared.release.version)
                            } else if let release = availableRelease {
                                UpdateVersionLabel(action: "更新", version: release.version)
                            } else {
                                Label("检查更新", systemImage: "arrow.triangle.2.circlepath")
                            }
                        }
                        .buttonStyle(.plain).foregroundStyle(accent).lineLimit(1)
                        .font(.caption)
                        .disabled(checkingUpdate || preparingUpdate)
                        .help("检查 Gitee 和 GitHub 上的最新版本")
                        .popover(isPresented: $showUpdatePopover, arrowEdge: .top) {
                            updateResultPopover
                        }
                        Button {
                            chooseLocalUpdate()
                        } label: {
                            Image(systemName: "folder").frame(width: 22, height: 24).contentShape(Rectangle())
                                .accessibilityLabel("从文件更新…")
                        }
                        .buttonStyle(.plain).foregroundStyle(accent).lineLimit(1)
                        .font(.caption)
                        .disabled(checkingUpdate || preparingUpdate)
                        .help("选择已下载的更新 zip（同目录需有同名 .sig 签名文件）")
                    }
                }
                .xpinSidebarTools()
            }
            .xpinSidebar()
            ZStack {
                if showAnalysis, let replay = analysisReplay {
                    let source = center.monitors.first { $0.thermal.record == replay.file }
                    ThermalReplayPage(replay.file, initialUS: replay.time, backTitle: "返回分析",
                                      deviceName: source?.recordedThermalDeviceName) { analysisReplay = nil }
                } else if showAnalysis {
                    AnalysisPane(analysis).onThermalReplay { analysisReplay = ($0, $1) }
                } else if let monitor = center.selected {
                    if monitor.unloaded != nil {
                        ProgressView("正在载入测试记录…").frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        DeviceWorkspace(center: center, selected: monitor)
                    }
                } else {
                    ConnectionGuide(center: center, search: search)
                }
            }
            .motion(showAnalysis)
            .onPreferenceChange(ThermalReplayExporting.self) { exportingThermal = $0 }
            .onChange(of: showAnalysis) { if !$0 { analysisReplay = nil } }
        }
        .background(canvas.ignoresSafeArea())
        .tint(accent)
        .onAppear {
            if automaticTasks { CapturePresence.shared.start() }
            appearance.apply()
            AppArtwork.updateDock(scheme)
        }
        .onChange(of: appearance) { $0.apply() }
        .onChange(of: scheme) { newScheme in
            // Crossfade the rendered window once, without interpolating chart data.
            if !reduced, let layer = NSApp.mainWindow?.contentView?.layer {
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.25
                layer.add(fade, forKey: "appearance")
            }
            AppArtwork.updateDock(newScheme)
        }
        .task { if automaticTasks { await center.discoverAtLaunch() } }
        .task { if automaticTasks { await center.watchLocalLinks() } }
        .task(id: center.hasSearched ? center.running : nil) {
            if automaticTasks { await center.watchDevices() }
        }
        .task {
            guard automaticTasks else { return }
            guard !UpdateService.isDevelopment else { return }
            await Task.detached(priority: .utility) { UpdateInstaller.pruneDownloads() }.value
            let log = UpdateTransaction.failureLog
            if let error = try? String(contentsOf: log, encoding: .utf8) {
                updateNotice = UpdateNotice(title: "上次更新未完成", message: error)
                try? FileManager.default.removeItem(at: log)
            }
            await checkForUpdates(manual: false)
        }
        .alert(item: $updateNotice) { notice in
            switch notice.action {
            case .install(let prepared):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("立即重启安装")) {
                        installPrepared(prepared)
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .download(let release):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("下载并更新")) {
                        Task { await startUpdate(release) }
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .open(let url):
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    primaryButton: .default(Text("前往下载")) {
                        NSWorkspace.shared.open(url)
                    },
                    secondaryButton: .cancel(Text("稍后"))
                )
            case .none:
                return Alert(
                    title: Text(notice.title),
                    message: Text(notice.message),
                    dismissButton: .default(Text("好"))
                )
            }
        }
        .disabled(center.shuttingDown)
    }

    private func search() {
        Task { await center.refreshDevices() }
    }

    @ViewBuilder private var appIcon: some View {
        if scheme == .dark, let image = AppArtwork.dark {
            Image(nsImage: image).resizable().interpolation(.high)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(hairline))
                .frame(width: 36, height: 36)
        } else if let image = AppArtwork.light {
            Image(nsImage: image).resizable().interpolation(.high)
        }
    }

    private var appVersion: String { UpdateService.appVersion() }

    private func checkForUpdates(manual: Bool) async {
        guard !checkingUpdate, !preparingUpdate else { return }
        checkingUpdate = true
        defer { checkingUpdate = false }
        let result = await UpdateService.checkForUpdates()
        updateCheckResult = result
        if let release = result.release {
            availableRelease = release
            if let prepared = pendingPrepared, prepared.release.version != release.version {
                pendingPrepared = nil
            }
        } else {
            availableRelease = nil
            pendingPrepared = nil
        }
        if manual { showUpdatePopover = true }
    }

    private var updateResultPopover: some View {
        let result = updateCheckResult
        let release = result?.release
        let bothFailed = result?.gitee.version == nil && result?.github.version == nil
        let title: String
        if let release {
            title = "发现新版本 v\(release.version)"
        } else if bothFailed {
            title = "检查更新失败"
        } else {
            title = "已是最新版本"
        }
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: release != nil
                      ? "arrow.down.circle.fill"
                      : (bothFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                    .foregroundStyle(release != nil ? accent : (bothFailed ? warningColor : Color.secondary))
                Text(title).font(.headline)
                Spacer()
                Text("当前 v\(appVersion)").font(.caption).foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                updateChannelRow(name: "Gitee", result: result?.gitee)
                updateChannelRow(name: "GitHub", result: result?.github)
            }
            if let release {
                Divider()
                if !release.notes.isEmpty {
                    Text("更新内容").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        Text(release.notes)
                            .font(.caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
                HStack(spacing: 8) {
                    Text(release.supportsInAppUpdate
                        ? "下载源：\(release.archiveURL?.host?.lowercased().contains("gitee") == true ? "Gitee" : "GitHub")"
                        : "暂无适配本机的完整更新包")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("稍后") { showUpdatePopover = false }
                    if release.supportsInAppUpdate {
                        Button("下载并更新") {
                            showUpdatePopover = false
                            Task { await startUpdate(release) }
                        }
                        .xpinPrimaryAction()
                    } else {
                        Button("前往下载") {
                            showUpdatePopover = false
                            NSWorkspace.shared.open(release.pageURL)
                        }
                        .xpinPrimaryAction()
                    }
                }
            } else {
                HStack {
                    if !bothFailed {
                        Text("当前版本无需更新").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新检查") { Task { await checkForUpdates(manual: true) } }
                        .buttonStyle(.borderless)
                    Button("关闭") { showUpdatePopover = false }
                }
            }
        }
        .padding(16)
        .frame(width: 390)
    }

    private func updateChannelRow(name: String, result: UpdateChannelResult?) -> some View {
        let version = result?.version
        let icon: String
        let color: Color
        let state: String
        if let version {
            if UpdateService.isNewer(version, than: appVersion) {
                icon = "arrow.down.circle.fill"
                color = accent
                state = "有新版本"
            } else if UpdateService.isNewer(appVersion, than: version) {
                icon = "checkmark.circle.fill"
                color = .secondary
                state = "低于当前"
            } else {
                icon = "checkmark.circle.fill"
                color = .secondary
                state = "已是最新"
            }
        } else {
            icon = "exclamationmark.triangle.fill"
            color = warningColor
            state = result?.error ?? "检测失败"
        }
        return HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).font(.caption)
            Text(name).font(.callout.weight(.medium)).frame(width: 56, alignment: .leading)
            if let version {
                Text("v\(version)")
                    .font(.system(.callout, design: .monospaced).weight(.medium))
            }
            Text(state).font(.caption).foregroundStyle(color)
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func handleUpdateButton() async {
        if let prepared = pendingPrepared {
            presentInstallNotice(for: prepared)
            return
        }
        await checkForUpdates(manual: true)
    }

    private func presentInstallNotice(for prepared: PreparedUpdate) {
        updateNotice = UpdateNotice(
            title: "安装 v\(prepared.release.version)",
            message: "新版本已下载并校验完成。重启时会断开 XPin PerfTest 建立的无线连接，保留共享 ADB 连接。",
            action: .install(prepared)
        )
    }

    private func startUpdate(_ release: UpdateRelease) async {
        guard !preparingUpdate else { return }
        if center.running {
            updateNotice = UpdateNotice(title: "请先停止采集",
                                        message: "正在采集时不能更新，请先停止采集再重试。",
                                        action: .none)
            return
        }
        if let reason = UpdateInstaller.installBlockReason() {
            updateNotice = UpdateNotice(title: "无法自动安装更新", message: reason,
                                        action: .open(release.pageURL))
            return
        }
        preparingUpdate = true
        preparingStage = "准备更新…"
        updateProgress = nil
        defer {
            preparingUpdate = false
            preparingStage = ""
            updateProgress = nil
        }
        do {
            let prepared = try await UpdateInstaller.prepare(release) { fraction, stage in
                updateProgress = fraction
                preparingStage = stage
            }
            pendingPrepared = prepared
            presentInstallNotice(for: prepared)
        } catch {
            let action: UpdateNoticeAction = release.supportsInAppUpdate ? .download(release) : .open(release.pageURL)
            let message = (error as? UpdateInstallError)?.localizedDescription ?? UpdateService.friendlyMessage(error)
            updateNotice = UpdateNotice(title: "更新失败",
                                        message: message,
                                        action: action)
        }
    }

    private func installPrepared(_ prepared: PreparedUpdate) {
        if center.running {
            updateNotice = UpdateNotice(title: "请先停止采集",
                                        message: "正在采集时不能更新，请先停止采集再重试。",
                                        action: .none)
            return
        }
        // Let the SwiftUI installation sheet dismiss before the exit prompt.
        DispatchQueue.main.async { requestInstall?(prepared) }
    }

    private func chooseLocalUpdate() {
        let panel = NSOpenPanel()
        panel.title = "选择 XPin PerfTest 更新包"
        panel.message = "请选择已下载的 XPinPerfTest-版本-架构.zip，并确保同目录下存在同名 .sig 签名文件"
        panel.prompt = "选择"
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await startLocalUpdate(url) }
    }

    private func startLocalUpdate(_ zipURL: URL) async {
        guard !preparingUpdate else { return }
        if center.running {
            updateNotice = UpdateNotice(title: "请先停止采集",
                                        message: "正在采集时不能更新，请先停止采集再重试。",
                                        action: .none)
            return
        }
        if let reason = UpdateInstaller.installBlockReason() {
            updateNotice = UpdateNotice(title: "无法自动安装更新", message: reason, action: .none)
            return
        }
        let signatureURL = zipURL.appendingPathExtension("sig")
        guard FileManager.default.fileExists(atPath: signatureURL.path) else {
            updateNotice = UpdateNotice(
                title: "缺少签名文件",
                message: "请把 Release 中的 \(zipURL.lastPathComponent).sig 与 zip 放在同一目录后再选择。",
                action: .none
            )
            return
        }
        preparingUpdate = true
        preparingStage = "正在校验本地更新包…"
        updateProgress = nil
        defer {
            preparingUpdate = false
            preparingStage = ""
            updateProgress = nil
        }
        do {
            let prepared = try await UpdateInstaller.prepareLocal(zipURL: zipURL,
                                                                   signatureURL: signatureURL) { _, stage in
                preparingStage = stage
            }
            pendingPrepared = prepared
            presentInstallNotice(for: prepared)
        } catch {
            let message = (error as? UpdateInstallError)?.localizedDescription ?? UpdateService.friendlyMessage(error)
            updateNotice = UpdateNotice(title: "更新失败",
                                        message: message,
                                        action: .none)
        }
    }
}

private enum UpdateNoticeAction {
    case none
    case open(URL)
    case download(UpdateRelease)
    case install(PreparedUpdate)
}

private struct UpdateNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var action: UpdateNoticeAction = .none
}

struct ApplicationIcon: View {
    let app: InstalledApp
    let size: CGFloat

    var body: some View {
        Group {
            if let data = app.icon, let icon = NSImage(data: data) {
                Image(nsImage: icon).resizable().scaledToFit()
            } else {
                let name = app.name == app.id || app.name.isEmpty
                    ? String(app.id.split(separator: ".").last ?? "") : app.name
                let palette = [accent, cpuColor, warningColor, lowColor, powerColor]
                let tint = palette[app.id.utf8.reduce(0) { $0 + Int($1) } % palette.count]
                Text(name.isEmpty ? "·" : String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.47, weight: .semibold, design: .rounded))
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(tint.opacity(0.15))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
        .accessibilityHidden(true)
    }
}
