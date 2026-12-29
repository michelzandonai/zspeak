// Adaptado de mlx-audio-swift (MIT License, Copyright © 2026 Prince Canuma / Neywa Labs)
// para operar diretamente sobre mlx-swift 0.31.x, MLXLMCommon e swift-transformers do zspeak.

import Foundation
import Hub
import MLX
import MLXFast
import MLXLMCommon
import MLXNN
import Tokenizers

// MARK: - Configuração do Qwen3-ASR

struct Qwen3AudioEncoderConfig: Codable, Sendable {
    var numMelBins: Int
    var encoderLayers: Int
    var encoderAttentionHeads: Int
    var encoderFfnDim: Int
    var dModel: Int
    var dropout: Float
    var attentionDropout: Float
    var activationFunction: String
    var activationDropout: Float
    var scaleEmbedding: Bool
    var maxSourcePositions: Int
    var nWindow: Int
    var outputDim: Int
    var nWindowInfer: Int
    var convChunksize: Int
    var downsampleHiddenSize: Int

    enum CodingKeys: String, CodingKey {
        case numMelBins = "num_mel_bins"
        case encoderLayers = "encoder_layers"
        case encoderAttentionHeads = "encoder_attention_heads"
        case encoderFfnDim = "encoder_ffn_dim"
        case dModel = "d_model"
        case dropout
        case attentionDropout = "attention_dropout"
        case activationFunction = "activation_function"
        case activationDropout = "activation_dropout"
        case scaleEmbedding = "scale_embedding"
        case maxSourcePositions = "max_source_positions"
        case nWindow = "n_window"
        case outputDim = "output_dim"
        case nWindowInfer = "n_window_infer"
        case convChunksize = "conv_chunksize"
        case downsampleHiddenSize = "downsample_hidden_size"
    }

    init(
        numMelBins: Int = 128,
        encoderLayers: Int = 24,
        encoderAttentionHeads: Int = 16,
        encoderFfnDim: Int = 4_096,
        dModel: Int = 1_024,
        dropout: Float = 0.0,
        attentionDropout: Float = 0.0,
        activationFunction: String = "gelu",
        activationDropout: Float = 0.0,
        scaleEmbedding: Bool = false,
        maxSourcePositions: Int = 1_500,
        nWindow: Int = 50,
        outputDim: Int = 2_048,
        nWindowInfer: Int = 800,
        convChunksize: Int = 500,
        downsampleHiddenSize: Int = 480
    ) {
        self.numMelBins = numMelBins
        self.encoderLayers = encoderLayers
        self.encoderAttentionHeads = encoderAttentionHeads
        self.encoderFfnDim = encoderFfnDim
        self.dModel = dModel
        self.dropout = dropout
        self.attentionDropout = attentionDropout
        self.activationFunction = activationFunction
        self.activationDropout = activationDropout
        self.scaleEmbedding = scaleEmbedding
        self.maxSourcePositions = maxSourcePositions
        self.nWindow = nWindow
        self.outputDim = outputDim
        self.nWindowInfer = nWindowInfer
        self.convChunksize = convChunksize
        self.downsampleHiddenSize = downsampleHiddenSize
    }

    init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        numMelBins = try c.decodeIfPresent(Int.self, forKey: .numMelBins) ?? 128
        encoderLayers = try c.decodeIfPresent(Int.self, forKey: .encoderLayers) ?? 24
        encoderAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .encoderAttentionHeads) ?? 16
        encoderFfnDim = try c.decodeIfPresent(Int.self, forKey: .encoderFfnDim) ?? 4_096
        dModel = try c.decodeIfPresent(Int.self, forKey: .dModel) ?? 1_024
        dropout = try c.decodeIfPresent(Float.self, forKey: .dropout) ?? 0.0
        attentionDropout = try c.decodeIfPresent(Float.self, forKey: .attentionDropout) ?? 0.0
        activationFunction = try c.decodeIfPresent(String.self, forKey: .activationFunction) ?? "gelu"
        activationDropout = try c.decodeIfPresent(Float.self, forKey: .activationDropout) ?? 0.0
        scaleEmbedding = try c.decodeIfPresent(Bool.self, forKey: .scaleEmbedding) ?? false
        maxSourcePositions = try c.decodeIfPresent(Int.self, forKey: .maxSourcePositions) ?? 1_500
        nWindow = try c.decodeIfPresent(Int.self, forKey: .nWindow) ?? 50
        outputDim = try c.decodeIfPresent(Int.self, forKey: .outputDim) ?? 2_048
        nWindowInfer = try c.decodeIfPresent(Int.self, forKey: .nWindowInfer) ?? 800
        convChunksize = try c.decodeIfPresent(Int.self, forKey: .convChunksize) ?? 500
        downsampleHiddenSize = try c.decodeIfPresent(Int.self, forKey: .downsampleHiddenSize) ?? 480
    }
}

