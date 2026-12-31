//
//  WindowManager.swift
//  Amethyst
//
//  Created by Ian Ynda-Hummel on 5/14/16.
//  Copyright © 2016 Ian Ynda-Hummel. All rights reserved.
//

import AppKit
import Carbon
import Foundation
import RxSwift
import Silica
import SwiftyJSON

enum TrackingError: Error {
    case unreliableFloating
    case unknownScreen
    case unknownSpace
    case alreadyTracked
}

/**
 The tolerant interval between the click and the application of a mouse move from focus.
 
 - Note:
 
 At the time of the check we confirm that the mouse is not _currently_ clicked. However, it is possible that the click happened faster than the focus notification could be processed so that when we process the focus the mouse is no longer clicked. In this case we could incorrectly move the mouse to the center of the focused window.
 
 This value is an approximation of the time between a fast click and the focus event being processed. For values larger than this we would expect the mouse to still be clicked.
 */
private let mouseMoveClickSpeedTolerance: TimeInterval = 0.3

/// The slots that windows can be assigned to as scratchpads.
let scratchpadSlots = 1...3

/// The ways to hand the focus back to a tiled window after raising floating windows.
private enum FocusReturn {
    /// Simulates a click, which reliably focuses the right window.
    case simulatedClick

    /// Only activates the application.
    case activation

    /// The application covers floating windows either way, so they are not raised above it.
    case impossible
}

final class WindowManager<Application: ApplicationType>: NSObject, Codable {
    typealias Window = Application.Window
    typealias Screen = Window.Screen

    struct PendingEvent {
        let screen: Screen
        let event: Change<Window>
    }

    private struct UndeterminedApplication {
        let application: NSRunningApplication
        let activationPolicyObservation: NSKeyValueObservation?
        let isFinishedLaunchingObservation: NSKeyValueObservation?

        func invalidate() {
            activationPolicyObservation?.invalidate()
            isFinishedLaunchingObservation?.invalidate()
        }
    }

    enum CodingKeys: String, CodingKey {
        case screens
    }

    let windowTransitionCoordinator: WindowTransitionCoordinator<WindowManager<Application>>
    let focusTransitionCoordinator: FocusTransitionCoordinator<WindowManager<Application>>

    private var applications: [pid_t: AnyApplication<Application>] = [:]
    private var applicationObservations: [pid_t: UndeterminedApplication] = [:]
    private var screens: Screens
    private let windows = Windows()
    private var lastReflowTime = Date()
    private var lastFocusDate: Date?
    private var pendingTabDetection: [Window.WindowID: Window] = [:]
    private var earlyFocusedWindows: Set<Window.WindowID> = []
    private var eventQueue: [PendingEvent] = []

    /// A window that can be shown and hidden from anywhere. See `toggleScratchpad`.
    private struct Scratchpad {
        var window: Window

        /// The screen the window was on when it was hidden, so that it comes back there.
        var screenID: String?
    }

    /// The assigned scratchpads by slot, starting with 1.
    private var scratchpads: [Int: Scratchpad] = [:]

    /// The focused window that floating windows were last raised above, and when. Guards against doing so in a loop.
    private var lastFloatingRaise: (focusedWindowID: Window.WindowID, date: Date)?
    private var isRaisingFloatingWindows = false

    /// Identifies the most recent check for covered floating windows, so that a new one replaces those that are still pending.
    private var floatingCheckID = 0

    /// How to hand the focus back to applications that bring their window to the front when they get it back.
    private var focusReturns: [pid_t: FocusReturn] = [:]

    private var mouseUpMonitor: Any?

    private lazy var mouseStateKeeper = MouseStateKeeper(delegate: self)
    private lazy var applicationEventHandler = ApplicationEventHandler(delegate: self)
    private let userConfiguration: UserConfiguration
    private let disposeBag = DisposeBag()

    init(userConfiguration: UserConfiguration) {
        self.userConfiguration = userConfiguration
        self.screens = Screens()
        self.windowTransitionCoordinator = WindowTransitionCoordinator<WindowManager<Application>>()
        self.focusTransitionCoordinator = FocusTransitionCoordinator<WindowManager<Application>>(userConfiguration: userConfiguration)
        super.init()
        initialize()
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.screens = try values.decode(Screens.self, forKey: .screens)
        self.userConfiguration = UserConfiguration.shared
        self.windowTransitionCoordinator = WindowTransitionCoordinator<WindowManager<Application>>()
        self.focusTransitionCoordinator = FocusTransitionCoordinator<WindowManager<Application>>(userConfiguration: userConfiguration)
        super.init()
        initialize()
    }

