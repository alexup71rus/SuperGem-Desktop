import Foundation

#if canImport(llama)
import llama
import CoreGraphics
import CryptoKit
import ImageIO
import OSLog

actor LocalEngine {
    private static let log = Logger(subsystem: "SuperGemDesktop", category: "GGUF")
    private static let maximumContextTokens = 16_384
    private static let backend: Void = {
        let logger: ggml_log_callback = { level, message, _ in
            guard level == GGML_LOG_LEVEL_WARN || level == GGML_LOG_LEVEL_ERROR, let message else { return }
            fputs(message, stderr)
        }
        llama_log_set(logger, nil)
        mtmd_helper_log_set(logger, nil)
        llama_backend_init()
    }()
    private static let metalDevice: ggml_backend_dev_t? = {
        _ = backend
        // llama.cpp exposes Metal as MTL in some builds. Select the device by type.
        return ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_GPU)
            ?? ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_IGPU)
    }()
    private var loaded: Model?
    private var idleUnload: Task<Void, Never>?
    private(set) var weightLoadCount = 0
    private(set) var reusedTokenCount = 0

    #if DEBUG
    private(set) var lastLoadSeconds: Double = 0
    private(set) var lastPrefillSeconds: Double = 0
    private(set) var lastInputTokens: Int = 0

    var textThreadCounts: [Int32] {
        guard let context = loaded?.textContext?.pointer else { return [] }
        return [llama_n_threads(context), llama_n_threads_batch(context)]
    }
    #endif

    func generate(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool = false, options: LocalOptions = .init(), onText: @escaping @Sendable (String) -> Void
    ) async throws -> Reply {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler {
            try cancellation.check()
            idleUnload?.cancel()
            reusedTokenCount = 0
            defer { scheduleIdleUnload(contextLimit: options.contextLimit) }
            return try run(file: file, family: family, messages: messages, tools: tools,
                    thinking: thinking, forceTool: forceTool, options: options, cancellation: cancellation, onText: onText)
        } onCancel: {
            cancellation.cancel()
        }
    }

    func unload() {
        idleUnload?.cancel()
        idleUnload = nil
        if loaded != nil { Self.log.debug("Released GGUF weights") }
        loaded = nil
        reusedTokenCount = 0
    }

    func releaseIfComputeChanged(file: URL, mode: DesktopCompute.Mode) {
        guard !Task.isCancelled, let loaded,
              loaded.url == file.standardizedFileURL, loaded.compute != mode else { return }
        unload()
    }

    func resetConversation() async {
        loaded?.textContext = nil
        loaded?.visionProjector = nil
        reusedTokenCount = 0
    }

    private func scheduleIdleUnload(contextLimit: Int) {
        guard let loaded else { return }
        let limit = min(contextLimit, Int(llama_model_n_ctx_train(loaded.pointer)))
        let minutes = LocalOptions.idleMinutes(for: limit)
        idleUnload = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            await self?.unloadAfterIdle()
        }
    }

    private func unloadAfterIdle() {
        if !Task.isCancelled { unload() }
    }

    deinit { idleUnload?.cancel() }

    private func run(
        file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
        forceTool: Bool, options: LocalOptions, cancellation: CancellationFlag, onText: (String) -> Void
    ) throws -> Reply {
        try cancellation.check()
        let threads = options.compute.threads
        #if DEBUG
        let loadStart = ProcessInfo.processInfo.systemUptime
        let previousLoads = weightLoadCount
        #endif
        let model = try load(file, compute: options.compute.mode, cancellation: cancellation, onLoad: options.onLoad)
        #if DEBUG
        lastLoadSeconds = weightLoadCount == previousLoads ? 0 : ProcessInfo.processInfo.systemUptime - loadStart
        #endif
        guard family == .auto || family == model.family else { throw LocalEngineError.unsupported }
        try model.configureAdapter(options.adapter, cancellation: cancellation)
        let tools = model.family.supportsTools ? tools : []
        let single = forceTool && messages.last?.role == "user" && tools.count == 1 ? tools.first : nil
        let first = (single?.schema["required"] as? [String])?.first
        let properties = single?.schema["properties"] as? [String: [String: Any]]
        let isQwen35 = model.family == .qwen35
        let requestedThinking = LocalPrompt.shouldThink(requested: thinking && model.supportsThinking,
                                                       required: model.qwen3Thinking == .always,
                                                       forcedTool: single?.name)
        let imageData: [Data]
        if model.family == .joyCaption {
            guard let user = messages.last(where: { $0.role == "user" }), user.images.count == 1 else {
                throw LocalEngineError.invalidImage
            }
            imageData = user.images
        } else {
            imageData = messages.filter { $0.role == "user" }.flatMap(\.images)
        }
        let projector: VisionProjector?
        if imageData.isEmpty {
            model.visionProjector = nil
            projector = nil
        } else {
            guard model.family == .lfm3 || model.family == .gemma4 || model.family == .qwen3vl || model.family == .joyCaption || isQwen35 else {
                throw LocalEngineError.invalidProjector
            }
            guard let file = options.projector else { throw LocalEngineError.missingProjector }
            // Free the text KV before initializing the image encoder.
            model.textContext = nil
            projector = try visionProjector(file, model: model, threads: threads, cancellation: cancellation, onLoad: options.onLoad)
        }
        var prompt = LocalPrompt(
            family: model.family, thinking: requestedThinking, lfmThinking: model.lfmThinking,
            forcedTool: single?.name,
            mediaMarker: projector.map { String(cString: mtmd_get_marker($0.pointer)) },
            qwen3EmptyThought: model.qwen3Thinking == .toggle,
            gemma4EmptyThought: model.gemma4EmptyThought,
            lfm3AdditionalTools: model.lfm3AdditionalTools,
            firstStringArgument: first.flatMap { properties?[$0]?["type"] as? String == "string" ? $0 : nil },
            gigaSystem: model.gigaSystem
        )
        let contextLimit = min(max(3072, options.contextLimit), Self.maximumContextTokens, Int(llama_model_n_ctx_train(model.pointer)))
        guard contextLimit >= 512 else { throw LocalEngineError.context }
        let formatted = try prompt.render(
            system: messages.filter { $0.role == "system" },
            conversation: messages.filter { $0.role != "system" }, tools: tools
        )
        prompt.continuesToolTurn = model.family == .gemma4 && formatted.hasSuffix(LocalGemma4.thoughtPrefix)
        let requestedOutput = options.maxOutputTokens.map { max(1, $0) } ?? contextLimit
        let minimumOutput = min(384, contextLimit / 4, requestedOutput)
        let tokens: [llama_token]
        let media: VisionInput?
        if let projector {
            media = try VisionInput(prompt: formatted, images: imageData, projector: projector, cancellation: cancellation)
            tokens = []
        } else {
            media = nil
            tokens = try Self.promptTokens(formatted, vocab: model.vocab, maxTokens: contextLimit - minimumOutput) { count in
                options.onUsage(count)
                options.onContext(ContextUsage(tokens: count, limit: contextLimit))
            }
        }
        let promptTokens = media?.tokens ?? tokens.count
        let occupancy = max(promptTokens, media?.positions ?? 0)
        options.onUsage(promptTokens)
        options.onContext(ContextUsage(tokens: occupancy, limit: contextLimit))
        if options.autoCompact && occupancy > contextLimit * 4 / 5 { throw LocalEngineError.promptTooLong }
        guard occupancy + minimumOutput <= contextLimit else { throw LocalEngineError.promptTooLong }
        let outputLimit = min(requestedOutput, contextLimit - occupancy)
        let required = occupancy + outputLimit
        let contextSize = min(contextLimit, max(3072, ((required + 255) / 256) * 256))
        // Larger batches make fewer passes over mapped expert pages during prefill.
        let batchSize = model.compute == .cpu && model.family == .gigachat ? 512 : 128
        let state: DecodeContext
        if let textContext = model.textContext, textContext.limit == contextLimit, textContext.capacity >= required {
            // The thread budget can change without invalidating the conversation's KV cache.
            llama_set_n_threads(textContext.pointer, threads, threads)
            state = textContext
        } else {
            model.textContext = nil
            try cancellation.check()
            state = try DecodeContext(model: model.pointer, size: contextSize, limit: contextLimit,
                                      batchSize: batchSize, threads: threads, compute: model.compute)
            try model.applyAdapter(to: state.pointer)
            if media == nil { model.textContext = state }
        }
        let context = state.pointer
        llama_set_abort_callback(context, { data in
            guard let data else { return false }
            return Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }, Unmanaged.passUnretained(cancellation).toOpaque())
        defer {
            llama_set_abort_callback(context, nil, nil)
            withExtendedLifetime(cancellation) {}
        }
        guard state.capacity >= required, let batch = llama_batch_ext_init(context) else {
            throw LocalEngineError.context
        }
        defer { llama_batch_ext_free(batch) }

        func evaluate(_ batchTokens: ArraySlice<llama_token>, start: Int, logits: Bool) throws {
            try cancellation.check()
            llama_batch_ext_clear(batch)
            for (offset, token) in batchTokens.enumerated() {
                let index = llama_batch_ext_add_token(batch, 0, token)
                var position = llama_pos(start + offset)
                guard index >= 0, llama_batch_ext_set_pos(batch, index, &position) else {
                    throw LocalEngineError.generation
                }
                if logits, offset == batchTokens.count - 1 {
                    guard llama_batch_ext_set_output_logits(batch, index, true) else {
                        throw LocalEngineError.generation
                    }
                }
            }
            let status = llama_process(context, LLAMA_PROCESS_TYPE_DECODE, batch)
            if status != 0 {
                model.textContext = nil
                try cancellation.check()
                throw LocalEngineError.generation
            }
        }

        #if DEBUG
        let prefillStart = ProcessInfo.processInfo.systemUptime
        #endif
        let promptLength: Int
        if let media {
            promptLength = try media.evaluate(context: context, batchSize: batchSize, cancellation: cancellation)
        } else {
            let common = state.matchingPrefix(of: tokens)
            let start = state.reusePrefix(matching: common)
            reusedTokenCount = start
            Self.log.debug("GGUF prompt: reused \(start, privacy: .public) of \(tokens.count, privacy: .public) tokens")
            // Report work left after prefix reuse, just like LiteRT. A short
            // follow-up in a long chat should not flash a full prefill bar.
            let incoming = tokens.count - start
            let reportProgress = incoming > 256
            if reportProgress { options.onPrefill(0, incoming) }
            let transient = messages.last?.role == "tool" || (isQwen35 && tools.contains(where: \.isTemporary))
            // The assistant marker is a single special token on the hybrid
            // ChatML models. Stop before it: old reasoning/prefixes may be
            // stripped, whereas the complete user text is stable on replay.
            var lastRequestEnd: Int?
            if state.recurrent, model.family == .lfm3 || isQwen35,
               let marker = try? Self.promptTokens("<|im_start|>", vocab: model.vocab, maxTokens: 1, onUsage: { _ in }),
               let token = marker.first {
                lastRequestEnd = tokens.lastIndex(of: token)
            }
            var stableCatalog = 0
            if isQwen35, state.recurrent, start == 0,
               let catalog = try? prompt.qwen35StableToolCatalogPrefix(tools: tools),
               let catalogTokens = try? Self.promptTokens(catalog, vocab: model.vocab, maxTokens: tokens.count,
                                                          onUsage: { _ in }) {
                // A tokenizer can merge the catalog delimiter into the next
                // token. Save only the exact leading IDs in the full prompt.
                stableCatalog = catalogTokens.indices.first { catalogTokens[$0] != tokens[$0] } ?? catalogTokens.count
            }
            let checkpoint = state.checkpointPosition(promptCount: tokens.count, common: common,
                                                      transient: transient, stableCatalog: stableCatalog,
                                                      lastRequestEnd: lastRequestEnd)
            var position = start
            while position < tokens.count {
                if checkpoint > 0, position == checkpoint {
                    try cancellation.check()
                    state.saveCheckpoint(at: position, family: model.family)
                }
                let boundary = position < checkpoint ? checkpoint : tokens.count
                let end = min(position + batchSize, boundary)
                try evaluate(tokens[position..<end], start: position, logits: end == tokens.count)
                state.tokens.append(contentsOf: tokens[position..<end])
                if reportProgress { options.onPrefill(end - start, incoming) }
                position = end
            }
            promptLength = tokens.count
        }
        let defaultTemperature: Float
        if isQwen35 {
            defaultTemperature = ModelFamily.qwen35Temperature(thinking: requestedThinking)
        } else {
            defaultTemperature = model.suggestedTemperature
                ?? (tools.isEmpty ? (requestedThinking ? 0.6 : 0.45) : 0)
        }
        let selected = options.temperature.flatMap { $0.isFinite ? min(max(0, $0), 2) : nil }
        let temperature = selected ?? (prompt.forcedToolPrefix != nil && !isQwen35 ? 0 : defaultTemperature)
        guard let sampler = Self.makeSampler(temperature: temperature, model: model,
                                             thinking: requestedThinking, outputLimit: outputLimit) else {
            throw LocalEngineError.generation
        }
        // LFM3 and Qwen3.5 use the same sampling chain for prose and XML tool calls.
        let structured = model.family != .lfm3 && !isQwen35 && options.temperature == nil && temperature > 0 && !tools.isEmpty
            ? llama_sampler_init_greedy() : nil
        defer {
            llama_sampler_free(sampler)
            if let structured { llama_sampler_free(structured) }
        }
        if model.family == .lfm3 && temperature > 0 && model.repeatPenalty != 1 {
            // Repeat penalties include prompt tokens, even when their KV was reused.
            if let media {
                media.acceptTextTokens(in: sampler)
            } else {
                for token in tokens { llama_sampler_accept(sampler, token) }
            }
        }

        let latestUserText = messages.last(where: { $0.role == "user" })?.text
        var output = LocalOutput(prompt: prompt, tools: tools, latestUserText: latestUserText,
                                 onReasoning: options.onReasoning)
        var generated = 0
        defer { if generated > 0 { options.onUsage(promptTokens + generated) } }
        if let prefix = prompt.forcedToolPrefix {
            try output.append(Array(prefix.utf8)) { _ in }
        }
        // The first sample is available from prefill. Count only subsequent decode intervals.
        var firstSample: TimeInterval?
        var lastSample: TimeInterval = 0
        var lastUpdate: TimeInterval = 0
        defer {
            if let firstSample, generated > 1 {
                options.onDecode(.init(tokens: generated - 1, seconds: lastSample - firstSample))
            }
        }
        for offset in 0..<outputLimit {
            try cancellation.check()
            let token = llama_sampler_sample(output.generatingToolCall ? structured ?? sampler : sampler, context, -1)
            generated += 1
            lastSample = ProcessInfo.processInfo.systemUptime
            if let firstSample {
                if lastSample - lastUpdate >= 0.4 {
                    options.onDecode(.init(tokens: generated - 1, seconds: lastSample - firstSample))
                    lastUpdate = lastSample
                }
            } else {
                #if DEBUG
                lastPrefillSeconds = lastSample - prefillStart
                lastInputTokens = promptTokens - reusedTokenCount
                #endif
                firstSample = lastSample
                lastUpdate = lastSample
            }
            if generated.isMultiple(of: 16) { options.onUsage(promptTokens + generated) }
            let piece = try Self.piece(model.vocab, token)
            if model.family == .gigachat,
               llama_vocab_is_eog(model.vocab, token) || piece.elementsEqual(LocalPrompt.gigaMessageSeparator.utf8)
                || piece.elementsEqual(LocalPrompt.gigaMessageSeparatorToken.utf8) {
                try output.endGigaTurn()
                break
            }
            if model.family == .gemma4,
               token == llama_vocab_eot(model.vocab) || piece.elementsEqual("<turn|>".utf8) {
                try output.endGemmaTurn()
                break
            }
            if llama_vocab_is_eog(model.vocab, token) {
                if piece.elementsEqual(prompt.callMarkers.1.utf8) { try output.append(piece, emit: onText) }
                break
            }
            try output.append(piece, emit: onText)
            if output.stopped || offset + 1 == outputLimit { break }
            try evaluate([token][...], start: promptLength + offset, logits: true)
            if media == nil { state.tokens.append(token) }
        }
        try cancellation.check()
        return try output.finish(emit: onText)
    }

    private func load(_ file: URL, compute: DesktopCompute.Mode, cancellation: CancellationFlag,
                      onLoad: () -> Void) throws -> Model {
        let url = file.standardizedFileURL
        guard let identity = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              identity.isRegularFile == true, let size = identity.fileSize, size > 0 else {
            throw LocalEngineError.load
        }
        if let loaded,
           loaded.url == url, loaded.size == size, loaded.modified == identity.contentModificationDate,
           loaded.compute == compute {
            Self.log.debug("Reusing GGUF weights")
            return loaded
        }
        loaded = nil
        var parameters = llama_model_default_params()
        parameters.load_mode = LLAMA_LOAD_MODE_MMAP
        try cancellation.check()
        onLoad()
        Self.log.debug("Loading GGUF weights with \(compute.rawValue, privacy: .public)")
        _ = Self.backend
        let metalDevice = compute.usesGPU ? Self.metalDevice : nil
        if compute.usesGPU && metalDevice == nil { throw LocalEngineError.metalUnavailable }
        parameters.n_gpu_layers = compute.usesGPU ? -1 : 0
        if compute.usesCPUThreads { parameters.use_extra_bufts = false }
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let pointer = url.withUnsafeFileSystemRepresentation { path -> OpaquePointer? in
            guard let path else { return nil }
            // A leading null restricts CPU mode to CPU devices, including in the scheduler.
            var devices: [ggml_backend_dev_t?] = [metalDevice, nil]
            return devices.withUnsafeMutableBufferPointer { devices in
                parameters.devices = devices.baseAddress
                guard compute == .hybrid else { return llama_model_load_from_file(path, parameters) }
                // Same placement as llama.cpp --cpu-moe. Both the pattern and the
                // sentinel-terminated override array must outlive the load call.
                return #"\.ffn_(up|down|gate|gate_up)_(ch|)exps"#.withCString { pattern in
                    let overrides = [
                        llama_model_tensor_buft_override(pattern: pattern, buft: ggml_backend_cpu_buffer_type()),
                        llama_model_tensor_buft_override(pattern: nil, buft: nil)
                    ]
                    return overrides.withUnsafeBufferPointer {
                        parameters.tensor_buft_overrides = $0.baseAddress
                        return llama_model_load_from_file(path, parameters)
                    }
                }
            }
        }
        guard let pointer else {
            try cancellation.check()
            throw LocalEngineError.load
        }
        do {
            try cancellation.check()
            let model = try Model(pointer: pointer, url: url, size: size, modified: identity.contentModificationDate,
                                  compute: compute, metalDevice: metalDevice)
            loaded = model
            weightLoadCount += 1
            return model
        } catch {
            llama_model_free(pointer)
            throw error
        }
    }

    private func visionProjector(
        _ file: URL, model: Model, threads: Int32, cancellation: CancellationFlag, onLoad: () -> Void
    ) throws -> VisionProjector {
        let url = file.standardizedFileURL
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw LocalEngineError.invalidProjector
        }
        if let projector = model.visionProjector, projector.url == url, projector.size == size,
           projector.modified == attributes.contentModificationDate, projector.threads == threads {
            Self.log.debug("Reusing GGUF image encoder weights")
            return projector
        }
        model.visionProjector = nil
        let projector = try VisionProjector(file: url, size: size, modified: attributes.contentModificationDate,
                                             model: model, threads: threads, cancellation: cancellation, onLoad: onLoad)
        model.visionProjector = projector
        return projector
    }

    static func promptTokens(
        _ formatted: String, vocab: OpaquePointer, maxTokens: Int, onUsage: (Int) -> Void
    ) throws -> [llama_token] {
        let bytes = formatted.utf8.count
        guard bytes <= 1024 * 1024 else { throw LocalEngineError.promptTooLong }
        var tokens = [llama_token](repeating: 0, count: maxTokens)
        let count = formatted.withCString { text in
            llama_tokenize(vocab, text, Int32(bytes), &tokens, Int32(maxTokens), false, true)
        }
        if count < 0 {
            if count != Int32.min { onUsage(-Int(count)) }
            throw LocalEngineError.promptTooLong
        }
        guard count > 0 else { throw LocalEngineError.generation }
        return Array(tokens.prefix(Int(count)))
    }

    private static func makeSampler(temperature: Float, model: Model, thinking: Bool,
                                    outputLimit: Int) -> UnsafeMutablePointer<llama_sampler>? {
        if temperature == 0 { return llama_sampler_init_greedy() }
        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { return nil }
        let isQwen35 = model.family == .qwen35
        let topK = llama_sampler_init_top_k(isQwen35 ? 20 : model.topK)
        let topP = llama_sampler_init_top_p(isQwen35 ? (thinking ? 0.95 : 0.8) : model.topP, 1)
        let scale = llama_sampler_init_temp(temperature)
        // Gemma and Qwen3.5 apply temperature before the probability cutoff.
        var stages = model.family == .gemma4 || isQwen35 ? [topK, scale, topP] : [topK, topP, scale]
        stages.append(llama_sampler_init_dist(UInt32.max))
        if isQwen35 {
            // Apply the presence penalty to tokens generated in this round.
            stages.insert(llama_sampler_init_penalties(llama_vocab_n_tokens(model.vocab), Int32(outputLimit), 1, 0, 1.5), at: 0)
        } else if model.repeatPenalty != 1 {
            stages.insert(llama_sampler_init_penalties(llama_vocab_n_tokens(model.vocab), 64, model.repeatPenalty, 0, 0), at: 0)
        }
        for stage in stages {
            if let stage { llama_sampler_chain_add(sampler, stage) }
        }
        guard !stages.contains(nil) else {
            llama_sampler_free(sampler)
            return nil
        }
        return sampler
    }

    private static func piece(_ vocab: OpaquePointer, _ token: llama_token) throws -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        if count < 0 {
            guard count >= -4096 else { throw LocalEngineError.generation }
            buffer = [CChar](repeating: 0, count: -Int(count))
            count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, true)
        }
        guard count >= 0 else { throw LocalEngineError.generation }
        return buffer.prefix(Int(count)).map { UInt8(bitPattern: $0) }
    }
}

