import Foundation

// Harness-only stand-ins for kernels the bass algorithms never touch.
nonisolated struct DSPStereoWidthKernel: DSPBlockKernel {
    var stateBytes: Int { 0 }
    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {}
    mutating func copyState(from source: DSPStereoWidthKernel) {}
    mutating func reset() {}
    func makeFreshState() -> DSPStereoWidthKernel { self }
}
nonisolated struct DSPCrossfeedKernel: DSPBlockKernel {
    var stateBytes: Int { 0 }
    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {}
    mutating func copyState(from source: DSPCrossfeedKernel) {}
    mutating func reset() {}
    func makeFreshState() -> DSPCrossfeedKernel { self }
}
nonisolated struct DSPSpatialAudioKernel: DSPBlockKernel {
    var stateBytes: Int { 0 }
    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {}
    mutating func copyState(from source: DSPSpatialAudioKernel) {}
    mutating func reset() {}
    func makeFreshState() -> DSPSpatialAudioKernel { self }
}
nonisolated struct DSPReverbKernel: DSPBlockKernel {
    var stateBytes: Int { 0 }
    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {}
    mutating func copyState(from source: DSPReverbKernel) {}
    mutating func reset() {}
    func makeFreshState() -> DSPReverbKernel { self }
}
nonisolated struct DSPCompressorKernel: DSPBlockKernel {
    var stateBytes: Int { 0 }
    var meterBlocks: [Float]? { nil }
    mutating func process(_ samples: UnsafeMutablePointer<Double>, frames: Int, channels: Int) {}
    mutating func copyState(from source: DSPCompressorKernel) {}
    mutating func reset() {}
    func makeFreshState() -> DSPCompressorKernel { self }
}
