import Foundation

public enum StudioWakeTarget: String, Sendable {
    case hub
    case shakespeare
    case render
}

public enum WakeSignal {
    public static let notificationName = Notification.Name("com.brokesh.studiopipeline.wake")
    public static let settingsChangedNotificationName = Notification.Name("com.brokesh.studiopipeline.settingsChanged")
    public static let catalogChangedNotificationName = Notification.Name("com.brokesh.studiopipeline.catalogChanged")

    public static func url(for target: StudioWakeTarget, projectID: String, action: String? = nil) -> URL? {
        var components = URLComponents()
        switch target {
        case .hub:
            components.scheme = "brokesh-studiohub"
            components.host = action ?? "open"
        case .shakespeare:
            components.scheme = "brokesh-shakespeare"
            components.host = action ?? "open"
        case .render:
            components.scheme = "brokesh-renderagent"
            components.host = action ?? "run"
        }
        components.queryItems = [URLQueryItem(name: "project", value: projectID)]
        return components.url
    }

    #if os(macOS)
    public static func post(target: StudioWakeTarget, projectID: String) {
        DistributedNotificationCenter.default().postNotificationName(
            notificationName,
            object: target.rawValue,
            userInfo: ["project_id": projectID],
            deliverImmediately: true
        )
    }

    public static func postSettingsChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            settingsChangedNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    public static func postCatalogChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            catalogChangedNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
    #endif
}