    private func initialize() {
        windowTransitionCoordinator.target = self
        focusTransitionCoordinator.target = self

        addWorkspaceNotificationObserver(NSWorkspace.didHideApplicationNotification, selector: #selector(applicationDidHide(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.didUnhideApplicationNotification, selector: #selector(applicationDidUnhide(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.activeSpaceDidChangeNotification, selector: #selector(activeSpaceDidChange(_:)))
        addWorkspaceNotificationObserver(NSWorkspace.didActivateApplicationNotification, selector: #selector(workspaceDidActivateApplication(_:)))

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersDidChange(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        // Clicking a window of the application that is already active raises it without any notification.
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            self?.keepFloatingWindowsInFront()
        }

        installApplicationMonitor()

        reevaluateWindows()
        screens.updateScreens(windowManager: self)
    }

    deinit {
        if let mouseUpMonitor = mouseUpMonitor {
            NSEvent.removeMonitor(mouseUpMonitor)
        }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    /**
     Discards the state of all layouts, such as pane ratios, and returns manually floated windows to their default.

     Each space keeps its selected layout.
     */
    func reset() {
        screens = Screens(layoutSelections: screens.layoutSelections())

        for window in windows.windows {
            guard let application = applicationWithPID(window.pid()) else {
                continue
            }
            try? determineFloatForWindow(window, application: application, force: true)
        }

        windows.regenerateActiveIDCache()
        reevaluateWindows()
        screens.updateScreens(windowManager: self)
    }

    private func addWorkspaceNotificationObserver(_ name: NSNotification.Name, selector: Selector) {
        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter
        workspaceNotificationCenter.addObserver(self, selector: selector, name: name, object: nil)
    }

    @objc func applicationActivated(_ sender: AnyObject) {
        guard let focusedWindow = Window.currentlyFocused(), let screen = focusedWindow.screen() else {
            return
        }
        markScreenForReflow(screen)
//        doMouseFollowsFocus(focusedWindow: focusedWindow)
    }

    /// The accessibility API only reliably reports focus changes within an application, so changes between applications are picked up here.
    @objc func workspaceDidActivateApplication(_ notification: Notification) {
        keepFloatingWindowsInFront()
    }

    @objc func applicationDidLaunch(_ notification: Notification) {
        guard let launchedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }
        add(runningApplication: launchedApplication)
    }

    @objc func applicationDidTerminate(_ notification: Notification) {
        guard let terminatedApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(terminatedApplication.processIdentifier) else {
            return
        }

        remove(application: application)
    }

    @objc func applicationDidHide(_ notification: Notification) {
        guard let hiddenApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(hiddenApplication.processIdentifier) else {
            return
        }

        deactivate(application: application)
    }

    @objc func applicationDidUnhide(_ notification: Notification) {
        guard let unhiddenApplication = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
            return
        }

        guard let application = applicationWithPID(unhiddenApplication.processIdentifier) else {
            return
        }

        application.dropWindowsCache()
        for window in application.windows() {
            add(window: window)
        }
        activate(application: application)
    }

    @objc func activeSpaceDidChange(_ notification: Notification) {
        // Update spaces across screens so that events get distributed to the correct layouts
        screens.updateSpaces()

        for pendingEvent in eventQueue {
            distributeEventToScreen(pendingEvent.screen, change: pendingEvent.event)
        }
        eventQueue.removeAll()

        pendingTabDetection.removeAll()
        earlyFocusedWindows.removeAll()

        for runningApplication in NSWorkspace.shared.runningApplications {
            let pid = runningApplication.processIdentifier
            guard let application = applicationWithPID(pid) else {
                continue
            }

            application.dropWindowsCache()

            for window in application.windows() {
                add(window: window)
            }
        }

        windows.regenerateActiveIDCache()
        markAllScreensForReflow()
    }

    @objc func screenParametersDidChange(_ notification: Notification) {
        screens.updateScreens(windowManager: self)
    }
}

extension WindowManager: ApplicationEventHandlerDelegate {
    private func installApplicationMonitor() {
        let target = GetApplicationEventTarget()
        let launchedEventSpec = EventTypeSpec(eventClass: OSType(kEventClassApplication), eventKind: OSType(kEventAppLaunched))
        let terminatedEventSpec = EventTypeSpec(eventClass: OSType(kEventClassApplication), eventKind: OSType(kEventAppTerminated))
        var eventSpecs = [launchedEventSpec, terminatedEventSpec]
        let eventHandler = UnsafeMutableRawPointer(Unmanaged.passUnretained(applicationEventHandler).toOpaque())
        let error = InstallEventHandler(target, applicationEventHandlerUPP, 2, &eventSpecs, eventHandler, nil)

        if error != noErr {
            log.error("error installing app launch monitor: \(error)")
        }
    }

    func add(applicationWithPID pid: pid_t) {
        guard let runningApplication = NSRunningApplication(processIdentifier: pid) else {
            log.warning("process launched with no application: \(pid)")
            return
        }

        add(runningApplication: runningApplication)
    }

    func remove(applicationWithPID pid: pid_t) {
        guard let application = applicationWithPID(pid) else {
            log.warning("process terminated with no application: \(pid)")
            return
        }

        remove(application: application)
    }

    func removeTerminatedApplications() {
        for (pid, application) in applications where !WindowManager.isProcessRunning(pid) {
            log.debug("Removing application \(pid), whose process has exited")
            remove(application: application)
        }
    }

    /// Whether the system still lists a running application with this pid.
    private static func isProcessRunning(_ pid: pid_t) -> Bool {
        guard let runningApplication = NSRunningApplication(processIdentifier: pid) else {
            return false
        }

        return !runningApplication.isTerminated
    }
}

extension WindowManager {
    func preferencesDidClose() {
        DispatchQueue.main.async {
            self.focusTransitionCoordinator.focusScreen(at: 0)
        }
    }

    func focusedScreenManager() -> ScreenManager<WindowManager<Application>>? {
        return screens.focusedScreenManager()
    }

    fileprivate func applicationWithPID(_ pid: pid_t) -> AnyApplication<Application>? {
        return applications[pid]
    }

    fileprivate func add(application: AnyApplication<Application>) {
        guard applications[application.pid()] == nil else {
            for window in application.windows() {
                add(window: window)
            }
            return
        }

        ApplicationObservation(application: application, delegate: self)
            .addObservers()
            .subscribe(
                onCompleted: { [weak self] in
                    self?.applications[application.pid()] = application

                    for window in application.windows() {
                        self?.add(window: window)
                    }
                }
            )
            .disposed(by: disposeBag)
    }

    fileprivate func remove(application: AnyApplication<Application>) {
        let pid = application.pid()

        // The tracked windows are found by pid: once the process has exited, its own window list can no longer identify them.
        for window in windows.windows(forApplicationWithPID: pid) {
            remove(window: window)
        }
        applications.removeValue(forKey: pid)
    }

    fileprivate func activate(application: AnyApplication<Application>) {
        windows.activateApplication(withPID: application.pid())
        windows.regenerateActiveIDCache()
        markAllScreensForReflow()
    }

    fileprivate func deactivate(application: AnyApplication<Application>) {
        windows.deactivateApplication(withPID: application.pid())
        markAllScreensForReflow()
    }

    fileprivate func remove(window: Window) {
        log.debug("Removing window: \(window)")
        pendingTabDetection.removeValue(forKey: window.id())
        earlyFocusedWindows.remove(window.id())
        distributeEventToAllScreens(.remove(window: window))
        markAllScreensForReflow()
        windows.regenerateActiveIDCache()
        windows.remove(window: window)
    }

    func toggleFloatForFocusedWindow() {
        guard let focusedWindow = Window.currentlyFocused(), let screen = focusedWindow.screen() else {
            return
        }

        guard windows.windows(onScreen: screen).contains(focusedWindow) else {
            let windowChange: Change<Window> = .add(window: focusedWindow)
            add(window: focusedWindow)
            guard windows.window(withID: focusedWindow.id()) != nil else {
                return
            }
            windows.setFloating(false, forWindow: focusedWindow)
            distributeEventToScreen(screen, change: windowChange)
            markScreenForReflow(screen)
            return
        }

        let wasFloating = windows.isWindowFloating(focusedWindow)
        let windowChange: Change = wasFloating ? .add(window: focusedWindow) : .remove(window: focusedWindow)
        windows.setFloating(!wasFloating, forWindow: focusedWindow)
        distributeEventToScreen(screen, change: windowChange)
        markScreenForReflow(screen)

        if !wasFloating {
            DispatchQueue.main.async {
                self.centerFloatingWindow(focusedWindow, on: screen)
            }
        }
    }

