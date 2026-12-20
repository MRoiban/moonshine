#include "../session.h"
#include "renderers/renderer.h"

#ifdef HAVE_SLAUDIO
#include "renderers/slaud.h"
#endif

#ifdef HAVE_COREAUDIO
#include "renderers/coreaudio/coreaudio.h"
#endif

#include "renderers/sdl.h"

#include <Limelight.h>

#define TRY_INIT_RENDERER(renderer, opusConfig)        \
{                                                      \
    IAudioRenderer* __renderer = new renderer();       \
    if (__renderer->prepareForPlayback(opusConfig))    \
        return __renderer;                             \
    delete __renderer;                                 \
}

#define TRY_INIT_RENDERER_ARGS(renderer, opusConfig, ...) \
{                                                         \
    IAudioRenderer* __renderer = new renderer(__VA_ARGS__); \
    if (__renderer->prepareForPlayback(opusConfig))       \
        return __renderer;                                \
    delete __renderer;                                    \
}

IAudioRenderer* Session::createAudioRenderer(const POPUS_MULTISTREAM_CONFIGURATION opusConfig)
{
#ifdef HAVE_COREAUDIO
    StreamingPreferences *prefs = StreamingPreferences::get();
#endif

    // Handle explicit ML_AUDIO setting and fail if the requested backend fails
    QString mlAudio = qgetenv("ML_AUDIO").toLower();
    if (mlAudio == "sdl") {
        TRY_INIT_RENDERER_ARGS(SdlAudioRenderer, opusConfig,
                               StreamingPreferences::get()->audioPlaybackThresholdMs,
                               StreamingPreferences::get()->audioDropThresholdMs)
        return nullptr;
    }
#ifdef HAVE_COREAUDIO
    else if (mlAudio == "coreaudio") {
        TRY_INIT_RENDERER(CoreAudioRenderer, opusConfig)
        return nullptr;
    }
#endif
#if defined(HAVE_SLAUDIO)
    else if (mlAudio == "slaudio") {
        TRY_INIT_RENDERER(SLAudioRenderer, opusConfig)
        return nullptr;
    }
#endif
    else if (!mlAudio.isEmpty()) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Unknown audio backend: %s",
                     SDL_getenv("ML_AUDIO"));
        return nullptr;
    }

    // -------------- Automatic backend selection below this line ---------------

#if defined(HAVE_SLAUDIO)
    // Steam Link should always have SLAudio
    TRY_INIT_RENDERER(SLAudioRenderer, opusConfig)
#endif

#ifdef HAVE_COREAUDIO
    // Native renderer for macOS/iOS/tvOS, suports spatial audio
    if (prefs->audioRenderer == StreamingPreferences::AUDIO_RENDERER_COREAUDIO) {
        TRY_INIT_RENDERER(CoreAudioRenderer, opusConfig)
    }
#endif

    // Default to SDL
    TRY_INIT_RENDERER_ARGS(SdlAudioRenderer, opusConfig,
                           StreamingPreferences::get()->audioPlaybackThresholdMs,
                           StreamingPreferences::get()->audioDropThresholdMs)

    return nullptr;
}

bool Session::canPrepareStereoAudio() const
{
#ifdef HAVE_COREAUDIO
    const auto backend = qgetenv("ML_AUDIO").toLower();
    return m_StreamConfig.audioConfiguration == AUDIO_CONFIGURATION_STEREO &&
           (backend == "coreaudio" || (backend.isEmpty() &&
            m_Preferences->audioRenderer == StreamingPreferences::AUDIO_RENDERER_COREAUDIO));
#else
    return false;
#endif
}

// Adapt Luma patch 0048 to keep the actual stereo output alive through
// negotiation. Never open SDL or the microphone in the background task.
Session::PreparedAudio Session::prepareStereoAudio()
{
#ifdef HAVE_COREAUDIO
    if (canPrepareStereoAudio()) {
        return std::async(std::launch::async | std::launch::deferred, []() -> std::unique_ptr<IAudioRenderer> {
            OPUS_MULTISTREAM_CONFIGURATION config = {};
            config.sampleRate = 48000;
            config.samplesPerFrame = 240;
            config.channelCount = 2;
            auto output = std::make_unique<CoreAudioRenderer>();
            if (!output->prepareForPlayback(&config)) {
                return nullptr;
            }
            return output;
        });
    }
#endif
    return {};
}

