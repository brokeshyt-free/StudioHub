import Foundation
import XCTest
@testable import StudioContract

/// Tests for the run diagnostics: the one-time settings reset, the render preflight planner,
/// the saved reports and the text behind the Copy report button.
final class DiagnosticsTests: XCTestCase {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("diag-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A Mac with everything the local routes need.
    private func fullEnvironment() -> RenderEnvironment {
        RenderEnvironment(
            scultaPath: "/usr/local/bin/sculta",
            scultaVersion: "0.4.7",
            ffmpegPath: "/opt/homebrew/bin/ffmpeg",
            ffmpegVersion: "7.1",
            ffprobePath: "/opt/homebrew/bin/ffprobe",
            graphicsDevice: "Apple M5 Pro",
            mfluxPython: "/support/venvs/mflux/bin/python",
            mfluxVersion: "0.25.0",
            mfluxHelper: "/Applications/Render.app/Contents/Helpers/mflux_texture.py",
            pictureModelDownloaded: true,
            outlineModelDownloaded: false,
            cloudKeyPresent: false
        )
    }

    /// The same Mac with the video program installed and an LTX-2.3 pack downloaded.
    private func environmentWithVideo() -> RenderEnvironment {
        var env = fullEnvironment()
        env.videoPython = "/support/venvs/video/bin/python"
        env.videoProgramVersion = "0.19.0"
        env.videoHelper = "/Applications/Render.app/Contents/Helpers/ltx_video.py"
        env.videoModelDownloaded = true
        return env
    }

    // MARK: - Settings reset

    func testOlderSettingsAreResetOnceAndTheFileIsOnlyWrittenOnSave() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.v1.json")

        // Settings as an older build saved them: extras on, models that have no working route,
        // and no revision number in the file at all.
        var old = StudioSettings()
        old.runtime.dry = true
        old.runtime.antislop = true
        old.runtime.promptCache = true
        old.runtime.kv8 = true
        old.stages.texture.localModel = "z-image-turbo-controlnet-8bit"
        old.stages.video.localModel = "ltx2.5"
        let encoded = try AtomicIO.makeEncoder().encode(old)
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertNotNil(object.removeValue(forKey: "settings_revision"), "the revision is saved in the file")
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
        let before = try Data(contentsOf: url)

        let loaded = StudioSettings.loadReportingMigration(from: url)
        XCTAssertTrue(loaded.wasMigrated)
        XCTAssertFalse(loaded.settings.runtime.dry)
        XCTAssertFalse(loaded.settings.runtime.antislop)
        XCTAssertFalse(loaded.settings.runtime.promptCache)
        XCTAssertFalse(loaded.settings.runtime.kv8)
        XCTAssertTrue(loaded.settings.runtime.xgrammar, "JSON forcing is not one of the four extras")
        XCTAssertEqual(loaded.settings.stages.texture.localModel, StudioModelCatalog.defaultLocalTextureModelID)
        XCTAssertEqual(loaded.settings.stages.video.localModel, StudioModelCatalog.stillZoomVideoModelID)
        XCTAssertEqual(loaded.settings.settingsRevision, StudioSettings.currentRevision)
        XCTAssertEqual(loaded.migrationNotes.count, 6, "\(loaded.migrationNotes)")
        XCTAssertTrue(loaded.migrationNotes.contains(where: { $0.contains("z-image-turbo-controlnet-8bit") }))
        XCTAssertTrue(loaded.migrationNotes.contains(where: { $0.contains("ltx2.5") && $0.contains("slow zoom") }))

        // Loading changes nothing on disk (the workers load settings too and must not rewrite them).
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertEqual(StudioSettings.load(from: url), loaded.settings)

        // Once saved, the reset does not run again, so a switch the user turns back on stays on.
        var kept = loaded.settings
        kept.runtime.dry = true
        try kept.save(to: url, notify: false)
        let again = StudioSettings.loadReportingMigration(from: url)
        XCTAssertFalse(again.wasMigrated)
        XCTAssertTrue(again.migrationNotes.isEmpty)
        XCTAssertTrue(again.settings.runtime.dry)

        // Fresh defaults are already current: nothing to reset, nothing to report.
        var fresh = StudioSettings()
        XCTAssertEqual(fresh.settingsRevision, StudioSettings.currentRevision)
        XCTAssertTrue(fresh.migrateToCurrentRevision().isEmpty)
        let missing = StudioSettings.loadReportingMigration(from: dir.appendingPathComponent("nope.json"))
        XCTAssertFalse(missing.wasMigrated)
        XCTAssertTrue(missing.migrationNotes.isEmpty)
    }

    func testLocalPictureSpecNamesTheWeightsTheDownloadButtonFetches() throws {
        let q8 = try XCTUnwrap(StudioModelCatalog.localPictureSpec(for: "flux1-depth-canny-8bit"))
        XCTAssertEqual(q8.quantize, 8)
        XCTAssertEqual(q8.repoID, "mflux-community/flux-1-dev-depth-mflux-q8")
        XCTAssertEqual(q8.repoID, StudioModelCatalog.downloadRepoID(for: "flux1-depth-canny-8bit"))

        // mflux publishes no 4-bit pack of FLUX.1 Depth, so the smaller choice is the 6-bit pack.
        let small = try XCTUnwrap(StudioModelCatalog.localPictureSpec(for: "  FLUX1-Depth-Canny-4bit "))
        XCTAssertEqual(small.quantize, 6)
        XCTAssertEqual(small.repoID, "mflux-community/flux-1-dev-depth-mflux-q6")

        XCTAssertNil(StudioModelCatalog.localPictureSpec(for: "z-image-turbo-controlnet-8bit"))
        XCTAssertNil(StudioModelCatalog.localPictureSpec(for: ""))
        for entry in StudioModelCatalog.selectableTextureModels {
            XCTAssertNotNil(StudioModelCatalog.localPictureSpec(for: entry.id), "\(entry.id) is offered, so it needs a route")
        }
    }

    // MARK: - Render preflight

    func testPlannerUsesTheNormalRoutesWhenEverythingIsInstalled() {
        let request = RenderRequest(textureMode: "local", videoMode: "local")
        let plan = RenderPlanner.plan(request: request, environment: fullEnvironment())
        XCTAssertNil(plan.blocker)
        XCTAssertEqual(plan.fallbackCount, 0, "\(plan.routes.filter(\.isFallback))")
        XCTAssertEqual(plan.routes.map(\.step), RenderStep.allCases, "one line per step, in running order")
        XCTAssertEqual(plan.routeID(.scene), RenderRouteID.sculta)
        XCTAssertEqual(plan.routeID(.guide), RenderRouteID.graphicsChip)
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.mflux)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertEqual(plan.routeID(.final), RenderRouteID.ffmpeg)
        XCTAssertEqual(plan.routeID(.voice), RenderRouteID.off)
        XCTAssertEqual(plan.routeID(.review), RenderRouteID.reportOnly)
        let picture = plan.route(.picture)
        XCTAssertTrue(picture?.detail.contains("8-bit") == true, picture?.detail ?? "")
        XCTAssertTrue(picture?.detail.contains("outline styles also use the depth tool") == true, picture?.detail ?? "")
        XCTAssertEqual(plan.route(.motion)?.logLine, "[route] motion: slow zoom on each picture (FFmpeg); no video AI is used")

