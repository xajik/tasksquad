import Foundation
import Testing
@testable import TaskSquadPortal

@Test func statusFramesCarryTheLineAndWhetherTheDaemonIsConnected() {
    #expect(PortalLiveStatus.parse(#"{"t":"status","text":"Editing api.ts","live":true,"ts":1}"#) == .init(text: "Editing api.ts", live: true))
    #expect(PortalLiveStatus.parse(#"{"t":"status","text":"","live":false}"#) == .init(text: "", live: false))
    // Older relays omit `live`; a frame means the daemon is there.
    #expect(PortalLiveStatus.parse(#"{"t":"status","text":"Thinking…"}"#) == .init(text: "Thinking…", live: true))
}

@Test func nonStatusFramesAreIgnored() {
    #expect(PortalLiveStatus.parse(#"{"t":"msgs","messages":[]}"#) == nil)
    #expect(PortalLiveStatus.parse(#"{"t":"status","text":5}"#) == nil)
    #expect(PortalLiveStatus.parse("not json") == nil)
}