bool Session::initializeAudioRenderer(std::unique_ptr<IAudioRenderer> renderer)
{
    int error;

    SDL_assert(m_OriginalAudioConfig.channelCount > 0);
    SDL_assert(m_AudioRenderer == nullptr);
    SDL_assert(m_OpusDecoder == nullptr);

    if (!renderer) {
        renderer.reset(createAudioRenderer(&m_OriginalAudioConfig));
    }

    // We may be unable to create an audio renderer right now
    if (!renderer) {
        return false;
    }

    // Allow the chosen renderer to remap Opus channels as needed to ensure proper output
    m_ActiveAudioConfig = m_OriginalAudioConfig;
    renderer->remapChannels(&m_ActiveAudioConfig);

    // Create the Opus decoder with the renderer's preferred channel mapping
    m_OpusDecoder =
        opus_multistream_decoder_create(m_ActiveAudioConfig.sampleRate,
                                        m_ActiveAudioConfig.channelCount,
                                        m_ActiveAudioConfig.streams,
                                        m_ActiveAudioConfig.coupledStreams,
                                        m_ActiveAudioConfig.mapping,
                                        &error);
    if (m_OpusDecoder == nullptr) {
        SDL_LogError(SDL_LOG_CATEGORY_APPLICATION,
                     "Failed to create decoder: %d",
                     error);
        return false;
    }

    {
        std::lock_guard<std::mutex> lock(m_AudioRendererMutex);
        m_AudioRenderer = std::move(renderer);
    }
    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                "Audio stream has %d channels",
                m_ActiveAudioConfig.channelCount);
    return true;
}

int Session::getAudioRendererCapabilities(int audioConfiguration)
{
    int caps = 0;

    Q_UNUSED(audioConfiguration);

    // All audio renderers support arbitrary audio duration
    caps |= CAPABILITY_SUPPORTS_ARBITRARY_AUDIO_DURATION;

#ifdef STEAM_LINK
    // Steam Link devices have slow Opus decoders
    caps |= CAPABILITY_SLOW_OPUS_DECODER;
#endif

    return caps;
}

bool Session::testAudio(int audioConfiguration)
{
    // Build a fake OPUS_MULTISTREAM_CONFIGURATION to give
    // the renderer the channel count and sample rate.
    OPUS_MULTISTREAM_CONFIGURATION opusConfig = {};
    opusConfig.sampleRate = 48000;
    opusConfig.samplesPerFrame = 240;
    opusConfig.channelCount = CHANNEL_COUNT_FROM_AUDIO_CONFIGURATION(audioConfiguration);

    IAudioRenderer* audioRenderer = createAudioRenderer(&opusConfig);
    if (audioRenderer == nullptr) {
        return false;
    }

    delete audioRenderer;

    return true;
}

int Session::arInit(int /* audioConfiguration */,
                    const POPUS_MULTISTREAM_CONFIGURATION opusConfig,
                    void* arContext, int /* arFlags */)
{
    SDL_memcpy(&s_ActiveSession->m_OriginalAudioConfig, opusConfig, sizeof(*opusConfig));
    std::unique_ptr<IAudioRenderer> output;
    auto* prepared = static_cast<PreparedAudio*>(arContext);
    if (prepared && prepared->valid()) {
        const auto start = LiGetMicroseconds();
        output = prepared->get();
        if (output && (opusConfig->sampleRate != 48000 || opusConfig->samplesPerFrame != 240 ||
                       opusConfig->channelCount != 2 || output->needsReinit())) {
            output.reset();
        }
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "CoreAudio pre-open: %s, waited %.2f ms",
                    output ? "reused" : "opening negotiated output", (LiGetMicroseconds() - start) / 1000.0);
    }
    if (!s_ActiveSession->initializeAudioRenderer(std::move(output))) {
        SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Audio output unavailable, will retry");
        s_ActiveSession->m_AudioRecovery.failed(LiGetMicroseconds());
    }
    return 0;
}