private final class DecodeContext {
    private static let log = Logger(subsystem: "SuperGemDesktop", category: "GGUF")
    let pointer: OpaquePointer
    let limit: Int
    let capacity: Int
    let recurrent: Bool
    private let slidingWindow: Int
    private let memory: llama_memory_t
    private var checkpoint: (count: Int, bytes: Data)?
    var tokens: [llama_token] = []

    init(model: OpaquePointer, size: Int, limit: Int, batchSize: Int, threads: Int32, compute: DesktopCompute.Mode) throws {
        self.limit = limit
        recurrent = llama_model_is_recurrent(model) || llama_model_is_hybrid(model)
        slidingWindow = Int(llama_model_n_swa(model))

        var parameters = llama_context_default_params()
        parameters.n_ctx = UInt32(size)
        parameters.n_batch = UInt32(batchSize)
        parameters.n_ubatch = UInt32(batchSize)
        parameters.n_outputs_max = 1
        parameters.n_threads = threads
        parameters.n_threads_batch = parameters.n_threads
        parameters.no_perf = true
        parameters.swa_full = false
        // In hybrid mode keep expert matmuls on CPU. Otherwise the scheduler
        // can copy their weights back to Metal on each prefill batch.
        parameters.op_offload = compute == .gpu
        parameters.offload_kqv = compute.usesGPU

        guard let context = llama_init_from_model(model, parameters) else { throw LocalEngineError.context }
        guard let memory = llama_get_memory(context) else {
            llama_free(context)
            throw LocalEngineError.context
        }
        pointer = context
        self.memory = memory
        capacity = Int(llama_n_ctx_seq(context))
    }

