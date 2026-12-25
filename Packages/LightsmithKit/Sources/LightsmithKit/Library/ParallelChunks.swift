import Foundation
import Synchronization

/// `count` items made into a dictionary across the cores: `body` takes one chunk's indices
/// (every `chunks`th from its start) and returns what it made of them; the chunks are merged,
/// the first of any key kept. Fewer than `perChunk` items a core: fewer chunks (one for a few).
/// For launch's big reads (the catalog, the mirror), each ~11,000 items one at a time.
func parallelChunks<Value: Sendable>(_ count: Int, perChunk: Int = 256,
                                     _ body: @Sendable (StrideTo<Int>) -> [String: Value]) -> [String: Value] {
    let chunks = max(1, min(ProcessInfo.processInfo.activeProcessorCount, count / perChunk))
    guard chunks > 1 else { return body(stride(from: 0, to: count, by: 1)) }
    let merged = Mutex<[String: Value]>([:])
    DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
        let made = body(stride(from: chunk, to: count, by: chunks))
        merged.withLock { $0.merge(made) { first, _ in first } }
    }
    return merged.withLock { $0 }
}
