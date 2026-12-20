// Keep access to the private encrypted send path in this translation unit.
#include "moonlight-common-c/src/ControlStream.c"
#include "Mic.h"

#define SS_FF_MIC_INPUT 0x0100
#define SS_MIC_OPUS_PTYPE 0x5510

int MoonshineCanSendMic(void) {
    return IS_SUNSHINE() && encryptedControlStream && (SunshineFeatureFlags & SS_FF_MIC_INPUT);
}

int MoonshineSendMic(const unsigned char* opus, int length, uint16_t sequence) {
    if (!MoonshineCanSendMic() || !opus || length <= 0 || length > MIC_MAX_OPUS_BYTES) {
        return -1;
    }

    // DuoStream's 8-byte big-endian header derives the timestamp from the
    // wrapping sequence number, in 48 kHz samples.
    unsigned char packet[8 + MIC_MAX_OPUS_BYTES];
    uint16_t seq = BE16(sequence);
    uint16_t size = BE16((uint16_t)length);
    uint32_t timestamp = BE32((uint32_t)sequence * MIC_FRAME_SAMPLES);
    memcpy(packet, &seq, 2);
    memcpy(packet + 2, &size, 2);
    memcpy(packet + 4, &timestamp, 4);
    memcpy(packet + 8, opus, length);
    return sendMessageAndForget(SS_MIC_OPUS_PTYPE, 8 + length, packet,
                                CTRL_CHANNEL_GENERIC, ENET_PACKET_FLAG_UNSEQUENCED, false) ? 0 : -1;
}
