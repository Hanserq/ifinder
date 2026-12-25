import Foundation

@testable import iFinder

func derivativeQueueDrained() async {
    await withCheckedContinuation { continuation in
        ImageDerivative.queue.async { continuation.resume() }
    }
}
