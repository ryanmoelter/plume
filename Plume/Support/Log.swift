import os
import OSLog

nonisolated enum Log {
    private static let subsystem = "com.ryanmoelter.Plume"

    static let ghostty = Logger(subsystem: subsystem, category: "ghostty")
    static let app = Logger(subsystem: subsystem, category: "app")
    static let agent = Logger(subsystem: subsystem, category: "agent")
    static let status = Logger(subsystem: subsystem, category: "status")
    static let chatList = Logger(subsystem: subsystem, category: "chat-list")
    static let control = Logger(subsystem: subsystem, category: "control")
    static let emulator = Logger(subsystem: subsystem, category: "emulator")
    static let review = Logger(subsystem: subsystem, category: "review")
    static let search = Logger(subsystem: subsystem, category: "search")
    static let vm = Logger(subsystem: subsystem, category: "vm")
    static let reviewSignposter = OSSignposter(subsystem: subsystem, category: "review")
}