    /// Centers a window that was just set to float, shrinking it if needed so that it visibly stands out from the tiled windows.
    private func centerFloatingWindow(_ window: Window, on screen: Screen) {
        let maximumScreenRatio: CGFloat = 0.7
        let threshold = CGSize(width: 1, height: 1)
        let screenFrame = screen.adjustedFrame()
        let windowFrame = window.frame()

        func centeredFrame(size: CGSize) -> CGRect {
            return CGRect(
                x: max(screenFrame.minX, (screenFrame.midX - size.width / 2).rounded()),
                y: max(screenFrame.minY, (screenFrame.midY - size.height / 2).rounded()),
                width: size.width,
                height: size.height
            )
        }

        let targetSize = CGSize(
            width: min(windowFrame.width, (screenFrame.width * maximumScreenRatio).rounded()),
            height: min(windowFrame.height, (screenFrame.height * maximumScreenRatio).rounded())
        )
        window.setFrame(centeredFrame(size: targetSize), withThreshold: threshold)

        // Applications can refuse a size, so center again using the size the window actually has.
        let actualSize = window.frame().size
        if actualSize != targetSize {
            window.setFrame(centeredFrame(size: actualSize), withThreshold: threshold)
        }
    }

    /// Assigns the focused window to the first free scratchpad slot, or releases it back into the layout if it already is a scratchpad.
    func toggleScratchpadAssignmentForFocusedWindow() {
        guard
            let focusedWindow = Window.currentlyFocused(),
            let screen = focusedWindow.screen(),
            windows.isWindowTracked(focusedWindow)
        else {
            return
        }

        if let slot = scratchpadSlot(of: focusedWindow) {
            scratchpads[slot] = nil
            setFloating(false, forTrackedWindow: focusedWindow)
            displayScratchpadHUD(title: "Scratchpad \(slot) Released", on: screen)
            return
        }

        scratchpads = scratchpads.filter { !isClosed($0.value.window) }

        guard let slot = scratchpadSlots.first(where: { scratchpads[$0] == nil }) else {
            displayScratchpadHUD(title: "All Scratchpads In Use", on: screen)
            return
        }

        scratchpads[slot] = Scratchpad(window: focusedWindow, screenID: nil)
        setFloating(true, forTrackedWindow: focusedWindow)
        displayScratchpadHUD(title: "Scratchpad \(slot)", on: screen)

        DispatchQueue.main.async {
            self.centerFloatingWindow(focusedWindow, on: screen)
        }
    }

    /**
     Hides the scratchpad in a slot if it is focused, and brings it to the front otherwise.

     It is hidden by minimizing it, and always comes back on the screen it was on, on the space that is current there.
     */
    func toggleScratchpad(slot: Int) {
        let focusedScreen = focusedScreenManager()?.screen ?? screens.screenManagers.first?.screen

        guard let scratchpad = scratchpads[slot], !isClosed(scratchpad.window) else {
            scratchpads[slot] = nil
            if let focusedScreen = focusedScreen {
                displayScratchpadHUD(title: "Scratchpad \(slot) Empty", on: focusedScreen)
            }
            return
        }

        let window = scratchpad.window

        guard !window.isMinimized(), window.isOnScreen() else {
            // Hiding a scratchpad moves the focus elsewhere, so the focused screen says nothing about where it should come back.
            // The remembered screen can be gone if a display was disconnected.
            let rememberedScreen = screens.screenManagers.first { $0.screen?.screenID() == scratchpad.screenID }?.screen
            showScratchpad(window, on: rememberedScreen ?? window.screen() ?? focusedScreen)
            scratchpads[slot]?.screenID = nil
            return
        }

        if window.isFocused() {
            scratchpads[slot]?.screenID = window.screen()?.screenID()
            window.minimize()
        } else {
            window.focus()
        }
    }

    private func scratchpadSlot(of window: Window) -> Int? {
        return scratchpads.first { $0.value.window.id() == window.id() }?.key
    }

    /// The element of a closed window does not have a frame anymore.
    private func isClosed(_ window: Window) -> Bool {
        let frame = window.frame()
        return frame.isNull || frame.isEmpty
    }

