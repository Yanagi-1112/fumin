import Cocoa
import ServiceManagement
import IOKit
import IOKit.pwr_mgt
import os

// Fumin — メニューバー常駐のトグルアプリ。
// クリックするたびに「フタを閉じてもスリープしないモード」⇄「通常モード」を切り替える。
//
// 仕組み:
//   - ON: `sudo -n pmset -a disablesleep 1`（フタ閉じスリープ無効）＋ IOKit の電力アサーション
//         （PreventUserIdleSystemSleep / PreventSystemSleep / PreventDiskIdle）。
//         外部プロセス（caffeinate）を常駐させず、異常終了時は powerd が自動でアサーションを解放する。
//   - OFF / 終了 / 起動時: 原則 `disablesleep 0` に戻し、カバンの中などでスリープしない事故を防ぐ。
//   - サーバー向けオプション（「再起動後も ON を維持」・既定 OFF）を有効にしている場合のみ、
//     ON のまま再起動・クラッシュ・強制終了された次回起動時に自動で ON を復元する。
//     手動 OFF やメニューからの明示終了時は復元意図を解除し、安全側を優先する。
//   - フタ閉じ時の画面消灯は IOPMrootDomain のイベント通知（kIOGeneralInterest）で駆動し、
//     OFF 中や機能無効時は監視ポート自体を破棄して待機コストをゼロに保つ。

private let logger = Logger(subsystem: "com.yanagi.fumin", category: "app")

// MARK: - 設定の永続化

private enum Preferences {
    private enum Key {
        static let autoBlankOnLidClose = "autoBlankOnLidClose"
        static let keepOnAcrossRestart = "keepOnAcrossRestart"
        static let restoreOnNextLaunch = "restoreOnNextLaunch"
    }

    static var autoBlankOnLidClose: Bool {
        get { UserDefaults.standard.bool(forKey: Key.autoBlankOnLidClose) }
        set { UserDefaults.standard.set(newValue, forKey: Key.autoBlankOnLidClose) }
    }

    static var keepOnAcrossRestart: Bool {
        get { UserDefaults.standard.bool(forKey: Key.keepOnAcrossRestart) }
        set { UserDefaults.standard.set(newValue, forKey: Key.keepOnAcrossRestart) }
    }

    static var restoreOnNextLaunch: Bool {
        get { UserDefaults.standard.bool(forKey: Key.restoreOnNextLaunch) }
        set { UserDefaults.standard.set(newValue, forKey: Key.restoreOnNextLaunch) }
    }

    static var shouldRestoreOnLaunch: Bool {
        keepOnAcrossRestart && restoreOnNextLaunch
    }
}

// MARK: - IOKit 状態読み取り（root・サブプロセス不要）

private enum SleepState {
    static func isLidClosed() -> Bool {
        readRootDomainBool("AppleClamshellState") ?? false
    }

    static func isLidClosed(service: io_service_t) -> Bool {
        readBoolProperty(service: service, key: "AppleClamshellState") ?? false
    }

    /// 現在のシステム全体の `SleepDisabled` 状態（nil は未設定または取得不能）
    static func isSleepDisabled() -> Bool? {
        readRootDomainBool("SleepDisabled")
    }

    /// いずれかのアクティブなディスプレイが点灯中かを返す
    static func anyDisplayAwake() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return CGDisplayIsAsleep(CGMainDisplayID()) == 0
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else {
            return CGDisplayIsAsleep(CGMainDisplayID()) == 0
        }
        return displays.prefix(Int(count)).contains { CGDisplayIsAsleep($0) == 0 }
    }

    private static func readRootDomainBool(_ key: String) -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return readBoolProperty(service: root, key: key)
    }

    private static func readBoolProperty(service: io_service_t, key: String) -> Bool? {
        guard let prop = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return prop.takeRetainedValue() as? Bool
    }
}