        // With the outline tool's models on disk the picture line says that tool is used.
        var withOutline = fullEnvironment()
        withOutline.outlineModelDownloaded = true
        let outlinePlan = RenderPlanner.plan(request: request, environment: withOutline)
        XCTAssertTrue(outlinePlan.route(.picture)?.detail.contains("outline styles use its outline tool") == true)

        // The smaller picture model is planned at its own bit level.
        let small = RenderPlanner.plan(
            request: RenderRequest(textureMode: "local", textureLocalModel: "flux1-depth-canny-4bit", videoMode: "local"),
            environment: fullEnvironment()
        )
        XCTAssertTrue(small.route(.picture)?.detail.contains("6-bit") == true)
        XCTAssertEqual(small.fallbackCount, 0)
    }

    func testPlannerFallsBackToThePlainRenderWhenThePictureToolIsNotReady() {
        let request = RenderRequest(textureMode: "local", videoMode: "local")

        var noTool = fullEnvironment()
        noTool.mfluxPython = nil
        var plan = RenderPlanner.plan(request: request, environment: noTool)
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.plainRender)
        XCTAssertTrue(plan.route(.picture)?.isFallback == true)
        XCTAssertTrue(plan.route(.picture)?.detail.contains("Install Runtime") == true)
        XCTAssertTrue(plan.route(.picture)?.logLine.hasPrefix("[route] picture: FALLBACK - ") == true)
        XCTAssertNil(plan.blocker, "a missing picture tool never stops the render")
        XCTAssertEqual(plan.fallbackCount, 1)

        var noHelper = fullEnvironment()
        noHelper.mfluxHelper = nil
        plan = RenderPlanner.plan(request: request, environment: noHelper)
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.plainRender)
        XCTAssertTrue(plan.route(.picture)?.detail.contains("mflux_texture.py") == true)

        var noModel = fullEnvironment()
        noModel.pictureModelDownloaded = false
        plan = RenderPlanner.plan(request: request, environment: noModel)
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.plainRender)
        XCTAssertTrue(plan.route(.picture)?.detail.contains("Models > Image / Style Painter > Download") == true)
        XCTAssertTrue(plan.route(.picture)?.detail.contains("mflux-community/flux-1-dev-depth-mflux-q8") == true)

        // A model without a working route is painted by FLUX.1 Depth, and the line says so.
        let unwired = RenderPlanner.plan(
            request: RenderRequest(textureMode: "local", textureLocalModel: "qwen-image-2.1-turbo", videoMode: "local"),
            environment: fullEnvironment()
        )
        XCTAssertEqual(unwired.routeID(.picture), RenderRouteID.mflux)
        XCTAssertTrue(unwired.route(.picture)?.isFallback == true)
        XCTAssertTrue(unwired.route(.picture)?.detail.contains("qwen-image-2.1-turbo has no working route yet") == true)
    }

    func testPlannerGivesEveryShotTheZoomWhenNoVideoAIWorks() {
        // A video model is chosen that has no working program at all.
        let noRoute = RenderRequest(textureMode: "local", videoMode: "local", videoLocalModel: "ltx2.5")
        XCTAssertFalse(noRoute.wantsZoomOnly)
        XCTAssertTrue(noRoute.wantsLocalVideoAI)
        var plan = RenderPlanner.plan(request: noRoute, environment: environmentWithVideo())
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertTrue(plan.route(.motion)?.isFallback == true)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("ltx2.5 has no working video program yet") == true)
        XCTAssertNil(plan.blocker)

        // LTX-2.3 is chosen. Each missing piece is named, with the place that fixes it.
        let wantsAI = RenderRequest(textureMode: "local", videoMode: "local", videoLocalModel: "ltx2.3")
        plan = RenderPlanner.plan(request: wantsAI, environment: fullEnvironment())
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertTrue(plan.route(.motion)?.isFallback == true)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("the video program (ltx-2-mlx) is not installed") == true)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("Install Runtime") == true)

        var noHelper = environmentWithVideo()
        noHelper.videoHelper = nil
        plan = RenderPlanner.plan(request: wantsAI, environment: noHelper)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("ltx_video.py") == true)

        var noModel = environmentWithVideo()
        noModel.videoModelDownloaded = false
        noModel.videoProblem = "the video model's text encoder mlx-community/gemma-3-12b-it-4bit is not downloaded"
        plan = RenderPlanner.plan(request: wantsAI, environment: noModel)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertTrue(plan.route(.motion)?.isFallback == true)
        XCTAssertEqual(
            plan.route(.motion)?.detail,
            "the video model's text encoder mlx-community/gemma-3-12b-it-4bit is not downloaded, so every shot gets the slow zoom on its picture (FFmpeg). Models > Video > Download gets it."
        )
        noModel.videoProblem = nil
        plan = RenderPlanner.plan(request: wantsAI, environment: noModel)
        XCTAssertTrue(plan.route(.motion)?.detail.hasPrefix("the video model is not completely downloaded, so every shot") == true)

        // Everything there: the video AI route, named with the program and its version.
        let withProgram = environmentWithVideo()
        plan = RenderPlanner.plan(request: wantsAI, environment: withProgram)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.videoAI)
        XCTAssertFalse(plan.route(.motion)?.isFallback == true)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("LTX-2.3 fast (8-bit) through ltx-2-mlx 0.19.0") == true, plan.route(.motion)?.detail ?? "")
        XCTAssertTrue(plan.route(.motion)?.detail.contains("gets the slow zoom instead") == true)
        let smaller = RenderRequest(textureMode: "local", videoMode: "local", videoLocalModel: "ltx2.3-q4")
        plan = RenderPlanner.plan(request: smaller, environment: withProgram)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.videoAI)
        XCTAssertTrue(plan.route(.motion)?.detail.contains("4-bit") == true)

        // The zoom choice never counts as a fallback, whatever is installed.
        XCTAssertTrue(RenderRequest(textureMode: "local", videoMode: "local", videoLocalModel: " Still-Zoom ").wantsZoomOnly)
        plan = RenderPlanner.plan(request: RenderRequest(textureMode: "local", videoMode: "local"), environment: withProgram)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertFalse(plan.route(.motion)?.isFallback == true)

        // Cloud without a saved key: plain render and zoom instead of a failed request.
        let cloud = RenderRequest(textureMode: "cloud", textureCloudModel: "fal-ai/flux-control-lora-depth", videoMode: "cloud", videoCloudModel: "fal-ai/ltx-2.3/image-to-video/fast")
        plan = RenderPlanner.plan(request: cloud, environment: fullEnvironment())
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.plainRender)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.zoom)
        XCTAssertEqual(plan.fallbackCount, 2)
        var withKey = fullEnvironment()
        withKey.cloudKeyPresent = true
        plan = RenderPlanner.plan(request: cloud, environment: withKey)
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.cloud)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.cloud)
        XCTAssertEqual(plan.fallbackCount, 0)
    }

    func testPlannerStopsOnlyWhenFFmpegIsMissingAndSaysSoInOneLine() {
        let request = RenderRequest(textureMode: "local", videoMode: "local", voiceover: true, review: false)
        var noFFmpeg = fullEnvironment()
        noFFmpeg.ffmpegPath = nil
        noFFmpeg.ffmpegVersion = nil
        var plan = RenderPlanner.plan(request: request, environment: noFFmpeg)
        XCTAssertEqual(plan.blocker, RenderPlanner.missingFFmpegMessage)
        XCTAssertFalse(RenderPlanner.missingFFmpegMessage.contains("\n"))
        XCTAssertTrue(RenderPlanner.missingFFmpegMessage.contains("Install FFmpeg"))
        XCTAssertEqual(plan.routeID(.final), RenderRouteID.none)
        XCTAssertEqual(plan.routeID(.voice), RenderRouteID.elevenLabs)
        XCTAssertEqual(plan.routeID(.review), RenderRouteID.off)

        // Without sculta or a graphics chip the render still goes ahead, on placeholders.
        var bare = fullEnvironment()
        bare.scultaPath = nil
        bare.graphicsDevice = nil
        plan = RenderPlanner.plan(request: request, environment: bare)
        XCTAssertNil(plan.blocker)
        XCTAssertEqual(plan.routeID(.scene), RenderRouteID.noScene)
        XCTAssertEqual(plan.routeID(.guide), RenderRouteID.placeholder)
        XCTAssertTrue(plan.route(.scene)?.isFallback == true)
        XCTAssertTrue(plan.route(.guide)?.isFallback == true)

        var noChip = fullEnvironment()
        noChip.graphicsDevice = nil
        plan = RenderPlanner.plan(request: request, environment: noChip)
        XCTAssertEqual(plan.routeID(.scene), RenderRouteID.sculta)
        XCTAssertEqual(plan.routeID(.guide), RenderRouteID.placeholder)
        XCTAssertTrue(plan.route(.guide)?.isFallback == true)

        // Mock mode needs nothing installed and reports no fallbacks.
        let mock = RenderRequest(textureMode: "MOCK", videoMode: "mock")
        XCTAssertTrue(mock.isMock)
        plan = RenderPlanner.plan(request: mock, environment: RenderEnvironment())
        XCTAssertNil(plan.blocker)
        XCTAssertEqual(plan.fallbackCount, 0, "\(plan.routes.filter(\.isFallback))")
        XCTAssertEqual(plan.routeID(.picture), RenderRouteID.mock)
        XCTAssertEqual(plan.routeID(.motion), RenderRouteID.mock)
        XCTAssertEqual(plan.routeID(.final), RenderRouteID.mock)

        let zoomRequest = RenderRequest(textureMode: "local", videoMode: "local")
        let summary = fullEnvironment().toolSummary(for: zoomRequest)
        XCTAssertTrue(summary.contains("sculta 0.4.7: found"), summary)
        XCTAssertTrue(summary.contains("FFmpeg 7.1: found"), summary)
        XCTAssertTrue(summary.contains("picture model: downloaded"), summary)
        // With the zoom route nothing looks for a video program, so the line does not call it missing.
        XCTAssertFalse(summary.contains("video"), summary)
        XCTAssertTrue(RenderEnvironment().toolSummary().contains("sculta: missing"))

        let aiRequest = RenderRequest(textureMode: "local", videoMode: "local", videoLocalModel: "ltx2.3")
        let withVideo = environmentWithVideo().toolSummary(for: aiRequest)
        XCTAssertTrue(withVideo.contains("video program (ltx-2-mlx) 0.19.0: found"), withVideo)
        XCTAssertTrue(withVideo.contains("video model: downloaded"), withVideo)
        let withoutVideo = fullEnvironment().toolSummary(for: aiRequest)
        XCTAssertTrue(withoutVideo.contains("video program (ltx-2-mlx): missing"), withoutVideo)
        XCTAssertTrue(withoutVideo.contains("video model: not downloaded"), withoutVideo)
    }

    func testLibrarySetLineSaysWhatTheInstallerRecorded() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = StudioPaths(appSupportRoot: dir, projectsRoot: dir.appendingPathComponent("projects"))
        XCTAssertNil(StudioLibrarySets.status(environment: "bench", paths: paths))

        let bench = paths.venvsDirectory.appendingPathComponent("bench")
        try FileManager.default.createDirectory(at: bench, withIntermediateDirectories: true)
        try "matches bench.lock.txt (84 libraries)\n".write(to: bench.appendingPathComponent("installed.status.txt"), atomically: true, encoding: .utf8)
        XCTAssertEqual(StudioLibrarySets.status(environment: "bench", paths: paths), "matches bench.lock.txt (84 libraries)")

        let line = StudioLibrarySets.logLine([(label: "writer", name: "bench"), (label: "video", name: "video")], paths: paths)
        XCTAssertTrue(line.hasPrefix("[libraries] writer: matches bench.lock.txt (84 libraries) · video: no record of the installed versions"), line)
        // The line is one of the notes a pasted report keeps.
        XCTAssertEqual(RunReportBuilder.noteLines(of: "step 1\n\(line)\nstep 2\n"), [line])
    }

    func testARenderReportFromAnOlderBuildStillOpens() throws {
        // Written before the video fields existed, and with the old `video_program` key.
        let older = #"""
        {"sculta_path":"/usr/local/bin/sculta","sculta_version":"0.4.7","ffmpeg_path":"/opt/homebrew/bin/ffmpeg",
         "picture_model_downloaded":true,"outline_model_downloaded":false,"video_program":"/support/bin/ltx-2-mlx-swift",
         "cloud_key_present":false}
        """#
        let env = try JSONDecoder().decode(RenderEnvironment.self, from: Data(older.utf8))
        XCTAssertEqual(env.scultaVersion, "0.4.7")
        XCTAssertTrue(env.pictureModelDownloaded)
        XCTAssertNil(env.videoPython)
        XCTAssertFalse(env.videoModelDownloaded)

        // A report written now reads back the same.
        let now = environmentWithVideo()
        let back = try JSONDecoder().decode(RenderEnvironment.self, from: JSONEncoder().encode(now))
        XCTAssertEqual(back, now)
    }

    // MARK: - Saved reports

    func testWorkerErrorSummaryShowsTheLineThatStoppedTheRun() {
        // A log that mentions xgrammar in one place and a missing picture tool in another must
        // not be summed up as a missing xgrammar package: the ERROR line is the reason.
        let log = """
        [sampler] xgrammar JSON Schema enabled
        [route] picture: FALLBACK - the picture tool (mflux) is not installed, so the plain 3D render is used as the picture.
        ERROR: \(RenderPlanner.missingFFmpegMessage)
        """
        XCTAssertEqual(
            ModelDownloadErrorFormatter.simpleWorkerError(fromLog: log, fallback: "Video rendering failed"),
            RenderPlanner.missingFFmpegMessage
        )
        // A missing package named on its own line is still recognised.
        let missing = ModelDownloadErrorFormatter.simpleWorkerError(
            fromLog: "[route] picture: painted\nNOTE: xgrammar not installed; JSON forcing is off\nERROR: boom",
            fallback: "x"
        )
        XCTAssertTrue(missing.contains("xgrammar") && missing.contains("Update Runtime"), missing)
        XCTAssertEqual(ModelDownloadErrorFormatter.simpleWorkerError(fromLog: "nothing useful", fallback: "Script failed"), "Script failed")
    }

    func testFallbackLinesAndSavedReportsRoundTrip() throws {
        let fallback = RenderFallback(step: .picture, shotID: "sc01_sh02", detail: "mflux stopped; the plain 3D render of the scene is used as the picture", toolOutput: "  line one\nline two  \n")
        XCTAssertEqual(fallback.logLine, "[fallback] picture (sc01_sh02): mflux stopped; the plain 3D render of the scene is used as the picture")
        XCTAssertEqual(fallback.toolOutput, "line one\nline two")
        XCTAssertEqual(RenderFallback(step: .final, detail: "x").logLine, "[fallback] final video: x")
        XCTAssertNil(RenderFallback(step: .final, detail: "x", toolOutput: "  \n ").toolOutput)
        let long = RenderFallback(step: .motion, detail: "x", toolOutput: String(repeating: "a", count: 5000) + "THE END")
        XCTAssertEqual(long.toolOutput?.count, RenderFallback.maxToolOutputChars + 2)
        XCTAssertTrue(long.toolOutput?.hasSuffix("THE END") == true, "the end of a tool's output says why it stopped")

        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let request = RenderRequest(textureMode: "local", videoMode: "local")
        var environment = fullEnvironment()
        environment.pictureModelDownloaded = false
        let plan = RenderPlanner.plan(request: request, environment: environment)
        let routes = RenderRouteReport(
            projectID: "demo",
            request: request,
            environment: environment,
            planned: plan.routes,
            shots: [ShotRouteRecord(shotID: "sc01_sh01", scene: RenderRouteID.sculta, guide: RenderRouteID.graphicsChip, picture: RenderRouteID.plainRender, motion: RenderRouteID.zoom)],
            fallbacks: [fallback],
            status: "complete",
            finalVideo: "renders/final.mp4",
            wallSec: 12.34,
            createdAt: when
        )
        XCTAssertEqual(routes.wallSec, 12.3, accuracy: 0.0001)
        let routesData = try AtomicIO.makeEncoder().encode(routes)
        XCTAssertEqual(try AtomicIO.makeDecoder().decode(RenderRouteReport.self, from: routesData), routes)
        let routesJSON = try XCTUnwrap(String(data: routesData, encoding: .utf8))
        XCTAssertTrue(routesJSON.contains("\"is_fallback\" : true"))
        XCTAssertTrue(routesJSON.contains("\"picture_model_downloaded\" : false"))

        let attempt = WriterAttemptReport(
            step: "shotlist",
            attempt: 1,
            outcome: "blank_run",
            detail: "The reply turned into blanks after 212 characters.",
            reply: LLMReply(text: "{\"shots\":[" + String(repeating: " ", count: 300), finishReason: .blankRun, completionTokens: 180, blankRunChars: 300),
            options: .shotCompiler(jsonSchema: "{}", maxTokens: 1200),
            backend: "mlx-lm",
            systemPrompt: "You are the Shot-Compiler.",
            prompt: "Compile the shot list.",
            createdAt: when
        )
        XCTAssertTrue(attempt.jsonForcing)
        XCTAssertEqual(attempt.finishReason, "blank_run")
        XCTAssertEqual(attempt.blankRunChars, 300)
        XCTAssertEqual(attempt.rawReplyChars, 310)
        XCTAssertEqual(attempt.maxTokens, 1200)
        let writer = WriterRunReport(
            projectID: "demo",
            status: "ok_with_fallbacks",
            backend: "mlx-lm",
            model: "mlx-community/Qwen3-30B-A3B-4bit-DWQ",
            durationSec: 5,
            usedShortPath: true,
            llmCalls: 3,
            wallSec: 41.27,
            memoryCapGB: 30,
            runtime: RuntimeSettings(),
            libraryVersions: ["mlx": "0.33.0", "mlx-lm": "0.32.2"],
            shotCount: 1,
            fallbacks: [WriterFallback(kind: WriterFallback.defaultScene, shotID: "sc01_sh01", detail: "The 3D code did not build twice.")],
            failedAttempts: [attempt],
            createdAt: when
        )
        let writerData = try AtomicIO.makeEncoder().encode(writer)
        XCTAssertEqual(try AtomicIO.makeDecoder().decode(WriterRunReport.self, from: writerData), writer)

        // Over-long text keeps its start and its end.
        let kept = WriterAttemptReport.headTail(String(repeating: "a", count: 500) + String(repeating: "z", count: 500), limit: 300)
        XCTAssertTrue(kept.hasPrefix("aaa") && kept.hasSuffix("zzz") && kept.contains("700 characters left out"))
        XCTAssertEqual(WriterAttemptReport.headTail("short", limit: 300), "short")
    }

    // MARK: - Copy report

    func testRunReportTextShowsWhatHappenedInPlainLines() throws {
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        let attempt = WriterAttemptReport(
            step: "shotlist",
            attempt: 1,
            outcome: "blank_run",
            detail: "The reply turned into blanks after 10 characters.",
            reply: LLMReply(text: "{\"shots\":[\n\t" + String(repeating: " ", count: 300), finishReason: .blankRun, completionTokens: 180, blankRunChars: 300),
            options: .shotCompiler(jsonSchema: "{}", maxTokens: 1200),
            backend: "mlx-lm",
            systemPrompt: "system",
            prompt: "prompt",
            errors: ["[s01.frame_count] must be 8k+1"],
            createdAt: when
        )
        let writer = WriterRunReport(
            projectID: "demo",
            status: "ok_with_fallbacks",
            backend: "mlx-lm",
            model: "mlx-community/Qwen3-30B-A3B-4bit-DWQ",
            durationSec: 5,
            usedShortPath: true,
            llmCalls: 3,
            wallSec: 41.27,
            memoryCapGB: 30,
            runtime: RuntimeSettings(),
            libraryVersions: ["mlx-lm": "0.32.2", "mlx": "0.33.0"],
            shotCount: 1,
            fallbacks: [WriterFallback(kind: WriterFallback.defaultScene, shotID: "sc01_sh01", detail: "The 3D code did not build twice.")],
            failedAttempts: [attempt],
            createdAt: when
        )
        let request = RenderRequest(textureMode: "local", videoMode: "local")
        var environment = fullEnvironment()
        environment.mfluxPython = nil
        let plan = RenderPlanner.plan(request: request, environment: environment)
        let routes = RenderRouteReport(
            projectID: "demo",
            request: request,
            environment: environment,
            planned: plan.routes,
            shots: [ShotRouteRecord(shotID: "sc01_sh01", scene: RenderRouteID.defaultScene, guide: RenderRouteID.graphicsChip, picture: RenderRouteID.plainRender, motion: RenderRouteID.zoom)],
            fallbacks: [RenderFallback(step: .scene, shotID: "sc01_sh01", detail: "this shot's 3D code did not build; the simple default scene is used instead", toolOutput: "error: unknown op 'bxo'")],
            status: "complete",
            finalVideo: "renders/final.mp4",
            wallSec: 9,
            createdAt: when
        )
        let render = RenderReport(
            projectID: "demo",
            status: .complete,
            completedAt: when,
            finalVideoPath: "renders/final.mp4",
            totalWallSec: 9.04,
            shots: [ShotReport(shotID: "sc01_sh01", status: .ok, engineUsed: RenderRouteID.zoom)]
        )
        let review = ReviewReport(
            projectID: "demo",
            round: 1,
            passed: false,
            averageScore: 4,
            shots: [ShotReviewVerdict(shotID: "sc01_sh01", passed: false, score: 4, source: .deterministic, reason: .resolutionMismatch, details: "Expected 1408x1024, got 704x512.")],
            createdAt: when
        )
        let log = (1...80).map { "log line \($0)" }
        let text = RunReportFormatter.text(RunReportInput(
            build: "abc1234 2026-12-22",
            system: "macOS 26.2 · Apple M5 Pro · 48 GB",
            projectID: "demo",
            title: "How Runaway Truck Ramps Work",
            topic: "Pea gravel arrestor bed",
            durationSec: 5,
            style: "gritty_documentary_35mm",
            settings: StudioSettings(),
            outcome: "Finished with a video; 2 steps fell back.",
            writer: writer,
            routes: routes,
            render: render,
            review: review,
            logTail: log
        ))
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "=== Studio run report ===")
        XCTAssertEqual(lines.last, "=== end of report ===")
        for expected in [
            "Build: abc1234 2026-12-22",
            "Mac: macOS 26.2 · Apple M5 Pro · 48 GB",
            "Project: demo · \"How Runaway Truck Ramps Work\" · 5 s · style gritty_documentary_35mm",
            "Topic: Pea gravel arrestor bed",
            "Result: Finished with a video; 2 steps fell back.",
            "Motion: Local · still-zoom",
            "Writing extras: avoid-repeating off · cliché filter off · prompt memory off · memory compression off · JSON forcing on",
            "Status: ok_with_fallbacks · 3 model calls · 41.3 s · short path · 1 shot",
            "Model: mlx-community/Qwen3-30B-A3B-4bit-DWQ (mlx-lm) · memory limit 30 GB",
            "Libraries: mlx 0.33.0, mlx-lm 0.32.2",
            "  - Default 3D scene used (sc01_sh01): The 3D code did not build twice.",
            "  1. shotlist try 1: blank_run · JSON forcing on · limit 1200 tokens · ended: blank_run after 180 tokens",
            "     check: [s01.frame_count] must be 8k+1",
            "     reply (312 chars): {\"shots\":[⏎⇥[300 spaces]",
            "Fell back while running (1):",
            "  - 3D scene (sc01_sh01): this shot's 3D code did not build; the simple default scene is used instead",
            "      | error: unknown op 'bxo'",
            "  sc01_sh01: ok · scene default-scene · guide graphics-chip · picture plain-3d-render · motion ffmpeg-zoom",
            "Render status: complete · 9 s · renders/final.mp4",
            "File check (reports only): 0/1 clips passed. It checks that each clip plays, has the right size and length, and is not black. It does not judge how the pictures look.",
            "  sc01_sh01 flagged (resolution_mismatch): Expected 1408x1024, got 704x512.",
            "log line 80"
        ] {
            XCTAssertTrue(lines.contains(expected), "missing line: \(expected)\n\n\(text)")
        }
        XCTAssertTrue(lines.contains(where: { $0.hasPrefix("  picture: FALLBACK - the picture tool (mflux) is not installed") }), text)
        XCTAssertTrue(lines.contains(where: { $0.hasPrefix("Installed: sculta 0.4.7: found") }), text)
        XCTAssertTrue(lines.contains("log line 21"), "the last 60 log lines are kept")
        XCTAssertFalse(lines.contains("log line 20"))
        XCTAssertFalse(text.contains(String(repeating: " ", count: 40)), "a run of blanks is shown as a count, not pasted")

        // A run that stopped in the writing step still gives a complete, short report.
        let early = RunReportFormatter.text(RunReportInput(projectID: "demo", outcome: "Stopped in the writing step."))
        XCTAssertTrue(early.contains("Build: unknown (not a packaged build)"))
        XCTAssertTrue(early.contains("No writing report was saved for this run."))
        XCTAssertTrue(early.contains("The render step did not run (or saved no report)."))
        XCTAssertFalse(early.contains("-- Settings --"))
        XCTAssertFalse(early.contains("-- Last log lines --"))

        XCTAssertEqual(RunReportFormatter.visibleSnippet("a\n\tb\r\n     c", limit: 200), "a⏎⇥b⏎     c")
        XCTAssertEqual(RunReportFormatter.visibleSnippet("x" + String(repeating: " ", count: 6) + "y", limit: 200), "x[6 spaces]y")
        let cut = RunReportFormatter.visibleSnippet(String(repeating: "a", count: 400) + String(repeating: "z", count: 400), limit: 300)
        XCTAssertTrue(cut.hasPrefix("aaa") && cut.hasSuffix("zzz") && cut.contains("500 characters left out"), cut)
    }

    func testCheckWordingShowsAScoreOnlyWhenTheAICriticLooked() {
        // What the first real run produced: six clips that passed the file check with the fixed 9.
        let fileOnly = ReviewReport(
            projectID: "demo",
            round: 1,
            passed: true,
            averageScore: 9,
            shots: (1...6).map { ShotReviewVerdict(shotID: "sc01_sh0\($0)", passed: true, score: 9, source: .deterministic, details: "ok") }
        )
        XCTAssertEqual(fileOnly.checkName, "File check")
        XCTAssertEqual(fileOnly.shortSummary, "File check · 6/6 clips passed · does not judge looks")
        XCTAssertEqual(
            fileOnly.plainSummary,
            "File check: 6 of 6 clips passed (each clip plays, has the right size and length, and is not black). It does not judge how the pictures look."
        )
        let fileLines = RunReportFormatter.reviewLines(fileOnly)
        XCTAssertEqual(fileLines.count, 1)
        XCTAssertFalse(fileLines[0].contains("/10"), "No score out of ten when nobody looked at the pictures: \(fileLines[0])")
        XCTAssertFalse(fileOnly.shortSummary.contains("/10"))
        XCTAssertFalse(fileOnly.plainSummary.contains("/10"))
        XCTAssertEqual(fileOnly.shots[0].shortLabel, "File check ok")
        XCTAssertFalse(fileOnly.shots[0].judgesLooks)
        let flagged = ShotReviewVerdict(shotID: "s", passed: false, score: 2, source: .deterministic, reason: .blackFrame, details: "black")
        XCTAssertEqual(flagged.shortLabel, "File check flagged")

        // With the AI critic the score is real and is shown.
        let critic = ReviewReport(
            projectID: "demo",
            round: 1,
            passed: false,
            averageScore: 6.5,
            vlmUsed: true,
            vlmModel: "some/model",
            shots: [
                ShotReviewVerdict(shotID: "a", passed: true, score: 8, source: .combined, details: "fine"),
                ShotReviewVerdict(shotID: "b", passed: false, score: 5, source: .vlm, reason: .lowQuality, details: "muddy picture")
            ]
        )
        XCTAssertEqual(critic.checkName, "AI critic check")
        XCTAssertEqual(critic.shortSummary, "AI critic check · 1/2 clips passed · average 6.5/10")
        XCTAssertEqual(critic.plainSummary, "AI critic check: 1 of 2 clips passed, average 6.5/10.")
        XCTAssertEqual(RunReportFormatter.reviewLines(critic), [
            "AI critic check (reports only): 1/2 passed · average 6.5/10",
            "  b flagged (5/10, low_quality): muddy picture"
        ])
        XCTAssertEqual(critic.shots[0].shortLabel, "AI critic 8/10")
        XCTAssertEqual(critic.shots[1].shortLabel, "AI critic flagged (5/10)")
    }

    // MARK: - Report builder (what the app does when a run ends)

    private func sampleWriter(fallbacks: [WriterFallback] = [], status: String = "ok") -> WriterRunReport {
        WriterRunReport(
            projectID: "demo",
            status: status,
            backend: "mlx-lm",
            model: "mlx-community/Qwen3-30B-A3B-4bit-DWQ",
            durationSec: 5,
            usedShortPath: true,
            llmCalls: 1,
            wallSec: 20,
            memoryCapGB: 30,
            runtime: RuntimeSettings(),
            shotCount: 1,
            fallbacks: fallbacks
        )
    }

    private func sampleRoutes(
        environment: RenderEnvironment,
        fallbacks: [RenderFallback] = [],
        finalVideo: String? = "renders/final.mp4"
    ) -> RenderRouteReport {
        let request = RenderRequest(textureMode: "local", videoMode: "local")
        return RenderRouteReport(
            projectID: "demo",
            request: request,
            environment: environment,
            planned: RenderPlanner.plan(request: request, environment: environment).routes,
            fallbacks: fallbacks,
            status: finalVideo == nil ? "failed" : "complete",
            finalVideo: finalVideo
        )
    }

    func testReportBuilderReadsThisRunsReportsAndLeavesOlderOnesOut() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = StudioPaths(
            appSupportRoot: dir.appendingPathComponent("support"),
            projectsRoot: dir.appendingPathComponent("projects")
        )
        XCTAssertTrue(paths.runReportFile(projectID: "demo").path.hasSuffix("projects/demo/diagnostics/run_report.txt"))

        // Nothing saved yet: every part is missing and nothing crashes.
        var reports = RunReportBuilder.gather(paths: paths, projectID: "demo")
        XCTAssertNil(reports.writer)
        XCTAssertNil(reports.routes)
        XCTAssertNil(reports.render)
        XCTAssertNil(reports.review)
        XCTAssertFalse(reports.hasFinalVideo)

        try AtomicIO.writeJSON(sampleWriter(), to: paths.writerReportFile(projectID: "demo"))
        try AtomicIO.writeJSON(sampleRoutes(environment: fullEnvironment()), to: paths.renderRoutesFile(projectID: "demo"))
        try AtomicIO.writeJSON(
            RenderReport(projectID: "demo", status: .complete, completedAt: Date(), finalVideoPath: "renders/final.mp4", totalWallSec: 9, shots: []),
            to: paths.renderReportFile(projectID: "demo")
        )
        try AtomicIO.writeJSON(
            ReviewReport(projectID: "demo", round: 1, passed: true, averageScore: 9, shots: []),
            to: paths.reviewReportFile(projectID: "demo")
        )
        reports = RunReportBuilder.gather(paths: paths, projectID: "demo", since: Date().addingTimeInterval(-30))
        XCTAssertNotNil(reports.writer)
        XCTAssertNotNil(reports.routes)
        XCTAssertNotNil(reports.render)
        XCTAssertNotNil(reports.review)
        XCTAssertTrue(reports.hasFinalVideo)

        // A review left behind by an earlier run is not shown as this run's result.
        let hourAgo = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: paths.reviewReportFile(projectID: "demo").path)
        try FileManager.default.setAttributes([.modificationDate: hourAgo], ofItemAtPath: paths.renderReportFile(projectID: "demo").path)
        reports = RunReportBuilder.gather(paths: paths, projectID: "demo", since: Date().addingTimeInterval(-30))
        XCTAssertNotNil(reports.writer)
        XCTAssertNotNil(reports.routes)
        XCTAssertNil(reports.render)
        XCTAssertNil(reports.review)
        XCTAssertTrue(reports.hasFinalVideo, "the routes report of this run still names the video")
        // Without a start time everything on disk is read.
        XCTAssertNotNil(RunReportBuilder.gather(paths: paths, projectID: "demo").review)

        // A file that is not valid JSON counts as missing.
        try Data("not json".utf8).write(to: paths.writerReportFile(projectID: "demo"))
        XCTAssertNil(RunReportBuilder.gather(paths: paths, projectID: "demo").writer)
    }

    func testResultLineAndStepInSummaryNameEveryFallback() {
        var environment = fullEnvironment()
        environment.pictureModelDownloaded = false
        let writer = sampleWriter(
            fallbacks: [
                WriterFallback(kind: WriterFallback.defaultScene, shotID: "sc01_sh01", detail: "x"),
                WriterFallback(kind: WriterFallback.appBuiltShotlist, detail: "y"),
                WriterFallback(kind: WriterFallback.defaultScene, shotID: "sc01_sh02", detail: "z")
            ],
            status: "ok_with_fallbacks"
        )
        let routes = sampleRoutes(
            environment: environment,
            fallbacks: [
                RenderFallback(step: .final, detail: "joined without sound"),
                RenderFallback(step: .motion, shotID: "sc01_sh02", detail: "zoom failed; still picture used")
            ]
        )
        let reports = RunReports(writer: writer, routes: routes)
        XCTAssertEqual(RunReportBuilder.fallbackNotes(reports), [
            "Default 3D scene used (2 shots)",
            "Shot list built by the app",
            "picture: plain 3D render",
            "motion fell back while running (1 shot)",
            "final video fell back while running"
        ])
        XCTAssertEqual(
            RunReportBuilder.fallbackSummary(reports),
            "App stepped in: Default 3D scene used (2 shots) · Shot list built by the app · picture: plain 3D render · motion fell back while running (1 shot) · final video fell back while running"
        )
        let finished = RunReportBuilder.outcomeLine(end: .finished, live: true, reports: reports)
        XCTAssertTrue(finished.hasPrefix("Finished with a video (final.mp4). App stepped in: Default 3D scene used (2 shots); "), finished)
        XCTAssertTrue(finished.hasSuffix("final video fell back while running."), finished)

        // A clean run says so in one short line.
        let clean = RunReports(writer: sampleWriter(), routes: sampleRoutes(environment: fullEnvironment()))
        XCTAssertTrue(RunReportBuilder.fallbackNotes(clean).isEmpty)
        XCTAssertNil(RunReportBuilder.fallbackSummary(clean))
        XCTAssertEqual(RunReportBuilder.outcomeLine(end: .finished, live: true, reports: clean), "Finished with a video (final.mp4). No step fell back.")
        XCTAssertEqual(
            RunReportBuilder.outcomeLine(end: .finished, live: false, reports: clean),
            "Mock run (no AI models were used). Finished with a video (final.mp4). No step fell back."
        )

        // The other ways a run can end.
        let noVideo = RunReports(writer: sampleWriter(), routes: sampleRoutes(environment: fullEnvironment(), finalVideo: nil))
        XCTAssertEqual(RunReportBuilder.outcomeLine(end: .finished, live: true, reports: noVideo), "Finished, but no final video was recorded. No step fell back.")
        XCTAssertEqual(
            RunReportBuilder.outcomeLine(end: .failed(step: "writing", reason: "The model could not be loaded."), live: true, reports: RunReports()),
            "Stopped in the writing step: The model could not be loaded."
        )
        XCTAssertEqual(
            RunReportBuilder.outcomeLine(end: .failed(step: "render", reason: RenderPlanner.missingFFmpegMessage), live: true, reports: clean),
            "Stopped in the render step: \(RenderPlanner.missingFFmpegMessage)"
        )
        XCTAssertEqual(RunReportBuilder.outcomeLine(end: .stoppedByUser, live: true, reports: reports), "Stopped by you before it finished.")
        XCTAssertEqual(
            RunReportBuilder.outcomeLine(end: .pausedForReview, live: true, reports: RunReports(writer: sampleWriter())),
            "The writing step finished; the run is paused before the render."
        )
        XCTAssertTrue(
            RunReportBuilder.outcomeLine(end: .pausedForReview, live: true, reports: RunReports(writer: writer))
                .hasSuffix("App stepped in: Default 3D scene used (2 shots); Shot list built by the app.")
        )

        for id in [RenderRouteID.sculta, RenderRouteID.defaultScene, RenderRouteID.noScene, RenderRouteID.graphicsChip,
                   RenderRouteID.placeholder, RenderRouteID.mflux, RenderRouteID.cloud, RenderRouteID.plainRender,
                   RenderRouteID.zoom, RenderRouteID.stillFrame, RenderRouteID.videoAI, RenderRouteID.ffmpeg,
                   RenderRouteID.none] {
            XCTAssertFalse(RenderRouteID.label(id).isEmpty)
        }
        XCTAssertEqual(RenderRouteID.label(RenderRouteID.zoom), "slow zoom")
        XCTAssertEqual(RenderRouteID.label(RenderRouteID.none), "not possible")
        XCTAssertEqual(RenderRouteID.label("something-new"), "something-new")
    }

    func testRunPausesBeforePaidStepsOnlyWhenTheAppWroteTheText() {
        let appBuilt = sampleWriter(fallbacks: [WriterFallback(kind: WriterFallback.appBuiltShotlist, detail: "x")], status: "ok_with_fallbacks")
        let ownText = sampleWriter(fallbacks: [WriterFallback(kind: WriterFallback.narrationFromTopic, detail: "x")], status: "ok_with_fallbacks")
        let minor = sampleWriter(fallbacks: [WriterFallback(kind: WriterFallback.defaultScene, shotID: "s1", detail: "x")], status: "ok_with_fallbacks")

        // Everything local: nothing is spent, so the run carries on.
        XCTAssertNil(RunReportBuilder.paidStepPauseReason(writer: appBuilt, settings: StudioSettings()))

        var cloudVideo = StudioSettings()
        cloudVideo.stages.video.mode = .cloud
        let reason = RunReportBuilder.paidStepPauseReason(writer: appBuilt, settings: cloudVideo)
        XCTAssertTrue(reason?.hasPrefix("Shot list built by the app, and the render uses paid services (cloud video).") == true, reason ?? "nil")
        XCTAssertTrue(reason?.contains("Press Continue") == true)
        XCTAssertNotNil(RunReportBuilder.paidStepPauseReason(writer: ownText, settings: cloudVideo))
        // A default scene for one shot is not a reason to stop, and neither is a clean run.
        XCTAssertNil(RunReportBuilder.paidStepPauseReason(writer: minor, settings: cloudVideo))
        XCTAssertNil(RunReportBuilder.paidStepPauseReason(writer: sampleWriter(), settings: cloudVideo))
        XCTAssertNil(RunReportBuilder.paidStepPauseReason(writer: nil, settings: cloudVideo))

        var everythingPaid = StudioSettings()
        everythingPaid.stages.texture.mode = .cloud
        everythingPaid.stages.video.mode = .cloud
        everythingPaid.audio.provider = .elevenlabs
        XCTAssertTrue(
            RunReportBuilder.paidStepPauseReason(writer: appBuilt, settings: everythingPaid)?
                .contains("(cloud pictures, cloud video, ElevenLabs voiceover)") == true
        )
    }

    func testLastLogLinesDropBlanksAndKeepOneLineOfEachProgressBar() {
        let log = "first\n\n   \n  0%|          | 0/2 [00:00<?, ?it/s]\r 50%|#####     | 1/2 [00:09<00:09]\r100%|##########| 2/2 [00:18<00:00]\nafter the bar\r\nlast\n"
        XCTAssertEqual(RunReportBuilder.lastLines(of: log, count: 10), [
            "first",
            "100%|##########| 2/2 [00:18<00:00]",
            "after the bar",
            "last"
        ])
        XCTAssertEqual(RunReportBuilder.lastLines(of: log, count: 2), ["after the bar", "last"])
        XCTAssertTrue(RunReportBuilder.lastLines(of: "", count: 5).isEmpty)
        XCTAssertTrue(RunReportBuilder.lastLines(of: "x", count: 0).isEmpty)
        // Two separate bars stay two lines.
        XCTAssertEqual(RunReportBuilder.lastLines(of: " 10%|# | 1/9\rnote\r 20%|##| 2/9\n", count: 5), ["10%|# | 1/9", "note", "20%|##| 2/9"])
        let many = (1...100).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(RunReportBuilder.lastLines(of: many).count, RunReportFormatter.maxLogLines)
        XCTAssertEqual(RunReportBuilder.lastLines(of: many).last, "line 100")
    }

    func testNoteLinesKeepSetupGuardAndFallbackLinesFromAnywhereInTheLog() throws {
        let log = """
        [style] Active: Gritty 35mm
        [backend] mlx-lm model=mlx-community/Qwen3-30B-A3B-4bit-DWQ cap=36.0GB
        NOTE: xgrammar setup skipped (Unsupported tokenizer type); relying on JSON validator/repair loop.
        [3/3] Compiling shotlist.v1.json
          [guard] Stopped the reply after 200 blank characters in a row (202 tokens written).
        [backend] mlx-lm model=mlx-community/Qwen3-30B-A3B-4bit-DWQ cap=36.0GB
        [fallback] writer: Shot list built by the app - two tries gave no usable reply
        [route] picture: painted by FLUX.1
        """ + String(repeating: "\n[mflux] step", count: 80) + "\nERROR: boom\n"
        XCTAssertEqual(RunReportBuilder.noteLines(of: log), [
            "[backend] mlx-lm model=mlx-community/Qwen3-30B-A3B-4bit-DWQ cap=36.0GB",
            "NOTE: xgrammar setup skipped (Unsupported tokenizer type); relying on JSON validator/repair loop.",
            "[guard] Stopped the reply after 200 blank characters in a row (202 tokens written).",
            "[fallback] writer: Shot list built by the app - two tries gave no usable reply",
            "ERROR: boom"
        ])
        XCTAssertTrue(RunReportBuilder.noteLines(of: "plain line\n[1/3] step\n[route] motion: zoom").isEmpty)

        // In the report the notes come before the log tail, so a long render log cannot push
        // out the line that says JSON forcing was not switched on.
        let text = RunReportBuilder.text(
            RunReportBuilder.Context(projectID: "demo", live: true, end: .finished, log: log),
            reports: RunReports()
        )
        let lines = text.components(separatedBy: "\n")
        let notesAt = try XCTUnwrap(lines.firstIndex(of: "-- Notes from the log --"))
        let tailAt = try XCTUnwrap(lines.firstIndex(of: "-- Last log lines --"))
        XCTAssertLessThan(notesAt, tailAt)
        XCTAssertEqual(lines[notesAt + 2], "NOTE: xgrammar setup skipped (Unsupported tokenizer type); relying on JSON validator/repair loop.")
        XCTAssertFalse(lines[(tailAt + 1)...].contains(where: { $0.hasPrefix("NOTE: xgrammar") }), "the note is not among the last log lines")
        XCTAssertEqual(lines[lines.count - 2], "ERROR: boom")

        // A very long list of notes is cut, and the report says how many were left out.
        let many = (1...50).map { "NOTE: item \($0)" }.joined(separator: "\n")
        let long = RunReportFormatter.text(RunReportInput(projectID: "demo", outcome: "x", logNotes: RunReportBuilder.noteLines(of: many)))
        let longLines = long.components(separatedBy: "\n")
        XCTAssertTrue(longLines.contains("NOTE: item \(RunReportFormatter.maxLogNotes)"))
        XCTAssertFalse(longLines.contains("NOTE: item \(RunReportFormatter.maxLogNotes + 1)"))
        XCTAssertTrue(longLines.contains("(+10 more notes in the full log)"))
        // No notes, no section.
        XCTAssertFalse(RunReportFormatter.text(RunReportInput(projectID: "demo", outcome: "x")).contains("-- Notes from the log --"))
    }

    func testBuilderTextIsSavedAndStartsWithBuildAndMachine() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // The build stamp is the first line of a small file the build script puts into each app.
        let bundle = dir.appendingPathComponent("StudioHub.app")
        XCTAssertNil(StudioSystemInfo.buildStamp(bundleURL: bundle))
        let resources = bundle.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let stampFile = resources.appendingPathComponent(StudioSystemInfo.buildStampFileName)
        try Data("  \n".utf8).write(to: stampFile)
        XCTAssertNil(StudioSystemInfo.buildStamp(bundleURL: bundle))
        try Data("abc1234 2026-12-22T22:05Z\nsecond line\n".utf8).write(to: stampFile)
        XCTAssertEqual(StudioSystemInfo.buildStamp(bundleURL: bundle), "abc1234 2026-12-22T22:05Z")

        let machine = StudioSystemInfo.machineLine()
        XCTAssertTrue(machine.contains(" GB memory"), machine)
        XCTAssertFalse(machine.contains("\n"))

        let context = RunReportBuilder.Context(
            projectID: "demo",
            title: "Smoke Test",
            topic: "A steel cube sliding down a ramp.",
            durationSec: 5,
            style: "stickman_colored",
            live: true,
            end: .failed(step: "writing", reason: "The model could not be loaded."),
            settings: StudioSettings(),
            build: StudioSystemInfo.buildStamp(bundleURL: bundle),
            system: machine,
            log: "==> [1/2] shakespeare-worker\n\nERROR: The model could not be loaded.\n"
        )
        let text = RunReportBuilder.text(context, reports: RunReports())
        let lines = text.components(separatedBy: "\n")
        XCTAssertEqual(lines.first, "=== Studio run report ===")
        XCTAssertTrue(lines.contains("Build: abc1234 2026-12-22T22:05Z"), text)
        XCTAssertTrue(lines.contains("Mac: \(machine)"), text)
        XCTAssertTrue(lines.contains("Result: Stopped in the writing step: The model could not be loaded."), text)
        XCTAssertTrue(lines.contains("No writing report was saved for this run."), text)
        XCTAssertTrue(lines.contains("ERROR: The model could not be loaded."), text)
        let tailStart = try XCTUnwrap(lines.firstIndex(of: "-- Last log lines --"))
        XCTAssertEqual(Array(lines[(tailStart + 1)...]), [
            "==> [1/2] shakespeare-worker",
            "ERROR: The model could not be loaded.",
            "=== end of report ==="
        ], "empty log lines are not copied")

        let url = dir.appendingPathComponent("projects/demo/diagnostics/run_report.txt")
        XCTAssertTrue(RunReportBuilder.save(text, to: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), text)
        // Saving again replaces the file; a place that cannot be written reports false.
        XCTAssertTrue(RunReportBuilder.save("second", to: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "second")
        XCTAssertFalse(RunReportBuilder.save("x", to: url.appendingPathComponent("below-a-file/report.txt")))
    }
}
