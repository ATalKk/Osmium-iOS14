// Native CI verification & benchmark harness for Osmium iOS 14.2 low-latency video pipeline.
// Compiles directly against mac/macos/engine/AppleVideoDecoder.mm with OSMIUM_IOS_CLIENT=1
// on macOS Apple Silicon runners to prove:
//   1. Full-clock async NV12 VideoToolbox decoding works with zero errors & valid IOSurface NV12 output.
//   2. Honest submit -> OnDecoded wall-clock latency vs legacy 32BGRA + 1xRealTimePlayback baseline.
//   3. Adaptive 2-slot AppleFrameSink absorbs 144Hz->60fps [13.89ms, 20.83ms] pulldown without drops/stutter.
//   4. Standing-backlog snap-back, queue-depth bounding (<= 2), live telemetry rollover, and async teardown.

#include "AppleVideoDecoder.h"
#include "MobileTransport.h"
#include "OsmiumMobileApi.h"

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <numeric>
#include <thread>
#include <vector>

extern "C" int32_t OsmiumMac_IsHardwareDecodeSupported(int32_t codecId);

namespace osmium::mobile
{
    uint64_t MobileTransport::NowMicros()
    {
        using namespace std::chrono;
        return static_cast<uint64_t>(
            duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count());
    }
}

namespace
{
    using osmium::mobile::AppleFrameSink;
    using osmium::mobile::AppleFrameSinkMetrics;
    using osmium::mobile::AppleVideoDecoder;
    using osmium::mobile::AssembledVideoFrame;
    using osmium::mobile::MobileTransport;

    void Fail(const char* msg)
    {
        std::fprintf(stderr, "FAIL: %s\n", msg);
        std::exit(1);
    }

    void AppendStartCode(std::vector<uint8_t>& out)
    {
        out.push_back(0x00);
        out.push_back(0x00);
        out.push_back(0x00);
        out.push_back(0x01);
    }

    struct EncodedTestFrame
    {
        std::vector<uint8_t> annexB;
        std::vector<uint8_t> avcc;
        bool isKeyFrame = false;
        uint64_t ptsUs = 0;
    };

    struct EncodeCollector
    {
        CMVideoCodecType codecType = kCMVideoCodecType_H264;
        CMVideoFormatDescriptionRef format = nullptr;
        std::vector<EncodedTestFrame> frames;
        int errors = 0;

        ~EncodeCollector()
        {
            if (format) CFRelease(format);
        }
    };