    deinit { llama_free(pointer) }

    func checkpointPosition(promptCount: Int, common: Int, transient: Bool, stableCatalog: Int,
                            lastRequestEnd: Int?) -> Int {
        guard recurrent, promptCount > 1 else { return 0 }
        let tail = lastRequestEnd ?? (promptCount - min(64, promptCount / 2))
        // With one bounded checkpoint prefer the whole conversation over a
        // small static catalog when reverting to it would require a long prefill.
        let target = stableCatalog > 0 && promptCount - stableCatalog <= 256 ? min(stableCatalog, tail) : tail
        guard transient else { return target }
        // Across tool rounds retain a compatible snapshot. If it was invalidated,
        // take the replacement before the first changed token.
        if checkpoint != nil { return 0 }
        return common > 0 ? min(common, target) : target
    }

    func matchingPrefix(of prompt: [llama_token]) -> Int {
        // Decode at least one token from the new prompt to obtain fresh logits.
        var common = 0
        while common < min(prompt.count - 1, tokens.count), prompt[common] == tokens[common] {
            common += 1
        }
        return common
    }

    func reusePrefix(matching common: Int) -> Int {
        if common > 0 {
            if recurrent {
                if common == tokens.count && Int(llama_memory_seq_pos_max(memory, 0)) == common - 1 {
                    return common
                }
                if let checkpoint, checkpoint.count <= common, restore(checkpoint.bytes),
                   trim(to: checkpoint.count) {
                    tokens.removeSubrange(checkpoint.count...)
                    return checkpoint.count
                }
            } else if trim(to: common) {
                tokens.removeSubrange(common...)
                return common
            }
        }
        llama_memory_clear(memory, false)
        tokens.removeAll(keepingCapacity: true)
        checkpoint = nil
        return 0
    }