// MARK: - ネイティブ電力アサーション（caffeinate 子プロセス不要）

private final class SleepAssertionManager {
    private var assertionIDs: [IOPMAssertionID] = []

    /// ディスプレイは消灯可能にしたまま、アイドルスリープ・システムスリープ・ディスクスリープを抑止する。
    /// アサーションはプロセス寿命に紐づくため、アプリが異常終了しても powerd が自動で解放する。
    @discardableResult
    func activate() -> Bool {
        guard assertionIDs.isEmpty else { return true }

        let specs: [(type: String, reason: String, required: Bool)] = [
            (kIOPMAssertionTypePreventUserIdleSystemSleep, "Fumin: アイドルスリープ抑止", true),
            (kIOPMAssertionTypePreventSystemSleep, "Fumin: システムスリープ抑止", false),
            ("PreventDiskIdle", "Fumin: ディスクスリープ抑止", false),
        ]

        var acquired: [IOPMAssertionID] = []
        for spec in specs {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                spec.type as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                spec.reason as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                acquired.append(id)
            } else {
                logger.error("IOPMAssertionCreateWithName(\(spec.type, privacy: .public)) failed: \(result)")
                if spec.required {
                    for existing in acquired { IOPMAssertionRelease(existing) }
                    return false
                }
            }
        }
        assertionIDs = acquired
        return true
    }

    func deactivate() {
        guard !assertionIDs.isEmpty else { return }
        for id in assertionIDs {
            IOPMAssertionRelease(id)
        }
        assertionIDs.removeAll()
    }

    deinit {
        deactivate()
    }
}

// MARK: - フタ開閉のイベント駆動監視（ポーリング廃止）

private final class LidMonitor {
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var rootDomain: io_service_t = 0
    private var isMonitoring = false
    private var lastLidClosed = false
    private var lastTriggerDate: Date = .distantPast
    private let onLidClosed: () -> Void

    init(onLidClosed: @escaping () -> Void) {
        self.onLidClosed = onLidClosed
    }

    deinit {
        stop()
    }

    func setEnabled(_ enabled: Bool) {
        dispatchPrecondition(condition: .onQueue(.main))
        if enabled { start() } else { stop() }
    }

    func syncCurrentState() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isMonitoring, rootDomain != 0 else { return }
        lastLidClosed = SleepState.isLidClosed(service: rootDomain)
    }

    private func start() {
        guard !isMonitoring else { return }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else {
            logger.error("IOPMrootDomain の取得に失敗しました")
            return
        }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            IOObjectRelease(root)
            logger.error("IONotificationPortCreate に失敗しました")
            return
        }
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var interestNotifier: io_object_t = 0
        let kr = IOServiceAddInterestNotification(
            port,
            root,
            kIOGeneralInterest,
            { refcon, service, _, _ in
                guard let refcon else { return }
                let monitor = Unmanaged<LidMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handleInterestEvent(service: service)
            },
            refcon,
            &interestNotifier
        )
        guard kr == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            IOObjectRelease(root)
            logger.error("IOServiceAddInterestNotification failed: \(kr)")
            return
        }

        rootDomain = root
        notifyPort = port
        notifier = interestNotifier
        isMonitoring = true
        lastLidClosed = SleepState.isLidClosed(service: root)
    }

    private func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        if notifier != 0 {
            IOObjectRelease(notifier)
            notifier = 0
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
        if rootDomain != 0 {
            IOObjectRelease(rootDomain)
            rootDomain = 0
        }
    }

    private func handleInterestEvent(service: io_service_t) {
        guard isMonitoring else { return }
        let closed = SleepState.isLidClosed(service: service)
        let transitionedToClosed = !lastLidClosed && closed
        lastLidClosed = closed
        guard transitionedToClosed else { return }

        let now = Date()
        guard now.timeIntervalSince(lastTriggerDate) >= 1.0 else { return }
        lastTriggerDate = now
        onLidClosed()
    }
}

