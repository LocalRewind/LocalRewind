// Copyright © 2026 Apple Inc.
// Adapted from mlx-swift-lm 3.32.3's GuidedGenerationLoop to support sampling.
// See ThirdPartyLicenses/mlx-swift-lm.txt for the MIT license.

import MLX
import MLXLMCommon
import MLXGuidedGeneration

/// Keeps grammar masks, fast-forwarding, cache capacity, and completion safeguards
/// while sampling free choices at the requested temperature.
enum TemperatureGuidedGenerationLoop {
    static func run(
        input: LMInput, context: ModelContext, constraint: GrammarConstraint,
        maxTokens: Int, vocabSize: Int, kvCache: KVCacheConfiguration,
        temperature: Float, closingBias: MLXArray?, whitespaceBias: MLXArray?,
        whitespaceTokenIDs: Set<Int>, emit: (String) -> Bool
    ) throws {
        let model = context.model
        let parameters = GenerateParameters(kvCache: kvCache, temperature: temperature)
        let cache = try model.newCache(parameters: parameters)
        try validateKVCacheCompatibility(cache, configuration: kvCache)
        var state: LMOutput.State?
        var logits: MLXArray
        switch try model.prepare(input, cache: cache, state: nil,
            prefill: .init(stepSize: PrefillParameters.defaultStepSize)) {
        case .tokens(let tokens):
            let result = model(tokens[text: .newAxis], cache: cache, state: nil)
            state = result.state
            logits = result.logits
        case .logits(let result):
            state = result.state
            logits = result.logits
        }

        var stopTokens = Set(context.configuration.eosTokenIds)
        if let eos = context.tokenizer.eosTokenId { stopTokens.insert(eos) }
        for token in context.configuration.extraEOSTokens {
            if let id = context.tokenizer.convertTokenToId(token) { stopTokens.insert(id) }
        }
        let sampler = parameters.sampler()
        var detokenizer = NaiveStreamingDetokenizer(tokenizer: context.tokenizer)
        var whitespaceTracker = WhitespaceRunTracker(whitespaceTokenIDs: whitespaceTokenIDs)
        var tokenCount = 0
        let logitDim = logits.shape[logits.ndim - 1]
        var mask = try constraint.computeMask()
        var maskArray = buildMaskArray(mask, vocabSize: vocabSize, logitDim: logitDim)

        while tokenCount < maxTokens {
            try Task.checkCancellation()
            if mask.isTerminated { return }
            var bias: MLXArray?
            if mask.needsApply {
                if tokenCount >= maxTokens - 64 { bias = closingBias }
                if let whitespaceBias, whitespaceTracker.isActive {
                    bias = bias.map { $0 + whitespaceBias } ?? whitespaceBias
                }
            }
            let token = Int(sample(logits: logits[0..., -1, 0...],
                mask: maskArray, bias: bias, sampler: sampler).item(UInt32.self))
            if whitespaceBias != nil { _ = whitespaceTracker.record(tokenID: token) }
            if mask.needsApply,
               token == context.tokenizer.unknownTokenId || stopTokens.contains(token) {
                return
            }
            let committed = try constraint.commitToken(Int32(token))
            detokenizer.append(token: token)
            if let text = detokenizer.next(), !emit(text) { return }
            tokenCount += 1
            if committed.isTerminated { return }

            // Grammar-forced tokens retain the upstream fast-forward behavior.
            for forced in committed.tokens {
                if tokenCount >= maxTokens { throw GuidedGenerationError.incompleteOutput }
                detokenizer.append(token: Int(forced))
                if let text = detokenizer.next(), !emit(text) { return }
                tokenCount += 1
            }
            if tokenCount >= maxTokens { throw GuidedGenerationError.incompleteOutput }
            let nextTokens = committed.tokens.isEmpty ? [Int32(token)] : committed.tokens
            for next in nextTokens {
                let result = model(LMInput.Text(tokens: MLXArray([next]))[text: .newAxis],
                    cache: cache.isEmpty ? nil : cache, state: state)
                state = result.state
                logits = result.logits
            }
            // Compute the CPU grammar mask while the next GPU pass runs.
            asyncEval(logits)
            mask = try constraint.computeMask()
            maskArray = buildMaskArray(mask, vocabSize: vocabSize, logitDim: logitDim)
            eval(logits)
        }
        throw GuidedGenerationError.incompleteOutput
    }

    /// Biases and the hard grammar mask are applied before temperature sampling.
    static func sample(logits: MLXArray, mask: MLXArray?, bias: MLXArray?,
                       sampler: any LogitSampler) -> MLXArray {
        var logits = logits
        if let mask { logits = logits + mask }
        if let bias {
            let dimension = logits.shape[logits.ndim - 1]
            if bias.size < dimension {
                logits = logits + concatenated([bias, MLXArray.zeros([dimension - bias.size])])
            } else {
                logits = logits + bias[0..<dimension]
            }
        }
        return sampler.sample(logits: logits)
    }

    private static func buildMaskArray(_ mask: MaskResult, vocabSize: Int,
                                       logitDim: Int) -> MLXArray? {
        guard mask.needsApply else { return nil }
        var values = [Float](repeating: -.infinity, count: logitDim)
        for index in 0..<min(vocabSize, logitDim) {
            let word = UInt32(bitPattern: mask.mask[index / 32])
            if word & (UInt32(1) << (index % 32)) != 0 { values[index] = 0 }
        }
        return MLXArray(values)
    }
}