    void OnEncodedCallback(void* refCon, void* /*sourceRefCon*/, OSStatus status, VTEncodeInfoFlags /*flags*/,
                           CMSampleBufferRef sb)
    {
        auto* col = static_cast<EncodeCollector*>(refCon);
        if (status != noErr || !sb)
        {
            ++col->errors;
            return;
        }
        bool isKey = true;
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sb, false);
        if (attachments && CFArrayGetCount(attachments) > 0)
        {
            auto dict = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(attachments, 0));
            if (dict && CFDictionaryContainsKey(dict, kCMSampleAttachmentKey_NotSync))
            {
                isKey = !CFBooleanGetValue(
                    static_cast<CFBooleanRef>(CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync)));
            }
        }

        EncodedTestFrame out{};
        out.isKeyFrame = isKey;
        const CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
        out.ptsUs = CMTIME_IS_NUMERIC(pts) ? static_cast<uint64_t>(pts.value) : 0;

        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
        if (fmt && !col->format)
        {
            col->format = static_cast<CMVideoFormatDescriptionRef>(CFRetain(fmt));
        }

        if (isKey && fmt)
        {
            if (col->codecType == kCMVideoCodecType_H264)
            {
                size_t paramCount = 0;
                int nalHeaderLen = 0;
                if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, nullptr, nullptr, &paramCount, &nalHeaderLen) == noErr)
                {
                    for (size_t i = 0; i < paramCount; ++i)
                    {
                        const uint8_t* ptr = nullptr;
                        size_t sz = 0;
                        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &ptr, &sz, nullptr, nullptr) == noErr && ptr && sz)
                        {
                            AppendStartCode(out.annexB);
                            out.annexB.insert(out.annexB.end(), ptr, ptr + sz);
                        }
                    }
                }
            }
            else if (col->codecType == kCMVideoCodecType_HEVC)
            {
                size_t paramCount = 0;
                int nalHeaderLen = 0;
                if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, 0, nullptr, nullptr, &paramCount, &nalHeaderLen) == noErr)
                {
                    for (size_t i = 0; i < paramCount; ++i)
                    {
                        const uint8_t* ptr = nullptr;
                        size_t sz = 0;
                        if (CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, i, &ptr, &sz, nullptr, nullptr) == noErr && ptr && sz)
                        {
                            AppendStartCode(out.annexB);
                            out.annexB.insert(out.annexB.end(), ptr, ptr + sz);
                        }
                    }
                }
            }
        }

        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
        if (!block)
        {
            ++col->errors;
            return;
        }
        const size_t totalLen = CMBlockBufferGetDataLength(block);
        out.avcc.resize(totalLen);
        if (CMBlockBufferCopyDataBytes(block, 0, totalLen, out.avcc.data()) != noErr)
        {
            ++col->errors;
            return;
        }
        size_t offset = 0;
        while (offset + 4 <= totalLen)
        {
            uint32_t nalLen =
                (static_cast<uint32_t>(out.avcc[offset]) << 24) |
                (static_cast<uint32_t>(out.avcc[offset + 1]) << 16) |
                (static_cast<uint32_t>(out.avcc[offset + 2]) << 8) |
                static_cast<uint32_t>(out.avcc[offset + 3]);
            offset += 4;
            if (nalLen == 0 || offset + nalLen > totalLen) break;
            AppendStartCode(out.annexB);
            out.annexB.insert(out.annexB.end(), out.avcc.data() + offset, out.avcc.data() + offset + nalLen);
            offset += nalLen;
        }
        col->frames.push_back(std::move(out));
    }

    CVPixelBufferRef MakeSyntheticNv12Frame(int width, int height, int frameIdx)
    {
        NSDictionary* attrs = @{
            (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString*)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVPixelBufferRef pb = nullptr;
        if (CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                (__bridge CFDictionaryRef)attrs, &pb) != kCVReturnSuccess || !pb)
        {
            Fail("CVPixelBufferCreate failed");
        }
        CVPixelBufferLockBaseAddress(pb, 0);
        auto* yPlane = static_cast<uint8_t*>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
        const size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        const int barX = (frameIdx * 23) % std::max(1, width - 32);
        const int barW = std::min(160, width - barX);
        for (int y = 0; y < height; ++y)
        {
            uint8_t* row = yPlane + y * yStride;
            const uint8_t bg = static_cast<uint8_t>(24 + ((y + frameIdx * 3) & 0x3F));
            std::memset(row, bg, static_cast<size_t>(width));
            std::memset(row + barX, 220, static_cast<size_t>(barW));
        }
        auto* uvPlane = static_cast<uint8_t*>(CVPixelBufferGetBaseAddressOfPlane(pb, 1));
        const size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        for (int y = 0; y < height / 2; ++y)
        {
            uint8_t* row = uvPlane + y * uvStride;
            for (int x = 0; x < width; x += 2)
            {
                row[x] = static_cast<uint8_t>(96 + ((frameIdx * 5) & 0x3F));
                row[x + 1] = static_cast<uint8_t>(160 - ((frameIdx * 3) & 0x3F));
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
        return pb;
    }

    bool EncodeTestStream(CMVideoCodecType codecType, int width, int height, int frameCount, EncodeCollector& col)
    {
        col.codecType = codecType;

        VTCompressionSessionRef enc = nullptr;
        OSStatus st = VTCompressionSessionCreate(
            kCFAllocatorDefault, width, height, codecType, nullptr, nullptr, nullptr,
            &OnEncodedCallback, &col, &enc);
        if (st != noErr || !enc)
        {
            std::printf("  [SKIP] VTCompressionSessionCreate unsupported for codec 0x%08x (%d)\n",
                        static_cast<unsigned>(codecType), static_cast<int>(st));
            return false;
        }

        // Keep test encoder non-realtime so a shared CI VM never drops synthetic frames during setup.
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_RealTime, kCFBooleanFalse);
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        int32_t fps = 60;
        CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &fps);
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum);
        CFRelease(fpsNum);
        int32_t bitrate = 12000000;
        CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bitrate);
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_AverageBitRate, brNum);
        CFRelease(brNum);
        int32_t keyInt = frameCount;
        CFNumberRef keyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &keyInt);
        VTSessionSetProperty(enc, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyNum);
        CFRelease(keyNum);
        VTCompressionSessionPrepareToEncodeFrames(enc);

        for (int i = 0; i < frameCount; ++i)
        {
            CVPixelBufferRef pb = MakeSyntheticNv12Frame(width, height, i);
            const uint64_t ptsUs = static_cast<uint64_t>(i + 1) * 16667ULL;
            const CMTime pts = CMTimeMake(static_cast<int64_t>(ptsUs), 1000000);
            const CMTime dur = CMTimeMake(16667, 1000000);
            CFDictionaryRef props = nullptr;
            if (i == 0)
            {
                const void* k[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
                const void* v[] = {kCFBooleanTrue};
                props = CFDictionaryCreate(kCFAllocatorDefault, k, v, 1,
                                           &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
            }
            st = VTCompressionSessionEncodeFrame(enc, pb, pts, dur, props, nullptr, nullptr);
            if (props) CFRelease(props);
            CVPixelBufferRelease(pb);
            if (st != noErr) Fail("VTCompressionSessionEncodeFrame failed");
        }
        VTCompressionSessionCompleteFrames(enc, kCMTimeInvalid);
        VTCompressionSessionInvalidate(enc);
        CFRelease(enc);

        if (col.errors != 0 || static_cast<int>(col.frames.size()) != frameCount || !col.format)
        {
            std::fprintf(stderr, "Encode details: errors=%d encoded=%zu expected=%d hasFmt=%d\n",
                         col.errors, col.frames.size(), frameCount, col.format ? 1 : 0);
            Fail("Encoded frame count or format mismatch");
        }
        return true;
    }

    struct LatencyStats
    {
        double minMs = 0;
        double avgMs = 0;
        double p50Ms = 0;
        double p95Ms = 0;
        double maxMs = 0;
    };

    LatencyStats ComputeStats(std::vector<double> samples)
    {
        if (samples.empty()) return {};
        std::sort(samples.begin(), samples.end());
        LatencyStats s{};
        s.minMs = samples.front();
        s.maxMs = samples.back();
        s.avgMs = std::accumulate(samples.begin(), samples.end(), 0.0) / static_cast<double>(samples.size());
        s.p50Ms = samples[samples.size() / 2];
        s.p95Ms = samples[(samples.size() * 95) / 100];
        return s;
    }

    void LegacyDecodeCb(void* /*refCon*/, void* frameRefCon, OSStatus status, VTDecodeInfoFlags /*flags*/,
                        CVImageBufferRef image, CMTime /*pts*/, CMTime /*dur*/)
    {
        if (status == noErr && image && frameRefCon)
        {
            *static_cast<int*>(frameRefCon) = 1;
        }
    }

    LatencyStats BenchmarkLegacyDecoder(const EncodeCollector& col)
    {
        int32_t pixelFormat = kCVPixelFormatType_32BGRA;
        CFNumberRef pf = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixelFormat);
        CFDictionaryRef ioSurface = CFDictionaryCreate(kCFAllocatorDefault, nullptr, nullptr, 0,
                                                       &kCFTypeDictionaryKeyCallBacks,
                                                       &kCFTypeDictionaryValueCallBacks);
        const void* attrKeys[] = {kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferIOSurfacePropertiesKey,
                                  kCVPixelBufferMetalCompatibilityKey};
        const void* attrValues[] = {pf, ioSurface, kCFBooleanTrue};
        CFDictionaryRef attrs = CFDictionaryCreate(kCFAllocatorDefault, attrKeys, attrValues, 3,
                                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        VTDecompressionOutputCallbackRecord cb{};
        cb.decompressionOutputCallback = &LegacyDecodeCb;
        VTDecompressionSessionRef sess = nullptr;
        OSStatus st = VTDecompressionSessionCreate(kCFAllocatorDefault, col.format, nullptr, attrs, &cb, &sess);
        CFRelease(attrs);
        CFRelease(ioSurface);
        CFRelease(pf);
        if (st != noErr || !sess) return {};
        VTSessionSetProperty(sess, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);

        std::vector<double> samples;
        for (size_t i = 0; i < col.frames.size(); ++i)
        {
            const auto& f = col.frames[i];
            CMBlockBufferRef block = nullptr;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, nullptr, f.avcc.size(),
                    kCFAllocatorDefault, nullptr, 0, f.avcc.size(),
                    kCMBlockBufferAssureMemoryNowFlag, &block) != noErr) continue;
            CMBlockBufferReplaceDataBytes(f.avcc.data(), block, 0, f.avcc.size());
            CMSampleTimingInfo timing{};
            timing.duration = kCMTimeInvalid;
            timing.decodeTimeStamp = kCMTimeInvalid;
            timing.presentationTimeStamp = CMTimeMake(static_cast<int64_t>(f.ptsUs), 1000000);
            const size_t sz = f.avcc.size();
            CMSampleBufferRef sb = nullptr;
            if (CMSampleBufferCreateReady(kCFAllocatorDefault, block, col.format, 1, 1, &timing, 1, &sz, &sb) == noErr)
            {
                int ok = 0;
                VTDecodeInfoFlags info = 0;
                const uint64_t t0 = MobileTransport::NowMicros();
                VTDecompressionSessionDecodeFrame(sess, sb, kVTDecodeFrame_1xRealTimePlayback, &ok, &info);
                const uint64_t dt = MobileTransport::NowMicros() - t0;
                if (ok && i >= 5) samples.push_back(dt / 1000.0);
                CFRelease(sb);
            }
            CFRelease(block);
        }
        VTDecompressionSessionInvalidate(sess);
        CFRelease(sess);
        return ComputeStats(samples);
    }

    void RunDecoderVerification(const char* label, uint8_t codecId, CMVideoCodecType codecType)
    {
        constexpr int kWidth = 1920;
        constexpr int kHeight = 1080;
        constexpr int kFrames = 90;
        EncodeCollector col;
        if (!EncodeTestStream(codecType, kWidth, kHeight, kFrames, col)) return;

        const LatencyStats legacyStats = BenchmarkLegacyDecoder(col);

        std::atomic<int> readyCallbacks{0};
        auto sink = std::make_shared<AppleFrameSink>(&readyCallbacks, [](void* ctx) {
            static_cast<std::atomic<int>*>(ctx)->fetch_add(1, std::memory_order_relaxed);
        });
        AppleVideoDecoder decoder;
        decoder.SetSurface(sink);

        std::vector<double> decodeSamplesMs;
        decodeSamplesMs.reserve(kFrames);
        int totalDecoded = 0;
        int validNv12Frames = 0;

        for (int i = 0; i < kFrames; ++i)
        {
            AssembledVideoFrame frame{};
            frame.frameId = static_cast<uint32_t>(i + 1);
            frame.codecId = codecId;
            frame.isKeyFrame = col.frames[i].isKeyFrame;
            frame.width = kWidth;
            frame.height = kHeight;
            frame.colorFlags = 0;
            frame.captureTimeUs = col.frames[i].ptsUs;
            frame.payload = col.frames[i].annexB;

            uint32_t decUs = 0;
            uint64_t renderedPts = 0;
            uint32_t out = decoder.DecodeAndRender(frame, decUs, false, &renderedPts);
            if (out > 0)
            {
                totalDecoded += static_cast<int>(out);
                if (i >= 5) decodeSamplesMs.push_back(decUs / 1000.0);
            }

            const uint64_t waitStart = MobileTransport::NowMicros();
            while (totalDecoded < i + 1 && MobileTransport::NowMicros() - waitStart < 300000ULL)
            {
                uint32_t dUs = 0;
                uint64_t dPts = 0;
                uint32_t drained = decoder.DrainPendingOutput(dUs, &dPts);
                if (drained > 0)
                {
                    totalDecoded += static_cast<int>(drained);
                    if (i >= 5) decodeSamplesMs.push_back(dUs / 1000.0);
                    break;
                }
                std::this_thread::sleep_for(std::chrono::microseconds(200));
            }

            bool hasMore = false;
            CVPixelBufferRef pb = sink->CopyLatest(&hasMore);
            if (!pb) Fail("Expected non-null CVPixelBuffer after decode");
            const OSType fmt = CVPixelBufferGetPixelFormatType(pb);
            const size_t w = CVPixelBufferGetWidth(pb);
            const size_t h = CVPixelBufferGetHeight(pb);
            if (fmt != kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            {
                CVPixelBufferRelease(pb);
                Fail("Expected hardware-native NV12 (420v) pixel format on iOS");
            }
            if (w != kWidth || h != kHeight)
            {
                CVPixelBufferRelease(pb);
                Fail("Decoded dimensions mismatch");
            }
            if (!CVPixelBufferGetIOSurface(pb))
            {
                CVPixelBufferRelease(pb);
                Fail("Expected IOSurface-backed CVPixelBuffer for zero-copy Metal texture");
            }
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            const auto* yPtr = static_cast<const uint8_t*>(CVPixelBufferGetBaseAddressOfPlane(pb, 0));
            bool nonZero = false;
            if (yPtr)
            {
                for (int px = 0; px < 256; ++px)
                {
                    if (yPtr[px] != 0) { nonZero = true; break; }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            CVPixelBufferRelease(pb);
            if (!nonZero) Fail("Decoded Y plane was all zeros");
            ++validNv12Frames;
        }

        if (totalDecoded != kFrames || validNv12Frames != kFrames)
        {
            Fail("Not all frames were decoded & validated");
        }
        if (readyCallbacks.load() < kFrames)
        {
            Fail("FrameReady callback count < decoded frame count");
        }

        const auto stats = ComputeStats(decodeSamplesMs);
        std::printf("[PASS] %s 1080p60 VideoToolbox verification (%d/%d valid IOSurface NV12 frames, hw=%d):\n"
                    "       Legacy (32BGRA + 1xRT sync) : min=%.2fms avg=%.2fms p50=%.2fms p95=%.2fms max=%.2fms\n"
                    "       New    (NV12   + Async full): min=%.2fms avg=%.2fms p50=%.2fms p95=%.2fms max=%.2fms\n",
                    label, totalDecoded, kFrames, OsmiumMac_IsHardwareDecodeSupported(codecId),
                    legacyStats.minMs, legacyStats.avgMs, legacyStats.p50Ms, legacyStats.p95Ms, legacyStats.maxMs,
                    stats.minMs, stats.avgMs, stats.p50Ms, stats.p95Ms, stats.maxMs);

        for (int cycle = 0; cycle < 15; ++cycle)
        {
            for (int j = 0; j < 4; ++j)
            {
                AssembledVideoFrame frame{};
                frame.frameId = static_cast<uint32_t>(j + 1);
                frame.codecId = codecId;
                frame.isKeyFrame = col.frames[j].isKeyFrame;
                frame.width = kWidth;
                frame.height = kHeight;
                frame.captureTimeUs = col.frames[j].ptsUs;
                frame.payload = col.frames[j].annexB;
                uint32_t dUs = 0;
                decoder.DecodeAndRender(frame, dUs, false, nullptr);
            }
            decoder.RecoverCodec(true);
            if (decoder.HasInFlightFrames()) Fail("In-flight frames leaked after hard RecoverCodec");
        }
        decoder.Release();
        if (decoder.HasInFlightFrames()) Fail("In-flight frames leaked after Release");
        std::printf("[PASS] %s async mid-flight teardown stress test (15 cycles, 0 deadlocks, 0 leaks)\n", label);
    }

    void RunFramePacerProof()
    {
        std::vector<CVPixelBufferRef> pool;
        for (int i = 0; i < 4; ++i) pool.push_back(MakeSyntheticNv12Frame(64, 64, i));

        // 1. Deterministic chronological proof of exact 144Hz->60fps pulldown:
        //    144 / 60 = 12 / 5 -> 5-frame cycle of [2, 3, 2, 3, 2] 144Hz ticks (sum = 83.333ms = exact 60.00fps)
        //    against a 60.00Hz (16.667ms) VSync display over 300 frames (5 seconds).
        constexpr int kSimFrames = 300;
        constexpr uint64_t kPulldownTicks[5] = {2, 3, 2, 3, 2};
        std::vector<uint64_t> arrivalUs;
        uint64_t tickAcc = 0;
        for (int i = 0; i < kSimFrames; ++i)
        {
            arrivalUs.push_back(2000ULL + (tickAcc * 1000000ULL + 72ULL) / 144ULL);
            tickAcc += kPulldownTicks[i % 5];
        }

        int oldSlotOccupied = 0;
        int oldOverwritten = 0;
        int oldRepeatedVsyncs = 0;
        int oldUniquePresents = 0;

        std::atomic<int> wakeCount{0};
        auto sink = std::make_shared<AppleFrameSink>(&wakeCount, [](void* ctx) {
            static_cast<std::atomic<int>*>(ctx)->fetch_add(1, std::memory_order_relaxed);
        });
        int newUniquePresents = 0;
        int newRepeatedVsyncs = 0;
        int hasMoreRearms = 0;
        CVPixelBufferRef lastBuf = nullptr;

        size_t ai = 0;
        for (int v = 1; v <= kSimFrames + 2; ++v)
        {
            const uint64_t vsyncUs = static_cast<uint64_t>(v) * 16667ULL;
            while (ai < arrivalUs.size() && arrivalUs[ai] <= vsyncUs)
            {
                if (oldSlotOccupied > 0) ++oldOverwritten;
                oldSlotOccupied = 1;
                sink->Present(pool[ai % pool.size()]);
                ++ai;
            }
            if (oldSlotOccupied == 0) ++oldRepeatedVsyncs;
            else
            {
                oldSlotOccupied = 0;
                ++oldUniquePresents;
            }

            bool hasMore = false;
            CVPixelBufferRef pb = sink->CopyLatest(&hasMore);
            if (hasMore) ++hasMoreRearms;
            if (pb)
            {
                if (pb != lastBuf) ++newUniquePresents;
                else if (v <= kSimFrames) ++newRepeatedVsyncs;
                if (lastBuf) CVPixelBufferRelease(lastBuf);
                lastBuf = pb;
            }
        }
        if (lastBuf) CVPixelBufferRelease(lastBuf);

        AppleFrameSinkMetrics m{};
        sink->GetMetrics(m);
        std::printf("[PASS] 144Hz->60fps pulldown pacer proof (300 frames @ 60Hz VSync):\n"
                    "       Legacy 1-slot mailbox : unique=%d/300, overwritten=%d, repeated_33ms_vsyncs=%d\n"
                    "       New 2-slot AppleSink  : unique=%d/300, overwritten=%u, repeated_33ms_vsyncs=%d, hasMore_rearms=%d\n",
                    oldUniquePresents, oldOverwritten, oldRepeatedVsyncs,
                    newUniquePresents, m.overwrittenTotal, newRepeatedVsyncs, hasMoreRearms);

        if (oldOverwritten < 50) Fail("Expected legacy 1-slot model to drop pulldown frames");
        if (m.overwrittenTotal != 0 || newUniquePresents != kSimFrames || newRepeatedVsyncs != 0)
        {
            Fail("New 2-slot AppleFrameSink failed zero-drop 144Hz->60fps pulldown proof");
        }

        // 2. Standing-backlog snap-back proof: seed 2 frames, then steady 1-in/1-out -> must snap back to 0!
        auto snapSink = std::make_shared<AppleFrameSink>(nullptr, nullptr);
        snapSink->Present(pool[0]);
        snapSink->Present(pool[1]);
        bool snapped = false;
        for (int step = 0; step < 25; ++step)
        {
            bool hasMore = false;
            CVPixelBufferRef pb = snapSink->CopyLatest(&hasMore);
            if (pb) CVPixelBufferRelease(pb);
            if (!hasMore)
            {
                snapped = true;
                break;
            }
            snapSink->Present(pool[(step + 2) % pool.size()]);
        }
        if (!snapped) Fail("Standing-backlog snap-back guard did not reset permanent 1-frame offset");
        std::printf("[PASS] Standing-backlog snap-back guard reset permanent 1-frame offset cleanly\n");

        // 3. Overload bounding proof: push 10 frames with no consumer -> depth MUST stay <= 2!
        auto boundSink = std::make_shared<AppleFrameSink>(nullptr, nullptr);
        for (int i = 0; i < 10; ++i) boundSink->Present(pool[i % pool.size()]);
        AppleFrameSinkMetrics bm{};
        boundSink->GetMetrics(bm);
        if (bm.pendingDepth != 2 || bm.overwrittenTotal != 8)
        {
            Fail("Overload queue bound failed (expected depth=2, overwritten=8)");
        }
        std::printf("[PASS] Overload bounding proof (10 pushed -> pendingDepth=%u, overwritten=%u)\n",
                    bm.pendingDepth, bm.overwrittenTotal);

        // 4. Live wall-clock telemetry rollover check (~1.1s at 60Hz)
        auto liveSink = std::make_shared<AppleFrameSink>(nullptr, nullptr);
        const uint64_t t0 = MobileTransport::NowMicros();
        for (int i = 0; i < 66; ++i)
        {
            const uint64_t target = t0 + static_cast<uint64_t>(i + 1) * 16667ULL;
            while (MobileTransport::NowMicros() < target)
            {
                const uint64_t rem = target - MobileTransport::NowMicros();
                if (rem > 2000) std::this_thread::sleep_for(std::chrono::microseconds(1000));
                else std::this_thread::yield();
            }
            liveSink->Present(pool[i % pool.size()]);
            CVPixelBufferRef pb = liveSink->CopyLatest(nullptr);
            if (pb) CVPixelBufferRelease(pb);
        }
        AppleFrameSinkMetrics lm{};
        liveSink->GetMetrics(lm);
        if (lm.presentedFps < 45 || lm.maxGapMs == 0)
        {
            Fail("Live telemetry rollover reported unexpected zero/low presentedFps");
        }
        std::printf("[PASS] Live presentation telemetry rollover: presentedFps=%u, maxGapMs=%ums, stutters=%u\n",
                    lm.presentedFps, lm.maxGapMs, lm.stutterPerSec);

        for (CVPixelBufferRef pb : pool) CVPixelBufferRelease(pb);
    }
}

int main()
{
    @autoreleasepool
    {
        std::printf("=== Osmium iOS 14.2 Low-Latency Decoder & Frame-Pacer Verification ===\n");
        RunDecoderVerification("H.264", static_cast<uint8_t>(osmium::proto::VideoCodecId::H264), kCMVideoCodecType_H264);
        RunDecoderVerification("HEVC", static_cast<uint8_t>(osmium::proto::VideoCodecId::HEVC), kCMVideoCodecType_HEVC);
        RunFramePacerProof();
        std::printf("=== ALL LOW-LATENCY VERIFICATION TESTS PASSED ===\n");
        return 0;
    }
}
