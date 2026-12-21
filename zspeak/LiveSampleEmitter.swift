import Foundation
import os

/// Agrupa samples do tap em blocos maiores para consumidores em tempo real.
///
/// O tap do AVAudioEngine roda muitas vezes por segundo; chamar o ASR a cada
/// callback criaria pressão desnecessária no runtime. Este emitter acumula
/// samples 16 kHz mono e emite blocos maiores por callback síncrono.
final class LiveSampleEmitter: @unchecked Sendable {
    typealias Handler = @Sendable ([Float]) -> Void

    /// Bloco(s) prontos para emissão fora de qualquer lock (ex.: fora do lock do resampler).
    struct PendingEmission: Sendable {
        fileprivate let handler: Handler
        fileprivate let first: [Float]
        fileprivate let rest: [[Float]]
    }

    private let chunkSampleCount: Int
    private var buffer: [Float] = []
    private var handler: Handler?
    private var lock = os_unfair_lock()

    init(chunkSampleCount: Int) {
        self.chunkSampleCount = max(1, chunkSampleCount)
        buffer.reserveCapacity(self.chunkSampleCount * 2)
    }

    func reset(onSamples: Handler?) {
        os_unfair_lock_lock(&lock)
        buffer.removeAll(keepingCapacity: true)
        handler = onSamples
        os_unfair_lock_unlock(&lock)
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        samples.withUnsafeBufferPointer { span in
            append(span)
        }
    }

    func append(_ samples: UnsafeBufferPointer<Float>) {
        guard let emission = ingest(samples) else { return }
        emit(emission)
    }

    /// Acumula `samples` sem invocar o handler sob lock. Retorna uma emissão
    /// pendente quando um ou mais blocos completos foram formados; evita alocar
    /// `[[Float]]` no caso comum de apenas um bloco por callback.
    func ingest(_ samples: UnsafeBufferPointer<Float>) -> PendingEmission? {
        guard !samples.isEmpty else { return nil }

        os_unfair_lock_lock(&lock)
        guard let currentHandler = handler else {
            os_unfair_lock_unlock(&lock)
            return nil
        }
        buffer.append(contentsOf: samples)
        if buffer.count < chunkSampleCount {
            os_unfair_lock_unlock(&lock)
            return nil
        }

        let chunkCount = buffer.count / chunkSampleCount
        let emittedSampleCount = chunkCount * chunkSampleCount
        let first = Array(buffer[0..<chunkSampleCount])
        var rest: [[Float]] = []
        if chunkCount > 1 {
            rest.reserveCapacity(chunkCount - 1)
            for offset in stride(from: chunkSampleCount, to: emittedSampleCount, by: chunkSampleCount) {
                rest.append(Array(buffer[offset..<(offset + chunkSampleCount)]))
            }
        }
        // Percorre uma vez e desloca apenas a cauda; em múltiplo exato zera sem shift.
        if emittedSampleCount == buffer.count {
            buffer.removeAll(keepingCapacity: true)
        } else {
            buffer.removeFirst(emittedSampleCount)
        }
        os_unfair_lock_unlock(&lock)

        return PendingEmission(handler: currentHandler, first: first, rest: rest)
    }

    /// Dispara uma emissão fora dos locks do tap/resampler.
    func emit(_ emission: PendingEmission) {
        emission.handler(emission.first)
        for chunk in emission.rest {
            emission.handler(chunk)
        }
    }

    func flush() {
        let chunk: [Float]
        let currentHandler: Handler?
        os_unfair_lock_lock(&lock)
        chunk = buffer
        buffer.removeAll(keepingCapacity: true)
        currentHandler = handler
        os_unfair_lock_unlock(&lock)

        guard let currentHandler, !chunk.isEmpty else { return }
        currentHandler(chunk)
    }

    func deactivate() {
        os_unfair_lock_lock(&lock)
        buffer.removeAll(keepingCapacity: true)
        handler = nil
        os_unfair_lock_unlock(&lock)
    }
}

/// Pipe síncrono para levar chunks de áudio do tap até uma Task consumidora.
final class LiveAudioChunkPipe: @unchecked Sendable {
    let stream: AsyncStream<[Float]>
    private let continuation: AsyncStream<[Float]>.Continuation

    init() {
        let pair = AsyncStream<[Float]>.makeStream()
        self.stream = pair.stream
        self.continuation = pair.continuation
    }

    func yield(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        continuation.yield(samples)
    }

    func finish() {
        continuation.finish()
    }
}