    /// Brings a scratchpad to the current space of a screen, whether it is minimized or open on another space.
    private func showScratchpad(_ window: Window, on targetScreen: Screen?) {
        let currentSpace = targetScreen.flatMap { CGSpacesInfo<Window>.currentSpaceForScreen($0) }
        let targetSpace = currentSpace?.type == CGSSpaceTypeUser ? currentSpace : nil

        func moveToTargetSpaceIfNeeded() {
            guard let targetSpace = targetSpace, CGWindowsInfo.windowSpace(window) != targetSpace.id else {
                return
            }
            log.debug("Moving scratchpad to space \(targetSpace.id)")
            targetSpace.requestMove(ofWindowWithID: window.cgID())
        }

        if let application = NSRunningApplication(processIdentifier: window.pid()), application.isHidden {
            application.unhide()
        }

        moveToTargetSpaceIfNeeded()
        window.unminimize()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            // A minimized window comes back on the space it was minimized on, so move it again if the first move did not stick.
            // Focusing it before it has moved would switch to that space instead.
            moveToTargetSpaceIfNeeded()

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if let targetScreen = targetScreen, window.screen()?.screenID() != targetScreen.screenID() {
                    self.centerFloatingWindow(window, on: targetScreen)
                }
                window.focus()
            }
        }
    }

    private func setFloating(_ floating: Bool, forTrackedWindow window: Window) {
        guard windows.isWindowTracked(window), windows.isWindowFloating(window) != floating, let screen = window.screen() else {
            return
        }

        windows.setFloating(floating, forWindow: window)
        distributeEventToScreen(screen, change: floating ? .remove(window: window) : .add(window: window))
        markScreenForReflow(screen)
    }

    private func displayScratchpadHUD(title: String, on screen: Screen) {
        guard userConfiguration.enablesLayoutHUD() else {
            return
        }

        screenManager(for: screen)?.displayCustomHUD(title: title)
    }

    func distributeEventToScreen(_ screen: Screen, change: Change<Window>) {
        screens.distributeEventToScreen(screen, change: change)
    }

    func distributeEventToAllScreens(_ change: Change<Window>) {
        screens.distributeEventToAllScreens(change: change)
    }

    func markScreenForReflow(_ screen: Screen) {
        screens.markScreenForReflow(screen)
    }

    func markAllScreensForReflow() {
        screens.markAllScreensForReflow()
    }

    func displayCurrentLayout() {
        for screenManager in screens.screenManagers {
            screenManager.displayLayoutHUD()
        }
    }

    func displayTilingState() {
        for screenManager in screens.screenManagers {
            screenManager.displayTilingStateHUD()
        }
    }

    func displayNewWindowsToMainHUD() {
        guard userConfiguration.enablesNewWindowsToMainHUD() else {
            return
        }

        for screenManager in screens.screenManagers {
            let isEnabled = userConfiguration.sendNewWindowsToMainPane()
            let statusText = isEnabled ? "On" : "Off"
            let title = "New Windows to Main Pane: \(statusText)"
            screenManager.displayCustomHUD(title: title)
        }
    }

    func displayWindowCountHUD() {
        guard userConfiguration.enablesWindowCountHUD() else {
            return
        }

        for screenManager in screens.screenManagers {
            let currentCount = userConfiguration.windowMaxCount() ?? 0
            let countText = currentCount == 0 ? "Unlimited" : "\(currentCount)"
            let title = "Window Max Count: \(countText)"
            screenManager.displayCustomHUD(title: title)
        }
    }

    func add(runningApplication: NSRunningApplication) {
        switch runningApplication.isManageable {
        case .manageable:
            let application = AnyApplication(Application(runningApplication: runningApplication))
            add(application: application)
        case .undetermined:
            monitorUndeterminedApplication(runningApplication)
        case .unmanageable:
            break
        }
    }

    func monitorUndeterminedApplication(_ runningApplication: NSRunningApplication) {
        let pid = runningApplication.processIdentifier

        if let previousApplication = applicationObservations[pid] {
            previousApplication.invalidate()
            applicationObservations.removeValue(forKey: pid)
        }

        let activationPolicyObservation = runningApplication.observe(\.activationPolicy) { [weak self] runningApplication, change in
            guard case .setting = change.kind else {
                return
            }

            if runningApplication.activationPolicy == .regular {
                self?.applicationObservations[runningApplication.processIdentifier]?.invalidate()
                self?.applicationObservations.removeValue(forKey: runningApplication.processIdentifier)
                self?.add(runningApplication: runningApplication)
            }
        }

        let isFinishedLaunchingObservation = runningApplication.observe(\.isFinishedLaunching) { [weak self] runningApplication, change in
            guard case .setting = change.kind else {
                return
            }

            if runningApplication.isFinishedLaunching {
                self?.applicationObservations[runningApplication.processIdentifier]?.invalidate()
                self?.applicationObservations.removeValue(forKey: runningApplication.processIdentifier)
                self?.add(runningApplication: runningApplication)
            }
        }

        applicationObservations[pid] = UndeterminedApplication(
            application: runningApplication,
            activationPolicyObservation: activationPolicyObservation,
            isFinishedLaunchingObservation: isFinishedLaunchingObservation
        )
    }

    func reevaluateWindows() {
        for runningApplication in NSWorkspace.shared.runningApplications {
            add(runningApplication: runningApplication)
        }
        markAllScreensForReflow()
    }

    private func add(window: Window, afterWindow otherWindow: Window? = nil) {
        log.debug("Adding window: \(window)")
        guard window.shouldBeManaged() else {
            log.debug("Window should not be managed: \(window)")
            return
        }

        guard let application = applicationWithPID(window.pid()) else {
            log.error("Tried to add a window without an application: \(window)")
            return
        }

        defer {
            windows.regenerateActiveIDCache()
        }

        guard !windows.isWindowTracked(window) else {
            log.debug("Window was already tracked: \(window)")
            refreshTrackedWindow(window, application: application)
            return
        }

        ApplicationObservation(application: application, delegate: self)
            .addObserversForWindow(window)
            .map { try self.determineFloatForWindow(window, application: application, force: false) }
            .retry { error in
                error.enumerated().flatMap { count, error -> Observable<Int> in
                    guard error is TrackingError, count < 6 else {
                        return .error(error)
                    }

                    log.debug("error in determining float for window: \(window) - \(error)")
                    return .timer(.milliseconds((count * count * 100)), scheduler: MainScheduler.instance)
                }
            }
            .catch { error in
                guard error is TrackingError else {
                    throw error
                }
                log.debug("forcing float for window: \(window)")
                try self.determineFloatForWindow(window, application: application, force: true)
                return .just(())
            }
            .map { try self.track(window: window, application: application, afterWindow: otherWindow) }
            .retry { error in
                error.enumerated().flatMap { count, error -> Observable<Int> in
                    guard error is TrackingError, count < 6 else {
                        return .error(error)
                    }

                    log.debug("encountered an error trying to track window: \(error)")
                    return .timer(.milliseconds((count * count * 100)), scheduler: MainScheduler.instance)
                }
            }
            .subscribe(
                onError: { error in
                    log.error("Failed to track window: \(window) - \(error)")
                }
            )
            .disposed(by: disposeBag)
    }

    /**
     Re-points an already-tracked window at a live AX element.

     Apps that hide their windows on close (e.g., Telegram, Slack) can invalidate the
     tracked element while the window — identified by (pid, CGWindowID) — lives on and
     is revived later. The stale element still answers identity checks (the pid is baked
     into the element ref and Silica caches the CGWindowID) but fails every attribute
     read, so it can neither be laid out nor be replaced by normal tracking. When an
     event hands us a live element for a window we already track, swap it in, move the
     destroyed observation over to it, and re-tile.
     */
    private func refreshTrackedWindow(_ window: Window, application: AnyApplication<Application>) {
        guard let staleWindow = windows.refreshWindow(window) else {
            return
        }

        log.debug("Refreshed stale element for tracked window: \(window)")

        // The destroyed observation belongs to the element, not the window identity.
        // Drop the stale element's observation so a late notification from it cannot
        // remove the live window, and observe the new element instead.
        let observation = ApplicationObservation(application: application, delegate: self)
        observation.removeObserversForWindow(staleWindow)
        observation
            .addObserversForWindow(window)
            .subscribe()
            .disposed(by: disposeBag)

        windows.regenerateActiveIDCache()
        if let screen = window.screen() {
            markScreenForReflow(screen)
        }
    }

    private func determineFloatForWindow(_ window: Window, application: AnyApplication<Application>, force: Bool) throws {
        // Minimizing a window stops tracking it, so a scratchpad comes through here every time it is shown.
        if let slot = scratchpadSlot(of: window) {
            scratchpads[slot]?.window = window
            windows.setFloating(true, forWindow: window)
            return
        }

        switch application.defaultFloatForWindow(window) {
        case .unreliable where !force:
            throw TrackingError.unreliableFloating
        case .reliable(.floating), .unreliable(.floating):
            windows.setFloating(true, forWindow: window)
        case .reliable(.notFloating), .unreliable(.notFloating):
            windows.setFloating(false, forWindow: window)
        }
    }

    private func track(window: Window, application: AnyApplication<Application>, afterWindow otherWindow: Window? = nil) throws {
        guard !windows.isWindowTracked(window) else {
            log.warning("Trying to track a window that is already tracked: \(window)")
            throw TrackingError.alreadyTracked
        }

        guard let screen = window.screen() else {
            throw TrackingError.unknownScreen
        }

        guard CGWindowsInfo.windowSpace(window) != nil else {
            throw TrackingError.unknownSpace
        }

        if let otherWindow = otherWindow {
            _ = windows.replace(window: otherWindow, withWindow: window)
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: otherWindow))
        } else {
            windows.add(window: window, atFront: userConfiguration.sendNewWindowsToMainPane())

            // Only send .add to layouts if the window is on the currently active space.
            // Windows tracked during a space change for a different space should not
            // generate .add events — doing so gives layouts stale data for windows
            // that aren't visible on the current space.
            let windowSpace = CGWindowsInfo.windowSpace(window)
            let currentSpaceID = CGSpacesInfo<Window>.currentSpaceForScreen(screen)?.id
            let isOnCurrentSpace: Bool
            if let currentSpaceID, let windowSpace {
                isOnCurrentSpace = currentSpaceID == windowSpace
            } else {
                isOnCurrentSpace = true
            }

            if isOnCurrentSpace {
                let windowChange: Change = windows.isWindowFloating(window) ? .unknown : .add(window: window)
                distributeEventToScreen(screen, change: windowChange)
            }
        }

        markScreenForReflow(screen)
    }

    /**
     This function is a best effort to detect changes between native macOS tabs.
     
     - Description:
        Each "tab" is an independent window, but the underlying system relates them in some way that we do not have access to. The heuristic is to find a window from the same application that has recently left the screen, and swap them.
     
        This performs pretty well in steady state, but can be a bit wonky when finding the existing tabs depending on how quick the transitions are.

     - Parameters:
        - window: the window that might be a tab change.
     */
    func swapInTab(window: Window) {
        guard let screen = window.screen() else {
            return
        }

        // We do this to avoid triggering tab swapping when just switching focus between apps.
        // If the window's app is not running by this point then it's not a tab switch.
        guard let runningApp = NSRunningApplication(processIdentifier: window.pid()), runningApp.isActive else {
            return
        }

        // We take the windows that are being tracked so we can properly detect when a tab switch is a new tab.
        // It is important here to compute isActive and isOnScreen as soon as possible for improved accuracy.
        let applicationWindows = windows.windows(forApplicationWithPID: window.pid())
            .map { ($0, windows.isWindowActive($0), $0.isOnScreen()) }

        var string = "\n\tNew Window: \(window)"
        applicationWindows.forEach { string += "\n\tExisting window: \($0)" }
        log.debug(string)

        for (existingWindow, isActive, isOnScreen) in applicationWindows {
            guard existingWindow != window else {
                log.debug("Windows are the same:\n\tNew: \(window)\n\t\(existingWindow)")
                continue
            }

            // The window needs to have been active _at some point_, but must not be currently on screen.
            let didLeaveScreen = (isActive || windows.isWindowActive(existingWindow)) && !existingWindow.isOnScreen()
            let isInvalid = existingWindow.cgID() == kCGNullWindowID

            log.debug("""
            Considering window: \(existingWindow)
            isActive: \(isActive), isOnScreen: \(isOnScreen), isInvalid: \(isInvalid), managed: \(existingWindow.shouldBeManaged())
            Recomputed isActive: \(windows.isWindowActive(existingWindow)), isOnScreen: \(existingWindow.isOnScreen())
            """)

            // The window needs to have either left the screen and therefore is being replaced
            // or be invalid and therefore being removed and can be replaced.
            guard didLeaveScreen || isInvalid else {
                log.debug("Window candidate discarded: \(existingWindow)")
                continue
            }

            // We have to make sure that we haven't had a focus change too recently as that could mean
            // the window is already active, but just became focused by swapping window focus.
            // The time is in seconds, and too long a time ends up with quick switches triggering tabs to incorrectly
            // swap.
            let changeInterval = lastFocusDate.flatMap { abs($0.timeIntervalSinceNow) }
            if let changeInterval = changeInterval, abs(changeInterval) < 0.1 && !isInvalid {
                log.debug("""
                Window candidate discarded: \(existingWindow)
                lastFocusChange: \(lastFocusDate?.description ?? "nil") now: \(changeInterval) isInvalid: \(isInvalid)
                """)
                continue
            }

            log.debug("Selected existing window: \(existingWindow)")

            guard windows.isWindowTracked(window) else {
                // If the window isn't tracked we add it in relation to the existing one.
                pendingTabDetection.removeValue(forKey: window.id())
                earlyFocusedWindows.remove(window.id())
                add(window: window, afterWindow: existingWindow)
                return
            }

            // If we get here, we are working with a window that has been previously added.
            // Instead of going through the whole add process, we can just swap the windows in order.
            pendingTabDetection.removeValue(forKey: window.id())
            earlyFocusedWindows.remove(window.id())
            windows.replace(window: existingWindow, withWindow: window)
            windows.regenerateActiveIDCache()

            // Note that the existing window moving out of screen will be tracked as a remove,
            // but the "adding" happens above, so we need to distribute the relevant change.
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: existingWindow))
            markScreenForReflow(screen)

            return
        }

        windows.regenerateActiveIDCache()
        if earlyFocusedWindows.remove(window.id()) != nil {
            // Focus notification already fired before we got here — the visual
            // transition is settled so call completeTabDetection directly.
            completeTabDetection(for: window, on: screen)
        } else {
            pendingTabDetection[window.id()] = window
        }
    }

    private func completeTabDetection(for window: Window, on screen: Screen) {
        windows.regenerateActiveIDCache()

        let applicationWindows = windows.windows(forApplicationWithPID: window.pid())

        for existingWindow in applicationWindows {
            guard existingWindow != window else { continue }

            let didLeaveScreen = windows.isWindowActive(existingWindow) && !existingWindow.isOnScreen()
            let isInvalid = existingWindow.cgID() == kCGNullWindowID

            guard didLeaveScreen || isInvalid else { continue }

            log.debug("completeTabDetection: selected candidate \(existingWindow) for \(window)")

            guard windows.isWindowTracked(window) else {
                pendingTabDetection.removeValue(forKey: window.id())
                earlyFocusedWindows.remove(window.id())
                add(window: window, afterWindow: existingWindow)
                return
            }

            pendingTabDetection.removeValue(forKey: window.id())
            earlyFocusedWindows.remove(window.id())
            windows.replace(window: existingWindow, withWindow: window)
            windows.regenerateActiveIDCache()
            distributeEventToScreen(screen, change: .tabChange(window: window, previousWindow: existingWindow))
            markScreenForReflow(screen)
            return
        }

        log.debug("completeTabDetection: no candidate found")
        add(window: window)
    }

    func onReflowInitiation() {
        mouseStateKeeper.handleReflowEvent()
    }

    func onReflowCompletion() {
//        if let focusedWindow = Window.currentlyFocused() {
//            doMouseFollowsFocus(focusedWindow: focusedWindow)
//        }

        // This handler will be executed by the Operation, in a queue.  Although async
        // (and although the docs say that it executes in a separate thread), I consider
        // this to be thread safe, at least safe enough, because we always want the
        // latest time that a reflow took place.
        mouseStateKeeper.handleReflowEvent()
        lastReflowTime = Date()
    }

    func doMouseFollowsFocus(focusedWindow: Window) {
        guard UserConfiguration.shared.mouseFollowsFocus() else {
            return
        }

        guard NSEvent.pressedMouseButtons == 0 else {
            // If a mouse button is pressed, then the user is probably dragging something between windows. Do not move the mouse.
            return
        }

        // See the description of mouseMoveClickSpeedTolerance for details.
        if let interval = mouseStateKeeper.lastClick?.timeIntervalSinceNow, abs(interval) < mouseMoveClickSpeedTolerance {
            return
        }

        if focusTransitionCoordinator.recentlyTriggeredFocusFollowsMouse() {
            // If we have recently triggered focus-follows-mouse, then disable mouse-follows-focus. Otherwise, the moment
            // focus-follows-mouse is triggered, the mouse will jump to the center of the focused window.
            return
        }

        let windowFrame = focusedWindow.frame()
        let mouseCursorPoint = NSPoint(x: windowFrame.midX, y: windowFrame.midY)
        if let mouseMoveEvent = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: mouseCursorPoint, mouseButton: .left) {
            mouseMoveEvent.flags = CGEventFlags(rawValue: 0)
            mouseMoveEvent.post(tap: CGEventTapLocation.cghidEventTap)
        }
    }
}