struct Qwen3TextConfig: Codable, Sendable {
    var modelType: String
    var vocabSize: Int
    var hiddenSize: Int
    var intermediateSize: Int
    var numHiddenLayers: Int
    var numAttentionHeads: Int
    var numKeyValueHeads: Int
    var headDim: Int
    var hiddenAct: String
    var maxPositionEmbeddings: Int
    var rmsNormEps: Float
    var useCache: Bool
    var tieWordEmbeddings: Bool
    var ropeTheta: Float
    var attentionBias: Bool
    var attentionDropout: Float

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case vocabSize = "vocab_size"
        case hiddenSize = "hidden_size"
        case intermediateSize = "intermediate_size"
        case numHiddenLayers = "num_hidden_layers"
        case numAttentionHeads = "num_attention_heads"
        case numKeyValueHeads = "num_key_value_heads"
        case headDim = "head_dim"
        case hiddenAct = "hidden_act"
        case maxPositionEmbeddings = "max_position_embeddings"
        case rmsNormEps = "rms_norm_eps"
        case useCache = "use_cache"
        case tieWordEmbeddings = "tie_word_embeddings"
        case ropeTheta = "rope_theta"
        case attentionBias = "attention_bias"
        case attentionDropout = "attention_dropout"
    }

    init(
        modelType: String = "qwen3",
        vocabSize: Int = 151_936,
        hiddenSize: Int = 2_048,
        intermediateSize: Int = 6_144,
        numHiddenLayers: Int = 28,
        numAttentionHeads: Int = 16,
        numKeyValueHeads: Int = 8,
        headDim: Int = 128,
        hiddenAct: String = "silu",
        maxPositionEmbeddings: Int = 65_536,
        rmsNormEps: Float = 1e-6,
        useCache: Bool = true,
        tieWordEmbeddings: Bool = true,
        ropeTheta: Float = 1_000_000.0,
        attentionBias: Bool = false,
        attentionDropout: Float = 0.0
    ) {
        self.modelType = modelType
        self.vocabSize = vocabSize
        self.hiddenSize = hiddenSize
        self.intermediateSize = intermediateSize
        self.numHiddenLayers = numHiddenLayers
        self.numAttentionHeads = numAttentionHeads
        self.numKeyValueHeads = numKeyValueHeads
        self.headDim = headDim
        self.hiddenAct = hiddenAct
        self.maxPositionEmbeddings = maxPositionEmbeddings
        self.rmsNormEps = rmsNormEps
        self.useCache = useCache
        self.tieWordEmbeddings = tieWordEmbeddings
        self.ropeTheta = ropeTheta
        self.attentionBias = attentionBias
        self.attentionDropout = attentionDropout
    }

    init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen3"
        vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 151_936
        hiddenSize = try c.decodeIfPresent(Int.self, forKey: .hiddenSize) ?? 2_048
        intermediateSize = try c.decodeIfPresent(Int.self, forKey: .intermediateSize) ?? 6_144
        numHiddenLayers = try c.decodeIfPresent(Int.self, forKey: .numHiddenLayers) ?? 28
        numAttentionHeads = try c.decodeIfPresent(Int.self, forKey: .numAttentionHeads) ?? 16
        numKeyValueHeads = try c.decodeIfPresent(Int.self, forKey: .numKeyValueHeads) ?? 8
        headDim = try c.decodeIfPresent(Int.self, forKey: .headDim) ?? 128
        hiddenAct = try c.decodeIfPresent(String.self, forKey: .hiddenAct) ?? "silu"
        maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 65_536
        rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
        useCache = try c.decodeIfPresent(Bool.self, forKey: .useCache) ?? true
        tieWordEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .tieWordEmbeddings) ?? true
        ropeTheta = try c.decodeIfPresent(Float.self, forKey: .ropeTheta) ?? 1_000_000.0
        attentionBias = try c.decodeIfPresent(Bool.self, forKey: .attentionBias) ?? false
        attentionDropout = try c.decodeIfPresent(Float.self, forKey: .attentionDropout) ?? 0.0
    }
}

struct Qwen3ASRConfig: Codable, Sendable {
    var audioConfig: Qwen3AudioEncoderConfig
    var textConfig: Qwen3TextConfig
    var modelType: String
    var audioTokenId: Int
    var audioStartTokenId: Int
    var audioEndTokenId: Int
    var supportLanguages: [String]
    var perLayerQuantization: BaseConfiguration.PerLayerQuantization?
    var extraEosTokenIds: [Int]

    enum CodingKeys: String, CodingKey {
        case audioConfig = "audio_config"
        case textConfig = "text_config"
        case modelType = "model_type"
        case audioTokenId = "audio_token_id"
        case audioStartTokenId = "audio_start_token_id"
        case audioEndTokenId = "audio_end_token_id"
        case supportLanguages = "support_languages"
        case thinkerConfig = "thinker_config"
    }

    init(
        audioConfig: Qwen3AudioEncoderConfig = Qwen3AudioEncoderConfig(),
        textConfig: Qwen3TextConfig = Qwen3TextConfig(),
        modelType: String = "qwen3_asr",
        audioTokenId: Int = 151_676,
        audioStartTokenId: Int = 151_669,
        audioEndTokenId: Int = 151_670,
        supportLanguages: [String] = [],
        perLayerQuantization: BaseConfiguration.PerLayerQuantization? = nil,
        extraEosTokenIds: [Int] = []
    ) {
        self.audioConfig = audioConfig
        self.textConfig = textConfig
        self.modelType = modelType
        self.audioTokenId = audioTokenId
        self.audioStartTokenId = audioStartTokenId
        self.audioEndTokenId = audioEndTokenId
        self.supportLanguages = supportLanguages
        self.perLayerQuantization = perLayerQuantization
        self.extraEosTokenIds = extraEosTokenIds
    }

    init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen3_asr"
        supportLanguages = try c.decodeIfPresent([String].self, forKey: .supportLanguages) ?? []

        if let thinker = try? c.nestedContainer(keyedBy: CodingKeys.self, forKey: .thinkerConfig) {
            audioConfig = try thinker.decodeIfPresent(Qwen3AudioEncoderConfig.self, forKey: .audioConfig)
                ?? Qwen3AudioEncoderConfig()
            textConfig = try thinker.decodeIfPresent(Qwen3TextConfig.self, forKey: .textConfig)
                ?? Qwen3TextConfig()
            audioTokenId = try thinker.decodeIfPresent(Int.self, forKey: .audioTokenId) ?? 151_676
            audioStartTokenId = try thinker.decodeIfPresent(Int.self, forKey: .audioStartTokenId) ?? 151_669
            audioEndTokenId = try thinker.decodeIfPresent(Int.self, forKey: .audioEndTokenId) ?? 151_670
        } else {
            audioConfig = try c.decodeIfPresent(Qwen3AudioEncoderConfig.self, forKey: .audioConfig)
                ?? Qwen3AudioEncoderConfig()
            textConfig = try c.decodeIfPresent(Qwen3TextConfig.self, forKey: .textConfig)
                ?? Qwen3TextConfig()
            audioTokenId = try c.decodeIfPresent(Int.self, forKey: .audioTokenId) ?? 151_676
            audioStartTokenId = try c.decodeIfPresent(Int.self, forKey: .audioStartTokenId) ?? 151_669
            audioEndTokenId = try c.decodeIfPresent(Int.self, forKey: .audioEndTokenId) ?? 151_670
        }

        let baseConfig = try? BaseConfiguration(from: decoder)
        perLayerQuantization = baseConfig?.perLayerQuantization
        extraEosTokenIds = baseConfig?.eosTokenIds?.values ?? []
    }

    func encode(to encoder: Swift.Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(audioConfig, forKey: .audioConfig)
        try c.encode(textConfig, forKey: .textConfig)
        try c.encode(modelType, forKey: .modelType)
        try c.encode(audioTokenId, forKey: .audioTokenId)
        try c.encode(audioStartTokenId, forKey: .audioStartTokenId)
        try c.encode(audioEndTokenId, forKey: .audioEndTokenId)
        try c.encode(supportLanguages, forKey: .supportLanguages)
    }
}

// MARK: - Funções auxiliares de comprimento

