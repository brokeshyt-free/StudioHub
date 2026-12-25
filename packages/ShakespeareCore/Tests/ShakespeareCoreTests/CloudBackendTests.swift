import Foundation
import ShakespeareCore
import StudioContract
import XCTest

final class CloudBackendTests: XCTestCase {
    func testResolvedEndpoints() {
        XCTAssertEqual(
            OpenAICompatibleLLMBackend.resolvedEndpoint(provider: "openrouter", baseURL: nil),
            "https://openrouter.ai/api/v1/chat/completions"
        )
        XCTAssertEqual(
            OpenAICompatibleLLMBackend.resolvedEndpoint(provider: "anthropic", baseURL: nil),
            "https://api.anthropic.com/v1/messages"
        )
        XCTAssertEqual(
            OpenAICompatibleLLMBackend.resolvedEndpoint(provider: "server", baseURL: "http://localhost:11434/v1/"),
            "http://localhost:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            OpenAICompatibleLLMBackend.resolvedEndpoint(provider: "server", baseURL: "http://127.0.0.1:8080/v1/chat/completions"),
            "http://127.0.0.1:8080/v1/chat/completions"
        )
    }

    func testBuildRequestHeadersAndJSONMode() throws {
        let or = OpenAICompatibleLLMBackend(provider: "openrouter", modelID: "qwen/qwen3.5-plus", apiKey: "test-key")
        let req = try or.buildRequest(system: "sys", prompt: "hi", options: .shotCompiler(grammar: "root ::= \"x\""))
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Title"), "Studio Suite")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(req.httpBody)) as? [String: Any])
        XCTAssertNotNil(body["response_format"])

        let claude = OpenAICompatibleLLMBackend(provider: "anthropic", modelID: "claude-sonnet-4-6", apiKey: "ant-key")
        let cReq = try claude.buildRequest(system: "sys", prompt: "hi", options: .proseDraft())
        XCTAssertEqual(cReq.value(forHTTPHeaderField: "x-api-key"), "ant-key")
        XCTAssertEqual(cReq.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")

        // Custom server allows empty API key (e.g. Ollama).
        let localSrv = OpenAICompatibleLLMBackend(provider: "server", modelID: "qwen4:35b", apiKey: "", baseURL: "http://localhost:11434/v1")
        XCTAssertNoThrow(try localSrv.buildRequest(system: "", prompt: "hi", options: .proseDraft()))

        // Cloud provider without key fails fast with missingAPIKey.
        let noKey = OpenAICompatibleLLMBackend(provider: "openrouter", modelID: "qwen/qwen3.5-plus", apiKey: "")
        XCTAssertThrowsError(try noKey.buildRequest(system: "", prompt: "hi", options: .proseDraft()))
    }

    func testMultimodalRequestsForOpenRouterAndAnthropic() throws {
        let tmpImg = FileManager.default.temporaryDirectory.appendingPathComponent("mm-\(UUID().uuidString).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tmpImg)
        defer { try? FileManager.default.removeItem(at: tmpImg) }

        let or = OpenAICompatibleLLMBackend(provider: "openrouter", modelID: "google/gemini-3-flash-preview", apiKey: "or-key")
        let orReq = try or.buildMultimodalRequest(system: "judge", prompt: "inspect", imageURLs: [tmpImg], options: GenerationOptions(), jsonMode: true)
        let orBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(orReq.httpBody)) as? [String: Any])
        let orMsgs = try XCTUnwrap(orBody["messages"] as? [[String: Any]])
        let userContent = try XCTUnwrap(orMsgs.last?["content"] as? [[String: Any]])
        XCTAssertTrue(userContent.contains(where: { ($0["type"] as? String) == "image_url" }))
        XCTAssertNotNil(orBody["response_format"])

        let ant = OpenAICompatibleLLMBackend(provider: "anthropic", modelID: "claude-sonnet-4-6", apiKey: "ant-key")
        let antReq = try ant.buildMultimodalRequest(system: "judge", prompt: "inspect", imageURLs: [tmpImg], options: GenerationOptions(), jsonMode: true)
        let antBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(antReq.httpBody)) as? [String: Any])
        let antMsgs = try XCTUnwrap(antBody["messages"] as? [[String: Any]])
        let antBlocks = try XCTUnwrap(antMsgs.first?["content"] as? [[String: Any]])
        XCTAssertTrue(antBlocks.contains(where: { ($0["type"] as? String) == "image" }))
    }
}
