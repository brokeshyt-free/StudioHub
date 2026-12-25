import Foundation

public enum StudioInstall {
    public static func app(_ name: String, beside: URL = Bundle.main.bundleURL.deletingLastPathComponent()) -> URL? {
        let folders = [beside] + FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask])
        let expected = "com.brokesh." + (name as NSString).deletingPathExtension + "App"
        for folder in folders {
            for dir in [folder, folder.appendingPathComponent("Brokesh")] {
                let candidate = dir.appendingPathComponent(name)
                if Bundle(url: candidate)?.bundleIdentifier == expected { return candidate }
            }
        }
        return nil
    }

    public static func location(_ name: String) -> URL {
        app(name) ?? Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(name)
    }

    public static func initialCap(bytes: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        min(36, max(16, Int(bytes >> 30) * 3 / 4))
    }
}