private let qwen3ASRLanguageAliases: [String: String] = [
    "zh": "Chinese",
    "chinese": "Chinese",
    "mandarin": "Chinese",
    "yue": "Cantonese",
    "cantonese": "Cantonese",
    "en": "English",
    "english": "English",
    "de": "German",
    "german": "German",
    "es": "Spanish",
    "spanish": "Spanish",
    "fr": "French",
    "french": "French",
    "it": "Italian",
    "italian": "Italian",
    "pt": "Portuguese",
    "pt-br": "Portuguese",
    "pt_br": "Portuguese",
    "portuguese": "Portuguese",
    "ru": "Russian",
    "russian": "Russian",
    "ko": "Korean",
    "korean": "Korean",
    "ja": "Japanese",
    "japanese": "Japanese",
]

private func floorDiv(_ a: MLXArray, _ b: Int) -> MLXArray {
    floor(a.asType(.float32) / Float(b)).asType(.int32)
}

private func featureLengthAfterConvStem(_ inputLength: Int) -> Int {
    (0..<3).reduce(inputLength) { length, _ in (length + 1) / 2 }
}

func qwen3FeatExtractOutputLengths(_ inputLengths: MLXArray) -> MLXArray {
    let remainder = inputLengths % 100
    let featLengths = floorDiv(remainder - 1, 2) + 1
    return (
        floorDiv(floorDiv(featLengths - 1, 2) + 1 - 1, 2)
        + 1
        + floorDiv(inputLengths, 100) * 13
    )
}

func qwen3ComputeEncoderWindowLengths(
    chunkFeatureLengthsAfterCnn: [Int],
    chunkCountsPerInput: [Int],
    chunksPerWindow: Int
) -> [Int] {
    let clamped = max(1, chunksPerWindow)
    var windowLengths: [Int] = []
    var offset = 0

    for chunkCount in chunkCountsPerInput {
        var remaining = chunkCount
        while remaining > 0 {
            let take = min(clamped, remaining)
            let end = min(offset + take, chunkFeatureLengthsAfterCnn.count)
            guard offset < end else { break }

            let winLen = chunkFeatureLengthsAfterCnn[offset..<end].reduce(0, +)
            if winLen > 0 {
                windowLengths.append(winLen)
            }
            offset = end
            remaining -= take
        }
    }

    if offset < chunkFeatureLengthsAfterCnn.count {
        windowLengths.append(chunkFeatureLengthsAfterCnn[offset...].reduce(0, +))
    }

    return windowLengths
}

// MARK: - Embedding posicional senoidal

private final class Qwen3ASRSinusoidalPE: Module {
    let _positionalEmbedding: MLXArray

    init(length: Int, channels: Int, maxTimescale: Float = 10_000.0) {
        precondition(channels % 2 == 0, "SinusoidalPE channels must be even")
        let logTimescaleIncrement = log(maxTimescale) / Float(channels / 2 - 1)
        let invTimescales = MLX.exp(
            -logTimescaleIncrement * MLXArray(0..<(channels / 2)).asType(.float32)
        )
        let positions = MLXArray(0..<length).asType(.float32).reshaped(-1, 1)
        let scaledTime = positions * invTimescales.reshaped(1, -1)
        self._positionalEmbedding = MLX.concatenated(
            [MLX.sin(scaledTime), MLX.cos(scaledTime)], axis: 1
        )
        super.init()
    }

    func callAsFunction(_ seqLen: Int) -> MLXArray {
        _positionalEmbedding[0..<seqLen]
    }
}

// MARK: - Torre de áudio (Encoder)

final class Qwen3ASRAttention: Module {
    let embedDim: Int
    let numHeads: Int
    let headDim: Int
    let scaling: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "out_proj") var outProj: Linear

    init(_ config: Qwen3AudioEncoderConfig) {
        self.embedDim = config.dModel
        self.numHeads = config.encoderAttentionHeads
        self.headDim = embedDim / numHeads
        self.scaling = pow(Float(headDim), -0.5)
        precondition(headDim * numHeads == embedDim, "embed_dim must be divisible by num_heads")

        self._qProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._kProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._vProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
        self._outProj.wrappedValue = Linear(embedDim, embedDim, bias: true)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        let batch = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)

        let queries = qProj(hiddenStates).reshaped(batch, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
        let keys = kProj(hiddenStates).reshaped(batch, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)
        let values = vProj(hiddenStates).reshaped(batch, seqLen, numHeads, headDim).transposed(0, 2, 1, 3)

        let maskMode: MLXFast.ScaledDotProductAttentionMaskMode = mask.map { .array($0) } ?? .none
        let attnOutput = MLXFast.scaledDotProductAttention(
            queries: queries,
            keys: keys,
            values: values,
            scale: scaling,
            mask: maskMode
        )

        let output = attnOutput.transposed(0, 2, 1, 3).reshaped(batch, seqLen, embedDim)
        return outProj(output)
    }
}

final class Qwen3ASRAudioEncoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRAttention
    @ModuleInfo(key: "self_attn_layer_norm") var selfAttnLayerNorm: LayerNorm
    @ModuleInfo(key: "fc1") var fc1: Linear
    @ModuleInfo(key: "fc2") var fc2: Linear
    @ModuleInfo(key: "final_layer_norm") var finalLayerNorm: LayerNorm

    init(_ config: Qwen3AudioEncoderConfig) {
        let embedDim = config.dModel
        self._selfAttn.wrappedValue = Qwen3ASRAttention(config)
        self._selfAttnLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
        self._fc1.wrappedValue = Linear(embedDim, config.encoderFfnDim)
        self._fc2.wrappedValue = Linear(config.encoderFfnDim, embedDim)
        self._finalLayerNorm.wrappedValue = LayerNorm(dimensions: embedDim)
    }

    func callAsFunction(_ hiddenStates: MLXArray, mask: MLXArray? = nil) -> MLXArray {
        var residual = hiddenStates
        var h = selfAttnLayerNorm(hiddenStates)
        h = selfAttn(h, mask: mask)
        h = residual + h

        residual = h
        h = finalLayerNorm(h)
        h = gelu(fc1(h))
        h = fc2(h)
        return residual + h
    }
}

final class Qwen3ASRAudioEncoder: Module {
    let config: Qwen3AudioEncoderConfig
    let nWindow: Int
    let nWindowInfer: Int

