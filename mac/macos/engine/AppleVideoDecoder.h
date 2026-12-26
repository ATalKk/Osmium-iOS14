#pragma once

// VideoToolbox hardware decoder for the macOS client. Mirrors the public
// surface of AndroidVideoDecoder so the shared OsmiumMobileApi.cpp drives both.
// The Flutter texture reads IOSurface-backed BGRA frames from AppleFrameSink.
// HDR frames are tone-mapped to sRGB before reaching the sink.

#include "VideoReassembler.h"

#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>

#include <atomic>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <utility>
#include <vector>

namespace osmium::mobile
{
    struct AppleFrameSinkMetrics
    {
        uint32_t presentedFps = 0;
        uint32_t maxGapMs = 0;
        uint32_t stutterPerSec = 0;
        uint32_t overwrittenTotal = 0;
        uint32_t pendingDepth = 0;
    };

    // Frame mailbox / adaptive 2-slot VSync pacer between the decoder and the Flutter texture.
    class AppleFrameSink
    {
    public:
        using FrameReadyFn = void (*)(void* ctx);

        AppleFrameSink(void* ctx, FrameReadyFn fn) : m_Ctx(ctx), m_Fn(fn) {}
        ~AppleFrameSink();

        AppleFrameSink(const AppleFrameSink&) = delete;
        AppleFrameSink& operator=(const AppleFrameSink&) = delete;

        // Retains pb, enqueues (or updates latest on macOS), then notifies the texture.
        void Present(CVPixelBufferRef pb);

        // +1 retained, or nullptr when nothing was decoded yet.
        // If outHasMore is non-null, sets *outHasMore = true when another decoded frame
        // is already waiting for the next VSync.
        CVPixelBufferRef CopyLatest(bool* outHasMore = nullptr);

        // Pops the next undisplayed frame (+1 retained) for direct VSync presentation,
        // or returns nullptr when no new frame has arrived since the previous VSync.
        CVPixelBufferRef PopPending();

        // Returns real presentation telemetry measured at presentation calls.
        void GetMetrics(AppleFrameSinkMetrics& outMetrics);

        // No callbacks after this returns.
        void Detach();

    private:
        std::mutex m_Mutex;
        void* m_Ctx;
        FrameReadyFn m_Fn;
        CVPixelBufferRef m_Latest = nullptr;
#if defined(OSMIUM_IOS_CLIENT)
        void RecordPresentedLocked();
        // Zero-backlog latest-frame slot for immediate AVSampleBufferDisplayLayer direct push.
        static constexpr size_t kMaxPendingFrames = 1;
        std::deque<CVPixelBufferRef> m_Pending;
        uint64_t m_LastPresentUs = 0;
        uint64_t m_WindowStartUs = 0;
        uint32_t m_PresentedWindow = 0;
        uint32_t m_StutterWindow = 0;
        uint32_t m_MaxGapUsWindow = 0;
        uint32_t m_DispFps = 0;
        uint32_t m_DispMaxGapMs = 0;
        uint32_t m_DispStutterPerSec = 0;
        uint32_t m_OverwrittenTotal = 0;
#endif
    };

    std::shared_ptr<AppleFrameSink> AcquireAppleFrameSink(int64_t id);

    class AppleVideoDecoder
    {
    public:
        AppleVideoDecoder() = default;
        ~AppleVideoDecoder();

        AppleVideoDecoder(const AppleVideoDecoder&) = delete;
        AppleVideoDecoder& operator=(const AppleVideoDecoder&) = delete;

        void SetSurface(std::shared_ptr<AppleFrameSink> sink);
        void Release();

        // Decodes synchronously; returns 1 when a frame reached the sink.
        uint32_t DecodeAndRender(const AssembledVideoFrame& frame, uint32_t& outDecodeTimeUs,
                                 bool hasBacklog = false, uint64_t* outRenderedCaptureUs = nullptr);

        // Decoding is synchronous, so nothing is ever pending.
        uint32_t DrainPendingOutput(uint32_t& outDecodeTimeUs, uint64_t* outRenderedCaptureUs = nullptr);

        void RecoverCodec(bool hardRebuild);

