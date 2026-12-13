import AppKit
import Foundation
import SwiftUI

private final class DesktopWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private struct BlurTransition {
    let from: Double
    let to: Double
    let duration: CFTimeInterval
    let overlays: [CALayer]
    var start: CFTimeInterval
    var reversed = false

    mutating func reverse(at now: CFTimeInterval) {
        let elapsed = min(duration, max(0, now - start))
        start = now - (duration - elapsed)
        reversed.toggle()
    }
}

final class Display {
    let key: String
    var window: NSWindow?
    var backdrops: [NSWindow] = []

    func syncBackdrops() {
        let base = window?.contentView?.layer?.contents
        let image = transition?.reversed == false ? transition?.overlays.last?.contents : base
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for win in backdrops { win.contentView?.layer?.contents = image }
        CATransaction.commit()
    }

    var imageIndex = 0
    var renderGen = 0
    var shuffled: [URL]
    var slides: [Slide] = []
    var aspect: CGFloat?
    var renderedSlide: Slide?
    var renderedSigma: Double = 0
    fileprivate var transition: BlurTransition?

    init(key: String, shuffled: [URL]) {
        self.key = key
        self.shuffled = shuffled
    }
}

final class WallpaperController: NSObject, NSMenuDelegate {
    private var images: [URL]
    private var aspects: [URL: CGFloat]
    private var displays: [String: Display] = [:]
    private var order: [String] = []
    private var blurEnabled = false
    private var blurAmount: Double
    private var shuffleEnabled = true
    private let renderer = SlideRenderer()
    private let hotkeys = HotkeyManager()
    private let http = HTTPServer()
    private let renderQueue = DispatchQueue(label: "wp.render", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let scanQueue = DispatchQueue(label: "wp.scan", qos: .userInitiated)
    private var scanGen = 0
    private var blurWork: DispatchWorkItem?
    private var desktopClickWork: DispatchWorkItem?
    private var lastSourcePaths: [String]

    private var statusItem: NSStatusItem!
    private var blurMenuItem: NSMenuItem!
    private var shuffleMenuItem: NSMenuItem!
    private var autoCycleMenuItem: NSMenuItem!
    private var globalMonitor: Any?
    private var autoCycleTimer: Timer?
    private var settingsWindow: NSWindow?
    private let state: AppState
    private let sourcesOverridden: Bool
    private let envPort = ProcessInfo.processInfo.environment["PORT"].flatMap { UInt16($0) }
    private var connected: [Display] { order.compactMap { displays[$0] } }

    init(images: [URL], state: AppState, sourcesOverridden: Bool) {
        self.images = images
        self.aspects = readAspects(images)
        self.blurAmount = state.blurAmount
        self.lastSourcePaths = state.enabledSourcePaths
        self.state = state
        self.sourcesOverridden = sourcesOverridden
        super.init()
        syncScreens()
        setupMenu()
        setupMonitors()
        hotkeys.onPress = { [weak self] in self?.perform($0) }
        http.onState = { [weak self] in self?.state.httpState = $0 }
        http.onRequest = { [weak self] path, cur in
            let map: [String: HotkeyAction] = [
                "/next": cur ? .nextCurrentDisplay : .next,
                "/prev": cur ? .prevCurrentDisplay : .prev,
                "/blur": .toggleBlur,
                "/auto-cycle": .toggleAutoCycle,
            ]
            if let a = map[path] { self?.perform(a) }
        }
        state.onChange = { [weak self] in self?.handleSettingChange($0) }
        applyAutoCycle()
        if let envPort { http.start(port: envPort) } else { applyHTTPSetting() }
        applyHotkeys()
    }

    deinit {
        if let m = globalMonitor { NSEvent.removeMonitor(m) }
        autoCycleTimer?.invalidate()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private func currentSlide(for d: Display) -> Slide? {
        d.slides.isEmpty ? nil : d.slides[d.imageIndex % d.slides.count]
    }

    private func rebuildSlides(for d: Display) {
        let showing = currentSlide(for: d)?.first
        d.slides = buildSlides(shuffleEnabled ? d.shuffled : images, aspects: aspects, screenAspect: d.aspect ?? 16.0 / 9.0)
        d.imageIndex = showing.flatMap { u in d.slides.firstIndex { $0.contains(u) } } ?? 0
    }

    private func removeImages(_ urls: Set<URL>) {
        let removed = urls.intersection(images)
        guard !removed.isEmpty else { return }
        for u in removed {
            fputs("wp: not found: \(u.path)\n", stderr)
            aspects.removeValue(forKey: u)
        }
        images.removeAll { removed.contains($0) }
        renderer.clearCache()
        for d in displays.values {
            let s = d.slides
            let showing = (0..<s.count).lazy.compactMap { s[(d.imageIndex + $0) % s.count].first { !removed.contains($0) } }.first
            d.shuffled.removeAll { removed.contains($0) }
            rebuildSlides(for: d)
            d.imageIndex = showing.flatMap { u in d.slides.firstIndex { $0.contains(u) } } ?? 0
        }
    }

    @objc private func screensChanged() { syncScreens() }

    private func stableKey(for screen: NSScreen) -> String {
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return screen.localizedName }
        let v = CGDisplayVendorNumber(id)
        let m = CGDisplayModelNumber(id)
        let s = CGDisplaySerialNumber(id)
        return (v != 0 || m != 0 || s != 0) ? "\(v)-\(m)-\(s)" : screen.localizedName
    }

    private func syncScreens() {
        var newOrder: [String] = []
        for screen in NSScreen.screens {
            let key = stableKey(for: screen)
            newOrder.append(key)
            let d = displays[key] ?? {
                let d = Display(key: key, shuffled: images.shuffled())
                displays[key] = d
                return d
            }()
            let aspect = screen.frame.width / screen.frame.height
            if d.aspect != aspect {
                d.aspect = aspect
                rebuildSlides(for: d)
            }
            if let win = d.window {
                win.setFrame(screen.frame, display: false)
                win.contentView?.setFrameSize(screen.frame.size)
            } else {
                let win = DesktopWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
                win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) - 1)
                win.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
                win.backgroundColor = .black
                win.isOpaque = true
                win.isReleasedWhenClosed = false
                let v = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
                v.wantsLayer = true
                v.layer?.contentsGravity = .resizeAspectFill
                v.layer?.masksToBounds = true
                v.autoresizingMask = [.width, .height]
                win.contentView = v
                win.setFrame(screen.frame, display: false)
                win.orderFrontRegardless()
                d.window = win
            }
            for backdrop in d.backdrops { backdrop.setFrame(screen.frame, display: false) }
        }
        let active = Set(newOrder)
        for d in displays.values where !active.contains(d.key) {
            d.window?.orderOut(nil)
            d.window = nil
            d.backdrops.forEach { $0.close() }
            d.backdrops.removeAll()
            d.transition = nil
        }
        order = newOrder
        spaceChanged()
        updateImages()
    }

    // Keyboard transitions can omit the all-Spaces window until the slide ends.
    // Leave a copy of the rendered image in each visited desktop's window stack.
    @objc private func spaceChanged() {
        for d in connected {
            guard let main = d.window else { continue }
            let local = d.backdrops.filter(\.isOnActiveSpace)
            if !local.isEmpty {
                // Removing a Space can move its windows onto an existing desktop.
                for extra in local.dropFirst() {
                    extra.close()
                    d.backdrops.removeAll { $0 === extra }
                }
                continue
            }
            let win = DesktopWindow(contentRect: main.frame, styleMask: .borderless, backing: .buffered, defer: false)
            win.level = NSWindow.Level(rawValue: main.level.rawValue - 1)
            win.collectionBehavior = [.stationary, .ignoresCycle, .fullScreenNone]
            win.ignoresMouseEvents = true
            win.isReleasedWhenClosed = false
            win.backgroundColor = .black
            win.contentView?.wantsLayer = true
            win.contentView?.layer?.contentsGravity = .resizeAspectFill
            win.contentView?.layer?.masksToBounds = true
            win.setFrame(main.frame, display: false)
            d.backdrops.append(win)
            d.syncBackdrops()
            win.orderFrontRegardless()
            if !win.isOnActiveSpace {
                win.close()
                d.backdrops.removeLast()
            }
        }
    }

    private func apply(_ cg: CGImage, to win: NSWindow?, duration: CFTimeInterval = 0.6) {
        guard let layer = win?.contentView?.layer else { return }
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        if duration <= 0 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = cg
            CATransaction.commit()
            return
        }
        let t = CATransition()
        t.duration = duration
        t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(t, forKey: "transition")
        layer.contents = cg
    }

    private func applyFrames(_ frames: [CGImage], to display: Display, slide: Slide, sigma: Double, duration: CFTimeInterval) {
        let from = display.renderedSigma
        let animateBlur = display.renderedSlide == slide && from != sigma && duration > 0
        display.renderedSlide = slide
        display.renderedSigma = sigma
        display.transition = nil
        guard let base = display.window?.contentView?.layer else { return }
        guard animateBlur else {
            if let last = frames.last { apply(last, to: display.window, duration: duration) }
            display.syncBackdrops()
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        base.sublayers?.forEach { $0.removeFromSuperlayer() }
        let overlays = frames.map { cg in
            let sub = CALayer()
            sub.frame = base.bounds
            sub.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            sub.contentsGravity = .resizeAspectFill
            sub.masksToBounds = true
            sub.contents = cg
            base.addSublayer(sub)
            return sub
        }
        play(BlurTransition(from: from, to: sigma, duration: duration, overlays: overlays,
                            start: CACurrentMediaTime()), on: display, base: base)
        CATransaction.commit()
    }

    private func play(_ transition: BlurTransition, on display: Display, base: CALayer) {
        display.transition = transition
        display.syncBackdrops()
        let gen = display.renderGen
        let overlays = transition.overlays
        let count = overlays.count
        let reversed = transition.reversed

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak display, weak base] in
            guard let display, display.renderGen == gen, let base else { return }
            display.transition = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if !reversed { base.contents = overlays.last?.contents }
            overlays.forEach { $0.removeFromSuperlayer() }
            CATransaction.commit()
        }
        for (index, sub) in overlays.enumerated() {
            // Mirror the timeline without changing the compositing order.
            let i = reversed ? count - 1 - index : index
            sub.opacity = reversed ? 0 : 1
            // Map segment boundaries through the inverse of cosine ease-in-out: t(p) = acos(1 - 2p) / pi.
            let t0 = acos(1 - 2 * Double(i) / Double(count)) / .pi
            let t1 = acos(1 - 2 * Double(i + 1) / Double(count)) / .pi
            let anim = CAKeyframeAnimation(keyPath: "opacity")
            anim.values = reversed ? [1.0, 1.0, 0.0, 0.0] : [0.0, 0.0, 1.0, 1.0]
            anim.keyTimes = [0, NSNumber(value: t0), NSNumber(value: t1), 1]
            if count == 1 { anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut) }
            anim.beginTime = sub.convertTime(transition.start, from: nil)
            anim.duration = transition.duration
            sub.add(anim, forKey: "blurStep")
        }
        CATransaction.commit()
    }

    private func updateImages(_ target: Display? = nil) {
        var targets = target.map { [$0] } ?? connected
        while true {
            let missing = Set(targets.flatMap { currentSlide(for: $0) ?? [] }.filter { !FileManager.default.fileExists(atPath: $0.path) })
            guard !missing.isEmpty else { break }
            removeImages(missing)
            targets = connected
        }
        let sigma = blurEnabled ? blurAmount * 4 : 0
        for display in targets {
            display.renderGen += 1
            let gen = display.renderGen
            guard let win = display.window else { continue }
            guard let slide = currentSlide(for: display) else {
                win.contentView?.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
                win.contentView?.layer?.contents = nil
                display.renderedSlide = nil
                display.transition = nil
                display.syncBackdrops()
                continue
            }
            let sc = win.backingScaleFactor
            let px = CGSize(width: (win.frame.width * sc).rounded(), height: (win.frame.height * sc).rounded())
            let key = renderer.key(slide, px, sigma)
            let isBlurChange = display.renderedSlide == slide && display.renderedSigma != sigma
            let style = state.blurTransitionStyle
            if isBlurChange, style != .instant, var transition = display.transition,
               sigma == (transition.reversed ? transition.to : transition.from),
               let base = win.contentView?.layer {
                transition.reverse(at: CACurrentMediaTime())
                display.renderedSigma = sigma
                play(transition, on: display, base: base)
                prefetchNext(display, px, sigma, gen)
                continue
            }
            let duration: CFTimeInterval = isBlurChange
                ? (style == .instant ? 0 : state.blurTransitionSpeed.duration)
                : 0.6
            let stops = (isBlurChange && style == .focusPull)
                ? blurStops(from: display.renderedSigma, to: sigma)
                : [sigma]

            if stops.count == 1, let cached = renderer.cached(for: key) {
                applyFrames([cached], to: display, slide: slide, sigma: sigma, duration: duration)
                prefetchNext(display, px, sigma, gen)
                continue
            }
            let slideAspects = slide.map { aspects[$0] ?? 1 }
            renderQueue.async { [weak self, weak display] in
                guard let self else { return }
                let frames: [CGImage]? = stops.count > 1
                    ? self.renderer.renderStops(slide, aspects: slideAspects, pixelSize: px, sigmas: stops)
                    : self.renderer.render(slide, aspects: slideAspects, pixelSize: px, sigma: sigma).map { [$0] }
                DispatchQueue.main.async {
                    let missing = Set(slide.filter { !FileManager.default.fileExists(atPath: $0.path) })
                    if !missing.isEmpty {
                        self.removeImages(missing)
                        self.updateImages()
                        return
                    }
                    guard slide.allSatisfy({ self.images.contains($0) }), let frames, let finalImg = frames.last,
                          let display, display.renderGen == gen,
                          (self.blurEnabled ? self.blurAmount * 4 : 0) == sigma, self.currentSlide(for: display) == slide else { return }
                    self.renderer.store(finalImg, for: key)
                    self.applyFrames(frames, to: display, slide: slide, sigma: sigma, duration: duration)
                    self.prefetchNext(display, px, sigma, gen)
                }
            }
        }
    }

    private func prefetchNext(_ display: Display, _ px: CGSize, _ sigma: Double, _ gen: Int) {
        guard display.slides.count > 1 else { return }
        let next = display.slides[(display.imageIndex + 1) % display.slides.count]
        let key = renderer.key(next, px, sigma)
        guard renderer.cached(for: key) == nil else { return }
        let nextAspects = next.map { aspects[$0] ?? 1 }
        renderQueue.async { [weak self, weak display] in
            guard let self, let display, display.renderGen == gen,
                  next.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }),
                  let img = self.renderer.render(next, aspects: nextAspects, pixelSize: px, sigma: sigma) else { return }
            self.renderer.store(img, for: key)
        }
    }

    private func setupMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "photo.fill.on.rectangle.fill", accessibilityDescription: "Wallpaper")
        let menu = NSMenu()
        func item(_ t: String, _ sym: String, _ act: Selector?, _ key: String = "", tag: Int = -1, target: AnyObject? = nil) -> NSMenuItem {
            let it = NSMenuItem(title: t, action: act, keyEquivalent: key)
            it.target = target ?? self
            it.tag = tag
            it.image = NSImage(systemSymbolName: sym, accessibilityDescription: nil)
            menu.addItem(it)
            return it
        }
        func actionItem(_ t: String, _ sym: String, _ a: HotkeyAction) -> NSMenuItem {
            item(t, sym, #selector(menuAction(_:)), tag: Int(a.carbonID))
        }
        _ = actionItem("Previous Image", "chevron.backward", .prev)
        _ = actionItem("Next Image", "chevron.forward", .next)
        menu.addItem(.separator())
        let wpItem = item("Current Wallpapers", "photo.on.rectangle", nil)
        let sub = NSMenu()
        sub.delegate = self
        wpItem.submenu = sub
        menu.addItem(.separator())
        blurMenuItem = actionItem("Blur", "drop", .toggleBlur)
        shuffleMenuItem = actionItem("Shuffle", "shuffle", .toggleShuffle)
        shuffleMenuItem.state = .on
        autoCycleMenuItem = actionItem("Auto Cycle", "timer", .toggleAutoCycle)
        menu.addItem(.separator())
        _ = item("Settings…", "gearshape", #selector(openSettings), ",")
        menu.addItem(.separator())
        _ = item("Quit", "xmark.square", #selector(NSApplication.terminate(_:)), "q", target: NSApp)
        statusItem.menu = menu
    }

    @objc private func menuAction(_ sender: NSMenuItem) {
        if let a = HotkeyAction.allCases.first(where: { Int($0.carbonID) == sender.tag }) { perform(a) }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()
        for d in connected {
            guard let slide = currentSlide(for: d) else { continue }
            let name = d.window?.screen?.localizedName ?? "Display"
            for url in slide {
                let it = NSMenuItem(title: "", action: #selector(revealWallpaper(_:)), keyEquivalent: "")
                it.target = self
                it.representedObject = url
                let title = NSMutableAttributedString(string: "\(name)\n", attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ])
                title.append(NSAttributedString(string: truncateFilename(url.lastPathComponent), attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                ]))
                it.attributedTitle = title
                menu.addItem(it)
            }
        }
    }

    @objc private func revealWallpaper(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    private func cycleImage(_ delta: Int, _ target: Display?, resetTimer: Bool = true) {
        for d in target.map({ [$0] }) ?? connected where !d.slides.isEmpty {
            d.imageIndex = (d.imageIndex + delta + d.slides.count) % d.slides.count
        }
        updateImages(target)
        if resetTimer && state.autoCycle { applyAutoCycle() }
    }

    private func applyAutoCycle() {
        autoCycleMenuItem.state = state.autoCycle ? .on : .off
        autoCycleTimer?.invalidate()
        autoCycleTimer = nil
        guard state.autoCycle else { return }
        let t = Timer(timeInterval: state.autoCycleInterval, repeats: true) { [weak self] _ in
            self?.cycleImage(1, nil, resetTimer: false)
        }
        RunLoop.main.add(t, forMode: .common)
        autoCycleTimer = t
    }

    private func handleSettingChange(_ change: AppState.Change) {
        switch change {
        case .blurAmount:
            blurWork?.cancel()
            let amount = state.blurAmount
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.blurAmount != amount else { return }
                self.blurAmount = amount
                if self.blurEnabled { self.updateImages() }
            }
            blurWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: w)
        case .autoCycle:
            applyAutoCycle()
        case .sources:
            guard !sourcesOverridden else { return }
            let paths = state.enabledSourcePaths
            guard paths != lastSourcePaths else { return }
            lastSourcePaths = paths
            scanGen += 1
            let gen = scanGen
            scanQueue.async { [weak self] in
                let urls = collectImages(from: paths)
                let aspects = readAspects(urls)
                DispatchQueue.main.async {
                    guard let self, self.scanGen == gen else { return }
                    self.images = urls
                    self.aspects = aspects
                    self.renderer.clearCache()
                    for d in self.displays.values {
                        d.shuffled = urls.shuffled()
                        self.rebuildSlides(for: d)
                    }
                    self.updateImages()
                    if self.state.autoCycle { self.applyAutoCycle() }
                }
            }
        case .http:
            if envPort == nil { applyHTTPSetting() }
        case .hotkeys:
            applyHotkeys()
        }
    }

    private func applyHotkeys() {
        if state.recordingHotkey != nil {
            hotkeys.unregisterAll()
        } else {
            let failed = hotkeys.register(state.hotkeys)
            if state.failedHotkeys != failed { state.failedHotkeys = failed }
        }
    }

    private func perform(_ action: HotkeyAction) {
        let cur = { self.connected.first { $0.window?.frame.contains(NSEvent.mouseLocation) ?? false } }
        switch action {
        case .next:
            cycleImage(1, nil)
        case .prev:
            cycleImage(-1, nil)
        case .nextCurrentDisplay:
            cycleImage(1, cur())
        case .prevCurrentDisplay:
            cycleImage(-1, cur())
        case .toggleBlur:
            blurEnabled.toggle()
            blurMenuItem.state = blurEnabled ? .on : .off
            updateImages()
        case .toggleShuffle:
            shuffleEnabled.toggle()
            shuffleMenuItem.state = shuffleEnabled ? .on : .off
            for d in displays.values {
                if shuffleEnabled { d.shuffled = images.shuffled() }
                rebuildSlides(for: d)
                d.imageIndex = 0
            }
            updateImages()
            if state.autoCycle { applyAutoCycle() }
        case .toggleAutoCycle:
            state.autoCycle.toggle()
        }
    }

    private func applyHTTPSetting() {
        if state.httpEnabled, let p = UInt16(exactly: state.httpPort), p > 0 {
            http.start(port: p)
        } else {
            http.stop()
        }
    }

    @objc func openSettings() {
        if settingsWindow == nil {
            func tab(_ label: String, _ sym: String, _ h: CGFloat, _ view: some View) -> NSTabViewItem {
                let vc = NSHostingController(rootView: view.frame(width: 500, height: h))
                vc.sizingOptions = .preferredContentSize
                vc.title = label
                let it = NSTabViewItem(viewController: vc)
                it.label = label
                it.image = NSImage(systemSymbolName: sym, accessibilityDescription: label)
                return it
            }
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            tabs.addTabViewItem(tab("General", "gearshape", 625, GeneralSettingsView(state: state, httpPortOverride: envPort)))
            tabs.addTabViewItem(tab("Sources", "folder", 400, SourcesSettingsView(state: state, overridden: sourcesOverridden)))
            tabs.addTabViewItem(tab("Hotkeys", "keyboard", 380, HotkeysSettingsView(state: state)))
            let win = NSWindow(contentViewController: tabs)
            win.styleMask = [.titled, .closable]
            win.toolbarStyle = .preference
            win.isReleasedWhenClosed = false
            if let first = tabs.tabViewItems.first?.viewController { win.setContentSize(first.view.fittingSize) }
            win.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
                self?.state.recordingHotkey = nil
            }
            settingsWindow = win
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self] in self?.settingsWindow?.makeFirstResponder(nil) }
    }

    private func setupMonitors() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(openSettings), name: activateNotification, object: nil, suspensionBehavior: .deliverImmediately)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(engageAutoBlur), name: Notification.Name("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(engageAutoBlur), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return }
            self.desktopClickWork?.cancel()
            self.desktopClickWork = nil
            guard event.clickCount == 2,
                  event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else { return }
            let loc = NSEvent.mouseLocation
            guard self.connected.contains(where: { $0.window?.frame.contains(loc) ?? false }),
                  isDesktopClick(at: loc) else { return }
            let before = visibleWindowIDs()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let nowLoc = NSEvent.mouseLocation
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder",
                      hypot(nowLoc.x - loc.x, nowLoc.y - loc.y) < 10,
                      visibleWindowIDs() == before,
                      isDesktopClick(at: loc) else { return }
                self.perform(.toggleBlur)
            }
            self.desktopClickWork = work
            // Give Finder a brief chance to open a double-clicked desktop item.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
        }
    }

    @objc private func engageAutoBlur() {
        if state.autoBlurOnLock && !blurEnabled { perform(.toggleBlur) }
    }
}