    private func trim(to count: Int) -> Bool {
        if !recurrent {
            // With a compact SWA cache, earlier cells may have been overwritten as the old answer grew.
            let minimum = Int(llama_memory_seq_pos_min(memory, 0))
            guard minimum >= 0, minimum <= max(0, count - slidingWindow) else { return false }
        }
        guard llama_memory_seq_rm(memory, 0, llama_pos(count), -1) else { return false }
        return Int(llama_memory_seq_pos_max(memory, 0)) == count - 1
    }

    // Recurrent state summarizes all earlier tokens and cannot be truncated like attention KV.
    // Keep one partial snapshot. The full-attention layers stay in their existing KV cache.
    func saveCheckpoint(at count: Int, family: ModelFamily) {
        guard count > 0 else { return }
        if checkpoint?.count == count { return }
        let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
        let size = llama_state_seq_get_size_ext(pointer, 0, flags)
        let ceiling = (family == .qwen35 ? 64 : 16) * 1024 * 1024
        guard size > 0, size <= ceiling else {
            Self.log.debug("GGUF checkpoint size \(size, privacy: .public) is outside the budget")
            return
        }
        if checkpoint?.bytes.count != size {
            checkpoint = nil
            checkpoint = (count, Data(count: size))
        }
        let written = checkpoint?.bytes.withUnsafeMutableBytes { buffer in
            llama_state_seq_get_data_ext(pointer, buffer.bindMemory(to: UInt8.self).baseAddress, size, 0, flags)
        }
        if written == size {
            checkpoint?.count = count
        } else {
            checkpoint = nil
        }
    }