extension WindowManager: MouseStateKeeperDelegate {
    func recommendMainPaneRatio(_ ratio: CGFloat) {
        guard let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager() else { return }

        screenManager.updateCurrentLayout { layout in
            if let panedLayout = layout as? PanedLayout {
                panedLayout.recommendMainPaneRatio(ratio)
            }
        }
    }

    func swapDraggedWindowWithDropzone(_ draggedWindow: Window) {
        guard userConfiguration.mouseSwapsWindows(), let screen = draggedWindow.screen() else {
            // Not swapping, so return the window to the frame its layout assigns.
            markAllScreensForReflow()
            return
        }

        let windows = activeWindows(on: screen)

        // need to flip mouse coordinate system to fit Amethyst https://stackoverflow.com/a/45289010/2063546
        let pointerLocation = Screen.convertFromCocoa(NSPointToCGPoint(NSEvent.mouseLocation))

        if let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager(), let layout = screenManager.currentLayout {
            let windowSet = self.windows.windowSet(forActiveWindowsOnScreen: screen)
            if let layoutWindow = layout.windowAtPoint(pointerLocation, of: windowSet, on: screen), let framedWindow = self.windows.window(withID: layoutWindow.id) {
                if framedWindow.id() == draggedWindow.id() {
                    // Dropped on its own slot. A swap would be a no-op and would not trigger a reflow.
                    markAllScreensForReflow()
                } else {
                    executeTransition(.switchWindows(draggedWindow, framedWindow))
                }
                return
            }
        }

        // If there is no window to swap with at that point, return the window to the frame its layout assigns
        guard let secondWindow = WindowsInformation.alternateWindowForScreenAtPoint(pointerLocation, withWindows: windows, butNot: draggedWindow) else {
            markAllScreensForReflow()
            return
        }
        executeTransition(.switchWindows(draggedWindow, secondWindow))
    }
}

