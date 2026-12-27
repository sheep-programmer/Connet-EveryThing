import Foundation
import CoreGraphics
import CoreMedia
import AudioToolbox
import ScreenCaptureKit
import ImageIO
import CoreVideo
import VideoToolbox

// Keep in sync with capture.h. All failures leave bytes-written zero.
enum NativeStatus: Int32 {
    case ok = 0, unsupported = 1, unauthorized = 2, noSource = 3
    case timeout = 4, failed = 5, mainThread = 6, invalid = 7, invalidPCM = 8
    case invalidImage = 9, tooLarge = 10
}

// Internal owned buffer only. No asynchronous callback ever holds a Rust pointer.
final class PCMCollector {
    let limit: Int
    private(set) var bytes = [UInt8]()

    init(limit: Int) {
        self.limit = max(0, limit - limit % 4)
        bytes.reserveCapacity(self.limit)
    }

    func discard() {
        bytes.removeAll(keepingCapacity: false)
    }

    func append(sample: CMSampleBuffer) -> Bool {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let format = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else { return false }
        var size = 0
        var retained: CMBlockBuffer?
        let flags = UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment)
        let query = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: &size, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: flags, blockBufferOut: nil)
        guard query == noErr, size > 0, size <= 4096 else { return false }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { memory.deallocate() }
        let list = memory.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: list, bufferListSize: size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: flags, blockBufferOut: &retained)
        guard status == noErr else { return false }
        return withExtendedLifetime(retained) {
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            guard buffers.count <= 2 else { return false }
            var array = Array(buffers)
            return array.withUnsafeMutableBufferPointer {
                append(format: format.pointee, buffers: $0,
                       frames: CMSampleBufferGetNumSamples(sample))
            }
        }
    }

    func append(format f: AudioStreamBasicDescription,
                buffers: UnsafeMutableBufferPointer<AudioBuffer>, frames: Int) -> Bool {
        let planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let floating = f.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let width = Int(f.mBitsPerChannel / 8)
        guard f.mFormatID == kAudioFormatLinearPCM, f.mSampleRate == 48_000,
              f.mChannelsPerFrame == 2, frames > 0, frames <= 480_000,
              f.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              f.mFormatFlags & kAudioFormatFlagIsPacked != 0,
              (floating && f.mBitsPerChannel == 32 || !floating && f.mBitsPerChannel == 16
                && f.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0),
              f.mBytesPerFrame == width * (planar ? 1 : 2),
              buffers.count == (planar ? 2 : 1)
        else { return false }
        for b in buffers {
            guard b.mNumberChannels == (planar ? 1 : 2), b.mData != nil,
                  Int(b.mDataByteSize) >= frames * width * (planar ? 1 : 2)
            else { return false }
        }
        let count = min(frames, (limit - bytes.count) / 4)
        // Validate before committing any samples from this callback.
        var converted = [UInt8]()
        converted.reserveCapacity(count * 4)
        for frame in 0..<count {
            for channel in 0..<2 {
                let buffer = buffers[planar ? channel : 0].mData!
                let index = planar ? frame : frame * 2 + channel
                let sample: Int16
                if floating {
                    let value = buffer.loadUnaligned(fromByteOffset: index * 4, as: Float.self)
                    guard value.isFinite else { return false }
                    if value >= 1 { sample = .max }
                    else if value <= -1 { sample = .min }
                    else { sample = Int16((value * 32768).rounded(.towardZero)) }
                } else {
                    sample = buffer.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)
                }
                let value = UInt16(bitPattern: sample)
                converted.append(UInt8(truncatingIfNeeded: value))
                converted.append(UInt8(truncatingIfNeeded: value >> 8))
            }
        }
        bytes.append(contentsOf: converted)
        return true
    }
}

// The same state gates discovery, stream start, sample writes, timeout and revocation.
// Callers hold lock for compound operations (including stream creation/start).
final class CaptureState {
    let lock = NSRecursiveLock()
    let done = DispatchSemaphore(value: 0)
    let pcm: PCMCollector
    private(set) var status: NativeStatus?
    private var began = false
    var accepting: Bool { status == nil }

    init(limit: Int) { pcm = PCMCollector(limit: limit) }

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, !began else { return false }
        began = true
        return true
    }

    func finish(_ result: NativeStatus) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        status = result
        if result != .ok { pcm.discard() }
        done.signal()
    }

    func wait(milliseconds: Int) -> NativeStatus {
        if done.wait(timeout: .now() + .milliseconds(milliseconds)) == .timedOut {
            finish(.timeout)
        }
        lock.lock()
        defer { lock.unlock() }
        return status ?? .failed
    }
}

