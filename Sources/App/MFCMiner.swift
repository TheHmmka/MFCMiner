import AppKit

enum Copy {
    static let russian = Locale.preferredLanguages.first.map { Locale(identifier: $0).languageCode == "ru" } ?? false
    static func text(_ ru: String, _ en: String) -> String { russian ? ru : en }
}

private struct Update: Decodable {
    let state: String
    let height: Int?
    let threads: Int?
    let blocks: Int?
    let hashesPerSecond: UInt64?
    let gpuLoad: Int?
    let log: String?
    let message: String?
}

private enum MiningEngine: String {
    case cpu
    case metal
}

private struct WalletReply: Decodable, Sendable {
    let address: String?
    let recoveryPhrase: String?
    let message: String?

    static func mainnetAddress(_ text: String) -> String? {
        let address = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = #"^mfcx1[023456789acdefghjklmnpqrstuvwxyz]{59}$"#
        return address.range(of: pattern, options: .regularExpression) == nil ? nil : address
    }

    static func request(_ arguments: [String], in root: URL) throws -> Self {
        let process = Process()
        let output = Pipe()
        guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        process.executableURL = resources.appendingPathComponent("Python/bin/python3")
        process.arguments = ["-I", "-B", "-u", resources.appendingPathComponent("Session/miner_session.py").path,
                             root.path] + arguments
        process.currentDirectoryURL = root
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try? output.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return try JSONDecoder().decode(Self.self, from: data)
    }
}

private struct WalletSnapshot: Decodable, Sendable {
    struct Account: Decodable, Sendable {
        let address: String
        let free: String
        let reserved: String
    }

    struct Finalized: Decodable, Sendable {
        let number: Int
    }

    let account: Account
    let finalized: Finalized

    func formattedBalance(for address: String) -> String? {
        guard account.address == address, finalized.number >= 0,
              let free = Self.baseUnits(account.free),
              let reserved = Self.baseUnits(account.reserved) else { return nil }

        let amount = (free + reserved) / Decimal(1_000_000_000_000)
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 12
        return formatter.string(from: NSDecimalNumber(decimal: amount))
    }

    private static func baseUnits(_ text: String) -> Decimal? {
        guard !text.isEmpty, text.utf8.count <= 38,
              text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }
}

@MainActor
private final class Worker {
    let id = UUID()
    let process = Process()
    let control = Pipe()
    let reports = Pipe()
    var buffer = Data()
    var stopRequested = false
    var errorMessage: String?
}