// MARK: ApplicationObservationDelegate
extension WindowManager: ApplicationObservationDelegate {
    func application(_ application: AnyApplication<Application>, didAddWindow window: Window) {
        add(window: window)
    }

    func application(_ application: AnyApplication<Application>, didRemoveWindow window: Window) {
        remove(window: window)
    }

    func application(_ application: AnyApplication<Application>, didFocusWindow window: Window) {
        guard let screen = window.screen() else {
            return
        }

        lastFocusDate = Date()
        keepFloatingWindowsInFront()

        if pendingTabDetection.removeValue(forKey: window.id()) != nil {
            completeTabDetection(for: window, on: screen)
        } else if windows.isWindowTracked(window) {
            refreshTrackedWindow(window, application: application)
            distributeEventToScreen(screen, change: .focusChanged(window: window))
            markScreenForReflow(screen)
        } else {
            // Focus notification arrived before the creation notification.
            // Record this so swapInTab can call completeTabDetection immediately
            // rather than deferring to a focus event that has already passed.
            log.debug("Focused untracked window before creation notification - recording early focus: \(window)")
            earlyFocusedWindows.insert(window.id())
        }

//        doMouseFollowsFocus(focusedWindow: window)
    }

    func application(_ application: AnyApplication<Application>, didFindPotentiallyNewWindow window: Window) {
        guard !windows.isWindowTracked(window) else {
            refreshTrackedWindow(window, application: application)
            return
        }

        swapInTab(window: window)
    }

    func application(_ application: AnyApplication<Application>, didMoveWindow window: Window) {
        guard let screen = window.screen(), activeWindows(on: screen).contains(window) else {
            return
        }

        switch mouseStateKeeper.state {
        case .dragging:
            // be aware of last reflow time, again to prevent race condition
            let reflowEndInterval = Date().timeIntervalSince(lastReflowTime)
            guard reflowEndInterval > mouseStateKeeper.dragRaceThresholdSeconds else { break }

            // record window and wait for mouse up
            mouseStateKeeper.state = .moving(window: window)
        case let .doneDragging(lmbUpMoment):
            mouseStateKeeper.state = .pointing // flip state first to prevent race condition

            // if mouse button recently came up, assume window move is related
            let dragEndInterval = Date().timeIntervalSince(lmbUpMoment)
            guard dragEndInterval < mouseStateKeeper.dragRaceThresholdSeconds else { break }

            mouseStateKeeper.swapDraggedWindowWithDropzone(window)
        default:
            break
        }
    }