@_cdecl("cet_macos_screen_authorized")
public func cetMacScreenAuthorized() -> Int32 {
    CGPreflightScreenCaptureAccess() ? 1 : 0
}

// Do not enter shareable-content APIs before preflight: they can prompt otherwise.
@available(macOS 13.0, *)
private func discover(_ callback: @escaping (SCShareableContent?, NativeStatus) -> Void) {
    SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, error in
        guard CGPreflightScreenCaptureAccess() else { callback(nil, .unauthorized); return }
        guard error == nil, let content else { callback(nil, .failed); return }
        guard !content.displays.isEmpty else { callback(nil, .noSource); return }
        callback(content, .ok)
    }
}

@_cdecl("cet_macos_audio_support")
public func cetMacAudioSupport(_: UInt32) -> Int32 {
    guard #available(macOS 13.0, *) else { return NativeStatus.unsupported.rawValue }
    guard CGPreflightScreenCaptureAccess() else { return NativeStatus.unauthorized.rawValue }
    // CoreInfo/Workspace call this frequently, including on the main thread.
    // Only inspect synchronous prerequisites here; SCK discovery belongs to capture.
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else {
        return NativeStatus.failed.rawValue
    }
    return (count > 0 ? NativeStatus.ok : .noSource).rawValue
}

@available(macOS 13.0, *)
func systemAudioConfiguration() -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    config.capturesAudio = true
    config.sampleRate = 48_000
    config.channelCount = 2
    // Exclude CET's received/playback audio to prevent mutual-control feedback.
    // External system playback (for example afplay) remains an eligible source.
    config.excludesCurrentProcessAudio = true
    if #available(macOS 15.0, *) { config.captureMicrophone = false }
    // SCStream needs a display filter even for audio-only output.
    config.width = 2
    config.height = 2
    config.minimumFrameInterval = CMTime(value: 1, timescale: 1)
    config.queueDepth = 3
    return config
}

@available(macOS 13.0, *)
private final class AudioCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let state: CaptureState
    private let samples = DispatchQueue(label: "cet.system-audio.samples")
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private let seconds: Int

    init(seconds: Int, limit: Int) {
        self.seconds = seconds
        self.state = CaptureState(limit: limit)
    }

    func start() {
        discover { [self] content, status in
            state.lock.lock()
            defer { state.lock.unlock() }
            guard state.accepting else { return } // Timed-out enumeration cannot start capture.
            guard status == .ok, let display = content?.displays.first else {
                state.finish(status)
                return
            }
            guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
            guard state.begin() else { return }
            let config = systemAudioConfiguration()
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let capture = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: samples)
            } catch { state.finish(.failed); return }
            stream = capture
            capture.startCapture { [self, capture] error in
                state.lock.lock()
                defer { state.lock.unlock() }
                guard state.accepting else {
                    // A late successful start after timeout still has to stop.
                    capture.stopCapture { _ in }
                    return
                }
                guard error == nil else { state.finish(.failed); return }
                guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
                let deadline = DispatchTime.now() + .seconds(seconds)
                let watchdog = DispatchSource.makeTimerSource(queue: samples)
                watchdog.schedule(deadline: .now(), repeating: .milliseconds(100))
                watchdog.setEventHandler { [weak self] in
                    guard let self else { return }
                    state.lock.lock()
                    defer { state.lock.unlock() }
                    guard state.accepting else { return }
                    if !CGPreflightScreenCaptureAccess() { state.finish(.unauthorized) }
                    else if DispatchTime.now() >= deadline {
                        state.finish(state.pcm.bytes.isEmpty ? .noSource : .ok)
                    }
                }
                timer = watchdog
                watchdog.resume()
            }
        }
    }

    // Disable the output synchronously, then stop the OS stream. A pending start's
    // completion also stops it; a pending discovery never creates one after finish().
    func stop() -> Bool {
        state.lock.lock()
        timer?.cancel()
        timer = nil
        let capture = stream
        stream = nil
        state.lock.unlock()
        guard let capture else { return true }
        try? capture.removeStreamOutput(self, type: .audio)
        let stopped = DispatchSemaphore(value: 0)
        let result = CaptureState(limit: 0)
        capture.stopCapture { error in
            result.finish(error == nil ? .ok : .failed)
            stopped.signal()
        }
        guard stopped.wait(timeout: .now() + .seconds(2)) == .success else { return false }
        return result.wait(milliseconds: 0) == .ok
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        state.finish(CGPreflightScreenCaptureAccess() ? .failed : .unauthorized)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .audio else { return }
        state.lock.lock()
        defer { state.lock.unlock() }
        guard state.accepting else { return }
        guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
        // Startup markers are not PCM. Wait within the same bounded deadline.
        guard CMSampleBufferIsValid(sample), CMSampleBufferDataIsReady(sample),
              CMSampleBufferGetNumSamples(sample) > 0 else { return }
        if !state.pcm.append(sample: sample) { state.finish(.invalidPCM) }
        else if state.pcm.bytes.count == state.pcm.limit { state.finish(.ok) }
    }
}