@MainActor
private final class MinerMenu: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MFC Miner", isDirectory: true)
    private let processorCount = max(1, ProcessInfo.processInfo.processorCount)
    private var selected = 2
    private var engine: MiningEngine = .cpu
    private var selectedGpuLoad = 100
    private var manualGpuLoad = 100
    private var gpuSchedule = GPUSchedule()
    private var shouldMine = false
    private var shouldQuit = false
    private var worker: Worker?
    private var state = Copy.text("Майнинг остановлен", "Mining stopped")
    private var isMining = false
    private var lastLog: URL?
    private var foundBlocks: Int?
    private var hashesPerSecond: UInt64?
    private var payoutAddress: String?
    private var walletBusy = false
    private var balanceGeneration = UUID()
    private var lastBalance: (address: String, text: String)?
    private var balanceRequest: URLSessionDataTask?
    private var nextBalanceRefresh = -Double.infinity
    private var menuIsOpen = false
    private var gpuTemperatureRequestInFlight = false
    private var verificationSamples = CommandLine.arguments.contains("--verify-live") ? 3 : 0
    private let walletSession = URLSession(configuration: .ephemeral)

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let status = NSMenuItem()
    private let balance = NSMenuItem(title: Copy.text("Баланс · загрузка…", "Balance · loading…"), action: nil, keyEquivalent: "")
    private let blockCount = NSMenuItem()
    private let hashrate = NSMenuItem()
    private let gpuStatus = NSMenuItem(title: "GPU · температура…", action: nil, keyEquivalent: "")
    private let toggle = NSMenuItem()
    private let device = NSMenuItem()
    private let threads = NSMenuItem()
    private let log = NSMenuItem()
    private let wallet = NSMenuItem()
    private let walletMenu = NSMenu()
    private let createWallet = NSMenuItem(title: Copy.text("Создать кошелёк…", "Create wallet…"), action: #selector(makeWallet), keyEquivalent: "")
    private let linkWallet = NSMenuItem(title: Copy.text("Подключить кошелёк…", "Connect wallet…"), action: #selector(connectWallet), keyEquivalent: "")
    private let copyWallet = NSMenuItem(title: Copy.text("Скопировать адрес", "Copy address"), action: #selector(copyWalletAddress), keyEquivalent: "")
    private let threadMenu = NSMenu()
    private let deviceMenu = NSMenu()
    private let cpuDevice = NSMenuItem(title: "CPU", action: #selector(selectDevice(_:)), keyEquivalent: "")
    private let metalDevice = NSMenuItem(title: "Metal (GPU)", action: #selector(selectDevice(_:)), keyEquivalent: "")
    private let gpuLoadMenuItem = NSMenuItem()
    private let gpuLoadMenu = NSMenu()
    private let gpuScheduleItem = NSMenuItem(title: Copy.text("Расписание GPU…", "GPU schedule…"),
                                             action: #selector(configureGPUSchedule), keyEquivalent: "")

    private var preference: URL {
        root.appendingPathComponent("selected-threads")
    }

    private var devicePreference: URL {
        root.appendingPathComponent("selected-device")
    }

    private var payoutPreference: URL {
        root.appendingPathComponent("payout-address")
    }

    private var gpuLoadPreference: URL {
        root.appendingPathComponent("selected-gpu-load")
    }

    private var gpuSchedulePreference: URL {
        root.appendingPathComponent("gpu-schedule.json")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("logs", isDirectory: true),
                                                  withIntermediateDirectories: true)
        payoutAddress = storedPayoutAddress()
        if let text = try? String(contentsOf: preference, encoding: .utf8),
           let saved = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           (1...processorCount).contains(saved) {
            selected = saved
        } else {
            selected = min(2, processorCount)
        }
        if let text = try? String(contentsOf: devicePreference, encoding: .utf8),
           let saved = MiningEngine(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            engine = saved
        }
        if let text = try? String(contentsOf: gpuLoadPreference, encoding: .utf8),
           let saved = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           GPUSchedule.loadLevels.contains(saved) {
            manualGpuLoad = saved
        }
        if let data = try? Data(contentsOf: gpuSchedulePreference),
           let saved = try? JSONDecoder().decode(GPUSchedule.self, from: data), saved.isValid {
            gpuSchedule = saved
        }

        menu.autoenablesItems = false
        menu.delegate = self
        status.isEnabled = false
        balance.isEnabled = false
        blockCount.isEnabled = false
        hashrate.isEnabled = false
        hashrate.toolTip = Copy.text("Средняя скорость хеширования за 5 секунд", "Average hashrate over 5 seconds")
        gpuStatus.isEnabled = false
        gpuStatus.toolTip = Copy.text("Максимум по доступным датчикам GPU и оценка нагрева macOS",
                                      "Maximum available GPU sensor and macOS thermal state")
        toggle.target = self
        toggle.action = #selector(toggleMining)
        device.submenu = deviceMenu
        deviceMenu.autoenablesItems = false
        cpuDevice.tag = 0
        metalDevice.tag = 1
        cpuDevice.target = self
        metalDevice.target = self
        deviceMenu.addItem(cpuDevice)
        deviceMenu.addItem(metalDevice)
        gpuLoadMenuItem.submenu = gpuLoadMenu
        gpuLoadMenu.autoenablesItems = false
        for load in GPUSchedule.loadLevels {
            let item = NSMenuItem(title: "\(load)%", action: #selector(selectGPULoad(_:)), keyEquivalent: "")
            item.tag = load
            item.target = self
            item.toolTip = Copy.text("Майнер считает примерно \(load)% времени",
                                     "The miner runs for about \(load)% of the time")
            gpuLoadMenu.addItem(item)
        }
        gpuScheduleItem.target = self
        log.title = Copy.text("Открыть журнал", "Open log")
        log.target = self
        log.action = #selector(openLog)
        threads.submenu = threadMenu
        wallet.submenu = walletMenu
        walletMenu.autoenablesItems = false
        for item in [createWallet, linkWallet, copyWallet] {
            item.target = self
            walletMenu.addItem(item)
        }
        threadMenu.autoenablesItems = false
        for count in 1...processorCount {
            let item = NSMenuItem(title: "\(count)", action: #selector(selectThreads(_:)), keyEquivalent: "")
            item.tag = count
            item.target = self
            threadMenu.addItem(item)
        }

        menu.addItem(status)
        menu.addItem(hashrate)
        menu.addItem(gpuStatus)
        menu.addItem(balance)
        menu.addItem(blockCount)
        menu.addItem(.separator())
        menu.addItem(toggle)
        menu.addItem(device)
        menu.addItem(gpuLoadMenuItem)
        menu.addItem(gpuScheduleItem)
        menu.addItem(threads)
        menu.addItem(wallet)
        menu.addItem(.separator())
        menu.addItem(log)
        let quit = NSMenuItem(title: "Выйти из MFC Miner", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = menu
        syncGPULoad()
        refresh()
        updateGPUTemperature(force: true)
        refreshBalance()

        let balanceTimer = Timer(timeInterval: 15, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.worker != nil || self.menuIsOpen else { return }
                self.refreshBalance()
            }
        }
        RunLoop.main.add(balanceTimer, forMode: .common)
        RunLoop.main.add(balanceTimer, forMode: .eventTracking)
        let gpuTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            DispatchQueue.main.async {
                self?.syncGPULoad()
                self?.updateGPUTemperature()
            }
        }
        RunLoop.main.add(gpuTimer, forMode: .common)
        RunLoop.main.add(gpuTimer, forMode: .eventTracking)
        RunLoop.main.add(gpuTimer, forMode: .modalPanel)
        if CommandLine.arguments.contains("--start-mining") {
            toggleMining()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        syncGPULoad()
        updateGPUTemperature()
        refreshBalance()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    private func updateGPUTemperature(force: Bool = false) {
        guard force || menuIsOpen || worker != nil, !gpuTemperatureRequestInFlight else { return }
        gpuTemperatureRequestInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let temperature = mfcReadGPUTemperature()
            let thermal = ProcessInfo.processInfo.thermalState
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.gpuTemperatureRequestInFlight = false
                    self.showGPUTemperature(temperature, thermal: thermal)
                }
            }
        }
    }

    private func showGPUTemperature(_ temperature: Double, thermal: ProcessInfo.ThermalState) {
        let value = temperature.isFinite ? "\(Int(temperature.rounded())) °C" :
            Copy.text("температура недоступна", "temperature unavailable")
        gpuStatus.title = "GPU · \(value) · \(Self.thermalStateLabel(thermal))"
    }

    private static func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return Copy.text("нагрев в норме", "thermal state normal")
        case .fair: return Copy.text("нагрев слегка повышен", "thermal state elevated")
        case .serious: return Copy.text("высокий нагрев", "thermal state serious")
        case .critical: return Copy.text("критический нагрев", "thermal state critical")
        @unknown default: return Copy.text("состояние нагрева недоступно", "thermal state unavailable")
        }
    }

    private func refreshBalance() {
        let now = ProcessInfo.processInfo.systemUptime
        guard balanceRequest == nil, now >= nextBalanceRefresh else { return }
        nextBalanceRefresh = now + 10

        guard let address = payoutAddress,
              let url = URL(string: "https://mf.life/api/mainnet-explorer/accounts/\(address)?limit=1") else {
            balance.title = Copy.text("Баланс · выбери кошелёк", "Balance · choose a wallet")
            return
        }
        let generation = balanceGeneration
        if lastBalance?.address != address {
            lastBalance = nil
            balance.title = Copy.text("Баланс · загрузка…", "Balance · loading…")
        }

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        balanceRequest = walletSession.dataTask(with: request) { [weak self] data, response, _ in
            var latest: String?
            if let http = response as? HTTPURLResponse, http.statusCode == 200,
               let data, let snapshot = try? JSONDecoder().decode(WalletSnapshot.self, from: data) {
                latest = snapshot.formattedBalance(for: address)
            }
            let result = latest
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                DispatchQueue.main.async {
                    guard let self, self.balanceGeneration == generation else { return }
                    self.showBalance(result, for: address)
                }
            }
        }
        balanceRequest?.resume()
    }

    private func showBalance(_ text: String?, for address: String) {
        balanceRequest = nil
        if let text {
            lastBalance = (address, text)
            balance.title = Copy.text("Баланс · \(text) MFC", "Balance · \(text) MFC")
            balance.toolTip = Copy.text("Баланс по подтверждённым блокам Main Net", "Balance from finalized Main Net blocks")
            if verificationSamples > 0, isMining, let foundBlocks {
                let uptime = ProcessInfo.processInfo.systemUptime
                let sample = "MFC_LIVE_CHECK time=\(uptime) threads=\(selected) balance=\(text) blocks=\(foundBlocks)\n"
                FileHandle.standardError.write(Data(sample.utf8))
                verificationSamples -= 1
            }
        } else if let lastBalance, lastBalance.address == address {
            balance.title = Copy.text("Баланс · \(lastBalance.text) MFC (ранее)", "Balance · \(lastBalance.text) MFC (previous)")
            balance.toolTip = Copy.text("Обозреватель Main Net сейчас недоступен", "Main Net explorer is unavailable")
        } else {
            balance.title = Copy.text("Баланс · недоступен", "Balance · unavailable")
            balance.toolTip = Copy.text("Обозреватель Main Net сейчас недоступен", "Main Net explorer is unavailable")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard worker != nil else { return .terminateNow }
        shouldQuit = true
        shouldMine = false
        stopWorker()
        return .terminateLater
    }

    @objc private func toggleMining() {
        guard shouldMine || (payoutAddress != nil && !walletBusy) else { return }
        shouldMine.toggle()
        if shouldMine {
            startWorker()
        } else {
            stopWorker()
        }
    }

    @objc private func selectThreads(_ item: NSMenuItem) {
        guard engine == .cpu else { return }
        let count = item.tag
        guard count != selected, (1...processorCount).contains(count) else { return }
        do {
            try "\(count)\n".write(to: preference, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = Copy.text("Не удалось сохранить число потоков", "Could not save thread count")
            alert.runModal()
            return
        }
        selected = count
        if let worker, !worker.stopRequested {
            do {
                try worker.control.fileHandleForWriting.write(contentsOf: Data("\(count)\n".utf8))
            } catch {
                state = Copy.text("Не удалось изменить число потоков", "Could not change thread count")
            }
        }
        refresh()
    }

    @objc private func selectDevice(_ item: NSMenuItem) {
        guard worker == nil, !shouldQuit else { return }
        let next: MiningEngine = item.tag == 1 ? .metal : .cpu
        guard next != engine else { return }
        do {
            try "\(next.rawValue)\n".write(to: devicePreference, atomically: true, encoding: .utf8)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = Copy.text("Не удалось сохранить устройство", "Could not save device")
            alert.runModal()
            return
        }
        engine = next
        syncGPULoad()
        refresh()
    }

    @objc private func selectGPULoad(_ item: NSMenuItem) {
        let load = item.tag
        guard engine == .metal, !shouldQuit, worker?.stopRequested != true,
              GPUSchedule.loadLevels.contains(load) else { return }
        let now = Date()
        syncGPULoad(at: now)
        guard load != selectedGpuLoad else { return }
        do {
            if let period = gpuSchedule.period(at: now) {
                var updated = gpuSchedule
                updated.overridePeriodStart = period.start
                updated.overrideLoad = load
                try saveGPUSchedule(updated)
            } else {
                try "\(load)\n".write(to: gpuLoadPreference, atomically: true, encoding: .utf8)
                manualGpuLoad = load
            }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = Copy.text("Не удалось сохранить нагрузку GPU", "Could not save GPU load")
            alert.runModal()
            return
        }
        syncGPULoad(at: now)
    }

    @objc private func configureGPUSchedule() {
        guard engine == .metal, !shouldQuit, !walletBusy,
              var updated = editGPUSchedule(gpuSchedule), updated != gpuSchedule else { return }
        updated.overridePeriodStart = nil
        updated.overrideLoad = nil
        do {
            try saveGPUSchedule(updated)
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = Copy.text("Не удалось сохранить расписание GPU", "Could not save GPU schedule")
            alert.runModal()
            return
        }
        syncGPULoad()
        refresh()
    }

    private func saveGPUSchedule(_ schedule: GPUSchedule) throws {
        let data = try JSONEncoder().encode(schedule)
        try data.write(to: gpuSchedulePreference, options: .atomic)
        gpuSchedule = schedule
    }

    private func syncGPULoad(at now: Date = Date()) {
        guard engine == .metal, !shouldQuit, worker?.stopRequested != true else { return }
        let load = gpuSchedule.period(at: now).map { gpuSchedule.load(in: $0) } ?? manualGpuLoad
        guard load != selectedGpuLoad else { return }
        if let worker {
            do {
                try worker.control.fileHandleForWriting.write(contentsOf: Data("\(load)\n".utf8))
            } catch {
                state = Copy.text("Не удалось изменить нагрузку GPU", "Could not change GPU load")
                refresh()
                return
            }
        }
        selectedGpuLoad = load
        hashesPerSecond = nil
        refresh()
    }

    private func storedPayoutAddress() -> String? {
        let files = FileManager.default
        guard (try? files.attributesOfItem(atPath: payoutPreference.path)[.type] as? FileAttributeType)
                == .typeRegular,
              let text = try? String(contentsOf: payoutPreference, encoding: .utf8) else { return nil }
        return WalletReply.mainnetAddress(text)
    }

    private func savePayoutAddress(_ address: String) throws {
        try "\(address)\n".write(to: payoutPreference, atomically: true, encoding: .utf8)
        payoutAddress = address
        balanceGeneration = UUID()
        balanceRequest?.cancel()
        balanceRequest = nil
        lastBalance = nil
        nextBalanceRefresh = -.infinity
        refreshBalance()
    }

    @objc private func makeWallet() {
        guard worker == nil, !walletBusy else { return }
        configureWallet(address: nil)
    }

    @objc private func connectWallet() {
        guard worker == nil, !walletBusy else { return }
        let alert = NSAlert()
        alert.messageText = Copy.text("Подключить кошелёк", "Connect wallet")
        alert.informativeText = Copy.text("Вставь публичный адрес MFC Main Net для наград и баланса.",
                                          "Enter a public MFC Main Net address for rewards and balance.")
        let addressField = NSTextField(string: "")
        addressField.placeholderString = "mfcx1…"
        addressField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        addressField.frame = NSRect(x: 0, y: 0, width: 460, height: addressField.intrinsicContentSize.height)
        addressField.setAccessibilityLabel("Публичный адрес MFC Main Net")
        alert.accessoryView = addressField
        alert.window.initialFirstResponder = addressField
        alert.addButton(withTitle: Copy.text("Подключить", "Connect"))
        alert.addButton(withTitle: Copy.text("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let address = WalletReply.mainnetAddress(addressField.stringValue) else {
            showWalletMessage(Copy.text("Проверь адрес кошелька", "Check the wallet address"),
                              detail: Copy.text("Адрес Main Net начинается с mfcx1.", "A Main Net address starts with mfcx1."))
            return
        }
        configureWallet(address: address)
    }

    @objc private func copyWalletAddress() {
        guard let payoutAddress else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payoutAddress, forType: .string)
    }

    private func configureWallet(address requestedAddress: String?) {
        walletBusy = true
        refresh()
        let arguments = requestedAddress.map { ["--check-wallet", $0] } ?? ["--create-wallet"]
        let root = root
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = try? WalletReply.request(arguments, in: root)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.walletBusy = false
                self.refresh()
                guard let reply else {
                    self.showWalletMessage(Copy.text("Настройка кошелька прервалась", "Wallet setup stopped"), detail: Copy.text("Попробуй ещё раз.", "Try again."))
                    return
                }
                guard let address = reply.address.flatMap(WalletReply.mainnetAddress) else {
                    self.showWalletMessage(Copy.text("Настройка кошелька прервалась", "Wallet setup stopped"), detail: reply.message ?? Copy.text("Попробуй ещё раз.", "Try again."))
                    return
                }
                if requestedAddress == nil {
                    guard let phrase = reply.recoveryPhrase else {
                        self.showWalletMessage(Copy.text("Не удалось создать кошелёк", "Could not create wallet"), detail: Copy.text("Попробуй ещё раз.", "Try again."))
                        return
                    }
                    guard self.confirmRecoveryPhrase(phrase) else { return }
                }
                do {
                    try self.savePayoutAddress(address)
                } catch {
                    self.showWalletMessage(Copy.text("Не удалось сохранить адрес", "Could not save address"), detail: Copy.text("Проверь доступ к папке MFC.", "Check access to the application data folder."))
                }
            }
        }
    }

    private func confirmRecoveryPhrase(_ phrase: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = Copy.text("Фраза восстановления", "Recovery phrase")
        alert.informativeText = Copy.text("Запиши 12 слов по порядку. Фраза показывается один раз и понадобится для доступа к монетам.",
                                          "Write down the 12 words in order. This phrase is shown once and is needed to access your coins.")
        let words = NSTextField(wrappingLabelWithString: phrase)
        words.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        words.isSelectable = true
        words.preferredMaxLayoutWidth = 390
        words.frame = NSRect(x: 0, y: 0, width: 390, height: words.fittingSize.height)
        words.setAccessibilityLabel(Copy.text("Фраза восстановления кошелька", "Wallet recovery phrase"))
        alert.accessoryView = words
        alert.addButton(withTitle: Copy.text("Фраза сохранена", "Phrase saved")).keyEquivalent = ""
        alert.addButton(withTitle: Copy.text("Отмена", "Cancel"))
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func showWalletMessage(_ title: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: Copy.text("ОК", "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func openLog() {
        if let lastLog {
            NSWorkspace.shared.open(lastLog)
        }
    }

    private func startWorker() {
        guard worker == nil, let payoutAddress else { return }
        syncGPULoad()
        let newWorker = Worker()
        let id = newWorker.id
        guard let resources = Bundle.main.resourceURL else {
            state = Copy.text("Ресурсы майнера не найдены", "Miner resources not found")
            shouldMine = false
            refresh()
            return
        }
        newWorker.process.executableURL = resources.appendingPathComponent("Python/bin/python3")
        var arguments = [
            "-I", "-B", "-u", resources.appendingPathComponent("Session/miner_session.py").path,
            root.path, "\(selected)", payoutAddress,
        ]
        if engine == .metal {
            let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/MFCMetalMiner")
            arguments += ["--metal", helper.path, "\(selectedGpuLoad)"]
        }
        newWorker.process.arguments = arguments
        newWorker.process.currentDirectoryURL = root
        newWorker.process.standardInput = newWorker.control
        newWorker.process.standardOutput = newWorker.reports
        newWorker.process.standardError = newWorker.reports

        newWorker.reports.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let bytes = handle.availableData
            if bytes.isEmpty {
                handle.readabilityHandler = nil
            }
            RunLoop.main.perform(inModes: [.common, .eventTracking]) { [weak self] in
                DispatchQueue.main.async {
                    self?.receive(bytes, from: id)
                }
            }
        }
        newWorker.process.terminationHandler = { [weak self] process in
            let code = process.terminationStatus
            RunLoop.main.perform(inModes: [.common, .eventTracking, .modalPanel]) { [weak self] in
                DispatchQueue.main.async {
                    self?.workerEnded(id: id, code: code)
                }
            }
        }
        worker = newWorker
        foundBlocks = 0
        hashesPerSecond = nil
        isMining = false
        state = Copy.text("Подключение к Main Net", "Connecting to Main Net")
        refresh()
        do {
            try newWorker.process.run()
            try? newWorker.reports.fileHandleForWriting.close()
        } catch {
            newWorker.reports.fileHandleForReading.readabilityHandler = nil
            worker = nil
            shouldMine = false
            state = Copy.text("Не удалось запустить майнер", "Could not start miner")
            refresh()
        }
    }

    private func stopWorker() {
        guard let worker, !worker.stopRequested else {
            refresh()
            return
        }
        worker.stopRequested = true
        isMining = false
        try? worker.control.fileHandleForWriting.close()
        refresh()
    }

    private func receive(_ data: Data, from id: UUID) {
        guard !data.isEmpty, let worker, worker.id == id else { return }
        worker.buffer.append(data)
        while let delimiter = worker.buffer.firstIndex(of: 10) {
            let line = Data(worker.buffer[..<delimiter])
            worker.buffer.removeSubrange(...delimiter)
            if let update = try? JSONDecoder().decode(Update.self, from: line) {
                switch update.state {
                case "connecting":
                    isMining = false
                    state = Copy.text("Подключение к Main Net", "Connecting to Main Net")
                case "syncing":
                    isMining = false
                    state = update.height.map {
                        Copy.text("Синхронизация · блок #\($0)", "Syncing · block #\($0)")
                    } ?? Copy.text("Синхронизация", "Syncing")
                case "mining":
                    isMining = true
                    if let active = update.threads {
                        state = Copy.text("Майнинг · \(active) \(threadLabel(active))",
                                          "Mining · \(active) \(threadLabelEnglish(active))")
                    } else if engine == .metal {
                        state = Copy.text("Майнинг · Metal (GPU)", "Mining · Metal (GPU)")
                    }
                case "error": worker.errorMessage = update.message
                default: break
                }
                if update.state == "mining" {
                    hashesPerSecond = engine == .metal && update.gpuLoad != selectedGpuLoad
                        ? nil : update.hashesPerSecond
                } else {
                    hashesPerSecond = nil
                }
                if let blocks = update.blocks, blocks >= 0 {
                    let before = foundBlocks ?? 0
                    foundBlocks = blocks
                    if blocks > before {
                        refreshBalance()
                    }
                }
                if let file = update.log, file == URL(fileURLWithPath: file).lastPathComponent {
                    lastLog = root.appendingPathComponent("logs").appendingPathComponent(file)
                }
            }
        }
        if worker.buffer.count > 16_384 {
            worker.buffer.removeAll()
        }
        refresh()
    }

    private func workerEnded(id: UUID, code: Int32) {
        guard let previous = worker, previous.id == id else { return }
        previous.reports.fileHandleForReading.readabilityHandler = nil
        worker = nil
        if shouldQuit {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        shouldMine = false
        isMining = false
        state = previous.stopRequested ? Copy.text("Майнинг остановлен", "Mining stopped") :
            previous.errorMessage ?? Copy.text("Майнер завершился (код \(code))", "Miner exited (code \(code))")
        refresh()
    }

    private func refresh() {
        let stopping = worker?.stopRequested == true
        status.title = stopping ? Copy.text("Остановка майнера", "Stopping miner") : state
        if worker != nil, !stopping, isMining {
            if let hashesPerSecond {
                let rate = String(format: "%.1f", locale: Locale(identifier: "ru_RU"),
                                  Double(hashesPerSecond) / 1_000_000)
                hashrate.title = Copy.text("Хешрейт · \(rate) МХ/с", "Hashrate · \(rate) MH/s")
            } else {
                hashrate.title = Copy.text("Хешрейт · замер…", "Hashrate · measuring…")
            }
        } else {
            hashrate.title = Copy.text("Хешрейт · —", "Hashrate · —")
        }
        blockCount.isHidden = foundBlocks == nil
        if let foundBlocks {
            let period = worker == nil ? "за последний сеанс" : "за сеанс"
            blockCount.title = Copy.text("Блоки \(period) · \(foundBlocks)", "Blocks \(period) · \(foundBlocks)")
            blockCount.toolTip = Copy.text("Блоки, найденные локальным узлом. Награда начисляется после 10 блоков.",
                                           "Blocks found by the local node. Rewards are credited after 10 blocks.")
        }
        toggle.title = shouldMine ? Copy.text("Остановить майнинг", "Stop mining") : Copy.text("Запустить майнинг", "Start mining")
        toggle.isEnabled = !shouldQuit && !stopping && (worker != nil || (payoutAddress != nil && !walletBusy))
        device.title = Copy.text("Устройство · \(engine == .metal ? "Metal (GPU)" : "CPU")",
                                 "Device · \(engine == .metal ? "Metal (GPU)" : "CPU")")
        device.isEnabled = !shouldQuit && worker == nil && !walletBusy
        cpuDevice.state = engine == .cpu ? .on : .off
        metalDevice.state = engine == .metal ? .on : .off
        gpuLoadMenuItem.title = Copy.text("Нагрузка GPU · \(selectedGpuLoad)%", "GPU load · \(selectedGpuLoad)%")
        gpuLoadMenuItem.isHidden = engine != .metal
        gpuLoadMenuItem.isEnabled = !shouldQuit && !walletBusy && worker?.stopRequested != true
        for item in gpuLoadMenu.items {
            item.state = item.tag == selectedGpuLoad ? .on : .off
        }
        gpuScheduleItem.isHidden = engine != .metal
        gpuScheduleItem.isEnabled = gpuLoadMenuItem.isEnabled
        if gpuSchedule.enabled {
            let day = GPUSchedule.timeLabel(gpuSchedule.dayStart)
            let night = GPUSchedule.timeLabel(gpuSchedule.nightStart)
            gpuScheduleItem.title = Copy.text("Расписание GPU · \(day)–\(night)…", "GPU schedule · \(day)–\(night)…")
            gpuScheduleItem.toolTip = Copy.text("Днём \(gpuSchedule.dayLoad)%, ночью 100%. Ручной выбор действует до смены периода.",
                                                 "Day \(gpuSchedule.dayLoad)%, night 100%. Manual choice lasts until the period changes.")
        } else {
            gpuScheduleItem.title = Copy.text("Расписание GPU…", "GPU schedule…")
            gpuScheduleItem.toolTip = Copy.text("Настроить автоматическое переключение нагрузки GPU.", "Configure automatic GPU load switching.")
        }
        if let payoutAddress {
            wallet.title = Copy.text("Кошелёк · \(payoutAddress.prefix(10))…\(payoutAddress.suffix(6))",
                                     "Wallet · \(payoutAddress.prefix(10))…\(payoutAddress.suffix(6))")
        } else {
            wallet.title = Copy.text("Кошелёк", "Wallet")
        }
        wallet.toolTip = payoutAddress
        let canSetWallet = worker == nil && !walletBusy && !shouldQuit
        for item in [createWallet, linkWallet] {
            item.isEnabled = canSetWallet
            item.toolTip = worker == nil ? nil : Copy.text("Останови майнинг, чтобы сменить адрес для наград.", "Stop mining to change the reward address.")
        }
        copyWallet.isEnabled = payoutAddress != nil
        threads.title = Copy.text("Потоки · \(selected)", "Threads · \(selected)")
        threads.isHidden = engine == .metal
        threads.isEnabled = !shouldQuit && engine == .cpu
        for item in threadMenu.items {
            item.state = item.tag == selected ? .on : .off
        }
        log.isEnabled = lastLog != nil
        let image = NSImage(systemSymbolName: shouldMine ? "hammer.fill" : "hammer", accessibilityDescription: "MFC Miner")
        if let button = statusItem.button {
            image?.isTemplate = true
            button.image = image
            button.title = image == nil ? "MFC" : ""
            button.toolTip = status.title
            button.setAccessibilityLabel("MFC Miner")
        }
    }

    private func threadLabel(_ count: Int) -> String {
        if (11...14).contains(count % 100) { return "потоков" }
        switch count % 10 {
        case 1: return "поток"
        case 2...4: return "потока"
        default: return "потоков"
        }
    }

    private func threadLabelEnglish(_ count: Int) -> String {
        count == 1 ? "thread" : "threads"
    }
}

@main
struct MFCMiner {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = MinerMenu()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }
}