    private func restore(_ bytes: Data) -> Bool {
        let flags = llama_state_seq_flags(LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY)
        return bytes.withUnsafeBytes { buffer in
            llama_state_seq_set_data_ext(pointer, buffer.bindMemory(to: UInt8.self).baseAddress, bytes.count, 0, flags)
        } == bytes.count
    }
}

private final class CancellationFlag: @unchecked Sendable {
    private var cancelled = false
    private let lock = NSLock()

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }

    func check() throws {
        if isCancelled { throw CancellationError() }
        try Task.checkCancellation()
    }
}

/// Derive chat-template switches once when loading the model.
struct LocalModelFormat {
    let lfmThinking: Bool
    let lfm3Thinking: Bool
    let gemma4Thinking: Bool
    let gemma4EmptyThought: Bool
    let lfm3AdditionalTools: Bool

    init(_ pointer: OpaquePointer, url: URL, family: ModelFamily) {
        let modelLabels = ["general.name", "general.basename", "general.finetune", "general.description"]
            .map { Model.metadata(pointer, $0) }
        let labels = (modelLabels + [url.lastPathComponent]).joined(separator: " ").lowercased()
        lfmThinking = family == .lfm && labels.contains("thinking")
        lfm3Thinking = family == .lfm3 && !labels.contains("omni") && !labels.contains("audio")
        let template = family == .gemma4 || family == .lfm3
            ? llama_model_chat_template(pointer, nil).map { String(cString: $0) } : nil
        lfm3AdditionalTools = family == .lfm3 && template?.contains("<additional_tools>") == true
        gemma4Thinking = family == .gemma4 && template?.contains("<|think|>") == true
        // E2B and E4B use a plain model prefix. Larger Gemma 4 models explicitly close an empty thought.
        gemma4EmptyThought = template?.replacingOccurrences(of: "\\n", with: "\n")
            .contains(LocalGemma4.emptyThought) == true
    }
}

private final class Model {
    let pointer: OpaquePointer
    let vocab: OpaquePointer
    let url: URL
    let size: Int
    let modified: Date?
    let family: ModelFamily
    let compute: DesktopCompute.Mode
    let metalDevice: ggml_backend_dev_t?
    let gigaSystem: String?
    let qwen3Thinking: ThinkingSupport
    let lfmThinking: Bool
    let lfm3Thinking: Bool
    let lfm3AdditionalTools: Bool
    let gemma4Thinking: Bool
    let gemma4EmptyThought: Bool
    let suggestedTemperature: Float?
    let topK: Int32
    let topP: Float
    let repeatPenalty: Float
    var textContext: DecodeContext?
    var visionProjector: VisionProjector?
    private var adapterBase: StudioAdapter.Base?
    private var adapter: LoadedAdapter?
    private var adapterScale: Float = 0

    var supportsThinking: Bool { qwen3Thinking != .none || family == .qwen35 || lfmThinking || lfm3Thinking || gemma4Thinking }

    init(pointer: OpaquePointer, url: URL, size: Int, modified: Date?, compute: DesktopCompute.Mode,
         metalDevice: ggml_backend_dev_t?) throws {
        self.pointer = pointer
        self.compute = compute
        self.metalDevice = metalDevice
        self.url = url
        self.size = size
        self.modified = modified
        guard let vocab = llama_model_get_vocab(pointer) else { throw LocalEngineError.load }
        self.vocab = vocab
        let architecture = Self.metadata(pointer, "general.architecture")
        if compute == .hybrid, (Int(Self.metadata(pointer, architecture + ".expert_count")) ?? 0) < 2 {
            throw SuperGemError("Для гибридного режима нужна модель с несколькими экспертами.")
        }
        let template = llama_model_chat_template(pointer, nil).map { String(cString: $0) } ?? ""
        let basename = Self.metadata(pointer, "general.basename")
        let name = basename.isEmpty ? Self.metadata(pointer, "general.name") : basename
        let chat = try ModelFamily.localFormat(
            architecture: architecture, tokenizer: Self.metadata(pointer, "tokenizer.ggml.pre"),
            template: template, name: name
        )
        family = chat.family
        qwen3Thinking = family.usesQwen3ChatTemplate ? ModelMetadata.qwenThinking(
            template: template, name: name,
            fineTune: Self.metadata(pointer, "general.finetune")
        ) : .none
        gigaSystem = chat.gigaSystem
        let format = LocalModelFormat(pointer, url: url, family: family)
        lfmThinking = format.lfmThinking
        lfm3Thinking = format.lfm3Thinking
        gemma4Thinking = format.gemma4Thinking
        gemma4EmptyThought = format.gemma4EmptyThought
        lfm3AdditionalTools = format.lfm3AdditionalTools
        let gemma4 = family == .gemma4
        let temperature = Float(Self.metadata(pointer, "general.sampling.temp"))
        suggestedTemperature = family == .gigachat ? 0 : temperature.flatMap { (0...2).contains($0) ? $0 : nil } ?? (gemma4 ? 1 : nil)
        topK = Int32(Self.metadata(pointer, "general.sampling.top_k")).flatMap { $0 >= 0 ? $0 : nil } ?? (gemma4 ? 64 : 40)
        let defaultTopP: Float = gemma4 ? 0.95 : (family == .lfm3 ? 1 : 0.9)
        topP = Float(Self.metadata(pointer, "general.sampling.top_p")).flatMap { (0...1).contains($0) ? $0 : nil } ?? defaultTopP
        repeatPenalty = Float(Self.metadata(pointer, "general.sampling.penalty_repeat"))
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 1
    }

    deinit {
        textContext = nil
        visionProjector = nil
        adapter = nil
        llama_model_free(pointer)
    }

    func checkAdapter(_ data: Data, cancellation: CancellationFlag) throws {
        if adapterBase == nil {
            guard family.supportsStudioAdapter else { throw StudioAdapter.Failure.incompatible }
            let checksum = try StudioAdapter.checksum(of: url) { try cancellation.check() }
            adapterBase = try StudioAdapter.inspectBase(at: url, checksum: checksum)
        }
        guard let base = adapterBase else { throw StudioAdapter.Failure.incompatible }
        _ = try StudioAdapter.validate(data, against: base)
        try cancellation.check()
    }

    func configureAdapter(_ options: LocalAdapter?, cancellation: CancellationFlag) throws {
        if let options, !(0...2).contains(options.scale) { throw StudioAdapter.Failure.invalidScale }
        guard let options, options.scale > 0 else {
            if adapter != nil {
                textContext = nil
                adapter = nil
                adapterScale = 0
            }
            return
        }
        let url = options.url.standardizedFileURL
        let identity = try StudioAdapter.identity(of: url)
        if let adapter, adapter.url == url, adapter.identity == identity {
            if adapterScale != options.scale {
                textContext = nil
                adapterScale = options.scale
            }
            return
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try StudioAdapter.read(file)
        if let expected = options.expectedSHA256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw StudioAdapter.Failure.invalid }
        }
        try checkAdapter(data, cancellation: cancellation)

