#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// DuoStream/moonlight-mic extensions. Configure before LiStartConnection().
void MoonshineSetMicEnabled(int enabled);
int MoonshineCanSendMic(void);
#define MIC_MAX_OPUS_BYTES 1500
#define MIC_FRAME_SAMPLES 960
int MoonshineSendMic(const unsigned char* opus, int length, uint16_t sequence);

#ifdef __cplusplus
}
#endif
