import Foundation
import SwiftData
import Testing
@testable import Plume

@MainActor
struct DeviceTabHoldTests {
    @Test func aDeviceTabKeepsItsEmulatorHeldWithoutAWindow() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let handler = CLICommandHandler()
        handler.modelContext = context
        handler.orderedWindows = { [] }
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = TaskStore.addTab(to: task, kind: .device, in: context)
        tab.setDevice(.emulator(avdID: "Phone"), displayName: "Phone")
        #expect(handler.shownEmulatorAVDs() == ["Phone"])
        task.isArchived = true
        #expect(handler.shownEmulatorAVDs().isEmpty)
    }
}