@_cdecl("cet_macos_audio_capture")
public func cetMacAudioCapture(_ seconds: UInt32, _ output: UnsafeMutablePointer<UInt8>?,
                               _ capacity: Int, _ written: UnsafeMutablePointer<Int>?,
                               _ timeoutMilliseconds: UInt32) -> Int32 {
    written?.pointee = 0
    guard seconds >= 1, seconds <= 30, let output, let written,
          capacity >= Int(seconds) * 192_000, capacity <= 8 * 1024 * 1024,
          timeoutMilliseconds > 0, timeoutMilliseconds <= (seconds + 5) * 1000
    else { return NativeStatus.invalid.rawValue }
    guard #available(macOS 13.0, *) else { return NativeStatus.unsupported.rawValue }
    guard CGPreflightScreenCaptureAccess() else { return NativeStatus.unauthorized.rawValue }
    guard !Thread.isMainThread else { return NativeStatus.mainThread.rawValue }
    return autoreleasepool {
        let capture = AudioCapture(seconds: Int(seconds), limit: Int(seconds) * 192_000)
        capture.start()
        let status = capture.state.wait(milliseconds: Int(timeoutMilliseconds))
        defer {
            capture.state.lock.lock()
            capture.state.pcm.discard()
            capture.state.lock.unlock()
        }
        let stopped = capture.stop()
        guard CGPreflightScreenCaptureAccess() else { return NativeStatus.unauthorized.rawValue }
        guard status == .ok else { return status.rawValue }
        guard stopped else { return NativeStatus.timeout.rawValue }
        // finish() sealed the state before stop(); callbacks can no longer append.
        let pcm = capture.state.pcm.bytes
        guard !pcm.isEmpty, pcm.count <= capacity, pcm.count % 4 == 0
        else { return NativeStatus.invalidPCM.rawValue }
        pcm.withUnsafeBufferPointer { output.update(from: $0.baseAddress!, count: $0.count) }
        written.pointee = pcm.count
        return NativeStatus.ok.rawValue
    }
}

// Frame capture never starts a process: embedding runtimes such as Dart may own
// SIGCHLD and reap exits before Rust's Command can observe them.
@_cdecl("cet_macos_frame_support")
public func cetMacFrameSupport() -> Int32 {
    // Both native frame paths require macOS 13+. Older systems remain loadable,
    // but are not advertised as having a supported native screen driver.
    cetMacAudioSupport(0)
}

struct EncodedScreenFrame {
    let data: Data
    let width: Int
    let height: Int
}

func boundedScreenSize(width: Int, height: Int, edge: Int) -> (Int, Int)? {
    guard width > 0, height > 0, width <= 65_536, height <= 65_536, edge > 0 else { return nil }
    let longest = max(width, height)
    guard longest > edge else { return (width, height) }
    return (max(1, width * edge / longest), max(1, height * edge / longest))
}

// ImageIO and CoreGraphics operate on owned objects. The byte limit applies to
// the complete JPEG, never a truncated byte prefix. All intermediate bitmaps
// are <=1280 on both axes; no input-sized allocation is made by this encoder.
func encodeScreenJPEG(_ image: CGImage, limit: Int,
                      check: () -> NativeStatus) -> (NativeStatus, EncodedScreenFrame?) {
    guard limit > 0, limit <= 1_200_000 else { return (.invalid, nil) }
    for edge in [1280, 1024, 800] {
        let status = check()
        guard status == .ok else { return (status, nil) }
        guard let (width, height) = boundedScreenSize(width: image.width, height: image.height, edge: edge),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return (.invalidImage, nil) }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return (.invalidImage, nil) }
        for quality in [0.72, 0.5, 0.3] {
            let before = check()
            guard before == .ok else { return (before, nil) }
            let bytes = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)
            else { return (.invalidImage, nil) }
            CGImageDestinationAddImage(destination, scaled,
                [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { return (.invalidImage, nil) }
            let after = check()
            guard after == .ok else { return (after, nil) }
            if bytes.length > 0 && bytes.length <= limit {
                return (.ok, EncodedScreenFrame(data: bytes as Data, width: width, height: height))
            }
        }
    }
    return (.tooLarge, nil)
}