// MARK: - pmset 実行（直列化・非ブロッキング）

private enum PmsetRunner {
    struct Result {
        let succeeded: Bool
        let errorMessage: String
    }

    private static let displayQueue = DispatchQueue(label: "com.yanagi.fumin.display", qos: .userInitiated)
    private static var isBlankingDisplay = false

    /// `sudo -n /usr/bin/pmset -a disablesleep 0|1` を実行する（呼び出し側で直列キュー上から呼ぶこと）
    static func setDisableSleep(_ disable: Bool) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disable ? "1" : "0"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        p.standardError = errPipe

        do {
            try p.run()
        } catch {
            return Result(succeeded: false, errorMessage: error.localizedDescription)
        }
        try? errPipe.fileHandleForWriting.close()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if p.terminationStatus != 0 {
            logger.error("pmset disablesleep \(disable ? 1 : 0) failed (status \(p.terminationStatus)): \(errMsg, privacy: .public)")
        }
        return Result(succeeded: p.terminationStatus == 0, errorMessage: errMsg)
    }

    /// 画面だけスリープ（root 不要）。disablesleep 中なら本体は動き続ける。
    /// キーボード・マウスに触れると画面は復帰する（macOS の仕様）。
    static func blankDisplaysAsync() {
        displayQueue.async {
            guard !isBlankingDisplay else { return }
            isBlankingDisplay = true
            defer { isBlankingDisplay = false }

            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            p.arguments = ["displaysleepnow"]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
            } catch {
                logger.error("pmset displaysleepnow failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - メニューバーアイコンのキャッシュ

private final class StatusIconCache {
    private lazy var offIcon: NSImage? = {
        let img = NSImage(systemSymbolName: "moon.zzz", accessibilityDescription: "通常")
        img?.isTemplate = true // OFF の月はメニューバー標準の色（白/黒）に任せる
        return img
    }()

    // ON のカップは「自前の色で塗った画像」として出す（暗いメニューバーでもくすまないように）。
    // 色はメニューバーの明暗（ボタン自身の effectiveAppearance）に合わせて使い分ける。
    private lazy var onDarkIcon: NSImage? = makeOnIcon(
        color: NSColor(srgbRed: 1.00, green: 0.70, blue: 0.20, alpha: 1)
    )
    private lazy var onLightIcon: NSImage? = makeOnIcon(
        color: NSColor(srgbRed: 0.85, green: 0.40, blue: 0.00, alpha: 1)
    )

    private func makeOnIcon(color: NSColor) -> NSImage? {
        let base = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "スリープ無効中")
        let colored = base?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))
        colored?.isTemplate = false
        return colored
    }

    func image(isOn: Bool, isDark: Bool) -> NSImage? {
        guard isOn else { return offIcon }
        return isDark ? onDarkIcon : onLightIcon
    }
}

