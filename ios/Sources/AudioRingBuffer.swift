import Foundation
import Darwin

struct AudioPacketReorder {
    struct Packet {
        let seq: UInt32
        let payload: Data
        let isUSB: Bool
        let captureResumed: Bool
    }

    static let maxAhead: Int32 = 2
    static let maxHighLatencyAhead: Int32 = 6
    static let waitMs = 5

    static func maxAhead(forTargetMs targetMs: Double) -> Int32 {
        targetMs >= 40 ? maxHighLatencyAhead : maxAhead
    }

    static func waitMs(forTargetMs targetMs: Double) -> Int {
        if targetMs >= 60 { return 12 }
        if targetMs >= 40 { return 8 }
        return waitMs
    }

    var maxAhead: Int32
    private var pending: [Packet] = []

    init(maxAhead: Int32 = AudioPacketReorder.maxAhead) {
        self.maxAhead = maxAhead
    }
    var isEmpty: Bool { pending.isEmpty }

    mutating func hold(_ packet: Packet, after lastSeq: UInt32) -> Bool {
        let distance = Int32(bitPattern: packet.seq &- lastSeq)
        guard (2...(maxAhead + 1)).contains(distance) else { return false }
        if !pending.contains(where: { $0.seq == packet.seq }) {
            pending.append(packet)
        }
        return true
    }

    mutating func next(after lastSeq: UInt32, flush: Bool, before incomingSeq: UInt32? = nil) -> Packet? {
        pending.removeAll { Int32(bitPattern: $0.seq &- lastSeq) <= 0 }
        guard let index = pending.indices.min(by: { pending[$0].seq &- lastSeq < pending[$1].seq &- lastSeq }),
              flush || pending[index].seq &- lastSeq == 1 else { return nil }
        if let incomingSeq = incomingSeq, pending[index].seq &- lastSeq >= incomingSeq &- lastSeq {
            return nil
        }
        return pending.remove(at: index)
    }
}

// MARK: - UnfairLock Stereo Float Ring Buffer (48kHz)

final class AudioRingBuffer {
    static let defaultTargetMs = 20.0
    static let targetRange: ClosedRange<Double> = 10...120

    private static let fadeLength = 128
    private static let decayFactor: Float = 0.985
    private static let denormalFloor: Float = 1e-6

    private let capacityFrames: Int
    private let capacityMask: Int
    private let buffer: UnsafeMutablePointer<Float>
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var availableFrames: Int = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock>

    private var requestedFrames = Int(AudioRingBuffer.defaultTargetMs * 48)
    private var adaptiveFrames = 0
    private var pendingUnderrun = false
    private var senderIdle = true
    private var lastAudioWasUSB = false
    private var filteredFillError = 0.0
    private var fractionalOffset = 0.0
    private var trimmedFrames = 0
    private var stableTime: TimeInterval = 0
    private var minimumRenderFrames = 0
    private var targetFrames: Int { min(capacityFrames, max(requestedFrames + adaptiveFrames, minimumRenderFrames)) }
    private var maxFrames: Int { min(capacityFrames, max(targetFrames * 2 + 1440, 3840)) }
    private var primed: Bool = false
    private var underruns = 0
    private var fadeInFrames = 0
    private var crossfadeFrames = 0
    private var crossfadeStartL: Float = 0
    private var crossfadeStartR: Float = 0

    private var lastL: Float = 0
    private var lastR: Float = 0
    private var lastWrittenL: Float = 0
    private var lastWrittenR: Float = 0

    private static func nextPowerOfTwo(_ value: Int) -> Int {
        var n = max(1024, value)
        n -= 1
        n |= n >> 1
        n |= n >> 2
        n |= n >> 4
        n |= n >> 8
        n |= n >> 16
        n |= n >> 32
        return n + 1
    }

