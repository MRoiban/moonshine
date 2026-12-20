// Exercise real SDL capture and Opus encoding without a physical mic or host.
#include "micsender.h"
#include <Mic.h>
#include <cstdlib>

static bool supported = false;
static std::atomic<int> frames{0};

int MoonshineCanSendMic()
{
    return supported;
}

int MoonshineSendMic(const unsigned char* opus, int length, uint16_t sequence)
{
    if (sequence != frames || opus_packet_get_nb_channels(opus) != 1 ||
        opus_packet_get_nb_samples(opus, length, 48000) != MIC_FRAME_SAMPLES) {
        std::abort();
    }
    ++frames;
    return 0;
}

int main()
{
    SDL_setenv("SDL_AUDIODRIVER", "dummy", 1);
    MicSender sender;
    sender.start({});
    if (SDL_WasInit(SDL_INIT_AUDIO)) {
        return 1;
    }

    supported = true;
    for (int session = 0; session < 2; ++session) {
        frames = 0;
        sender.start({});
        for (int i = 0; i < 200 && frames < 3; ++i) {
            SDL_Delay(10);
        }
        sender.stop();
        if (frames < 3 || SDL_WasInit(SDL_INIT_AUDIO)) {
            return 2;
        }
    }
    return 0;
}
