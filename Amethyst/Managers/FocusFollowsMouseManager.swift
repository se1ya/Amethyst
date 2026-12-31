//
//  FocusFollowsMouseManager.swift
//  Amethyst
//
//  Created by Ian Ynda-Hummel on 5/15/16.
//  Copyright © 2016 Ian Ynda-Hummel. All rights reserved.
//

import Cocoa
import Foundation
import Silica
import RxSwift

protocol FocusFollowsMouseManagerDelegate: AnyObject {
    associatedtype Window: WindowType
    typealias Screen = Window.Screen
    func windows(onScreen screen: Screen) -> [Window]
    func floatingWindows(onScreen screen: Screen) -> [Window]
}

class FocusFollowsMouseManager<Delegate: FocusFollowsMouseManagerDelegate> {
    typealias Window = Delegate.Window
    typealias Screen = Window.Screen

    weak var delegate: Delegate?

    private var lastMouseFocusTime = Date.distantPast
    private var lastMouseFocusedWindowID: Window.WindowID?

    private let userConfiguration: UserConfiguration
    private let disposeBag = DisposeBag()

    init(userConfiguration: UserConfiguration) {
        self.userConfiguration = userConfiguration

        // we want to observe changes to the focusFollowsMouse config, because mouse tracking has CPU cost
        UserDefaults.standard.rx.observe(Bool.self, ConfigurationKey.focusFollowsMouse.rawValue)
            .distinctUntilChanged { $0 == $1 }
            .scan(nil) { [unowned self] existingHandler, followingIsDesired -> Any? in
                if let handler = existingHandler {
                    NSEvent.removeMonitor(handler)
                }
                if followingIsDesired == true {
                    return NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [unowned self] event in
                        self.focusWindowWithMouseMovedEvent(event)
                    }
                } else {
                    return nil
                }
            }
            .subscribe()
            .disposed(by: disposeBag)
    }

    private func focusWindowWithMouseMovedEvent(_ event: NSEvent) {
        guard userConfiguration.focusFollowsMouse() else {
            log.warning("Subscribed to mouse move events that we are ignoring")
            return
        }

        let mousePoint = Screen.convertFromCocoa(NSPointToCGPoint(event.locationInWindow))

        guard let screen = Screen.availableScreens.first(where: { $0.frameIncludingDockAndMenu().contains(mousePoint) }) else {
            return
        }

        guard let tiledWindows = delegate?.windows(onScreen: screen), let floatingWindows = delegate?.floatingWindows(onScreen: screen) else {
            return
        }

        let windows = tiledWindows + floatingWindows

        let focusedWindow = Window.currentlyFocused()

        if let focusedWindow = focusedWindow, focusedWindow.frame().contains(mousePoint) {
            // If the point is already in the frame of the focused window do nothing, unless there is a floating window that could be in front of it.
            guard windows.contains(where: { $0.id() == focusedWindow.id() }), floatingWindows.contains(where: { window in
                window.id() != focusedWindow.id() && window.frame().contains(mousePoint)
            }) else {
                return
            }
        }

        guard
            let topWindow = WindowsInformation.topWindowForScreenAtPoint(mousePoint, withWindows: windows),
            topWindow.id() != focusedWindow?.id()
        else {
            return
        }

        // Focusing takes a moment, and the mouse keeps moving in the meantime.
        guard topWindow.id() != lastMouseFocusedWindowID || Date().timeIntervalSince(lastMouseFocusTime) > 0.2 else {
            return
        }

        self.lastMouseFocusTime = Date()
        self.lastMouseFocusedWindowID = topWindow.id()

        // Raising the window would cover floating windows as soon as the mouse leaves them.
        topWindow.focusWithoutRaising(simulatingClick: true)
    }

    func recentlyTriggeredFocusFollowsMouse() -> Bool {
        return Date().timeIntervalSince(lastMouseFocusTime) < 0.5
    }
}
