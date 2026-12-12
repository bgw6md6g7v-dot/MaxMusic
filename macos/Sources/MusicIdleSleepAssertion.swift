import Foundation
import IOKit.pwr_mgt
import os

/// Keeps audio and sharing alive during idle sleep without keeping the display awake.
@MainActor
final class MusicIdleSleepAssertion {
    private var assertion: IOPMAssertionID?
    private let logger = Logger(subsystem: "fr.rafael.MaxMusic", category: "music")

    func setRequired(_ required: Bool) {
        if required {
            guard assertion == nil else { return }
            var identifier: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn), "MaxMusic · audio et SoundShare" as CFString, &identifier)
            guard result == kIOReturnSuccess else {
                logger.error("Assertion audio de veille refusée par macOS : \(result, privacy: .public)")
                return
            }
            assertion = identifier
        } else if let assertion {
            IOPMAssertionRelease(assertion)
            self.assertion = nil
        }
    }

    deinit {
        if let assertion { IOPMAssertionRelease(assertion) }
    }
}