void Session::arCleanup()
{
    std::unique_ptr<IAudioRenderer> output;
    {
        std::lock_guard<std::mutex> lock(s_ActiveSession->m_AudioRendererMutex);
        output = std::move(s_ActiveSession->m_AudioRenderer);
    }

    opus_multistream_decoder_destroy(s_ActiveSession->m_OpusDecoder);
    s_ActiveSession->m_OpusDecoder = nullptr;
}

void Session::arDecodeAndPlaySample(char* sampleData, int sampleLength)
{
    int samplesDecoded;

#ifndef STEAM_LINK
    // Set this thread to high priority to reduce the chance of missing
    // our sample delivery time. On Steam Link, this causes starvation
    // of other threads due to severely restricted CPU time available,
    // so we will skip it on that platform.
    if (s_ActiveSession->m_AudioSampleCount == 0) {
        if (SDL_SetThreadPriority(SDL_THREAD_PRIORITY_HIGH) < 0) {
            SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION,
                        "Unable to set audio thread to high priority: %s",
                        SDL_GetError());
        }
    }
#endif

    auto& recovery = s_ActiveSession->m_AudioRecovery;
    if (recovery.draining() && recovery.discard(LiGetPendingAudioFrames())) {
        return;
    }

    s_ActiveSession->m_AudioSampleCount++;

    // If audio is muted, don't decode or play the audio
    if (s_ActiveSession->m_AudioMuted) {
        return;
    }

    // A disconnected device may no longer drain its ring buffer. Handle
    // notification before requesting space, even if the buffer is full.
    if (s_ActiveSession->m_AudioRenderer && s_ActiveSession->m_AudioRenderer->needsReinit()) {
        arCleanup();
    }

    if (s_ActiveSession->m_AudioRenderer != nullptr) {
        int sampleSize = s_ActiveSession->m_AudioRenderer->getAudioBufferSampleSize();
        int frameSize = sampleSize * s_ActiveSession->m_ActiveAudioConfig.channelCount;
        int desiredBufferSize = frameSize * s_ActiveSession->m_ActiveAudioConfig.samplesPerFrame;
        void* buffer = s_ActiveSession->m_AudioRenderer->getAudioBuffer(&desiredBufferSize);
        if (buffer == nullptr) {
            return;
        }

        if (s_ActiveSession->m_AudioRenderer->getAudioBufferFormat() == IAudioRenderer::AudioFormat::Float32NE) {
            samplesDecoded = opus_multistream_decode_float(s_ActiveSession->m_OpusDecoder,
                                                           (unsigned char*)sampleData,
                                                           sampleLength,
                                                           (float*)buffer,
                                                           desiredBufferSize / frameSize,
                                                           0);
        }
        else {
            samplesDecoded = opus_multistream_decode(s_ActiveSession->m_OpusDecoder,
                                                     (unsigned char*)sampleData,
                                                     sampleLength,
                                                     (short*)buffer,
                                                     desiredBufferSize / frameSize,
                                                     0);
        }

        // Update desiredSize with the number of bytes actually populated by the decoding operation
        if (samplesDecoded > 0) {
            SDL_assert(desiredBufferSize >= frameSize * samplesDecoded);
            desiredBufferSize = frameSize * samplesDecoded;
        }
        else {
            desiredBufferSize = 0;
        }

        if (!s_ActiveSession->m_AudioRenderer->submitAudio(desiredBufferSize)) {
            SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION,
                        "Reinitializing audio renderer after failure");

            arCleanup();
        }
    }

    // Reopen immediately on device change. Back off only if opening fails.
    if (!s_ActiveSession->m_AudioRenderer && recovery.canRetry(LiGetMicroseconds())) {
        const auto start = LiGetMicroseconds();
        if (s_ActiveSession->initializeAudioRenderer()) {
            const int queued = LiGetPendingAudioFrames();
            recovery.reopened(queued);
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                        "Audio reopened in %.2f ms with %d queued frames",
                        (LiGetMicroseconds() - start) / 1000.0, queued);
        }
        else {
            recovery.failed(LiGetMicroseconds());
        }
    }
}
