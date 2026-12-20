#pragma once

#include <cstdint>

// A device reopen can outlast the entire receive queue. Discard the stale
// backlog once, keeping its newest packet, instead of muting fresh audio for
// the time it took to reopen the device.
class AudioRecovery
{
public:
    bool canRetry(uint64_t nowUs) const { return nowUs >= m_NextAttemptUs; }
    void failed(uint64_t nowUs) { m_NextAttemptUs = nowUs + 1000000; }
    void reopened(int pendingFrames)
    {
        m_NextAttemptUs = 0;
        m_StaleFrames = pendingFrames > 0 ? pendingFrames - 1 : 0;
    }
    bool discard(int pendingAfterCurrent)
    {
        if (m_StaleFrames == 0 || pendingAfterCurrent <= 0) {
            m_StaleFrames = 0;
            return false;
        }
        --m_StaleFrames;
        return true;
    }
    bool draining() const { return m_StaleFrames > 0; }

private:
    uint64_t m_NextAttemptUs = 0;
    int m_StaleFrames = 0;
};