// MARK: - アプリケーション本体

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let assertions = SleepAssertionManager()
    private let iconCache = StatusIconCache()
    private let pmsetQueue = DispatchQueue(label: "com.yanagi.fumin.pmset", qos: .userInitiated)
    private lazy var lidMonitor = LidMonitor { [weak self] in
        self?.handleLidClosedEvent()
    }

    private var isOn = false
    private var isTransitioning = false
    private var pendingTarget: Bool?
    private var userInitiatedQuit = false
    private var isTerminating = false
    private var hasCleanedUpForTermination = false

    private var lastRenderedKey: (isOn: Bool, isDark: Bool, keepOn: Bool)?
    private var appearanceObservation: NSKeyValueObservation?
    private var signalSources: [DispatchSourceSignal] = []

    // pmset を許可するための sudoers 1行（未設定時の案内で使う）
    private var installCmd: String {
        "echo '\(NSUserName()) ALL=(root) NOPASSWD: /usr/bin/pmset' | sudo tee /etc/sudoers.d/fumin >/dev/null && sudo chmod 440 /etc/sudoers.d/fumin"
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 多重起動ガード: 既に別インスタンスが起動していれば設定を触らず即終了する
        if let bundleID = Bundle.main.bundleIdentifier {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { $0 != NSRunningApplication.current }
            if !others.isEmpty {
                logger.notice("既に Fumin が起動中のため終了します")
                hasCleanedUpForTermination = true
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory) // Dock に出さない

        setupStatusItem()
        setupObservers()
        setupSignalHandlers()

        // 起動時の初期状態決定:
        //   - 「再起動後も ON を維持」が ON かつ前回 ON のまま終了/再起動/クラッシュした → 自動で ON 復元
        //   - それ以外（通常モード・既定）→ 必ず安全側（disablesleep 0）で起動
        if Preferences.shouldRestoreOnLaunch {
            logger.info("サーバー維持設定により起動時に ON 状態を復元します")
            setSleepDisabled(true, persistIntent: true, showAlertOnFailure: true)
        } else {
            Preferences.restoreOnNextLaunch = false
            ensureDisabledOnStartup()
        }
    }

    // MARK: - 初期化

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.contentTintColor = nil
        }
        updateUI(force: true)

        // メニューバーの明暗が変わったら（ダークモード切替・壁紙変更など）アイコンを再描画
        appearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateUI() }
        }
    }

    private func setupObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemWillPowerOff(_:)),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )
        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    private func setupSignalHandlers() {
        // SIGTERM / SIGINT でも通常終了と同じ安全クリーンアップを実行する。
        // （外部からの終了では restoreOnNextLaunch を維持し、サーバー再起動・更新に備える）
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                logger.info("シグナル \(sig) を受信したため終了します")
                self?.cleanupForTermination()
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - 起動時安全化・状態同期

    private func ensureDisabledOnStartup() {
        // 既に SleepDisabled == false なら不要な sudo 実行を省く
        guard SleepState.isSleepDisabled() != false else {
            updateMonitoring()
            return
        }
        isTransitioning = true
        pmsetQueue.async { [weak self] in
            _ = PmsetRunner.setDisableSleep(false)
            DispatchQueue.main.async {
                guard let self else { return }
                self.isTransitioning = false
                self.isOn = false
                self.updateUI()
                self.updateMonitoring()
                self.drainPendingTargetIfNeeded()
            }
        }
    }

    /// 外部コマンド（例: `sudo pmset -a disablesleep 0`）で設定が解除されていた場合に UI とアサーションを同期する
    private func reconcileExternalState() {
        guard !isTransitioning, isOn else { return }
        if SleepState.isSleepDisabled() == false {
            logger.notice("外部から disablesleep 0 に戻されたことを検知したため通常モードへ同期します")
            assertions.deactivate()
            isOn = false
            Preferences.restoreOnNextLaunch = false
            updateUI()
            updateMonitoring()
        }
    }

    // MARK: - 状態遷移（直列化・非同期・ロールバック対応）

    private func setSleepDisabled(_ targetOn: Bool, persistIntent: Bool, showAlertOnFailure: Bool) {
        guard !isTerminating else { return }
        if isTransitioning {
            pendingTarget = targetOn
            return
        }
        if targetOn == isOn {
            if persistIntent {
                Preferences.restoreOnNextLaunch = Preferences.keepOnAcrossRestart && targetOn
            }
            updateUI()
            updateMonitoring()
            return
        }

        isTransitioning = true
        if !targetOn {
            // OFF へ戻すときは先にアサーションを即解放する
            assertions.deactivate()
        }

        pmsetQueue.async { [weak self] in
            let result = PmsetRunner.setDisableSleep(targetOn)
            DispatchQueue.main.async {
                guard let self, !self.isTerminating else { return }
                self.isTransitioning = false

                if targetOn {
                    if result.succeeded && self.assertions.activate() {
                        self.isOn = true
                        if persistIntent {
                            Preferences.restoreOnNextLaunch = Preferences.keepOnAcrossRestart
                        }
                    } else {
                        // 権限不足またはアサーション確保失敗: 確実に OFF へロールバック
                        self.assertions.deactivate()
                        if result.succeeded {
                            self.pmsetQueue.async { _ = PmsetRunner.setDisableSleep(false) }
                        }
                        self.isOn = false
                        self.pendingTarget = nil
                        if showAlertOnFailure {
                            self.showSudoersAlert()
                        }
                    }
                } else {
                    if result.succeeded || SleepState.isSleepDisabled() == false {
                        self.isOn = false
                        if persistIntent {
                            Preferences.restoreOnNextLaunch = false
                        }
                    } else {
                        // sudoers 削除などで解除できなかった場合は嘘の OFF 表示をしない
                        self.isOn = true
                        _ = self.assertions.activate()
                        self.pendingTarget = nil
                        if showAlertOnFailure {
                            self.showDisableFailureAlert()
                        }
                    }
                }

                self.updateUI()
                self.updateMonitoring()
                self.drainPendingTargetIfNeeded()
            }
        }
    }

    private func drainPendingTargetIfNeeded() {
        guard !isTerminating, !isTransitioning, let next = pendingTarget else { return }
        pendingTarget = nil
        if next != isOn {
            setSleepDisabled(next, persistIntent: true, showAlertOnFailure: true)
        }
    }

    // MARK: - フタ開閉監視・画面消灯

    private func updateMonitoring() {
        lidMonitor.setEnabled(isOn && Preferences.autoBlankOnLidClose)
    }

    private func handleLidClosedEvent() {
        guard isOn, Preferences.autoBlankOnLidClose else { return }
        // クラムシェル切替直後のディスプレイ再構成と競合しないよう 0.3 秒後に消灯
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.isOn, Preferences.autoBlankOnLidClose,
                  SleepState.isLidClosed(), SleepState.anyDisplayAwake() else { return }
            PmsetRunner.blankDisplaysAsync()
        }
    }

    @objc private func blankDisplays() {
        PmsetRunner.blankDisplaysAsync()
    }

    // MARK: - ユーザー操作

    @objc private func handleClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else {
            toggle()
            return
        }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            showMenu()
        } else {
            toggle()
        }
    }

    private func toggle() {
        reconcileExternalState()
        setSleepDisabled(!isOn, persistIntent: true, showAlertOnFailure: true)
    }

    @objc private func toggleAutoBlank() {
        Preferences.autoBlankOnLidClose.toggle()
        updateMonitoring()
    }

    @objc private func toggleKeepOnAcrossRestart() {
        let next = !Preferences.keepOnAcrossRestart
        Preferences.keepOnAcrossRestart = next
        // 有効化時は現在の ON/OFF をそのまま復元意図に反映、無効化時は必ずクリア
        Preferences.restoreOnNextLaunch = next ? isOn : false
        updateUI(force: true)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            logger.error("ログイン項目の切替に失敗しました: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - UI 更新・メニュー

    private func updateUI(force: Bool = false) {
        guard let button = statusItem?.button else { return }
        let isDark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let keepOn = Preferences.keepOnAcrossRestart
        let key = (isOn: isOn, isDark: isDark, keepOn: keepOn)

        if !force, let last = lastRenderedKey, last == key {
            return
        }
        lastRenderedKey = key

        button.image = iconCache.image(isOn: isOn, isDark: isDark)
        if isOn {
            button.toolTip = keepOn
                ? "フタ閉じスリープ: 無効中（再起動後も維持・クリックで解除）"
                : "フタ閉じスリープ: 無効中（クリックで解除）"
        } else {
            button.toolTip = "通常モード（クリックで無効化）"
        }
    }

    private func showMenu() {
        reconcileExternalState()

        let menu = NSMenu()
        let statusTitle: String
        if isTransitioning {
            statusTitle = "切替中…"
        } else if isOn {
            statusTitle = Preferences.keepOnAcrossRestart
                ? "🟠 スリープ無効：ON（フタ閉じOK・再起動維持）"
                : "🟠 スリープ無効：ON（フタ閉じOK）"
        } else {
            statusTitle = "🌙 通常モード：OFF"
        }
        let status = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        let blank = NSMenuItem(title: "画面をすぐ消す", action: #selector(blankDisplays), keyEquivalent: "")
        blank.target = self
        menu.addItem(blank)

        let auto = NSMenuItem(title: "フタを閉じたら画面も消す（ON中のみ）", action: #selector(toggleAutoBlank), keyEquivalent: "")
        auto.target = self
        auto.state = Preferences.autoBlankOnLidClose ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())

        let keepOn = NSMenuItem(title: "再起動後も ON を維持（サーバー向け）", action: #selector(toggleKeepOnAcrossRestart), keyEquivalent: "")
        keepOn.target = self
        keepOn.state = Preferences.keepOnAcrossRestart ? .on : .off
        menu.addItem(keepOn)

        let login = NSMenuItem(title: "ログイン時に自動起動", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Fumin を終了", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil // 戻して次の左クリックをトグルに復帰
    }

    // MARK: - アラート

    private func showSudoersAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "あと1ステップで使えます"
        a.informativeText = """
        スリープ設定を変更する許可がまだありません。
        ターミナルを開いて、次の1行を一度だけ実行してください（「コマンドをコピー」を押すとコピーされます）。

        \(installCmd)
        """
        a.addButton(withTitle: "コマンドをコピー")
        a.addButton(withTitle: "閉じる")
        if a.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(installCmd, forType: .string)
        }
    }

    private func showDisableFailureAlert() {
        let recoveryCmd = "sudo pmset -a disablesleep 0"
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "通常モードへ戻せませんでした"
        a.informativeText = """
        pmset の実行許可が無効になっている可能性があります。
        ターミナルで次のコマンドを実行して通常モードへ戻してください。

        \(recoveryCmd)
        """
        a.addButton(withTitle: "コマンドをコピー")
        a.addButton(withTitle: "閉じる")
        if a.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(recoveryCmd, forType: .string)
        }
    }

    // MARK: - システム通知・終了処理

    @objc private func handleSystemWillPowerOff(_ notification: Notification) {
        // OS の再起動・シャットダウン・ログアウトでは復元意図（restoreOnNextLaunch）を消さない
        logger.info("システムの終了・再起動を検知しました")
        if Thread.isMainThread {
            cleanupForTermination()
        } else {
            DispatchQueue.main.sync { self.cleanupForTermination() }
        }
    }

    @objc private func handleSystemDidWake(_ notification: Notification) {
        lidMonitor.syncCurrentState()
        reconcileExternalState()
    }

    @objc private func quit() {
        // ユーザーがメニューから明示終了した場合は次回自動復元を解除する
        userInitiatedQuit = true
        Preferences.restoreOnNextLaunch = false
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanupForTermination()
    }

    private func cleanupForTermination() {
        guard !hasCleanedUpForTermination else { return }
        hasCleanedUpForTermination = true
        isTerminating = true
        pendingTarget = nil

        lidMonitor.setEnabled(false)
        assertions.deactivate()

        if !Preferences.keepOnAcrossRestart || userInitiatedQuit {
            Preferences.restoreOnNextLaunch = false
        }

        // アプリ非稼働中に disablesleep 1 が残らないよう、同期で通常モードへ戻してから終了する
        let shouldResetPmset = isOn || isTransitioning
        if shouldResetPmset {
            pmsetQueue.sync {
                _ = PmsetRunner.setDisableSleep(false)
            }
        }
        isOn = false
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
