#pragma once

#include <SDL.h>
#include <opus.h>
#include <atomic>
#include <QString>

class MicSender
{
public:
    ~MicSender() { stop(); }
    void start(const QString& device);
    void stop();

private:
    static int SDLCALL run(void* context);

    SDL_AudioDeviceID m_Device = 0;
    SDL_Thread* m_Thread = nullptr;
    OpusEncoder* m_Encoder = nullptr;
    std::atomic<bool> m_Stopping{false};
};
