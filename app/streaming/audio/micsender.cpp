// Adapted from DuoStream/moonlight-mic's Moonlight Qt MicAudioSender.
#include "micsender.h"
#include <Mic.h>

void MicSender::start(const QString& device)
{
    if (m_Device || !MoonshineCanSendMic()) {
        return;
    }

    if (SDL_InitSubSystem(SDL_INIT_AUDIO) != 0) {
        SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Microphone initialization failed: %s", SDL_GetError());
        return;
    }

    SDL_AudioSpec want = {};
    want.freq = 48000;
    want.format = AUDIO_S16SYS;
    want.channels = 1;
    want.samples = 1024;
    const auto name = device.toUtf8();
    m_Device = SDL_OpenAudioDevice(device.isEmpty() ? nullptr : name.constData(),
                                   SDL_TRUE, &want, nullptr, 0);
    if (!m_Device) {
        SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Cannot open microphone: %s", SDL_GetError());
        SDL_QuitSubSystem(SDL_INIT_AUDIO);
        return;
    }

    int error;
    m_Encoder = opus_encoder_create(want.freq, want.channels, OPUS_APPLICATION_VOIP, &error);
    if (!m_Encoder || opus_encoder_ctl(m_Encoder, OPUS_SET_BITRATE(48000)) != OPUS_OK) {
        SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Cannot initialize microphone encoder");
        stop();
        return;
    }

    m_Stopping = false;
    m_Thread = SDL_CreateThread(run, "MicSender", this);
    if (!m_Thread) {
        SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Cannot start microphone thread: %s", SDL_GetError());
        stop();
        return;
    }
    SDL_PauseAudioDevice(m_Device, 0);
    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Microphone opened: %s",
                device.isEmpty() ? "system default" : name.constData());
}

void MicSender::stop()
{
    if (!m_Device) {
        return;
    }

    if (m_Thread) {
        m_Stopping = true;
        SDL_WaitThread(m_Thread, nullptr);
        m_Thread = nullptr;
    }
    SDL_CloseAudioDevice(m_Device);
    m_Device = 0;
    if (m_Encoder) {
        opus_encoder_destroy(m_Encoder);
        m_Encoder = nullptr;
    }
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
}

int SDLCALL MicSender::run(void* context)
{
    auto& sender = *static_cast<MicSender*>(context);
    opus_int16 pcm[MIC_FRAME_SAMPLES];
    unsigned char encoded[MIC_MAX_OPUS_BYTES];
    // Some sdl2-compat versions deliver a whole chunk even on a short read.
    unsigned char scratch[16384];
    Uint32 filled = 0;
    uint16_t sequence = 0;
    bool warned = false;
    bool sent = false;
    bool signal = false;
    const Uint32 started = SDL_GetTicks();

    while (!sender.m_Stopping) {
        // Discard stale speech if the connection stalled for over 100 ms.
        if (SDL_GetQueuedAudioSize(sender.m_Device) > 5 * sizeof(pcm)) {
            SDL_ClearQueuedAudio(sender.m_Device);
            filled = 0;
        }
        const Uint32 remaining = sizeof(pcm) - filled;
        const Uint32 got = SDL_DequeueAudio(sender.m_Device, scratch, remaining);
        if (!got) {
            if (!sent && !warned && SDL_GetTicks() - started > 3000) {
                SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Microphone: no complete frame sent after 3 seconds");
                warned = true;
            }
            SDL_Delay(2);
            continue;
        }
        const Uint32 count = SDL_min(got, remaining);
        SDL_memcpy(reinterpret_cast<Uint8*>(pcm) + filled, scratch, count);
        filled += count;
        if (filled != sizeof(pcm)) {
            continue;
        }
        filled = 0;

        if (!signal) {
            for (auto sample : pcm) {
                if (sample > 100 || sample < -100) {
                    signal = true;
                    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Microphone: input signal detected");
                    break;
                }
            }
        }
        const int length = opus_encode(sender.m_Encoder, pcm, MIC_FRAME_SAMPLES, encoded, sizeof(encoded));
        if (length <= 0 || MoonshineSendMic(encoded, length, sequence++) != 0) {
            if (!warned) {
                SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION, "Failed to encode or send microphone audio");
                warned = true;
            }
        }
        else if (!sent) {
            SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION, "Microphone: first Opus frame submitted to control channel");
            sent = true;
        }
    }
    return 0;
}