    init(capacityFrames: Int = 32768) {
        let pow2 = Self.nextPowerOfTwo(capacityFrames)
        self.capacityFrames = pow2
        self.capacityMask = pow2 - 1
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: pow2 * 2)
        self.buffer.initialize(repeating: 0, count: pow2 * 2)
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        buffer.deallocate()
        lock.deallocate()
    }

    func setTargetMs(_ ms: Double) {
        guard ms.isFinite else { return }
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let oldTarget = targetFrames
        let oldRequested = requestedFrames
        let clamped = min(max(ms, Self.targetRange.lowerBound), Self.targetRange.upperBound)
        requestedFrames = Int((clamped * 48).rounded())
        // Increasing the manual target should never take away buffering already added on Wi-Fi.
        adaptiveFrames = requestedFrames > oldRequested
            ? max(0, oldRequested + adaptiveFrames - requestedFrames)
            : 0
        stableTime = 0
        if targetFrames > oldTarget && availableFrames < targetFrames {
            primed = false
            filteredFillError = 0
            fractionalOffset = 0
        }
    }

    func reset() {
        os_unfair_lock_lock(lock)
        readIndex = 0
        writeIndex = 0
        availableFrames = 0
        minimumRenderFrames = 0
        underruns = 0
        pendingUnderrun = false
        filteredFillError = 0
        fractionalOffset = 0
        trimmedFrames = 0
        senderIdle = true
        lastAudioWasUSB = false
        adaptiveFrames = 0
        stableTime = 0
        fadeInFrames = 0
        crossfadeFrames = 0
        crossfadeStartL = 0
        crossfadeStartR = 0
        primed = false
        lastL = 0
        lastR = 0
        lastWrittenL = 0
        lastWrittenR = 0
        os_unfair_lock_unlock(lock)
    }

    func diagnostics() -> (bufferMs: Double, targetMs: Double, underruns: Int, trimmedFrames: Int) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return (Double(availableFrames) / 48, Double(targetFrames) / 48, underruns, trimmedFrames)
    }

    func updateAdaptiveTarget(activeLAN: Bool, elapsed: TimeInterval) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        guard activeLAN, !senderIdle, primed, !pendingUnderrun else {
            stableTime = 0
            return
        }
        stableTime += elapsed
        if stableTime >= 30 {
            adaptiveFrames = max(0, adaptiveFrames - 96)
            stableTime = 0
        }
    }

    func markSenderIdle() {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        senderIdle = true
        pendingUnderrun = false
        filteredFillError = 0
        fractionalOffset = 0
        stableTime = 0
    }

    func prepareForRouteChange() {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        readIndex = writeIndex
        availableFrames = 0
        minimumRenderFrames = 0
        pendingUnderrun = false
        filteredFillError = 0
        fractionalOffset = 0
        fadeInFrames = 0
        crossfadeFrames = 0
        primed = false
        lastL = 0
        lastR = 0
        lastWrittenL = 0
        lastWrittenR = 0
    }

    // Smoothly bridge 1-2 dropped UDP packets so buffer depth stays steady and clicks are avoided.
    func concealPacketLoss(frames: Int) {
        let count = min(max(frames, 0), 240)
        guard count > 0 else { return }

        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        guard primed, !senderIdle, availableFrames + count <= maxFrames else { return }

        var l = lastWrittenL
        var r = lastWrittenR
        let mask = capacityMask
        var w = writeIndex
        for _ in 0..<count {
            l *= Self.decayFactor
            r *= Self.decayFactor
            if abs(l) < Self.denormalFloor { l = 0 }
            if abs(r) < Self.denormalFloor { r = 0 }
            let base = w << 1
            buffer[base] = l
            buffer[base + 1] = r
            w = (w + 1) & mask
        }
        writeIndex = w
        availableFrames += count
        lastWrittenL = l
        lastWrittenR = r
    }

    func pushPCM16(_ data: Data, isUSB: Bool, captureResumed: Bool = false) {
        let frameCount = data.count / 4
        if frameCount <= 0 { return }

        let sampleCount = frameCount * 2
        let scale: Float = 1.0 / 32768.0

        // Convert PCM16 -> Float outside the lock to minimize contention with the CoreAudio render thread.
        withUnsafeTemporaryAllocation(of: Float.self, capacity: sampleCount) { scratch in
            guard let scratchBase = scratch.baseAddress else { return }
            data.withUnsafeBytes { rawBuf in
                for i in 0..<frameCount {
                    let byteOffset = i << 2
                    let l = Float(Int16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: byteOffset, as: Int16.self))) * scale
                    let r = Float(Int16(littleEndian: rawBuf.loadUnaligned(fromByteOffset: byteOffset + 2, as: Int16.self))) * scale
                    let dst = i << 1
                    scratchBase[dst] = l
                    scratchBase[dst + 1] = r
                }
            }

            os_unfair_lock_lock(lock)
            defer { os_unfair_lock_unlock(lock) }

            if pendingUnderrun {
                if !captureResumed {
                    underruns += 1
                    if !lastAudioWasUSB && !isUSB {
                        adaptiveFrames = min(2880, adaptiveFrames + 240)
                    }
                }
                pendingUnderrun = false
                stableTime = 0
            }
            if isUSB && !lastAudioWasUSB {
                adaptiveFrames = 0
                stableTime = 0
            }
            senderIdle = false
            lastAudioWasUSB = isUSB

            let mask = capacityMask
            if availableFrames + frameCount > maxFrames {
                let excess = (availableFrames + frameCount) - targetFrames
                let drop = min(excess, availableFrames)
                readIndex = (readIndex + drop) & mask
                availableFrames -= drop
                trimmedFrames += drop
                fractionalOffset = 0
                filteredFillError = 0
                if primed {
                    crossfadeStartL = lastL
                    crossfadeStartR = lastR
                    crossfadeFrames = Self.fadeLength
                    fadeInFrames = 0
                }
            }

            if frameCount >= capacityFrames {
                let keepOffset = (frameCount - capacityFrames) * 2
                buffer.update(from: scratchBase.advanced(by: keepOffset), count: capacityFrames * 2)
                trimmedFrames += availableFrames + (frameCount - capacityFrames)
                readIndex = 0
                writeIndex = 0
                availableFrames = capacityFrames
            } else {
                if availableFrames + frameCount > capacityFrames {
                    let overflow = (availableFrames + frameCount) - capacityFrames
                    readIndex = (readIndex + overflow) & mask
                    availableFrames -= overflow
                    trimmedFrames += overflow
                }
                let firstFrames = min(frameCount, capacityFrames - writeIndex)
                buffer.advanced(by: writeIndex << 1).update(from: scratchBase, count: firstFrames << 1)
                let remainingFrames = frameCount - firstFrames
                if remainingFrames > 0 {
                    buffer.update(from: scratchBase.advanced(by: firstFrames << 1), count: remainingFrames << 1)
                }
                writeIndex = (writeIndex + frameCount) & mask
                availableFrames += frameCount
            }

            lastWrittenL = scratchBase[sampleCount - 2]
            lastWrittenR = scratchBase[sampleCount - 1]

            if !primed && availableFrames >= targetFrames {
                primed = true
                fadeInFrames = Self.fadeLength
                crossfadeFrames = 0
            }
        }
    }

    func pull(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>?, frameCount: Int) {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }

        let oldTarget = targetFrames
        minimumRenderFrames = max(minimumRenderFrames, frameCount + 480)
        if targetFrames > oldTarget && availableFrames < targetFrames {
            primed = false
        }

        if !primed {
            var l = lastL
            var r = lastR
            for i in 0..<frameCount {
                l *= Self.decayFactor
                r *= Self.decayFactor
                left[i] = l
                right?[i] = r
            }
            lastL = abs(l) < Self.denormalFloor ? 0 : l
            lastR = abs(r) < Self.denormalFloor ? 0 : r
            return
        }

        var ratio = 1.0
        if !senderIdle {
            // Ignore the packet-size sawtooth; gently accelerate up to 0.2% when draining a large Wi-Fi burst.
            let alpha = Double(frameCount) / (96_000 + Double(frameCount))
            let error = Double(availableFrames - targetFrames)
            filteredFillError += alpha * (error - filteredFillError)
            let maxDrift = abs(filteredFillError) > 480 ? 0.002 : 0.001
            ratio += min(maxDrift, max(-maxDrift, filteredFillError * 0.000004))
        }

        let mask = capacityMask
        var produced = 0
        var rIdx = readIndex
        var avail = availableFrames
        var frac = fractionalOffset
        var curL = lastL
        var curR = lastR

        if fadeInFrames == 0 && crossfadeFrames == 0 {
            if abs(ratio - 1.0) < 1e-9 && frac == 0.0 {
                let directCount = min(frameCount, avail)
                if let rightPtr = right {
                    for i in 0..<directCount {
                        let base = rIdx << 1
                        curL = buffer[base]
                        curR = buffer[base + 1]
                        left[i] = curL
                        rightPtr[i] = curR
                        rIdx = (rIdx + 1) & mask
                    }
                } else {
                    for i in 0..<directCount {
                        let base = rIdx << 1
                        curL = buffer[base]
                        curR = buffer[base + 1]
                        left[i] = curL
                        rIdx = (rIdx + 1) & mask
                    }
                }
                produced = directCount
                avail -= directCount
            } else {
                while produced < frameCount && avail > 0 {
                    let base = rIdx << 1
                    let next = avail > 1 ? ((rIdx + 1) & mask) << 1 : base
                    let mix = Float(frac)
                    curL = buffer[base] + (buffer[next] - buffer[base]) * mix
                    curR = buffer[base + 1] + (buffer[next + 1] - buffer[base + 1]) * mix
                    left[produced] = curL
                    right?[produced] = curR
                    produced += 1
                    frac += ratio
                    let consumed = Int(frac)
                    frac -= Double(consumed)
                    let actual = min(consumed, avail)
                    rIdx = (rIdx + actual) & mask
                    avail -= actual
                }
            }
        } else {
            let fadeDenom = Float(Self.fadeLength)
            while produced < frameCount && avail > 0 {
                let base = rIdx << 1
                let next = avail > 1 ? ((rIdx + 1) & mask) << 1 : base
                let mix = Float(frac)
                var l = buffer[base] + (buffer[next] - buffer[base]) * mix
                var r = buffer[base + 1] + (buffer[next + 1] - buffer[base + 1]) * mix
                if crossfadeFrames > 0 {
                    let t = Float(Self.fadeLength - crossfadeFrames) / fadeDenom
                    l = crossfadeStartL + (l - crossfadeStartL) * t
                    r = crossfadeStartR + (r - crossfadeStartR) * t
                    crossfadeFrames -= 1
                } else if fadeInFrames > 0 {
                    let gain = Float(Self.fadeLength - fadeInFrames) / fadeDenom
                    l *= gain
                    r *= gain
                    fadeInFrames -= 1
                }
                curL = l
                curR = r
                left[produced] = l
                right?[produced] = r
                produced += 1
                frac += ratio
                let consumed = Int(frac)
                frac -= Double(consumed)
                let actual = min(consumed, avail)
                rIdx = (rIdx + actual) & mask
                avail -= actual
            }
        }

        readIndex = rIdx
        availableFrames = avail
        fractionalOffset = frac
        lastL = curL
        lastR = curR

        if produced < frameCount {
            primed = false
            pendingUnderrun = !senderIdle
            filteredFillError = 0
            fractionalOffset = 0
            fadeInFrames = 0
            crossfadeFrames = 0
            var l = lastL
            var r = lastR
            for i in produced..<frameCount {
                l *= Self.decayFactor
                r *= Self.decayFactor
                left[i] = l
                right?[i] = r
            }
            lastL = abs(l) < Self.denormalFloor ? 0 : l
            lastR = abs(r) < Self.denormalFloor ? 0 : r
        }
    }
}