// An async callback can retain this state, but never a Rust pointer. Discovery,
// capture completion, revocation and timeout compete for one final outcome.
final class FrameCaptureState {
    let lock = NSRecursiveLock()
    private let done = DispatchSemaphore(value: 0)
    private(set) var status: NativeStatus?
    private(set) var image: CGImage?
    private var began = false
    var accepting: Bool { status == nil }

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting, !began else { return false }
        began = true
        return true
    }

    func finish(_ result: NativeStatus, image: CGImage? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return }
        status = result == .ok && image == nil ? .invalidImage : result
        self.image = status == .ok ? image : nil
        done.signal()
    }

    func discard() {
        lock.lock()
        image = nil
        lock.unlock()
    }

    func wait(deadline: DispatchTime, authorized: () -> Bool) -> NativeStatus {
        while true {
            if !authorized() { finish(.unauthorized) }
            lock.lock()
            let current = status
            lock.unlock()
            if let current { return current }
            if DispatchTime.now() >= deadline { finish(.timeout); continue }
            _ = done.wait(timeout: min(deadline, .now() + .milliseconds(100)))
        }
    }
}

// stopCapture before startCapture completes can fail without stopping a late
// successful start. Request exactly one stop, after that completion. The worker
// still detaches output immediately and bounds its acknowledgement wait.
final class FrameStreamStopGate {
    private let lock = NSLock()
    private var starting = true
    private var requested = false
    private var sent = false

    func requestStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        requested = true
        return shouldStop()
    }

    func startCompleted() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        starting = false
        return shouldStop()
    }

    private func shouldStop() -> Bool {
        guard requested, !starting, !sent else { return false }
        sent = true
        return true
    }
}

@available(macOS 13.0, *)
func screenFrameConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
    let config = SCStreamConfiguration()
    config.width = width
    config.height = height
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.showsCursor = true
    config.capturesAudio = false
    if #available(macOS 15.0, *) { config.captureMicrophone = false }
    config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    config.queueDepth = 3
    return config
}

@available(macOS 13.0, *)
func imageFromScreenSample(_ sample: CMSampleBuffer) -> CGImage? {
    guard CMSampleBufferIsValid(sample), CMSampleBufferDataIsReady(sample),
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
          let raw = attachments.first?[.status] as? Int,
          raw == SCFrameStatus.complete.rawValue,
          let pixel = CMSampleBufferGetImageBuffer(sample)
    else { return nil }
    var image: CGImage?
    guard VTCreateCGImageFromCVPixelBuffer(pixel, options: nil, imageOut: &image) == noErr
    else { return nil }
    return image
}

@available(macOS 13.0, *)
private final class ScreenFrameCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let state = FrameCaptureState()
    private let samples = DispatchQueue(label: "cet.screen-frame.samples")
    private var stream: SCStream?
    private let stopGate = FrameStreamStopGate()
    private let stopped = CaptureState(limit: 0)

    func start(displayID: UInt32) {
        discover { [self] content, status in
            state.lock.lock()
            defer { state.lock.unlock() }
            guard state.accepting else { return }
            guard status == .ok, let displays = content?.displays else { state.finish(status); return }
            let requested = displayID == 0 ? CGMainDisplayID() : displayID
            // Never fall back to a different screen after hot unplug.
            guard let display = displays.first(where: { $0.displayID == requested }) else {
                state.finish(.invalid); return
            }
            guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
            guard state.begin() else { return }
            guard let (width, height) = boundedScreenSize(
                width: display.width, height: display.height, edge: 1280)
            else { state.finish(.invalidImage); return }
            let config = screenFrameConfiguration(width: width, height: height)
            let filter = SCContentFilter(display: display, excludingWindows: [])
            if #available(macOS 14.0, *) {
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { [self] image, error in
                    state.lock.lock()
                    defer { state.lock.unlock() }
                    guard state.accepting else { return } // Discard a late one-shot result.
                    guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
                    state.finish(error == nil ? .ok : .failed, image: image)
                }
            } else {
                let capture = SCStream(filter: filter, configuration: config, delegate: self)
                do {
                    try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: samples)
                } catch { state.finish(.failed); return }
                stream = capture
                capture.startCapture { [self, capture] error in
                    state.lock.lock()
                    defer { state.lock.unlock() }
                    if stopGate.startCompleted() { stopStream(capture) }
                    guard state.accepting else { return }
                    if !CGPreflightScreenCaptureAccess() { state.finish(.unauthorized) }
                    else if error != nil { state.finish(.failed) }
                }
            }
        }
    }

    func stop() -> Bool {
        state.lock.lock()
        let capture = stream
        stream = nil
        state.lock.unlock()
        guard let capture else { return true }
        // Detach synchronously, even if the OS stop acknowledgement is late.
        try? capture.removeStreamOutput(self, type: .screen)
        if stopGate.requestStop() { stopStream(capture) }
        return stopped.wait(milliseconds: 2000) == .ok
    }

    private func stopStream(_ capture: SCStream) {
        capture.stopCapture { [stopped] error in stopped.finish(error == nil ? .ok : .failed) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        state.finish(CGPreflightScreenCaptureAccess() ? .failed : .unauthorized)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen else { return }
        state.lock.lock()
        defer { state.lock.unlock() }
        guard state.accepting else { return }
        guard CGPreflightScreenCaptureAccess() else { state.finish(.unauthorized); return }
        // Idle/startup/blank markers aren't screenshots; wait for a complete frame.
        if let image = imageFromScreenSample(sample) { state.finish(.ok, image: image) }
    }
}