    func application(_ application: AnyApplication<Application>, didResizeWindow window: Window) {
        guard userConfiguration.mouseResizesWindows() else {
            return
        }

        guard let screen = window.screen(), activeWindows(on: screen).contains(window) else {
            return
        }

        guard
            let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager(),
            let layout = screenManager.currentLayout,
            layout is PanedLayout
        else {
            return
        }

        guard let oldFrame = layout.assignedFrame(window, of: windows.windowSet(forActiveWindowsOnScreen: screen), on: screen) else {
            return
        }

        let ratio = oldFrame.impliedMainPaneRatio(windowFrame: window.frame())

        switch mouseStateKeeper.state {
        case .dragging, .moving, .resizing:
            // resizing from the left or top edge also moves the window, so a resize takes precedence over a move
            // record window and wait for mouse up
            mouseStateKeeper.state = .resizing(screen: screen, ratio: ratio)
        case let .doneDragging(lmbUpMoment):
            // if mouse button recently came up, assume window resize is related
            let dragEndInterval = Date().timeIntervalSince(lmbUpMoment)
            if dragEndInterval < mouseStateKeeper.dragRaceThresholdSeconds {
                mouseStateKeeper.state = .pointing // flip state first to prevent race condition

                if let screenManager: ScreenManager<WindowManager<Application>> = focusedScreenManager() {
                    screenManager.updateCurrentLayout { layout in
                        if let panedLayout = layout as? PanedLayout {
                            panedLayout.recommendMainPaneRatio(ratio)
                        }
                    }
                }
            }
        default:
            break
        }
    }

    func applicationDidActivate(_ application: AnyApplication<Application>) {
        NSObject.cancelPreviousPerformRequests(
            withTarget: self,
            selector: #selector(applicationActivated(_:)),
            object: nil
        )
        perform(#selector(applicationActivated(_:)), with: nil, afterDelay: 0.2)
    }

    /**
     Raises the floating windows that the focused tiled window covers.

     A window can only be raised above the focused window of another application by focusing it, so this briefly focuses the floating windows and then hands the focus back.
     */
    private func keepFloatingWindowsInFront() {
        guard !isRaisingFloatingWindows else {
            return
        }

        floatingCheckID += 1
        // A window comes to the front some time after it was focused, so check more than once.
        checkForCoveredFloatingWindows(checkID: floatingCheckID, delays: [0.02, 0.04, 0.08])
    }

    private func checkForCoveredFloatingWindows(checkID: Int, delays: [TimeInterval]) {
        guard let delay = delays.first else {
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard checkID == self.floatingCheckID, !self.isRaisingFloatingWindows else {
                return
            }

            // Changing the focus while a button is pressed would interrupt a drag or a text selection.
            guard NSEvent.pressedMouseButtons == 0 else {
                self.checkForCoveredFloatingWindows(checkID: checkID, delays: delays)
                return
            }

            guard let focusedWindow = Window.currentlyFocused() else {
                return
            }

            let coveredWindows = self.floatingWindows(coveredBy: focusedWindow)
            guard !coveredWindows.isEmpty else {
                self.checkForCoveredFloatingWindows(checkID: checkID, delays: Array(delays.dropFirst()))
                return
            }

            guard self.focusReturns[focusedWindow.pid()] != .impossible else {
                return
            }

            if let lastRaise = self.lastFloatingRaise, lastRaise.focusedWindowID == focusedWindow.id(), Date().timeIntervalSince(lastRaise.date) < 1 {
                return
            }
            self.lastFloatingRaise = (focusedWindowID: focusedWindow.id(), date: Date())

            log.debug("Raising \(coveredWindows.count) floating windows above \(focusedWindow)")
            self.isRaisingFloatingWindows = true
            self.raise(coveredWindows, above: focusedWindow, attempt: 0)
        }
    }

    /// Focuses floating windows until they are in front of a tiled window, and then hands the focus back. The time in between is visible, so it is kept short.
    private func raise(_ floatingWindows: [Window], above tiledWindow: Window, attempt: Int) {
        let maximumAttempts = 25
        let order = windowOrder()
        let isInFront = floatingWindows.allSatisfy { window in
            guard let index = order.firstIndex(of: window.cgID()), let tiledIndex = order.firstIndex(of: tiledWindow.cgID()) else {
                return true
            }
            return index < tiledIndex
        }

        guard !isInFront, attempt < maximumAttempts else {
            isRaisingFloatingWindows = false
            returnFocus(to: tiledWindow, didRaise: isInFront, attempts: attempt)
            return
        }

        // Activating an application takes a moment, and its windows cannot be raised before that, so try again every now and then.
        if attempt % 5 == 0 {
            for window in floatingWindows {
                window.bringToFront()
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
            self.raise(floatingWindows, above: tiledWindow, attempt: attempt + 1)
        }
    }

    private func returnFocus(to tiledWindow: Window, didRaise: Bool, attempts: Int) {
        let pid = tiledWindow.pid()
        let focusReturn = focusReturns[pid] ?? .simulatedClick
        log.debug("Returning focus to \(tiledWindow) with \(focusReturn), floating windows are in front: \(didRaise), attempts: \(attempts)")
        tiledWindow.focusWithoutRaising(simulatingClick: focusReturn == .simulatedClick)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard didRaise, Window.currentlyFocused()?.id() == tiledWindow.id(), !self.floatingWindows(coveredBy: tiledWindow).isEmpty else {
                return
            }

            let nextFocusReturn: FocusReturn = focusReturn == .simulatedClick ? .activation : .impossible
            log.debug("\(tiledWindow) came to the front by itself after \(focusReturn), using \(nextFocusReturn) from now on")
            self.focusReturns[pid] = nextFocusReturn
        }
    }

    /// The IDs of all visible windows from front to back.
    private func windowOrder() -> [CGWindowID] {
        let descriptions = CGWindowsInfo<Window>(options: .optionOnScreenOnly, windowID: 0)?.descriptions ?? []
        return descriptions.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }

    /// The floating windows that are behind a tiled window and overlap it, from back to front.
    private func floatingWindows(coveredBy tiledWindow: Window) -> [Window] {
        guard
            windows.isWindowTracked(tiledWindow),
            !windows.isWindowFloating(tiledWindow),
            let screen = tiledWindow.screen()
        else {
            return []
        }

        // With the floating layout windows are arranged by hand, so only scratchpads stay in front there.
        let isFloatingLayout = screenManager(for: screen)?.currentLayout?.layoutKey == FloatingLayout<Window>.layoutKey
        let floatingWindows = windows.activeFloatingWindows(onScreen: screen).filter {
            !isFloatingLayout || scratchpadSlot(of: $0) != nil
        }
        guard !floatingWindows.isEmpty else {
            return []
        }

        let orderedIDs = windowOrder()
        guard let tiledIndex = orderedIDs.firstIndex(of: tiledWindow.cgID()) else {
            return []
        }

        let tiledFrame = tiledWindow.frame()
        return orderedIDs.suffix(from: tiledIndex + 1).reversed().compactMap { windowID in
            floatingWindows.first { $0.cgID() == windowID && $0.frame().intersects(tiledFrame) }
        }
    }
}

// MARK: Transition Coordination
extension WindowManager {
    func screen(at index: Int) -> Screen? {
        return screenManager(at: index)?.screen
    }

