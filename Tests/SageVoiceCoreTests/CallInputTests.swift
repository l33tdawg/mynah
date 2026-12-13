import CoreAudio
import XCTest
@testable import MynahMac

final class CallInputTests: XCTestCase {
    func testNoDeviceCannotBeBypassedAndReconnectingAMicClearsWarning() {
        let missing = CallInput.classify(device: 0, transport: nil, name: "")
        XCTAssertFalse(missing.allowsCall(confirmed: .missing))
        for type in [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeBluetooth] {
            XCTAssertTrue(CallInput.classify(device: 3, transport: type, name: "Mic").allowsCall(confirmed: nil))
        }
    }

    func testRoutedInputsNeedConsentForTheCurrentDeviceOnly() {
        let loop = CallInput.classify(device: 2, transport: nil, name: "BlackHole 2ch")
        XCTAssertFalse(loop.allowsCall(confirmed: nil))
        XCTAssertTrue(loop.allowsCall(confirmed: loop))
        for type in [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate] {
            let other = CallInput.classify(device: 4, transport: type, name: "Studio")
            XCTAssertFalse(other.allowsCall(confirmed: loop))
            XCTAssertTrue(other.allowsCall(confirmed: other))
        }
    }
}
