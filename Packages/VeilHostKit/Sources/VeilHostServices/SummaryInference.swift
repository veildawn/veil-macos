import Foundation
import llama

/// Serialize inference and keep only the weights warm. Each request has a fresh KV cache.
actor SummaryInference {
    private static let backend: Void = {
        // Avoid emitting model metadata and verbose tensor diagnostics to host logs.
        llama_log_set({ _, _, _ in }, nil)
        llama_backend_init()
    }()
    private final class Weights {
        let model: OpaquePointer
        let adapter: OpaquePointer?
        init(file: URL) throws {
            _ = SummaryInference.backend
            var params = llama_model_default_params()
            #if arch(arm64)
            params.n_gpu_layers = 99
            #else
            params.n_gpu_layers = 0
            #endif
            guard let model = llama_model_load_from_file(file.path, params) else { throw CocoaError(.fileReadCorruptFile) }
            self.model = model
            // The model owns the adapter. A personal adapter is scoped to the exact base
            // digest and stays in the host data directory, outside the application bundle.
            let personal = file.deletingPathExtension().appendingPathExtension("summary-lora.gguf")
            if FileManager.default.isReadableFile(atPath: personal.path),
               let local = llama_adapter_lora_init(model, personal.path) {
                adapter = local
            } else {
                adapter = HostBundle.resource("Qwen3.5-0.8B-Summary", extension: "gguf").flatMap {
                    llama_adapter_lora_init(model, $0.path)
                }
            }
        }
        deinit { llama_model_free(model) }
    }
    private var weights: Weights?
    private var expiry: Task<Void, Never>?

    func unload() {
        expiry?.cancel()
        expiry = nil
        weights = nil
    }

    func generate(file: URL, prompt: String, limit: Int, prefill: String = "") throws -> String? {
        try Task.checkCancellation()
        if weights == nil { weights = try Weights(file: file) }
        expiry?.cancel()
        defer {
            expiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(120))
                if !Task.isCancelled { await self?.unload() }
            }
        }
        guard let model = weights?.model, let vocab = llama_model_get_vocab(model) else { return nil }
        // Use Qwen's non-thinking assistant prefix. Never parse special tokens from excerpts.
        func tokenize(_ text: String, special: Bool) -> [llama_token] {
            var tokens = [llama_token](repeating: 0, count: text.utf8.count + 8)
            let capacity = Int32(tokens.count)
            let n = llama_tokenize(vocab, text, Int32(text.utf8.count), &tokens, capacity, false, special)
            return n > 0 ? Array(tokens.prefix(Int(n))) : []
        }
        let tokens = tokenize("<|im_start|>user\n", special: true)
            + tokenize(prompt, special: false)
            + tokenize("<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n", special: true)
        // A repair title can contain user text. It must never introduce chat control tokens.
        let prefix = prefill.isEmpty ? [] : tokenize(prefill, special: false)
        guard prefill.isEmpty || !prefix.isEmpty, tokens.count + limit <= 4096, prefix.count < limit else { return nil }
        var params = llama_context_default_params()
        params.n_ctx = 4096
        params.n_batch = 128
        params.n_ubatch = params.n_batch
        guard let ctx = llama_init_from_model(model, params) else { return nil }
        defer { llama_free(ctx) }
        var handle = weights?.adapter
        if handle != nil {
            var scale: Float = 0.8
            guard llama_set_adapters_lora(ctx, &handle, 1, &scale) == 0 else { return nil }
        }
        guard let batch = llama_batch_ext_init(ctx) else { return nil }
        defer { llama_batch_ext_free(batch) }
        guard let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params()) else { return nil }
        defer { llama_sampler_free(sampler) }
        llama_sampler_chain_add(sampler, llama_sampler_init_temp(0.1))
        llama_sampler_chain_add(sampler, llama_sampler_init_dist(0))

        var output = [CChar]()
        var position: Int32 = 0
        var next = (tokens + prefix)[...]
        for _ in prefix.count..<limit {
            while !next.isEmpty {
                try Task.checkCancellation()
                llama_batch_ext_clear(batch)
                for token in next.prefix(Int(params.n_batch)) {
                    let index = llama_batch_ext_add_token(batch, 0, token)
                    guard index >= 0, llama_batch_ext_set_pos(batch, index, &position),
                          llama_batch_ext_set_output_logits(batch, index, next.count == 1) else { return nil }
                    position += 1
                    next = next.dropFirst()
                }
                guard llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch) == 0 else { return nil }
            }
            let token = llama_sampler_sample(sampler, ctx, -1)
            if llama_vocab_is_eog(vocab, token) {
                return prefill + String(decoding: output.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            var piece = [CChar](repeating: 0, count: 512)
            let count = llama_token_to_piece(vocab, token, &piece, 512, 0, false)
            guard count > 0 else { return nil }
            output.append(contentsOf: piece.prefix(Int(count)))
            next = [token][...]
        }
        return nil // Never display a truncated claim about the outcome.
    }
}