    func screenManager(at screenIndex: Int) -> ScreenManager<WindowManager<Application>>? {
        guard screenIndex > -1 && screenIndex < screens.screenManagers.count else {
            return nil
        }

        return screens.screenManagers[screenIndex]
    }

    func screenManager(for screen: Screen) -> ScreenManager<WindowManager<Application>>? {
        return screens.screenManagers.first { $0.screen?.screenID() == screen.screenID() }
    }

    func screenManagerIndex(for screen: Screen) -> Int? {
        return screens.screenManagers.firstIndex { $0.screen?.screenID() == screen.screenID() }
    }
}

// MARK: Window Transition
extension WindowManager: WindowTransitionTarget {
    func executeTransition(_ transition: WindowTransition<Window>) {
        switch transition {
        case let .switchWindows(window, otherWindow):
            guard windows.swap(window: window, withWindow: otherWindow) else {
                return
            }

            distributeEventToAllScreens(.windowSwap(window: window, otherWindow: otherWindow))
            markAllScreensForReflow()
        case let .moveWindowToScreen(window, screen):
            let currentScreen = window.screen()
            window.moveScaled(to: screen)
            if let currentScreen = currentScreen {
                distributeEventToScreen(currentScreen, change: .remove(window: window))
                markScreenForReflow(currentScreen)
            }
            distributeEventToScreen(screen, change: .add(window: window))
            markScreenForReflow(screen)
            window.focus()
        case let .moveWindowToSpaceAtIndex(window, spaceIndex, sourceSpaceIndex):
            guard
                let screen = window.screen(),
                let spaces = CGSpacesInfo<Window>.spacesForAllScreens(includeOnlyUserSpaces: true),
                spaceIndex < spaces.count
            else {
                return
            }

            let targetSpace = spaces[spaceIndex]
            guard let targetScreen = CGSpacesInfo<Window>.screenForSpace(space: targetSpace) else {
                return
            }
            distributeEventToScreen(screen, change: .remove(window: window))
            eventQueue.append(PendingEvent(screen: targetScreen, event: .add(window: window)))
            window.move(toSpaceAtIndex: UInt(spaceIndex + 1))
            if targetScreen.screenID() != screen.screenID() {
                // necessary to set frame here as window is expected to be at origin relative to targe screen when moved, can be improved.
                window.moveScaled(to: targetScreen)
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if !UserConfiguration.shared.followWindowsThrownBetweenSpaces() {
                    SISystemWideElement.switch(toSpace: UInt(sourceSpaceIndex + 1))
                }
            }
        case .resetFocus:
            if let screen = screens.screenManagers.first?.screen {
                executeTransition(.focusScreen(screen))
            }
        }
    }

    func isWindowFloating(_ window: Window) -> Bool {
        return windows.isWindowFloating(window)
    }

    func currentLayout() -> Layout<Application.Window>? {
        return focusedScreenManager()?.currentLayout
    }

    func activeWindows(on screen: Screen) -> [Window] {
        return windows.activeWindows(onScreen: screen).filter { window in
            return window.shouldBeManaged() && !self.windows.isWindowFloating(window)
        }
    }

    func nextScreenIndexClockwise(from screen: Screen) -> Int {
        guard let screenManagerIndex = self.screenManagerIndex(for: screen) else {
            return -1
        }

        return (screenManagerIndex + 1) % (screens.screenManagers.count)
    }

    func nextScreenIndexCounterClockwise(from screen: Screen) -> Int {
        guard let screenManagerIndex = self.screenManagerIndex(for: screen) else {
            return -1
        }

        return (screenManagerIndex == 0 ? screens.screenManagers.count - 1 : screenManagerIndex - 1)
    }

    func lastMainWindowForCurrentSpace() -> Window? {
        guard let currentFocusedSpace = CGSpacesInfo<Window>.currentFocusedSpace(),
              let lastMainWindow = windows.lastMainWindows[currentFocusedSpace.id]
        else {
            return nil
        }
        return lastMainWindow
    }
}

// MARK: Focus Transition
extension WindowManager: FocusTransitionTarget {
    func windows(onScreen screen: Screen) -> [Window] {
        return windows.activeWindows(onScreen: screen)
    }

    func floatingWindows(onScreen screen: Screen) -> [Window] {
        return windows.activeFloatingWindows(onScreen: screen)
    }

    func executeTransition(_ transition: FocusTransition<Window>) {
        switch transition {
        case let .focusWindow(window):
            window.focus()
        case let .focusScreen(screen):
            screen.focusScreen()
        }
    }

    func lastFocusedWindow(on screen: Screen) -> Window? {
        return screens.screenManagers.first { $0.screen?.screenID() == screen.screenID() }?.lastFocusedWindow
    }

    func nextWindowIDClockwise(on screen: Screen) -> Window.WindowID? {
        return screenManager(for: screen)?.nextWindowIDClockwise()
    }

    func nextWindowIDCounterClockwise(on screen: Screen) -> Window.WindowID? {
        return screenManager(for: screen)?.nextWindowIDCounterClockwise()
    }
}

extension WindowManager: ScreenManagerDelegate {
    func applyWindowLimit(forScreenManager screenManager: ScreenManager<WindowManager<Application>>, minimizingIn range: (Int) -> Range<Int>) {
        guard let screen = screenManager.screen else {
            return
        }

        let windows = screenManager.currentLayout is FloatingLayout
            ? self.windows(onScreen: screen).filter { $0.shouldBeManaged() }
            : activeWindows(on: screen)
        windows[range(windows.count)].forEach {
            $0.minimize()
        }
    }

    func activeWindowSet(forScreenManager screenManager: ScreenManager<WindowManager<Application>>, on screen: Screen) -> WindowSet<Window> {
        return windows.windowSet(forActiveWindowsOnScreen: screen)
    }
}
