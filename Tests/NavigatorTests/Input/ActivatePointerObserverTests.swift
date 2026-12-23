//
//  Copyright 2026 Readium Foundation. All rights reserved.
//  Use of this source code is governed by the BSD-style license
//  available in the top-level LICENSE file of the project.
//

import CoreGraphics
@testable import ReadiumNavigator
import Testing

@MainActor @Suite("ActivatePointerObserver") struct ActivatePointerObserverTests {
    @Test("recognizes a tap whose finger rolls a little")
    func rollingTap() async {
        #expect(await isTap(movingTo: [CGPoint(x: 104, y: 101), CGPoint(x: 107, y: 103)]))
    }

    @Test("ignores a drag, however slow")
    func slowDrag() async {
        #expect(await !isTap(movingTo: (1 ... 12).map { CGPoint(x: 100 + $0, y: 100) }))
    }

    private func isTap(movingTo locations: [CGPoint]) async -> Bool {
        let observer: ActivatePointerObserver = .tap { _ in true }
        let start = CGPoint(x: 100, y: 100)
        _ = await observer.didReceive(event(.down, at: start))
        for location in locations {
            _ = await observer.didReceive(event(.move, at: location))
        }
        return await observer.didReceive(event(.up, at: locations.last ?? start))
    }

    private func event(_ phase: PointerEvent.Phase, at location: CGPoint) -> PointerEvent {
        PointerEvent(pointer: .touch(TouchPointer(id: 1)), phase: phase, location: location, modifiers: [])
    }
}