        // Validate and load the same open file even if another process replaces its path.
        try file.seek(toOffset: 0)
        let descriptor = dup(file.fileDescriptor)
        guard descriptor >= 0 else { throw StudioAdapter.Failure.load }
        guard let stream = fdopen(descriptor, "rb") else {
            close(descriptor)
            throw StudioAdapter.Failure.load
        }
        defer { fclose(stream) }
        guard let pointer = llama_adapter_lora_init_from_file_ptr(self.pointer, stream) else {
            throw StudioAdapter.Failure.load
        }
        let replacement = LoadedAdapter(url: url, identity: identity, pointer: pointer)
        try cancellation.check()
        textContext = nil
        adapter = replacement
        adapterScale = options.scale
    }

    func applyAdapter(to context: OpaquePointer) throws {
        guard let adapter else { return }
        var pointer: OpaquePointer? = adapter.pointer
        var scale = adapterScale
        guard llama_set_adapters_lora(context, &pointer, 1, &scale) == 0 else {
            throw StudioAdapter.Failure.load
        }
    }

    fileprivate static func metadata(_ pointer: OpaquePointer, _ key: String) -> String {
        var value = [CChar](repeating: 0, count: 256)
        guard llama_model_meta_val_str(pointer, key, &value, value.count) >= 0 else { return "" }
        return String(cString: value)
    }
}
private final class LoadedAdapter {
    let url: URL
    let identity: StudioAdapter.Identity
    let pointer: OpaquePointer

    init(url: URL, identity: StudioAdapter.Identity, pointer: OpaquePointer) {
        self.url = url
        self.identity = identity
        self.pointer = pointer
    }

    deinit { llama_adapter_lora_free(pointer) }
}

// External imports and Studio transfers share the validated on-device representation.
enum StudioAdapter {
    static let maximumFileBytes = 256 * 1024 * 1024
    static let maximumTargets = 4096

    struct Target: Codable, Hashable, Sendable {
        let layer: Int
        let projection: String
        let input: Int
        let output: Int

        var key: String { "blk.\(layer).\(projection).weight" }
    }

    static func projections(for architecture: String) -> [String] {
        let dense = ["ffn_down", "ffn_gate", "ffn_up", "attn_q", "attn_k", "attn_v", "attn_output"]
        switch architecture {
        case "lfm2", "lfm3": return dense + ["shortconv.in_proj", "shortconv.out_proj"]
        case "qwen3": return dense
        case "qwen35": return dense + ["attn_qkv", "ssm_out"]
        case "gemma4": return dense + ["proj"]
        case "gemma3": return dense
        default: return ["ffn_down"]
        }
    }

    static func supportsMultipleTargets(architecture: String) -> Bool {
        ["lfm2", "lfm3", "qwen3", "qwen35"].contains(architecture)
    }

    struct Base: Sendable {
        let checksum: String
        let architecture: String
        let layer: Int
        let input: Int
        let output: Int
        let projection: String
        let previousInput: Int?
        let targetsByKey: [String: Target]

        init(checksum: String, architecture: String, layer: Int, input: Int, output: Int,
             projection: String = "ffn_down", previousInput: Int? = nil, targets: [Target]? = nil) {
            self.checksum = checksum
            self.architecture = architecture
            self.layer = layer
            self.input = input
            self.output = output
            self.projection = projection
            self.previousInput = previousInput
            let final = Target(layer: layer, projection: projection, input: input, output: output)
            let previous = previousInput.map { Target(layer: layer - 1, projection: projection, input: $0, output: output) }
            self.targetsByKey = (targets ?? ([final] + [previous].compactMap { $0 })).reduce(into: [:]) {
                $0[$1.key] = $1
            }
        }
    }

    struct Identity: Equatable {
        let size: Int
        let modified: Date?
        let inode: UInt64?
    }

    enum Failure: LocalizedError {
        case invalid, incompatible, invalidScale, load

        var errorDescription: String? {
            switch self {
            case .invalid: "Файл повреждён или формат LoRA не поддерживается."
            case .incompatible: "Адаптер не подходит выбранному файлу модели."
            case .invalidScale: "Сила адаптера должна быть от 0 до 2."
            case .load: "Не удалось подключить LoRA-адаптер."
            }
        }
    }

    static func identity(of url: URL) throws -> Identity {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard info[.type] as? FileAttributeType == .typeRegular,
              let size = info[.size] as? Int, (1...maximumFileBytes).contains(size) else {
            throw Failure.invalid
        }
        return Identity(size: size, modified: info[.modificationDate] as? Date,
                        inode: (info[.systemFileNumber] as? NSNumber)?.uint64Value)
    }

    static func read(from url: URL) throws -> Data {
        _ = try identity(of: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try read(file)
    }

    static func read(_ file: FileHandle) throws -> Data {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...Int64(maximumFileBytes)).contains(info.st_size),
              let data = try file.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { throw Failure.invalid }
        return data
    }

    static func checksum(of url: URL, checkCancellation: () throws -> Void) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try checkCancellation()
            let finished = try autoreleasepool {
                guard let block = try file.read(upToCount: 2 * 1024 * 1024), !block.isEmpty else { return true }
                hash.update(data: block)
                return false
            }
            if finished { break }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func inspectBase(at url: URL, checksum: String) throws -> Base {
        let header = url.withUnsafeFileSystemRepresentation { path in
            path.flatMap { gguf_init_from_file($0, gguf_init_params(no_alloc: true, ctx: nil)) }
        }
        guard let header else { throw Failure.incompatible }
        defer { gguf_free(header) }
        let architectureKey = gguf_find_key(header, "general.architecture")
        guard architectureKey >= 0, gguf_get_kv_type(header, architectureKey) == GGUF_TYPE_STRING else {
            throw Failure.incompatible
        }
        let architecture = String(cString: gguf_get_val_str(header, architectureKey))
        let layerKey = gguf_find_key(header, architecture + ".block_count")
        guard ModelFamily.studioFamily(architecture: architecture) != nil, layerKey >= 0,
              gguf_get_kv_type(header, layerKey) == GGUF_TYPE_UINT32 else { throw Failure.incompatible }
        func optionalCount(_ suffix: String) throws -> Int {
            let key = gguf_find_key(header, architecture + "." + suffix)
            if key < 0 { return 0 }
            guard gguf_get_kv_type(header, key) == GGUF_TYPE_UINT32 else { throw Failure.incompatible }
            return Int(gguf_get_val_u32(header, key))
        }
        // MTP blocks predict extra tokens. They are outside the normal decoding graph.
        let layer = try Int(gguf_get_val_u32(header, layerKey)) - optionalCount("nextn_predict_layers") - 1
        let perLayerWidth = try architecture == "gemma4" ? optionalCount("embedding_length_per_layer_input") : 0
        let projection = perLayerWidth > 0 ? "proj" : "ffn_down"
        let allowed = Set(projections(for: architecture))
        let count = gguf_get_n_tensors(header)
        guard layer >= 0, count > 0 else { throw Failure.incompatible }
        // Enumerate the actual matrices. A decoder can apply adapters to early
        // or sparse layers even when Studio only trains a short suffix.
        var targets = [Target]()
        for index in 0..<count {
            let name = String(cString: gguf_get_tensor_name(header, index))
            guard name.hasPrefix("blk."), name.hasSuffix(".weight") else { continue }
            let parts = name.split(separator: ".", maxSplits: 2)
            guard parts.count == 3, let block = Int(parts[1]), (0...layer).contains(block) else { continue }
            let label = String(parts[2].dropLast(".weight".count))
            guard allowed.contains(label), let shape = gguf_get_tensor_ne(header, index),
                  (1...65_536).contains(shape[0]), (1...65_536).contains(shape[1]),
                  shape[2] == 1, shape[3] == 1 else { continue }
            let target = Target(layer: block, projection: label, input: Int(shape[0]), output: Int(shape[1]))
            if name == target.key { targets.append(target) }
        }
        guard let final = targets.first(where: { $0.layer == layer && $0.projection == projection }),
              perLayerWidth == 0 || perLayerWidth == final.input else { throw Failure.incompatible }
        let previous = targets.first { $0.layer == layer - 1 && $0.projection == projection }
        return Base(checksum: checksum, architecture: architecture, layer: layer, input: final.input, output: final.output,
                    projection: projection, previousInput: previous?.output == final.output ? previous?.input : nil,
                    targets: targets)
    }