    @ModuleInfo(key: "conv2d1") var conv2d1: Conv2d
    @ModuleInfo(key: "conv2d2") var conv2d2: Conv2d
    @ModuleInfo(key: "conv2d3") var conv2d3: Conv2d
    @ModuleInfo(key: "conv_out") var convOut: Linear
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRAudioEncoderLayer]
    @ModuleInfo(key: "ln_post") var lnPost: LayerNorm
    @ModuleInfo(key: "proj1") var proj1: Linear
    @ModuleInfo(key: "proj2") var proj2: Linear

    private let positionalEmbedding: Qwen3ASRSinusoidalPE

    init(_ config: Qwen3AudioEncoderConfig) {
        self.config = config
        let embedDim = config.dModel
        self.nWindow = config.nWindow
        self.nWindowInfer = config.nWindowInfer

        self._conv2d1.wrappedValue = Conv2d(
            inputChannels: 1,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d2.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )
        self._conv2d3.wrappedValue = Conv2d(
            inputChannels: config.downsampleHiddenSize,
            outputChannels: config.downsampleHiddenSize,
            kernelSize: 3,
            stride: 2,
            padding: 1
        )

        let freqAfterConv = ((((config.numMelBins + 1) / 2) + 1) / 2 + 1) / 2
        self._convOut.wrappedValue = Linear(
            config.downsampleHiddenSize * freqAfterConv,
            embedDim,
            bias: false
        )

        self.positionalEmbedding = Qwen3ASRSinusoidalPE(
            length: config.maxSourcePositions,
            channels: embedDim
        )

        self._layers.wrappedValue = (0..<config.encoderLayers).map { _ in
            Qwen3ASRAudioEncoderLayer(config)
        }
        self._lnPost.wrappedValue = LayerNorm(dimensions: embedDim)
        self._proj1.wrappedValue = Linear(embedDim, embedDim)
        self._proj2.wrappedValue = Linear(embedDim, config.outputDim)
    }

    func callAsFunction(
        _ inputFeatures: MLXArray,
        featureAttentionMask: MLXArray? = nil
    ) -> MLXArray {
        let batchSize = inputFeatures.dim(0)
        let nFrames = inputFeatures.dim(2)

        let featureLens: [Int]
        if let mask = featureAttentionMask {
            let lens = mask.sum(axis: -1).asType(.int32)
            featureLens = (0..<batchSize).map { Int(lens[$0].item(Int32.self)) }
        } else {
            featureLens = [Int](repeating: nFrames, count: batchSize)
        }

        let chunkSize = nWindow * 2
        var chunkLengths: [Int] = []
        var chunks: [MLXArray] = []
        var chunkCountsPerInput: [Int] = []

        for i in 0..<batchSize {
            let featLen = featureLens[i]
            let numChunks = max(1, Int(ceil(Double(featLen) / Double(chunkSize))))
            let feat = inputFeatures[i]
            chunkCountsPerInput.append(numChunks)

            var pos = 0
            for j in 0..<numChunks {
                let clen: Int
                if j == numChunks - 1 {
                    let remainder = featLen % chunkSize
                    clen = remainder == 0 ? chunkSize : remainder
                } else {
                    clen = chunkSize
                }
                chunks.append(feat[0..., pos..<(pos + clen)])
                chunkLengths.append(clen)
                pos += clen
            }
        }

        let paddedChunkLen = chunkSize
        var paddedChunks: [MLXArray] = []
        paddedChunks.reserveCapacity(chunks.count)
        for (idx, chunk) in chunks.enumerated() {
            let clen = chunkLengths[idx]
            if clen < paddedChunkLen {
                let padWidth = paddedChunkLen - clen
                paddedChunks.append(MLX.padded(chunk, widths: [IntOrPair((0, 0)), IntOrPair((0, padWidth))]))
            } else {
                paddedChunks.append(chunk)
            }
        }

        let featureLensAfterCnn = chunkLengths.map(featureLengthAfterConvStem)
        let convBatchSize = 128
        var hiddenList: [MLXArray] = []
        hiddenList.reserveCapacity(paddedChunks.count)
        var chunkIdx = 0

        for batchStart in stride(from: 0, to: paddedChunks.count, by: convBatchSize) {
            let batchEnd = min(batchStart + convBatchSize, paddedChunks.count)
            let batchSlice = Array(paddedChunks[batchStart..<batchEnd])
            let batchLen = batchSlice.count

            var x = MLX.stacked(batchSlice, axis: 0).expandedDimensions(axis: -1)
            x = gelu(conv2d1(x))
            x = gelu(conv2d2(x))
            x = gelu(conv2d3(x))

            let freq = x.dim(1)
            let time = x.dim(2)
            let channels = x.dim(3)
            x = x.transposed(0, 2, 3, 1).reshaped(batchLen, time, channels * freq)
            x = convOut(x)

            let posEmb = positionalEmbedding(x.dim(1))
            x = x + posEmb.expandedDimensions(axis: 0)
            eval(x)

            for i in 0..<batchLen {
                let validLen = featureLensAfterCnn[chunkIdx]
                hiddenList.append(x[i, 0..<validLen])
                chunkIdx += 1
            }
        }

        var hiddenStates = MLX.concatenated(hiddenList, axis: 0)

        let chunksPerWindow = max(1, nWindowInfer / chunkSize)
        let windowLengths = qwen3ComputeEncoderWindowLengths(
            chunkFeatureLengthsAfterCnn: featureLensAfterCnn,
            chunkCountsPerInput: chunkCountsPerInput,
            chunksPerWindow: chunksPerWindow
        )

        let seqLen = hiddenStates.dim(0)
        var windowsByLen: [Int: [(index: Int, data: MLXArray)]] = [:]
        var windowOffset = 0
        var windowIndex = 0
        for winLen in windowLengths {
            let end = min(windowOffset + winLen, seqLen)
            guard windowOffset < end else { continue }
            windowsByLen[end - windowOffset, default: []].append(
                (index: windowIndex, data: hiddenStates[windowOffset..<end])
            )
            windowOffset = end
            windowIndex += 1
        }
        if windowOffset < seqLen {
            windowsByLen[seqLen - windowOffset, default: []].append(
                (index: windowIndex, data: hiddenStates[windowOffset..<seqLen])
            )
        }

        let encoderBatchSize = 256
        var processedWindows: [(index: Int, data: MLXArray)] = []
        processedWindows.reserveCapacity(windowIndex + 1)

        for (_, group) in windowsByLen {
            for bStart in stride(from: 0, to: group.count, by: encoderBatchSize) {
                let bEnd = min(bStart + encoderBatchSize, group.count)
                let batchItems = Array(group[bStart..<bEnd])
                var batch = MLX.stacked(batchItems.map(\.data), axis: 0)
                for layer in layers {
                    batch = layer(batch, mask: nil)
                }
                eval(batch)
                for (j, item) in batchItems.enumerated() {
                    processedWindows.append((index: item.index, data: batch[j]))
                }
            }
        }

        processedWindows.sort { $0.index < $1.index }
        hiddenStates = MLX.concatenated(processedWindows.map(\.data), axis: 0)
        hiddenStates = lnPost(hiddenStates)
        hiddenStates = gelu(proj1(hiddenStates))
        return proj2(hiddenStates)
    }
}

