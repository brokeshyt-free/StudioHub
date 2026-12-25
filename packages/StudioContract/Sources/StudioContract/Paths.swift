import Foundation

public struct StudioPaths: Sendable {
    public let appSupportRoot: URL
    public let projectsRoot: URL

    public init(
        appSupportRoot: URL = StudioPaths.defaultAppSupportRoot,
        projectsRoot: URL = StudioPaths.defaultProjectsRoot
    ) {
        self.appSupportRoot = appSupportRoot
        self.projectsRoot = projectsRoot
    }

    public static var defaultAppSupportRoot: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("StudioPipeline", isDirectory: true)
    }

    public static var defaultProjectsRoot: URL {
        let base = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true)
        return base.appendingPathComponent("StudioPipeline", isDirectory: true)
    }

    public var modelsDirectory: URL {
        appSupportRoot.appendingPathComponent("models", isDirectory: true)
    }

    public var grammarsDirectory: URL {
        appSupportRoot.appendingPathComponent("grammars", isDirectory: true)
    }

    public var scultaGrammarFile: URL {
        grammarsDirectory.appendingPathComponent("sculta.gbnf", isDirectory: false)
    }

    public var leaseFile: URL {
        appSupportRoot.appendingPathComponent("gpu.lease.json", isDirectory: false)
    }

    public var settingsFile: URL {
        appSupportRoot.appendingPathComponent("settings.v1.json", isDirectory: false)
    }

    public var modelCatalogCacheFile: URL {
        appSupportRoot.appendingPathComponent("catalog_cache.v1.json", isDirectory: false)
    }

    public var binDirectory: URL {
        appSupportRoot.appendingPathComponent("bin", isDirectory: true)
    }

    public var venvsDirectory: URL {
        appSupportRoot.appendingPathComponent("venvs", isDirectory: true)
    }

    public var scriptsDirectory: URL {
        appSupportRoot.appendingPathComponent("scripts", isDirectory: true)
    }

    public var stylesDirectory: URL {
        appSupportRoot.appendingPathComponent("styles", isDirectory: true)
    }

    public func projectDirectory(id: String) -> URL {
        projectsRoot.appendingPathComponent(id, isDirectory: true)
    }

    public func shotlistFile(projectID: String) -> URL {
        projectDirectory(id: projectID).appendingPathComponent("shotlist.v1.json", isDirectory: false)
    }

    public func feedbackFile(projectID: String) -> URL {
        projectDirectory(id: projectID).appendingPathComponent("feedback.v1.json", isDirectory: false)
    }

    public func renderReportFile(projectID: String) -> URL {
        projectDirectory(id: projectID).appendingPathComponent("render_report.v1.json", isDirectory: false)
    }

    public func reviewReportFile(projectID: String) -> URL {
        projectDirectory(id: projectID).appendingPathComponent("review_report.v1.json", isDirectory: false)
    }

    /// Folder for run diagnostics (what each step did, which steps fell back, failed writing tries).
    public func diagnosticsDirectory(projectID: String) -> URL {
        projectDirectory(id: projectID).appendingPathComponent("diagnostics", isDirectory: true)
    }

    /// Written by `shakespeare-worker generate` on every run, successful or not.
    public func writerReportFile(projectID: String) -> URL {
        diagnosticsDirectory(projectID: projectID).appendingPathComponent("writer_report.json", isDirectory: false)
    }

    /// Written by `video-worker render`: the route each step took and every fallback.
    public func renderRoutesFile(projectID: String) -> URL {
        diagnosticsDirectory(projectID: projectID).appendingPathComponent("render_routes.json", isDirectory: false)
    }

    /// The text behind the Copy report button, saved by the app at the end of every run.
    public func runReportFile(projectID: String) -> URL {
        diagnosticsDirectory(projectID: projectID).appendingPathComponent("run_report.txt", isDirectory: false)
    }
}
