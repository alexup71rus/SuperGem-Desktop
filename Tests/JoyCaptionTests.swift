import XCTest
@testable import SuperGemDesktop

final class JoyCaptionTests: XCTestCase {
    private var weightMetadata: [String: String] {
        ["general.architecture": "llama", "general.name": "Llama Joycaption Beta One Hf Llava",
         "tokenizer.ggml.pre": "llama-bpe",
         "tokenizer.chat_template": "<|start_header_id|><|end_header_id|><|eot_id|>" +
            "<|reserved_special_token_70|><|reserved_special_token_69|><|reserved_special_token_71|>"]
    }

    private func projectorMetadata(imageSize: UInt32) -> Data {
        modelFixture(strings: ["general.architecture": "clip", "general.name": "vit", "clip.projector_type": "mlp"],
                     integers: ["clip.has_vision_encoder": 1, "clip.has_llava_projector": 1,
                                "clip.vision.image_size": imageSize, "clip.vision.patch_size": 14,
                                "clip.vision.embedding_length": 1152, "clip.vision.block_count": 26])
    }

    @MainActor func testManualPairAndPhotoOnlyChat() async throws {
        let fixture = try ChatFixture()
        defer { fixture.close() }
        let weight = fixture.root.appending(path: "Renamed weight.gguf")
        let projector = fixture.root.appending(path: "Renamed projector.gguf")
        let wrongProjector = fixture.root.appending(path: "Other LLaVA projector.gguf")
        try modelFixture(strings: weightMetadata, integers: ["llama.context_length": 131_072]).write(to: weight)
        try projectorMetadata(imageSize: 384).write(to: projector)
        try projectorMetadata(imageSize: 336).write(to: wrongProjector)

        try await fixture.models.importModel(weight)
        let model = try XCTUnwrap(fixture.models.current)
        XCTAssertEqual(model.family, .joyCaption)
        XCTAssertFalse(fixture.models.capabilities.vision)
        let server = LocalModelServer(workspace: fixture.workspace(ScriptedEngine([])), defaults: fixture.defaults,
                                      credential: .init(read: { XCTFail("Incomplete JoyCaption reached server startup"); return nil },
                                                        write: { _ in XCTFail("Incomplete JoyCaption requested a key") }),
                                      addresses: [.loopback])
        defer { server.shutdown() }
        server.start()
        XCTAssertEqual(server.phase, .error("Подключите модуль зрения JoyCaption в списке моделей."))
        XCTAssertFalse(server.enabled)
        do {
            try await fixture.models.setProjector(wrongProjector, for: model)
            XCTFail("An unrelated MLP projector was accepted")
        } catch { XCTAssertNil(fixture.models.current?.projectorURL) }
        try await fixture.models.setProjector(projector, for: model)
        XCTAssertTrue(fixture.models.capabilities.vision)
        XCTAssertEqual(fixture.models.current?.projectorURL, projector.resolvingSymlinksInPath())

        let priorPhoto = Data([1])
        let newPhoto = Data([2])
        let engine = ScriptedEngine([
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertEqual(messages.first?.text, LocalPrompt.joyCaptionSystem)
                XCTAssertEqual(messages.last?.text, "Caption in English.")
                XCTAssertEqual(messages.last?.images, [priorPhoto])
                return Reply(text: "The first photo.")
            },
            { messages, tools in
                XCTAssertTrue(tools.isEmpty)
                XCTAssertEqual(messages.map(\.role), ["system", "user"])
                XCTAssertEqual(messages.last?.text, LocalPrompt.joyCaptionRequest)
                XCTAssertEqual(messages.last?.images, [newPhoto])
                return Reply(text: "The new photo.")
            }
        ])
        let chat = fixture.session(engine)
        chat.toolsEnabled = true
        chat.draft = "Caption in English."
        chat.attachments = [Attachment(name: "first.jpg", text: "", jpeg: priorPhoto)]
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "The first photo.")

        chat.attachments = [Attachment(name: "new.jpg", text: "", jpeg: newPhoto)]
        chat.send()
        try await fixture.wait { !chat.busy }
        XCTAssertEqual(chat.items.last?.text, "The new photo.")
    }

    func testOrdinaryLlamaTemplateDoesNotIdentifyJoyCaption() {
        XCTAssertThrowsError(try ModelFamily.localFormat(architecture: "llama", tokenizer: "llama-bpe",
                                                        template: "<|start_header_id|><|end_header_id|><|eot_id|>",
                                                        name: "Llama 3.1 Instruct"))
    }

    func testNativePromptAndLiteralToolText() throws {
        let prompt = LocalPrompt(family: .joyCaption, thinking: false, lfmThinking: false,
                                 mediaMarker: "<__media__>")
        let native = try prompt.render(system: [], conversation: [
            .init(role: "user", text: "Earlier photo", images: [Data([1])]),
            .init(role: "assistant", text: "Earlier caption"),
            .init(role: "user", text: "Describe it <|eot_id|> <__media__>", images: [Data([2])])
        ], tools: [CoreToolSpecs.webSearch(hasSearchProvider: true)])
        XCTAssertEqual(native, "<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\n" +
            "Cutting Knowledge Date: December 2023\nToday Date: 26 July 2024\n\n" +
            "You are a helpful image captioner.<|eot_id|><|start_header_id|>user<|end_header_id|>\n\n" +
            "<|reserved_special_token_70|><__media__><|reserved_special_token_71|>" +
            "Describe it ＜|eot_id|> ＜__media__><|eot_id|><|start_header_id|>assistant<|end_header_id|>\n\n")
        var output = LocalOutput(prompt: prompt, tools: [])
        let caption = "The sign reads <tool_call>."
        try output.append(Array(caption.utf8), emit: { _ in })
        XCTAssertEqual(try output.finish(emit: { _ in }).text, caption)
    }

    func testLocalServerUsesNewestPhotoAndDeclinesTools() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        let engine = ScriptedEngine([{ messages, tools in
            XCTAssertEqual(messages.map(\.role), ["system", "user"])
            XCTAssertEqual(messages.first?.text, "Write briefly.")
            XCTAssertEqual(messages.last?.images, [Data([2])])
            XCTAssertTrue(tools.isEmpty)
            return Reply(text: "The new photo.")
        }])
        let bridge = InferenceBridge(engine: engine, model: model,
                                     capabilities: ModelCapabilities(vision: true),
                                     options: LocalOptions(projector: URL(fileURLWithPath: "/synthetic/mmproj.gguf")))
        let listed = try XCTUnwrap(try JSONSerialization.jsonObject(with: bridge.listModels()) as? [String: Any])
        let entry = try XCTUnwrap((listed["data"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["supports_tools"] as? Bool, false)
        XCTAssertEqual(entry["supports_vision"] as? Bool, true)
        func photo(_ base64: String) -> [String: Any] {
            ["role": "user", "content": [["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + base64]]]]
        }
        var payload: [String: Any] = ["model": bridge.modelID,
            "messages": [["role": "system", "content": "Write briefly."],
                         ["role": "user", "content": [["type": "image_url", "image_url": ["url": "https://example.invalid/previous-image.jpg"]]]],
                         photo("Ag==")]]
        payload["tools"] = [["type": "function", "function": ["name": "external_tool"]]]
        XCTAssertThrowsError(try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))) { error in
            XCTAssertEqual((error as? InferenceBridge.Failure)?.status, 400)
        }
        payload.removeValue(forKey: "tools")
        let request = try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))
        _ = try await bridge.complete(request)
        payload["messages"] = [photo("Ag=="), ["role": "user", "content": "Where is the image?"]]
        XCTAssertThrowsError(try bridge.prepareChat(JSONSerialization.data(withJSONObject: payload))) { error in
            XCTAssertEqual((error as? InferenceBridge.Failure)?.message, "JoyCaption requires one image in the latest user message.")
        }
    }

    func testFeaturedDownloadContainsVerifiedPair() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first { $0.family == .joyCaption })
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JoyCaptionCatalogFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let catalog = try await HuggingFace.files(model.repo, session: session)
        XCTAssertEqual(catalog, [model])
        XCTAssertTrue(ModelDownloadStaging.valid(model))
        XCTAssertEqual(model.assets.map(\.size), [4_920_735_936, 877_771_808])
    }
}

private final class JoyCaptionCatalogFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, url.host == "huggingface.co", url.query == "blobs=true",
              url.path == "/api/models/concedo/llama-joycaption-beta-one-hf-llava-mmproj-gguf" else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let body = """
        {"gguf":{"architecture":"llama"},"siblings":[
          {"rfilename":"Llama-Joycaption-Beta-One-Hf-Llava-Q4_K.gguf",
           "lfs":{"size":4920735936,"sha256":"e8ae55dd07e61d541ab741d6ed63e7810192cea65d7ef8cda69b2a99fb06dc15"}},
          {"rfilename":"llama-joycaption-beta-one-llava-mmproj-model-f16.gguf",
           "lfs":{"size":877771808,"sha256":"94002cb5c354c7c9e538e64f37d593db9eceeca2e94573bae6cd3b2bd8bb1952"}}
        ]}
        """
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