// MARK: - Decodificador textual Qwen3

final class Qwen3ASRTextAttention: Module {
    let numHeads: Int
    let numKvHeads: Int
    let headDim: Int
    let scale: Float

    @ModuleInfo(key: "q_proj") var qProj: Linear
    @ModuleInfo(key: "k_proj") var kProj: Linear
    @ModuleInfo(key: "v_proj") var vProj: Linear
    @ModuleInfo(key: "o_proj") var oProj: Linear
    @ModuleInfo(key: "q_norm") var qNorm: RMSNorm
    @ModuleInfo(key: "k_norm") var kNorm: RMSNorm

    let rope: RoPE

    init(_ config: Qwen3TextConfig) {
        self.numHeads = config.numAttentionHeads
        self.numKvHeads = config.numKeyValueHeads
        self.headDim = config.headDim
        self.scale = pow(Float(config.headDim), -0.5)

        self._qProj.wrappedValue = Linear(config.hiddenSize, numHeads * headDim, bias: false)
        self._kProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: false)
        self._vProj.wrappedValue = Linear(config.hiddenSize, numKvHeads * headDim, bias: false)
        self._oProj.wrappedValue = Linear(numHeads * headDim, config.hiddenSize, bias: false)

        self._qNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self._kNorm.wrappedValue = RMSNorm(dimensions: headDim, eps: config.rmsNormEps)
        self.rope = RoPE(dimensions: headDim, traditional: false, base: config.ropeTheta)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        let batch = hiddenStates.dim(0)
        let seqLen = hiddenStates.dim(1)

        var queries = qProj(hiddenStates).reshaped(batch, seqLen, numHeads, headDim)
        var keys = kProj(hiddenStates).reshaped(batch, seqLen, numKvHeads, headDim)
        let values = vProj(hiddenStates).reshaped(batch, seqLen, numKvHeads, headDim).transposed(0, 2, 1, 3)

        queries = qNorm(queries).transposed(0, 2, 1, 3)
        keys = kNorm(keys).transposed(0, 2, 1, 3)

        if let cache {
            queries = rope(queries, offset: cache.offset)
            keys = rope(keys, offset: cache.offset)
        } else {
            queries = rope(queries)
            keys = rope(keys)
        }

        let output = attentionWithCacheUpdate(
            queries: queries,
            keys: keys,
            values: values,
            cache: cache,
            scale: scale,
            mask: mask
        ).transposed(0, 2, 1, 3).reshaped(batch, seqLen, -1)

        return oProj(output)
    }
}

final class Qwen3ASRTextMLP: Module {
    @ModuleInfo(key: "gate_proj") var gateProj: Linear
    @ModuleInfo(key: "up_proj") var upProj: Linear
    @ModuleInfo(key: "down_proj") var downProj: Linear

    init(_ config: Qwen3TextConfig) {
        self._gateProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._upProj.wrappedValue = Linear(config.hiddenSize, config.intermediateSize, bias: false)
        self._downProj.wrappedValue = Linear(config.intermediateSize, config.hiddenSize, bias: false)
    }

    func callAsFunction(_ x: MLXArray) -> MLXArray {
        downProj(silu(gateProj(x)) * upProj(x))
    }
}

final class Qwen3ASRTextDecoderLayer: Module {
    @ModuleInfo(key: "self_attn") var selfAttn: Qwen3ASRTextAttention
    @ModuleInfo(key: "mlp") var mlp: Qwen3ASRTextMLP
    @ModuleInfo(key: "input_layernorm") var inputLayernorm: RMSNorm
    @ModuleInfo(key: "post_attention_layernorm") var postAttentionLayernorm: RMSNorm

    init(_ config: Qwen3TextConfig) {
        self._selfAttn.wrappedValue = Qwen3ASRTextAttention(config)
        self._mlp.wrappedValue = Qwen3ASRTextMLP(config)
        self._inputLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
        self._postAttentionLayernorm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        _ hiddenStates: MLXArray,
        mask: MLXFast.ScaledDotProductAttentionMaskMode,
        cache: KVCache?
    ) -> MLXArray {
        var residual = hiddenStates
        var h = inputLayernorm(hiddenStates)
        h = selfAttn(h, mask: mask, cache: cache)
        h = residual + h

        residual = h
        h = postAttentionLayernorm(h)
        h = mlp(h)
        return residual + h
    }
}

final class Qwen3ASRTextModel: Module {
    let config: Qwen3TextConfig

    @ModuleInfo(key: "embed_tokens") var embedTokens: Embedding
    @ModuleInfo(key: "layers") var layers: [Qwen3ASRTextDecoderLayer]
    @ModuleInfo(key: "norm") var norm: RMSNorm

    init(_ config: Qwen3TextConfig) {
        self.config = config
        self._embedTokens.wrappedValue = Embedding(
            embeddingCount: config.vocabSize,
            dimensions: config.hiddenSize
        )
        self._layers.wrappedValue = (0..<config.numHiddenLayers).map { _ in
            Qwen3ASRTextDecoderLayer(config)
        }
        self._norm.wrappedValue = RMSNorm(dimensions: config.hiddenSize, eps: config.rmsNormEps)
    }

    func callAsFunction(
        inputIds: MLXArray? = nil,
        inputsEmbeds: MLXArray? = nil,
        cache: [KVCache]? = nil
    ) -> MLXArray {
        var h: MLXArray
        if let embeds = inputsEmbeds {
            h = embeds
        } else if let ids = inputIds {
            h = embedTokens(ids)
        } else {
            preconditionFailure("Either inputIds or inputsEmbeds must be provided")
        }

        let mask = createAttentionMask(h: h, cache: cache?.first)
        for (index, layer) in layers.enumerated() {
            let layerCache = cache?[index]
            h = layer(h, mask: mask, cache: layerCache)
        }
        return norm(h)
    }
}

// MARK: - Modelo completo Qwen3-ASR

enum Qwen3ASRError: LocalizedError {
    case tokenizerMissing
    case invalidRepositoryID(String)
    case incompleteModelFiles(String)
    case runtimeUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .tokenizerMissing:
            return "Tokenizer do Qwen3-ASR não foi carregado."
        case .invalidRepositoryID(let id):
            return "Repositório Qwen3-ASR inválido: \(id)"
        case .incompleteModelFiles(let reason):
            return "Arquivos do Qwen3-ASR incompletos: \(reason)"
        case .runtimeUnavailable(let reason):
            return reason
        }
    }
}