        uint32_t GetWidth() const { return m_Width.load(std::memory_order_relaxed); }
        uint32_t GetHeight() const { return m_Height.load(std::memory_order_relaxed); }
        uint8_t GetCodecId() const { return m_CodecId.load(std::memory_order_relaxed); }
        bool IsWaitingForKeyFrame() const { return m_WaitForKeyFrame.load(std::memory_order_relaxed); }
        bool HasSurface() const { return m_HasSurface.load(std::memory_order_acquire); }
#if defined(OSMIUM_IOS_CLIENT)
        bool HasInFlightFrames() const
        {
            return m_InFlightFrames.load(std::memory_order_acquire) > 0 ||
                   m_HasCompleted.load(std::memory_order_acquire);
        }
        bool ConsumeSurfaceStale() { return m_SurfaceStale.exchange(false, std::memory_order_acq_rel); }
        bool ConsumeYuv444DecodeFailure() { return m_Yuv444DecodeFailed.exchange(false, std::memory_order_acq_rel); }
        bool GetSinkMetrics(AppleFrameSinkMetrics& outMetrics);
#else
        bool HasInFlightFrames() const { return false; }
        bool ConsumeSurfaceStale() { return m_SurfaceStale.exchange(false, std::memory_order_acq_rel); }
#endif
        void ResyncAtNextKeyFrame() { m_WaitForKeyFrame.store(true, std::memory_order_relaxed); }

    private:
        struct Nal
        {
            const uint8_t* data;
            size_t size;
        };

#if defined(OSMIUM_IOS_CLIENT)
        struct PendingDecode
        {
            uint64_t submitUs = 0;
            uint64_t captureUs = 0;
            bool isHdr = false;
            bool isYuv444 = false;
            bool isKeyFrame = false;
            std::shared_ptr<AppleFrameSink> sink;
        };

        struct CompletedDecode
        {
            uint32_t decodeUs = 0;
            uint64_t captureUs = 0;
        };

        uint32_t DrainCompletedOutputs(uint32_t& outDecodeTimeUs, uint64_t* outRenderedCaptureUs);
#endif

        bool EnsureSessionLocked(const AssembledVideoFrame& frame, const std::vector<Nal>& units);
        bool BuildFormatLocked(uint8_t codecId, const std::vector<Nal>& units, uint16_t width, uint16_t height,
                               bool isHdr);
        void DestroySessionLocked();
        CVPixelBufferRef ToneMapHdr(CVPixelBufferRef source);
        CMBlockBufferRef BuildSampleLocked(uint8_t codecId, std::vector<Nal>& units) const;

        static void SplitAnnexB(const uint8_t* data, size_t size, std::vector<Nal>& out);
        static void SplitObus(const uint8_t* data, size_t size, std::vector<Nal>& out);
        static void OnDecoded(void* refCon, void* frameRefCon, OSStatus status, VTDecodeInfoFlags flags,
                              CVImageBufferRef image, CMTime pts, CMTime duration);

        std::mutex m_Mutex;
        std::shared_ptr<AppleFrameSink> m_Sink;
        VTDecompressionSessionRef m_Session = nullptr;
        CMVideoFormatDescriptionRef m_Format = nullptr;
        std::vector<Nal> m_NalScratch;
#if defined(OSMIUM_IOS_CLIENT)
        // Strict lock ordering: m_Mutex -> m_ResultMutex (never the reverse).
        // OnDecoded only acquires m_ResultMutex (never m_Mutex), so
        // VTDecompressionSessionWaitForAsynchronousFrames under m_Mutex cannot deadlock.
        std::mutex m_ResultMutex;
        std::unordered_map<uint64_t, PendingDecode> m_Pending;
        std::deque<CompletedDecode> m_Completed;
        uint64_t m_NextFrameToken = 0;
        uint32_t m_AsyncConsecutiveErrors = 0;
        std::atomic<int32_t> m_InFlightFrames{0};
        std::atomic<bool> m_HasCompleted{false};
        std::atomic<bool> m_NeedsSessionRebuild{false};
        std::atomic<bool> m_Yuv444DecodeFailed{false};
#endif
        std::vector<std::vector<uint8_t>> m_ParamSets; // parameter sets / AV1 sequence header in use

        std::atomic<bool> m_WaitForKeyFrame{true};
        std::atomic<bool> m_HasSurface{false};
        std::atomic<bool> m_SurfaceStale{false};
        std::atomic<uint8_t> m_CodecId{0};
        std::atomic<uint32_t> m_Width{0};
        std::atomic<uint32_t> m_Height{0};
        uint32_t m_ConsecutiveErrors = 0;
        bool m_IsHdr = false;
        CVPixelBufferPoolRef m_HdrOutputPool = nullptr;
        size_t m_HdrOutputWidth = 0;
        size_t m_HdrOutputHeight = 0;

        // Written by OnDecoded during the synchronous DecodeFrame call (macOS).
        uint32_t m_FramesOut = 0;
    };
}
