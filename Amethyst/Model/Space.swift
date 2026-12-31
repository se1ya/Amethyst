//
//  Space.swift
//  Amethyst
//
//  Created by Ian Ynda-Hummel on 9/9/19.
//  Copyright © 2019 Ian Ynda-Hummel. All rights reserved.
//

import Foundation
import Silica

struct Space: Equatable {
    let id: CGSSpaceID
    let type: CGSSpaceType
    let uuid: String

    /**
     Asks the system to move a window of any application to this space.

     There is no public API for this. The request goes through a private operation of the SkyLight framework, which is looked up at runtime so that Amethyst still works on systems that do not have it. The move happens asynchronously. Starting with macOS 27.3 the system ignores the request, so callers must not rely on the window having moved.

     - Returns: `true` if the move was requested, and `false` if the system does not know the operation.
     */
    @discardableResult func requestMove(ofWindowWithID windowID: CGWindowID) -> Bool {
        typealias Allocate = @convention(c) (AnyClass, Selector) -> UnsafeMutableRawPointer?
        typealias Initialize = @convention(c) (UnsafeMutableRawPointer, Selector, NSArray, UInt64) -> UnsafeMutableRawPointer?

        let allocateSelector = NSSelectorFromString("alloc")
        let initializeSelector = NSSelectorFromString("initWithWindows:spaceID:")
        let performSelector = NSSelectorFromString("performWithWMBridgeDelegate")

        guard
            dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) != nil,
            let operationClass = NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation"),
            let allocateMethod = class_getClassMethod(operationClass, allocateSelector),
            let initializeMethod = class_getInstanceMethod(operationClass, initializeSelector),
            class_getInstanceMethod(operationClass, performSelector) != nil
        else {
            log.warning("Moving windows between spaces is not supported on this system")
            return false
        }

        let allocate = unsafeBitCast(method_getImplementation(allocateMethod), to: Allocate.self)
        let initialize = unsafeBitCast(method_getImplementation(initializeMethod), to: Initialize.self)

        // The initializer takes over the allocated reference and returns one that is owned here.
        guard
            let allocated = allocate(operationClass, allocateSelector),
            let initialized = initialize(allocated, initializeSelector, [NSNumber(value: windowID)] as NSArray, UInt64(id)),
            let operation = Unmanaged<AnyObject>.fromOpaque(initialized).takeRetainedValue() as? NSObject
        else {
            return false
        }

        _ = operation.perform(performSelector)
        return true
    }
}