    static func validate(_ data: Data, against base: Base) throws -> String {
        try inspect(data, baseChecksum: base.checksum, base: base)
    }

    // Studio can transfer a saved version even if the original base was moved.
    // The runtime additionally checks the actual base dimensions before use.
    static func inspect(_ data: Data, baseChecksum: String) throws -> String {
        try inspect(data, baseChecksum: baseChecksum, base: nil)
    }

    private static func inspect(_ data: Data, baseChecksum: String, base: Base?) throws -> String {
        guard data.count <= maximumFileBytes else { throw Failure.invalid }
        return try data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            guard try reader.integer(UInt32.self) == 0x4655_4747,
                  try reader.integer(UInt32.self) == 3 else { throw Failure.invalid }
            let tensorCount = try reader.integer(UInt64.self)
            guard (2...UInt64(maximumTargets * 2)).contains(tensorCount), tensorCount.isMultiple(of: 2) else {
                throw Failure.invalid
            }
            let entries = try reader.integer(UInt64.self)
            guard (6...8).contains(entries) else { throw Failure.invalid }
            var seen = Set<String>()
            var strings: [String: String] = [:]
            for _ in 0..<entries {
                let key = try reader.string(maximum: 64)
                guard seen.insert(key).inserted else { throw Failure.invalid }
                let type = try reader.integer(UInt32.self)
                switch key {
                case "general.type", "general.architecture", "adapter.type", "supergem.base_sha256",
                     "general.name", "general.description":
                    guard type == 8 else { throw Failure.invalid }
                    strings[key] = try reader.string(maximum: key == "general.description" ? 1024 : 256)
                case "adapter.lora.alpha":
                    guard type == 6 else { throw Failure.invalid }
                    let alpha = Float(bitPattern: try reader.integer(UInt32.self))
                    guard alpha.isFinite, alpha > 0 else { throw Failure.invalid }
                case "general.alignment":
                    guard type == 4, try reader.integer(UInt32.self) == 32 else { throw Failure.invalid }
                default: throw Failure.invalid
                }
            }
            guard strings["general.type"] == "adapter", strings["adapter.type"] == "lora",
                  seen.contains("adapter.lora.alpha"), let architecture = strings["general.architecture"],
                  ModelFamily.studioFamily(architecture: architecture) != nil,
                  let checksum = strings["supergem.base_sha256"], checksum.utf8.count == 64,
                  checksum.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let name = strings["general.name"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty, name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                throw Failure.invalid
            }
            guard checksum == baseChecksum, base == nil || architecture == base?.architecture else { throw Failure.incompatible }
            var tensors: [Tensor] = []
            var payloadEnd = 0
            var rank: Int?
            var targetKeys = Set<String>()
            let allowedProjections = projections(for: architecture)
            for _ in 0..<(Int(tensorCount) / 2) {
                let a = try reader.tensor()
                let b = try reader.tensor()
                let parts = a.name.split(separator: ".", maxSplits: 2)
                let suffix = ".weight.lora_a"
                guard parts.count == 3, let layer = Int(parts[1]), (0...Int(Int32.max)).contains(layer),
                      parts[2].hasSuffix(suffix) else { throw Failure.invalid }
                let projection = String(parts[2].dropLast(suffix.count))
                let target = Target(layer: layer, projection: projection, input: a.first, output: b.second)
                guard allowedProjections.contains(projection), targetKeys.insert(target.key).inserted,
                      a.name == target.key + ".lora_a", b.name == target.key + ".lora_b" else { throw Failure.invalid }
                if let base {
                    guard base.targetsByKey[target.key] == target else { throw Failure.incompatible }
                }
                guard (1...1024).contains(a.second), b.first == a.second, rank == nil || rank == a.second,
                      a.offset == aligned(payloadEnd), b.offset == aligned(a.offset + a.byteCount),
                      b.byteCount <= maximumFileBytes - b.offset else {
                    throw Failure.invalid
                }
                rank = a.second
                payloadEnd = b.offset + b.byteCount
                tensors.append(contentsOf: [a, b])
            }
            let start = aligned(reader.offset)
            let end = start + payloadEnd
            guard bytes.count == end || bytes.count == aligned(end) else { throw Failure.invalid }
            for tensor in tensors {
                let lower = start + tensor.offset
                for position in stride(from: lower, to: lower + tensor.byteCount, by: 2) {
                    let bits = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: position, as: UInt16.self))
                    guard bits & 0x7c00 != 0x7c00 else { throw Failure.invalid }
                }
            }
            return name
        }
    }

    private static func aligned(_ value: Int) -> Int { (value + 31) & ~31 }

    fileprivate struct Tensor {
        let name: String
        let first: Int
        let second: Int
        let offset: Int

        var byteCount: Int { first * second * 2 }
    }

    struct Reader {
        let bytes: UnsafeRawBufferPointer
        private(set) var offset = 0

        mutating func integer<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let width = MemoryLayout<T>.size
            guard width <= bytes.count - offset else { throw Failure.invalid }
            let value = bytes.loadUnaligned(fromByteOffset: offset, as: T.self)
            offset += width
            return T(littleEndian: value)
        }

        mutating func string(maximum: Int) throws -> String {
            let count = try integer(UInt64.self)
            guard count <= maximum, count <= bytes.count - offset else { throw Failure.invalid }
            let end = offset + Int(count)
            let content = bytes[offset..<end]
            guard !content.contains(0), let value = String(bytes: content, encoding: .utf8) else { throw Failure.invalid }
            offset = end
            return value
        }

        mutating func skipMetadata(_ type: UInt32) throws {
            if type == 9 {
                let element = try integer(UInt32.self), count = try integer(UInt64.self)
                guard element != 9, count <= 65_536 else { throw Failure.invalid }
                for _ in 0..<count { try skipMetadata(element) }
                return
            }
            let size: Int
            switch type {
            case 0, 1, 7: size = 1
            case 2, 3: size = 2
            case 4, 5, 6: size = 4
            case 8:
                let length = try integer(UInt64.self)
                guard length <= 4_194_304 else { throw Failure.invalid }
                size = Int(length)
            case 10, 11, 12: size = 8
            default: throw Failure.invalid
            }
            guard size <= bytes.count - offset else { throw Failure.invalid }
            offset += size
        }

        fileprivate mutating func tensor() throws -> Tensor {
            let name = try string(maximum: 64)
            guard try integer(UInt32.self) == 2 else { throw Failure.invalid }
            let first = try integer(UInt64.self)
            let second = try integer(UInt64.self)
            guard (1...65_536).contains(first), (1...65_536).contains(second),
                  try integer(UInt32.self) == 1 else { throw Failure.invalid }
            let offset = try integer(UInt64.self)
            guard offset <= maximumFileBytes else { throw Failure.invalid }
            return Tensor(name: name, first: Int(first), second: Int(second), offset: Int(offset))
        }
    }
}

