// Extend the SDP flag expression locally so the pinned common-c stays unmodified.
#include "Limelight-internal.h"
#include "Mic.h"

#define ML_FF_MIC_INPUT 0x04
static bool micEnabled;

void MoonshineSetMicEnabled(int enabled) {
    micEnabled = enabled != 0;
}

enum { SessionIdFlag = ML_FF_SESSION_ID_V1 };
#undef ML_FF_SESSION_ID_V1
#define ML_FF_SESSION_ID_V1 (SessionIdFlag | (micEnabled ? ML_FF_MIC_INPUT : 0))
#include "moonlight-common-c/src/SdpGenerator.c"