final class Qwen3ASRModel: Module {
    let config: Qwen3ASRConfig
    let sampleRate: Int = 16_000

    @ModuleInfo(key: "audio_tower") var audioTower: Qwen3ASRAudioEncoder
    @ModuleInfo(key: "model") var model: Qwen3ASRTextModel
    @ModuleInfo(key: "lm_head") var lmHead: Linear?

    var tokenizer: Tokenizers.Tokenizer?

    private let _cachedHannWindow: MLXArray
    private let _cachedMelFilters: MLXArray

    init(_ config: Qwen3ASRConfig) {
        self.config = config
        self._audioTower.wrappedValue = Qwen3ASRAudioEncoder(config.audioConfig)
        self._model.wrappedValue = Qwen3ASRTextModel(config.textConfig)

        if config.textConfig.tieWordEmbeddings {
            self._lmHead.wrappedValue = nil
        } else {
            self._lmHead.wrappedValue = Linear(
                config.textConfig.hiddenSize,
                config.textConfig.vocabSize,
                bias: false
            )
        }

        self._cachedHannWindow = Qwen3ASRMelSpectrogram.hanningWindow(size: 400, periodic: true)
        self._cachedMelFilters = Qwen3ASRMelSpectrogram.slaneyMelFilters(
            sampleRate: 16_000,
            nFft: 400,
            nMels: config.audioConfig.numMelBins
        )
    }

    func forwardLogits(
        inputIds: MLXArray,
        inputEmbeddings: MLXArray? = nil,
        cache: [KVCache]? = nil
    ) -> MLXArray {
        let embeds = inputEmbeddings ?? model.embedTokens(inputIds)
        let hiddenStates = model(inputsEmbeds: embeds, cache: cache)
        if let lmHead {
            return lmHead(hiddenStates)
        }
        return model.embedTokens.asLinear(hiddenStates)
    }

    func mergeAudioFeatures(
        inputsEmbeds: MLXArray,
        audioFeatures: MLXArray,
        inputIds: MLXArray
    ) -> MLXArray {
        let flatMask = (inputIds .== MLXArray(Int32(config.audioTokenId))).reshaped(-1)
        let batchSize = inputsEmbeds.dim(0)
        let seqLen = inputsEmbeds.dim(1)
        let hiddenDim = inputsEmbeds.dim(2)

        let numAudioTokens = Int(flatMask.asType(.int32).sum().item(Int32.self))
        guard numAudioTokens > 0, audioFeatures.dim(0) > 0 else {
            return inputsEmbeds
        }

        let numToReplace = min(numAudioTokens, audioFeatures.dim(0))
        let flatEmbeds = inputsEmbeds.reshaped(-1, hiddenDim)
        let totalLen = flatEmbeds.dim(0)

        let maskValues = flatMask.asType(.int32).asArray(Int32.self)
        guard let firstAudioPos = maskValues.firstIndex(where: { $0 != 0 }) else {
            return inputsEmbeds
        }

        let endAudioPos = firstAudioPos + numToReplace
        var parts: [MLXArray] = []
        if firstAudioPos > 0 {
            parts.append(flatEmbeds[0..<firstAudioPos])
        }
        parts.append(audioFeatures[0..<numToReplace])
        if endAudioPos < totalLen {
            parts.append(flatEmbeds[endAudioPos..<totalLen])
        }

        return MLX.concatenated(parts, axis: 0).reshaped(batchSize, seqLen, hiddenDim)
    }

    func preprocessAudio(_ audio: MLXArray) -> (MLXArray, MLXArray, Int) {
        let melSpec = Qwen3ASRMelSpectrogram.computeMelSpectrogram(
            audio: audio,
            sampleRate: sampleRate,
            nFft: 400,
            hopLength: 160,
            nMels: config.audioConfig.numMelBins,
            cachedWindow: _cachedHannWindow,
            cachedFilters: _cachedMelFilters
        )

        let inputFeatures = melSpec.transposed(1, 0).expandedDimensions(axis: 0)
        let numFrames = melSpec.dim(0)
        let featureAttentionMask = MLX.ones([1, numFrames]).asType(.int32)
        let audioLengths = featureAttentionMask.sum(axis: -1).asType(.int32)
        let afterCnn = qwen3FeatExtractOutputLengths(audioLengths)
        let numAudioTokens = max(1, Int(afterCnn[0].item(Int32.self)))

        return (inputFeatures, featureAttentionMask, numAudioTokens)
    }

    // MARK: - Prompt e parsing de saída