private final class VisionProjector {
    let threads: Int32
    let pointer: OpaquePointer
    let url: URL
    let size: Int
    let modified: Date?

    init(file: URL, size: Int, modified: Date?, model: Model, threads: Int32, cancellation: CancellationFlag,
         onLoad: () -> Void) throws {
        self.threads = threads
        url = file
        self.size = size
        self.modified = modified
        try cancellation.check()
        onLoad()
        Logger(subsystem: "SuperGemDesktop", category: "GGUF").debug("Loading GGUF image encoder weights")
        var parameters = mtmd_context_params_default()
        parameters.use_gpu = model.compute.usesGPU
        parameters.device = model.metalDevice
        parameters.warmup = false
        parameters.print_timings = false
        parameters.n_threads = threads
        parameters.progress_callback = { _, data in
            guard let data else { return true }
            return !Unmanaged<CancellationFlag>.fromOpaque(data).takeUnretainedValue().isCancelled
        }
        parameters.progress_callback_user_data = Unmanaged.passUnretained(cancellation).toOpaque()
        let loaded = withExtendedLifetime(cancellation) {
            file.withUnsafeFileSystemRepresentation { path in
                path.flatMap { mtmd_init_from_file($0, model.pointer, parameters) }
            }
        }
        guard let loaded else {
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        let requiresMRoPE = model.family == .qwen3vl || model.family == .qwen35
        guard mtmd_support_vision(loaded), (!requiresMRoPE || mtmd_decode_use_mrope(loaded)),
              !cancellation.isCancelled else {
            mtmd_free(loaded)
            try cancellation.check()
            throw LocalEngineError.invalidProjector
        }
        pointer = loaded
    }

    deinit { mtmd_free(pointer) }
}

private final class VisionInput {
    private let projector: VisionProjector
    private let chunks: OpaquePointer
    let tokens: Int
    let positions: Int

    init(prompt: String, images: [Data], projector: VisionProjector, cancellation: CancellationFlag) throws {
        self.projector = projector
        guard prompt.utf8.count <= 1024 * 1024 else { throw LocalEngineError.promptTooLong }
        guard images.count <= 12 else { throw LocalEngineError.promptTooLong }
        var bitmaps: [OpaquePointer?] = []
        defer { bitmaps.forEach { mtmd_bitmap_free($0) } }
        for image in images {
            try cancellation.check()
            bitmaps.append(try Self.bitmap(from: image))
        }
        guard let chunks = mtmd_input_chunks_init() else { throw LocalEngineError.context }
        let result = prompt.withCString { text in
            var input = mtmd_input_text(text: text, text_len: prompt.utf8.count, add_special: false, parse_special: true)
            return bitmaps.withUnsafeBufferPointer {
                mtmd_tokenize(projector.pointer, chunks, &input, $0.baseAddress, $0.count)
            }
        }
        guard result == 0 else {
            mtmd_input_chunks_free(chunks)
            throw LocalEngineError.invalidImage
        }
        self.chunks = chunks
        tokens = mtmd_helper_get_n_tokens(chunks)
        positions = Int(mtmd_helper_get_n_pos(chunks))
    }

    func evaluate(context: OpaquePointer, batchSize: Int, cancellation: CancellationFlag) throws -> Int {
        let count = mtmd_input_chunks_size(chunks)
        var position: llama_pos = 0
        for index in 0..<count {
            try cancellation.check()
            guard let chunk = mtmd_input_chunks_get(chunks, index) else { throw LocalEngineError.generation }
            let result = mtmd_helper_eval_chunk_single(
                projector.pointer, context, chunk, position, 0, Int32(batchSize), index == count - 1, &position
            )
            try cancellation.check()
            guard result == 0 else { throw LocalEngineError.generation }
        }
        return Int(position)
    }

    func acceptTextTokens(in sampler: UnsafeMutablePointer<llama_sampler>) {
        for index in 0..<mtmd_input_chunks_size(chunks) {
            var count = 0
            guard let chunk = mtmd_input_chunks_get(chunks, index),
                  let tokens = mtmd_input_chunk_get_tokens_text(chunk, &count) else { continue }
            for token in UnsafeBufferPointer(start: tokens, count: count) {
                llama_sampler_accept(sampler, token)
            }
        }
    }

    deinit { mtmd_input_chunks_free(chunks) }

    private static func bitmap(from data: Data) throws -> OpaquePointer {
        guard data.count <= 20 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1280
              ] as CFDictionary) else { throw LocalEngineError.invalidImage }
        let width = image.width
        let height = image.height
        guard let surface = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
        ), let storage = surface.data else { throw LocalEngineError.invalidImage }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        surface.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        surface.fill(bounds)
        surface.draw(image, in: bounds)
        let rgba = storage.assumingMemoryBound(to: UInt8.self)
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        for pixel in 0..<(width * height) {
            rgb[pixel * 3] = rgba[pixel * 4]
            rgb[pixel * 3 + 1] = rgba[pixel * 4 + 1]
            rgb[pixel * 3 + 2] = rgba[pixel * 4 + 2]
        }
        guard let result = rgb.withUnsafeBufferPointer({
            mtmd_bitmap_init(UInt32(width), UInt32(height), $0.baseAddress)
        }) else { throw LocalEngineError.invalidImage }
        return result
    }
}
#else
#error("Run make bootstrap to install Vendor/llama.xcframework")
#endif
