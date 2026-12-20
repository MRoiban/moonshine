// Isolate input wake-up delay after FFmpeg requests more data (EAGAIN).
// A producer feeds two identical common-c queues at ~100 FPS. The consumers
// emulate the old and new waits. No video decoding or rendering is measured.
#include <LinkedBlockingQueue.h>
#include <SDL.h>
#include <assert.h>
#include <stdio.h>

enum { COUNT = 500 };
typedef struct {
    LINKED_BLOCKING_QUEUE queue;
    LINKED_BLOCKING_QUEUE_ENTRY entries[COUNT];
    Uint64 samples[COUNT];
    int polling;
} Consumer;

static int SDLCALL consume(void* arg)
{
    Consumer* c = arg;
    for (int i = 0; i < COUNT; ++i) {
        void* item = NULL;
        int result;
        if (c->polling) {
            while ((result = LbqPollQueueElement(&c->queue, &item)) == LBQ_NO_ELEMENT) {
                SDL_Delay(2);
            }
        } else {
            result = LbqWaitForQueueElement(&c->queue, &item);
        }
        assert(result == LBQ_SUCCESS && item != NULL);
        c->samples[i] = SDL_GetPerformanceCounter() - *(Uint64*)item;
    }
    return 0;
}

static int compare(const void* a, const void* b)
{
    Uint64 x = *(const Uint64*)a, y = *(const Uint64*)b;
    return (x > y) - (x < y);
}

int main(void)
{
    Consumer consumers[2] = {0};
    SDL_Thread* threads[2];
    Uint64 stamps[COUNT];
    for (int j = 0; j < 2; ++j) {
        Consumer* c = &consumers[j];
        c->polling = j == 0;
        if (LbqInitializeLinkedBlockingQueue(&c->queue, COUNT)) return 1;
        threads[j] = SDL_CreateThread(consume, "decoder-wait", c);
        if (!threads[j]) return 2;
    }
    for (int i = 0; i < COUNT; ++i) {
        SDL_Delay(9 + i % 3);
        stamps[i] = SDL_GetPerformanceCounter();
        for (int j = 0; j < 2; ++j) {
            Consumer* c = &consumers[(i + j) % 2];
            if (LbqOfferQueueItem(&c->queue, &stamps[i], &c->entries[i])) return 3;
        }
    }
    for (int j = 0; j < 2; ++j) {
        Consumer* c = &consumers[j];
        SDL_WaitThread(threads[j], NULL);
        qsort(c->samples, COUNT, sizeof(Uint64), compare);
        const double us = 1000000.0 / SDL_GetPerformanceFrequency();
        printf("%s (%d frames): median %.1f us, p95 %.1f us\n",
               c->polling ? "poll" : "wait", COUNT, c->samples[COUNT/2] * us, c->samples[COUNT*95/100] * us);
        void* item = NULL;
        LbqSignalQueueUserWake(&c->queue);
        if (LbqWaitForQueueElement(&c->queue, &item) != LBQ_USER_WAKE) return 4;
        LbqSignalQueueShutdown(&c->queue);
        LbqDestroyLinkedBlockingQueue(&c->queue);
    }
    return 0;
}