    static func normalizeLanguageName(
        _ language: String?,
        supportedLanguages: [String]
    ) -> String? {
        guard let raw = language?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty
        else {
            return nil
        }

        let supported = Dictionary(
            supportedLanguages.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let lower = raw.lowercased()
        if let direct = supported[lower] {
            return direct
        }
        if let alias = qwen3ASRLanguageAliases[lower] {
            if supported.isEmpty { return alias }
            if let mapped = supported[alias.lowercased()] { return mapped }
        }
        return raw
    }

    static func extractLanguageAndText(from rawText: String) -> (language: String?, text: String) {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "language "
        let marker = "<asr_text>"

        if trimmed.hasPrefix(prefix), let markerRange = trimmed.range(of: marker) {
            let langStart = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            let detected = trimmed[langStart..<markerRange.lowerBound]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let transcript = trimmed[markerRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (detected.isEmpty ? nil : detected, transcript)
        }

        if let markerRange = trimmed.range(of: marker) {
            let transcript = trimmed[markerRange.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (nil, transcript)
        }

        return (nil, trimmed)
    }

    static func parseGeneratedChunk(
        _ decodedText: String,
        forcedLanguage: String?,
        supportedLanguages: [String]
    ) -> (language: String?, text: String) {
        let normalizedForced = normalizeLanguageName(forcedLanguage, supportedLanguages: supportedLanguages)
        let parsed = extractLanguageAndText(from: decodedText)

        if let normalizedForced {
            return (normalizedForced, parsed.text)
        }
        if let detected = normalizeLanguageName(parsed.language, supportedLanguages: supportedLanguages) {
            return (detected, parsed.text)
        }
        return (nil, parsed.text)
    }

    static func buildPromptText(
        numAudioTokens: Int,
        context: String = "",
        language: String? = nil,
        supportedLanguages: [String] = []
    ) -> String {
        let assistantPrefix: String
        if let langName = normalizeLanguageName(language, supportedLanguages: supportedLanguages) {
            assistantPrefix = "language \(langName)<asr_text>"
        } else {
            assistantPrefix = ""
        }

        return "<|im_start|>system\n\(context)<|im_end|>\n"
            + "<|im_start|>user\n<|audio_start|>"
            + String(repeating: "<|audio_pad|>", count: max(1, numAudioTokens))
            + "<|audio_end|><|im_end|>\n"
            + "<|im_start|>assistant\n"
            + assistantPrefix
    }

    // MARK: - Transcrição

    func transcribe(
        samples: [Float],
        context: String = "",
        language: String? = "Portuguese",
        chunkDuration: Float = 120.0,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> String {
        guard let tokenizer else {
            throw Qwen3ASRError.tokenizerMissing
        }
        guard !samples.isEmpty else { return "" }

        let chunks = Qwen3ASRMelSpectrogram.splitSamplesIntoChunks(
            samples,
            sampleRate: sampleRate,
            chunkDuration: chunkDuration,
            minChunkDuration: 1.0
        )
        guard !chunks.isEmpty else { return "" }

        let forcedLanguage = Self.normalizeLanguageName(
            language,
            supportedLanguages: config.supportLanguages
        )

        var texts: [String] = []
        texts.reserveCapacity(chunks.count)

        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()

            let chunkDurationSec = Double(chunk.samples.count) / Double(sampleRate)
            // Limita maxTokens proporcionalmente à duração do bloco para impedir loops
            // em silêncio ou ruído, mantendo folga ampla para fala acelerada (~12 tokens/s).
            let maxTokens = min(4_096, max(256, Int(chunkDurationSec * 14.0) + 128))
            let chunkAudio = MLXArray(chunk.samples)

            let text = try decodeSingleChunk(
                audio: chunkAudio,
                tokenizer: tokenizer,
                maxTokens: maxTokens,
                context: context,
                forcedLanguage: forcedLanguage
            )

            if !text.isEmpty {
                texts.append(text)
            }
            Memory.clearCache()
            onProgress?(Double(index + 1) / Double(chunks.count))
        }

        return texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeSingleChunk(
        audio: MLXArray,
        tokenizer: Tokenizers.Tokenizer,
        maxTokens: Int,
        context: String,
        forcedLanguage: String?
    ) throws -> String {
        try Task.checkCancellation()

        var eosTokenIds: Set<Int> = [151_645, 151_643]
        eosTokenIds.formUnion(config.extraEosTokenIds)
        let prefillStepSize = 2_048

        let (inputFeatures, featureAttentionMask, numAudioTokens) = preprocessAudio(audio)
        let prompt = Self.buildPromptText(
            numAudioTokens: numAudioTokens,
            context: context,
            language: forcedLanguage,
            supportedLanguages: config.supportLanguages
        )
        let tokenIds = tokenizer.encode(text: prompt)
        let inputIds = MLXArray(tokenIds.map { Int32($0) }).expandedDimensions(axis: 0)

        try Task.checkCancellation()
        let audioFeatures = audioTower(inputFeatures, featureAttentionMask: featureAttentionMask)
        eval(audioFeatures)

        let embeds = model.embedTokens(inputIds)
        let inputsEmbeds = mergeAudioFeatures(
            inputsEmbeds: embeds,
            audioFeatures: audioFeatures.asType(embeds.dtype),
            inputIds: inputIds
        )

        let cache: [KVCache] = (0..<config.textConfig.numHiddenLayers).map { _ in KVCacheSimple() }

        let totalTokens = inputIds.dim(1)
        guard totalTokens > 0 else { return "" }

        var processedTokens = 0
        while totalTokens - processedTokens > 1 {
            try Task.checkCancellation()
            let remaining = (totalTokens - processedTokens) - 1
            let step = min(prefillStepSize, remaining)
            let chunkEmbeds = inputsEmbeds[0..., processedTokens..<(processedTokens + step), 0...]
            // Prefill intermediário precisa apenas popular o KVCache sem projetar logits
            // sobre todo o vocabulário (151k tokens), economizando centenas de MB na GPU.
            let hiddenChunk = model(inputsEmbeds: chunkEmbeds, cache: cache)
            var toEval: [MLXArray] = [hiddenChunk]
            for layerCache in cache {
                toEval.append(contentsOf: layerCache.innerState())
            }
            eval(toEval)
            Memory.clearCache()
            processedTokens += step
        }

        let lastIds = inputIds[0..., processedTokens..<totalTokens]
        let lastEmbeds = inputsEmbeds[0..., processedTokens..<totalTokens, 0...]
        let firstLogits = forwardLogits(
            inputIds: lastIds,
            inputEmbeddings: lastEmbeds,
            cache: cache
        )

        var prevTokenArr = firstLogits[0..., -1, 0...].argMax(axis: -1)
        asyncEval(prevTokenArr)

        var generatedTokens: [Int] = []
        generatedTokens.reserveCapacity(min(maxTokens, 512))

        for tokenIndex in 0..<maxTokens {
            try Task.checkCancellation()
            let tokenInt = prevTokenArr.item(Int.self)
            if eosTokenIds.contains(tokenInt) {
                break
            }
            generatedTokens.append(tokenInt)

            // Proteção contra loop repetitivo na decodificação gulosa.
            if generatedTokens.count >= 24 {
                let tail = generatedTokens.suffix(24)
                if Set(tail).count <= 3 {
                    break
                }
            }

            if tokenIndex == maxTokens - 1 {
                break
            }

            let nextInput = MLXArray([Int32(tokenInt)]).expandedDimensions(axis: 0)
            let nextLogits = forwardLogits(inputIds: nextInput, cache: cache)
            let nextTokenArr = nextLogits[0..., -1, 0...].argMax(axis: -1)
            asyncEval(nextTokenArr)
            prevTokenArr = nextTokenArr

            if tokenIndex > 0, tokenIndex % 256 == 0 {
                Memory.clearCache()
            }
        }

        let decoded = tokenizer.decode(tokens: generatedTokens)
        return Self.parseGeneratedChunk(
            decoded,
            forcedLanguage: forcedLanguage,
            supportedLanguages: config.supportLanguages
        ).text
    }

    // MARK: - Carregamento e sanitização de pesos

    static func sanitize(
        weights: [String: MLXArray],
        skipLmHead: Bool = true
    ) -> [String: MLXArray] {
        var sanitized: [String: MLXArray] = [:]
        sanitized.reserveCapacity(weights.count)
        let isFormatted = !weights.keys.contains { $0.hasPrefix("thinker.") }

        for (key, var value) in weights {
            var newKey = key
            if newKey.hasPrefix("thinker.") {
                newKey = String(newKey.dropFirst("thinker.".count))
            }
            if skipLmHead && newKey == "lm_head.weight" {
                continue
            }
            if !isFormatted && newKey.contains("conv2d") && newKey.contains("weight") && value.ndim == 4 {
                value = value.transposed(0, 2, 3, 1)
            }
            sanitized[newKey] = value
        }
        return sanitized
    }

    /// Gera `tokenizer.json` a partir de `vocab.json` + `merges.txt` + `tokenizer_config.json`,
    /// necessário porque os checkpoints Qwen3-ASR no Hugging Face não enviam `tokenizer.json`.
    static func generateTokenizerJSONIfMissing(in modelDir: URL) throws {
        let tokenizerJSONURL = modelDir.appendingPathComponent("tokenizer.json")
        guard !FileManager.default.fileExists(atPath: tokenizerJSONURL.path) else { return }

        let vocabURL = modelDir.appendingPathComponent("vocab.json")
        let mergesURL = modelDir.appendingPathComponent("merges.txt")
        let tokenizerConfigURL = modelDir.appendingPathComponent("tokenizer_config.json")

        guard FileManager.default.fileExists(atPath: vocabURL.path),
              FileManager.default.fileExists(atPath: mergesURL.path),
              FileManager.default.fileExists(atPath: tokenizerConfigURL.path)
        else {
            throw Qwen3ASRError.incompleteModelFiles("vocab.json, merges.txt ou tokenizer_config.json ausente.")
        }

        let vocabData = try Data(contentsOf: vocabURL)
        let mergesText = try String(contentsOf: mergesURL, encoding: .utf8)
        let mergeLines = mergesText
            .components(separatedBy: .newlines)
            .filter { !$0.hasPrefix("#") && !$0.isEmpty }

        let mergesJSON = mergeLines.map { line -> String in
            let escaped = line
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            return "\"\(escaped)\""
        }.joined(separator: ",")

        var addedTokensJSON = "[]"
        if FileManager.default.fileExists(atPath: tokenizerConfigURL.path) {
            let configData = try Data(contentsOf: tokenizerConfigURL)
            if let configDict = try JSONSerialization.jsonObject(with: configData) as? [String: Any],
               let addedTokensDecoder = configDict["added_tokens_decoder"] as? [String: Any] {
                var tokens: [(Int, [String: Any])] = []
                for (idStr, value) in addedTokensDecoder {
                    if let id = Int(idStr), let tokenDict = value as? [String: Any] {
                        let entry: [String: Any] = [
                            "id": id,
                            "content": tokenDict["content"] ?? "",
                            "single_word": tokenDict["single_word"] ?? false,
                            "lstrip": tokenDict["lstrip"] ?? false,
                            "rstrip": tokenDict["rstrip"] ?? false,
                            "normalized": tokenDict["normalized"] ?? false,
                            "special": tokenDict["special"] ?? false,
                        ]
                        tokens.append((id, entry))
                    }
                }
                tokens.sort { $0.0 < $1.0 }
                let tokenData = try JSONSerialization.data(withJSONObject: tokens.map(\.1), options: [])
                addedTokensJSON = String(data: tokenData, encoding: .utf8) ?? "[]"
            }
        }

        let preTokenizerPattern = "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"
        let escapedPattern = preTokenizerPattern
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let vocabString = String(data: vocabData, encoding: .utf8) ?? "{}"

        let tokenizerJSON = """
        {
          "version": "1.0",
          "truncation": null,
          "padding": null,
          "added_tokens": \(addedTokensJSON),
          "normalizer": {"type": "NFC"},
          "pre_tokenizer": {
            "type": "Sequence",
            "pretokenizers": [
              {
                "type": "Split",
                "pattern": {"Regex": "\(escapedPattern)"},
                "behavior": "Isolated",
                "invert": false
              },
              {
                "type": "ByteLevel",
                "add_prefix_space": false,
                "trim_offsets": true,
                "use_regex": false
              }
            ]
          },
          "post_processor": null,
          "decoder": {
            "type": "ByteLevel",
            "add_prefix_space": true,
            "trim_offsets": true,
            "use_regex": true
          },
          "model": {
            "type": "BPE",
            "dropout": null,
            "unk_token": null,
            "continuing_subword_prefix": "",
            "end_of_word_suffix": "",
            "fuse_unk": false,
            "byte_fallback": false,
            "vocab": \(vocabString),
            "merges": [\(mergesJSON)]
          }
        }
        """

        try tokenizerJSON.write(to: tokenizerJSONURL, atomically: true, encoding: .utf8)
    }

    static func loadFromDirectory(_ modelDir: URL, hub: HubApi) async throws -> Qwen3ASRModel {
        let configURL = modelDir.appendingPathComponent("config.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw Qwen3ASRError.incompleteModelFiles("config.json ausente.")
        }

        let configData = try Data(contentsOf: configURL)
        let config = try JSONDecoder().decode(Qwen3ASRConfig.self, from: configData)

        try generateTokenizerJSONIfMissing(in: modelDir)
        let tokenizer = try await MLXLMCommon.loadTokenizer(
            configuration: ModelConfiguration(directory: modelDir),
            hub: hub
        )

        let files = try FileManager.default.contentsOfDirectory(
            at: modelDir,
            includingPropertiesForKeys: nil
        )
        let safetensorFiles = files
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        guard !safetensorFiles.isEmpty else {
            throw Qwen3ASRError.incompleteModelFiles("Nenhum arquivo .safetensors encontrado.")
        }

        var weights: [String: MLXArray] = [:]
        for file in safetensorFiles {
            let loaded = try MLX.loadArrays(url: file)
            weights.merge(loaded) { _, new in new }
        }

        let sanitizedWeights = sanitize(
            weights: weights,
            skipLmHead: config.textConfig.tieWordEmbeddings
        )

        let model = Qwen3ASRModel(config)
        model.tokenizer = tokenizer

        if let perLayerQuantization = config.perLayerQuantization {
            quantize(model: model) { path, _ in
                guard sanitizedWeights["\(path).scales"] != nil else { return nil }
                return (
                    perLayerQuantization.quantization(layer: path)
                    ?? perLayerQuantization.quantization(layer: "thinker.\(path)")
                )?.asTuple
            }
        }

        try model.update(parameters: ModuleParameters.unflattened(sanitizedWeights), verify: .all)
        eval(model)
        return model
    }
}
