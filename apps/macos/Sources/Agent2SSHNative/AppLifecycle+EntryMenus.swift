import AppKit

@MainActor
struct LifecycleServiceStatus {
    let title: String
    let online: Bool
    let pending: Int

    init(source: Workspace) {
        let service = source.remoteServiceName ?? L("本机服务")
        online = source.available && source.isPresentedService
        let state = online ? L("在线") : L("离线")
        if online, NavigationModule.approvals.isAvailable(in: source) {
            pending = source.approvals.count
            title = "Agent2SSH · \(service) · \(state) · \(L("\(pending) 条待审批"))"
        } else {
            pending = 0
            title = "Agent2SSH · \(service) · \(state)"
        }
    }
}

@MainActor
extension AppLifecycle {
    private enum Entry {
        case window, palette, approvals, settings
    }

    private var lifecycleMenuSource: Workspace { workspace.remoteWorkflow.active ?? workspace }

    var lifecycleServiceStatus: LifecycleServiceStatus {
        LifecycleServiceStatus(source: lifecycleMenuSource)
    }

    @objc func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        populateLifecycleMenu(menu, includesQuit: false)
        return menu
    }

    func populateLifecycleMenu(_ menu: NSMenu, includesQuit: Bool) {
        let source = lifecycleMenuSource
        menu.removeAllItems()
        menu.autoenablesItems = false
        let header = menu.addItem(withTitle: lifecycleServiceStatus.title, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(.separator())
        add(L("显示主窗口"), action: #selector(showLifecycleWindow(_:)), entry: .window)
        add(L("全局命令面板…"), action: #selector(showLifecyclePalette(_:)), entry: .palette)
        add(L("前往待审批"), action: #selector(showLifecycleApprovals(_:)), entry: .approvals)
        add(L("设置"), action: #selector(showLifecycleSettings(_:)), entry: .settings)
        if includesQuit {
            menu.addItem(.separator())
            let quit = menu.addItem(withTitle: L("退出 Agent2SSH"), action: #selector(quitFromLifecycleMenu),
                                    keyEquivalent: "")
            quit.target = self
            quit.isEnabled = !isExitInProgress
        }

        func add(_ title: String, action: Selector, entry: Entry) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = source.instanceToken
            item.isEnabled = entryIsAvailable(entry, source: source, buildingMenu: true)
        }
    }

    private func entryIsAvailable(_ entry: Entry, source: Workspace, buildingMenu: Bool = false) -> Bool {
        guard let window = mainWindow, !isExitInProgress else { return false }
        if let blocker = ModuleNavigationInput.blocker(destination: window),
           !(buildingMenu && blocker == .menu),
           !(entry == .window && blocker == .sheet && window.attachedSheet != nil) {
            return false
        }
        switch entry {
        case .window:
            return true
        case .palette:
            return presentCommandPalette != nil && source.isPresentedService && source.pendingSnippet == nil
        case .approvals:
            return source.isPresentedService && source.pendingSnippet == nil && !source.isCommandPaletteOpen
                && NavigationModule.approvals.isAvailable(in: source)
        case .settings:
            return openSettings != nil && source.pendingSnippet == nil && !source.isCommandPaletteOpen
        }
    }

    @objc private func showLifecycleWindow(_ item: NSMenuItem) { perform(.window, item: item) }
    @objc private func showLifecyclePalette(_ item: NSMenuItem) { perform(.palette, item: item) }
    @objc private func showLifecycleApprovals(_ item: NSMenuItem) { perform(.approvals, item: item) }
    @objc private func showLifecycleSettings(_ item: NSMenuItem) { perform(.settings, item: item) }
    @objc private func quitFromLifecycleMenu() { NSApp.terminate(nil) }

    private func perform(_ entry: Entry, item: NSMenuItem) {
        let instance = item.representedObject as? UUID
        ModuleNavigationInput.afterMenuTracking { [weak self] in
            guard let self else { return }
            let source = lifecycleMenuSource
            guard entryIsAvailable(entry, source: source) else { return }
            switch entry {
            case .window:
                showMainWindow()
            case .settings:
                showMainWindow()
                openSettings?()
            case .palette, .approvals:
                // Keep the service from the menu snapshot while tracking the
                // menu. A changed or replaced service needs a new selection.
                guard instance == source.instanceToken else { return }
                if entry == .palette {
                    openGlobalCommandPalette()
                } else {
                    guard let mainWindow else { return }
                    let request = ModuleNavigationRequest(module: .approvals, scope: ModuleNavigationScope(source),
                                                          destination: mainWindow)
                    showMainWindow()
                    request.send()
                }
            }
        }
    }
}
