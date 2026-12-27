// Runs without requesting permission, enumerating sources, or opening an SCStream.
import Foundation
import CoreGraphics
import CoreMedia
import AudioToolbox
import ScreenCaptureKit
import ImageIO
import CoreVideo

func check(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fatalError(message) }
}

@main
struct NativeTests {
    static func main() {
        if #available(macOS 13.0, *) {
            let config = systemAudioConfiguration()
            check(config.capturesAudio && config.sampleRate == 48_000 && config.channelCount == 2,
                  "system playback format contract")
            check(config.excludesCurrentProcessAudio,
                  "received CET audio must be excluded to prevent mutual-control feedback")
            if #available(macOS 15.0, *) {
                check(!config.captureMicrophone, "microphone capture must remain disabled")
            }
        }
        check(Thread.isMainThread, "support regression must exercise the main thread")
        let expectedSupport: Int32
        if #available(macOS 13.0, *) {
            if !CGPreflightScreenCaptureAccess() {
                expectedSupport = NativeStatus.unauthorized.rawValue
            } else {
                var count: UInt32 = 0
                let result = CGGetActiveDisplayList(0, nil, &count)
                expectedSupport = (result != .success ? NativeStatus.failed
                    : count == 0 ? .noSource : .ok).rawValue
            }
        } else {
            expectedSupport = NativeStatus.unsupported.rawValue
        }
        // Zero must not turn a capability query into a timeout; main-thread info
        // must observe the same current version/authorization/display state.
        check(cetMacAudioSupport(0) == expectedSupport,
              "main-thread support must report current capability without a worker requirement")
        check(cetMacAudioSupport(UInt32.max) == expectedSupport,
              "support must ignore the legacy wait parameter")
        let supportDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<32 {
                check(cetMacAudioSupport(0) == expectedSupport,
                      "worker support must match main-thread capability without discovery waits")
                check(cetMacFrameSupport() == expectedSupport,
                      "frame support must not depend on callbacks or subprocess tools")
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            check(elapsed < 1_000_000_000, "32 capability reads must not wait for SCK enumeration")
            print("32 background support reads: \(Double(elapsed) / 1_000_000) ms")
            supportDone.signal()
        }
        check(supportDone.wait(timeout: .now() + .seconds(2)) == .success,
              "support must not depend on callbacks serviced by the blocked main thread")

        check(cetMacFrameSupport() == expectedSupport,
              "screen support must use the same fast authorization/version/display prerequisites")
        let image = fixtureImage(width: 2400, height: 1600)
        let encoded = encodeScreenJPEG(image, limit: 1_200_000, check: { .ok })
        check(encoded.0 == .ok, "native ImageIO JPEG must encode a real CGImage")
        let frame = encoded.1!
        check(frame.width == 1280 && frame.height == 853, "longest edge and aspect ratio")
        check(frame.data.count > 0 && frame.data.count <= 1_200_000, "bounded JPEG output")
        let source = CGImageSourceCreateWithData(frame.data as CFData, nil)!
        let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil)!
        check(decoded.width == 1280 && decoded.height == 853,
              "declared dimensions must match the decoded JPEG")
        let portrait = encodeScreenJPEG(fixtureImage(width: 400, height: 1600),
                                       limit: 1_200_000, check: { .ok }).1!
        check(portrait.width == 320 && portrait.height == 1280, "portrait is bounded too")
        check(encodeScreenJPEG(image, limit: 64, check: { .ok }).0 == .tooLarge,
              "an undersized byte limit fails rather than truncating an image")
        check(encodeScreenJPEG(image, limit: 1_200_000, check: { .unauthorized }).1 == nil,
              "revocation prevents JPEG publication")
        var checks = 0
        let timedOut = encodeScreenJPEG(image, limit: 1_200_000, check: {
            checks += 1
            return checks > 2 ? .timeout : .ok
        })
        check(timedOut.0 == .timeout && timedOut.1 == nil,
              "expiry after ImageIO finishes encoding discards the output")
        var permissionChecks = 0
        let lostPermission = encodeScreenJPEG(image, limit: 1_200_000, check: {
            permissionChecks += 1
            return permissionChecks > 2 ? .unauthorized : .ok
        })
        check(lostPermission.0 == .unauthorized && lostPermission.1 == nil,
              "permission lost after encoding prevents publication")

        let cancelledFrame = FrameCaptureState()
        cancelledFrame.finish(.timeout)
        cancelledFrame.finish(.ok, image: image)
        check(cancelledFrame.image == nil && cancelledFrame.status == .timeout,
              "late screenshot callback must not retain pixels or override cancellation")
        check(!cancelledFrame.begin(), "late source discovery cannot start frame capture")
        let revokedFrame = FrameCaptureState()
        revokedFrame.finish(.unauthorized)
        revokedFrame.finish(.ok, image: image)
        check(revokedFrame.image == nil && revokedFrame.status == .unauthorized,
              "revoked frame cannot be revived")
        let pendingFrame = FrameCaptureState()
        check(pendingFrame.wait(deadline: .now() + .milliseconds(1), authorized: { true }) == .timeout,
              "pending frame discovery is bounded")
        let permissionFrame = FrameCaptureState()
        check(permissionFrame.wait(deadline: .now() + .seconds(1), authorized: { false }) == .unauthorized,
              "permission revocation ends the pending wait")
        let lateStart = FrameStreamStopGate()
        check(!lateStart.requestStop(), "stop must wait for a pending SCStream start completion")
        check(lateStart.startCompleted(), "a late successful start must immediately request stop")
        check(!lateStart.requestStop() && !lateStart.startCompleted(),
              "overlapping cleanup must not send duplicate stop operations")
        let runningStream = FrameStreamStopGate()
        check(!runningStream.startCompleted() && runningStream.requestStop(),
              "an already-started stream must stop when cleanup requests it")
        if #available(macOS 13.0, *) {
            let configuration = screenFrameConfiguration(width: 1280, height: 720)
            check(configuration.width == 1280 && configuration.height == 720,
                  "screen output is configured at bounded dimensions")
            check(!configuration.capturesAudio && configuration.pixelFormat == kCVPixelFormatType_32BGRA,
                  "frame capture must not open audio or depend on an unsupported pixel format")
            if #available(macOS 15.0, *) {
                check(!configuration.captureMicrophone, "frame capture must not open a microphone")
            }
            let complete = fixtureScreenSample(status: SCFrameStatus.complete.rawValue)
            let converted = imageFromScreenSample(complete)
            check(converted?.width == 16 && converted?.height == 8,
                  "macOS 13 first-frame path converts a real CoreVideo/CoreMedia sample")
            check(imageFromScreenSample(fixtureScreenSample(status: SCFrameStatus.idle.rawValue)) == nil,
                  "idle markers must not become successful screen frames")
        }
        var frameWritten = 99
        var frameWidth: UInt32 = 99
        var frameHeight: UInt32 = 99
        check(cetMacFrameCapture(nil, 0, &frameWritten, &frameWidth, &frameHeight, 0)
                == NativeStatus.invalid.rawValue, "invalid frame ABI arguments")
        check(frameWritten == 0 && frameWidth == 0 && frameHeight == 0,
              "frame ABI must clear all outputs on failure")
        var sentinel: UInt8 = 0xa5
        check(cetMacFrameCapture(&sentinel, 1_200_001, &frameWritten, &frameWidth, &frameHeight, 4000)
                == NativeStatus.invalid.rawValue, "frame ABI hard byte ceiling")
        check(sentinel == 0xa5 && frameWritten == 0 && frameWidth == 0 && frameHeight == 0,
              "invalid capacity must not write output bytes")

        // Conversion must clamp and interleave, never reinterpret Float32 as Int16.
        let pcm = PCMCollector(limit: 8)
        var left: [Float] = [1, -2, 0.5]
        var right: [Float] = [-1, 2, -.infinity]
        left.withUnsafeMutableBytes { l in
            right.withUnsafeMutableBytes { r in
                var buffers = [
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(l.count), mData: l.baseAddress),
                    AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(r.count), mData: r.baseAddress),
                ]
                buffers.withUnsafeMutableBufferPointer {
                    check(pcm.append(format: format(float: true, planar: true),
                                     buffers: $0, frames: 3), "valid planar Float32")
                }
            }
        }
        check(pcm.bytes == [255, 127, 0, 128, 0, 128, 255, 127],
              "PCM must be clamped, interleaved and bounded to two stereo frames")

        let invalid = PCMCollector(limit: 16)
        var floats: [Float] = [.nan, 0]
        floats.withUnsafeMutableBytes { p in
            var b = [AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(p.count), mData: p.baseAddress)]
            b.withUnsafeMutableBufferPointer {
                check(!invalid.append(format: format(float: true, planar: false),
                                      buffers: $0, frames: 1), "NaN must fail")
            }
        }
        check(invalid.bytes.isEmpty, "invalid samples must not become successful silence")

        let interleaved = PCMCollector(limit: 12)
        var stereo: [Int16] = [10, -20, .min, .max]
        stereo.withUnsafeMutableBytes { p in
            var b = [AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(p.count), mData: p.baseAddress)]
            b.withUnsafeMutableBufferPointer {
                check(interleaved.append(format: format(float: false, planar: false),
                                         buffers: $0, frames: 2), "valid int16")
            }
        }
        check(interleaved.bytes == [10, 0, 236, 255, 0, 128, 255, 127], "Int16 byte order")

        // Real CoreMedia fixture: exercise ABL extraction and retained buffer lifetime.
        var asbd = format(float: false, planar: false)
        var description: CMAudioFormatDescription?
        check(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
            extensions: nil, formatDescriptionOut: &description) == noErr, "audio description")
        var block: CMBlockBuffer?
        check(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
            memoryBlock: nil, blockLength: 8, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: 8, flags: 0,
            blockBufferOut: &block) == noErr, "owned CoreMedia buffer")
        stereo.withUnsafeBytes {
            check(CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!,
                offsetIntoDestination: 0, dataLength: 8) == noErr, "CoreMedia PCM fixture")
        }
        var sample: CMSampleBuffer?
        check(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault,
            dataBuffer: block!, formatDescription: description!, sampleCount: 2,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
            "ready audio sample")
        let extracted = PCMCollector(limit: 8)
        check(extracted.append(sample: sample!), "extract CoreMedia PCM")
        check(extracted.bytes == [10, 0, 236, 255, 0, 128, 255, 127], "extracted PCM bytes")

        let short = PCMCollector(limit: 16)
        var samples: [Int16] = [10, -20, 30, -40]
        samples.withUnsafeMutableBytes { p in
            var b = [AudioBuffer(mNumberChannels: 2, mDataByteSize: 2, mData: p.baseAddress)]
            b.withUnsafeMutableBufferPointer {
                check(!short.append(format: format(float: false, planar: false),
                                    buffers: $0, frames: 2), "truncated buffer must fail")
            }
        }
        check(short.bytes.isEmpty, "no partial malformed frame")

        let session = CaptureState(limit: 8)
        stereo.withUnsafeMutableBytes { p in
            var b = [AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(p.count), mData: p.baseAddress)]
            b.withUnsafeMutableBufferPointer {
                check(session.pcm.append(format: format(float: false, planar: false),
                                         buffers: $0, frames: 2), "capture samples before timeout")
            }
        }
        check(session.pcm.bytes.count == 8, "timeout fixture has collected PCM")
        check(session.begin(), "initial begin")
        session.finish(.timeout)
        check(session.pcm.bytes.isEmpty, "cancel must discard already-collected PCM immediately")
        check(!session.begin(), "cancelled discovery must not start a stream")
        check(!session.accepting, "cancel stops writes")
        session.finish(.ok)
        check(session.status == .timeout, "late success must not override timeout")
        check(session.wait(milliseconds: 0) == .timeout, "timeout is final")

        let revoked = CaptureState(limit: 8)
        revoked.finish(.unauthorized)
        check(revoked.status == .unauthorized && !revoked.accepting, "revocation is final")
        check(!revoked.begin(), "revoked source cannot start")

        let pending = CaptureState(limit: 8)
        check(pending.wait(milliseconds: 1) == .timeout, "pending discovery times out")
        let late = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            check(!pending.begin(), "late enumeration cannot begin capture")
            pending.finish(.ok)
            late.signal()
        }
        check(late.wait(timeout: .now() + .seconds(1)) == .success, "late callback drained")
        check(pending.status == .timeout, "late callback must preserve cancellation")

        // Validate the public ABI before any native capture can be started.
        var written = 99
        check(cetMacAudioCapture(0, nil, 0, &written, 0) == NativeStatus.invalid.rawValue,
              "invalid duration must fail before access checks")
        check(written == 0, "error must zero bytes-written")
        check(cetMacAudioCapture(31, nil, 0, &written, 0) == NativeStatus.invalid.rawValue,
              "duration bound")
        check(cetMacAudioCapture(1, nil, 192_000, &written, 100) == NativeStatus.invalid.rawValue,
              "null output must fail")
        print("macOS native tests passed (JPEG decode/bounds, first-frame conversion, stream-stop races, PCM, cancellation, ABI)")
    }

    static func fixtureImage(width: Int, height: Int) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()!
    }

    @available(macOS 13.0, *)
    static func fixtureScreenSample(status: Int) -> CMSampleBuffer {
        var pixel: CVPixelBuffer?
        check(CVPixelBufferCreate(kCFAllocatorDefault, 16, 8, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferCGImageCompatibilityKey: true,
             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pixel)
                == kCVReturnSuccess, "owned screen pixel buffer")
        var description: CMVideoFormatDescription?
        check(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: pixel!, formatDescriptionOut: &description) == noErr, "screen format")
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                       presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        check(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: pixel!, formatDescription: description!, sampleTiming: &timing,
            sampleBufferOut: &sample) == noErr, "ready screen sample")
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true)!
        let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0),
                                       to: CFMutableDictionary.self)
        let key = SCStreamFrameInfo.status.rawValue as NSString
        let value = NSNumber(value: status)
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(key).toOpaque(),
                             Unmanaged.passUnretained(value).toOpaque())
        return sample!
    }

    static func format(float: Bool, planar: Bool) -> AudioStreamBasicDescription {
        let width: UInt32 = float ? 4 : 2
        let channels: UInt32 = planar ? 1 : 2
        return AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: (float ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger)
                | kAudioFormatFlagIsPacked | (planar ? kAudioFormatFlagIsNonInterleaved : 0),
            mBytesPerPacket: width * channels, mFramesPerPacket: 1,
            mBytesPerFrame: width * channels, mChannelsPerFrame: 2,
            mBitsPerChannel: width * 8, mReserved: 0)
    }
}
