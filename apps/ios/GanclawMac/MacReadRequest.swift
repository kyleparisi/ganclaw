import Foundation

/// Values that can change whether the selected Mac conversation needs a read
/// update. The latest status and unread count restart the task when a message
/// finishes streaming or the server publishes a new unread count.
struct MacReadRequest: Equatable {
    var windowActive: Bool
    var threadSelected: Bool
    var messageID: Int64?
    var messageStatus: MessageStatus?
    var lastReadID: Int64
    var unreadCount: Int

    init(windowActive: Bool, threadSelected: Bool, messages: [AppMessage], lastReadID: Int64, unreadCount: Int) {
        self.windowActive = windowActive
        self.threadSelected = threadSelected
        self.messageID = messages.last(where: { $0.status != .streaming })?.id
        self.messageStatus = messages.last?.status
        self.lastReadID = lastReadID
        self.unreadCount = unreadCount
    }

    var targetID: Int64? {
        guard windowActive, threadSelected, let messageID, messageID > lastReadID else { return nil }
        return messageID
    }
}