@_cdecl("cet_macos_frame_capture")
public func cetMacFrameCapture(_ output: UnsafeMutablePointer<UInt8>?, _ capacity: Int,
                               _ written: UnsafeMutablePointer<Int>?,
                               _ width: UnsafeMutablePointer<UInt32>?,
                               _ height: UnsafeMutablePointer<UInt32>?,
                               _ timeoutMilliseconds: UInt32) -> Int32 {
    cetMacDisplayCapture(output, capacity, written, width, height, timeoutMilliseconds, 0)
}

@_cdecl("cet_macos_extra_displays")
public func cetMacExtraDisplays(_ output: UnsafeMutablePointer<UInt32>?, _ capacity: UInt32) -> UInt32 {
    guard let output, capacity > 0, capacity <= 32, CGPreflightScreenCaptureAccess() else { return 0 }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(capacity))
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(capacity, &ids, &count) == .success else { return 0 }
    var used = 0
    for id in ids.prefix(Int(count)) where id != CGMainDisplayID() && id != 0 {
        output[used] = id
        used += 1
    }
    return UInt32(used)
}

@_cdecl("cet_macos_display_capture")
public func cetMacDisplayCapture(_ output: UnsafeMutablePointer<UInt8>?, _ capacity: Int,
                               _ written: UnsafeMutablePointer<Int>?,
                               _ width: UnsafeMutablePointer<UInt32>?,
                               _ height: UnsafeMutablePointer<UInt32>?,
                               _ timeoutMilliseconds: UInt32, _ displayID: UInt32) -> Int32 {
    written?.pointee = 0
    width?.pointee = 0
    height?.pointee = 0
    guard let output, let written, let width, let height,
          capacity > 0, capacity <= 1_200_000, timeoutMilliseconds > 0, timeoutMilliseconds <= 4000
    else { return NativeStatus.invalid.rawValue }
    guard #available(macOS 13.0, *) else { return NativeStatus.unsupported.rawValue }
    guard CGPreflightScreenCaptureAccess() else { return NativeStatus.unauthorized.rawValue }
    guard !Thread.isMainThread else { return NativeStatus.mainThread.rawValue }
    return autoreleasepool {
        let deadline = DispatchTime.now() + .milliseconds(Int(timeoutMilliseconds))
        func check() -> NativeStatus {
            if !CGPreflightScreenCaptureAccess() { return .unauthorized }
            return DispatchTime.now() >= deadline ? .timeout : .ok
        }
        let capture = ScreenFrameCapture()
        defer { capture.state.discard() }
        capture.start(displayID: displayID)
        let status = capture.state.wait(deadline: deadline, authorized: CGPreflightScreenCaptureAccess)
        let stopped = capture.stop()
        guard status == .ok else { return status.rawValue }
        guard stopped else { return NativeStatus.timeout.rawValue }
        let current = check()
        guard current == .ok else { return current.rawValue }
        guard let image = capture.state.image else { return NativeStatus.invalidImage.rawValue }
        let (encodedStatus, frame) = encodeScreenJPEG(image, limit: capacity, check: check)
        guard encodedStatus == .ok, let frame else { return encodedStatus.rawValue }
        let final = check()
        guard final == .ok else { return final.rawValue }
        frame.data.withUnsafeBytes { bytes in
            output.update(from: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        }
        written.pointee = frame.data.count
        width.pointee = UInt32(frame.width)
        height.pointee = UInt32(frame.height)
        return NativeStatus.ok.rawValue
    }
}
